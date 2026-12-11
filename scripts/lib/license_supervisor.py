#!/usr/bin/env -S python3 -I
# -*- coding: utf-8 -*-
"""Unity ライセンス復旧セッションの監視プロセスと、その補助処理（本番用）。

docs/environment-recovery-design.md の 6 章（隔離）・8 章（監視プロセス）・7.7（cleanup）を実装する。
scripts/restore_unity_license.sh から `python3 -I` で呼び出す。Python 標準ライブラリだけを使う。
M0 検証プログラム（scripts/tests/m0_isolation_check.py）とは独立している（検証用のコードを流用せず、
本番の責務に必要な処理だけを持つ）。

サブコマンド:
  serve              監視プロセス本体（prepare が setsid 相当で起動し、cleanup まで動き続ける）
  baseline           prepare 開始前の記録（既存キーリングの一覧・既存セッションバスの
                     org.freedesktop.secrets の所有者・開始前から存在する関連プロセス）
  verify             隔離の検証（6.7 の I1〜I8。--recheck は I1〜I3・I5〜I7 の再確認）
  inspect            読み取りのみの状態確認（status・cleanup 用。シグナルを送らない）
  signal-supervisor  監視プロセスへの依頼の通知（SIGUSR1）・停止（SIGTERM）。識別情報を再確認して pidfd で送る
  stop-tracked       監視プロセスが消失した場合に、追跡記録に基づいて停止する（8.5。SIGTERM のみ）

安全上の制約:
  - シグナルは pidfd_send_signal でだけ送る（pidfd を使えない場合は送らない。os.kill 等へのフォールバックなし）
  - 送るシグナルは SIGTERM（と、監視プロセスへの依頼の通知の SIGUSR1）だけ。SIGKILL は送らない
  - 送信の直前に、pidfd を取得した後で starttime・uid・exe・boot_id を再確認する
  - exe を読めない（dumpable でない）子孫は、所有関係（自身の子孫であること）・同一性・pidfd を確認できた場合だけ、
    監視プロセスが記録時から保持している pidfd で停止する（設計書 8.9）。監視プロセスの消失後は停止しない。
    名前・引数・SID・PGID の一致だけでは停止しない
  - 開始前から存在したプロセス、他のセッションのプロセスにはシグナルを送らない
  - キーリングのパスワードは os.urandom から生成してメモリ上にだけ置き、gnome-keyring-daemon の標準入力で渡す。
    引数・環境変数・ログ・状態ファイルに書かない
  - HOME・既存の D-Bus・既存のキーリングを変更しない。隔離が成立しなければ停止し、フォールバックしない
"""

import argparse
import base64
import ctypes
import errno
import hmac
import json
import os
import re
import select
import signal
import stat
import subprocess
import sys
import time

PR_SET_CHILD_SUBREAPER = 36
PR_GET_CHILD_SUBREAPER = 37

ISO_PREFIX = "cc-muse-license."
MARKER_NAME = ".cc-muse-license-session"
BASELINE_NAME = "baseline.json"

SESSION_RE = re.compile(r"^[0-9a-f]{20}$")
BOOT_ID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
REQUEST_ID_RE = re.compile(r"^[0-9a-f]{16}$")
DBUS_ADDRESS_RE = re.compile(r"^unix:path=(/[A-Za-z0-9._/-]{1,200})(,guid=[0-9a-f]{32})?$")
SAFE_PATH_RE = re.compile(r"^/[A-Za-z0-9._/-]{1,200}$")

# 既定値（設計書 10.4）
TIMEOUT_DAEMON_START = 10.0
TIMEOUT_DBUS_SEND = 10.0
TIMEOUT_SECRET_TOOL = 15.0
TIMEOUT_TERM_WAIT = 15.0
MAX_LIFETIME = 3 * 3600
HEARTBEAT_INTERVAL = 5.0
SCAN_INTERVAL = 0.2
# 追跡記録の件数（終了済みの記録も cleanup の確認に使うため、自動では削除しない）
TRACKED_JOB_LIMIT = 1000    # この件数に達したら、新しい Unity CLI ジョブを受け付けない
TRACKED_HARD_LIMIT = 2000   # この件数に達したら、実行中の Unity CLI ジョブを停止する（記録はやめない）
TRACKED_COUNT_MAX = 5000    # 読む側（inspect・stop-tracked）が受け付ける件数の上限（超えた記録は不正として扱う）
TRACKED_FILE_MAX = 4 << 20  # 読む側が受け付ける追跡記録ファイルの大きさの上限（バイト）
STOP_RESCAN_ROUNDS = 10     # 停止中に前の段の役割のプロセスが現れた場合に戻る回数の上限
TIMEOUT_URL = 30.0          # auth login の URL の出現（起動から）
TIMEOUT_LOGIN = 330.0       # auth login（URL の出現から）
TIMEOUT_ACTIVATE = 120.0    # license activate
TIMEOUT_STATUS = 60.0       # license status

# Unity CLI のジョブ（7.4・7.5）。CLI はすべて監視プロセスの直接の子として起動する
JOB_ARGS = {
    "login": ("auth", "login"),
    "activate": ("license", "activate", "--personal", "--accept-eula"),
    "status": ("license", "status"),
}
JOB_RESULT = {"login": "login-result", "activate": "activate-result", "status": "status-result"}
JOB_FINAL_STATES = ("exited", "timed_out", "cancelled")
BROKER_FLAG = b"--internal-auth-broker-serve"
JOBS_CAPABILITY = "v1"
# CLI の出力の扱い: URL は login/url にだけ書く。それ以外は、次の条件をすべて満たす定型文だけを messages に残し、残りは破棄する
URL_RE = re.compile(r"https://[^\s\"'<>\x00-\x1f\x7f]+")
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07]*\x07")
TOKENISH_RE = re.compile(r"[A-Za-z0-9_+/=.~-]{24,}")
MSG_ALLOW_RE = re.compile(r"(?i)(success|succeeded|logged in|signed in|log ?in|sign ?in|fail|error|timed? ?out|expired|"
                          r"cancel|denied|invalid|unauthori[sz]ed|licen[cs]e|personal|assigned|activat|limit|maximum|"
                          r"seat|eula|terms|entitlement|status)")
MSG_MAX_LEN = 200
MSG_MAX_LINES = 40
LINE_MAX = 8192

# 開始前から存在するかを記録するプロセス名（/proc/PID/comm。15 文字で切られる）
WATCH_COMMS = (
    "dbus-daemon", "dbus-broker", "dbus-launch", "gnome-keyring-d",
    "unity", "Unity", "unity-cli", "Unity.Licensing", "Unity.Licensing.",
)

EXIT_OK = 0
EXIT_FAILED = 1
EXIT_USAGE = 2
EXIT_PRECONDITION = 3
EXIT_INVALID = 4
EXIT_SUP_GONE = 10
EXIT_SUP_UNIDENTIFIED = 11

# 子プロセスの標準エラーは内容を記録しない。定型メッセージに一致したかどうかだけを記録する
KNOWN_STDERR = (
    ("address_in_use", r"Address already in use"),
    ("permission_denied", r"Permission denied"),
    ("no_such_file", r"No such file or directory"),
    ("dbus_failed_to_start", r"Failed to start message bus"),
    ("dbus_unknown_option", r"[Uu]nknown (command line )?(argument|option)"),
    ("dbus_no_reply", r"NoReply|Did not receive a reply"),
    ("keyring_bus_connect_failed", r"couldn't connect to dbus|Couldn't connect to session bus"),
    ("keyring_already_running", r"already running"),
    ("secret_locked", r"[Ll]ocked"),
)
DBUS_ERROR_RE = re.compile(r"\b(org\.freedesktop\.DBus\.Error\.[A-Za-z]+)\b")


class Opts:
    """テスト用の指定（restore_unity_license.sh がテスト用のルートでだけ渡す）。"""
    no_pidfd = False
    pidfd_open_error = False
    no_subreaper = False
    unreadable_pids = set()
    untrackable_comms = set()   # このプロセス名の子孫は識別情報を読めないものとして扱う（監視プロセス）
    pidfd_fail_comms = set()    # このプロセス名の子孫は pidfd を取得できないものとして扱う（監視プロセス）


def read_comm(pid):
    try:
        with open("/proc/%d/comm" % pid, encoding="utf-8", errors="replace") as fp:
            return fp.read().strip()
    except OSError:
        return None


def now_epoch():
    return int(time.time())


def iso_time(t=None):
    return time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(t))


def diag_stderr(data):
    if not data:
        return "bytes=0"
    text = data.decode("utf-8", "replace")
    known = [k for k, pat in KNOWN_STDERR if re.search(pat, text)]
    return "bytes=%d lines=%d known=%s" % (len(data), len(text.splitlines()), ",".join(known) or "-")


def errname(e):
    if isinstance(e, OSError) and e.errno is not None:
        return errno.errorcode.get(e.errno, str(e.errno))
    return type(e).__name__


# ---------------------------------------------------------------------------
# ファイル（キー<TAB>値。原子的な置き換え、所有者・モードの確認）
# ---------------------------------------------------------------------------

def clean_value(v):
    s = "" if v is None else str(v)
    return re.sub(r"[\t\r\n\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", " ", s)


def write_private(path, text):
    """0600 で原子的に書く（同じディレクトリの一時ファイル → fsync → rename → ディレクトリの fsync）。"""
    d = os.path.dirname(path)
    tmp = os.path.join(d, ".%s.tmp.%d" % (os.path.basename(path), os.getpid()))
    try:
        os.unlink(tmp)
    except FileNotFoundError:
        pass
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC | os.O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fp:
            fp.write(text)
            fp.flush()
            os.fsync(fp.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    try:
        dfd = os.open(d, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except OSError:
        pass


def write_kv(path, pairs):
    lines = []
    for k, v in pairs:
        lines.append("%s\t%s\n" % (k, clean_value(v)))
    write_private(path, "".join(lines))


class InvalidFile(Exception):
    pass


def check_private_file(path):
    """所有者が自分で、グループ・その他に権限がない通常ファイルであること。"""
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        raise
    except OSError as e:
        raise InvalidFile("lstat: %s" % errname(e))
    if not stat.S_ISREG(st.st_mode):
        raise InvalidFile("not a regular file")
    if st.st_uid != os.getuid():
        raise InvalidFile("owner mismatch")
    if stat.S_IMODE(st.st_mode) & 0o077:
        raise InvalidFile("mode too open (%o)" % stat.S_IMODE(st.st_mode))


def read_kv(path, limit=1 << 20):
    """キー<TAB>値 のファイルを読む。不正な行・重複したキーがあれば InvalidFile。存在しなければ FileNotFoundError。"""
    check_private_file(path)
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    with os.fdopen(fd, "rb") as fp:
        data = fp.read(limit + 1)
    if len(data) > limit:
        raise InvalidFile("too large")
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        raise InvalidFile("not utf-8")
    out = {}
    for line in text.splitlines():
        if not line:
            continue
        if "\t" not in line:
            raise InvalidFile("malformed line")
        k, v = line.split("\t", 1)
        if not re.match(r"^[A-Za-z0-9_.]{1,64}$", k):
            raise InvalidFile("malformed key")
        if k in out:
            raise InvalidFile("duplicate key")
        out[k] = v
    return out


def check_private_dir(path):
    st = os.lstat(path)
    if not stat.S_ISDIR(st.st_mode):
        raise InvalidFile("not a directory")
    if st.st_uid != os.getuid():
        raise InvalidFile("owner mismatch")
    if stat.S_IMODE(st.st_mode) != 0o700:
        raise InvalidFile("mode is not 0700")


def iso_path_ok(iso, iso_parent):
    """隔離ディレクトリのパスの形式（<親>/cc-muse-license.XXXXXXXX）。"""
    if os.path.dirname(iso) != iso_parent:
        return False
    name = os.path.basename(iso)
    return re.match(r"^cc-muse-license\.[A-Za-z0-9]{8}$", name) is not None


def check_marker(iso, session_id, boot_id):
    """目印のセッション ID・boot_id が一致するか。"""
    try:
        m = read_kv(os.path.join(iso, MARKER_NAME))
    except (OSError, InvalidFile):
        return False
    return m.get("session_id") == session_id and m.get("boot_id") == boot_id


# ---------------------------------------------------------------------------
# /proc の読み取りと識別情報（8.4）
# ---------------------------------------------------------------------------

class Unreadable(Exception):
    pass


def read_boot_id(path):
    with open(path, encoding="ascii") as fp:
        v = fp.read().strip()
    if not BOOT_ID_RE.match(v):
        raise ValueError("boot_id format")
    return v


def read_stat(pid):
    """/proc/PID/stat。存在しなければ None。読めなければ Unreadable。"""
    if pid in Opts.unreadable_pids:
        if os.path.exists("/proc/%d" % pid):
            raise Unreadable("test: unreadable")
        return None
    try:
        with open("/proc/%d/stat" % pid, "rb") as fp:
            data = fp.read().decode("utf-8", "replace")
    except FileNotFoundError:
        return None
    except ProcessLookupError:
        return None
    except OSError as e:
        if not os.path.exists("/proc/%d" % pid):
            return None
        raise Unreadable("stat: %s" % errname(e))
    rp = data.rfind(")")
    lp = data.find("(")
    if rp < 0 or lp < 0:
        raise Unreadable("stat format")
    rest = data[rp + 2:].split()
    try:
        return {"comm": data[lp + 1:rp], "state": rest[0], "ppid": int(rest[1]),
                "pgid": int(rest[2]), "sid": int(rest[3]), "starttime": int(rest[19]), "flags": int(rest[6])}
    except (IndexError, ValueError):
        raise Unreadable("stat format")


def read_uid(pid):
    if pid in Opts.unreadable_pids:
        raise Unreadable("test: unreadable")
    try:
        with open("/proc/%d/status" % pid, encoding="utf-8", errors="replace") as fp:
            for line in fp:
                if line.startswith("Uid:"):
                    parts = line.split()
                    return int(parts[1]), int(parts[2])
    except FileNotFoundError:
        return None
    except OSError as e:
        raise Unreadable("status: %s" % errname(e))
    raise Unreadable("status: no Uid")


def read_exe_state(pid):
    """実行ファイルの実体パスと取得状態 (exe, state)。

    state: ok / unreadable（EACCES・EPERM。dumpable でないプロセスを CAP_SYS_PTRACE なしで読んだ場合など）/
           gone（存在しない・ゾンビ）/ invalid（形式が想定外）/ error（その他の失敗・テスト用の読み取り不能）。
    exe を読めないことは、プロセスの同一性（PID・starttime・uid・boot_id）や所有関係を否定しない。
    ただし exe による識別ができないため、監視プロセスの消失後に追跡記録だけで停止する根拠にはしない（8.9）。"""
    if pid in Opts.unreadable_pids:
        return None, "error"
    try:
        exe = os.readlink("/proc/%d/exe" % pid)
    except OSError as e:
        if e.errno in (errno.EACCES, errno.EPERM):
            return None, "unreadable"
        if e.errno in (errno.ENOENT, errno.ESRCH):
            return None, "gone"
        return None, "error"
    if not exe.startswith("/") or "\t" in exe or "\n" in exe:
        return None, "invalid"
    return exe, "ok"


def read_exe(pid):
    """実行ファイルの実体パス。取得できなければ None（識別情報が揃わない）。"""
    return read_exe_state(pid)[0]


def identity(pid, boot_id):
    """識別情報。存在しない（またはゾンビ）なら None、読めなければ Unreadable を送出する。

    中核の項目（PID・starttime・uid・boot_id・ppid・sid・pgid）は exe と独立に取得する。exe は exe_state とともに返し、
    exe を読めないことでは Unreadable を送出しない（判断は呼び出し側が exe_state で行う）。"""
    st = read_stat(pid)
    if st is None:
        return None
    uids = read_uid(pid)
    if uids is None:
        return None
    exe, exe_state = read_exe_state(pid)
    return {"pid": pid, "starttime": st["starttime"], "boot_id": boot_id,
            "uid": uids[0], "euid": uids[1], "exe": exe, "exe_state": exe_state,
            "ppid": st["ppid"], "sid": st["sid"], "pgid": st["pgid"],
            "comm": st["comm"], "state": st["state"]}


OWNER_CHAIN_MAX = 64


def owner_of(pid, st, sup_pid, sup_start, spawned=()):
    """所有関係の確認（読み取りのみ）。(owner, reason)。owner: child / adopted / descendant / None（確認できない）。

    st は対象の /proc/PID/stat（pidfd の取得後に読んだもの）。次をすべて満たす場合だけ所有を認める:
      - 対象の starttime が監視プロセスの starttime 以上（監視プロセスの開始後に作成された）
      - 親（ppid）が監視プロセス自身: child（監視プロセスが起動した直接の子。spawned に PID がある）または
        adopted（subreaper として引き取った子。subreaper へ付け替えられるのは自身の子孫だけ）
      - それ以外: 親をたどって監視プロセスに到達する。途中の各祖先は、starttime が監視プロセス以上、かつ
        その子（一つ前にたどったプロセス）の starttime 以下（子より後に作られたプロセスが親であることはない。
        PID の再利用で別のプロセスに置き換わった祖先をここで除外する）。たどる深さは OWNER_CHAIN_MAX まで
    祖先の読み取りは一度ずつで原子的ではないため、呼び出し側は、この確認の後に対象の pidfd が終了していないこと
    （= 読んだ stat が pidfd のプロセスのものであること）を確認する。"""
    child_start = st["starttime"]
    if child_start < sup_start:
        return None, "starts before supervisor"
    if st["ppid"] == sup_pid:
        return ("child" if pid in spawned else "adopted"), "ok"
    cur_pid, cur_start = st["ppid"], child_start
    for _ in range(OWNER_CHAIN_MAX):
        if cur_pid <= 1:
            return None, "parent chain does not reach supervisor"
        try:
            a = read_stat(cur_pid)
        except Unreadable:
            return None, "ancestor stat unreadable"
        if a is None or a["state"] in ("Z", "X"):
            return None, "ancestor gone"
        if a["starttime"] > cur_start:
            return None, "ancestor newer than child (pid reuse)"
        if a["starttime"] < sup_start:
            return None, "ancestor starts before supervisor"
        if a["ppid"] == sup_pid:
            return "descendant", "ok"
        cur_pid, cur_start = a["ppid"], a["starttime"]
    return None, "parent chain too deep"


def all_pids():
    out = []
    for name in os.listdir("/proc"):
        if name.isdigit():
            out.append(int(name))
    return out


def descendants(root):
    """root の子孫（/proc/PID/task/*/children と、全プロセスの ppid の両方から求める）。"""
    children = {}
    for pid in all_pids():
        try:
            st = read_stat(pid)
        except Unreadable:
            continue
        if st is not None:
            children.setdefault(st["ppid"], []).append(pid)
    out, stack = set(), [root]
    while stack:
        p = stack.pop()
        kids = set(children.get(p, ()))
        try:
            for tid in os.listdir("/proc/%d/task" % p):
                try:
                    with open("/proc/%d/task/%s/children" % (p, tid), encoding="ascii") as fp:
                        kids.update(int(x) for x in fp.read().split())
                except OSError:
                    pass
        except OSError:
            pass
        for c in kids:
            if c not in out and c != root:
                out.add(c)
                stack.append(c)
    return out


def unix_socket_inodes(path):
    out = set()
    try:
        with open("/proc/net/unix", encoding="utf-8", errors="replace") as fp:
            next(fp, None)
            for line in fp:
                parts = line.split(None, 7)
                if len(parts) > 7 and parts[7].strip() == path:
                    out.add(int(parts[6]))
    except OSError:
        pass
    return out


def unix_socket_paths_under(prefix):
    out = set()
    try:
        with open("/proc/net/unix", encoding="utf-8", errors="replace") as fp:
            next(fp, None)
            for line in fp:
                parts = line.split(None, 7)
                if len(parts) > 7 and parts[7].strip().startswith(prefix):
                    out.add((int(parts[6]), parts[7].strip()))
    except OSError:
        pass
    return out


def socket_holders(inodes):
    holders = set()
    if not inodes:
        return holders
    for pid in all_pids():
        try:
            names = os.listdir("/proc/%d/fd" % pid)
        except OSError:
            continue
        for n in names:
            try:
                t = os.readlink("/proc/%d/fd/%s" % (pid, n))
            except OSError:
                continue
            if t.startswith("socket:[") and t.endswith("]") and int(t[8:-1]) in inodes:
                holders.add(pid)
                break
    return holders


REF_PARTS = ("cmdline", "environ", "cwd", "exe", "root", "fd")
PF_KTHREAD = 0x00200000   # カーネルが設定する（利用者空間からは設定できない）。カーネルスレッドは利用者空間を持たない
BASELINE_PROCS_FORMAT = 1


def probe_refs(pid, iso):
    """プロセスが隔離ディレクトリを参照しているかを調べる（読み取りのみ）。iso が None なら読み取れるかだけを調べる。

    戻り値: {"gone": 終了した, "hit": [参照が見つかった項目], "unreadable": [読み取れなかった項目]}。
    参照の確認には cmdline・environ（パスを含む）と cwd・exe・root・開いているファイル（配下にある）を使う。
    アドレス空間を持たないもの（カーネルスレッド・ゾンビ）の environ は空として扱う。"""
    base = "/proc/%d" % pid
    res = {"gone": False, "hit": [], "unreadable": []}
    iso = iso.rstrip("/") if iso else None
    needle = iso.encode() if iso else None
    forced = pid in Opts.unreadable_pids

    def under(t):
        return iso is not None and (t == iso or t.startswith(iso + "/"))

    for name in ("cmdline", "environ"):
        if forced and name != "cmdline":
            res["unreadable"].append(name)
            continue
        try:
            with open(base + "/" + name, "rb") as fp:
                data = fp.read(1 << 20)
        except FileNotFoundError:
            res["gone"] = True
            return res
        except ProcessLookupError:
            data = b""
        except OSError:
            res["unreadable"].append(name)
            continue
        if needle is not None and needle in data:
            res["hit"].append(name)
    for name in ("cwd", "exe", "root"):
        if forced:
            res["unreadable"].append(name)
            continue
        try:
            t = os.readlink(base + "/" + name)
        except FileNotFoundError:
            continue      # 実行ファイルを持たないカーネルスレッド、または終了（後で再確認する）
        except OSError:
            res["unreadable"].append(name)
            continue
        if under(t):
            res["hit"].append(name)
    if forced:
        res["unreadable"].append("fd")
        return res
    try:
        names = os.listdir(base + "/fd")
    except FileNotFoundError:
        res["gone"] = True
        return res
    except OSError:
        res["unreadable"].append("fd")
        return res
    for n in names:
        try:
            t = os.readlink(base + "/fd/" + n)
        except FileNotFoundError:
            continue      # 走査中に閉じられた
        except OSError:
            res["unreadable"].append("fd")
            break
        if under(t):
            res["hit"].append("fd")
            break
    return res


def baseline_procs():
    """開始前のプロセスの記録（読み取れない項目を含む）。PID・starttime・uid・comm と、読み取れなかった項目。"""
    out = []
    for pid in all_pids():
        try:
            st = read_stat(pid)
        except Unreadable:
            st = None
        if st is None or st["state"] in ("Z", "X"):
            continue
        uid = -1
        try:
            u = read_uid(pid)
            if u:
                uid = u[0]
        except Unreadable:
            pass
        pr = probe_refs(pid, None)
        if pr["gone"]:
            continue
        out.append({"pid": pid, "starttime": st["starttime"], "uid": uid, "comm": st["comm"],
                    "unreadable": sorted(set(pr["unreadable"]))})
    return out


def ancestor_chain(pid):
    """pid から PID 1 までの祖先（pid 自身を含まない）の (pid, starttime) の集合。"""
    out = set()
    seen = set()
    cur = pid
    while cur > 1 and cur not in seen:
        seen.add(cur)
        try:
            st = read_stat(cur)
        except Unreadable:
            break
        if st is None:
            break
        ppid = st["ppid"]
        if ppid <= 0:
            break
        try:
            pst = read_stat(ppid)
        except Unreadable:
            pst = None
        if pst is None:
            break
        out.add((ppid, pst["starttime"]))
        cur = ppid
    return out


def classify_iso_refs(iso, boot_id, baseline, tracked, sup_pid, sup_start):
    """隔離ディレクトリへの関与を全プロセスについて判定する（読み取りのみ。シグナルは送らない）。

    分類:
      ref            実際に参照している（削除禁止）
      unverified     参照していないことを確認できない（削除禁止）:
                       tracked_unreadable・supervisor_unreadable・new_unreadable（開始後に出現）・pid_reused・
                       changed（uid・comm の変化）・became_unreadable（開始前は読めた項目が読めない）・
                       legacy_baseline（開始前の記録がない）・stat_unreadable
      warn           開始前から存在し、開始前と同じ項目だけが読み取れず、読めた範囲に参照がないもの
                     （preexisting_unreadable）と、この確認を実行している呼び出し元の祖先（invoker_unreadable）
      exited         走査中に終了した（再確認で消滅・starttime の変化を確認）
    プロセス名・固定 PID では除外しない。"""
    me = os.getpid()
    ancestors = ancestor_chain(me)
    sup_in_chain = bool(sup_pid) and (sup_pid, sup_start) in ancestors
    tracked_by_pid = {}
    for e in tracked or []:
        tracked_by_pid.setdefault(e["pid"], []).append(e["starttime"])
    bprocs = None
    if isinstance(baseline, dict) and baseline.get("procs_format") == BASELINE_PROCS_FORMAT \
            and baseline.get("boot_id") == boot_id and isinstance(baseline.get("procs"), list):
        bprocs = {}
        for b in baseline["procs"]:
            try:
                bprocs[int(b["pid"])] = b
            except (KeyError, TypeError, ValueError):
                bprocs = None
                break
    found = []      # (kind, pid, starttime, comm, class, detail)
    for pid in all_pids():
        if pid == me:
            continue
        try:
            st = read_stat(pid)
        except Unreadable:
            found.append(["unverified", pid, -1, "?", "stat_unreadable", "stat unreadable"])
            continue
        if st is None or st["state"] in ("Z", "X"):
            continue
        if st["flags"] & PF_KTHREAD:
            continue      # カーネルスレッド（名前を自ら変えることがあるため、名前ではなくカーネルのフラグで判定する）
        pr = probe_refs(pid, iso)
        if pr["gone"]:
            continue
        start, comm = st["starttime"], st["comm"]
        if pr["hit"]:
            found.append(["ref", pid, start, comm, "ref", ",".join(pr["hit"])])
            continue
        if not pr["unreadable"]:
            continue
        unread = sorted(set(pr["unreadable"]))
        detail = "unreadable=" + ",".join(unread)
        uid = -1
        try:
            u = read_uid(pid)
            if u:
                uid = u[0]
        except Unreadable:
            pass
        if pid in tracked_by_pid and (start in tracked_by_pid[pid] or -1 in tracked_by_pid[pid]):
            cls, kind = "tracked_unreadable", "unverified"
        elif sup_pid and pid == sup_pid and start == sup_start:
            cls, kind = "supervisor_unreadable", "unverified"
        elif (pid, start) in ancestors and not sup_in_chain:
            cls, kind = "invoker_unreadable", "warn"
        elif bprocs is None:
            cls, kind = "legacy_baseline", "unverified"
        else:
            b = bprocs.get(pid)
            if b is None:
                cls, kind = "new_unreadable", "unverified"
            elif b.get("starttime") != start:
                cls, kind = "pid_reused", "unverified"
                detail += " baseline_starttime=%s" % b.get("starttime")
            elif b.get("uid") != uid or b.get("comm") != comm:
                cls, kind = "changed", "unverified"
                detail += " baseline_comm=%s baseline_uid=%s" % (clean_value(str(b.get("comm"))), b.get("uid"))
            elif not set(unread) <= set(b.get("unreadable") or []):
                cls, kind = "became_unreadable", "unverified"
                detail += " baseline_unreadable=%s" % (",".join(b.get("unreadable") or []) or "-")
            elif sup_start and start >= sup_start:
                cls, kind = "new_unreadable", "unverified"
            else:
                cls, kind = "preexisting_unreadable", "warn"
        found.append([kind, pid, start, comm, cls, detail])
    # 走査中に終了したものを除く（消滅、または starttime が変わった＝別のプロセス）
    out = {"ref": [], "unverified": [], "warn": [], "exited": 0}
    for kind, pid, start, comm, cls, detail in found:
        try:
            st = read_stat(pid)
        except Unreadable:
            st = {"starttime": start, "state": "?"}
        if st is None or st["state"] in ("Z", "X") or (start >= 0 and st["starttime"] != start):
            out["exited"] += 1
            continue
        out[kind].append((pid, start, comm, cls, detail))
    return out


def iso_ref_lines(iso, boot_id, baseline, tracked, sup_pid, sup_start):
    r = classify_iso_refs(iso, boot_id, baseline, tracked, sup_pid, sup_start)
    lines = []
    for kind in ("ref", "unverified", "warn"):
        key = {"ref": "iso_refs", "unverified": "iso_unverified", "warn": "iso_warn"}[kind]
        lines.append((key, ",".join("%d:%s" % (x[0], x[3]) for x in r[kind]) or "-"))
    lines.append(("iso_scan_exited", str(r["exited"])))
    for kind in ("ref", "unverified", "warn"):
        for pid, start, comm, cls, detail in r[kind]:
            lines.append(("iso_detail", "%s\t%d\t%s\t%s\t%s\t%s" % (kind, pid, cls, clean_value(comm), start, clean_value(detail))))
    return r, lines

# ---------------------------------------------------------------------------
# subreaper・pidfd
# ---------------------------------------------------------------------------

def set_subreaper():
    if Opts.no_subreaper:
        return False, "test: subreaper disabled"
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) != 0:
        return False, "prctl(PR_SET_CHILD_SUBREAPER): %s" % errno.errorcode.get(ctypes.get_errno(), "?")
    val = ctypes.c_int(0)
    if libc.prctl(PR_GET_CHILD_SUBREAPER, ctypes.byref(val), 0, 0, 0) != 0 or val.value != 1:
        return False, "PR_GET_CHILD_SUBREAPER did not confirm"
    return True, "ok"


def pidfd_supported():
    if Opts.no_pidfd:
        return False
    return hasattr(os, "pidfd_open") and hasattr(signal, "pidfd_send_signal")


def pidfd_open(pid):
    """pidfd を取得する。pidfd を使えない場合は送出する（フォールバックしない）。"""
    if not pidfd_supported():
        raise OSError(errno.ENOSYS, "pidfd unavailable")
    if Opts.pidfd_open_error:
        raise OSError(errno.EPERM, "test: pidfd_open error")
    return os.pidfd_open(pid)


def pidfd_exited(fd, timeout=0.0):
    p = select.poll()
    p.register(fd, select.POLLIN)
    return bool(p.poll(int(timeout * 1000)))


def close_fd(fd):
    if fd is not None:
        try:
            os.close(fd)
        except OSError:
            pass


def verify_core(rec, now, current_boot_id):
    """exe 以外の同一性（PID の存在・starttime・boot_id・uid）を比べる。一致すれば None、そうでなければ理由。"""
    if now is None:
        return "gone"
    if now["starttime"] != rec["starttime"]:
        return "reused"
    if current_boot_id != rec["boot_id"]:
        return "boot_id mismatch"
    if now["uid"] != rec["uid"]:
        return "uid mismatch"
    return None


def verify_against(rec, now, current_boot_id):
    """記録と現在の識別情報を比べる（exe を含む）。一致すれば None、そうでなければ理由。"""
    why = verify_core(rec, now, current_boot_id)
    if why is not None:
        return why
    if not rec.get("exe") or now["exe"] is None:
        return "exe unavailable"
    if now["exe"] != rec["exe"]:
        return "exe mismatch"
    return None


def open_verified(rec, boot_id_file):
    """pidfd を取得し、取得後に識別情報（exe を含む）を再確認する（8.5 の 2〜3）。

    戻り値 (fd, status, reason)。status: ok / gone / unidentified / error。
      gone: 存在しない・ゾンビ・starttime が異なる（記録したプロセスは終了している）
      unidentified: 識別情報が読めない・uid や exe が一致しない（シグナルを送らない）
      error: pidfd を使えない（シグナルを送らない）
    exe を読めないプロセスは unidentified になる（監視プロセスの消失後の stop-tracked はこれだけを使う）。"""
    fd, status, reason, _now = open_checked(rec, boot_id_file, exe_unreadable=False)
    return fd, status, reason


def open_checked(rec, boot_id_file, exe_unreadable=False):
    """pidfd を取得し、取得後に識別情報を再確認する。(fd, status, reason, now)。

    exe_unreadable=False: exe を含めて記録と一致することを確認する（open_verified）。
    exe_unreadable=True: 記録時に exe を読めなかった（EACCES・EPERM）プロセス用。PID・starttime・uid・boot_id が
      記録と一致し、かつ取得後も exe が同じ理由で読めないことを確認する（読めるようになっていれば、exec の途中
      として "exe state changed" を返し、呼び出し側が読み直す）。所有関係の確認は呼び出し側（監視プロセス）が行う。"""
    pid = rec["pid"]
    try:
        fd = pidfd_open(pid)
    except ProcessLookupError:
        return None, "gone", "no such process", None
    except OSError as e:
        if e.errno == errno.ESRCH:
            return None, "gone", "no such process", None
        if e.errno == errno.EPERM:
            return None, "unidentified", "pidfd_open: EPERM", None
        return None, "error", "pidfd_open: %s" % errname(e), None
    try:
        cur_boot = read_boot_id(boot_id_file)
        now = identity(pid, cur_boot)
    except (Unreadable, OSError, ValueError) as e:
        close_fd(fd)
        return None, "unidentified", "identity unreadable (%s)" % (e if isinstance(e, Unreadable) else errname(e)), None
    if now is not None and now["state"] in ("Z", "X"):
        close_fd(fd)
        return None, "gone", "zombie", None
    if exe_unreadable:
        why = verify_core(rec, now, cur_boot)
        if why is None and now["exe_state"] != "unreadable":
            why = "exe state changed" if now["exe_state"] == "ok" else "exe %s" % now["exe_state"]
    else:
        why = verify_against(rec, now, cur_boot)
    if why in ("gone", "reused"):
        close_fd(fd)
        return None, "gone", why, None
    if why is not None:
        close_fd(fd)
        return None, "unidentified", why, None
    return fd, "ok", "ok", now


# ---------------------------------------------------------------------------
# 追跡記録（supervisor/tracked）
# ---------------------------------------------------------------------------

# 追跡記録の分類（8.9）。それぞれ独立に記録する
OWNER_VALUES = ("child", "adopted", "descendant", "unconfirmed")
IDENT_VALUES = ("ok", "partial", "unreadable")
EXE_STATE_VALUES = ("ok", "unreadable", "gone", "invalid", "error", "unknown")
PIDFD_VALUES = ("held", "released", "none")
STOP_VALUES = ("supervisor_and_tracked", "supervisor_only", "none")
CLASS_KEYS = ("owner", "ident", "exe_state", "pidfd", "stop")
OWNED = ("child", "adopted", "descendant")


def entry_class(e):
    """記録の分類（所有・同一性・exe・pidfd・停止の許可）を返す（監視プロセスのメモリ上の記録から求める）。

    停止の許可:
      supervisor_and_tracked  監視プロセスが停止できる。監視プロセスの消失後も、追跡記録の exe・starttime・uid・
                              boot_id の再確認で stop-tracked が停止できる（terminable=yes）
      supervisor_only         exe を読めない。監視プロセスだけが、記録時から保持している pidfd で、停止の直前に
                              同一性と所有関係を再確認して停止できる。監視プロセスの消失後は停止しない
      none                    停止しない（所有・同一性・pidfd のいずれかを確認できない）"""
    identified = e.get("identified", True)
    owner = e.get("owner") or "unconfirmed"
    if identified:
        ident = "ok"
    elif e.get("starttime", -1) >= 0 and e.get("uid", -1) >= 0:
        ident = "partial"
    else:
        ident = "unreadable"
    exe_state = e.get("exe_state") or ("ok" if e.get("exe") else "unknown")
    if e.get("pidfd") is not None:
        pidfd = "held"
    elif e.get("pidfd_obtained"):
        pidfd = "released"
    else:
        pidfd = "none"
    stop = "none"
    if identified and owner in OWNED and e.get("pidfd_obtained"):
        if exe_state == "ok" and e.get("exe"):
            stop = "supervisor_and_tracked"
        elif exe_state == "unreadable":
            stop = "supervisor_only"
    return {"owner": owner, "ident": ident, "exe_state": exe_state, "pidfd": pidfd, "stop": stop}


def tracked_pairs(session_id, boot_id, sup, entries):
    pairs = [("session_id", session_id), ("boot_id", boot_id),
             ("supervisor_pid", sup["pid"]), ("supervisor_starttime", sup["starttime"]),
             ("updated_at", iso_time()), ("count", len(entries))]
    for i, e in enumerate(entries, 1):
        p = "proc.%d." % i
        c = entry_class(e)
        pairs += [(p + "pid", e["pid"]), (p + "role", e["role"]), (p + "starttime", e["starttime"]),
                  (p + "boot_id", e["boot_id"]), (p + "uid", e["uid"]), (p + "exe", e.get("exe") or ""),
                  (p + "ppid", e["ppid"]), (p + "sid", e["sid"]), (p + "pgid", e["pgid"]),
                  (p + "identified", "yes" if e.get("identified", True) else "no"),
                  # 監視プロセスの消失後に stop-tracked が停止してよいか。exe を読めないプロセスは常に no
                  (p + "terminable", "yes" if c["stop"] == "supervisor_and_tracked" else "no"),
                  (p + "owner", c["owner"]), (p + "ident", c["ident"]), (p + "exe_state", c["exe_state"]),
                  (p + "pidfd", c["pidfd"]), (p + "stop", c["stop"]),
                  (p + "note", e.get("note", "")),
                  (p + "recorded_at", e["recorded_at"]), (p + "state", e["state"]),
                  (p + "result", e.get("result", ""))]
    return pairs


def load_tracked(path, session_id, boot_id):
    """追跡記録を読む。セッション ID・boot_id が一致しなければ InvalidFile。

    ファイルの大きさ（TRACKED_FILE_MAX）・件数（TRACKED_COUNT_MAX）を超える記録は、安全に読めないため不正とする
    （一部だけを読んで停止対象がないと判断しない）。"""
    d = read_kv(path, limit=TRACKED_FILE_MAX)
    if d.get("session_id") != session_id or d.get("boot_id") != boot_id:
        raise InvalidFile("session_id/boot_id mismatch")
    try:
        n = int(d.get("count", ""))
    except ValueError:
        raise InvalidFile("count")
    if n < 0 or n > TRACKED_COUNT_MAX:
        raise InvalidFile("count exceeds %d" % TRACKED_COUNT_MAX)
    for k in ("supervisor_pid", "supervisor_starttime"):
        if not re.match(r"^[0-9]{1,20}$", d.get(k, "")):
            raise InvalidFile(k)
    # count を超える記録・想定外のキーがあれば不正（件数を書き換えて記録を隠すことを防ぐ）
    for k in d:
        m = re.match(r"^proc\.([0-9]+)\.", k)
        if m:
            if not 1 <= int(m.group(1)) <= n:
                raise InvalidFile("entry beyond count")
        elif k not in ("session_id", "boot_id", "supervisor_pid", "supervisor_starttime", "updated_at", "count"):
            raise InvalidFile("unexpected key")
    out = []
    for i in range(1, n + 1):
        p = "proc.%d." % i
        try:
            e = {"pid": int(d[p + "pid"]), "role": d[p + "role"], "starttime": int(d[p + "starttime"]),
                 "boot_id": d[p + "boot_id"], "uid": int(d[p + "uid"]), "exe": d[p + "exe"] or None,
                 "state": d[p + "state"], "terminable": d[p + "terminable"] == "yes",
                 "identified": d[p + "identified"] == "yes"}
        except (KeyError, ValueError):
            raise InvalidFile("entry %d" % i)
        if e["boot_id"] != boot_id or e["pid"] <= 1:
            raise InvalidFile("entry %d boot_id/pid" % i)
        if e["state"] not in ("running", "exited") or d[p + "terminable"] not in ("yes", "no") \
                or d[p + "identified"] not in ("yes", "no"):
            raise InvalidFile("entry %d state" % i)
        if not e["identified"]:
            e["terminable"] = False
        # 分類（owner・ident・exe_state・pidfd・stop）。旧形式の記録（分類のキーがない）は legacy として読み、
        # 停止の判断は従来どおり terminable だけで行う（記録にない許可を後から与えない）
        present = [k for k in CLASS_KEYS if (p + k) in d]
        if present and len(present) != len(CLASS_KEYS):
            raise InvalidFile("entry %d classification incomplete" % i)
        if present:
            for k, allowed in (("owner", OWNER_VALUES), ("ident", IDENT_VALUES), ("exe_state", EXE_STATE_VALUES),
                               ("pidfd", PIDFD_VALUES), ("stop", STOP_VALUES)):
                if d[p + k] not in allowed:
                    raise InvalidFile("entry %d %s" % (i, k))
                e[k] = d[p + k]
            if e["stop"] != "supervisor_and_tracked" or e["exe_state"] != "ok" or e["owner"] not in OWNED:
                e["terminable"] = False
        else:
            for k in CLASS_KEYS:
                e[k] = "legacy"
        out.append(e)
    return d, out


# ---------------------------------------------------------------------------
# 外部コマンド（D-Bus の問い合わせ・secret-tool。タイムアウト時は pidfd で SIGTERM のみ）
# ---------------------------------------------------------------------------

def base_env():
    """既存のセッションバス・キーリングの指定を外した環境（HOME は変更しない）。"""
    env = dict(os.environ)
    for k in ("DBUS_SESSION_BUS_ADDRESS", "DBUS_STARTER_ADDRESS", "DBUS_STARTER_BUS_TYPE",
              "GNOME_KEYRING_CONTROL", "GNOME_KEYRING_PID", "SSH_AUTH_SOCK",
              "XDG_RUNTIME_DIR", "XDG_DATA_HOME", "DISPLAY", "WAYLAND_DISPLAY"):
        env.pop(k, None)
    return env


def client_env(bus_address):
    env = base_env()
    env["DBUS_SESSION_BUS_ADDRESS"] = bus_address
    return env


class CommandRunner:
    """直接の子として外部コマンドを実行する。起動直後に pidfd を取得し、タイムアウト時は SIGTERM だけを送る。"""

    def __init__(self, log=None):
        self.active = set()
        self.unfinished = []   # SIGTERM の後も終了を確認できなかった直接の子（pid, starttime）
        self.log = log or (lambda m: None)

    def run(self, argv, env, stdin_data=None, timeout=10.0):
        """(rc, stdout, stderr, timed_out) を返す。stdin_data は標準入力でだけ渡す。"""
        if not pidfd_supported():
            raise OSError(errno.ENOSYS, "pidfd unavailable")
        proc = subprocess.Popen(argv, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, close_fds=True)
        self.active.add(proc.pid)
        fd = None
        try:
            fd = pidfd_open(proc.pid)   # 未回収の直接の子のため、PID の再利用はない
        except OSError:
            fd = None
        try:
            try:
                out, err = proc.communicate(input=stdin_data, timeout=timeout)
                return proc.returncode, out, err, False
            except subprocess.TimeoutExpired:
                self.log("timeout: %s pid=%d after %.0fs -> SIGTERM" % (os.path.basename(argv[0]), proc.pid, timeout))
                if fd is not None:
                    try:
                        signal.pidfd_send_signal(fd, signal.SIGTERM)
                    except ProcessLookupError:
                        pass
                    except OSError:
                        pass
                    exited = pidfd_exited(fd, 5.0)
                else:
                    exited = False
                if exited:
                    try:
                        proc.communicate(timeout=1)
                    except subprocess.TimeoutExpired:
                        pass
                else:
                    st = None
                    try:
                        st = read_stat(proc.pid)
                    except Unreadable:
                        pass
                    self.unfinished.append((proc.pid, st["starttime"] if st else None))
                    self.log("timeout: pid=%d did not exit after SIGTERM (no SIGKILL)" % proc.pid)
                for f in (proc.stdin, proc.stdout, proc.stderr):
                    if f is not None:
                        try:
                            f.close()
                        except OSError:
                            pass
                return proc.returncode, b"", b"", True
        finally:
            close_fd(fd)
            if proc.returncode is not None:
                self.active.discard(proc.pid)


def dbus_call(runner, dbus_send, address, method, *args):
    argv = [dbus_send, "--bus=" + address, "--print-reply", "--dest=org.freedesktop.DBus",
            "/org/freedesktop/DBus", "org.freedesktop.DBus." + method] + list(args)
    rc, out, err, to = runner.run(argv, client_env(address), timeout=TIMEOUT_DBUS_SEND)
    if to:
        return None, "timeout"
    if rc != 0:
        m = DBUS_ERROR_RE.search(err.decode("utf-8", "replace"))
        return None, m.group(1) if m else "rc=%s" % rc
    return out.decode("utf-8", "replace"), None


def parse_reply_scalar(text):
    for line in text.splitlines()[1:]:
        s = line.strip()
        if not s:
            continue
        typ, _, val = s.partition(" ")
        if typ == "string":
            return val.strip().strip('"')
        if typ == "boolean":
            return val.strip() == "true"
        if typ in ("uint32", "int32", "uint64", "int64"):
            return int(val.strip())
    return None


def parse_reply_strings(text):
    return [s[7:].strip().strip('"') for s in (x.strip() for x in text.splitlines()[1:]) if s.startswith("string ")]


def secrets_owner(runner, dbus_send, address):
    """org.freedesktop.secrets の所有者 PID（サービスの起動を伴わない問い合わせだけ）。"""
    out, err = dbus_call(runner, dbus_send, address, "NameHasOwner", "string:org.freedesktop.secrets")
    if out is None:
        return {"error": "NameHasOwner:" + err}
    if not parse_reply_scalar(out):
        return {"owner": None, "pid": None}
    out, err = dbus_call(runner, dbus_send, address, "GetNameOwner", "string:org.freedesktop.secrets")
    if out is None:
        return {"error": "GetNameOwner:" + err}
    unique = parse_reply_scalar(out)
    out, err = dbus_call(runner, dbus_send, address, "GetConnectionUnixProcessID", "string:%s" % unique)
    if out is None:
        return {"owner": unique, "pid": None, "error": "GetConnectionUnixProcessID:" + err}
    return {"owner": unique, "pid": parse_reply_scalar(out)}


# ---------------------------------------------------------------------------
# 既存キーリング・既存セッションバスの記録（I6・I7）
# ---------------------------------------------------------------------------

def existing_keyring_dirs(hatch_root):
    env = os.environ
    uid = os.getuid()
    cands = []
    if env.get("HOME"):
        cands.append(os.path.join(env["HOME"], ".local/share/keyrings"))
    cands += ["/root/.local/share/keyrings", os.path.join(hatch_root, ".local/share/keyrings")]
    if env.get("XDG_DATA_HOME"):
        cands.append(os.path.join(env["XDG_DATA_HOME"], "keyrings"))
    if env.get("XDG_RUNTIME_DIR"):
        cands.append(os.path.join(env["XDG_RUNTIME_DIR"], "keyring"))
    cands.append("/run/user/%d/keyring" % uid)
    out = []
    for c in cands:
        n = os.path.normpath(c)
        if n not in out:
            out.append(n)
    return out


def snapshot_dirs(dirs):
    """ファイル一覧・種類・サイズ・更新時刻・inode（内容は読まない）。"""
    snap = {}
    for d in dirs:
        try:
            st = os.lstat(d)
        except FileNotFoundError:
            snap[d] = None
            continue
        except OSError as e:
            snap[d] = {"error": errname(e)}
            continue
        entry = {"mtime_ns": st.st_mtime_ns, "ino": st.st_ino, "is_dir": stat.S_ISDIR(st.st_mode), "files": {}}
        if stat.S_ISDIR(st.st_mode):
            try:
                names = sorted(os.listdir(d))
            except OSError as e:
                entry["error"] = errname(e)
                names = []
            for n in names:
                try:
                    fst = os.lstat(os.path.join(d, n))
                except OSError:
                    entry["files"][n] = None
                    continue
                entry["files"][n] = [stat.S_IFMT(fst.st_mode), fst.st_size, fst.st_mtime_ns, fst.st_ino]
        snap[d] = entry
    return snap


def diff_snapshots(a, b):
    changes = []
    for d in sorted(set(a) | set(b)):
        x, y = a.get(d), b.get(d)
        if x == y:
            continue
        if not isinstance(x, dict) or not isinstance(y, dict) or "files" not in x or "files" not in y:
            changes.append("%s: %s -> %s" % (d, "absent" if x is None else "present", "absent" if y is None else "present"))
            continue
        for k in ("mtime_ns", "ino"):
            if x.get(k) != y.get(k):
                changes.append("%s: directory %s changed" % (d, k))
        for n in sorted(set(x["files"]) | set(y["files"])):
            if x["files"].get(n) != y["files"].get(n):
                fy = y["files"].get(n)
                when = iso_time(fy[2] / 1e9) if fy else "deleted"
                changes.append("%s/%s: changed (%s)" % (d, n if re.match(r"^[A-Za-z0-9._-]{1,64}$", n) else "<name>", when))
    return changes


def existing_bus_addresses():
    addrs = []
    a = os.environ.get("DBUS_SESSION_BUS_ADDRESS")
    if a and DBUS_ADDRESS_RE.match(a):
        addrs.append(a)
    p = "/run/user/%d/bus" % os.getuid()
    try:
        if stat.S_ISSOCK(os.stat(p).st_mode):
            c = "unix:path=" + p
            if c not in addrs:
                addrs.append(c)
    except OSError:
        pass
    return addrs


def preexisting_processes():
    out = []
    for pid in all_pids():
        try:
            st = read_stat(pid)
        except Unreadable:
            continue
        if st is None or st["state"] in ("Z", "X"):
            continue
        if st["comm"] in WATCH_COMMS:
            out.append({"pid": pid, "comm": st["comm"], "starttime": st["starttime"]})
    return sorted(out, key=lambda x: x["pid"])


def cmd_baseline(a):
    runner = CommandRunner()
    dirs = existing_keyring_dirs(a.hatch_root)
    buses = {}
    for addr in existing_bus_addresses():
        buses[addr] = secrets_owner(runner, os.path.join(a.tools_dir, "dbus-send"), addr)
    data = {"keyring_dirs": snapshot_dirs(dirs), "buses": buses,
            "preexisting": preexisting_processes(), "boot_id": read_boot_id(a.boot_id_file),
            "procs_format": BASELINE_PROCS_FORMAT, "procs": baseline_procs(),
            "recorded_at": iso_time()}
    write_private(a.out, json.dumps(data, sort_keys=True))
    print("keyring_dirs\t%d" % sum(1 for v in data["keyring_dirs"].values() if v is not None))
    print("existing_buses\t%d" % len(buses))
    print("preexisting\t%s" % (",".join("%d:%s" % (p["pid"], p["comm"]) for p in data["preexisting"]) or "-"))
    unread = [p for p in data["procs"] if p["unreadable"]]
    print("procs\t%d" % len(data["procs"]))
    print("procs_unreadable\t%s" % (",".join("%d:%s" % (p["pid"], clean_value(p["comm"])) for p in unread) or "-"))
    return EXIT_OK


def load_baseline(path):
    check_private_file(path)
    with open(path, encoding="utf-8") as fp:
        return json.load(fp)


# ---------------------------------------------------------------------------
# 監視プロセス（serve）
# ---------------------------------------------------------------------------

def read_cmdline_has(pid, flag):
    """/proc/PID/cmdline の引数に flag があるか（判定にだけ使い、引数は記録・出力しない）。読めなければ False。"""
    try:
        with open("/proc/%d/cmdline" % pid, "rb") as fp:
            data = fp.read(1 << 16)
    except OSError:
        return False
    return flag in data.split(b"\0")


def filter_cli_line(text):
    """CLI の出力 1 行を、記録してよい定型文にして返す（許可しない行は None）。

    URL（"://"）・メールアドレス（"@"）・トークンのような長い英数字の並びを含む行、長すぎる行、
    許可リストの語を含まない行は記録しない。"""
    t = ANSI_RE.sub("", text).replace("\r", "").strip()
    if not t or len(t) > MSG_MAX_LEN:
        return None
    if "://" in t or "@" in t or TOKENISH_RE.search(t):
        return None
    if any(ord(c) < 0x20 for c in t):
        return None
    if not MSG_ALLOW_RE.search(t):
        return None
    return t


class CliJob:
    """監視プロセスが直接の子として起動した Unity CLI（login・activate・status）の 1 回分。"""

    def __init__(self, kind, attempt, request_id):
        self.kind = kind
        self.attempt = attempt
        self.request_id = request_id
        self.proc = None
        self.pid = None
        self.starttime = None
        self.key = None
        self.state = "running"      # running / terminating / exited / timed_out / cancelled
        self.reason = ""
        self.exit_code = None
        self.cli_exited = False
        self.started_mono = time.monotonic()
        self.started_at = now_epoch()
        self.url_mono = None
        self.url_at = None
        self.deadline_mono = None
        self.deadline_at = None
        self.term_mono = None
        self.final_reason = ""
        self.bufs = {}
        self.fds = []
        self.messages = []
        self.personal = False
        self.assigned = False
        self.not_assigned = False
        self.last_write = 0.0
        self.finished_at = None

    @property
    def final(self):
        return self.state in JOB_FINAL_STATES


class Supervisor:
    def __init__(self, a):
        self.a = a
        self.iso = a.iso
        self.sup_dir = os.path.join(a.iso, "supervisor")
        self.session_id = a.session_id
        self.boot_id_file = a.boot_id_file
        self.boot_id = None
        self.me = os.getpid()
        self.my_start = None
        self.my_exe = None
        self.tools = {t: os.path.join(a.tools_dir, t) for t in ("dbus-daemon", "dbus-send", "gnome-keyring-daemon")}
        self.tracked = {}          # 記録番号 -> entry（ident と pidfd、state）。PID が再利用されても別の記録にする
        self.order = []            # 記録番号（記録順）
        self.cur = {}              # pid -> その PID の最新の記録番号
        self.spawned = set()       # 監視プロセスが起動した直接の子（Unity CLI）の PID（回収するまで）
        self.next_key = 1
        self.unity_cli = getattr(a, "unity_cli", "") or ""
        self.job = None            # 実行中・直近の Unity CLI ジョブ（CliJob）
        self.drain_fds = []        # 終了したジョブの出力パイプ（子孫が保持している間は読み捨てる）
        self.pipe_files = {}       # fd -> Popen のファイルオブジェクト（閉じるときはこちらを閉じる。二重 close を防ぐ）
        self.job_limits = {"url": getattr(a, "url_timeout", TIMEOUT_URL),
                           "login": getattr(a, "login_timeout", TIMEOUT_LOGIN),
                           "activate": getattr(a, "activate_timeout", TIMEOUT_ACTIVATE),
                           "status": getattr(a, "status_timeout", TIMEOUT_STATUS)}
        self.context = None        # "dbus" / "keyring" / None（役割の決定に使う）
        self.term_wait = a.term_wait
        self.max_lifetime = a.max_lifetime
        self.started = time.monotonic()
        self.pending_term = False
        self.wakeup = False
        self.state = "starting"
        self.reason = ""
        self.info = {}
        self.password = None       # bytearray。ログ・ファイル・引数・環境変数に出さない
        self.secret_scan = "not_run"
        self.last_heartbeat = 0.0
        self.handled_requests = set()
        self.runner = CommandRunner(self.log)
        self.tracked_job_limit = int(getattr(a, "tracked_limit", TRACKED_JOB_LIMIT))
        self.tracked_hard_limit = int(getattr(a, "tracked_hard_limit", TRACKED_HARD_LIMIT))
        self.limit_state = ""      # "" / job_limit / hard_limit（supervisor/self の tracked_limit に記録する）
        self.unreadable_logged = False

    # --- ログ・記録 ----------------------------------------------------------

    def log(self, msg):
        line = "[%s] [license_supervisor %d] %s" % (iso_time(), self.me, msg)
        if self.password and bytes(self.password) in line.encode("utf-8", "replace"):
            line = "[%s] [license_supervisor %d] <log line withheld: contained a secret>" % (iso_time(), self.me)
        try:
            sys.stderr.write(line + "\n")
            sys.stderr.flush()
        except OSError:
            pass

    def path(self, name):
        return os.path.join(self.sup_dir, name)

    def write_self(self):
        pairs = [("session_id", self.session_id), ("boot_id", self.boot_id),
                 ("pid", self.me), ("starttime", self.my_start), ("uid", os.getuid()),
                 ("exe", self.my_exe or ""), ("state", self.state), ("reason", self.reason),
                 ("updated_at", iso_time()), ("max_lifetime_sec", self.max_lifetime),
                 ("secret_scan", self.secret_scan)]
        for k in sorted(self.info):
            pairs.append((k, self.info[k]))
        write_kv(self.path("self"), pairs)

    def write_heartbeat(self):
        write_kv(self.path("heartbeat"), [("session_id", self.session_id), ("boot_id", self.boot_id),
                                          ("pid", self.me), ("starttime", self.my_start),
                                          ("state", self.state), ("heartbeat_at", now_epoch())])
        self.last_heartbeat = time.monotonic()

    def write_tracked(self):
        # 終了済みの記録も削除しない（cleanup の整合性の確認・停止結果との照合に使う）
        entries = [self.tracked[k] for k in self.order]
        write_kv(self.path("tracked"), tracked_pairs(self.session_id, self.boot_id,
                                                     {"pid": self.me, "starttime": self.my_start}, entries))
        size = -1
        try:
            size = os.path.getsize(self.path("tracked"))
        except OSError:
            pass
        if (len(entries) > TRACKED_COUNT_MAX or size > TRACKED_FILE_MAX) and not self.unreadable_logged:
            # 記録は続ける。読む側は不正として扱い、cleanup は 88（手動確認）になる。隠さずに記録する
            self.unreadable_logged = True
            self.info["tracked_limit"] = "unreadable:count=%d,size=%d" % (len(entries), size)
            self.log("TRACKED RECORD TOO LARGE: count=%d size=%d (readers accept count<=%d size<=%d); "
                     "records are kept, cleanup will require manual confirmation" % (
                         len(entries), size, TRACKED_COUNT_MAX, TRACKED_FILE_MAX))
            self.write_self()

    def check_tracked_limit(self):
        """追跡記録の件数の上限（新しいジョブの拒否・実行中のジョブの停止）。記録は削除しない。"""
        n = len(self.order)
        if n >= self.tracked_hard_limit and self.limit_state != "hard_limit":
            self.limit_state = "hard_limit"
            if not self.info.get("tracked_limit", "").startswith("unreadable"):
                self.info["tracked_limit"] = "hard_limit_reached:%d" % n
            self.log("tracked record limit: count=%d reached the hard limit %d; new Unity CLI jobs are refused and "
                     "a running job is stopped (records are kept)" % (n, self.tracked_hard_limit))
            self.write_self()
        elif n >= self.tracked_job_limit and self.limit_state == "":
            self.limit_state = "job_limit"
            self.info["tracked_limit"] = "job_limit_reached:%d" % n
            self.log("tracked record limit: count=%d reached %d; new Unity CLI jobs are refused (records are kept, "
                     "cleanup is still possible)" % (n, self.tracked_job_limit))
            self.write_self()
        if self.limit_state == "hard_limit" and self.job is not None and not self.job.final \
                and self.job.state != "terminating":
            self.terminate_job("tracked_limit")

    # --- 追跡（8.3） ---------------------------------------------------------

    def reap(self):
        changed = False
        while True:
            try:
                pid, status = os.waitpid(-1, os.WNOHANG)
            except ChildProcessError:
                break
            if pid == 0:
                break
            self.spawned.discard(pid)
            k = self.cur.get(pid)
            e = self.tracked.get(k) if k is not None else None
            if e is not None and e["state"] == "running":
                e["state"] = "exited"
                e["exit_status"] = status
                close_fd(e.pop("pidfd", None))
                self.log("tracked pid=%d role=%s exited (status=%d)" % (pid, e["role"], status))
                changed = True
        for e in self.tracked.values():
            fd = e.get("pidfd")
            if e["state"] == "running" and fd is None:
                # pidfd のない記録（追跡不能）: 存在しない、または starttime が記録と異なれば終了したとみなす。
                # starttime を取得できなかった記録は、PID が存在する限り終了とみなさない（安全側）
                try:
                    st = read_stat(e["pid"])
                except Unreadable:
                    continue
                if st is None or st["state"] in ("Z", "X") or (e["starttime"] >= 0 and st["starttime"] != e["starttime"]):
                    if st is not None and st["state"] in ("Z", "X"):
                        continue  # 子のゾンビは次の waitpid で回収する（回収後に存在しなくなる）
                    e["state"] = "exited"
                    self.log("untrackable pid=%d exited" % e["pid"])
                    changed = True
                continue
            if e["state"] == "running" and fd is not None and pidfd_exited(fd, 0):
                # 子でないプロセスはここで終了を確認する（子なら次の reap で回収する）
                st = None
                try:
                    st = read_stat(e["pid"])
                except Unreadable:
                    pass
                if st is None or st["starttime"] != e["starttime"]:
                    e["state"] = "exited"
                    close_fd(e.pop("pidfd", None))
                    changed = True
        return changed

    def role_for(self, exe, pid):
        base = os.path.basename(exe) if exe else ""
        if self.context == "dbus" and base == "dbus-daemon":
            return "dbus-daemon"
        if self.context == "keyring" and base == "gnome-keyring-daemon":
            return "gnome-keyring-daemon"
        if self.job is not None and pid == self.job.pid and not self.job.cli_exited:
            return "unity-cli"
        # 認証ブローカー: 引数に --internal-auth-broker-serve を持つ子孫（引数は判定にだけ使い、記録しない）。
        # 役割は停止の順序と報告に使う。所有の根拠は起動時からの追跡であり、役割ではない
        if read_cmdline_has(pid, BROKER_FLAG):
            return "broker"
        return "other"

    def add_entry(self, entry):
        key = self.next_key
        self.next_key += 1
        self.tracked[key] = entry
        self.order.append(key)
        self.cur[entry["pid"]] = key
        return key

    def scan(self):
        """自身の子孫で未記録のものを記録する（起動時から追跡。親子関係が自身につながっていることを確認済み）。

        識別情報・pidfd を取得できなかった子孫も、取得できた範囲（PID・starttime など）で「追跡不能」（role untrackable、
        identified=no）として記録する。追跡不能なプロセスにはシグナルを送らず、終了を確認できるまで後片付けを完了としない。
        記録済みの PID でも、その記録が終了済み、または starttime が異なる（PID の再利用）場合は、新しいプロセスとして記録する。"""
        changed = False
        for pid in sorted(descendants(self.me)):
            if pid in self.runner.active:
                continue
            k = self.cur.get(pid)
            if k is not None:
                e = self.tracked[k]
                if e["state"] == "running":
                    if e["starttime"] < 0:
                        continue   # starttime を記録できなかった追跡不能な記録（PID が存在する限り同じものとみなす。安全側）
                    try:
                        st = read_stat(pid)
                    except Unreadable:
                        continue
                    if st is None or st["starttime"] == e["starttime"]:
                        continue
                    # 記録したプロセスは終了し、同じ PID が新しい子孫に再利用された
                    e["state"] = "exited"
                    close_fd(e.pop("pidfd", None))
                    self.log("tracked pid=%d starttime=%d exited; pid reused by a new descendant" % (pid, e["starttime"]))
                    changed = True
            changed = self.record_pid(pid) or changed
        return changed

    def record_pid(self, pid, spawned=False):
        """子孫 1 つを記録する。記録した場合 True。

        記録の手順（8.9）:
          1. 識別情報（PID・starttime・uid・boot_id・ppid・sid・pgid）を読む。exe は独立に読み、状態を exe_state とする
          2. 監視プロセスの開始前に作られたもの・exe の状態が ok/unreadable 以外のものは、追跡不能として記録する
             （シグナルを送らない）。exe を読めない（EACCES・EPERM）ものは、さらに uid・euid が監視プロセスと同じ
             ことを必須とする
          3. pidfd を取得し、取得後に識別情報を読み直して 1 と一致することを確認する（exe を読めたものは exe も一致）
          4. 取得後に読んだ親子関係で所有関係を確認する（owner_of: 直接の子・subreaper として引き取った子・
             監視プロセスまで親をたどれる子孫）
          5. 最後に pidfd が終了していないことを確認する（3〜4 で読んだ /proc が pidfd のプロセスのものであること）
          3〜5 のいずれかを確認できなければ、PID・starttime の変化がない範囲で短い間隔で数回やり直し、それでも
          確認できなければ追跡不能として記録する。exe を読めないことは、停止の許可を緩める理由にしない:
          exe を読めないプロセスの停止は、監視プロセスが記録時から保持している pidfd でだけ行う（supervisor_only）。"""
        comm = read_comm(pid)
        ident, why = None, None
        try:
            if comm is not None and comm in Opts.untrackable_comms:
                raise Unreadable("test: identity unreadable")
            ident = identity(pid, self.boot_id)
        except Unreadable as e:
            why = "identity unreadable (%s)" % e
        if ident is None and why is None:
            return False  # 既に存在しない
        if ident is not None and ident["state"] in ("Z", "X"):
            return False  # 終了済み（回収は reap）
        fd, owner = None, None
        if ident is not None and why is None:
            if ident["starttime"] < self.my_start:
                why = "starts before supervisor"
            elif ident["exe_state"] not in ("ok", "unreadable"):
                why = "exe %s" % ident["exe_state"]
            elif ident["exe_state"] == "unreadable" and (ident["uid"], ident["euid"]) != (os.getuid(), os.geteuid()):
                why = "exe unreadable and uid/euid differ from supervisor"
            else:
                fd, status, why2, ident, owner = self.open_owned(pid, comm, ident, spawned)
                if status == "gone":
                    return False
                if fd is None:
                    why = why2
        if why is not None:
            entry = self.partial_identity(pid, ident)
            if entry is None:
                return False
            entry.update({"role": "untrackable", "identified": False, "note": why, "state": "running",
                          "recorded_at": iso_time(), "pidfd": None, "owner": "unconfirmed"})
            self.add_entry(entry)
            self.log("UNTRACKABLE descendant pid=%d starttime=%s comm=%s exe=%s: %s (recorded; no signal will be sent)" % (
                pid, entry["starttime"], clean_value(comm or "?"), entry.get("exe_state", "unknown"), why))
            return True
        ident.update({"role": self.role_for(ident["exe"], pid), "identified": True, "note": "", "state": "running",
                      "recorded_at": iso_time(), "pidfd": fd, "pidfd_obtained": True, "owner": owner})
        if ident["exe_state"] == "unreadable":
            ident["note"] = "exe unreadable; ownership, identity and pidfd verified (stop by supervisor only)"
        self.add_entry(ident)
        if ident["exe_state"] == "unreadable":
            self.log("tracked pid=%d role=%s exe=unreadable owner=%s ppid=%d sid=%d pgid=%d starttime=%d uid=%d pidfd=held "
                     "stop=supervisor_only (exe unreadable; ownership, identity and pidfd verified)" % (
                         pid, ident["role"], owner, ident["ppid"], ident["sid"], ident["pgid"], ident["starttime"],
                         ident["uid"]))
        else:
            self.log("tracked pid=%d role=%s exe=%s owner=%s ppid=%d sid=%d pgid=%d starttime=%d pidfd=held" % (
                pid, ident["role"], ident["exe"], owner, ident["ppid"], ident["sid"], ident["pgid"], ident["starttime"]))
        return True

    def open_owned(self, pid, comm, ident, spawned):
        """pidfd を取得し、同一性と所有関係を確認する。(fd, status, why, ident, owner)。

        status: ok / gone / failed。失敗した場合 fd は None で、why に理由を返す。"""
        why = "pidfd not obtained"
        for _attempt in range(6):
            if comm is not None and comm in Opts.pidfd_fail_comms:
                return None, "failed", "pidfd not obtained (test: pidfd_open error)", ident, None
            unreadable = ident["exe_state"] == "unreadable"
            fd, status, reason, now = open_checked(ident, self.boot_id_file, exe_unreadable=unreadable)
            if status == "gone":
                return None, "gone", reason, ident, None
            retry = False
            if fd is None:
                why = "pidfd not obtained (%s)" % reason
                # 識別情報の読み取りと pidfd の取得の間に exec した（実行ファイル・読み取り可否が変わった）
                retry = reason in ("exe mismatch", "exe state changed", "exe unavailable")
            else:
                if (now["uid"], now["euid"]) != (ident["uid"], ident["euid"]):
                    owner, oreason = None, "uid/euid changed"
                else:
                    owner, oreason = owner_of(pid, now, self.me, self.my_start, self.spawned if spawned else ())
                alive = not pidfd_exited(fd, 0)
                if owner is not None and alive:
                    if unreadable or now["exe"] == ident["exe"]:
                        return fd, "ok", "ok", ident, owner
                    oreason = "exe changed"
                close_fd(fd)
                if not alive:
                    return None, "gone", "exited during verification", ident, None
                why = "ownership not confirmed (%s)" % oreason
                # 親の終了・付け替えの途中（祖先の読み取りの間に変化した）などはやり直す
                retry = oreason in ("ancestor gone", "ancestor newer than child (pid reuse)", "exe changed")
            if not retry:
                break
            time.sleep(0.02)
            try:
                again = identity(pid, self.boot_id)
            except Unreadable:
                break
            if again is None or again["state"] in ("Z", "X"):
                return None, "gone", "exited", ident, None
            if again["starttime"] != ident["starttime"] or again["exe_state"] not in ("ok", "unreadable"):
                break
            if again["exe_state"] == "unreadable" and (again["uid"], again["euid"]) != (os.getuid(), os.geteuid()):
                break
            ident = again
        return None, "failed", why, ident, None

    def refresh_exec(self):
        """記録後に exec したプロセス（ラッパーから実体への exec など）の実行ファイル・役割を更新する。

        保持している pidfd が終了を示さず、starttime が記録と一致する場合だけ更新する（同じプロセスであることが確定している）。
        記録後に exe を読めなくなった（dumpable でなくなった）場合は exe_state を unreadable にする（停止の許可は
        supervisor_only になり、監視プロセスの消失後の stop-tracked では停止しない）。最後に読めた exe は記録に残す。"""
        changed = False
        for k in self.order:
            e = self.tracked[k]
            fd = e.get("pidfd")
            if e["state"] != "running" or fd is None or not e.get("identified", True):
                continue
            exe, xs = read_exe_state(e["pid"])
            if xs not in ("ok", "unreadable"):
                continue
            if xs == "ok" and exe == e.get("exe") and e.get("exe_state", "ok") == "ok":
                continue
            if xs == "unreadable" and e.get("exe_state") == "unreadable":
                if e["role"] == "other" and read_cmdline_has(e["pid"], BROKER_FLAG):
                    e["role"] = "broker"
                    self.log("tracked pid=%d (exe unreadable) role=broker" % e["pid"])
                    changed = True
                continue
            try:
                st = read_stat(e["pid"])
            except Unreadable:
                continue
            if st is None or st["starttime"] != e["starttime"] or pidfd_exited(fd, 0):
                continue
            old_role = e["role"]
            if xs == "unreadable":
                e["exe_state"] = "unreadable"
                e["note"] = "exe became unreadable after recording; pidfd held (stop by supervisor only)"
                if old_role == "other" and read_cmdline_has(e["pid"], BROKER_FLAG):
                    e["role"] = "broker"
                self.log("tracked pid=%d exe became unreadable (last known exe=%s) role=%s pidfd=held stop=supervisor_only" % (
                    e["pid"], e.get("exe") or "-", e["role"]))
                changed = True
                continue
            e["exe"] = exe
            e["exe_state"] = "ok"
            if e.get("note", "").startswith("exe "):
                e["note"] = ""
            if old_role == "other" and read_cmdline_has(e["pid"], BROKER_FLAG):
                e["role"] = "broker"
            self.log("tracked pid=%d exec: exe=%s role=%s" % (e["pid"], exe, e["role"]))
            changed = True
        return changed

    def partial_identity(self, pid, ident):
        """識別情報が揃わない子孫について、取得できた範囲の情報を返す（取得できない項目は -1・空）。存在しなければ None。"""
        if ident is not None:
            e = dict(ident)
            e["exe"] = e.get("exe") or None
            return e
        st = None
        try:
            st = read_stat(pid)
        except Unreadable:
            st = None
        if st is None and not os.path.exists("/proc/%d" % pid):
            return None
        uid = -1
        try:
            u = read_uid(pid)
            if u:
                uid = u[0]
        except Unreadable:
            pass
        return {"pid": pid, "starttime": st["starttime"] if st else -1, "boot_id": self.boot_id,
                "uid": uid, "euid": uid, "exe": None, "exe_state": "unknown",
                "ppid": st["ppid"] if st else -1, "sid": st["sid"] if st else -1, "pgid": st["pgid"] if st else -1,
                "comm": st["comm"] if st else "", "state": st["state"] if st else "?"}

    def tick(self):
        changed = self.reap()
        changed = self.scan() or changed
        changed = self.refresh_exec() or changed
        if changed:
            self.write_tracked()
            self.check_tracked_limit()
        self.poll_job()
        self.drain()
        if time.monotonic() - self.last_heartbeat >= HEARTBEAT_INTERVAL:
            self.write_heartbeat()

    def running(self, role):
        return [self.tracked[k]["pid"] for k in self.order
                if self.tracked[k]["role"] == role and self.tracked[k]["state"] == "running"]

    def entry_of(self, pid):
        return self.tracked[self.cur[pid]]

    # --- デーモンの起動 ------------------------------------------------------

    def launch(self, name, argv, env, stdin_data=None):
        """--fork 型のデーモンの起動元を実行し、終了を待つ（10 秒）。(rc, stdout_lines, stderr_diag)。"""
        out_path = self.path(name + ".stdout")
        err_path = self.path(name + ".stderr")
        out_fd = os.open(out_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_CLOEXEC | os.O_NOFOLLOW, 0o600)
        err_fd = os.open(err_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_CLOEXEC | os.O_NOFOLLOW, 0o600)
        try:
            proc = subprocess.Popen(argv, env=env,
                                    stdin=subprocess.PIPE if stdin_data is not None else subprocess.DEVNULL,
                                    stdout=out_fd, stderr=err_fd, close_fds=True, start_new_session=True)
        finally:
            os.close(out_fd)
            os.close(err_fd)
        self.runner.active.add(proc.pid)
        fd = pidfd_open(proc.pid)
        self.log("started %s launcher pid=%d" % (name, proc.pid))
        rc = None
        try:
            if stdin_data is not None:
                try:
                    proc.stdin.write(stdin_data)
                except BrokenPipeError:
                    pass
                finally:
                    proc.stdin.close()
            deadline = time.monotonic() + TIMEOUT_DAEMON_START
            while time.monotonic() < deadline:
                rc = proc.poll()
                if rc is not None:
                    break
                time.sleep(0.05)
            if rc is None:
                self.log("%s launcher did not exit within %.0fs -> SIGTERM" % (name, TIMEOUT_DAEMON_START))
                try:
                    signal.pidfd_send_signal(fd, signal.SIGTERM)
                except OSError:
                    pass
                if pidfd_exited(fd, 5.0):
                    proc.poll()
        finally:
            close_fd(fd)
            if proc.returncode is not None:
                self.runner.active.discard(proc.pid)
            # 終了しない起動元は追跡対象（other）として後片付けで扱う
        lines = []
        deadline = time.monotonic() + 2.0
        while True:
            try:
                with open(out_path, "rb") as fp:
                    lines = [x for x in fp.read(4096).decode("utf-8", "replace").splitlines() if x.strip()]
            except OSError:
                lines = []
            if rc != 0 or len(lines) >= (2 if name == "dbus-daemon" else 1) or time.monotonic() >= deadline:
                break
            time.sleep(0.05)
        try:
            with open(err_path, "rb") as fp:
                err = fp.read(8192)
        except OSError:
            err = b""
        return rc, lines, diag_stderr(err)

    def start_dbus(self):
        sock = os.path.join(self.iso, "runtime", "bus")
        want = "unix:path=" + sock
        env = base_env()
        env["XDG_RUNTIME_DIR"] = os.path.join(self.iso, "runtime")
        env["XDG_DATA_HOME"] = os.path.join(self.iso, "data")
        self.context = "dbus"
        try:
            rc, lines, err = self.launch("dbus-daemon", [self.tools["dbus-daemon"], "--session", "--fork",
                                                         "--print-address=1", "--print-pid=1", "--address=" + want], env)
            self.tick()
        finally:
            self.context = None
        addr = lines[0].strip() if lines and DBUS_ADDRESS_RE.match(lines[0].strip()) else ""
        printed_pid = int(lines[1].strip()) if len(lines) >= 2 and lines[1].strip().isdigit() else None
        tracked = self.running("dbus-daemon")
        self.log("dbus-daemon launcher rc=%s address_ok=%s printed_pid=%s tracked=%s stderr=%s" % (
            rc, addr == want or addr.startswith(want + ","), printed_pid, tracked, err))
        if rc != 0:
            raise StartFailure("dbus_start_failed", "launcher rc=%s %s" % (rc, err))
        if not (addr == want or addr.startswith(want + ",")):
            raise StartFailure("dbus_address_mismatch", "printed address is not the isolated socket")
        if len(tracked) != 1 or printed_pid != tracked[0]:
            raise StartFailure("dbus_tracking_failed", "tracked=%s printed_pid=%s" % (tracked, printed_pid))
        dpid = tracked[0]
        e = self.entry_of(dpid)
        if e["ppid"] != self.me or e.get("pidfd") is None:
            raise StartFailure("dbus_tracking_failed", "dbus-daemon not adopted by supervisor or no pidfd")
        # 起動確認（GetId。10 秒）
        out, why = dbus_call(self.runner, self.tools["dbus-send"], want, "GetId")
        if out is None:
            raise StartFailure("dbus_start_failed", "GetId failed (%s)" % why)
        self.info.update({"dbus_pid": dpid, "bus_address": want})

    def start_keyring(self):
        ctl = os.path.join(self.iso, "runtime", "keyring")
        bus = self.info["bus_address"]
        env = base_env()
        env["XDG_RUNTIME_DIR"] = os.path.join(self.iso, "runtime")
        env["XDG_DATA_HOME"] = os.path.join(self.iso, "data")
        env["DBUS_SESSION_BUS_ADDRESS"] = bus
        self.password = bytearray(base64.b64encode(os.urandom(32)))
        self.context = "keyring"
        try:
            rc, lines, err = self.launch("gnome-keyring-daemon",
                                         [self.tools["gnome-keyring-daemon"], "--unlock", "--components=secrets",
                                          "--control-directory=" + ctl], env, stdin_data=bytes(self.password))
            self.tick()
        finally:
            self.context = None
        printed = []
        for x in lines:
            k, _, v = x.strip().partition("=")
            if k == "GNOME_KEYRING_CONTROL" and SAFE_PATH_RE.match(v):
                printed.append(v)
        tracked = self.running("gnome-keyring-daemon")
        self.log("gnome-keyring-daemon launcher rc=%s control=%s tracked=%s stderr=%s" % (rc, printed, tracked, err))
        if rc != 0:
            raise StartFailure("keyring_start_failed", "launcher rc=%s %s" % (rc, err))
        if len(tracked) != 1:
            raise StartFailure("keyring_tracking_failed", "tracked=%s" % tracked)
        kpid = tracked[0]
        e = self.entry_of(kpid)
        if e["ppid"] != self.me or e.get("pidfd") is None:
            raise StartFailure("keyring_tracking_failed", "keyring not adopted by supervisor or no pidfd")
        if printed not in ([], [ctl]):
            raise StartFailure("keyring_control_mismatch", "printed control directory is not the isolated one")
        # 起動確認: 専用 D-Bus 上の org.freedesktop.secrets の所有者（10 秒）
        deadline = time.monotonic() + TIMEOUT_DAEMON_START
        owner = {}
        while time.monotonic() < deadline:
            owner = secrets_owner(self.runner, self.tools["dbus-send"], bus)
            if owner.get("pid"):
                break
            time.sleep(0.3)
            self.tick()
        if owner.get("pid") and owner.get("pid") != kpid:
            raise StartFailure("secrets_owner_mismatch",
                               "org.freedesktop.secrets owner=%s tracked=%d" % (owner.get("pid"), kpid))
        if owner.get("pid") != kpid:
            raise StartFailure("keyring_start_failed", "org.freedesktop.secrets owner=%s tracked=%d" % (owner.get("pid"), kpid))
        self.info.update({"keyring_pid": kpid, "control_dir": ctl})

    def scan_secret_in_procs(self):
        if not self.password:
            return 0
        s = bytes(self.password)
        hits = 0
        for pid in all_pids():
            for f in ("cmdline", "environ"):
                try:
                    with open("/proc/%d/%s" % (pid, f), "rb") as fp:
                        if s in fp.read():
                            hits += 1
                except OSError:
                    pass
        return hits

    def scan_secret_in_files(self, roots):
        if not self.password:
            return 0
        s = bytes(self.password)
        hits = 0
        for root in roots:
            if not root or not os.path.isdir(root):
                continue
            for dp, dns, fns in os.walk(root):
                for fn in fns:
                    p = os.path.join(dp, fn)
                    try:
                        if not stat.S_ISREG(os.lstat(p).st_mode):
                            continue
                        with open(p, "rb") as fp:
                            if s in fp.read(16 << 20):
                                hits += 1
                    except OSError:
                        pass
        return hits

    # --- 停止（7.7・8.5） ----------------------------------------------------

    def stop_all(self, reason, request_id):
        self.state = "stopping"
        self.write_self()
        self.write_heartbeat()
        self.log("stop: start (reason=%s)" % reason)
        if self.job is not None and not self.job.final:
            self.job.final_reason = "stop"
            self.log("stop: Unity CLI job %s attempt=%s is running; it is stopped first" % (self.job.kind, self.job.attempt))
        results = {"stopped": [], "not_exited": [], "unidentified": [], "already_exited": []}
        # 停止の順序（7.7）: Unity CLI → 認証ブローカー → その他 → キーリング → D-Bus。
        #   ブローカーを起動・再起動し得るのは実行中の Unity CLI のため、先に CLI を止めて終了を待ち、その後に子孫を
        #   走査し直してから（CLI の終了処理の間に起動・再生成されたブローカーも記録してから）ブローカーを止める。
        #   各段の後に走査し直し、前の段の役割のプロセスが新たに現れた場合はその段に戻る（戻る回数には上限を設ける）。
        levels = [("unity-cli",), ("broker",), ("other",), ("gnome-keyring-daemon",), ("dbus-daemon",)]
        attempted = set()     # SIGTERM を送った・識別できなかった・既に終了していた記録（再送しない）
        back_rounds = 0
        passes = 0
        capped = False
        i = 0
        while i < len(levels):
            self.reap()
            self.scan()
            self.refresh_exec()
            self.write_tracked()
            pending = [k for k in self.order if self.tracked[k]["state"] == "running" and k not in attempted]
            earlier = [j for j in range(i) if any(self.tracked[k]["role"] in levels[j] for k in pending)]
            if earlier and not capped:
                back_rounds += 1
                self.log("stop: new %s process(es) appeared after stopping later stages; going back (round %d)" % (
                    levels[earlier[0]][0], back_rounds))
                i = earlier[0]
            keys = [k for k in pending if self.tracked[k]["role"] in levels[i]]
            if not keys:
                i += 1
                continue
            signalled = []
            for k in keys:
                attempted.add(k)
                r = self.term_one(k)
                if r == "signalled":
                    signalled.append(k)
                elif r == "gone":
                    results["already_exited"].append(k)
                elif r == "unidentified" and k not in results["unidentified"]:
                    results["unidentified"].append(k)
            if signalled:
                self.wait_exit(signalled)
                for k in signalled:
                    e = self.tracked[k]
                    if e["state"] == "running":
                        results["not_exited"].append(k)
                        e["result"] = "not_exited_after_sigterm"
                    else:
                        results["stopped"].append(k)
                        e["result"] = "stopped"
            self.poll_job()
            passes += 1
            if not capped and (back_rounds >= STOP_RESCAN_ROUNDS or passes >= STOP_RESCAN_ROUNDS * len(levels)):
                capped = True
                self.log("stop: processes keep appearing (rescan limit reached); the remaining stages are signalled once "
                         "and anything still running is reported")
            if capped:
                i += 1
            # capped でなければ同じ段をもう一度確認する（同じ役割のプロセスが新たに現れていれば、それも止める）
        self.reap()
        self.scan()
        # 追跡不能なプロセスにはシグナルを送らない。他のプロセスの停止に伴って終了するかを猶予の間だけ待つ
        untrackable = [k for k in self.order if self.tracked[k]["role"] == "untrackable"]
        deadline = time.monotonic() + self.term_wait
        while any(self.tracked[k]["state"] == "running" for k in untrackable) and time.monotonic() < deadline:
            time.sleep(0.1)
            self.reap()
        for k in untrackable:
            self.tracked[k]["result"] = "exited" if self.tracked[k]["state"] != "running" else "untrackable_still_running"
        self.poll_job()
        self.finish_job_on_stop()
        self.close_job_fds()
        for e in self.tracked.values():
            close_fd(e.pop("pidfd", None))
        live = [k for k in self.order if self.tracked[k]["state"] == "running"]
        untrackable_live = [k for k in untrackable if self.tracked[k]["state"] == "running"]
        complete = not live and not self.runner.unfinished
        file_hits = self.scan_secret_in_files([self.iso, self.a.log_dir])
        if file_hits:
            self.secret_scan = "files_hit=%d" % file_hits
        self.forget_password()
        self.write_tracked()

        def fmt(keys):
            return ",".join("%d:%s" % (self.tracked[k]["pid"], self.tracked[k]["role"]) for k in keys) or "-"
        pairs = [("session_id", self.session_id), ("boot_id", self.boot_id),
                 ("request_id", request_id or ""), ("reason", reason),
                 ("result", "complete" if complete else "incomplete"),
                 ("tracked_count", len(self.order)),
                 ("stopped", fmt(results["stopped"])),
                 ("not_exited", fmt(results["not_exited"])),
                 ("unidentified", fmt(results["unidentified"])),
                 ("untrackable", fmt(untrackable)),
                 ("untrackable_running", fmt(untrackable_live)),
                 ("unfinished_commands", ",".join(str(p) for p, _ in self.runner.unfinished) or "-"),
                 ("sigkill_sent", "no"), ("finished_at", iso_time())]
        write_kv(self.path("stop-result"), pairs)
        self.state = "stopped" if complete else "stop_incomplete"
        self.write_self()
        self.write_heartbeat()
        for k in results["not_exited"]:
            self.log("stop: pid=%d (%s) did not exit within %.0fs after SIGTERM; SIGKILL is not sent" % (
                self.tracked[k]["pid"], self.tracked[k]["role"], self.term_wait))
        for k in results["unidentified"]:
            self.log("stop: pid=%d (%s) could not be identified; no signal sent" % (self.tracked[k]["pid"], self.tracked[k]["role"]))
        for k in untrackable_live:
            self.log("stop: untrackable pid=%d is still running; no signal sent" % self.tracked[k]["pid"])
        self.log("stop: end result=%s" % ("complete" if complete else "incomplete"))
        return complete

    def term_one(self, key):
        """識別情報を再確認してから、保持している pidfd で SIGTERM を送る。

        exe を読めたプロセス: 記録時から保持している pidfd で、starttime・uid・boot_id・exe が記録と一致することを
          確認する（従来どおり）。
        exe を読めないプロセス（記録時、または記録後に読めなくなった）: 停止の許可が supervisor_only の記録だけを
          対象とし、記録時から保持している同じ pidfd で、starttime・uid・boot_id が記録と一致し、所有関係（自身の子孫）
          を改めて確認できた場合だけ送る。確認の後に pidfd が終了していないことを確かめ、読んだ /proc が pidfd の
          プロセスのものであることを保証する。名前・引数・SID・PGID の一致だけでは送らない。"""
        e = self.tracked[key]
        pid = e["pid"]
        fd = e.get("pidfd")
        cls = entry_class(e)
        if fd is None or cls["stop"] == "none":
            e["result"] = "unidentified"
            return "unidentified"
        if pidfd_exited(fd, 0):
            self.reap()
            if e["state"] != "running":
                e["result"] = "exited"
                return "gone"
        try:
            cur_boot = read_boot_id(self.boot_id_file)
            now = identity(pid, cur_boot)
        except (Unreadable, OSError, ValueError):
            e["result"] = "unidentified"
            return "unidentified"
        if now is not None and now["state"] in ("Z", "X"):
            self.reap()
            e["result"] = "exited"
            return "gone"
        why = verify_core(e, now, cur_boot)
        exe_unreadable = False
        if why is None:
            if now["exe_state"] == "ok" and e.get("exe") and cls["exe_state"] == "ok":
                if now["exe"] != e["exe"]:
                    why = "exe mismatch"
            elif now["exe_state"] == "unreadable" and (now["uid"], now["euid"]) == (os.getuid(), os.geteuid()):
                # 記録時、または記録後に exe を読めなくなった。所有関係を改めて確認する
                exe_unreadable = True
                owner, oreason = owner_of(pid, now, self.me, self.my_start, self.spawned)
                if owner is None:
                    why = "ownership not confirmed (%s)" % oreason
                elif cls["exe_state"] != "unreadable":
                    e["exe_state"] = "unreadable"
            elif now["exe_state"] == "ok" and cls["exe_state"] == "unreadable":
                # exe を読めなかった記録のプロセスが exec した（同じ pidfd・starttime）。所有関係を改めて確認する
                owner, oreason = owner_of(pid, now, self.me, self.my_start, self.spawned)
                if owner is None:
                    why = "ownership not confirmed (%s)" % oreason
            else:
                why = "exe unavailable (%s)" % now["exe_state"]
        if why is None and pidfd_exited(fd, 0):
            self.reap()
            e["result"] = "exited"
            return "gone"
        if why is not None:
            # 保持している pidfd は記録したプロセスを指す。識別情報が一致しない場合は送らない
            if pidfd_exited(fd, 0):
                self.reap()
                e["result"] = "exited"
                return "gone"
            e["result"] = "unidentified (%s)" % why
            return "unidentified"
        try:
            signal.pidfd_send_signal(fd, signal.SIGTERM)
        except ProcessLookupError:
            self.reap()
            e["result"] = "exited"
            return "gone"
        except OSError as ex:
            e["result"] = "signal failed (%s)" % errname(ex)
            return "unidentified"
        if exe_unreadable:
            self.log("SIGTERM -> pid=%d role=%s (exe unreadable; identity and ownership re-verified; held pidfd)" % (
                pid, e["role"]))
        else:
            self.log("SIGTERM -> pid=%d role=%s" % (pid, e["role"]))
        return "signalled"

    def wait_exit(self, keys):
        deadline = time.monotonic() + self.term_wait
        while True:
            self.reap()
            for k in keys:
                e = self.tracked[k]
                pid = e["pid"]
                fd = e.get("pidfd")
                if e["state"] == "running" and fd is not None and pidfd_exited(fd, 0):
                    try:
                        st = read_stat(pid)
                    except Unreadable:
                        st = {"starttime": e["starttime"], "state": "R"}
                    if st is None or st["starttime"] != e["starttime"] or st["state"] in ("Z", "X"):
                        if st is not None and st["state"] in ("Z", "X"):
                            self.reap()
                        if e["state"] == "running":
                            e["state"] = "exited"
                            close_fd(e.pop("pidfd", None))
            if all(self.tracked[k]["state"] != "running" for k in keys):
                return
            if time.monotonic() >= deadline:
                return
            time.sleep(0.1)

    # --- Unity CLI のジョブ（7.4・7.5） ----------------------------------------
    #   CLI は監視プロセスの直接の子として起動し、起動直後に pidfd と識別情報を記録する（role unity-cli）。
    #   終了コードは reap()（waitpid）で受け取る。出力はパイプで受け取り、主ループの中でノンブロッキングに読む
    #   （CLI の完了を待つ間も、子孫の走査・heartbeat・依頼の確認は止まらない）。
    #   タイムアウト・中止では、識別情報を再確認してから pidfd で SIGTERM だけを送る（SIGKILL は送らない）。

    def job_busy(self):
        """新しいジョブを受け付けられない理由（なければ None）。"""
        if self.job is not None and not self.job.final:
            return "job_running"
        if self.running("unity-cli"):
            return "previous_cli_still_running"
        if len(self.order) >= self.tracked_job_limit or self.limit_state:
            return "tracked_limit"
        return None

    def start_job(self, kind, attempt, request_id):
        """ジョブを開始する。(accepted, reason)。"""
        if self.state != "ready":
            return False, "supervisor_not_ready"
        busy = self.job_busy()
        if busy:
            return False, busy
        cli = self.unity_cli
        if not cli or not os.path.isabs(cli) or not os.path.isfile(cli) or not os.access(cli, os.X_OK):
            return False, "unity_cli_missing"
        if not self.info.get("bus_address"):
            return False, "no_private_bus"
        job = CliJob(kind, attempt, request_id)
        if kind == "login":
            for name in ("url", "messages"):
                try:
                    os.unlink(os.path.join(self.iso, "login", name))
                except FileNotFoundError:
                    pass
        else:
            try:
                os.unlink(os.path.join(self.iso, "login", "messages"))
            except FileNotFoundError:
                pass
        # 専用 D-Bus のアドレスだけを変更する。HOME・XDG_* は変更しない（6.3）
        env = client_env(self.info["bus_address"])
        self.job = job
        self.context = "cli"
        try:
            proc = subprocess.Popen([cli] + list(JOB_ARGS[kind]), env=env, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, close_fds=True)
        except OSError as e:
            self.context = None
            job.state = "exited"
            job.exit_code = 127
            job.cli_exited = True
            job.reason = "spawn_failed"
            job.finished_at = now_epoch()
            self.write_job_result()
            self.log("job %s attempt=%s: spawn failed (%s)" % (kind, attempt, errname(e)))
            return True, "spawn_failed"
        job.proc = proc
        job.pid = proc.pid
        # Popen は exec の成功を確認してから戻る。未回収の直接の子のため、PID の再利用はない
        self.spawned.add(proc.pid)
        recorded = self.record_pid(proc.pid, spawned=True)
        self.context = None
        k = self.cur.get(proc.pid)
        if recorded and k is not None:
            e = self.tracked[k]
            job.key = k
            job.starttime = e["starttime"]
            if e["role"] != "unity-cli" and e.get("identified", True):
                e["role"] = "unity-cli"
        self.write_tracked()
        for f in (proc.stdout, proc.stderr):
            fd = f.fileno()
            self.pipe_files[fd] = f
            os.set_blocking(fd, False)
            job.fds.append(fd)
            job.bufs[fd] = bytearray()
        self.log("job %s attempt=%s: started unity-cli pid=%d starttime=%s tracked=%s" % (
            kind, attempt, proc.pid, job.starttime, "yes" if job.key is not None else "no"))
        if job.key is None or not self.tracked[job.key].get("identified", True):
            # 識別情報を記録できない CLI は停止できないため、結果を確定させずに報告する（シグナルは送らない）
            job.reason = "cli_untrackable"
        self.write_job_result()
        return True, "started"

    def write_job_result(self, force=True):
        job = self.job
        if job is None:
            return
        pairs = [("session_id", self.session_id), ("boot_id", self.boot_id), ("job", job.kind),
                 ("attempt", job.attempt), ("request_id", job.request_id),
                 ("supervisor_pid", self.me), ("supervisor_starttime", self.my_start),
                 ("cli_pid", job.pid or ""), ("cli_starttime", job.starttime if job.starttime is not None else ""),
                 ("state", job.state), ("reason", job.reason),
                 ("exit_code", job.exit_code if job.state == "exited" and job.exit_code is not None else ""),
                 ("cli_exited", "yes" if job.cli_exited else "no"),
                 ("started_at", job.started_at), ("url_issued", "yes" if job.url_at else "no"),
                 ("url_at", job.url_at or ""), ("deadline", job.deadline_at or ""),
                 ("finished_at", job.finished_at or ""), ("heartbeat_at", now_epoch()),
                 ("messages", len(job.messages))]
        if job.kind == "status":
            pairs += [("personal", "yes" if job.personal else "no"),
                      ("assigned", "yes" if (job.assigned and not job.not_assigned) else "no")]
        write_kv(self.path(JOB_RESULT[job.kind]), pairs)
        job.last_write = time.monotonic()

    def write_login_file(self, name, text):
        write_private(os.path.join(self.iso, "login", name), text)

    def job_line(self, raw):
        job = self.job
        text = raw.decode("utf-8", "replace")
        if job.kind == "login" and job.url_at is None:
            m = URL_RE.search(ANSI_RE.sub("", text))
            if m:
                job.url_mono = time.monotonic()
                job.url_at = now_epoch()
                job.deadline_mono = job.url_mono + self.job_limits["login"]
                job.deadline_at = job.url_at + int(round(self.job_limits["login"]))
                # 発行時刻・期限を結果ファイルに書いてから、URL だけを login/url（0600、原子的な置き換え）に書く。
                # URL はログ・結果ファイルには書かない
                self.write_job_result()
                self.write_login_file("url", m.group(0) + "\n")
                self.log("job login attempt=%s: sign-in URL issued (not logged); deadline in %.0fs" % (
                    job.attempt, self.job_limits["login"]))
                return
        if job.kind == "status":
            t = ANSI_RE.sub("", text)
            if "Unity Personal" in t:
                job.personal = True
            if re.search(r"(?i)\b(not|un)[ -]?assigned\b", t):
                job.not_assigned = True
            elif re.search(r"\bAssigned\b", t):
                job.assigned = True
        msg = filter_cli_line(text)
        if msg is not None and len(job.messages) < MSG_MAX_LINES:
            job.messages.append(msg)
            self.write_login_file("messages", "".join(m + "\n" for m in job.messages))

    def read_job_output(self, final=False):
        job = self.job
        if job is None or not job.fds:
            return
        for _ in range(16):
            try:
                ready, _, _ = select.select(job.fds, [], [], 0)
            except (OSError, ValueError):
                ready = []
            if not ready:
                break
            for fd in ready:
                try:
                    data = os.read(fd, 65536)
                except BlockingIOError:
                    continue
                except OSError:
                    data = b""
                buf = job.bufs[fd]
                if not data:
                    if buf:
                        self.job_line(bytes(buf))
                        del buf[:]
                    job.fds.remove(fd)
                    self.close_pipe(fd)
                    continue
                buf.extend(data)
                while True:
                    i = buf.find(b"\n")
                    if i < 0:
                        break
                    line = bytes(buf[:i])
                    del buf[:i + 1]
                    self.job_line(line)
                if len(buf) > LINE_MAX:
                    self.job_line(bytes(buf))
                    del buf[:]
            if not job.fds:
                break
        if final:
            for fd, buf in job.bufs.items():
                if buf:
                    self.job_line(bytes(buf))
                    del buf[:]

    def terminate_job(self, reason):
        job = self.job
        if job is None or job.final or job.state == "terminating":
            return
        job.final_reason = job.final_reason or reason
        job.reason = reason
        job.state = "terminating"
        job.term_mono = time.monotonic()
        if job.key is None or not self.tracked[job.key].get("identified", True):
            self.log("job %s attempt=%s: %s, but the CLI could not be identified; no signal sent" % (job.kind, job.attempt, reason))
        else:
            r = self.term_one(job.key)
            self.log("job %s attempt=%s: %s -> SIGTERM %s" % (job.kind, job.attempt, reason, r))
        self.write_job_result()

    def poll_job(self):
        job = self.job
        if job is None:
            return
        if job.final:
            if time.monotonic() - job.last_write >= HEARTBEAT_INTERVAL and not job.cli_exited:
                # 期限切れの後も CLI が終了しない場合、終了を確認できたら記録を更新する
                if job.key is not None and self.tracked[job.key]["state"] != "running":
                    job.cli_exited = True
                    self.log("job %s attempt=%s: CLI exited after the result was finalized" % (job.kind, job.attempt))
                    self.write_job_result()
                else:
                    job.last_write = time.monotonic()
            return
        self.read_job_output()
        now = time.monotonic()
        e = self.tracked.get(job.key) if job.key is not None else None
        if e is not None and e["state"] != "running":
            job.cli_exited = True
            status = e.get("exit_status")
            code = os.waitstatus_to_exitcode(status) if status is not None else None
            if job.proc is not None:
                job.proc.returncode = code if code is not None else -1   # Popen に回収させない（PID 再利用の誤回収防止）
            self.read_job_output(final=True)
            self.move_fds_to_drain()
            job.finished_at = now_epoch()
            if job.state == "terminating":
                job.state = "cancelled" if job.final_reason in ("cancel_request", "stop") else "timed_out"
                job.reason = job.final_reason
            else:
                job.state = "exited"
                job.exit_code = code
                if code is None:
                    job.reason = "exit_status_unknown"
            self.log("job %s attempt=%s: finished state=%s exit_code=%s" % (
                job.kind, job.attempt, job.state, job.exit_code if job.exit_code is not None else "-"))
            self.write_job_result()
            return
        if job.state == "terminating":
            if now - job.term_mono >= self.term_wait:
                job.state = "cancelled" if job.final_reason in ("cancel_request", "stop") else "timed_out"
                job.reason = job.final_reason + ";not_exited_after_sigterm"
                job.finished_at = now_epoch()
                self.log("job %s attempt=%s: CLI pid=%s did not exit within %.0fs after SIGTERM; SIGKILL is not sent" % (
                    job.kind, job.attempt, job.pid, self.term_wait))
                self.write_job_result()
                return
        elif job.kind == "login" and job.url_mono is None:
            if now - job.started_mono >= self.job_limits["url"]:
                self.terminate_job("url_timeout")
                return
        elif job.kind == "login":
            if now >= job.deadline_mono:
                self.terminate_job("login_timeout")
                return
        elif now - job.started_mono >= self.job_limits[job.kind]:
            self.terminate_job("timeout")
            return
        if now - job.last_write >= HEARTBEAT_INTERVAL:
            self.write_job_result()

    def move_fds_to_drain(self):
        job = self.job
        for fd in list(job.fds):
            self.drain_fds.append(fd)
        job.fds = []

    def drain(self):
        """終了したジョブの出力パイプを読み捨てる（子孫のブローカーが保持していても、書き込みで止まらないように）。"""
        if not self.drain_fds:
            return
        try:
            ready, _, _ = select.select(self.drain_fds, [], [], 0)
        except (OSError, ValueError):
            return
        for fd in ready:
            try:
                data = os.read(fd, 65536)
            except BlockingIOError:
                continue
            except OSError:
                data = b""
            if not data:
                self.drain_fds.remove(fd)
                self.close_pipe(fd)

    def close_pipe(self, fd):
        f = self.pipe_files.pop(fd, None)
        if f is not None:
            try:
                f.close()
            except OSError:
                pass

    def close_job_fds(self):
        if self.job is not None:
            for fd in self.job.fds:
                self.close_pipe(fd)
            self.job.fds = []
        for fd in self.drain_fds:
            self.close_pipe(fd)
        self.drain_fds = []

    def finish_job_on_stop(self):
        job = self.job
        if job is None or job.final:
            return
        e = self.tracked.get(job.key) if job.key is not None else None
        job.cli_exited = e is None or e["state"] != "running"
        job.state = "cancelled"
        job.reason = "stop" if job.cli_exited else "stop;not_exited_after_sigterm"
        job.finished_at = now_epoch()
        if job.proc is not None and job.cli_exited and job.proc.returncode is None:
            job.proc.returncode = -1
        self.write_job_result()

    def forget_password(self):
        if self.password is not None:
            for i in range(len(self.password)):
                self.password[i] = 0
            self.password = None

    # --- 依頼の受け付け ------------------------------------------------------

    def check_request(self):
        try:
            req = read_kv(self.path("request"))
        except FileNotFoundError:
            return None
        except (OSError, InvalidFile) as e:
            self.log("request ignored: %s" % e)
            return None
        rid = req.get("request_id", "")
        if rid in self.handled_requests:
            return None
        self.handled_requests.add(rid)
        if req.get("session_id") != self.session_id or req.get("boot_id") != self.boot_id or not REQUEST_ID_RE.match(rid):
            self.log("request ignored: session_id/boot_id/request_id mismatch")
            return None
        action = req.get("action")
        if action == "stop":
            return req
        if action not in ("login", "activate", "status", "cancel"):
            self.log("request ignored: unsupported action")
            return None
        if not re.match(r"^[1-9][0-9]{0,2}$", req.get("attempt", "")):
            self.respond(req, False, "invalid_attempt")
            return None
        if action == "cancel" and req.get("job") not in JOB_ARGS:
            self.respond(req, False, "invalid_job")
            return None
        return req

    def respond(self, req, accepted, reason):
        write_kv(self.path("response"), [("session_id", self.session_id), ("boot_id", self.boot_id),
                                         ("request_id", req.get("request_id", "")), ("action", req.get("action", "")),
                                         ("job", req.get("job", req.get("action", ""))),
                                         ("attempt", req.get("attempt", "")),
                                         ("accepted", "yes" if accepted else "no"), ("reason", reason),
                                         ("responded_at", iso_time())])
        self.log("request %s %s attempt=%s: %s (%s)" % (req.get("request_id", ""), req.get("action", ""),
                                                        req.get("attempt", ""), "accepted" if accepted else "refused", reason))

    def handle_job_request(self, req):
        action = req["action"]
        attempt = int(req["attempt"])
        if action == "cancel":
            job = self.job
            if job is None or job.kind != req.get("job") or job.attempt != attempt:
                self.respond(req, False, "no_such_job")
            elif job.final:
                self.respond(req, True, "already_finished")
            else:
                self.terminate_job("cancel_request")
                self.respond(req, True, "terminating")
            return
        accepted, why = self.start_job(action, attempt, req["request_id"])
        self.respond(req, accepted, why)

    # --- 全体 ----------------------------------------------------------------

    def run(self):
        signal.signal(signal.SIGTERM, self.on_term)
        signal.signal(signal.SIGUSR1, self.on_usr1)
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        try:
            self.boot_id = read_boot_id(self.boot_id_file)
            st = read_stat(self.me)
            self.my_start = st["starttime"]
            self.my_exe = read_exe(self.me)
            check_private_dir(self.iso)
            check_private_dir(self.sup_dir)
            if not check_marker(self.iso, self.session_id, self.boot_id):
                raise InvalidFile("marker mismatch")
        except (OSError, ValueError, InvalidFile, Unreadable, TypeError) as e:
            self.log("isolation directory / identity check failed: %s" % (e if isinstance(e, InvalidFile) else errname(e)))
            return EXIT_INVALID
        self.log("supervisor start: session=%s iso=%s" % (self.session_id, self.iso))
        try:
            os.setsid()
        except OSError as e:
            # まだ何も起動していない。追跡記録（空）と停止結果を残して終了する
            return self.fail_early("setsid_failed", errname(e))
        # 継続追跡の前提（8.3）。成立しなければ何も起動せずに終了する
        ok, why = set_subreaper()
        if not ok:
            return self.fail_early("subreaper_unavailable", why)
        if not pidfd_supported():
            return self.fail_early("pidfd_unavailable", "os.pidfd_open / signal.pidfd_send_signal unavailable")
        try:
            self_fd = pidfd_open(self.me)
            close_fd(self_fd)
        except OSError as e:
            return self.fail_early("pidfd_unavailable", "pidfd_open: %s" % errname(e))
        self.write_tracked()
        self.write_self()
        self.write_heartbeat()
        try:
            self.start_dbus()
            if self.pending_term:
                raise StartFailure("interrupted", "SIGTERM during start")
            self.start_keyring()
            if self.pending_term:
                raise StartFailure("interrupted", "SIGTERM during start")
            hits = self.scan_secret_in_procs()
            self.secret_scan = "ok" if hits == 0 else "proc_hit=%d" % hits
            if hits:
                raise StartFailure("secret_exposed", "keyring password found in a process cmdline/environ")
        except StartFailure as f:
            self.state = "failed"
            self.reason = f.reason
            self.info["detail"] = f.detail
            self.log("start failed: %s (%s)" % (f.reason, f.detail))
            self.write_self()
            self.stop_all("start_failed", None)
            return EXIT_FAILED
        except OSError as e:
            self.state = "failed"
            self.reason = "start_error"
            self.info["detail"] = errname(e)
            self.log("start failed: %s" % errname(e))
            self.write_self()
            self.stop_all("start_failed", None)
            return EXIT_FAILED
        self.state = "ready"
        self.info["jobs"] = JOBS_CAPABILITY
        self.info["unity_cli"] = self.unity_cli or "-"
        self.write_tracked()
        self.write_self()
        self.write_heartbeat()
        self.log("ready: dbus_pid=%s keyring_pid=%s" % (self.info.get("dbus_pid"), self.info.get("keyring_pid")))
        while True:
            self.tick()
            if self.pending_term:
                return EXIT_OK if self.stop_all("sigterm", None) else EXIT_FAILED
            req = self.check_request()
            if req is not None:
                if req["action"] == "stop":
                    return EXIT_OK if self.stop_all("request", req["request_id"]) else EXIT_FAILED
                self.handle_job_request(req)
                continue
            if time.monotonic() - self.started > self.max_lifetime:
                self.log("lifetime limit (%ds) exceeded" % self.max_lifetime)
                return EXIT_OK if self.stop_all("expired", None) else EXIT_FAILED
            self.wakeup = False
            time.sleep(SCAN_INTERVAL)

    def fail_early(self, reason, detail):
        self.state = "failed"
        self.reason = reason
        self.info["detail"] = detail
        self.log("start failed: %s (%s)" % (reason, detail))
        try:
            self.write_tracked()
            self.write_self()
            write_kv(self.path("stop-result"), [("session_id", self.session_id), ("boot_id", self.boot_id),
                                                ("request_id", ""), ("reason", "start_failed"),
                                                ("result", "complete"), ("tracked_count", 0),
                                                ("stopped", "-"), ("not_exited", "-"),
                                                ("unidentified", "-"), ("untrackable", "-"),
                                                ("untrackable_running", "-"), ("unfinished_commands", "-"),
                                                ("sigkill_sent", "no"), ("finished_at", iso_time())])
        except OSError:
            pass
        return EXIT_PRECONDITION

    def on_term(self, _signum, _frame):
        self.pending_term = True

    def on_usr1(self, _signum, _frame):
        self.wakeup = True


class StartFailure(Exception):
    def __init__(self, reason, detail):
        Exception.__init__(self, reason)
        self.reason = reason
        self.detail = detail


def cmd_serve(a):
    sup = Supervisor(a)
    try:
        rc = sup.run()
    except BaseException as e:  # 想定外の例外でも、起動したものを停止してから終了する
        sup.log("unexpected error: %s" % type(e).__name__)
        try:
            if sup.boot_id and sup.my_start:
                sup.state = "failed"
                sup.reason = "internal_error"
                sup.stop_all("internal_error", None)
        except BaseException:
            pass
        rc = EXIT_FAILED
    finally:
        sup.forget_password()
    return rc


# ---------------------------------------------------------------------------
# 隔離の検証（6.7）
# ---------------------------------------------------------------------------

class Verifier:
    def __init__(self, a):
        self.a = a
        self.iso = a.iso
        self.session_id = a.session_id
        self.boot_id = read_boot_id(a.boot_id_file)
        self.runner = CommandRunner()
        self.dbus_send = os.path.join(a.tools_dir, "dbus-send")
        self.secret_tool = os.path.join(a.tools_dir, "secret-tool")
        self.bus = "unix:path=" + os.path.join(self.iso, "runtime", "bus")
        self.results = []
        self.test_value = None
        self.tracked = []

    def emit(self, cid, ok, detail):
        d = clean_value(detail)
        if self.test_value and bytes(self.test_value).decode("ascii") in d:
            d = "<detail withheld: contained a secret>"
        self.results.append((cid, ok))
        print("check\t%s\t%s\t%s" % (cid, "PASS" if ok else "FAIL", d))
        sys.stdout.flush()

    def live_role(self, role):
        out = []
        for e in self.tracked:
            if e["role"] != role:
                continue
            try:
                now = identity(e["pid"], self.boot_id)
            except Unreadable:
                continue
            if now is not None and now["state"] not in ("Z", "X") and verify_against(e, now, self.boot_id) is None:
                out.append(e["pid"])
        return out

    def run(self):
        try:
            check_private_dir(self.iso)
            if not check_marker(self.iso, self.session_id, self.boot_id):
                raise InvalidFile("marker mismatch")
            _, self.tracked = load_tracked(os.path.join(self.iso, "supervisor", "tracked"), self.session_id, self.boot_id)
        except (OSError, InvalidFile) as e:
            self.emit("I0", False, "isolation directory / tracked record invalid: %s" % (e if isinstance(e, InvalidFile) else errname(e)))
            return EXIT_FAILED
        try:
            baseline = load_baseline(os.path.join(self.iso, BASELINE_NAME))
        except (OSError, InvalidFile, ValueError) as e:
            self.emit("I0", False, "baseline unreadable: %s" % (e if isinstance(e, InvalidFile) else errname(e)))
            return EXIT_FAILED
        if baseline.get("boot_id") != self.boot_id:
            self.emit("I0", False, "baseline boot_id mismatch")
            return EXIT_FAILED
        dpids = self.live_role("dbus-daemon")
        kpids = self.live_role("gnome-keyring-daemon")
        # I1
        sock = os.path.join(self.iso, "runtime", "bus")
        try:
            sst = os.lstat(sock)
            pst = os.lstat(os.path.dirname(sock))
            i1 = (stat.S_ISSOCK(sst.st_mode) and sst.st_uid == os.getuid()
                  and stat.S_IMODE(pst.st_mode) == 0o700 and pst.st_uid == os.getuid())
            self.emit("I1", i1, "socket=%s is_socket=%s uid=%d parent_mode=%o" % (
                sock, stat.S_ISSOCK(sst.st_mode), sst.st_uid, stat.S_IMODE(pst.st_mode)))
        except OSError as e:
            self.emit("I1", False, "socket=%s %s" % (sock, errname(e)))
        # I2
        inodes = unix_socket_inodes(sock)
        holders = sorted(socket_holders(inodes))
        out, why = dbus_call(self.runner, self.dbus_send, self.bus, "GetId")
        i2 = len(dpids) == 1 and holders == dpids and out is not None
        self.emit("I2", i2, "socket_holders=%s tracked_dbus=%s GetId=%s" % (holders, dpids, "ok" if out else why))
        # I3
        owner = secrets_owner(self.runner, self.dbus_send, self.bus)
        i3 = len(kpids) == 1 and owner.get("pid") == kpids[0]
        self.emit("I3", i3, "secrets_owner_pid=%s tracked_keyring=%s%s" % (
            owner.get("pid"), kpids, (" error=" + owner["error"]) if owner.get("error") else ""))
        # I5
        ctl = os.path.join(self.iso, "runtime", "keyring", "control")
        try:
            cst = os.lstat(ctl)
            self.emit("I5", stat.S_ISSOCK(cst.st_mode) and cst.st_uid == os.getuid(), "control=%s is_socket=%s" % (
                ctl, stat.S_ISSOCK(cst.st_mode)))
        except OSError as e:
            self.emit("I5", False, "control=%s %s" % (ctl, errname(e)))
        # I8・I4（prepare のみ）
        if not self.a.recheck:
            if all(ok for _, ok in self.results):
                self.secret_roundtrip()
            else:
                self.emit("I4", False, "not run (earlier check failed)")
                self.emit("I8", False, "not run (earlier check failed)")
        # I6
        dirs = list(baseline.get("keyring_dirs", {}).keys())
        now_snap = snapshot_dirs(dirs)
        changes = diff_snapshots(baseline.get("keyring_dirs", {}), now_snap)
        self.emit("I6", not changes, "dirs=%d existing=%d changes=%s" % (
            len(dirs), sum(1 for v in now_snap.values() if v is not None), "; ".join(changes) or "none"))
        # I7
        i7_ok, i7 = True, []
        for addr, before in sorted(baseline.get("buses", {}).items()):
            after = secrets_owner(self.runner, self.dbus_send, addr)
            same = before.get("pid") == after.get("pid") and before.get("owner") == after.get("owner")
            if "error" in before or "error" in after:
                same = same and before.get("error") == after.get("error")
            i7_ok = i7_ok and same
            i7.append("%s before=%s after=%s" % (addr, before.get("pid"), after.get("pid")))
        self.emit("I7", i7_ok, "; ".join(i7) or "no existing session bus")
        # I9: 追跡不能な子孫が残っていないこと（残っていれば隔離環境として使わない）
        untr = [e for e in self.tracked if not e.get("identified", True)]
        live = [e["pid"] for e in untr if proc_state_readonly(e, self.boot_id) != "exited"]
        self.emit("I9", not live, "untrackable=%d running=%s" % (len(untr), ",".join(map(str, live)) or "-"))
        # 補強材料: 専用 D-Bus の接続者（追跡外のものは報告のみ）
        self.report_connections()
        failed = [c for c, ok in self.results if not ok]
        print("result\t%s\t%s" % ("pass" if not failed else "fail", ",".join(failed) or "-"))
        return EXIT_OK if not failed else EXIT_FAILED

    def secret_roundtrip(self):
        attrs = ["cc-muse-license-check", self.session_id]
        self.test_value = bytearray(base64.b64encode(os.urandom(24)))
        env = client_env(self.bus)
        keyrings = os.path.join(self.iso, "data", "keyrings")
        before = snapshot_dirs([keyrings])
        detail = []

        def step(name, args, stdin_data=None):
            rc, out, err, to = self.runner.run([self.secret_tool] + args, env, stdin_data=stdin_data,
                                               timeout=TIMEOUT_SECRET_TOOL)
            detail.append("%s rc=%s%s stderr=(%s)" % (name, rc, " timeout" if to else "", diag_stderr(err)))
            return rc, out, to

        try:
            rc, _, to = step("store", ["store", "--label=cc-muse license check"] + attrs, bytes(self.test_value))
            after = snapshot_dirs([keyrings])
            files = sorted((after.get(keyrings) or {}).get("files", {}))
            changed = diff_snapshots(before, after)
            i4 = rc == 0 and not to and bool(files) and bool(changed)
            self.emit("I4", i4, "dir=%s files=%d changed=%d" % (keyrings, len(files), len(changed)))
            ok = rc == 0 and not to
            if ok:
                rc2, out2, to2 = step("lookup", ["lookup"] + attrs)
                match = rc2 == 0 and not to2 and hmac.compare_digest(out2.rstrip(b"\n"), bytes(self.test_value))
                del out2
                rc3, _, to3 = step("clear", ["clear"] + attrs)
                rc4, out4, to4 = step("lookup_after_clear", ["lookup"] + attrs)
                gone = rc4 != 0 and not out4 and not to4
                del out4
                ok = match and rc3 == 0 and not to3 and gone
                detail.append("value_matches=%s item_cleared=%s" % (match, gone))
            leak = self.scan_leaks()
            detail.append("secret_scan=%s" % ("ok" if not leak else "hit=%d" % leak))
            self.emit("I8", ok and not leak and not self.runner.unfinished, "; ".join(detail))
        finally:
            for i in range(len(self.test_value)):
                self.test_value[i] = 0
            self.test_value = None

    def scan_leaks(self):
        s = bytes(self.test_value)
        hits = 0
        for pid in all_pids():
            for f in ("cmdline", "environ"):
                try:
                    with open("/proc/%d/%s" % (pid, f), "rb") as fp:
                        if s in fp.read():
                            hits += 1
                except OSError:
                    pass
        for root in (self.a.log_dir, os.path.join(self.iso, "supervisor")):
            if not root or not os.path.isdir(root):
                continue
            for dp, _dns, fns in os.walk(root):
                for fn in fns:
                    try:
                        p = os.path.join(dp, fn)
                        if stat.S_ISREG(os.lstat(p).st_mode):
                            with open(p, "rb") as fp:
                                if s in fp.read(16 << 20):
                                    hits += 1
                    except OSError:
                        pass
        return hits

    def report_connections(self):
        out, why = dbus_call(self.runner, self.dbus_send, self.bus, "ListNames")
        if out is None:
            print("note\tListNames failed (%s)" % why)
            return
        tracked = {e["pid"] for e in self.tracked}
        for n in parse_reply_strings(out):
            if not n.startswith(":"):
                continue
            o, _ = dbus_call(self.runner, self.dbus_send, self.bus, "GetConnectionUnixProcessID", "string:" + n)
            pid = parse_reply_scalar(o) if o else None
            if pid is None or pid in tracked or pid == os.getpid():
                continue
            try:
                st = read_stat(pid)
            except Unreadable:
                st = None
            print("note\tuntracked connection on private bus: pid=%s comm=%s (reported only)" % (
                pid, clean_value(st["comm"]) if st else "?"))


def cmd_verify(a):
    if not pidfd_supported():
        print("check\tI0\tFAIL\tpidfd unavailable")
        return EXIT_PRECONDITION
    return Verifier(a).run()


# ---------------------------------------------------------------------------
# 監視プロセスの識別・通知（signal-supervisor）と、読み取りのみの確認（inspect）
# ---------------------------------------------------------------------------

def sup_record(a, boot_id):
    return {"pid": a.sup_pid, "starttime": a.sup_start, "boot_id": boot_id, "uid": os.getuid(), "exe": a.sup_exe}


def sup_check_readonly(a, boot_id):
    """監視プロセスの生存と識別情報の一致（読み取りのみ）。alive / gone / unidentified。"""
    try:
        now = identity(a.sup_pid, boot_id)
    except Unreadable:
        return "unidentified"
    if now is not None and now["state"] in ("Z", "X"):
        return "gone"
    why = verify_against(sup_record(a, boot_id), now, boot_id)
    if why in ("gone", "reused"):
        return "gone"
    return "alive" if why is None else "unidentified"


def cmd_signal_supervisor(a):
    boot_id = read_boot_id(a.boot_id_file)
    if a.boot_id != boot_id:
        print("supervisor\tboot_id_mismatch")
        return EXIT_SUP_UNIDENTIFIED
    if not pidfd_supported():
        print("supervisor\tpidfd_unavailable")
        return EXIT_PRECONDITION
    fd, status, why = open_verified(sup_record(a, boot_id), a.boot_id_file)
    if status == "gone":
        print("supervisor\tgone\t%s" % why)
        return EXIT_SUP_GONE
    if status != "ok":
        print("supervisor\t%s\t%s" % ("pidfd_unavailable" if status == "error" else "unidentified", why))
        return EXIT_PRECONDITION if status == "error" else EXIT_SUP_UNIDENTIFIED
    sig = {"USR1": signal.SIGUSR1, "TERM": signal.SIGTERM}[a.signal]
    try:
        signal.pidfd_send_signal(fd, sig)
    except ProcessLookupError:
        print("supervisor\tgone\texited")
        return EXIT_SUP_GONE
    except OSError as e:
        print("supervisor\tsignal_failed\t%s" % errname(e))
        return EXIT_SUP_UNIDENTIFIED
    finally:
        close_fd(fd)
    print("supervisor\tsignalled\t%s" % a.signal)
    return EXIT_OK


def proc_state_readonly(e, boot_id):
    """追跡記録のプロセスの現在の状態（読み取りのみ）: running / exited / unidentified / untrackable。

    追跡不能（identified=no）の記録は PID と starttime だけで判断する。存在しない、または starttime が記録と
    異なれば exited。starttime を記録できなかったものは、その PID が存在する限り untrackable（終了を確認できない）。"""
    if not e.get("identified", True):
        try:
            st = read_stat(e["pid"])
        except Unreadable:
            return "untrackable"
        if st is None or st["state"] in ("Z", "X"):
            return "exited"
        if e["starttime"] >= 0 and st["starttime"] != e["starttime"]:
            return "exited"
        return "untrackable"
    try:
        now = identity(e["pid"], boot_id)
    except Unreadable:
        return "unidentified"
    if now is None or now["state"] in ("Z", "X"):
        return "exited"
    if e.get("exe_state") == "unreadable":
        # exe を読めない記録（新形式の記録だけ）: PID・starttime・uid・boot_id で同じプロセスかを判断する。
        # 状態の報告にだけ使い、停止の許可は与えない（terminable=no）。exe を読めて記録と異なれば unidentified
        why = verify_core(e, now, boot_id)
        if why is None and now["exe_state"] == "ok" and e.get("exe") and now["exe"] != e["exe"]:
            why = "exe mismatch"
    else:
        why = verify_against(e, now, boot_id)
    if why in ("gone", "reused"):
        return "exited"
    return "running" if why is None else "unidentified"


def cmd_inspect(a):
    boot_id = read_boot_id(a.boot_id_file)
    out = []
    if a.boot_id != boot_id:
        print("boot_id\tmismatch")
        return EXIT_OK
    if a.sup_pid:
        out.append(("supervisor", sup_check_readonly(a, boot_id)))
    else:
        out.append(("supervisor", "unknown"))
    iso = a.iso
    iso_state = "absent"
    entries = None
    if iso and os.path.lexists(iso):
        try:
            check_private_dir(iso)
            iso_state = "ok" if check_marker(iso, a.session_id, boot_id) else "marker_mismatch"
        except (OSError, InvalidFile) as e:
            iso_state = "invalid (%s)" % (e if isinstance(e, InvalidFile) else errname(e))
    out.append(("iso_dir", iso_state))
    sup_dir = os.path.join(iso, "supervisor") if iso else ""
    if iso_state == "ok":
        for name in ("self", "heartbeat", "stop-result"):
            try:
                d = read_kv(os.path.join(sup_dir, name))
            except FileNotFoundError:
                out.append((name, "absent"))
                continue
            except (OSError, InvalidFile) as e:
                out.append((name, "invalid"))
                continue
            if d.get("session_id") != a.session_id or d.get("boot_id") != boot_id:
                out.append((name, "session_mismatch"))
                continue
            if name == "self":
                if str(a.sup_pid) != d.get("pid") or str(a.sup_start) != d.get("starttime"):
                    out.append(("self", "identity_mismatch"))
                else:
                    out.append(("self", "ok"))
                out.append(("self_state", d.get("state", "")))
                out.append(("self_reason", d.get("reason", "")))
                out.append(("self_secret_scan", d.get("secret_scan", "")))
            elif name == "heartbeat":
                try:
                    out.append(("heartbeat_age", max(0, now_epoch() - int(d.get("heartbeat_at", "")))))
                except ValueError:
                    out.append(("heartbeat", "invalid"))
            else:
                for k in ("request_id", "reason", "result", "not_exited", "unidentified", "untrackable_running"):
                    out.append(("stop_" + k, d.get(k, "")))
        entries = None
        try:
            _, entries = load_tracked(os.path.join(sup_dir, "tracked"), a.session_id, boot_id)
            out.append(("tracked", "ok"))
            for e in entries:
                out.append(("proc", "%d\t%s\t%s" % (e["pid"], e["role"], proc_state_readonly(e, boot_id))))
                # 分類は別の行で出す（proc 行の形式は変えない）
                out.append(("procinfo", "%d\t%d\towner=%s\tident=%s\texe=%s\tpidfd=%s\tstop=%s\tterminable=%s" % (
                    e["pid"], e["starttime"], e["owner"], e["ident"], e["exe_state"], e["pidfd"], e["stop"],
                    "yes" if e["terminable"] else "no")))
        except FileNotFoundError:
            out.append(("tracked", "absent"))
        except (OSError, InvalidFile) as e:
            out.append(("tracked", "invalid"))
        for kind, name in sorted(JOB_RESULT.items()):
            try:
                d = read_kv(os.path.join(sup_dir, name))
            except FileNotFoundError:
                continue
            except (OSError, InvalidFile):
                out.append(("job_" + kind, "invalid"))
                continue
            if d.get("session_id") != a.session_id or d.get("boot_id") != boot_id:
                out.append(("job_" + kind, "session_mismatch"))
                continue
            out.append(("job_" + kind, "%s\t%s\t%s\t%s" % (clean_value(d.get("state", "")), clean_value(d.get("attempt", "")),
                                                          clean_value(d.get("exit_code", "")) or "-",
                                                          clean_value(d.get("reason", "")) or "-")))
        socks = unix_socket_paths_under(iso + "/")
        holders = socket_holders({i for i, _ in socks})
        out.append(("socket_holders", ",".join(str(p) for p in sorted(holders)) or "-"))
        # 隔離ディレクトリ内に bind されたまま残っている UNIX ソケット（保持者を読み取れなくても存在で分かる）
        out.append(("iso_sockets", len(socks)))
        b = None
        try:
            b = load_baseline(os.path.join(iso, BASELINE_NAME))
        except (OSError, InvalidFile, ValueError):
            out.append(("baseline", "unreadable"))
        if b is not None:
            out.append(("baseline", "ok" if b.get("procs_format") == BASELINE_PROCS_FORMAT else "legacy"))
        _, lines = iso_ref_lines(iso, boot_id, b, entries, a.sup_pid, a.sup_start)
        out.extend(lines)
        if b is not None:
            for p in b.get("preexisting", []):
                try:
                    st = read_stat(p["pid"])
                except Unreadable:
                    st = None
                alive = st is not None and st["starttime"] == p["starttime"] and st["state"] not in ("Z", "X")
                out.append(("preexisting", "%d\t%s\t%s" % (p["pid"], clean_value(p["comm"]), "alive" if alive else "gone")))
    # 追跡外の認証ブローカー（8.8。報告のみ。シグナルは送らない。コマンドライン引数は出力しない）
    tracked_ids = set()
    if iso_state == "ok" and entries:
        tracked_ids = {(e["pid"], e["starttime"]) for e in entries}
    for pid in all_pids():
        if pid == os.getpid() or not read_cmdline_has(pid, BROKER_FLAG):
            continue
        try:
            st = read_stat(pid)
        except Unreadable:
            st = None
        if st is None or st["state"] in ("Z", "X") or (pid, st["starttime"]) in tracked_ids:
            continue
        u = None
        try:
            u = read_uid(pid)
        except Unreadable:
            pass
        out.append(("untracked_broker", "%d\t%s\tuid=%s\tstarttime=%d\tsid=%d\texe=%s" % (
            pid, clean_value(st["comm"]), u[0] if u else "?", st["starttime"], st["sid"], read_exe(pid) or "?")))
    for k, v in out:
        print("%s\t%s" % (k, v))
    return EXIT_OK


# ---------------------------------------------------------------------------
# 監視プロセスが消失した場合の停止（8.5。stop-tracked）
# ---------------------------------------------------------------------------

def stop_result_consistency(path, session_id, boot_id, entries):
    """停止結果（stop-result）と追跡記録の整合性を確認する。

    戻り値: ("ok"|"absent"|"mismatch", 詳細, 停止結果の result)。停止結果に挙がった PID がすべて追跡記録にあり、
    記録時点の件数（tracked_count）が追跡記録の件数と一致することを確認する。"""
    try:
        d = read_kv(path)
    except FileNotFoundError:
        return "absent", "", ""
    except (OSError, InvalidFile) as e:
        return "mismatch", "stop-result unreadable: %s" % (e if isinstance(e, InvalidFile) else errname(e)), ""
    if d.get("session_id") != session_id or d.get("boot_id") != boot_id:
        return "mismatch", "stop-result session_id/boot_id", ""
    res = d.get("result", "")
    if res not in ("complete", "incomplete"):
        return "mismatch", "stop-result result", ""
    pids = {e["pid"] for e in entries}
    tc = d.get("tracked_count")
    if tc is not None:
        if not re.match(r"^[0-9]{1,6}$", tc) or int(tc) != len(entries):
            return "mismatch", "stop-result tracked_count=%s tracked=%d" % (clean_value(tc), len(entries)), res
    elif entries:
        return "mismatch", "stop-result has no tracked_count", res
    for k in ("stopped", "not_exited", "unidentified", "untrackable", "untrackable_running"):
        v = d.get(k, "-")
        if v in ("", "-"):
            continue
        for item in v.split(","):
            m = re.match(r"^([0-9]{1,10}):", item)
            if not m or int(m.group(1)) not in pids:
                return "mismatch", "stop-result %s lists a process not in tracked" % k, res
    return "ok", "", res


def wait_pidfds(pending, results, term_wait):
    """SIGTERM を送った pidfd の終了を待つ。終了しなかったものは not_exited とする（SIGKILL は送らない）。"""
    deadline = time.monotonic() + term_wait
    while pending:
        rest = []
        for i, fd in pending:
            if pidfd_exited(fd, 0):
                results[i] = "stopped"
                close_fd(fd)
            else:
                rest.append((i, fd))
        pending = rest
        if not pending or time.monotonic() >= deadline:
            break
        time.sleep(0.1)
    for i, fd in pending:
        results[i] = "not_exited"
        close_fd(fd)
    return []


def cmd_stop_tracked(a):
    """追跡記録にあるプロセスを停止する（--check-only は状態確認のみ）。

    complete は「停止対象が残っていない」ことを確認できた場合だけ返す。追跡記録の欠落（supervisor の起動が
    記録されている場合）・破損・session_id/boot_id/supervisor 不一致、停止結果との不整合、終了を確認できない
    追跡不能プロセスがあれば incomplete を返す。身元を確認できないプロセスにはシグナルを送らない。"""
    boot_id = read_boot_id(a.boot_id_file)
    if a.boot_id != boot_id:
        print("tracked\tunverified\tboot_id mismatch")
        print("result\tincomplete")
        return EXIT_INVALID
    sup_dir = os.path.join(a.iso, "supervisor")
    path = os.path.join(sup_dir, "tracked")
    try:
        d, entries = load_tracked(path, a.session_id, boot_id)
    except FileNotFoundError:
        try:
            b = load_baseline(os.path.join(a.iso, BASELINE_NAME))
        except (OSError, InvalidFile, ValueError):
            b = None
        r, lines = iso_ref_lines(a.iso, boot_id, b, [], a.sup_pid, a.sup_start)
        refs = r["ref"] + r["unverified"]
        print("tracked\tabsent")
        for k, v in lines:
            print("%s\t%s" % (k, v))
        if a.expect_tracked:
            # supervisor の起動が記録されているのに追跡記録がない。停止対象がなかったとは確認できない
            print("consistency\tmissing\tsupervisor was launched but tracked record is missing")
            print("result\tincomplete")
            return EXIT_INVALID
        if refs:
            print("consistency\tunverified\tprocesses reference the isolation directory")
            print("result\tincomplete")
            return EXIT_FAILED
        print("consistency\tnot_started")
        print("result\tcomplete")
        return EXIT_OK
    except (OSError, InvalidFile) as e:
        print("tracked\tinvalid\t%s" % (e if isinstance(e, InvalidFile) else errname(e)))
        print("consistency\tinvalid")
        print("result\tincomplete")
        return EXIT_INVALID
    print("tracked\tok\t%d" % len(entries))
    if a.sup_pid and (d.get("supervisor_pid") != str(a.sup_pid) or d.get("supervisor_starttime") != str(a.sup_start)):
        print("consistency\tmismatch\ttracked supervisor_pid/starttime differ from the recorded supervisor")
        print("result\tincomplete")
        return EXIT_INVALID
    cons, detail, prev = stop_result_consistency(os.path.join(sup_dir, "stop-result"), a.session_id, boot_id, entries)
    if cons == "mismatch":
        print("consistency\tmismatch\t%s" % detail)
        print("result\tincomplete")
        return EXIT_INVALID
    print("consistency\tok\tstop-result=%s" % (prev or "absent"))
    if not a.check_only and not pidfd_supported():
        print("result\tpidfd_unavailable")
        return EXIT_PRECONDITION
    # 停止の順序（7.7）: 認証ブローカー → Unity CLI → その他 → キーリング → D-Bus
    # 停止の順序は stop_all と同じ（Unity CLI → ブローカー → その他 → キーリング → D-Bus）。監視プロセスの消失後は
    # 新しい子孫を引き取れないため走査し直しはできない。追跡外のブローカーは inspect が報告する
    order = {"unity-cli": 0, "broker": 1, "other": 2, "untrackable": 2, "gnome-keyring-daemon": 3, "dbus-daemon": 4}
    idx = sorted(range(len(entries)), key=lambda i: order.get(entries[i]["role"], 2))
    results = {}
    for level in sorted(set(order.get(entries[i]["role"], 2) for i in idx)):
        pending = []
        for i in [j for j in idx if order.get(entries[j]["role"], 2) == level]:
            e = entries[i]
            st = proc_state_readonly(e, boot_id)
            if st == "exited":
                results[i] = "exited"
                continue
            if st == "untrackable":
                results[i] = "untrackable_running"   # シグナルは送らない
                continue
            if st == "running" and e["stop"] == "supervisor_only":
                # exe を読めないプロセスは、監視プロセスが保持していた pidfd でだけ停止できる。監視プロセスの消失後は
                # 停止しない（exe による識別ができず、所有関係を記録時と同じ強さで確認できないため）
                results[i] = "exe_unreadable_no_signal"
                continue
            if st == "unidentified" or not e["terminable"]:
                results[i] = "unidentified"
                continue
            if a.check_only:
                results[i] = "running"
                continue
            fd, status, why = open_verified(e, a.boot_id_file)
            if status == "gone":
                results[i] = "exited"
                continue
            if status != "ok":
                results[i] = "unidentified" if status == "unidentified" else "pidfd_error"
                continue
            try:
                signal.pidfd_send_signal(fd, signal.SIGTERM)
                pending.append((i, fd))
            except ProcessLookupError:
                results[i] = "exited"
                close_fd(fd)
            except OSError:
                results[i] = "signal_failed"
                close_fd(fd)
        # 次の役割に進む前に、この役割の終了を待つ（ブローカー・CLI を先に終了させる）
        wait_pidfds(pending, results, a.term_wait)
    # 追跡不能なプロセスは、他の停止に伴って終了するかを（停止を行った場合だけ）猶予の間待って再確認する
    if not a.check_only and any(v == "stopped" for v in results.values()):
        deadline = time.monotonic() + a.term_wait
        while time.monotonic() < deadline:
            left = [i for i in idx if results[i] == "untrackable_running"
                    and proc_state_readonly(entries[i], boot_id) == "untrackable"]
            for i in idx:
                if results[i] == "untrackable_running" and i not in left:
                    results[i] = "exited"
            if not left:
                break
            time.sleep(0.1)
    for i, e in enumerate(entries):
        print("proc\t%d\t%s\t%s" % (e["pid"], e["role"], results[i]))
    complete = all(v in ("exited", "stopped") for v in results.values())
    print("result\t%s" % ("complete" if complete else "incomplete"))
    return EXIT_OK if complete else EXIT_FAILED


# ---------------------------------------------------------------------------
# 引数
# ---------------------------------------------------------------------------

def positive_float(v):
    f = float(v)
    if f <= 0:
        raise argparse.ArgumentTypeError("must be positive")
    return f


def parse_args(argv):
    p = argparse.ArgumentParser(prog="license_supervisor.py")
    sub = p.add_subparsers(dest="cmd", required=True)

    def common(sp):
        sp.add_argument("--boot-id-file", default="/proc/sys/kernel/random/boot_id")
        sp.add_argument("--test-no-pidfd", action="store_true")
        sp.add_argument("--test-pidfd-open-error", action="store_true")
        sp.add_argument("--test-no-subreaper", action="store_true")
        sp.add_argument("--test-unreadable-pid", type=int, action="append", default=[])
        sp.add_argument("--test-untrackable-comm", action="append", default=[])
        sp.add_argument("--test-pidfd-fail-comm", action="append", default=[])

    s = sub.add_parser("serve")
    common(s)
    s.add_argument("--iso", required=True)
    s.add_argument("--session-id", required=True)
    s.add_argument("--tools-dir", required=True)
    s.add_argument("--log-dir", default="")
    s.add_argument("--term-wait", type=positive_float, default=TIMEOUT_TERM_WAIT)
    s.add_argument("--max-lifetime", type=positive_float, default=MAX_LIFETIME)
    s.add_argument("--unity-cli", default="")
    s.add_argument("--url-timeout", type=positive_float, default=TIMEOUT_URL)
    s.add_argument("--login-timeout", type=positive_float, default=TIMEOUT_LOGIN)
    s.add_argument("--activate-timeout", type=positive_float, default=TIMEOUT_ACTIVATE)
    s.add_argument("--status-timeout", type=positive_float, default=TIMEOUT_STATUS)
    s.add_argument("--tracked-limit", type=int, default=TRACKED_JOB_LIMIT)
    s.add_argument("--tracked-hard-limit", type=int, default=TRACKED_HARD_LIMIT)

    s = sub.add_parser("baseline")
    common(s)
    s.add_argument("--out", required=True)
    s.add_argument("--hatch-root", required=True)
    s.add_argument("--tools-dir", required=True)

    s = sub.add_parser("verify")
    common(s)
    s.add_argument("--iso", required=True)
    s.add_argument("--session-id", required=True)
    s.add_argument("--tools-dir", required=True)
    s.add_argument("--log-dir", default="")
    s.add_argument("--recheck", action="store_true")

    for name in ("inspect", "signal-supervisor", "stop-tracked"):
        s = sub.add_parser(name)
        common(s)
        s.add_argument("--iso", default="")
        s.add_argument("--session-id", required=True)
        s.add_argument("--boot-id", required=True)
        s.add_argument("--sup-pid", type=int, default=0)
        s.add_argument("--sup-start", type=int, default=0)
        s.add_argument("--sup-exe", default="")
        if name == "signal-supervisor":
            s.add_argument("--signal", choices=("USR1", "TERM"), required=True)
        if name == "stop-tracked":
            s.add_argument("--term-wait", type=positive_float, default=TIMEOUT_TERM_WAIT)
            s.add_argument("--check-only", action="store_true")
            s.add_argument("--expect-tracked", action="store_true")
    a = p.parse_args(argv)
    if not SESSION_RE.match(getattr(a, "session_id", "0" * 20)):
        p.error("invalid --session-id")
    Opts.no_pidfd = a.test_no_pidfd
    Opts.pidfd_open_error = a.test_pidfd_open_error
    Opts.no_subreaper = a.test_no_subreaper
    Opts.unreadable_pids = set(a.test_unreadable_pid)
    Opts.untrackable_comms = set(a.test_untrackable_comm)
    Opts.pidfd_fail_comms = set(a.test_pidfd_fail_comm)
    return a


def main(argv):
    try:
        a = parse_args(argv)
    except SystemExit as e:
        return EXIT_USAGE if e.code else EXIT_OK
    handlers = {"serve": cmd_serve, "baseline": cmd_baseline, "verify": cmd_verify, "inspect": cmd_inspect,
                "signal-supervisor": cmd_signal_supervisor, "stop-tracked": cmd_stop_tracked}
    try:
        return handlers[a.cmd](a)
    except (OSError, ValueError) as e:
        # メッセージには秘密情報が含まれ得るため、種類だけを出す
        sys.stderr.write("license_supervisor: %s failed: %s\n" % (a.cmd, errname(e)))
        return EXIT_PRECONDITION


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
