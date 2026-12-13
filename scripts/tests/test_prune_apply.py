#!/usr/bin/env python3
# scripts/prune_outputs.sh --apply（STEP 10-3e-3）の統合テスト（Claude Code の作業コンテナ専用。Muse では実行しない）。
#
# テスト用のルート（一時ディレクトリ）の下に擬似の /home/hatch を作り、prune_outputs.sh を子プロセスとして実行する。
# 削除・回収・異常系は、すべてこのテスト用のディレクトリの中だけで行う（/home/hatch には触れない）。
# シグナルは、テストが起動した prune_outputs.sh の子の python（停止点のファイルに PID が書かれる）と、テスト自身が起動した flock にだけ送る。
#
# 使い方: python3 -B scripts/tests/test_prune_apply.py [ケース名,ケース名,...]
import os
import signal
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import retention_fixtures as F  # noqa: E402

ROOT = F.setup_root()
REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PRUNE = os.path.join(REPO, "scripts", "prune_outputs.sh")
FILTER = sys.argv[1].split(",") if len(sys.argv) > 1 else []
DAY = F.DAY

PASSED, FAILED, FAILED_NAMES = 0, 0, []
case_failed = False


def ok(msg):
    print(f"  ok: {msg}")


def ng(msg):
    global case_failed
    print(f"  NG: {msg}")
    case_failed = True


def check(cond, msg):
    ok(msg) if cond else ng(msg)


def env(extra=None):
    e = dict(os.environ)
    e["CC_MUSE_PIPELINE_TEST_ROOT"] = ROOT
    e["CC_MUSE_RETENTION_TEST_NOW"] = str(F.NOW)
    for k in list(e):
        if k.startswith("CC_MUSE_RETENTION_TEST_") and k != "CC_MUSE_RETENTION_TEST_NOW":
            del e[k]
    e.update(extra or {})
    return e


def prune(mode, extra=None, background=False):
    cmd = ["bash", PRUNE, "--" + mode]
    if background:
        return subprocess.Popen(cmd, env=env(extra), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    r = subprocess.run(cmd, env=env(extra), capture_output=True, text=True, timeout=300)
    return r.returncode, r.stdout, r.stderr


def wait_pause(name, timeout=60):
    p = os.path.join(ROOT, "pause." + name)
    end = time.time() + timeout
    while time.time() < end:
        if os.path.exists(p):
            try:
                pid = int(open(p).read().strip() or 0)
            except (OSError, ValueError):
                pid = 0
            if pid:
                return p, pid
        time.sleep(0.05)
    return None, 0


def release(p):
    try:
        os.unlink(p)
    except FileNotFoundError:
        pass


def tsv(out):
    return [ln.split("\t") for ln in out.splitlines() if ln and not ln.startswith("#") and not ln.startswith("event\t")]


def results(out):
    return {c[2]: c[5] for c in tsv(out) if c[0] in ("apply", "skip")}


def journal(p):
    try:
        return [ln.split("\t") for ln in open(os.path.join(p.state, "retention-journal.tsv")).read().splitlines()[1:]]
    except FileNotFoundError:
        return []


def tree_state(paths):
    """保全の確認用: 各パスの全体の状態（atime 以外）"""
    st = {}
    for q in paths:
        if os.path.lexists(q):
            if os.path.isdir(q) and not os.path.islink(q):
                st[q] = F.snapshot(q) + [("<self>", os.lstat(q).st_ino)]
            else:
                s = os.lstat(q)
                st[q] = (s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns, open(q, "rb").read() if os.path.isfile(q) else b"")
        else:
            st[q] = None
    return st


# ----------------------------------------------------------------------------
# 擬似のデータ（削除候補・回収候補・保護対象を含む全体）
# ----------------------------------------------------------------------------
class S:
    pass


def scenario(p):
    s = S()
    F.hist_init(p)
    s.logs = []
    for i in range(25, 0, -1):            # 履歴は古い順に追記
        rid, d = F.run(p, (100 + i) * DAY, "success", 100 + i)
        s.logs.append(d)
    s.log_cand = sorted(d for d in s.logs if int(os.path.basename(d).split("_")[2]) >= 121)   # 121〜125 日（最古 5 件）
    s.log_keep = sorted(set(s.logs) - set(s.log_cand))
    # 公開中の Blender（0.5 日前に公開）と旧世代
    s.pub_rid = F.mk_published(p, age=DAY // 2)
    os.makedirs(p.gens)
    s.gens = [F.mk_gen(p, a * DAY) for a in (1, 2, 3, 4, 5, 20, 30)]
    s.gen_cand = sorted(s.gens[5:])
    s.gen_keep = sorted(s.gens[:5])
    # 残留 staging: 公開後に残った旧世代（回収候補）と、未公開の成果物（触れない）
    s.old_rid = F.rid_at(DAY * 3 // 4, 2001)
    s.stg_adopt = F.mk_staging(p, s.pub_rid, s.old_rid, DAY * 3 // 4, complete=True)
    s.unpub_rid = F.rid_at(DAY * 2, 4000)
    s.stg_unpub = F.mk_staging(p, s.unpub_rid, s.unpub_rid, DAY * 2, complete=False)
    s.adopt_dest = os.path.join(p.gens, s.old_rid)
    # 一時 ZIP（作成時刻は実時間のため、基準時刻から 7 日以上前）と、公開中の ZIP のハードリンク（保護）
    s.zip_cand = [F.mk_file(p.unity + "/.sample-house-webgl.zip.tmp", "t1\n", 30 * DAY),
                  F.mk_file(p.unity + "/.sample-house-webgl.zip.tmp.20260101_000000_1", "t2\n", 30 * DAY)]
    s.zip_link = p.unity + "/.sample-house-webgl.zip.previous.tmp.20260101_000000_1"
    os.link(p.zip, s.zip_link)
    # 絶対に保護するもの
    with open(p.state + "/pipeline-current.state.checked-20260101_000000", "w") as f:
        f.write("old\n")
    os.makedirs(p.state + "/state-backups/b1")
    with open(p.state + "/state-backups/b1/x", "w") as f:
        f.write("b\n")
    os.makedirs(p.state + "/license-restore")
    with open(p.state + "/license-restore/current.state", "w") as f:
        f.write(f"session_id\t{'a' * 20}\nphase\tverified\nboot_id\t{F.BOOT}\n")
    os.chmod(p.state + "/license-restore/current.state", 0o600)
    os.makedirs(p.restore_logs + "/r1")
    with open(p.restore_logs + "/r1/restore.log", "w") as f:
        f.write("r\n")
    os.makedirs(p.unity + "/.sample-house-webgl.staging/x")
    os.makedirs(p.unity + "/.sample-house-webgl.previous/Build")
    s.protected = [p.history, p.state + "/pipeline-current.state.checked-20260101_000000", p.state + "/state-backups",
                   p.state + "/license-restore", p.restore_logs, p.bout, p.webgl, p.zip, p.zip_prev,
                   p.unity + "/.sample-house-webgl.staging", p.unity + "/.sample-house-webgl.previous",
                   s.zip_link, s.stg_unpub] + s.log_keep + s.gen_keep
    return s


CASES = []


def case(fn):
    CASES.append(fn)
    return fn


def gone(paths):
    return all(not os.path.lexists(q) for q in paths)


def present(paths):
    return all(os.path.lexists(q) for q in paths)


def trash_empty(p):
    for parent in (p.log_parent, p.gens, p.unity):
        t = os.path.join(parent, ".cc-muse-trash")
        if os.path.isdir(t) and os.listdir(t):
            return False
    return True


# ----------------------------------------------------------------------------
# 正常系・保全・冪等性・dry-run との一致
# ----------------------------------------------------------------------------
@case
def apply_normal(p):
    s = scenario(p)
    rc, out, _ = prune("dry-run")
    planned = {c[1] for c in (ln.split("\t") for ln in out.splitlines() if "\t" in ln and not ln.startswith("#"))
               if len(c) > 9 and c[9] in ("candidate", "adopt_candidate")}
    expect = set(s.log_cand + s.gen_cand + s.zip_cand + [s.stg_adopt])
    check(planned == expect, f"dry-run の削除候補・回収候補が想定どおり（{len(planned)} 件）")
    before = tree_state(s.protected)
    ino = os.lstat(s.stg_adopt).st_ino
    rc, out, err = prune("apply")
    check(rc == 0, f"apply の終了コード 0（{rc}: {err.strip()[:200]}）")
    res = results(out)
    check({k for k, v in res.items() if v == "deleted"} == set(s.log_cand + s.gen_cand + s.zip_cand), "dry-run の削除候補だけを削除した")
    check(res.get(s.stg_adopt) == "adopted", "staging を回収した")
    check(gone(s.log_cand + s.gen_cand + s.zip_cand + [s.stg_adopt]), "削除・回収したものは元の場所にない")
    check(os.path.isdir(s.adopt_dest) and os.lstat(s.adopt_dest).st_ino == ino, "回収先は同じディレクトリ（inode が同じ）")
    check(tree_state(s.protected) == before, "保護対象（履歴・checked・state-backups・ライセンスの復旧・公開中の成果物・ZIP・.previous・WebGLBuilder・新しいログ・新しい世代など）は変わっていない")
    check(trash_empty(p), "ごみ箱は空")
    ev = [c[2] for c in journal(p)]
    check(ev.count("deleted") == 9 and ev.count("adopted") == 1 and ev.count("planned") == 9 and ev.count("trashed") == 9,
          f"ジャーナル: planned 9・trashed 9・deleted 9・adopted 1（{ev.count('deleted')}・{ev.count('adopted')}）")
    # 冪等性: 2 回目は何もしない（回収した世代は最新のため保護される）
    before2 = tree_state([p.log_parent, p.gens, p.bparent, p.unity])
    rc, out, _ = prune("apply")
    check(rc == 0 and "planned 0" in out, "2 回目の apply は何もしない（計画 0 件）")
    after2 = tree_state([p.log_parent, p.gens, p.bparent, p.unity])
    check(after2 == before2, "2 回目の apply の前後で対象のディレクトリは変わらない")


@case
def report_dryrun_readonly(p):
    scenario(p)
    before = F.snapshot(ROOT)
    for m in ("report", "dry-run"):
        rc, out, _ = prune(m)
        check(rc == 0, f"--{m} の終了コード 0")
    check(F.snapshot(ROOT) == before, "--report・--dry-run は何も変更しない")
    rc, out, _ = prune("report")
    check("回収候補（--apply で generations へ移動。削除はしません）: 1 件" in out, "report に回収候補を表示")


# ----------------------------------------------------------------------------
# 前提・ロック
# ----------------------------------------------------------------------------
def refused(p, s, extra=None, why=""):
    before = F.snapshot(ROOT)
    rc, out, err = prune("apply", extra)
    check(rc == 3, f"{why}: 終了コード 3（{rc}: {err.strip()[:160]}）")
    check(F.snapshot(ROOT) == before or gone([]), f"{why}: 何も変更していない")
    return err


@case
def refused_state_file(p):
    s = scenario(p)
    F.write_run_state(p, F.rid_at(DAY, 9))
    err = refused(p, s, why="実行中の状態ファイル")
    check("pipeline-current.state" in err, "理由を表示")


@case
def refused_license_restore(p):
    s = scenario(p)
    with open(p.state + "/license-restore/current.state", "w") as f:
        f.write(f"session_id\t{'a' * 20}\nphase\tlogged_in\nboot_id\t{F.BOOT}\n")
    os.makedirs(ROOT + "/proc/sys/kernel/random", exist_ok=True)
    with open(ROOT + "/proc/sys/kernel/random/boot_id", "w") as f:
        f.write(F.BOOT + "\n")
    err = refused(p, s, why="ライセンスの復旧の進行中")
    check("ライセンスの復旧が進行中" in err, "理由を表示")


@case
def refused_bad_journal(p):
    s = scenario(p)
    with open(p.state + "/retention-journal.tsv", "w") as f:
        f.write("garbage\n")
    os.chmod(p.state + "/retention-journal.tsv", 0o600)
    err = refused(p, s, why="不正なジャーナル")
    check("ジャーナル" in err, "理由を表示")


@case
def lock_contention(p):
    s = scenario(p)
    for lock in (p.restore_lock, p.pipeline_lock):
        holder = subprocess.Popen(["flock", "-x", lock, "sleep", "30"])
        time.sleep(0.5)
        try:
            err = refused(p, s, why=f"ロックの保持中（{os.path.basename(lock)}）")
            check("取得できません" in err, "ロックを取得できないことを表示")
        finally:
            holder.kill()
            holder.wait()


@case
def double_apply(p):
    s = scenario(p)
    first = prune("apply", {"CC_MUSE_RETENTION_TEST_PAUSE_AT": "after_lock_pipeline"}, background=True)
    pf, _pid = wait_pause("after_lock_pipeline")
    if not pf:
        ng("1 つ目の apply が停止点に到達しない")
        first.kill()
        return
    rc, out, err = prune("apply")
    check(rc == 3 and "取得できません" in err, "2 つ目の apply はロックを取得できずに何もしない（終了コード 3）")
    release(pf)
    out1, _ = first.communicate(timeout=120)
    check(first.returncode == 0 and gone(s.log_cand), "1 つ目の apply は完了")


# ----------------------------------------------------------------------------
# 競合・差し替え・シンボリックリンク（直前の再判定の後、rename の前に外部から変更）
# ----------------------------------------------------------------------------
def pause_and(p, point, action, extra=None):
    proc = prune("apply", dict({"CC_MUSE_RETENTION_TEST_PAUSE_AT": point, "CC_MUSE_RETENTION_TEST_MAX_COUNT": "1"}, **(extra or {})),
                 background=True)
    pf, pid = wait_pause(point)
    if not pf:
        ng(f"停止点 {point} に到達しない")
        proc.kill()
        proc.communicate()
        return None, ""
    action(pid)
    release(pf)
    out, err = proc.communicate(timeout=120)
    return proc.returncode, out


@case
def race_replaced_dir(p):
    s = scenario(p)
    target = s.log_cand[0]
    moved = os.path.join(ROOT, "moved-original")

    def swap(_pid):
        os.rename(target, moved)
        os.makedirs(target)
        with open(target + "/new.txt", "w") as f:
            f.write("new\n")
    rc, out = pause_and(p, "before_rename", swap)
    check(results(out).get(target) == "restored", "移動後の照合で不一致 → 元に戻した（restored）")
    check(os.path.isfile(target + "/new.txt") and os.path.isfile(moved + "/pipeline.log"), "差し替えたディレクトリと元のディレクトリはどちらも残っている")
    check(rc == 0, f"終了コード 0（{rc}）")


@case
def race_added_file(p):
    s = scenario(p)
    target = s.log_cand[0]

    def add(_pid):
        with open(target + "/.cc-muse-keep", "w") as f:
            f.write("")
    rc, out = pause_and(p, "before_rename", add)
    check(results(out).get(target) == "restored", "中身が変わった → 元に戻した")
    check(os.path.isfile(target + "/.cc-muse-keep") and os.path.isfile(target + "/pipeline.log"), "ディレクトリは中身ごと残っている")


@case
def race_symlink(p):
    s = scenario(p)
    target = s.log_cand[0]
    victim = os.path.join(ROOT, "victim")

    def swap(_pid):
        os.rename(target, victim)
        os.symlink(victim, target)
    rc, out = pause_and(p, "before_rename", swap)
    check(results(out).get(target) == "restored", "シンボリックリンクへの差し替え → 元に戻した")
    check(os.path.islink(target) and os.path.isfile(victim + "/pipeline.log"), "リンクとリンク先はどちらも残っている（辿って削除しない）")


@case
def recheck_rejects(p):
    s = scenario(p)
    # 計画の後・直前の再判定の前に .cc-muse-keep を置く（after_lock_pipeline は計画の前のため、計画の後の停止点 before_rename を 2 件目で使う）
    target = s.log_cand[1]

    def keep(_pid):
        with open(target + "/.cc-muse-keep", "w") as f:
            f.write("")
    rc, out = pause_and(p, "before_rename", keep, {"CC_MUSE_RETENTION_TEST_MAX_COUNT": "50"})
    check(os.path.isfile(target + "/.cc-muse-keep") and os.path.isfile(target + "/pipeline.log"), "再判定で .cc-muse-keep を検出したログは残る")
    check(results(out).get(target) in ("skipped", "restored"), f"結果は skipped または restored（{results(out).get(target)}）")


# ----------------------------------------------------------------------------
# 削除途中の失敗・中断（SIGTERM・SIGKILL）と復旧
# ----------------------------------------------------------------------------
@case
def fail_during_delete(p):
    s = scenario(p)
    before = tree_state(s.protected)
    rc, out, err = prune("apply", {"CC_MUSE_RETENTION_TEST_FAIL_AT": "remove_child"})
    check(rc == 4, f"削除の途中の失敗 → 終了コード 4（中止）（{rc}）")
    first = s.log_cand[0]
    check(results(out).get(first) == "error", "最初の 1 件で中止")
    check(all(r == "skipped" for k, r in results(out).items() if k != first), "以降は実行しない")
    check(not trash_empty(p), "ごみ箱に途中のものが残る")
    rc, out, err = prune("apply")
    check(rc == 0, f"再実行で復旧・完了（{rc}: {err.strip()[:200]}）")
    rec = [c for c in tsv(out) if c[0] == "recovered"]
    check(len(rec) == 1 and rec[0][5] == "deleted", "中断した削除を再開して完了（recovered deleted）")
    check(gone(s.log_cand + s.gen_cand + s.zip_cand) and trash_empty(p), "すべて削除済み・ごみ箱は空")
    check(tree_state(s.protected) == before, "保護対象は変わっていない")


@case
def sigterm_during_delete(p):
    s = scenario(p)
    rc, out = pause_and(p, "remove_child", lambda pid: os.kill(pid, signal.SIGTERM), {"CC_MUSE_RETENTION_TEST_MAX_COUNT": "50"})
    check(rc == 5, f"SIGTERM → 終了コード 5（{rc}）")
    check(any(v == "interrupted" for v in results(out).values()), "実行中の 1 件は interrupted（ごみ箱に残る）")
    rc, out, _ = prune("apply")
    check(rc == 0 and gone(s.log_cand + s.gen_cand + s.zip_cand) and trash_empty(p), "再実行で再開・完了")


@case
def sigkill_after_rename(p):
    s = scenario(p)
    target = s.log_cand[0]
    rc, out = pause_and(p, "after_rename", lambda pid: os.kill(pid, signal.SIGKILL))
    check(rc is not None and rc != 0, f"SIGKILL で終了（{rc}）")
    check(not os.path.lexists(target) and not trash_empty(p), "ごみ箱に移した後・照合の前に停止")
    rc, out, err = prune("apply")
    check(rc == 0, f"再実行の終了コード 0（{rc}: {err.strip()[:200]}）")
    rec = [c for c in tsv(out) if c[0] == "recovered"]
    check(len(rec) == 1 and rec[0][5] == "restored", "照合の前に止まったものは元に戻す（restored）")
    check(results(out).get(target) == "deleted", "元に戻した後、改めて再判定して削除")
    check(trash_empty(p), "ごみ箱は空")


@case
def sigkill_after_trashed(p):
    s = scenario(p)
    target = s.log_cand[0]
    rc, out = pause_and(p, "after_trashed", lambda pid: os.kill(pid, signal.SIGKILL))
    check(not os.path.lexists(target) and not trash_empty(p), "ごみ箱に移して記録した後に停止")
    rc, out, _ = prune("apply")
    rec = [c for c in tsv(out) if c[0] == "recovered"]
    check(rc == 0 and len(rec) == 1 and rec[0][5] == "deleted", "再実行で削除を再開（recovered deleted）")
    check(trash_empty(p) and gone(s.log_cand), "ごみ箱は空・候補はすべて削除済み")


@case
def sigkill_before_rename(p):
    s = scenario(p)
    target = s.log_cand[0]
    rc, out = pause_and(p, "before_rename", lambda pid: os.kill(pid, signal.SIGKILL))
    check(os.path.isdir(target), "移動の前に停止 → 元の場所のまま")
    rc, out, _ = prune("apply")
    check(rc == 0 and gone(s.log_cand) and trash_empty(p), "再実行で通常どおり削除")


@case
def sigkill_during_adopt(p):
    s = scenario(p)
    ino = os.lstat(s.stg_adopt).st_ino
    # 削除をすべて済ませた後、回収の rename の後に停止する
    rc, out, _ = prune("apply", {"CC_MUSE_RETENTION_TEST_MAX_COUNT": "50"})
    F.reset(ROOT)
    s = scenario(p)
    ino = os.lstat(s.stg_adopt).st_ino
    proc = prune("apply", {"CC_MUSE_RETENTION_TEST_PAUSE_AT": "after_rename", "CC_MUSE_RETENTION_TEST_MAX_COUNT": "0",
                           "CC_MUSE_RETENTION_TEST_MAX_BYTES": "0"}, background=True)
    pf, pid = wait_pause("after_rename")
    if not pf:
        ng("回収の停止点に到達しない")
        proc.kill()
        proc.communicate()
        return
    os.kill(pid, signal.SIGKILL)
    release(pf)
    proc.communicate(timeout=60)
    check(os.path.isdir(s.adopt_dest) and os.lstat(s.adopt_dest).st_ino == ino, "回収の rename の後に停止 → 移動先にある")
    rc, out, _ = prune("apply", {"CC_MUSE_RETENTION_TEST_MAX_COUNT": "0", "CC_MUSE_RETENTION_TEST_MAX_BYTES": "0"})
    rec = [c for c in tsv(out) if c[0] == "recovered"]
    check(rc == 0 and len(rec) == 1 and rec[0][5] == "adopted", "再実行で回収済みを確認（recovered adopted）")
    check(os.path.isdir(s.adopt_dest) and not os.path.lexists(s.stg_adopt), "回収した世代は残り、削除されていない")


# ----------------------------------------------------------------------------
# 上限・ごみ箱の不明な項目
# ----------------------------------------------------------------------------
@case
def limits(p):
    s = scenario(p)
    rc, out, _ = prune("apply", {"CC_MUSE_RETENTION_TEST_MAX_COUNT": "2"})
    res = results(out)
    check(sum(1 for v in res.values() if v == "deleted") == 2, "1 回の削除の件数の上限（2 件）")
    check(sum(1 for c in tsv(out) if c[0] == "skip" and "上限" in c[6]) == 7, "残りは上限のため実行しない")
    rc, out, _ = prune("apply", {"CC_MUSE_RETENTION_TEST_MAX_BYTES": "1"})
    check(sum(1 for v in results(out).values() if v == "deleted") == 0, "容量の上限（1 バイト）では削除しない")


@case
def unknown_trash_entry(p):
    s = scenario(p)
    t = os.path.join(p.log_parent, ".cc-muse-trash")
    os.makedirs(t + "/stranger", mode=0o700)
    os.chmod(t, 0o700)
    with open(t + "/stranger/x", "w") as f:
        f.write("x\n")
    rc, out, err = prune("apply")
    check(rc == 4 and os.path.isfile(t + "/stranger/x"), "ジャーナルにないごみ箱の項目には触れず、新しい操作もしない（終了コード 4）")
    check("ジャーナルにないごみ箱の項目" in err, "警告を表示")
    check(present(s.log_cand + s.gen_cand + s.zip_cand), "ほかの削除も行わない")


@case
def invalid_history_no_log_delete(p):
    s = scenario(p)
    with open(p.history, "a") as f:
        f.write("garbage\n")
    rc, out, _ = prune("apply")
    check(rc == 0 and present(s.log_cand), "履歴が不正ならログは削除しない")
    check(gone(s.gen_cand + s.zip_cand), "ほかの分類は独立して処理する")


# ----------------------------------------------------------------------------
# MUST 1: ジャーナルの不正なパス・記録で、保護対象を削除しない（復旧・削除を全面停止）
# ----------------------------------------------------------------------------
import retention_apply as A   # noqa: E402  （テスト用のルートの環境変数の設定の後に読む）

OP = "20270101_000000_77"


def jrow(t_event, cat, src, tgt, dev="1", ino="1", size="1", mhash="0" * 64, op=OP, detail="-"):
    return "\t".join([F.iso(F.NOW), op, t_event, cat, src, tgt, str(dev), str(ino), str(size), mhash, detail])


def write_journal(p, rows):
    with open(os.path.join(p.state, "retention-journal.tsv"), "w") as f:
        f.write(A.JOURNAL_HEADER + "\n" + "".join(r + "\n" for r in rows))
    os.chmod(os.path.join(p.state, "retention-journal.tsv"), 0o600)


def pre_locks(p):
    for q in (p.restore_lock, p.pipeline_lock):
        open(q, "a").close()
        os.chmod(q, 0o600)


def tamper_case(p, make_rows, expect_rc=3, expect_msg="ジャーナルの行"):
    s = scenario(p)
    pre_locks(p)
    write_journal(p, make_rows(p, s))
    before = F.snapshot(ROOT)
    rc, out, err = prune("apply")
    check(rc == expect_rc, f"終了コード {expect_rc}（{rc}: {err.strip()[:200]}）")
    check(expect_msg in err, f"理由を表示（{expect_msg}）")
    check(F.snapshot(ROOT) == before, "何も削除・移動・変更していない（テスト用のルートの全体が同じ）")


def ino_of(q):
    st = os.lstat(q)
    return st.st_dev, st.st_ino


def pair(cat, src, tgt, dev, ino):
    return [jrow("planned", cat, src, tgt, dev, ino), jrow("trashed", cat, src, tgt, dev, ino)]


@case
def journal_target_protected_zip(p):
    def rows(p, s):
        d, i = ino_of(p.zip)
        return pair("zip_tmp", p.unity + "/.sample-house-webgl.zip.tmp", p.zip, d, i)
    tamper_case(p, rows)
    check(os.path.isfile(p.zip), "現在の ZIP は残っている")


@case
def journal_target_state_files(p):
    def rows(p, s):
        d, i = ino_of(p.history)
        return pair("log", p.log_parent + "/" + F.rid_at(200 * DAY), p.history, d, i)
    tamper_case(p, rows)


@case
def journal_target_legacy(p):
    def rows(p, s):
        lg = F.mk_gen(p, 300 * DAY, "legacy-20250101_000000")
        d, i = ino_of(lg)
        return pair("blender_generation", lg, p.gens + "/.cc-muse-trash/" + OP + ".1.legacy-20250101_000000", d, i)
    tamper_case(p, rows)


@case
def journal_target_outside(p):
    def rows(p, s):
        victim = os.path.join(ROOT, "victim-dir")
        os.makedirs(victim)
        d, i = ino_of(victim)
        return pair("log", s.log_cand[0], victim, d, i)
    tamper_case(p, rows)
    check(os.path.isdir(os.path.join(ROOT, "victim-dir")), "親の外のディレクトリは残っている")


@case
def journal_target_dotdot(p):
    def rows(p, s):
        d, i = ino_of(p.zip)
        return pair("zip_tmp", p.unity + "/.sample-house-webgl.zip.tmp", p.unity + "/.cc-muse-trash/../sample-house-webgl.zip", d, i)
    tamper_case(p, rows)


@case
def journal_category_mismatch(p):
    def rows(p, s):
        g = s.gen_keep[0]
        d, i = ino_of(g)
        name = os.path.basename(g)
        return pair("log", g, p.log_parent + "/.cc-muse-trash/" + OP + ".1." + name, d, i)
    tamper_case(p, rows)


@case
def journal_unknown_event(p):
    def rows(p, s):
        src = s.log_cand[0]
        tgt = p.log_parent + "/.cc-muse-trash/" + OP + ".1." + os.path.basename(src)
        return [jrow("planned", "log", src, tgt), jrow("nuke", "log", src, tgt)]
    tamper_case(p, rows)


@case
def journal_bad_order_and_values(p):
    def rows(p, s):
        src = s.log_cand[0]
        tgt = p.log_parent + "/.cc-muse-trash/" + OP + ".1." + os.path.basename(src)
        return [jrow("trashed", "log", src, tgt)]            # planned のない trashed
    tamper_case(p, rows)
    for bad in (lambda src, tgt: [jrow("planned", "log", src, tgt, ino="x")],                       # ino が数値でない
                lambda src, tgt: [jrow("planned", "log", src, tgt, op="20270101_000000_78")],      # target の op_id と記録の op_id が違う
                lambda src, tgt: [jrow("planned", "log", src, tgt, mhash="-")]):                    # 中身の一覧の SHA256 がない
        F.reset(ROOT)
        s = scenario(p)
        pre_locks(p)
        src = s.log_cand[0]
        tgt = p.log_parent + "/.cc-muse-trash/" + OP + ".1." + os.path.basename(src)
        write_journal(p, bad(src, tgt))
        before = F.snapshot(ROOT)
        rc, out, err = prune("apply")
        check(rc == 3 and F.snapshot(ROOT) == before, f"不正な値の記録 → 終了コード 3・変更なし（{rc}）")


@case
def journal_valid_row_but_protected_inode(p):
    # 形式は正しい記録で、ごみ箱の中の名前が現在の ZIP のハードリンクを指す（中身の一覧の記録も一致させる）→ 触れずに止める
    s = scenario(p)
    pre_locks(p)
    t = p.unity + "/.cc-muse-trash"
    os.makedirs(t, mode=0o700)
    os.chmod(t, 0o700)
    name = OP + ".1..sample-house-webgl.zip.tmp"
    os.link(p.zip, t + "/" + name)
    st = os.lstat(t + "/" + name)
    ctx = A.O.make_ctx()
    mh = A.write_manifest(ctx, name, A.tree_record(st, None))
    write_journal(p, pair("zip_tmp", p.unity + "/.sample-house-webgl.zip.tmp", t + "/" + name, st.st_dev, st.st_ino)[:1]
                  + [jrow("trashed", "zip_tmp", p.unity + "/.sample-house-webgl.zip.tmp", t + "/" + name, st.st_dev, st.st_ino, mhash=mh)])
    # planned の行も同じ SHA256 にする
    write_journal(p, [jrow("planned", "zip_tmp", p.unity + "/.sample-house-webgl.zip.tmp", t + "/" + name, st.st_dev, st.st_ino, mhash=mh),
                      jrow("trashed", "zip_tmp", p.unity + "/.sample-house-webgl.zip.tmp", t + "/" + name, st.st_dev, st.st_ino, mhash=mh)])
    before = tree_state([p.zip, t])
    links = os.lstat(p.zip).st_nlink
    rc, out, err = prune("apply")
    check(rc == 4, f"終了コード 4（{rc}）")
    check(tree_state([p.zip, t]) == before and os.lstat(p.zip).st_nlink == links, "ZIP とごみ箱の中の名前はどちらも残っている（リンク数も同じ）")
    check(present(s.log_cand + s.gen_cand), "新しい削除も行わない")


# ----------------------------------------------------------------------------
# MUST 2: 中断後にごみ箱へ追加・変更されたものを削除しない（記録と一致する項目だけを削除）
# ----------------------------------------------------------------------------
def trash_entry(p):
    t = os.path.join(p.log_parent, ".cc-muse-trash")
    names = sorted(os.listdir(t)) if os.path.isdir(t) else []
    return os.path.join(t, names[0]) if names else None


@case
def kill_then_add_and_replace(p):
    s = scenario(p)
    rc, out = pause_and(p, "remove_child", lambda pid: os.kill(pid, signal.SIGKILL))
    e = trash_entry(p)
    check(e is not None and os.path.isdir(e), "削除の途中で停止（ごみ箱に残る）")
    if not e:
        return
    with open(e + "/added.txt", "w") as f:
        f.write("added\n")
    os.unlink(e + "/summary.txt")
    with open(e + "/summary.txt", "w") as f:
        f.write("replaced\n")
    rc, out, err = prune("apply")
    check(rc == 4, f"記録にない・変更された項目 → 残して止める（終了コード 4）（{rc}）")
    check(os.path.isfile(e + "/added.txt") and open(e + "/summary.txt").read() == "replaced\n", "追加したファイル・置き換えたファイルは削除されない")
    check(not os.path.lexists(e + "/pipeline.log") and not os.path.lexists(e + "/blender"), "記録と一致する項目だけを削除した")
    check(any(c[2] == "quarantined" for c in journal(p)), "ジャーナルに quarantined")
    check(present(s.log_cand[1:] + s.gen_cand + s.zip_cand), "新しい削除は行わない")
    rc, out, err = prune("apply")
    check(rc == 4 and os.path.isfile(e + "/added.txt"), "次回も、残したものがある間は止まる")


@case
def live_add_during_delete(p):
    s = scenario(p)

    def add(_pid):
        e = trash_entry(p)
        with open(e + "/late.txt", "w") as f:
            f.write("late\n")
    rc, out = pause_and(p, "remove_child", add, {"CC_MUSE_RETENTION_TEST_MAX_COUNT": "50"})
    e = trash_entry(p)
    check(rc == 4, f"削除の途中で追加されたファイル → 残して止める（終了コード 4）（{rc}）")
    check(e is not None and os.path.isfile(e + "/late.txt"), "追加されたファイルは削除されない")
    check(results(out).get(s.log_cand[0]) == "quarantined", "結果は quarantined")


@case
def manifest_tampered_or_missing(p):
    for mode in ("tamper", "missing"):
        F.reset(ROOT)
        s = scenario(p)
        rc, out = pause_and(p, "after_trashed", lambda pid: os.kill(pid, signal.SIGKILL))
        e = trash_entry(p)
        mdir = os.path.join(p.state, "retention-manifests")
        m = os.path.join(mdir, os.path.basename(e)) if e else None
        if not (e and os.path.isfile(m)):
            ng(f"{mode}: 前提（ごみ箱の項目・中身の一覧の記録）が作れない")
            continue
        if mode == "tamper":
            with open(m, "a") as f:
                f.write("x\tfile\t1\t1\t1\t0\t0\n")
        else:
            os.unlink(m)
        before = tree_state([e])
        rc, out, err = prune("apply")
        check(rc == 4 and tree_state([e]) == before, f"中身の一覧の記録が{'改ざん' if mode == 'tamper' else 'ない'} → 触れずに止める（{rc}）")


@case
def planned_then_changed(p):
    # ごみ箱へ移した直後（照合の前）に停止 → 中身が追加されていたら元に戻さず・削除もせず残して止める
    s = scenario(p)
    rc, out = pause_and(p, "after_rename", lambda pid: os.kill(pid, signal.SIGKILL))
    e = trash_entry(p)
    if not e:
        ng("ごみ箱の項目がない")
        return
    with open(e + "/added.txt", "w") as f:
        f.write("added\n")
    rc, out, err = prune("apply")
    check(rc == 4 and os.path.isfile(e + "/added.txt") and os.path.isfile(e + "/pipeline.log"), "中身が記録と異なる → 残して止める（何も削除しない）")


def main():
    global PASSED, FAILED, case_failed
    try:
        for fn in CASES:
            if FILTER and fn.__name__ not in FILTER:
                continue
            print(f"== {fn.__name__}")
            case_failed = False
            p = F.reset(ROOT)
            for q in os.listdir(ROOT):
                if q.startswith("pause.") or q in ("moved-original", "victim"):
                    os.system(f"rm -rf -- '{ROOT}/{q}'")
            try:
                fn(p)
            except Exception as e:   # noqa: BLE001
                ng(f"例外: {e!r}")
            if case_failed:
                FAILED += 1
                FAILED_NAMES.append(fn.__name__)
            else:
                PASSED += 1
    finally:
        F.cleanup_root(ROOT)
    print()
    print(f"結果: {PASSED} 件成功、{FAILED} 件失敗")
    if FAILED:
        print("  失敗: " + ", ".join(FAILED_NAMES))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
