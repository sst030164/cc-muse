#!/usr/bin/env python3
# retention_logs（パイプラインのログの自動削除の判定）の単体テスト（Claude Code の作業コンテナ専用。Muse では使わない）。
#   python3 -B scripts/tests/test_retention_logs.py
# 一時ディレクトリのテスト用のルートだけを使う（/home/hatch には触れない）。
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import retention_fixtures as F  # noqa: E402

ROOT = F.setup_root()

import shutil  # noqa: E402

import retention_logs as L  # noqa: E402
import retention_ops as O  # noqa: E402

DAY = F.DAY
CTX = O.make_ctx()
RESULTS = []


def case(fn):
    name = fn.__doc__ or fn.__name__
    try:
        p = F.reset(ROOT)
        fn(p)
        RESULTS.append(True)
        print(f"  ok: {name}")
    except AssertionError as e:
        RESULTS.append(False)
        print(f"  NG: {name}: {e}")
    except Exception as e:   # noqa: BLE001
        RESULTS.append(False)
        print(f"  NG: {name}: 例外 {type(e).__name__}: {e}")
    return fn


def names(actions):
    return [a.name for a in actions]


def fillers(p, n=20, start_age=2 * DAY, results=("success",)):
    """新しいログ n 件（最新 20 件の保護用）。results を順に使う"""
    out = []
    for i in range(n):
        rid, _ = F.run(p, start_age + i * 3600, results[i % len(results)], pid=5000 + i)
        out.append(rid)
    return out


def basic(p):
    """古い success 1 件（候補）＋新しい 20 件"""
    F.hist_init(p)
    old, d = F.run(p, 100 * DAY, "success")
    fillers(p)
    return old, d


def recheck_one(p, action):
    pfd = O.open_fixed_dir(CTX.log_parent)
    try:
        return L.recheck(CTX, action, pfd)
    finally:
        os.close(pfd)


@case
def t_newest20(p):
    """最新 20 件の保護（古い success 25 件 → 古い 5 件だけ）"""
    F.hist_init(p)
    rids = []
    for i in range(25):                       # 古い順に履歴へ追記する
        rid, _ = F.run(p, (200 - i) * DAY, "success")
        rids.append(rid)
    got = names(L.plan(CTX))
    assert got == sorted(rids[:5]), got
    a = L.plan(CTX)[0]
    assert a.op == "delete" and a.category == "log" and a.parent == CTX.log_parent and a.ident.ftype == "dir"
    assert a.manifest and a.size == O.manifest_size(a.manifest) and a.size > 0 and a.reason


@case
def t_boundaries(p):
    """success 30 日・failure / interrupted 90 日の境界"""
    F.hist_init(p)
    s_in, _ = F.run(p, 30 * DAY - 1, "success", pid=1)
    s_out, _ = F.run(p, 30 * DAY, "success", pid=2)
    f_in, _ = F.run(p, 90 * DAY - 1, "failure", pid=3)
    f_out, _ = F.run(p, 90 * DAY, "failure", pid=4)
    i_in, _ = F.run(p, 90 * DAY - 1, "interrupted", pid=5)
    i_out, _ = F.run(p, 90 * DAY, "interrupted", pid=6)
    v_out, _ = F.run(p, 91 * DAY, "vmswap", pid=7)
    u_in, _ = F.run(p, 30 * DAY - 1, "unrecorded", pid=8)
    u_out, _ = F.run(p, 30 * DAY, "unrecorded", pid=9)
    fillers(p, results=("success", "failure", "interrupted"))
    got = names(L.plan(CTX))
    assert got == sorted([s_out, f_out, i_out, v_out, u_out]), got
    for x in (s_in, f_in, i_in, u_in):
        assert x not in got, x


@case
def t_start_only_latest(p):
    """start だけ・最新の success / failure / interrupted は保護"""
    F.hist_init(p)
    plain, _ = F.run(p, 300 * DAY, "success", pid=1)
    so, _ = F.run(p, 300 * DAY, "start_only", pid=2)
    fillers(p, results=("success",))
    ls, _ = F.run(p, 250 * DAY, "success", pid=3)       # 履歴の最後の success
    lf, _ = F.run(p, 250 * DAY, "failure", pid=4)
    li, _ = F.run(p, 250 * DAY, "interrupted", pid=5)
    got = names(L.plan(CTX))
    assert got == [plain], got


@case
def t_keep(p):
    """.cc-muse-keep は保護"""
    F.hist_init(p)
    k, d = F.run(p, 100 * DAY, "success", pid=1)
    ok, _ = F.run(p, 100 * DAY, "success", pid=2)
    open(os.path.join(d, ".cc-muse-keep"), "w").close()
    fillers(p)
    assert names(L.plan(CTX)) == [ok]


@case
def t_history_missing(p):
    """履歴がない → 何も返さない"""
    basic(p)
    os.unlink(p.history)
    assert L.plan(CTX) == []


@case
def t_history_bad_header(p):
    """履歴の見出し行が不正 → 何も返さない"""
    basic(p)
    with open(p.history) as f:
        body = f.read().split("\n", 1)[1]
    with open(p.history, "w") as f:
        f.write("#version\tbad\n" + body)
    assert L.plan(CTX) == []


@case
def t_baseline(p):
    """基準（古い success 1 件 → 1 件）"""
    old, _ = basic(p)
    assert names(L.plan(CTX)) == [old]


@case
def t_state_invalid(p):
    """状態ファイルが不正 → 何も返さない"""
    basic(p)
    with open(p.run_state, "w") as f:
        f.write("garbage\n")
    os.chmod(p.run_state, 0o600)
    assert L.plan(CTX) == []


@case
def t_state_valid(p):
    """状態ファイルがある（正しい形式）→ 何も返さない"""
    F.hist_init(p)
    F.run(p, 100 * DAY, "success")
    fl = fillers(p)
    F.write_run_state(p, fl[0])
    assert L.plan(CTX) == []


@case
def t_symlink_special_owner(p):
    """シンボリックリンク・中の特殊ファイル・他の所有者は計画しない"""
    F.hist_init(p)
    ok, _ = F.run(p, 100 * DAY, "success", pid=1)
    fifo, d1 = F.run(p, 100 * DAY, "success", pid=2)
    os.mkfifo(os.path.join(d1, "fifo"))
    own, d2 = F.run(p, 100 * DAY, "success", pid=3)
    target = os.path.join(ROOT, "elsewhere")
    os.makedirs(target, exist_ok=True)
    sl = F.rid_at(100 * DAY, 4)
    os.symlink(target, os.path.join(p.log_parent, sl))
    F.hist_start(p, sl)
    F.hist_end(p, sl, "success")
    fillers(p)
    got_before = names(L.plan(CTX))
    if os.geteuid() == 0:
        os.chown(d2, 12345, 12345)
        assert names(L.plan(CTX)) == [ok], names(L.plan(CTX))
    else:
        assert got_before == sorted([ok, own]), got_before
    shutil.rmtree(target)


@case
def t_owner_inside(p):
    """中のファイルの所有者が他（root のときだけ）→ 計画しない"""
    F.hist_init(p)
    ok, _ = F.run(p, 100 * DAY, "success", pid=1)
    x, d = F.run(p, 100 * DAY, "success", pid=2)
    fillers(p)
    if os.geteuid() == 0:
        os.chown(os.path.join(d, "summary.txt"), 12345, 12345)
        assert names(L.plan(CTX)) == [ok]


@case
def t_readonly_deterministic(p):
    """plan は読み取りのみで、結果は決定的"""
    F.hist_init(p)
    for i in range(25):
        F.run(p, (200 - i) * DAY, "success")
    s1 = F.snapshot(ROOT)
    a1 = L.plan(CTX)
    a2 = L.plan(CTX)
    s2 = F.snapshot(ROOT)
    assert s1 == s2, "plan で変更があります"
    assert a1 == a2 and len(a1) == 5


@case
def t_recheck_ok(p):
    """recheck: 変化がなければ None、何も変更しない"""
    basic(p)
    a = L.plan(CTX)[0]
    s1 = F.snapshot(ROOT)
    r = recheck_one(p, a)
    assert r is None, r
    assert F.snapshot(ROOT) == s1, "recheck で変更があります"


@case
def t_recheck_replaced(p):
    """recheck: 同じ名前の別のディレクトリに置き換え → 理由"""
    old, d = basic(p)
    a = L.plan(CTX)[0]
    os.rename(d, os.path.join(ROOT, "moved"))
    shutil.copytree(os.path.join(ROOT, "moved"), d, copy_function=shutil.copy2)
    r = recheck_one(p, a)
    assert r is not None, r
    shutil.rmtree(os.path.join(ROOT, "moved"))


@case
def t_recheck_file_added(p):
    """recheck: 中にファイルが追加 → 理由"""
    old, d = basic(p)
    a = L.plan(CTX)[0]
    F.mk_file(os.path.join(d, "blender", "extra.log"), age=100 * DAY)
    r = recheck_one(p, a)
    assert r is not None and "中身" in r, r


@case
def t_recheck_keep(p):
    """recheck: .cc-muse-keep が追加 → 理由"""
    old, d = basic(p)
    a = L.plan(CTX)[0]
    open(os.path.join(d, ".cc-muse-keep"), "w").close()
    r = recheck_one(p, a)
    assert r is not None, r


@case
def t_recheck_history_invalid(p):
    """recheck: 計画の後に履歴が不正 → 理由"""
    basic(p)
    a = L.plan(CTX)[0]
    with open(p.history, "a") as f:
        f.write("broken line\n")
    r = recheck_one(p, a)
    assert r is not None, r


@case
def t_recheck_state_appeared(p):
    """recheck: 計画の後に状態ファイルが現れた → 理由"""
    basic(p)
    a = L.plan(CTX)[0]
    F.write_run_state(p, F.rid_at(1 * 3600, 9999))
    r = recheck_one(p, a)
    assert r is not None, r


@case
def t_recheck_symlink(p):
    """recheck: シンボリックリンクに置き換え → 理由（例外を投げない）"""
    old, d = basic(p)
    a = L.plan(CTX)[0]
    moved = os.path.join(ROOT, "moved")
    os.rename(d, moved)
    os.symlink(moved, d)
    s1 = F.snapshot(ROOT)
    r = recheck_one(p, a)
    assert r is not None, r
    assert F.snapshot(ROOT) == s1
    os.unlink(d)
    shutil.rmtree(moved)


@case
def t_recheck_bad_parent_fd(p):
    """recheck: parent_fd が別のディレクトリ → 理由"""
    basic(p)
    a = L.plan(CTX)[0]
    pfd = O.open_fixed_dir(p.state)
    try:
        r = L.recheck(CTX, a, pfd)
    finally:
        os.close(pfd)
    assert r is not None, r


F.cleanup_root(ROOT)
ok = sum(RESULTS)
ng = len(RESULTS) - ok
print(f"結果: {ok} 件成功、{ng} 件失敗")
sys.exit(1 if ng else 0)
