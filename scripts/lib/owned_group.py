#!/usr/bin/env python3
"""restore_environment.sh が起動したプロセスグループを、識別情報を再確認してから停止する。

使い方（python3 -I で実行する。標準ライブラリのみ）:
  owned_group.py stop --leader PID --start TICKS --pgid PGID --grace SEC --kill-wait SEC
                      [--test-pause-before-signal FILE] [--test-suppress-kill]
                      [--test-no-pidfd] [--test-pidfd-open-error] [--test-unreadable-pid PID]
  （--test-* はテスト専用。restore_environment.sh はテスト用のルートを指定した場合だけ渡す）

停止の対象にするのは、次をすべて満たすプロセスだけである（「自分が起動したグループのメンバー」）。
  - プロセスグループ ID が PGID、セッション ID が PGID（setsid で作った独立したセッション）
  - starttime が、起動時に記録したリーダーの starttime 以上（起動より前から存在したプロセスではない）
  - ゾンビでない。このプログラム自身・親（呼び出し元のスクリプト）・呼び出し元のプロセスグループではない

次の場合はシグナルを一切送らず、終了コード 3 で終了する（安全側。手動での確認を求める）。
  - PGID がリーダーの PID と異なる、1 以下、または呼び出し元のプロセスグループである
  - リーダーの PID のプロセスが存在し、starttime・PGID・セッション ID が記録と異なる（PID の再利用）
  - PGID のグループに、上の条件を満たさないプロセスがある（想定外のプロセス）

シグナルは pidfd（os.pidfd_open・signal.pidfd_send_signal）でだけ送る（pidfd は必須。os.kill は使わない）。
pidfd を開いた後と、SIGTERM・SIGKILL それぞれの送信の直前に、PGID・セッション ID・starttime が記録と一致することを
確認する。各メンバーは次のいずれかに分類する。
  - 停止できる: pidfd を保持し、識別情報が一致している
  - 終了済み: プロセスが存在しない、ゾンビ、pidfd が終了を示す、または starttime が異なる（元のプロセスは終了し、
    PID が別のプロセスに使われた）。シグナルは送らない
  - 識別・停止できない: pidfd API がない、pidfd_open が権限エラーなどで失敗した、識別情報を読み取れない、
    同じプロセスの PGID・セッション ID が変わった。シグナルは送らず、停止の失敗とする（終了コード 5）

手順: SIGTERM → 終了の確認（最大 --grace 秒。新たに現れたメンバーにも SIGTERM）→ 残っている場合だけ SIGKILL
      → 終了の確認（最大 --kill-wait 秒）。

終了コード: 0 停止した（または対象なし）/ 2 引数が不正 / 3 真正性を確認できないためシグナルを送っていない /
            4 SIGKILL の後もプロセスが残っている / 5 識別・停止できないプロセスがある（そのプロセスにはシグナルを送っていない）
出力: 1 行に 1 件、"種類<TAB>内容"。コマンドライン引数は読まない・出力しない。
"""

import argparse
import os
import select
import signal
import sys
import time

EXIT_OK = 0
EXIT_USAGE = 2
EXIT_REFUSED = 3
EXIT_REMAINING = 4
EXIT_UNIDENTIFIABLE = 5
PIDFD_AVAILABLE = hasattr(os, "pidfd_open") and hasattr(signal, "pidfd_send_signal")
TEST_PIDFD_OPEN_ERROR = False
TEST_UNREADABLE_PIDS = set()


def out(kind, message):
    sys.stdout.write("%s\t%s\n" % (kind, message))
    sys.stdout.flush()


def read_stat(pid):
    """/proc/PID/stat を読む。存在しなければ None。"""
    if pid in TEST_UNREADABLE_PIDS:
        return {"pid": pid, "unreadable": True}
    try:
        with open("/proc/%d/stat" % pid, "rb") as f:
            data = f.read().decode("utf-8", "replace")
    except (FileNotFoundError, ProcessLookupError):
        return None
    except OSError:
        return {"pid": pid, "unreadable": True}
    lp = data.find("(")
    rp = data.rfind(")")
    fields = data[rp + 2:].split()
    try:
        return {
            "pid": pid,
            "comm": data[lp + 1:rp],
            "state": fields[0],
            "pgid": int(fields[2]),
            "sid": int(fields[3]),
            "start": int(fields[19]),
        }
    except (IndexError, ValueError):
        return {"pid": pid, "unreadable": True}


def describe(st):
    return "PID %d（%s）" % (st["pid"], st.get("comm", "?"))


def all_processes():
    for name in os.listdir("/proc"):
        if name.isdigit():
            st = read_stat(int(name))
            if st is not None:
                yield st


class Refused(Exception):
    pass


class Group:
    def __init__(self, leader, start, pgid):
        self.leader = leader
        self.start = start
        self.pgid = pgid
        self.protected = {os.getpid(), os.getppid()}
        self.protected_pgids = {os.getpgrp()}
        try:
            self.protected_pgids.add(os.getpgid(os.getppid()))
        except OSError:
            pass

    def check_static(self):
        if self.pgid != self.leader:
            raise Refused("プロセスグループ ID（%d）が起動したプロセスの PID（%d）と一致しません" % (self.pgid, self.leader))
        if self.pgid <= 1 or self.pgid in self.protected_pgids or self.pgid in self.protected:
            raise Refused("プロセスグループ ID %d は停止の対象にできません（自身・呼び出し元・init）" % self.pgid)
        st = read_stat(self.leader)
        if st is not None and not st.get("unreadable"):
            if st["start"] != self.start or st["pgid"] != self.pgid or st["sid"] != self.pgid:
                raise Refused("PID %d は記録した起動時の識別情報と一致しません（PID が再利用された可能性）" % self.leader)
        elif st is not None:
            raise Refused("PID %d の識別情報を読み取れません" % self.leader)

    def is_member(self, st):
        return (not st.get("unreadable")
                and st["pgid"] == self.pgid
                and st["sid"] == self.pgid
                and st["start"] >= self.start
                and st["state"] not in ("Z", "X")
                and st["pid"] not in self.protected)

    def members(self):
        """グループのメンバーを返す。条件を満たさないプロセスがあれば Refused。
        識別情報を読み取れないプロセス（グループに属するか分からない）は unreadable に入れる。"""
        result = []
        self.unreadable = []
        for st in all_processes():
            if st.get("unreadable"):
                self.unreadable.append(st["pid"])
                continue
            if st["pgid"] != self.pgid or st["state"] in ("Z", "X"):
                continue
            if not self.is_member(st):
                raise Refused("プロセスグループ %d に、起動したものと確認できないプロセスがあります: %s"
                              % (self.pgid, describe(st)))
            result.append(st)
        return result


OK, GONE, FAILED = "ok", "gone", "failed"


class Target:
    """1 つのメンバー。pidfd を開き、識別情報を確認する。状態は OK / GONE（終了済み）/ FAILED（識別・停止できない）。"""

    def __init__(self, group, st):
        self.group = group
        self.st = st
        self.fd = None
        self.state = OK
        self.reason = ""
        if not PIDFD_AVAILABLE:
            self.fail("pidfd API（os.pidfd_open・signal.pidfd_send_signal）を使えません")
            return
        try:
            if TEST_PIDFD_OPEN_ERROR:
                raise PermissionError(1, "テスト用に pidfd_open を失敗させました")
            self.fd = os.pidfd_open(st["pid"])
        except ProcessLookupError:
            self.state = GONE
            return
        except OSError as e:
            self.fail("pidfd_open に失敗しました（%s）" % type(e).__name__)
            return
        self.verify()

    def fail(self, reason):
        self.state = FAILED
        self.reason = reason
        self.close()

    def verify(self):
        """pidfd を保持した状態で、識別情報が記録と一致するかを確認する。状態を更新して返す。"""
        if self.state != OK:
            return self.state
        if self.fd is not None:
            p = select.poll()
            p.register(self.fd, select.POLLIN)
            if p.poll(0):
                self.state = GONE   # pidfd が終了を示している
                self.close()
                return self.state
        cur = read_stat(self.st["pid"])
        if cur is None or (not cur.get("unreadable") and cur["state"] in ("Z", "X")):
            self.state = GONE
            self.close()
        elif cur.get("unreadable"):
            self.fail("識別情報（/proc/%d/stat）を読み取れません" % self.st["pid"])
        elif cur["start"] != self.st["start"]:
            # starttime が異なる: 元のプロセスは終了し、PID が別のプロセスに使われた
            self.state = GONE
            self.close()
        elif not self.group.is_member(cur):
            self.fail("PGID・セッション ID が記録と一致しなくなりました（PGID %d、セッション ID %d）" % (cur["pgid"], cur["sid"]))
        return self.state

    def exited(self):
        return self.verify() == GONE

    def send(self, sig, suppress=False):
        """送信の直前に識別情報を確認し、一致した場合だけ pidfd で送る。"""
        if self.verify() != OK:
            return False
        if suppress:
            out("test", "テスト用の指定により %s を送りません: %s" % (sig.name, describe(self.st)))
            return False
        try:
            signal.pidfd_send_signal(self.fd, sig)
        except ProcessLookupError:
            self.state = GONE
            self.close()
            return False
        except OSError as e:
            self.fail("pidfd_send_signal に失敗しました（%s）" % type(e).__name__)
            return False
        out("signal", "%s を送りました: %s" % (sig.name, describe(self.st)))
        return True

    def close(self):
        if self.fd is not None:
            try:
                os.close(self.fd)
            except OSError:
                pass
            self.fd = None


class Stopper:
    def __init__(self, group, suppress_kill):
        self.group = group
        self.suppress_kill = suppress_kill
        self.targets = {}
        self.reported = set()
        self.unreadable_reported = set()

    def track(self, st, announce):
        """未追跡のメンバーを追跡に加える（pidfd を開いて識別する）。"""
        key = (st["pid"], st["start"])
        if key in self.targets:
            return None
        t = Target(self.group, st)
        self.targets[key] = t
        if announce and t.state != GONE:
            out("found", "新たなメンバー: %s" % describe(st))
        return t

    def scan(self, sig):
        """メンバーを列挙し、新たなメンバーを追跡に加える。sig があれば新たなメンバーに送る。"""
        members = self.group.members()
        for pid in self.group.unreadable:
            if pid not in self.unreadable_reported:
                self.unreadable_reported.add(pid)
                out("unidentifiable", "PID %d の識別情報を読み取れないため、グループに属するか確認できません" % pid)
        for st in members:
            t = self.track(st, sig is not None)
            if t is not None and sig is not None:
                self.signal(t, sig)

    def signal(self, t, sig):
        suppress = self.suppress_kill and sig == signal.SIGKILL
        if not t.send(sig, suppress):
            self.report(t)

    def report(self, t):
        key = (t.st["pid"], t.st["start"])
        if key in self.reported:
            return
        if t.state == GONE:
            self.reported.add(key)
            out("gone", "シグナルを送る前に終了しました: %s" % describe(t.st))
        elif t.state == FAILED:
            self.reported.add(key)
            out("unidentifiable", "%s: %s。シグナルを送りません" % (describe(t.st), t.reason))

    def live(self):
        result = []
        for t in self.targets.values():
            state = t.verify()
            if state == OK:
                result.append(t)
            else:
                self.report(t)
        return result

    def failed(self):
        return [t for t in self.targets.values() if t.state == FAILED] or self.unreadable_reported

    def wait(self, sig, seconds):
        """seconds 秒まで終了を待つ。新たに現れたメンバーにも sig を送る。停止できるもので残ったものを返す。"""
        deadline = time.monotonic() + seconds
        while True:
            self.scan(sig)
            alive = self.live()
            if not alive or time.monotonic() >= deadline:
                return alive
            time.sleep(0.1)

    def close(self):
        for t in self.targets.values():
            t.close()


def stop(args):
    group = Group(args.leader, args.start, args.pgid)
    try:
        group.check_static()
        members = group.members()
    except Refused as e:
        out("refused", "%s。シグナルは送っていません" % e)
        return EXIT_REFUSED
    if not members and not group.unreadable:
        out("none", "停止の対象はありません")
        return EXIT_OK

    st_ = Stopper(group, args.test_suppress_kill)
    try:
        st_.scan(None)   # pidfd を開いて識別する（まだ送らない）
        if args.test_pause_before_signal:
            with open(args.test_pause_before_signal, "w"):
                pass
            while os.path.exists(args.test_pause_before_signal):
                time.sleep(0.1)
        for t in list(st_.targets.values()):
            st_.signal(t, signal.SIGTERM)
        alive = st_.wait(signal.SIGTERM, args.grace)
        if alive:
            out("kill", "SIGTERM から %d 秒以内に終了しなかったため SIGKILL を送ります（%d 件）" % (args.grace, len(alive)))
            for t in alive:
                st_.signal(t, signal.SIGKILL)
            alive = st_.wait(signal.SIGKILL, args.kill_wait)
            if alive:
                out("remaining", "SIGKILL の後も終了していません: %s" % "、".join(describe(t.st) for t in alive))
                return EXIT_REMAINING
        if st_.failed():
            out("failed", "識別・停止できないプロセスがあります。手動で確認してください")
            return EXIT_UNIDENTIFIABLE
        out("stopped", "起動したプロセスは終了しました（%d 件）" % len(st_.targets))
        return EXIT_OK
    except Refused as e:
        out("refused", "%s。以降のシグナルは送っていません" % e)
        return EXIT_REFUSED
    finally:
        st_.close()


def main(argv):
    # 停止処理の途中で中断されないようにする（処理時間は --grace と --kill-wait で上限がある）
    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(s, signal.SIG_IGN)
    ap = argparse.ArgumentParser(add_help=False)
    ap.add_argument("command", choices=["stop"])
    ap.add_argument("--leader", type=int, required=True)
    ap.add_argument("--start", type=int, required=True)
    ap.add_argument("--pgid", type=int, required=True)
    ap.add_argument("--grace", type=int, required=True)
    ap.add_argument("--kill-wait", type=int, required=True)
    ap.add_argument("--test-pause-before-signal")
    ap.add_argument("--test-suppress-kill", action="store_true")
    ap.add_argument("--test-no-pidfd", action="store_true")
    ap.add_argument("--test-pidfd-open-error", action="store_true")
    ap.add_argument("--test-unreadable-pid", type=int, action="append", default=[])
    try:
        args = ap.parse_args(argv)
    except SystemExit:
        return EXIT_USAGE
    global PIDFD_AVAILABLE, TEST_PIDFD_OPEN_ERROR
    if args.test_no_pidfd:
        PIDFD_AVAILABLE = False
    TEST_PIDFD_OPEN_ERROR = args.test_pidfd_open_error
    TEST_UNREADABLE_PIDS.update(args.test_unreadable_pid)
    return stop(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
