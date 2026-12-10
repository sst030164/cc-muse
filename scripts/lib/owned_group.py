#!/usr/bin/env python3
"""restore_environment.sh が起動したプロセスグループを、識別情報を再確認してから停止する。

使い方（python3 -I で実行する。標準ライブラリのみ）:
  owned_group.py stop --leader PID --start TICKS --pgid PGID --grace SEC --kill-wait SEC
                      [--test-pause-before-signal FILE] [--test-suppress-kill] [--test-no-pidfd]

停止の対象にするのは、次をすべて満たすプロセスだけである（「自分が起動したグループのメンバー」）。
  - プロセスグループ ID が PGID、セッション ID が PGID（setsid で作った独立したセッション）
  - starttime が、起動時に記録したリーダーの starttime 以上（起動より前から存在したプロセスではない）
  - ゾンビでない。このプログラム自身・親（呼び出し元のスクリプト）・呼び出し元のプロセスグループではない

次の場合はシグナルを一切送らず、終了コード 3 で終了する（安全側。手動での確認を求める）。
  - PGID がリーダーの PID と異なる、1 以下、または呼び出し元のプロセスグループである
  - リーダーの PID のプロセスが存在し、starttime・PGID・セッション ID が記録と異なる（PID の再利用）
  - PGID のグループに、上の条件を満たさないプロセスがある（想定外のプロセス）

シグナルは pidfd（os.pidfd_open・signal.pidfd_send_signal）で送る。pidfd を開いた後に識別情報を読み直し、
一致した場合だけ送るため、PID が再利用されても別のプロセスには届かない。pidfd を使えない場合は、
送信の直前に識別情報を読み直してから os.kill で送る（その旨を出力する）。

手順: SIGTERM → 終了の確認（最大 --grace 秒。新たに現れたメンバーにも SIGTERM）→ 残っている場合だけ SIGKILL
      → 終了の確認（最大 --kill-wait 秒）。

終了コード: 0 停止した（または対象なし）/ 2 引数が不正 / 3 真正性を確認できないためシグナルを送っていない /
            4 SIGKILL の後もプロセスが残っている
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
USE_PIDFD = hasattr(os, "pidfd_open") and hasattr(signal, "pidfd_send_signal")


def out(kind, message):
    sys.stdout.write("%s\t%s\n" % (kind, message))
    sys.stdout.flush()


def read_stat(pid):
    """/proc/PID/stat を読む。存在しなければ None。"""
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
        """グループのメンバーを返す。条件を満たさないプロセスがあれば Refused。"""
        result = []
        for st in all_processes():
            if st.get("unreadable"):
                continue
            if st["pgid"] != self.pgid or st["state"] in ("Z", "X"):
                continue
            if not self.is_member(st):
                raise Refused("プロセスグループ %d に、起動したものと確認できないプロセスがあります: %s"
                              % (self.pgid, describe(st)))
            result.append(st)
        return result


class Target:
    """1 つのメンバー。pidfd を開いた後に識別情報を再確認する。"""

    def __init__(self, group, st):
        self.group = group
        self.st = st
        self.fd = None
        self.gone = False
        if USE_PIDFD:
            try:
                self.fd = os.pidfd_open(st["pid"])
            except ProcessLookupError:
                self.gone = True
                return
            except OSError:
                self.fd = None
        if not self.same():
            # pidfd を開く前に終了し、PID が別のプロセスに使われた（または終了した）
            self.close()
            self.gone = True

    def same(self):
        cur = read_stat(self.st["pid"])
        return (cur is not None and not cur.get("unreadable")
                and cur["start"] == self.st["start"] and self.group.is_member(cur))

    def exited(self):
        if self.gone:
            return True
        if self.fd is not None:
            p = select.poll()
            p.register(self.fd, select.POLLIN)
            if p.poll(0):
                return True
            return False
        return not self.same()

    def send(self, sig, suppress=False):
        if self.gone or self.exited():
            self.gone = True
            return False
        if suppress:
            out("test", "テスト用の指定により %s を送りません: %s" % (sig.name, describe(self.st)))
            return False
        try:
            if self.fd is not None:
                signal.pidfd_send_signal(self.fd, sig)
            else:
                # pidfd を使えない場合: 送信の直前に識別情報を読み直す
                if not self.same():
                    self.gone = True
                    return False
                os.kill(self.st["pid"], sig)
        except ProcessLookupError:
            self.gone = True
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


def wait_and_track(group, targets, sig, seconds, suppress):
    """seconds 秒まで終了を待つ。新たに現れたメンバーにも sig を送る。残ったメンバーを返す。"""
    deadline = time.monotonic() + seconds
    while True:
        for st in group.members():
            if st["pid"] not in targets or targets[st["pid"]].st["start"] != st["start"]:
                t = Target(group, st)
                targets[st["pid"]] = t
                if not t.gone:
                    out("found", "新たなメンバー: %s" % describe(st))
                    t.send(sig, suppress)
        alive = [t for t in targets.values() if not t.exited()]
        if not alive or time.monotonic() >= deadline:
            return alive
        time.sleep(0.1)


def stop(args):
    group = Group(args.leader, args.start, args.pgid)
    try:
        group.check_static()
        members = group.members()
    except Refused as e:
        out("refused", "%s。シグナルは送っていません" % e)
        return EXIT_REFUSED
    if not members:
        out("none", "停止の対象はありません")
        return EXIT_OK
    if not USE_PIDFD:
        out("info", "pidfd を使えないため、送信の直前に識別情報を再確認して送ります")

    if args.test_pause_before_signal:
        with open(args.test_pause_before_signal, "w"):
            pass
        while os.path.exists(args.test_pause_before_signal):
            time.sleep(0.1)

    targets = {}
    try:
        for st in members:
            t = Target(group, st)
            targets[st["pid"]] = t
            if t.gone:
                out("gone", "シグナルを送る前に終了しました: %s" % describe(st))
            else:
                t.send(signal.SIGTERM)
        alive = wait_and_track(group, targets, signal.SIGTERM, args.grace, False)
        if not alive:
            out("stopped", "SIGTERM で終了しました（%d 件）" % len(targets))
            return EXIT_OK
        out("kill", "SIGTERM から %d 秒以内に終了しなかったため SIGKILL を送ります（%d 件）" % (args.grace, len(alive)))
        for t in alive:
            t.send(signal.SIGKILL, args.test_suppress_kill)
        alive = wait_and_track(group, targets, signal.SIGKILL, args.kill_wait, args.test_suppress_kill)
        if alive:
            out("remaining", "SIGKILL の後も終了していません: %s" % "、".join(describe(t.st) for t in alive))
            return EXIT_REMAINING
        out("stopped", "SIGKILL で終了しました")
        return EXIT_OK
    except Refused as e:
        out("refused", "%s。以降のシグナルは送っていません" % e)
        return EXIT_REFUSED
    finally:
        for t in targets.values():
            t.close()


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
    try:
        args = ap.parse_args(argv)
    except SystemExit:
        return EXIT_USAGE
    if args.test_no_pidfd:
        global USE_PIDFD
        USE_PIDFD = False
    return stop(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
