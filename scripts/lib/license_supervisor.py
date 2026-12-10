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


def read_exe(pid):
    """実行ファイルの実体パス。取得できなければ None（識別情報が揃わない）。"""
    if pid in Opts.unreadable_pids:
        return None
    try:
        exe = os.readlink("/proc/%d/exe" % pid)
    except OSError:
        return None
    if not exe.startswith("/") or "\t" in exe or "\n" in exe:
        return None
    return exe


def identity(pid, boot_id):
    """識別情報。存在しない（またはゾンビ）なら None、読めなければ Unreadable を送出する。"""
    st = read_stat(pid)
    if st is None:
        return None
    uids = read_uid(pid)
    if uids is None:
        return None
    return {"pid": pid, "starttime": st["starttime"], "boot_id": boot_id,
            "uid": uids[0], "euid": uids[1], "exe": read_exe(pid),
            "ppid": st["ppid"], "sid": st["sid"], "pgid": st["pgid"],
            "comm": st["comm"], "state": st["state"]}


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


def verify_against(rec, now, current_boot_id):
    """記録と現在の識別情報を比べる。一致すれば None、そうでなければ理由。"""
    if now is None:
        return "gone"
    if now["starttime"] != rec["starttime"]:
        return "reused"
    if current_boot_id != rec["boot_id"]:
        return "boot_id mismatch"
    if now["uid"] != rec["uid"]:
        return "uid mismatch"
    if not rec.get("exe") or now["exe"] is None:
        return "exe unavailable"
    if now["exe"] != rec["exe"]:
        return "exe mismatch"
    return None


def open_verified(rec, boot_id_file):
    """pidfd を取得し、取得後に識別情報を再確認する（8.5 の 2〜3）。

    戻り値 (fd, status, reason)。status: ok / gone / unidentified / error。
      gone: 存在しない・ゾンビ・starttime が異なる（記録したプロセスは終了している）
      unidentified: 識別情報が読めない・uid や exe が一致しない（シグナルを送らない）
      error: pidfd を使えない（シグナルを送らない）"""
    pid = rec["pid"]
    try:
        fd = pidfd_open(pid)
    except ProcessLookupError:
        return None, "gone", "no such process"
    except OSError as e:
        if e.errno == errno.ESRCH:
            return None, "gone", "no such process"
        if e.errno == errno.EPERM:
            return None, "unidentified", "pidfd_open: EPERM"
        return None, "error", "pidfd_open: %s" % errname(e)
    try:
        cur_boot = read_boot_id(boot_id_file)
        now = identity(pid, cur_boot)
    except (Unreadable, OSError, ValueError) as e:
        close_fd(fd)
        return None, "unidentified", "identity unreadable (%s)" % (e if isinstance(e, Unreadable) else errname(e))
    if now is not None and now["state"] in ("Z", "X"):
        close_fd(fd)
        return None, "gone", "zombie"
    why = verify_against(rec, now, cur_boot)
    if why in ("gone", "reused"):
        close_fd(fd)
        return None, "gone", why
    if why is not None:
        close_fd(fd)
        return None, "unidentified", why
    return fd, "ok", "ok"


# ---------------------------------------------------------------------------
# 追跡記録（supervisor/tracked）
# ---------------------------------------------------------------------------

def tracked_pairs(session_id, boot_id, sup, entries):
    pairs = [("session_id", session_id), ("boot_id", boot_id),
             ("supervisor_pid", sup["pid"]), ("supervisor_starttime", sup["starttime"]),
             ("updated_at", iso_time()), ("count", len(entries))]
    for i, e in enumerate(entries, 1):
        p = "proc.%d." % i
        pairs += [(p + "pid", e["pid"]), (p + "role", e["role"]), (p + "starttime", e["starttime"]),
                  (p + "boot_id", e["boot_id"]), (p + "uid", e["uid"]), (p + "exe", e.get("exe") or ""),
                  (p + "ppid", e["ppid"]), (p + "sid", e["sid"]), (p + "pgid", e["pgid"]),
                  (p + "identified", "yes" if e.get("identified", True) else "no"),
                  (p + "terminable", "yes" if (e.get("exe") and e.get("identified", True)) else "no"),
                  (p + "note", e.get("note", "")),
                  (p + "recorded_at", e["recorded_at"]), (p + "state", e["state"]),
                  (p + "result", e.get("result", ""))]
    return pairs


def load_tracked(path, session_id, boot_id):
    """追跡記録を読む。セッション ID・boot_id が一致しなければ InvalidFile。"""
    d = read_kv(path)
    if d.get("session_id") != session_id or d.get("boot_id") != boot_id:
        raise InvalidFile("session_id/boot_id mismatch")
    try:
        n = int(d.get("count", ""))
    except ValueError:
        raise InvalidFile("count")
    if n < 0 or n > 10000:
        raise InvalidFile("count")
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
        self.tracked = {}          # pid -> entry（ident と pidfd、state）
        self.order = []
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
        entries = [self.tracked[p] for p in self.order]
        write_kv(self.path("tracked"), tracked_pairs(self.session_id, self.boot_id,
                                                     {"pid": self.me, "starttime": self.my_start}, entries))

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
            e = self.tracked.get(pid)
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

    def role_for(self, exe):
        base = os.path.basename(exe) if exe else ""
        if self.context == "dbus" and base == "dbus-daemon":
            return "dbus-daemon"
        if self.context == "keyring" and base == "gnome-keyring-daemon":
            return "gnome-keyring-daemon"
        return "other"

    def scan(self):
        """自身の子孫で未記録のものを記録する（起動時から追跡。親子関係が自身につながっていることを確認済み）。

        識別情報・pidfd を取得できなかった子孫も、取得できた範囲（PID・starttime など）で「追跡不能」（role untrackable、
        identified=no）として記録する。追跡不能なプロセスにはシグナルを送らず、終了を確認できるまで後片付けを完了としない。"""
        changed = False
        for pid in sorted(descendants(self.me)):
            if pid in self.tracked or pid in self.runner.active:
                continue
            comm = read_comm(pid)
            ident, why = None, None
            try:
                if comm is not None and comm in Opts.untrackable_comms:
                    raise Unreadable("test: identity unreadable")
                ident = identity(pid, self.boot_id)
            except Unreadable as e:
                why = "identity unreadable (%s)" % e
            if ident is None and why is None:
                continue  # 既に存在しない
            if ident is not None and ident["state"] in ("Z", "X"):
                continue  # 終了済み（回収は reap）
            fd = None
            if ident is not None and why is None:
                if ident["starttime"] < self.my_start:
                    why = "starts before supervisor"
                elif not ident["exe"]:
                    why = "exe unreadable"
                else:
                    if comm is not None and comm in Opts.pidfd_fail_comms:
                        fd, status, reason = None, "error", "test: pidfd_open error"
                    else:
                        fd, status, reason = open_verified(ident, self.boot_id_file)
                    if status == "gone":
                        continue
                    if fd is None:
                        why = "pidfd not obtained (%s)" % reason
            if why is not None:
                entry = self.partial_identity(pid, ident)
                if entry is None:
                    continue
                entry.update({"role": "untrackable", "identified": False, "note": why, "state": "running",
                              "recorded_at": iso_time(), "pidfd": None})
                self.tracked[pid] = entry
                self.order.append(pid)
                changed = True
                self.log("UNTRACKABLE descendant pid=%d starttime=%s comm=%s: %s (recorded; no signal will be sent)" % (
                    pid, entry["starttime"], clean_value(comm or "?"), why))
                continue
            ident.update({"role": self.role_for(ident["exe"]), "identified": True, "note": "", "state": "running",
                          "recorded_at": iso_time(), "pidfd": fd})
            self.tracked[pid] = ident
            self.order.append(pid)
            changed = True
            self.log("tracked pid=%d role=%s exe=%s ppid=%d sid=%d pgid=%d starttime=%d pidfd=yes" % (
                pid, ident["role"], ident["exe"], ident["ppid"], ident["sid"], ident["pgid"], ident["starttime"]))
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
                "uid": uid, "euid": uid, "exe": None,
                "ppid": st["ppid"] if st else -1, "sid": st["sid"] if st else -1, "pgid": st["pgid"] if st else -1,
                "comm": st["comm"] if st else "", "state": st["state"] if st else "?"}

    def tick(self):
        changed = self.reap()
        changed = self.scan() or changed
        if changed:
            self.write_tracked()
        if time.monotonic() - self.last_heartbeat >= HEARTBEAT_INTERVAL:
            self.write_heartbeat()

    def running(self, role):
        return [p for p in self.order if self.tracked[p]["role"] == role and self.tracked[p]["state"] == "running"]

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
        e = self.tracked[dpid]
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
        e = self.tracked[kpid]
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
        results = {"stopped": [], "not_exited": [], "unidentified": [], "already_exited": []}
        for _round in range(3):
            self.reap()
            self.scan()
            groups = [("other",), ("gnome-keyring-daemon",), ("dbus-daemon",)]
            any_signalled = False
            for roles in groups:
                pids = [p for p in self.order if self.tracked[p]["role"] in roles and self.tracked[p]["state"] == "running"]
                signalled = []
                for pid in pids:
                    r = self.term_one(pid)
                    if r == "signalled":
                        signalled.append(pid)
                    elif r == "gone":
                        results["already_exited"].append(pid)
                    elif r == "unidentified" and pid not in results["unidentified"]:
                        results["unidentified"].append(pid)
                if signalled:
                    any_signalled = True
                    self.wait_exit(signalled)
                    for pid in signalled:
                        e = self.tracked[pid]
                        if e["state"] == "running":
                            if pid not in results["not_exited"]:
                                results["not_exited"].append(pid)
                            e["result"] = "not_exited_after_sigterm"
                        else:
                            results["stopped"].append(pid)
                            e["result"] = "stopped"
            self.reap()
            self.scan()
            new = [p for p in self.order if self.tracked[p]["state"] == "running"
                   and self.tracked[p]["role"] != "untrackable"
                   and p not in results["not_exited"] and p not in results["unidentified"]]
            if not new or not any_signalled:
                break
        # 追跡不能なプロセスにはシグナルを送らない。他のプロセスの停止に伴って終了するかを猶予の間だけ待つ
        untrackable = [p for p in self.order if self.tracked[p]["role"] == "untrackable"]
        deadline = time.monotonic() + self.term_wait
        while any(self.tracked[p]["state"] == "running" for p in untrackable) and time.monotonic() < deadline:
            time.sleep(0.1)
            self.reap()
        for p in untrackable:
            self.tracked[p]["result"] = "exited" if self.tracked[p]["state"] != "running" else "untrackable_still_running"
        for e in self.tracked.values():
            close_fd(e.pop("pidfd", None))
        live = [p for p in self.order if self.tracked[p]["state"] == "running"]
        untrackable_live = [p for p in untrackable if self.tracked[p]["state"] == "running"]
        complete = not live and not self.runner.unfinished
        file_hits = self.scan_secret_in_files([self.iso, self.a.log_dir])
        if file_hits:
            self.secret_scan = "files_hit=%d" % file_hits
        self.forget_password()
        self.write_tracked()

        def fmt(pids):
            return ",".join("%d:%s" % (p, self.tracked[p]["role"]) for p in pids) or "-"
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
        for p in results["not_exited"]:
            self.log("stop: pid=%d (%s) did not exit within %.0fs after SIGTERM; SIGKILL is not sent" % (
                p, self.tracked[p]["role"], self.term_wait))
        for p in results["unidentified"]:
            self.log("stop: pid=%d (%s) could not be identified; no signal sent" % (p, self.tracked[p]["role"]))
        for p in untrackable_live:
            self.log("stop: untrackable pid=%d is still running; no signal sent" % p)
        self.log("stop: end result=%s" % ("complete" if complete else "incomplete"))
        return complete

    def term_one(self, pid):
        """識別情報を再確認してから、保持している pidfd で SIGTERM を送る。"""
        e = self.tracked[pid]
        fd = e.get("pidfd")
        if fd is None or not e.get("exe"):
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
        why = verify_against(e, now, cur_boot)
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
        self.log("stop: SIGTERM -> pid=%d role=%s" % (pid, e["role"]))
        return "signalled"

    def wait_exit(self, pids):
        deadline = time.monotonic() + self.term_wait
        while True:
            self.reap()
            for pid in pids:
                e = self.tracked[pid]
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
            if all(self.tracked[p]["state"] != "running" for p in pids):
                return
            if time.monotonic() >= deadline:
                return
            time.sleep(0.1)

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
        if req.get("action") != "stop":
            self.log("request ignored: unsupported action")
            return None
        return rid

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
        self.write_tracked()
        self.write_self()
        self.write_heartbeat()
        self.log("ready: dbus_pid=%s keyring_pid=%s" % (self.info.get("dbus_pid"), self.info.get("keyring_pid")))
        while True:
            self.tick()
            if self.pending_term:
                return EXIT_OK if self.stop_all("sigterm", None) else EXIT_FAILED
            rid = self.check_request()
            if rid:
                return EXIT_OK if self.stop_all("request", rid) else EXIT_FAILED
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
        except FileNotFoundError:
            out.append(("tracked", "absent"))
        except (OSError, InvalidFile) as e:
            out.append(("tracked", "invalid"))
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
    order = {"other": 0, "untrackable": 0, "gnome-keyring-daemon": 1, "dbus-daemon": 2}
    entries.sort(key=lambda e: order.get(e["role"], 0))
    results = {}
    pending = []
    for e in entries:
        st = proc_state_readonly(e, boot_id)
        if st == "exited":
            results[e["pid"]] = "exited"
            continue
        if st == "untrackable":
            results[e["pid"]] = "untrackable_running"   # シグナルは送らない
            continue
        if st == "unidentified" or not e["terminable"]:
            results[e["pid"]] = "unidentified"
            continue
        if a.check_only:
            results[e["pid"]] = "running"
            continue
        fd, status, why = open_verified(e, a.boot_id_file)
        if status == "gone":
            results[e["pid"]] = "exited"
            continue
        if status != "ok":
            results[e["pid"]] = "unidentified" if status == "unidentified" else "pidfd_error"
            continue
        try:
            signal.pidfd_send_signal(fd, signal.SIGTERM)
            pending.append((e, fd))
        except ProcessLookupError:
            results[e["pid"]] = "exited"
            close_fd(fd)
        except OSError:
            results[e["pid"]] = "signal_failed"
            close_fd(fd)
    deadline = time.monotonic() + a.term_wait
    while pending:
        rest = []
        for e, fd in pending:
            if pidfd_exited(fd, 0):
                results[e["pid"]] = "stopped"
                close_fd(fd)
            else:
                rest.append((e, fd))
        pending = rest
        if not pending or time.monotonic() >= deadline:
            break
        time.sleep(0.1)
    for e, fd in pending:
        results[e["pid"]] = "not_exited"
        close_fd(fd)
    # 追跡不能なプロセスは、他の停止に伴って終了するかを（停止を行った場合だけ）猶予の間待って再確認する
    if not a.check_only and any(v == "stopped" for v in results.values()):
        deadline = time.monotonic() + a.term_wait
        while time.monotonic() < deadline:
            left = [e for e in entries if results[e["pid"]] == "untrackable_running"
                    and proc_state_readonly(e, boot_id) == "untrackable"]
            for e in entries:
                if results[e["pid"]] == "untrackable_running" and e not in left:
                    results[e["pid"]] = "exited"
            if not left:
                break
            time.sleep(0.1)
    for e in entries:
        print("proc\t%d\t%s\t%s" % (e["pid"], e["role"], results[e["pid"]]))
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
