#!/usr/bin/env -S python3 -I
# -*- coding: utf-8 -*-
"""M0 事前検証: 一時キーリング・専用 D-Bus の隔離と、subreaper・pidfd による継続追跡の確認。

docs/environment-recovery-design.md 13.4 の M0 を、本番スクリプト
（restore_environment.sh・restore_unity_license.sh）から独立した検証プログラムとして実装する。
使い方・確認項目・期待される出力は docs/m0-isolation-check.md を参照。

安全上の制約（このプログラムが守ること）:
  - Unity CLI・Unity Editor を起動しない。ライセンスの認証・返却を行わない
  - 既存の D-Bus・キーリング・認証ブローカーを終了しない（シグナルを送るのは自身の子孫だけ）
  - OS のセキュリティ設定（ptrace_scope など）を変更しない
  - 既存のキーリングファイルを読まない・変更しない・削除しない（一覧・サイズ・更新時刻だけを見る）
  - パスワード・テスト用の値をログ・ファイル・コマンドライン引数・環境変数に出さない
  - 停止は pidfd_send_signal による SIGTERM だけ。SIGKILL は送らない
  - subreaper・pidfd・隔離のいずれかが成立しなければ失敗として停止する。自動フォールバックしない

Python 標準ライブラリだけを使う（python3 -I で実行する）。
"""

import argparse
import base64
import ctypes
import datetime
import errno
import fcntl
import glob
import hmac
import json
import os
import re
import select
import shutil
import signal
import socket
import stat
import subprocess
import sys
import time
import traceback

PROG = "m0_isolation_check"
VERSION = "1"

TMP_PARENT = "/tmp"
TMP_PREFIX = "cc-muse-m0."
MARKER_NAME = ".cc-muse-m0-session"
DEFAULT_LOG_ROOT = "/home/hatch/workspace/logs/cc-muse/m0"

PACKAGES = ("gnome-keyring", "libsecret-1-0", "libsecret-tools")
DEFAULT_BIN_DIR = "/usr/bin"
TOOLS = ("dbus-daemon", "dbus-send", "gnome-keyring-daemon", "secret-tool")

PR_SET_CHILD_SUBREAPER = 36
PR_GET_CHILD_SUBREAPER = 37

TIMEOUT_DAEMON_START = 10.0
TIMEOUT_DBUS_SEND = 10.0
TIMEOUT_SECRET_TOOL = 15.0
TIMEOUT_TERM_WAIT = 15.0
TIMEOUT_AFTER_TERM = 5.0  # run_cmd・launch_forking のタイムアウト後、SIGTERM の効果を待つ秒数
TIMEOUT_APT = 900.0
TIMEOUT_PAUSE = 300.0
PROBE_SLEEP = 60  # プローブ子孫が自力で終了するまでの秒数（取り残し対策）

PAUSE_PHASES = ("after_dbus", "after_keyring", "after_store", "before_cleanup")

# 開始前から存在するかを記録するプロセス名（/proc/PID/comm。15 文字で切られる）
WATCH_COMMS = (
    "dbus-daemon", "dbus-broker", "dbus-launch", "gnome-keyring-d",
    "unity", "Unity", "unity-cli", "Unity.Licensing", "Unity.Licensing.",
)

EXIT_OK = 0
EXIT_CHECK_FAILED = 1
EXIT_USAGE = 2
EXIT_PRECONDITION = 3
EXIT_CLEANUP_INCOMPLETE = 4

PASS = "PASS"
FAIL = "FAIL"
WARN = "WARN"
NOT_RUN = "NOT_RUN"

# 結果に必ず並べる確認項目（M0 の成立条件）
REQUIRED_CHECKS = (
    "P0", "C1", "C2", "C3", "D0",
    "I1", "I2", "I3", "I4", "I5", "I6", "I7", "I8",
    "T1", "T2", "T3", "R1", "N1", "S1",
)
CHECK_TITLES = {
    "P0": "必要なパッケージ・コマンドがある",
    "C1": "PR_SET_CHILD_SUBREAPER が設定でき、二重 fork・setsid した子孫を引き取る",
    "C2": "pidfd_open・pidfd_send_signal(SIGTERM) で子孫を終了できる",
    "C3": "子孫の /proc/PID/exe を取得できる",
    "D0": "隔離ディレクトリを作成できる（0700・所有者・目印）",
    "I1": "専用 D-Bus のソケットが隔離ディレクトリ内にある",
    "I2": "ソケットを提供する dbus-daemon が追跡中のプロセスである",
    "I3": "専用 D-Bus の org.freedesktop.secrets の所有者が追跡中のキーリングデーモンである",
    "I4": "store の後、隔離ディレクトリの data/keyrings/ にキーリングファイルがある",
    "I5": "隔離ディレクトリの runtime/keyring/ に制御ソケットがある",
    "I6": "既存のキーリングディレクトリが変化していない",
    "I7": "既存のセッションバスの org.freedesktop.secrets の所有者が変化していない",
    "I8": "secret-tool の store・lookup・clear が成功する",
    "T1": "D-Bus・キーリングのデーモンが監視プロセス（本プログラム）に引き取られ、識別情報を取得できる",
    "T2": "後片付けで、追跡したプロセスが SIGTERM だけで終了する",
    "T3": "起動したすべての子プロセス・子孫の終了を確認できた（タイムアウトしたものを含む）",
    "R1": "後片付けの後に子孫プロセス・隔離ディレクトリ・ソケットが残っていない",
    "N1": "開始前から存在した D-Bus・キーリング・Unity 関連のプロセスが終了していない",
    "S1": "パスワード・テスト用の値がログ・コマンドライン引数・環境変数に現れない",
}


class Interrupted(Exception):
    def __init__(self, signum):
        super().__init__("signal %d" % signum)
        self.signum = signum


class Abort(Exception):
    """確認項目の失敗などで、以降の処理を行わずに後片付けへ進む。"""


# ---------------------------------------------------------------------------
# ログ・結果
# ---------------------------------------------------------------------------

class Reporter:
    def __init__(self):
        self.log_fp = None
        self.log_dir = None
        self.checks = {}
        self.info = {}
        self.warnings = []
        self.test_mode = []
        # 秘密情報（bytearray への参照）。書き出す前の確認に使う。値そのものは記録しない
        self.secrets = []
        self.blocked = 0

    def contains_secret(self, text):
        if not self.secrets:
            return False
        data = text.encode("utf-8", "replace") if isinstance(text, str) else text
        return any(len(s) > 0 and bytes(s) in data for s in self.secrets)

    def open(self, log_dir):
        self.log_dir = log_dir
        fd = os.open(os.path.join(log_dir, "m0.log"),
                     os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC, 0o600)
        self.log_fp = os.fdopen(fd, "w", encoding="utf-8", buffering=1)

    def log(self, msg):
        ts = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        if self.contains_secret(msg):
            # 書き込む前に止める（S1 は FAIL になる）
            self.blocked += 1
            msg = "[BLOCKED: message withheld because it contained secret material]"
        line = "[%s] %s" % (ts, msg)
        try:
            sys.stderr.write(line + "\n")
            sys.stderr.flush()
        except OSError:
            pass
        if self.log_fp is not None:
            try:
                self.log_fp.write(line + "\n")
            except OSError:
                pass

    def set(self, cid, status, detail=None):
        prev = self.checks.get(cid)
        # 一度 FAIL になった項目は後で PASS に戻さない
        if prev is not None and prev["status"] == FAIL and status != FAIL:
            if detail:
                prev.setdefault("later", []).append({"status": status, "detail": detail})
            return
        if detail and self.contains_secret(json.dumps(detail, ensure_ascii=False, default=str)):
            self.blocked += 1
            detail = {"withheld": "detail contained secret material"}
        self.checks[cid] = {"status": status, "detail": detail if detail is not None else {}}
        self.log("CHECK %-3s %-4s %s" % (cid, status, CHECK_TITLES.get(cid, "")))
        if detail:
            self.log("      detail: %s" % json.dumps(detail, ensure_ascii=False, sort_keys=True))

    def warn(self, msg):
        if self.contains_secret(msg):
            self.blocked += 1
            msg = "[BLOCKED: warning withheld because it contained secret material]"
        self.warnings.append(msg)
        self.log("WARN  " + msg)

    def status(self, cid):
        c = self.checks.get(cid)
        return c["status"] if c else NOT_RUN

    def any_fail(self):
        return any(c["status"] == FAIL for c in self.checks.values())


R = Reporter()


def write_private(path, text):
    """0600 で原子的に書く。"""
    tmp = path + ".tmp.%d" % os.getpid()
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fp:
        fp.write(text)
        fp.flush()
        os.fsync(fp.fileno())
    os.replace(tmp, path)


# ---------------------------------------------------------------------------
# /proc の読み取り
# ---------------------------------------------------------------------------

def read_boot_id():
    with open("/proc/sys/kernel/random/boot_id", encoding="ascii") as fp:
        return fp.read().strip()


def read_stat(pid):
    """/proc/PID/stat を返す（最後の ')' 以降を分割）。読めなければ None。"""
    try:
        with open("/proc/%d/stat" % pid, "rb") as fp:
            data = fp.read().decode("utf-8", "replace")
    except OSError:
        return None
    rp = data.rfind(")")
    lp = data.find("(")
    if rp < 0 or lp < 0:
        return None
    comm = data[lp + 1:rp]
    rest = data[rp + 2:].split()
    # rest[0] がフィールド 3（state）。フィールド n は rest[n - 3]
    try:
        return {
            "comm": comm,
            "state": rest[0],
            "ppid": int(rest[1]),
            "pgid": int(rest[2]),
            "sid": int(rest[3]),
            "starttime": int(rest[19]),
        }
    except (IndexError, ValueError):
        return None


def read_uids(pid):
    try:
        with open("/proc/%d/status" % pid, encoding="utf-8", errors="replace") as fp:
            for line in fp:
                if line.startswith("Uid:"):
                    parts = line.split()
                    return int(parts[1]), int(parts[2])
    except OSError:
        pass
    return None


def read_exe(pid):
    try:
        return os.readlink("/proc/%d/exe" % pid)
    except OSError as e:
        return "<unreadable:%s>" % errno.errorcode.get(e.errno, str(e.errno))


def exe_ok(exe):
    return bool(exe) and not exe.startswith("<unreadable")


def identity(pid, boot_id):
    st = read_stat(pid)
    if st is None:
        return None
    uids = read_uids(pid)
    return {
        "pid": pid,
        "starttime": st["starttime"],
        "boot_id": boot_id,
        "uid_real": uids[0] if uids else None,
        "uid_effective": uids[1] if uids else None,
        "exe": read_exe(pid),
        "comm": st["comm"],
        "state": st["state"],
        "ppid": st["ppid"],
        "sid": st["sid"],
        "pgid": st["pgid"],
    }


def all_pids():
    out = []
    for name in os.listdir("/proc"):
        if name.isdigit():
            out.append(int(name))
    return out


def descendants_by_ppid(root):
    children = {}
    for pid in all_pids():
        st = read_stat(pid)
        if st is None:
            continue
        children.setdefault(st["ppid"], []).append(pid)
    out, stack = set(), [root]
    while stack:
        p = stack.pop()
        for c in children.get(p, ()):
            if c not in out:
                out.add(c)
                stack.append(c)
    return out


def descendants_by_children_file(root):
    """/proc/PID/task/TID/children を辿る。使えなければ None。"""
    out, stack = set(), [root]
    while stack:
        p = stack.pop()
        try:
            tids = os.listdir("/proc/%d/task" % p)
        except OSError:
            if p == root:
                return None
            continue
        for tid in tids:
            path = "/proc/%d/task/%s/children" % (p, tid)
            try:
                with open(path, encoding="ascii") as fp:
                    data = fp.read()
            except FileNotFoundError:
                if p == root:
                    return None
                continue
            except OSError:
                continue
            for tok in data.split():
                c = int(tok)
                if c not in out:
                    out.add(c)
                    stack.append(c)
    return out


def descendants():
    """自身の子孫（ゾンビを含む）。両方式の和集合。"""
    me = os.getpid()
    a = descendants_by_ppid(me)
    b = descendants_by_children_file(me)
    if b is not None:
        a |= b
    a.discard(me)
    return a


def ancestry(pid, limit=16):
    chain = []
    cur = pid
    for _ in range(limit):
        st = read_stat(cur)
        if st is None:
            break
        chain.append({"pid": cur, "comm": st["comm"]})
        if st["ppid"] <= 0:
            break
        cur = st["ppid"]
    return chain


def proc_alive_same(pid, starttime):
    st = read_stat(pid)
    return st is not None and st["starttime"] == starttime and st["state"] not in ("Z", "X")


def watched_processes(exclude):
    out = []
    for pid in all_pids():
        if pid in exclude:
            continue
        st = read_stat(pid)
        if st is None or st["state"] in ("Z", "X"):
            continue
        if st["comm"] in WATCH_COMMS:
            out.append({"pid": pid, "comm": st["comm"], "starttime": st["starttime"]})
    return sorted(out, key=lambda x: x["pid"])


def unix_sockets():
    """/proc/net/unix の (inode, path) の一覧。"""
    out = []
    try:
        with open("/proc/net/unix", encoding="utf-8", errors="replace") as fp:
            next(fp, None)
            for line in fp:
                parts = line.split(None, 7)
                if len(parts) < 7:
                    continue
                inode = int(parts[6])
                path = parts[7].strip() if len(parts) > 7 else ""
                out.append((inode, path))
    except OSError:
        pass
    return out


def fds_socket_inodes(pid):
    found = set()
    try:
        names = os.listdir("/proc/%d/fd" % pid)
    except OSError:
        return None
    for n in names:
        try:
            t = os.readlink("/proc/%d/fd/%s" % (pid, n))
        except OSError:
            continue
        if t.startswith("socket:[") and t.endswith("]"):
            found.add(int(t[8:-1]))
    return found


# ---------------------------------------------------------------------------
# subreaper・pidfd
# ---------------------------------------------------------------------------

_libc = None


def libc():
    global _libc
    if _libc is None:
        _libc = ctypes.CDLL(None, use_errno=True)
    return _libc


def set_subreaper():
    c = libc()
    if c.prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) != 0:
        e = ctypes.get_errno()
        return False, "prctl(PR_SET_CHILD_SUBREAPER) failed: %s" % errno.errorcode.get(e, e)
    val = ctypes.c_int(0)
    if c.prctl(PR_GET_CHILD_SUBREAPER, ctypes.byref(val), 0, 0, 0) != 0:
        e = ctypes.get_errno()
        return False, "prctl(PR_GET_CHILD_SUBREAPER) failed: %s" % errno.errorcode.get(e, e)
    if val.value != 1:
        return False, "PR_GET_CHILD_SUBREAPER returned %d" % val.value
    return True, "ok"


def pidfd_supported():
    return hasattr(os, "pidfd_open") and hasattr(signal, "pidfd_send_signal")


def open_pidfd_verified(pid, ident):
    """pidfd を取得し、取得後に starttime・uid・exe・boot_id を再確認する。

    戻り値 (pidfd or None, reason)。"""
    try:
        fd = os.pidfd_open(pid)
    except OSError as e:
        return None, "pidfd_open: %s" % errno.errorcode.get(e.errno, e.errno)
    now = identity(pid, ident["boot_id"])
    if now is None:
        os.close(fd)
        return None, "vanished after pidfd_open"
    if now["starttime"] != ident["starttime"]:
        os.close(fd)
        return None, "starttime mismatch (pid reused?)"
    if now["uid_real"] != ident["uid_real"]:
        os.close(fd)
        return None, "uid mismatch"
    if not exe_ok(ident["exe"]) or now["exe"] != ident["exe"]:
        os.close(fd)
        return None, "exe unavailable or mismatch"
    if read_boot_id() != ident["boot_id"]:
        os.close(fd)
        return None, "boot_id mismatch"
    return fd, "ok"


def pidfd_exited(fd, timeout):
    p = select.poll()
    p.register(fd, select.POLLIN)
    return bool(p.poll(int(timeout * 1000)))


# 自身が起動した子プロセス（Popen・fork）の記録。pid -> entry
SPAWNED = {}
REAPED = {}


def register_spawn(pid, kind, name, purpose, popen=None):
    """自身の直接の子を記録する。回収前の直接の子は PID が再利用されないため、
    この時点で取得した pidfd は確実にそのプロセスを指す（所有権の根拠）。"""
    st = read_stat(pid)
    fd = None
    if pidfd_supported():
        try:
            fd = os.pidfd_open(pid)
        except OSError:
            fd = None
    entry = {"pid": pid, "kind": kind, "name": name, "purpose": purpose,
             "starttime": st["starttime"] if st else None, "pidfd": fd, "popen": popen,
             "exit": None, "timed_out": False, "term_sent": False}
    SPAWNED[pid] = entry
    return entry


def mark_exit(pid, how):
    e = SPAWNED.get(pid)
    if e is not None and e["exit"] is None:
        e["exit"] = how


def waitpid_mark(pid, flags=0):
    try:
        wp, status = os.waitpid(pid, flags)
    except ChildProcessError:
        return 0, 0
    if wp == pid:
        REAPED[pid] = status
        mark_exit(pid, "reaped")
    return wp, status


def reap_all():
    """自身の子でゾンビになったものを回収し、終了を記録する。"""
    reaped = []
    while True:
        try:
            pid, status = os.waitpid(-1, os.WNOHANG)
        except ChildProcessError:
            break
        if pid == 0:
            break
        REAPED[pid] = status
        mark_exit(pid, "reaped")
        reaped.append((pid, status))
    return reaped


def spawn_exited(entry):
    """直接の子の終了を確認できたか。"""
    if entry["exit"] is not None:
        return True
    p = entry["popen"]
    if p is not None and p.poll() is not None:
        entry["exit"] = "waited"
        return True
    if entry["pidfd"] is not None and pidfd_exited(entry["pidfd"], 0):
        # 終了済み（未回収のゾンビを含む）。回収は reap_all で行う
        reap_all()
        if entry["exit"] is None:
            entry["exit"] = "pidfd"
        return True
    return False


def terminate_own_child(entry, wait):
    """自身が起動した直接の子に SIGTERM を送り、wait 秒まで終了を待つ。SIGKILL は送らない。
    送信は起動直後に取得した pidfd 経由で行う（PID の再利用で別のプロセスに送らない）。"""
    if spawn_exited(entry):
        return True
    try:
        if entry["pidfd"] is not None:
            signal.pidfd_send_signal(entry["pidfd"], signal.SIGTERM)
        elif entry["popen"] is not None:
            entry["popen"].send_signal(signal.SIGTERM)
        else:
            return False
        entry["term_sent"] = True
    except ProcessLookupError:
        pass
    except OSError:
        return False
    deadline = time.monotonic() + wait
    while True:
        if spawn_exited(entry):
            return True
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.1)


def close_spawn_pidfds():
    for e in SPAWNED.values():
        if e["pidfd"] is not None:
            try:
                os.close(e["pidfd"])
            except OSError:
                pass
            e["pidfd"] = None


def public_spawn(e):
    return {"pid": e["pid"], "kind": e["kind"], "name": e["name"], "purpose": e["purpose"],
            "timed_out": e["timed_out"], "term_sent": e["term_sent"], "exit": e["exit"]}


# ---------------------------------------------------------------------------
# 外部コマンドの出力の扱い
#   標準エラー・想定外の標準出力は保存しない。記録するのは、バイト数・行数と、
#   許可した定型メッセージに一致したかどうか（パターンの ID）だけとする。
# ---------------------------------------------------------------------------

KNOWN_STDERR = (
    ("address_in_use", r"Address already in use"),
    ("permission_denied", r"Permission denied"),
    ("no_such_file", r"No such file or directory"),
    ("dbus_failed_to_start", r"Failed to start message bus"),
    ("dbus_unknown_option", r"[Uu]nknown (command line )?(argument|option)"),
    ("dbus_cannot_autolaunch", r"[Cc]annot autolaunch"),
    ("dbus_no_reply", r"NoReply|Did not receive a reply"),
    ("dbus_service_unknown", r"ServiceUnknown|was not provided by any \.service files"),
    ("keyring_bus_connect_failed", r"couldn't connect to dbus|Couldn't connect to session bus"),
    ("keyring_control_dir", r"control directory"),
    ("keyring_already_running", r"already running"),
    ("secret_locked", r"[Ll]ocked"),
    ("secret_not_found", r"No such secret|not found"),
)


def diag_stderr(data):
    if not data:
        return {"bytes": 0}
    text = data.decode("utf-8", "replace")
    known = [k for k, pat in KNOWN_STDERR if re.search(pat, text)]
    return {"bytes": len(data), "lines": len(text.splitlines()), "known": known}


DBUS_ERROR_RE = re.compile(r"\b(org\.freedesktop\.DBus\.Error\.[A-Za-z]+)\b")
SAFE_PATH_RE = re.compile(r"^/[A-Za-z0-9._/-]{1,200}$")
DBUS_ADDRESS_RE = re.compile(r"^unix:path=(/[A-Za-z0-9._/-]{1,200})(,guid=[0-9a-f]{32})?$")
VERSION_RE = re.compile(r"^[A-Za-z0-9 ._:+~()-]{1,80}$")


def classify_dbus_error(rc, err, timed_out):
    if timed_out:
        return "timeout"
    m = DBUS_ERROR_RE.search(err.decode("utf-8", "replace"))
    return m.group(1) if m else "rc=%s" % rc


def describe_exception(e):
    """例外の種類・errno・発生箇所だけを返す（メッセージは秘密を含み得るため使わない）。"""
    d = {"type": type(e).__name__}
    if isinstance(e, OSError) and e.errno is not None:
        d["errno"] = errno.errorcode.get(e.errno, str(e.errno))
    tb = traceback.extract_tb(e.__traceback__) if e.__traceback__ else []
    if tb:
        fr = tb[-1]
        d["at"] = "%s:%d %s" % (os.path.basename(fr.filename), fr.lineno, fr.name)
    return d


# ---------------------------------------------------------------------------
# 外部コマンド（SIGTERM だけでタイムアウト処理する）
# ---------------------------------------------------------------------------

def _close_pipes(proc):
    for f in (proc.stdin, proc.stdout, proc.stderr):
        if f is not None:
            try:
                f.close()
            except OSError:
                pass


def run_cmd(argv, env, stdin_data=None, timeout=10.0, purpose=""):
    """子プロセスを実行し、(rc, stdout_bytes, stderr_bytes, timed_out) を返す。

    stdin_data は標準入力でだけ渡す（引数・環境変数には入れない）。
    タイムアウト時は SIGTERM だけを送り、SIGKILL は送らない。終了を確認できなかった子は
    SPAWNED に未終了として残り、後片付けで再度確認される（T3）。
    stderr_bytes は呼び出し側で diag_stderr() に通し、内容をそのまま記録しない。"""
    proc = subprocess.Popen(argv, env=env, stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            close_fds=True)
    entry = register_spawn(proc.pid, "command", os.path.basename(argv[0]), purpose, proc)
    try:
        out, err = proc.communicate(input=stdin_data, timeout=timeout)
        mark_exit(proc.pid, "waited")
        return proc.returncode, out, err, False
    except subprocess.TimeoutExpired:
        entry["timed_out"] = True
        R.log("timeout: %s (%s) pid=%d after %.0fs -> SIGTERM" % (entry["name"], purpose, proc.pid, timeout))
        exited = terminate_own_child(entry, TIMEOUT_AFTER_TERM)
        out, err = b"", b""
        if exited:
            try:
                out, err = proc.communicate(timeout=1)
            except subprocess.TimeoutExpired:
                # 子孫がパイプを保持している。子孫は後片付けで追跡・停止する
                pass
        else:
            R.log("timeout: %s pid=%d did not exit after SIGTERM (recorded; re-checked in cleanup; no SIGKILL)"
                  % (entry["name"], proc.pid))
        _close_pipes(proc)
        return proc.returncode, out, err, True
    except BaseException:
        terminate_own_child(entry, 0)
        _close_pipes(proc)
        raise


def launch_forking(argv, env, workdir, name, stdin_data=None, timeout=None, purpose=""):
    """--fork 型のデーモンを起動する。

    標準出力・標準エラーは隔離ディレクトリ内のファイル（0600）に向ける（デーモンがパイプを
    保持したままになって読み取りが止まることを避ける）。起動元（直接の子）の終了を待ち、
    タイムアウトした場合は SIGTERM で停止を試みる（SIGKILL は送らない）。
    (proc, rc, stdout_path, stderr_path, timed_out) を返す。rc が None なら起動元の終了を確認できていない。"""
    if timeout is None:
        timeout = TIMEOUT_DAEMON_START
    out_path = os.path.join(workdir, name + ".stdout")
    err_path = os.path.join(workdir, name + ".stderr")
    out_fd = os.open(out_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC, 0o600)
    err_fd = os.open(err_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC, 0o600)
    try:
        proc = subprocess.Popen(argv, env=env,
                                stdin=subprocess.PIPE if stdin_data is not None else subprocess.DEVNULL,
                                stdout=out_fd, stderr=err_fd, close_fds=True,
                                start_new_session=True)
    finally:
        os.close(out_fd)
        os.close(err_fd)
    entry = register_spawn(proc.pid, "launcher", name, purpose or name, proc)
    R.log("started %s launcher pid=%d" % (name, proc.pid))
    try:
        if stdin_data is not None:
            try:
                proc.stdin.write(stdin_data)
            except BrokenPipeError:
                pass
            finally:
                proc.stdin.close()
        try:
            rc = proc.wait(timeout=timeout)
            mark_exit(proc.pid, "waited")
            return proc, rc, out_path, err_path, False
        except subprocess.TimeoutExpired:
            entry["timed_out"] = True
            R.log("timeout: %s launcher pid=%d did not exit within %.0fs -> SIGTERM" % (name, proc.pid, timeout))
            if terminate_own_child(entry, TIMEOUT_AFTER_TERM):
                R.log("timeout: %s launcher pid=%d exited after SIGTERM" % (name, proc.pid))
            else:
                R.log("timeout: %s launcher pid=%d did not exit after SIGTERM (recorded; re-checked in cleanup; no SIGKILL)"
                      % (name, proc.pid))
            return proc, None, out_path, err_path, True
    except BaseException:
        terminate_own_child(entry, 0)
        raise


def read_small(path, limit=4096):
    try:
        with open(path, "rb") as fp:
            return fp.read(limit)
    except OSError:
        return b""


def wait_lines(path, n, timeout):
    deadline = time.monotonic() + timeout
    while True:
        lines = [x for x in read_small(path).decode("utf-8", "replace").splitlines() if x.strip()]
        if len(lines) >= n or time.monotonic() >= deadline:
            return lines
        time.sleep(0.1)


# ---------------------------------------------------------------------------
# D-Bus 問い合わせ（dbus-send。NameHasOwner など、サービスの起動を伴わないものだけ）
# ---------------------------------------------------------------------------

def dbus_call(tools, address, env, method, *args):
    argv = [tools["dbus-send"], "--bus=" + address, "--print-reply",
            "--dest=org.freedesktop.DBus", "/org/freedesktop/DBus",
            "org.freedesktop.DBus." + method] + list(args)
    rc, out, err, to = run_cmd(argv, env, timeout=TIMEOUT_DBUS_SEND, purpose="dbus " + method)
    if rc != 0 or to:
        return None, classify_dbus_error(rc, err, to)
    return out.decode("utf-8", "replace"), None


def parse_reply_scalar(text):
    """dbus-send --print-reply の最初の値を返す。"""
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
    out = []
    for line in text.splitlines()[1:]:
        s = line.strip()
        if s.startswith("string "):
            out.append(s[7:].strip().strip('"'))
    return out


def secrets_owner(tools, address, env):
    """org.freedesktop.secrets の所有者（unique name・PID）。所有者なしなら owner=None。"""
    out, err = dbus_call(tools, address, env, "NameHasOwner", "string:org.freedesktop.secrets")
    if out is None:
        return {"error": "NameHasOwner: " + err}
    if not parse_reply_scalar(out):
        return {"owner": None, "pid": None}
    out, err = dbus_call(tools, address, env, "GetNameOwner", "string:org.freedesktop.secrets")
    if out is None:
        return {"error": "GetNameOwner: " + err}
    unique = parse_reply_scalar(out)
    out, err = dbus_call(tools, address, env, "GetConnectionUnixProcessID", "string:" + str(unique))
    if out is None:
        return {"owner": unique, "pid": None, "error": "GetConnectionUnixProcessID: " + err}
    return {"owner": unique, "pid": parse_reply_scalar(out)}


# ---------------------------------------------------------------------------
# 既存キーリング・既存セッションバスの記録
# ---------------------------------------------------------------------------

def existing_keyring_dirs(orig_env, uid):
    cands = []
    home = orig_env.get("HOME")
    if home:
        cands.append(os.path.join(home, ".local/share/keyrings"))
    cands += ["/root/.local/share/keyrings", "/home/hatch/.local/share/keyrings"]
    xdh = orig_env.get("XDG_DATA_HOME")
    if xdh:
        cands.append(os.path.join(xdh, "keyrings"))
    xrd = orig_env.get("XDG_RUNTIME_DIR")
    if xrd:
        cands.append(os.path.join(xrd, "keyring"))
    cands.append("/run/user/%d/keyring" % uid)
    seen, out = set(), []
    for c in cands:
        n = os.path.normpath(c)
        if n not in seen:
            seen.add(n)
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
            snap[d] = {"error": errno.errorcode.get(e.errno, str(e.errno))}
            continue
        entry = {"dir_mtime_ns": st.st_mtime_ns, "dir_ino": st.st_ino,
                 "is_dir": stat.S_ISDIR(st.st_mode), "files": {}}
        if stat.S_ISDIR(st.st_mode):
            try:
                names = sorted(os.listdir(d))
            except OSError as e:
                entry["error"] = errno.errorcode.get(e.errno, str(e.errno))
                names = []
            for n in names:
                try:
                    fst = os.lstat(os.path.join(d, n))
                except OSError:
                    entry["files"][n] = None
                    continue
                entry["files"][n] = {"type": stat.S_IFMT(fst.st_mode), "size": fst.st_size,
                                     "mtime_ns": fst.st_mtime_ns, "ino": fst.st_ino}
        snap[d] = entry
    return snap


def diff_snapshots(a, b):
    changes = []
    for d in sorted(set(a) | set(b)):
        x, y = a.get(d), b.get(d)
        if x == y:
            continue
        if x is None or y is None or "files" not in (x or {}) or "files" not in (y or {}):
            changes.append({"dir": d, "change": "dir_state",
                            "before": "absent" if x is None else "present",
                            "after": "absent" if y is None else "present"})
            continue
        for k in ("dir_mtime_ns", "dir_ino"):
            if x.get(k) != y.get(k):
                changes.append({"dir": d, "change": k})
        for n in sorted(set(x["files"]) | set(y["files"])):
            fx, fy = x["files"].get(n), y["files"].get(n)
            if fx != fy:
                changes.append({"dir": d, "file": n,
                                "before": fx, "after": fy})
    return changes


def existing_bus_addresses(orig_env, uid):
    addrs = []
    a = orig_env.get("DBUS_SESSION_BUS_ADDRESS")
    if a:
        if a.startswith("unix:"):
            addrs.append(a)
        else:
            R.warn("既存の DBUS_SESSION_BUS_ADDRESS が unix: ではないため問い合わせない（autolaunch 等を避ける）")
    p = "/run/user/%d/bus" % uid
    try:
        if stat.S_ISSOCK(os.stat(p).st_mode):
            cand = "unix:path=" + p
            if cand not in addrs:
                addrs.append(cand)
    except OSError:
        pass
    return addrs


def existing_bus_state(tools, addrs, env):
    out = {}
    for a in addrs:
        out[a] = secrets_owner(tools, a, env)
    return out


# ---------------------------------------------------------------------------
# 本体
# ---------------------------------------------------------------------------

class M0:
    def __init__(self, args):
        self.args = args
        self.uid = os.getuid()
        self.me = os.getpid()
        self.boot_id = read_boot_id()
        self.orig_env = dict(os.environ)
        self.session_id = base64.b32encode(os.urandom(10)).decode("ascii").lower()
        self.tmp = None
        self.tracked = {}       # pid -> {"role", "ident", "pidfd"}
        self.pre_watch = []
        self.pre_desc = set()
        self.tools = {}
        self.bus_address = None
        self.password = None    # bytearray。ログ・ファイル・引数・環境変数に出さない
        self.test_value = None  # bytearray。同上
        self.in_cleanup = False
        self.pending_signal = None
        self.cleanup_done = False
        self.subreaper_ok = False
        self.my_starttime = read_stat(self.me)["starttime"]
        self.snap0 = None
        self.kdirs = []
        self.bus_addrs = []
        self.bus0 = None

    # --- 環境変数 -----------------------------------------------------------

    def base_env(self):
        env = dict(self.orig_env)
        for k in ("DBUS_SESSION_BUS_ADDRESS", "DBUS_STARTER_ADDRESS", "DBUS_STARTER_BUS_TYPE",
                  "GNOME_KEYRING_CONTROL", "GNOME_KEYRING_PID", "SSH_AUTH_SOCK",
                  "XDG_RUNTIME_DIR", "XDG_DATA_HOME", "DISPLAY", "WAYLAND_DISPLAY"):
            env.pop(k, None)
        return env

    def daemon_env(self):
        env = self.base_env()
        env["XDG_RUNTIME_DIR"] = os.path.join(self.tmp, "runtime")
        env["XDG_DATA_HOME"] = os.path.join(self.tmp, "data")
        return env

    def client_env(self):
        env = self.base_env()
        env["DBUS_SESSION_BUS_ADDRESS"] = self.bus_address
        return env

    # --- 補助 ---------------------------------------------------------------

    def pause(self, phase):
        if self.args.test_pause_at != phase:
            return
        path = os.path.join(R.log_dir, "pause." + phase)
        write_private(path, "remove this file to continue\n")
        R.log("TEST PAUSE at %s: remove %s to continue (max %ds)" % (phase, path, TIMEOUT_PAUSE))
        deadline = time.monotonic() + TIMEOUT_PAUSE
        while os.path.exists(path) and time.monotonic() < deadline:
            time.sleep(0.2)
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass
        R.log("TEST PAUSE released (%s)" % phase)

    def track(self, pid, role):
        ident = identity(pid, self.boot_id)
        if ident is None:
            return None
        fd = None
        reason = "no exe"
        if exe_ok(ident["exe"]):
            fd, reason = open_pidfd_verified(pid, ident)
        ident["ancestry"] = ancestry(pid)
        ident["reparented_to_supervisor"] = (ident["ppid"] == self.me)
        self.tracked[pid] = {"role": role, "ident": ident, "pidfd": fd, "pidfd_note": reason}
        R.log("tracked pid=%d role=%s exe=%s ppid=%d sid=%d pgid=%d starttime=%d pidfd=%s" % (
            pid, role, ident["exe"], ident["ppid"], ident["sid"], ident["pgid"],
            ident["starttime"], "yes" if fd is not None else "no(%s)" % reason))
        return self.tracked[pid]

    def new_descendants_with_exe(self, basename):
        out = []
        for pid in sorted(descendants()):
            if pid in self.tracked:
                continue
            st = read_stat(pid)
            if st is None or st["state"] in ("Z", "X"):
                continue
            exe = read_exe(pid)
            if exe_ok(exe) and os.path.basename(exe) == basename:
                out.append(pid)
        return out

    def track_new_descendants(self, role):
        """まだ記録していない子孫（ゾンビを除く）をすべて記録する。起動に失敗した場合に、
        起動元・デーモンが残した子孫を漏れなく後片付けの対象にするため。"""
        found = []
        for pid in sorted(descendants()):
            if pid in self.tracked:
                continue
            st = read_stat(pid)
            if st is None or st["state"] in ("Z", "X"):
                continue
            if pid in SPAWNED and SPAWNED[pid]["kind"] == "command":
                continue  # run_cmd の子（dbus-send など）は SPAWNED で終了を確認する
            if self.track(pid, role):
                found.append({"pid": pid, "comm": st["comm"]})
        return found

    # --- 事前の記録・パッケージ -------------------------------------------

    def leftover_dirs(self):
        lefts = sorted(glob.glob(os.path.join(TMP_PARENT, TMP_PREFIX + "*")))
        for d in lefts:
            R.warn("以前の実行の隔離ディレクトリが残っている（削除しない。内容を確認して手動で対応）: %s" % d)
        R.info["leftover_dirs_before"] = lefts

    def check_packages(self):
        bin_dir = self.args.test_bin_dir or DEFAULT_BIN_DIR
        missing_pkgs = []
        dpkg = shutil.which("dpkg-query", path="/usr/bin:/bin")
        pkg_state = {}
        if dpkg:
            for p in PACKAGES:
                rc, out, _, _ = run_cmd([dpkg, "-W", "-f=${Status}", p], self.base_env(), timeout=30,
                                         purpose="package check")
                ok = rc == 0 and out.decode("utf-8", "replace").strip() == "install ok installed"
                pkg_state[p] = ok
                if not ok:
                    missing_pkgs.append(p)
        else:
            pkg_state["dpkg-query"] = False
        if missing_pkgs and self.args.install_packages and dpkg:
            self.install_packages(missing_pkgs)
            missing_pkgs = []
            for p in PACKAGES:
                rc, out, _, _ = run_cmd([dpkg, "-W", "-f=${Status}", p], self.base_env(), timeout=30,
                                         purpose="package check")
                ok = rc == 0 and out.decode("utf-8", "replace").strip() == "install ok installed"
                pkg_state[p] = ok
                if not ok:
                    missing_pkgs.append(p)
        missing_tools = []
        for t in TOOLS:
            path = os.path.join(bin_dir, t)
            if not os.access(path, os.X_OK):
                path = os.path.join(DEFAULT_BIN_DIR, t)
            if os.access(path, os.X_OK):
                self.tools[t] = path
            else:
                missing_tools.append(t)
        versions = {}
        for t in ("dbus-daemon", "gnome-keyring-daemon"):
            if t in self.tools:
                rc, out, _, to = run_cmd([self.tools[t], "--version"], self.base_env(), timeout=10,
                                         purpose="version")
                first = (out.decode("utf-8", "replace").strip().splitlines() or [""])[0]
                # 想定した書式の 1 行目だけを記録する
                versions[t] = first if VERSION_RE.match(first) else {"unrecognized_bytes": len(out), "rc": rc,
                                                                     "timeout": to}
        detail = {"packages": pkg_state, "tools": self.tools, "versions": versions}
        if missing_pkgs and not self.args.test_bin_dir:
            detail["missing_packages"] = missing_pkgs
        if missing_tools:
            detail["missing_tools"] = missing_tools
        if missing_tools or (missing_pkgs and not self.args.test_bin_dir):
            R.set("P0", FAIL, detail)
            R.log("必要なパッケージがありません。--install-packages を付けて実行するか、次を手動で実行してください:")
            R.log("  apt-get install -y --no-install-recommends " + " ".join(PACKAGES))
            return False
        R.set("P0", PASS, detail)
        return True

    def install_packages(self, missing):
        if self.uid != 0:
            R.log("--install-packages は root でだけ実行できる")
            return
        apt_log = os.path.join(R.log_dir, "apt.log")
        env = self.base_env()
        env["DEBIAN_FRONTEND"] = "noninteractive"
        for argv in (["apt-get", "update"],
                     ["apt-get", "-o", "DPkg::Lock::Timeout=120", "install", "-y",
                      "--no-install-recommends"] + list(PACKAGES)):
            R.log("run: %s" % " ".join(argv))
            rc, out, err, to = run_cmd(argv, env, timeout=TIMEOUT_APT, purpose="apt-get")
            with open(apt_log, "ab") as fp:
                os.chmod(apt_log, 0o600)
                fp.write(out + err)
            R.log("  rc=%s timeout=%s (詳細は apt.log)" % (rc, to))
            if rc != 0 or to:
                return

    # --- C1・C2・C3: subreaper と pidfd --------------------------------------

    def probe_tracking(self):
        if not self.subreaper_ok:
            raise Abort()
        if not pidfd_supported():
            R.set("C2", FAIL, {"error": "os.pidfd_open または signal.pidfd_send_signal がない"})
            raise Abort()
        R.info["children_file_available"] = descendants_by_children_file(self.me) is not None

        patterns = ("direct", "double_fork", "setsid_double_fork", "parent_exits_immediately")
        results = {}
        probes = {}
        for pat in patterns:
            gpid = self.spawn_probe(pat)
            ident = identity(gpid, self.boot_id) if gpid else None
            info = {"pid": gpid}
            if ident is None:
                info["error"] = "probe not found"
            else:
                info.update({"ppid": ident["ppid"], "sid": ident["sid"],
                             "reparented_to_supervisor": ident["ppid"] == self.me,
                             "in_descendants": gpid in descendants(),
                             "exe_readable": exe_ok(ident["exe"])})
                probes[gpid] = ident
            results[pat] = info
        c1_ok = all(r.get("reparented_to_supervisor") and r.get("in_descendants") for r in results.values())
        R.set("C1", PASS if c1_ok else FAIL, {"probes": results})
        c3_ok = all(r.get("exe_readable") for r in results.values())
        R.set("C3", PASS if c3_ok else FAIL, {"probes": {k: v.get("exe_readable") for k, v in results.items()}})

        # C2: pidfd_open → starttime 等の再確認 → pidfd_send_signal(SIGTERM) → 終了確認
        c2 = {}
        for gpid, ident in probes.items():
            fd, reason = open_pidfd_verified(gpid, ident)
            if fd is None:
                c2[gpid] = {"ok": False, "reason": reason}
                continue
            try:
                signal.pidfd_send_signal(fd, signal.SIGTERM)
                exited = pidfd_exited(fd, 5.0)
                wp, status = waitpid_mark(gpid, 0 if exited else os.WNOHANG)
                c2[gpid] = {"ok": exited and wp == gpid and os.WIFSIGNALED(status)
                            and os.WTERMSIG(status) == signal.SIGTERM,
                            "exited": exited, "reaped": wp == gpid}
            except OSError as e:
                c2[gpid] = {"ok": False, "reason": "pidfd_send_signal: %s" % errno.errorcode.get(e.errno, e.errno)}
            finally:
                os.close(fd)
        c2_ok = len(c2) == len(patterns) and all(v["ok"] for v in c2.values())
        R.set("C2", PASS if c2_ok else FAIL, {str(k): v for k, v in c2.items()})
        reap_all()
        if not (c1_ok and c2_ok and c3_ok):
            raise Abort()

    def spawn_probe(self, pattern):
        """プローブの子孫を作り、その PID を返す。プローブは sleep だけを行い PROBE_SLEEP 秒で自ら終了する。"""
        r, w = os.pipe()
        pid = os.fork()
        if pid == 0:
            try:
                os.close(r)
                for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                    signal.signal(s, signal.SIG_DFL)
                if pattern == "direct":
                    os.write(w, b"%d\n" % os.getpid())
                    os.close(w)
                    self._probe_sleep()
                if pattern == "setsid_double_fork":
                    os.setsid()
                mid = os.getpid()
                p2 = os.fork()
                if p2 == 0:
                    if pattern == "parent_exits_immediately":
                        # 中間の親が終了するのを待ってから自分の PID を知らせる（最大 2 秒）
                        end = time.monotonic() + 2
                        while os.getppid() == mid and time.monotonic() < end:
                            time.sleep(0.01)
                    os.write(w, b"%d\n" % os.getpid())
                    os.close(w)
                    self._probe_sleep()
                if pattern != "parent_exits_immediately":
                    time.sleep(0.2)  # 孫が PID を知らせた後に中間の親が終了する
                os._exit(0)
            except BaseException:
                os._exit(1)
        register_spawn(pid, "fork", "probe", pattern)
        os.close(w)
        data = b""
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            rl, _, _ = select.select([r], [], [], 0.2)
            if rl:
                chunk = os.read(r, 64)
                if not chunk:
                    break
                data += chunk
                if data.endswith(b"\n"):
                    break
        os.close(r)
        if pattern != "direct":
            waitpid_mark(pid, 0)
        try:
            gpid = int(data.strip())
        except ValueError:
            return None
        st = read_stat(gpid)
        if gpid not in SPAWNED and st is not None and st["ppid"] == self.me:
            # 引き取った孫（自身の直接の子になったもの）も記録する
            register_spawn(gpid, "fork", "probe-grandchild", pattern)
        return gpid

    @staticmethod
    def _probe_sleep():
        os.closerange(3, 1024)
        time.sleep(PROBE_SLEEP)
        os._exit(0)

    # --- 隔離ディレクトリ ---------------------------------------------------

    def make_tmp(self):
        import tempfile
        self.tmp = tempfile.mkdtemp(prefix=TMP_PREFIX, dir=TMP_PARENT)
        st = os.lstat(self.tmp)
        for sub in ("runtime", "runtime/keyring", "data", "supervisor", "login"):
            os.mkdir(os.path.join(self.tmp, sub), 0o700)
        write_private(os.path.join(self.tmp, MARKER_NAME),
                      "session_id\t%s\nboot_id\t%s\npid\t%d\n" % (self.session_id, self.boot_id, self.me))
        ok = (stat.S_ISDIR(st.st_mode) and stat.S_IMODE(st.st_mode) == 0o700
              and st.st_uid == self.uid
              and os.path.realpath(self.tmp) == self.tmp
              and self.tmp.startswith(os.path.join(TMP_PARENT, TMP_PREFIX)))
        R.info["tmp_dir"] = self.tmp
        R.info["session_id"] = self.session_id
        R.set("D0", PASS if ok else FAIL, {"path": self.tmp, "mode": oct(stat.S_IMODE(st.st_mode)),
                                           "uid": st.st_uid})
        if not ok:
            raise Abort()

    # --- D-Bus ---------------------------------------------------------------

    def start_dbus(self):
        sock = os.path.join(self.tmp, "runtime", "bus")
        want = "unix:path=" + sock
        argv = [self.tools["dbus-daemon"], "--session", "--fork", "--print-address=1",
                "--print-pid=1", "--address=" + want]
        # 起動前から存在する子孫（これまでのコマンドが残したものなど）を先に記録し、起動で現れたものと区別する
        self.track_new_descendants("other-descendant")
        _, rc, out_path, err_path, timed_out = launch_forking(
            argv, self.daemon_env(), os.path.join(self.tmp, "supervisor"), "dbus-daemon")
        lines = wait_lines(out_path, 2, 0 if timed_out else TIMEOUT_DAEMON_START)
        # 標準出力は想定した書式（アドレス・PID）の行だけを採用する。標準エラーは内容を記録しない
        addr, printed_pid = "", None
        if lines and DBUS_ADDRESS_RE.match(lines[0].strip()):
            addr = lines[0].strip()
        if len(lines) >= 2 and lines[1].strip().isdigit():
            printed_pid = int(lines[1].strip())
        stdout_diag = {"lines": len(lines), "address_format_ok": bool(addr),
                       "pid_format_ok": printed_pid is not None}
        stderr_diag = diag_stderr(read_small(err_path))
        R.log("dbus-daemon launcher rc=%s timed_out=%s address=%s pid=%s stdout=%s stderr=%s" % (
            rc, timed_out, addr or "-", printed_pid, json.dumps(stdout_diag), json.dumps(stderr_diag)))
        # 追跡: 自身の子孫に現れた dbus-daemon（--fork で親を失い、subreaper の自身に引き取られる）
        cands = self.new_descendants_with_exe("dbus-daemon")
        for pid in cands:
            self.track(pid, "dbus-daemon")
        leftovers = self.track_new_descendants("dbus-launch-leftover")
        tracked = [p for p, t in self.tracked.items() if t["role"] == "dbus-daemon"]
        R.info["dbus"] = {"launcher_rc": rc, "launcher_timed_out": timed_out, "address": addr,
                          "printed_pid": printed_pid, "tracked_pids": tracked, "other_descendants": leftovers,
                          "stdout": stdout_diag, "stderr": stderr_diag}
        if timed_out or rc != 0:
            R.set("I1", FAIL, {"reason": "dbus-daemon launcher failed", "launcher_rc": rc,
                               "launcher_timed_out": timed_out, "stderr": stderr_diag,
                               "tracked": tracked, "other_descendants": leftovers})
            raise Abort()
        addr_ok = addr == want or addr.startswith(want + ",")
        if not addr_ok:
            R.set("I1", FAIL, {"reason": "printed address is not the isolated socket",
                               "printed_address": addr or {"unexpected_format": stdout_diag},
                               "expected_prefix": want})
            raise Abort()
        self.bus_address = want
        # I1
        try:
            sst = os.lstat(sock)
            pst = os.lstat(os.path.dirname(sock))
            i1 = {"socket": sock, "is_socket": stat.S_ISSOCK(sst.st_mode), "socket_uid": sst.st_uid,
                  "parent_mode": oct(stat.S_IMODE(pst.st_mode)), "parent_uid": pst.st_uid}
            i1_ok = (stat.S_ISSOCK(sst.st_mode) and sst.st_uid == self.uid
                     and stat.S_IMODE(pst.st_mode) == 0o700 and pst.st_uid == self.uid)
        except OSError as e:
            i1, i1_ok = {"socket": sock, "error": describe_exception(e)}, False
        R.set("I1", PASS if i1_ok else FAIL, i1)
        # T1（D-Bus 分）
        t1 = {"dbus_tracked": tracked,
              "printed_pid_matches": printed_pid is not None and tracked == [printed_pid]}
        if len(tracked) != 1 or not t1["printed_pid_matches"]:
            R.set("T1", FAIL, t1)
            R.set("I2", FAIL, {"reason": "tracked dbus-daemon is not exactly one / --print-pid mismatch",
                               "tracked": tracked, "printed_pid": printed_pid})
            raise Abort()
        dpid = tracked[0]
        t = self.tracked[dpid]
        if not (t["ident"]["reparented_to_supervisor"] and t["pidfd"] is not None):
            R.set("T1", FAIL, {"dbus": self.public_ident(dpid)})
            raise Abort()
        R.info["t1_dbus"] = self.public_ident(dpid)
        # I2: ソケット inode の提供者が追跡中の dbus-daemon であること
        inodes = [ino for ino, path in unix_sockets() if path == sock]
        holders = {}
        for ino in inodes:
            for pid in all_pids():
                s = fds_socket_inodes(pid)
                if s and ino in s:
                    holders.setdefault(ino, []).append(pid)
        listen_holders = sorted({p for v in holders.values() for p in v})
        # 起動確認（GetId）と補強材料（GetConnectionUnixProcessID org.freedesktop.DBus）
        out, err = dbus_call(self.tools, self.bus_address, self.client_env(), "GetId")
        getid_ok = out is not None
        out2, err2 = dbus_call(self.tools, self.bus_address, self.client_env(),
                               "GetConnectionUnixProcessID", "string:org.freedesktop.DBus")
        bus_pid = parse_reply_scalar(out2) if out2 else None
        i2 = {"socket_inodes": inodes, "holders": listen_holders, "tracked_dbus_pid": dpid,
              "GetId_ok": getid_ok, "bus_self_reported_pid": bus_pid,
              "bus_self_reported_pid_error": err2}
        i2_ok = bool(inodes) and listen_holders == [dpid] and getid_ok and bus_pid in (None, dpid)
        if bus_pid is not None and bus_pid != dpid:
            i2["reason"] = "supporting evidence contradicts tracking"
        R.set("I2", PASS if i2_ok else FAIL, i2)
        if not (i1_ok and i2_ok):
            raise Abort()

    # --- キーリング ----------------------------------------------------------

    def start_keyring(self):
        ctl = os.path.join(self.tmp, "runtime", "keyring")
        argv = [self.tools["gnome-keyring-daemon"], "--unlock", "--components=secrets",
                "--control-directory=" + ctl]
        env = self.daemon_env()
        env["DBUS_SESSION_BUS_ADDRESS"] = self.bus_address
        self.password = bytearray(base64.b64encode(os.urandom(32)))
        R.secrets.append(self.password)
        self.track_new_descendants("other-descendant")
        _, rc, out_path, err_path, timed_out = launch_forking(
            argv, env, os.path.join(self.tmp, "supervisor"), "gnome-keyring-daemon",
            stdin_data=bytes(self.password))
        raw_lines = wait_lines(out_path, 1, 0 if timed_out else 3)
        # 標準出力は GNOME_KEYRING_CONTROL=<パス> の行だけを採用する。標準エラーは内容を記録しない
        printed_ctl, unexpected = [], 0
        for x in raw_lines:
            k, _, v = x.strip().partition("=")
            if k == "GNOME_KEYRING_CONTROL" and SAFE_PATH_RE.match(v):
                printed_ctl.append(v)
            elif k == "SSH_AUTH_SOCK" and SAFE_PATH_RE.match(v):
                pass
            else:
                unexpected += 1
        stdout_diag = {"lines": len(raw_lines), "unexpected_lines": unexpected}
        stderr_diag = diag_stderr(read_small(err_path))
        R.log("gnome-keyring-daemon launcher rc=%s timed_out=%s control=%s stdout=%s stderr=%s" % (
            rc, timed_out, printed_ctl, json.dumps(stdout_diag), json.dumps(stderr_diag)))
        cands = self.new_descendants_with_exe("gnome-keyring-daemon")
        for pid in cands:
            self.track(pid, "gnome-keyring-daemon")
        leftovers = self.track_new_descendants("keyring-launch-leftover")
        tracked = [p for p, t in self.tracked.items() if t["role"] == "gnome-keyring-daemon"]
        R.info["keyring"] = {"launcher_rc": rc, "launcher_timed_out": timed_out, "printed_control": printed_ctl,
                             "tracked_pids": tracked, "other_descendants": leftovers,
                             "stdout": stdout_diag, "stderr": stderr_diag}
        if timed_out or rc != 0:
            R.set("T1", FAIL, {"reason": "gnome-keyring-daemon launcher failed", "launcher_rc": rc,
                               "launcher_timed_out": timed_out, "stderr": stderr_diag,
                               "tracked": tracked, "other_descendants": leftovers})
            raise Abort()
        if len(tracked) != 1:
            R.set("T1", FAIL, {"keyring_tracked": tracked})
            R.set("I3", FAIL, {"reason": "tracked gnome-keyring-daemon is not exactly one", "tracked": tracked})
            raise Abort()
        kpid = tracked[0]
        kt = self.tracked[kpid]
        if not (kt["ident"]["reparented_to_supervisor"] and kt["pidfd"] is not None):
            R.set("T1", FAIL, {"keyring": self.public_ident(kpid)})
            raise Abort()
        R.set("T1", PASS, {"dbus": R.info.get("t1_dbus"), "keyring": self.public_ident(kpid)})
        # I5
        ctl_items = {}
        try:
            for n in sorted(os.listdir(ctl)):
                s = os.lstat(os.path.join(ctl, n))
                ctl_items[n] = {"socket": stat.S_ISSOCK(s.st_mode), "uid": s.st_uid}
        except OSError as e:
            ctl_items["<error>"] = describe_exception(e)
        ctl_items = {(k if re.match(r"^[A-Za-z0-9._<>-]{1,64}$", k) else "<unexpected-name>"): v
                     for k, v in ctl_items.items()}
        i5_ok = (ctl_items.get("control", {}).get("socket") is True
                 and ctl_items["control"]["uid"] == self.uid
                 and printed_ctl in ([], [ctl]))
        R.set("I5", PASS if i5_ok else FAIL, {"control_dir": ctl, "entries": ctl_items,
                                             "printed_control": printed_ctl})
        # I3: 専用 D-Bus 上の org.freedesktop.secrets の所有者（起動を伴わない NameHasOwner で待つ）
        deadline = time.monotonic() + TIMEOUT_DAEMON_START
        owner = {}
        while time.monotonic() < deadline:
            owner = secrets_owner(self.tools, self.bus_address, self.client_env())
            if owner.get("pid"):
                break
            time.sleep(0.3)
        i3_ok = owner.get("pid") == kpid
        R.set("I3", PASS if i3_ok else FAIL, {"owner": owner, "tracked_keyring_pid": kpid})
        if not (i3_ok and i5_ok):
            raise Abort()

    # --- I8・I4 --------------------------------------------------------------

    def secret_roundtrip(self):
        st = self.tools["secret-tool"]
        env = self.client_env()
        attrs = ["cc-muse-m0", self.session_id]
        self.test_value = bytearray(base64.b64encode(os.urandom(24)))
        R.secrets.append(self.test_value)
        keyrings = os.path.join(self.tmp, "data", "keyrings")
        before = snapshot_dirs([keyrings])
        detail = {}

        def step(name, args, stdin_data=None):
            rc, out, err, to = run_cmd([st] + args, env, stdin_data=stdin_data,
                                       timeout=TIMEOUT_SECRET_TOOL, purpose="secret-tool " + name)
            # 標準エラーは内容を記録しない（バイト数・行数・許可した定型メッセージの ID だけ）
            detail[name] = {"rc": rc, "timeout": to, "stderr": diag_stderr(err)}
            if to:
                R.set("I8", FAIL, detail)
                raise Abort()
            return rc, out

        rc, _ = step("store", ["store", "--label=cc-muse-m0 test item"] + attrs, bytes(self.test_value))
        after = snapshot_dirs([keyrings])
        i4 = {"dir": keyrings, "before": sorted((before[keyrings] or {}).get("files", {})),
              "after": sorted((after[keyrings] or {}).get("files", {})),
              "changed": [c.get("file") or c.get("change") for c in diff_snapshots(before, after)]}
        files_after = (after[keyrings] or {}).get("files", {})
        i4_ok = rc == 0 and bool(files_after) and bool(i4["changed"])
        R.set("I4", PASS if i4_ok else FAIL, i4)
        self.test_hooks_after_store()
        self.pause("after_store")
        rc2, out2 = step("lookup", ["lookup"] + attrs)
        match = rc2 == 0 and hmac.compare_digest(out2.rstrip(b"\n"), bytes(self.test_value))
        detail["lookup"]["value_matches"] = match
        del out2
        rc3, _ = step("clear", ["clear"] + attrs)
        rc4, out4 = step("lookup_after_clear", ["lookup"] + attrs)
        gone = rc4 != 0 and not out4
        detail["lookup_after_clear"]["item_gone"] = gone
        del out4
        i8_ok = rc == 0 and match and rc3 == 0 and gone
        R.set("I8", PASS if i8_ok else FAIL, detail)
        if not (i4_ok and i8_ok):
            raise Abort()

    def test_hooks_after_store(self):
        """テスト用: 秘密情報を含む例外・ログ出力が、書き込まれる前に止まることを確かめる。"""
        if self.args.test_log_secret:
            R.log("test hook: this message embeds the test value %s" % self.test_value.decode("ascii"))
        if self.args.test_inject_exception:
            raise RuntimeError("test hook: injected failure carrying %s and %s" % (
                self.test_value.decode("ascii"), self.password.decode("ascii")))

    def bus_connections(self):
        """補強材料: 専用 D-Bus の接続者がすべて自身の子孫か。"""
        out, err = dbus_call(self.tools, self.bus_address, self.client_env(), "ListNames")
        if out is None:
            R.warn("ListNames に失敗: %s" % err)
            return
        names = [n for n in parse_reply_strings(out) if n.startswith(":")]
        desc = descendants()
        report = []
        for n in names:
            o, _ = dbus_call(self.tools, self.bus_address, self.client_env(),
                             "GetConnectionUnixProcessID", "string:" + n)
            pid = parse_reply_scalar(o) if o else None
            st = read_stat(pid) if pid else None
            report.append({"name": n, "pid": pid, "comm": st["comm"] if st else None,
                           "descendant": pid in desc or pid == self.me})
        R.info["private_bus_connections"] = report
        untracked = [r for r in report if not r["descendant"] and r["pid"] is not None]
        for r in untracked:
            R.warn("専用 D-Bus に追跡外のプロセスが接続している: pid=%s comm=%s" % (r["pid"], r["comm"]))

    def leak_scan_processes(self):
        """S1（プロセス側）: 子孫のコマンドライン・環境変数に秘密が現れないこと。"""
        hits = []
        secrets = [bytes(x) for x in (self.password, self.test_value) if x]
        if not secrets:
            return hits
        for pid in all_pids():
            for f in ("cmdline", "environ"):
                try:
                    with open("/proc/%d/%s" % (pid, f), "rb") as fp:
                        data = fp.read()
                except OSError:
                    continue
                for s in secrets:
                    if s in data:
                        hits.append({"pid": pid, "where": f})
        return hits

    # --- 後片付け ------------------------------------------------------------

    def public_ident(self, pid):
        t = self.tracked.get(pid)
        if not t:
            return None
        d = dict(t["ident"])
        d["role"] = t["role"]
        d["pidfd"] = t["pidfd"] is not None
        return d

    def cleanup(self):
        self.in_cleanup = True
        R.log("cleanup: start")
        if self.args.test_pause_at == "before_cleanup":
            try:
                self.pause("before_cleanup")
            except Interrupted:
                pass
        reap_all()
        # 追跡外の子孫（プローブ、タイムアウトした secret-tool やその子など）も、自身の子孫であるため追跡に加える
        for pid in sorted(descendants()):
            if pid not in self.tracked:
                st = read_stat(pid)
                if st and st["state"] not in ("Z", "X"):
                    self.track(pid, "other-descendant")
        order = sorted(self.tracked, key=lambda p: {"gnome-keyring-daemon": 0,
                                                     "dbus-daemon": 2}.get(self.tracked[p]["role"], 1))
        signalled, skipped = [], []
        for pid in order:
            t = self.tracked[pid]
            if not proc_alive_same(pid, t["ident"]["starttime"]):
                continue
            # 所有権の確認: 自身の子孫であり、かつ自身より後に起動したもの（開始前から存在したものではない）
            if pid not in descendants() or t["ident"]["starttime"] < self.my_starttime:
                skipped.append({"pid": pid, "role": t["role"], "reason": "ownership not confirmed"})
                continue
            fd = t["pidfd"]
            if fd is None:
                fd, reason = open_pidfd_verified(pid, t["ident"])
                t["pidfd"] = fd
                if fd is None:
                    skipped.append({"pid": pid, "role": t["role"], "reason": reason})
                    continue
            else:
                # 送信の直前にも starttime・exe を確認する（pidfd は同じプロセスを指し続ける）
                now = identity(pid, self.boot_id)
                if now is None or now["starttime"] != t["ident"]["starttime"] or now["exe"] != t["ident"]["exe"]:
                    skipped.append({"pid": pid, "role": t["role"], "reason": "identity changed"})
                    continue
            try:
                signal.pidfd_send_signal(fd, signal.SIGTERM)
                signalled.append(pid)
                R.log("cleanup: SIGTERM -> pid=%d role=%s" % (pid, t["role"]))
            except ProcessLookupError:
                pass
            except OSError as e:
                skipped.append({"pid": pid, "role": t["role"], "reason": describe_exception(e)})
        deadline = time.monotonic() + TIMEOUT_TERM_WAIT
        remaining = set(signalled)
        while remaining and time.monotonic() < deadline:
            reap_all()
            for pid in list(remaining):
                fd = self.tracked[pid]["pidfd"]
                if pidfd_exited(fd, 0) or not proc_alive_same(pid, self.tracked[pid]["ident"]["starttime"]):
                    remaining.discard(pid)
            if remaining:
                time.sleep(0.1)
        reap_all()
        # T3: 自身が起動した直接の子（コマンド・起動元・fork）と追跡した子孫のすべてについて、終了を確認できたか
        unconfirmed = []
        for e in SPAWNED.values():
            if not spawn_exited(e):
                unconfirmed.append(public_spawn(e))
        for pid, t in self.tracked.items():
            fd = t["pidfd"]
            gone = (fd is not None and pidfd_exited(fd, 0)) or not proc_alive_same(pid, t["ident"]["starttime"])
            if not gone and pid not in SPAWNED:
                unconfirmed.append({"pid": pid, "kind": "descendant", "role": t["role"]})
        for t in self.tracked.values():
            if t["pidfd"] is not None:
                try:
                    os.close(t["pidfd"])
                except OSError:
                    pass
                t["pidfd"] = None
        timed_out_cmds = [public_spawn(e) for e in SPAWNED.values() if e["timed_out"]]
        t3 = {"spawned_total": len(SPAWNED), "tracked_total": len(self.tracked),
              "unconfirmed": unconfirmed, "timed_out_commands": timed_out_cmds}
        t3_ok = not unconfirmed
        R.set("T3", PASS if t3_ok else FAIL, t3)
        close_spawn_pidfds()
        not_exited = [{"pid": p, "role": self.tracked[p]["role"]} for p in sorted(remaining)]
        t2 = {"signalled": [{"pid": p, "role": self.tracked[p]["role"]} for p in signalled],
              "not_exited_after_15s": not_exited, "not_signalled": skipped, "sigkill_sent": False}
        t2_ok = not not_exited and not skipped
        R.set("T2", PASS if t2_ok else FAIL, t2)
        if not_exited:
            for x in not_exited:
                R.log("cleanup: pid=%d (%s) が SIGTERM 後 15 秒で終了しない。SIGKILL は送らない。"
                      "確認のうえ手動で対応してください" % (x["pid"], x["role"]))
        # 隔離ディレクトリの削除（プロセスが残っている場合は削除しない）
        removed = False
        rm_detail = {"path": self.tmp}
        live_desc = [p for p in descendants() if (read_stat(p) or {}).get("state") not in ("Z", "X", None)]
        if self.tmp and not live_desc and not skipped and t3_ok:
            ok, why = self.safe_to_remove()
            rm_detail["checks"] = why
            if ok:
                try:
                    shutil.rmtree(self.tmp)
                except OSError as e:
                    rm_detail["error"] = describe_exception(e)
                removed = not os.path.lexists(self.tmp)
        elif self.tmp:
            rm_detail["kept_because"] = "processes remain or exit not confirmed"
            R.log("cleanup: プロセスが残っているため隔離ディレクトリを残す: %s" % self.tmp)
        rm_detail["removed"] = removed
        # R1: 残留確認
        prefix = (self.tmp or "/nonexistent") + "/"
        sock_left = sorted({p for _, p in unix_sockets() if p.startswith(prefix)})
        live_desc = [p for p in descendants() if (read_stat(p) or {}).get("state") not in ("Z", "X", None)]
        r1 = {"descendants_left": live_desc, "tmp_dir_exists": bool(self.tmp) and os.path.lexists(self.tmp),
              "unix_sockets_left": sock_left, "remove": rm_detail}
        r1_ok = not live_desc and not r1["tmp_dir_exists"] and not sock_left
        if self.tmp is None:
            r1_ok = not live_desc
        R.set("R1", PASS if r1_ok else FAIL, r1)
        self.cleanup_done = True
        R.log("cleanup: end")
        return t2_ok and r1_ok and t3_ok

    def safe_to_remove(self):
        why = {}
        p = self.tmp
        why["prefix"] = p.startswith(os.path.join(TMP_PARENT, TMP_PREFIX)) and "/" not in p[len(TMP_PARENT) + 1:]
        try:
            st = os.lstat(p)
            why["not_symlink"] = not stat.S_ISLNK(st.st_mode)
            why["is_dir"] = stat.S_ISDIR(st.st_mode)
            why["owner"] = st.st_uid == self.uid
        except OSError:
            why["exists"] = False
            return False, why
        try:
            with open(os.path.join(p, MARKER_NAME), encoding="utf-8") as fp:
                marker = dict(line.rstrip("\n").split("\t", 1) for line in fp if "\t" in line)
            why["marker"] = marker.get("session_id") == self.session_id and marker.get("boot_id") == self.boot_id
        except OSError:
            why["marker"] = False
        return all(why.values()), why

    # --- 全体の流れ ----------------------------------------------------------

    def run(self):
        R.info.update({"program": PROG, "version": VERSION, "pid": self.me, "uid": self.uid,
                       "boot_id": self.boot_id, "kernel": os.uname().release,
                       "python": sys.version.split()[0], "start": datetime.datetime.now().isoformat()})
        try:
            with open("/proc/sys/kernel/yama/ptrace_scope", encoding="ascii") as fp:
                R.info["ptrace_scope"] = fp.read().strip()  # 読むだけ。変更しない
        except OSError:
            R.info["ptrace_scope"] = None
        self.pre_desc = descendants()
        self.pre_watch = watched_processes(self.pre_desc | {self.me})
        R.info["preexisting_watched_processes"] = self.pre_watch
        # 子プロセスを 1 つも起動しないうちに subreaper を設定する（以降に起動したものは、
        # 二重 fork しても必ず自身の子孫に残る。パッケージ確認のコマンドも含む）
        ok, msg = set_subreaper()
        self.subreaper_ok = ok
        R.info["subreaper"] = "set" if ok else msg
        if not ok:
            R.set("C1", FAIL, {"error": msg})
            return None
        self.leftover_dirs()
        if not self.check_packages():
            return EXIT_PRECONDITION
        self.kdirs = existing_keyring_dirs(self.orig_env, self.uid)
        self.snap0 = snapshot_dirs(self.kdirs)
        R.info["existing_keyring_dirs"] = {d: ("absent" if v is None else len(v.get("files", {})))
                                           for d, v in self.snap0.items()}
        self.bus_addrs = existing_bus_addresses(self.orig_env, self.uid)
        self.bus0 = existing_bus_state(self.tools, self.bus_addrs, self.base_env())
        R.info["existing_bus_before"] = self.bus0
        try:
            self.probe_tracking()
            self.make_tmp()
            self.start_dbus()
            self.pause("after_dbus")
            self.start_keyring()
            self.check_process_leaks("after_keyring")
            self.pause("after_keyring")
            self.secret_roundtrip()
            self.check_process_leaks("after_roundtrip")
            self.bus_connections()
            changes = diff_snapshots(self.snap0, snapshot_dirs(self.kdirs))
            if changes:
                R.set("I6", FAIL, {"phase": "after_roundtrip", "changes": changes})
        except Abort:
            R.log("中断: 確認項目が成立しなかったため、以降の処理を行わずに後片付けする（フォールバックしない）")
        finally:
            try:
                self.cleanup()
            except Interrupted:
                pass
        return None

    def check_process_leaks(self, phase):
        hits = self.leak_scan_processes()
        if hits:
            R.set("S1", FAIL, {"phase": phase, "process_hits": hits})

    def post_checks(self):
        """後片付けの後の確認（I6・I7・N1）。中断時も行う。"""
        if self.snap0 is not None:
            changes = diff_snapshots(self.snap0, snapshot_dirs(self.kdirs))
            if changes:
                R.set("I6", FAIL, {"phase": "after_cleanup", "changes": changes})
            elif R.status("I6") != FAIL:
                R.set("I6", PASS, {"dirs": R.info["existing_keyring_dirs"]})
        if self.bus0 is not None:
            bus1 = existing_bus_state(self.tools, self.bus_addrs, self.base_env())
            R.info["existing_bus_after"] = bus1
            ok = True
            for a in self.bus0:
                x, y = self.bus0[a], bus1.get(a, {})
                if x.get("pid") != y.get("pid") or ("error" in x) != ("error" in y):
                    ok = False
                if "error" in x or "error" in y:
                    R.warn("既存のセッションバス %s への問い合わせに失敗した（変化の判定は所有者 PID の一致だけで行った）" % a)
            R.set("I7", PASS if ok else FAIL,
                  {"buses": {a: {"before": self.bus0[a], "after": bus1.get(a)} for a in self.bus0}
                   or "no existing session bus"})
        lost = [p for p in self.pre_watch if not proc_alive_same(p["pid"], p["starttime"])]
        sig_pre = [p for p in self.pre_watch if p["pid"] in self.tracked]
        R.set("N1", PASS if not lost and not sig_pre else FAIL,
              {"preexisting": self.pre_watch, "no_longer_running": lost, "were_tracked": sig_pre})

    def finish_leak_check(self, paths):
        secrets = [bytes(x) for x in (self.password, self.test_value) if x]
        hits = []
        for path in paths:
            try:
                with open(path, "rb") as fp:
                    data = fp.read()
            except OSError:
                continue
            for s in secrets:
                if s and s in data:
                    hits.append(os.path.basename(path))
        return hits

    def wipe(self):
        for v in (self.password, self.test_value):
            if v is not None:
                for i in range(len(v)):
                    v[i] = 0
        self.password = None
        self.test_value = None


# ---------------------------------------------------------------------------
# 起動・ロック・シグナル
# ---------------------------------------------------------------------------

def parse_args(argv):
    p = argparse.ArgumentParser(
        prog="m0_isolation_check.py",
        description="M0 事前検証（隔離・継続追跡）。Unity CLI・Unity Editor は起動しない。")
    p.add_argument("--install-packages", action="store_true",
                   help="gnome-keyring・libsecret-1-0・libsecret-tools が無い場合に apt-get で導入する（root のみ）")
    p.add_argument("--log-root", default=DEFAULT_LOG_ROOT,
                   help="ログの親ディレクトリ（既定: %(default)s）")
    p.add_argument("--test-pause-at", choices=PAUSE_PHASES, default=None,
                   help=argparse.SUPPRESS)
    p.add_argument("--test-bin-dir", default=None, help=argparse.SUPPRESS)
    # 以下はテスト専用（結果は TEST MODE となり、M0 の結果として無効）
    p.add_argument("--test-short-timeouts", action="store_true", help=argparse.SUPPRESS)
    p.add_argument("--test-inject-exception", action="store_true", help=argparse.SUPPRESS)
    p.add_argument("--test-log-secret", action="store_true", help=argparse.SUPPRESS)
    return p.parse_args(argv)


def apply_test_options(args):
    global TIMEOUT_DAEMON_START, TIMEOUT_DBUS_SEND, TIMEOUT_SECRET_TOOL, TIMEOUT_TERM_WAIT, TIMEOUT_AFTER_TERM
    for flag, name in ((args.test_pause_at, "--test-pause-at"), (args.test_bin_dir, "--test-bin-dir"),
                       (args.test_short_timeouts, "--test-short-timeouts"),
                       (args.test_inject_exception, "--test-inject-exception"),
                       (args.test_log_secret, "--test-log-secret")):
        if flag and name not in R.test_mode:
            R.test_mode.append(name)
    if args.test_short_timeouts:
        TIMEOUT_DAEMON_START = 3.0
        TIMEOUT_DBUS_SEND = 3.0
        TIMEOUT_SECRET_TOOL = 3.0
        TIMEOUT_TERM_WAIT = 4.0
        TIMEOUT_AFTER_TERM = 2.0


def acquire_lock(log_root):
    os.makedirs(log_root, mode=0o700, exist_ok=True)
    path = os.path.join(log_root, ".m0.lock")
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_CLOEXEC, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        return None
    return fd


def main(argv):
    if not sys.platform.startswith("linux"):
        sys.stderr.write("Linux 専用です\n")
        return EXIT_PRECONDITION
    args = parse_args(argv)
    os.umask(0o077)
    try:
        lock = acquire_lock(args.log_root)
    except OSError as e:
        sys.stderr.write("ログディレクトリ・ロックを用意できない: %s\n" % e)
        return EXIT_PRECONDITION
    if lock is None:
        sys.stderr.write("別の M0 が実行中です（%s/.m0.lock）\n" % args.log_root)
        return EXIT_PRECONDITION
    ts = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
    log_dir = os.path.join(args.log_root, "%s_%d" % (ts, os.getpid()))
    os.mkdir(log_dir, 0o700)
    R.open(log_dir)
    apply_test_options(args)

    m0 = M0(args)

    def handler(signum, _frame):
        if m0.in_cleanup:
            if m0.pending_signal is None:
                m0.pending_signal = signum
            R.log("signal %d received during cleanup (cleanup continues)" % signum)
            return
        m0.pending_signal = signum
        raise Interrupted(signum)

    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(s, handler)

    R.log("M0 start: log_dir=%s (Unity CLI・Unity Editor は起動しない)" % log_dir)
    rc = None
    interrupted = None
    try:
        rc = m0.run()
    except Interrupted as e:
        interrupted = e.signum
        R.log("interrupted by signal %d" % e.signum)
        if not m0.cleanup_done:
            try:
                m0.cleanup()
            except Interrupted:
                pass
    except Exception as e:  # 予期しない例外でも後片付けする
        # 例外のメッセージは秘密を含み得るため記録しない（種類・errno・発生箇所だけ）
        desc = describe_exception(e)
        R.log("unexpected error: %s" % json.dumps(desc))
        R.set("X", FAIL, {"error": desc})
        if not m0.cleanup_done:
            try:
                m0.cleanup()
            except Interrupted:
                pass
    if not m0.cleanup_done:
        # 前提条件で止まった場合も、パッケージ確認などで起動した子孫が残っていないことを確認する
        try:
            m0.cleanup()
        except Interrupted:
            pass
    m0.in_cleanup = True
    if rc != EXIT_PRECONDITION:
        m0.post_checks()
    if interrupted is None and m0.pending_signal is not None:
        interrupted = m0.pending_signal

    # S1: ログ・結果に秘密が現れないこと（プロセス側の確認は run の中で行う）
    if R.blocked:
        R.set("S1", FAIL, {"blocked_before_write": R.blocked,
                           "note": "secret material reached the logging layer and was withheld"})
    if R.status("S1") != FAIL:
        R.set("S1", PASS if (m0.password or m0.test_value) else NOT_RUN,
              {"checked": "process cmdline/environ, log files"} if (m0.password or m0.test_value) else {})

    for cid in REQUIRED_CHECKS:
        if cid not in R.checks:
            R.checks[cid] = {"status": NOT_RUN, "detail": {}}

    if R.status("T2") == FAIL or R.status("R1") == FAIL or R.status("T3") == FAIL:
        final = EXIT_CLEANUP_INCOMPLETE
    elif rc == EXIT_PRECONDITION:
        final = EXIT_PRECONDITION
    elif interrupted is not None:
        final = 128 + interrupted
    elif R.any_fail() or any(R.status(c) != PASS for c in REQUIRED_CHECKS):
        final = EXIT_CHECK_FAILED
    else:
        final = EXIT_OK
    m0_ok = final == EXIT_OK and not R.test_mode
    verdict = "M0 PASS" if m0_ok else ("M0 PASS (TEST MODE: Muse の M0 結果としては無効)"
                                       if final == EXIT_OK else "M0 FAIL")
    R.info["end"] = datetime.datetime.now().isoformat()
    result = {"verdict": verdict, "exit_code": final, "interrupted_by_signal": interrupted,
              "test_mode": R.test_mode, "checks": R.checks, "warnings": R.warnings, "info": R.info}
    result_text = json.dumps(result, ensure_ascii=False, indent=2, sort_keys=True, default=str)
    summary = ["M0 isolation check: %s (exit %d)" % (verdict, final)]
    for cid in REQUIRED_CHECKS + tuple(c for c in R.checks if c not in REQUIRED_CHECKS):
        summary.append("  %-3s %-7s %s" % (cid, R.status(cid), CHECK_TITLES.get(cid, "")))
    for w in R.warnings:
        summary.append("  WARN: " + w)
    summary.append("log: %s" % log_dir)
    summary_text = "\n".join(summary) + "\n"

    # 書き出す前に、結果・要約・ログに秘密が含まれないことを確認する
    leak_targets = [os.path.join(log_dir, n) for n in sorted(os.listdir(log_dir))]
    secrets = [bytes(x) for x in (m0.password, m0.test_value) if x]
    leaked_text = any(s in result_text.encode() or s in summary_text.encode() for s in secrets)
    hits = m0.finish_leak_check(leak_targets)
    if hits or leaked_text:
        R.log("S1 FAIL: secret appeared in %s" % (hits or ["result/summary"]))
        final = EXIT_CHECK_FAILED if final == EXIT_OK else final
        result_text = json.dumps({"verdict": "M0 FAIL", "exit_code": final,
                                  "error": "secret leak detected; result withheld"}, indent=2)
        summary_text = "M0 isolation check: M0 FAIL (S1 secret leak detected) (exit %d)\n" % final
    m0.wipe()
    write_private(os.path.join(log_dir, "result.json"), result_text)
    write_private(os.path.join(log_dir, "summary.txt"), summary_text)
    sys.stdout.write(summary_text)
    sys.stdout.flush()
    if R.log_fp is not None:
        R.log_fp.close()
        R.log_fp = None
    os.close(lock)
    return final


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
