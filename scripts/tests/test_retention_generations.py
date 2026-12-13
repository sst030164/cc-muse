# retention_generations（Blender の旧世代の自動削除の判定）の単体テスト（Claude Code の作業コンテナ専用。Muse では使わない）。
# 実行: python3 -B scripts/tests/test_retention_generations.py
# 一時ディレクトリの擬似の /home/hatch だけを使う（実際の /home/hatch には触れない）。
import os
import shutil
import sys
import traceback

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import retention_fixtures as F  # noqa: E402

ROOT = F.setup_root()

import retention as R  # noqa: E402
import retention_ops as O  # noqa: E402
import retention_generations as G  # noqa: E402

DAY = F.DAY
RESULTS = []


def ctx():
    return O.make_ctx()


def names(actions):
    return [a.name for a in actions]


def gen_name(age):
    return F.rid_at(age, 2000)


def standard(p, ages=(1 * DAY, 2 * DAY, 3 * DAY, 4 * DAY, 5 * DAY)):
    """新しい 5 世代（保護）を作る"""
    for a in ages:
        F.mk_gen(p, a)


def parent_fd(c):
    return O.open_fixed_dir(c.blender_gens)


def do_recheck(c, a):
    fd = parent_fd(c)
    try:
        return G.recheck(c, a, fd)
    finally:
        os.close(fd)


def case(title):
    def deco(fn):
        def run():
            p = F.reset(ROOT)
            try:
                fn(p)
                RESULTS.append((True, title))
                print(f"  ok: {title}")
            except Exception:
                RESULTS.append((False, title))
                print(f"  NG: {title}")
                traceback.print_exc()
        run.__name__ = fn.__name__
        CASES.append(run)
        return fn
    return deco


CASES = []


def eq(got, want, msg=""):
    if got != want:
        raise AssertionError(f"{msg} 期待 {want!r}、実際 {got!r}")


def assert_reason(r, msg=""):
    if not isinstance(r, str) or not r:
        raise AssertionError(f"{msg} 理由が返るはず（実際 {r!r}）")


# ----------------------------------------------------------------------------
# plan
# ----------------------------------------------------------------------------
@case("5 世代・14 日・直前 2 世代の規則（14 日と 100 日だけが対象）")
def _(p):
    standard(p)
    F.mk_gen(p, 14 * DAY - 1)
    F.mk_gen(p, 14 * DAY)
    F.mk_gen(p, 100 * DAY)
    acts = G.plan(ctx())
    eq(names(acts), sorted([gen_name(14 * DAY), gen_name(100 * DAY)]))
    for a in acts:
        eq(a.op, "delete")
        eq(a.category, G.CATEGORY)
        eq(a.parent, p.gens)
        eq(a.ident.ftype, "dir")
        eq(len(a.manifest), 4)
        eq(a.extra["marker"]["run_id"], a.name)
        eq(set(a.extra["sha256"]), set(R.BLENDER_FILES))
        if a.size <= 0:
            raise AssertionError("size が 0")


@case("古くても最新 5 世代・直前 2 世代は対象外")
def _(p):
    for d in (100, 200, 300, 400, 500):
        F.mk_gen(p, d * DAY)
    eq(names(G.plan(ctx())), [])
    F.mk_gen(p, 600 * DAY)
    eq(names(G.plan(ctx())), [gen_name(600 * DAY)])


@case(".N 付きの名前（run_id は .N を除いた部分）も対象になる")
def _(p):
    standard(p)
    n = gen_name(30 * DAY) + ".2"
    F.mk_gen(p, 30 * DAY, name=n)
    eq(names(G.plan(ctx())), [n])


@case("legacy-* は常に対象外")
def _(p):
    standard(p)
    d = os.path.join(p.gens, "legacy-20200101_000000")
    F.write_generation(d, "legacy-20200101_000000", F.NOW - 400 * DAY)
    eq(names(G.plan(ctx())), [])


def broken(p, mutate):
    standard(p)
    d = F.mk_gen(p, 30 * DAY)
    mutate(d)
    return d


def marker_rewrite(d, fn):
    m = os.path.join(d, R.BLENDER_MARKER)
    with open(m) as f:
        lines = f.read().splitlines()
    with open(m, "w") as f:
        f.write("".join(x + "\n" for x in fn(lines)))


def symlink_inside(d):
    os.remove(os.path.join(d, "sample_house.png"))
    os.symlink("sample_house.fbx", os.path.join(d, "sample_house.png"))


def gen_is_symlink(d):
    elsewhere = os.path.join(os.path.dirname(os.path.dirname(d)), "elsewhere")
    os.rename(d, elsewhere)
    os.symlink(elsewhere, d)


BROKEN = [
    ("目印がない", lambda d: os.remove(os.path.join(d, R.BLENDER_MARKER))),
    ("目印が不完全（SHA256 なし）", lambda d: marker_rewrite(d, lambda ls: [x for x in ls if not x.startswith("sha256.")])),
    ("目印が不完全（created_at なし）", lambda d: marker_rewrite(d, lambda ls: [x for x in ls if not x.startswith("created_at")])),
    ("目印の run_id が名前と不一致", lambda d: marker_rewrite(
        d, lambda ls: [("run_id\t20200101_000000_1" if x.startswith("run_id") else x) for x in ls])),
    ("目印の format_version が 1 ではない", lambda d: marker_rewrite(
        d, lambda ls: [("format_version\t2" if x.startswith("format_version") else x) for x in ls])),
    ("SHA256 の不一致", lambda d: open(os.path.join(d, "sample_house.fbx"), "a").write("x")),
    ("想定外のファイル", lambda d: open(os.path.join(d, "extra.txt"), "w").close()),
    ("ファイルが足りない", lambda d: os.remove(os.path.join(d, "sample_house.blend"))),
    ("中にサブディレクトリ", lambda d: os.mkdir(os.path.join(d, "sub"))),
    ("中にシンボリックリンク", symlink_inside),
    ("世代のディレクトリがシンボリックリンク", gen_is_symlink),
    ("所有者が異なる（ディレクトリ）", lambda d: os.chown(d, 12345, 12345)),
    ("所有者が異なる（中のファイル）", lambda d: os.chown(os.path.join(d, "sample_house.png"), 12345, 12345)),
    (".cc-muse-keep がある", lambda d: open(os.path.join(d, R.KEEP_MARK), "w").close()),
]

for _title, _mut in BROKEN:
    def _mk(mut):
        def body(p):
            broken(p, mut)
            eq(names(G.plan(ctx())), [])
        return body
    case(f"保護: {_title} → 対象外")(_mk(_mut))


def force_candidate(name):
    """evaluate_generations の name の判定を candidate に書き換える（独立の確認だけで拒否されることの確認用）"""
    orig = R.evaluate_generations

    def fake():
        items, notes = orig()
        for it in items:
            if os.path.basename(it.path) == name:
                it.decision, it.codes, it.reasons = "candidate", ["expired"], ["(テスト) 強制"]
        return items, notes
    R.evaluate_generations = fake
    return orig


INDEPENDENT = [("（対照）壊れていない", lambda d: None)] + BROKEN + [("legacy", None)]

for _title, _mut in INDEPENDENT:
    def _mk2(title, mut):
        def body(p):
            for d in range(1, 7):
                F.mk_gen(p, d * DAY)         # 有効 6 世代（下限 5 を満たす）
            if mut is None:
                name = "legacy-20200101_000000"
                F.write_generation(os.path.join(p.gens, name), name, F.NOW - 400 * DAY)
            else:
                mut(F.mk_gen(p, 30 * DAY))
            bad = "legacy-20200101_000000" if mut is None else gen_name(30 * DAY)
            orig = force_candidate(bad)
            try:
                got = names(G.plan(ctx()))
            finally:
                R.evaluate_generations = orig
            if title.startswith("（対照）"):
                eq(got, [bad], "対照")
            elif got:
                raise AssertionError(f"独立の確認で除かれていない: {got}")
        return body
    case(f"独立の確認: {_title} → evaluate_generations が候補としても対象外")(_mk2(_title, _mut))


@case("保護: 名前が想定外の形式 → 対象外")
def _(p):
    standard(p)
    F.write_generation(os.path.join(p.gens, "random-name"), "random-name", F.NOW - 100 * DAY)
    eq(names(G.plan(ctx())), [])


@case("保護: 別のファイルシステム（擬似）→ 対象外")
def _(p):
    standard(p)
    d = F.mk_gen(p, 30 * DAY)
    os.environ["CC_MUSE_RETENTION_TEST_FOREIGN_DEV"] = os.path.relpath(d, ROOT)
    try:
        eq(names(G.plan(ctx())), [])
    finally:
        del os.environ["CC_MUSE_RETENTION_TEST_FOREIGN_DEV"]


@case("公開中の sample-house（古い目印付き）は決して対象にならない")
def _(p):
    standard(p)
    F.mk_published(p, rid=gen_name(400 * DAY), age=400 * DAY)
    F.mk_gen(p, 30 * DAY)
    c = ctx()
    acts = G.plan(c)
    eq(names(acts), [gen_name(30 * DAY)])
    pub = os.lstat(p.bout)
    for a in acts:
        eq(a.parent, c.blender_gens)
        if (a.ident.dev, a.ident.ino) == (pub.st_dev, pub.st_ino) or a.path == c.blender_out:
            raise AssertionError("公開中の成果物が対象になった")
    # 公開中の成果物を指す偽の Action は recheck で拒否される
    fd = O.open_fixed_dir(p.bparent)
    try:
        fake = O.Action(op="delete", category=G.CATEGORY, parent=p.bparent, name="sample-house",
                        ident=O.ident_at(fd, "sample-house"), manifest=None, size=0, reason="偽")
        assert_reason(G.recheck(c, fake, fd), "公開中の成果物")
    finally:
        os.close(fd)


@case("5 世代の下限: 有効な世代が 5 未満なら何も返さない")
def _(p):
    for d in (100, 200, 300, 400):
        F.mk_gen(p, d * DAY)
    eq(names(G.plan(ctx())), [])
    F.mk_gen(p, 500 * DAY)
    eq(names(G.plan(ctx())), [])     # 有効 5 世代は全部保護
    d = F.mk_gen(p, 1 * DAY)
    os.remove(os.path.join(d, R.BLENDER_MARKER))   # 新しいが無効な世代は数えない
    eq(names(G.plan(ctx())), [])


@case("5 世代の下限: 下限の判定（_floor_ok）が不足時に拒否する")
def _(p):
    standard(p)
    F.mk_gen(p, 30 * DAY)
    c = ctx()
    fd, st = G._gens_fd(c)
    try:
        by_name, valid = G._evaluate(c)
        eq(len(valid), 6)
        if not G._floor_ok(c, fd, st, None, valid, {gen_name(30 * DAY)}):
            raise AssertionError("6 世代から 1 世代を除いても 5 世代残るはず")
        if G._floor_ok(c, fd, st, None, valid, {gen_name(30 * DAY), gen_name(1 * DAY)}):
            raise AssertionError("4 世代しか残らないのに通った")
    finally:
        os.close(fd)


@case("旧世代の置き場がない・シンボリックリンク → 何も返さない")
def _(p):
    eq(G.plan(ctx()), [])
    other = p.bparent + "/other"
    os.makedirs(other)
    for d in (1, 2, 3, 4, 5, 30):
        name = gen_name(d * DAY)
        F.write_generation(os.path.join(other, name), name, F.NOW - d * DAY)
    os.symlink(other, p.gens)
    eq(G.plan(ctx()), [])


@case("plan は読み取りだけで、結果は決定的")
def _(p):
    standard(p)
    for d in (50, 20, 100, 30):
        F.mk_gen(p, d * DAY)
    F.mk_published(p, age=200 * DAY)
    before = F.snapshot(ROOT)
    a1 = G.plan(ctx())
    a2 = G.plan(ctx())
    eq(F.snapshot(ROOT), before, "変更があった")
    eq(names(a1), sorted(gen_name(d * DAY) for d in (20, 30, 50, 100)))
    eq([(a.name, a.ident, a.manifest, a.extra) for a in a1], [(a.name, a.ident, a.manifest, a.extra) for a in a2])


# ----------------------------------------------------------------------------
# recheck
# ----------------------------------------------------------------------------
def one_candidate(p):
    standard(p)
    d = F.mk_gen(p, 30 * DAY)
    acts = G.plan(ctx())
    eq(names(acts), [gen_name(30 * DAY)])
    return d, acts[0]


@case("recheck: 変化がなければ None、何も変更しない")
def _(p):
    _d, a = one_candidate(p)
    before = F.snapshot(ROOT)
    eq(do_recheck(ctx(), a), None)
    eq(F.snapshot(ROOT), before, "変更があった")


def rc_case(title, mutate):
    def body(p):
        d, a = one_candidate(p)
        mutate(p, d)
        before = F.snapshot(ROOT)
        assert_reason(do_recheck(ctx(), a), title)
        eq(F.snapshot(ROOT), before, "recheck で変更があった")
    case("recheck: " + title + " → 理由")(body)


def replace_dir(p, d):
    tmp = d + ".tmp"
    shutil.copytree(d, tmp, symlinks=True)
    shutil.rmtree(d)
    os.rename(tmp, d)
    F.set_time(d, F.NOW - 30 * DAY)


def size_change(p, d):
    with open(os.path.join(d, "sample_house.blend"), "ab") as f:
        f.write(b"more")


def same_size_change(p, d):
    fp = os.path.join(d, "sample_house.fbx")
    st = os.stat(fp)
    with open(fp, "rb") as f:
        data = bytearray(f.read())
    data[0] ^= 0x01
    with open(fp, "r+b") as f:
        f.write(bytes(data))
    os.utime(fp, ns=(st.st_atime_ns, st.st_mtime_ns))   # mtime を戻し、中身の一覧（サイズ・mtime）では検出できないようにする


def marker_edit(p, d):
    mp = os.path.join(d, R.BLENDER_MARKER)
    st = os.stat(mp)
    with open(mp, "a") as f:
        f.write("note\tedited\n")
    os.utime(mp, ns=(st.st_atime_ns, st.st_mtime_ns))


def add_keep(p, d):
    open(os.path.join(d, R.KEEP_MARK), "w").close()


def to_symlink(p, d):
    os.rename(d, p.bparent + "/moved")
    os.symlink(p.bparent + "/moved", d)


def remove_newer(p, d):
    shutil.rmtree(os.path.join(p.gens, gen_name(1 * DAY)))


rc_case("同じ名前の別のディレクトリに入れ替わった", replace_dir)
rc_case("ファイルのサイズが変わった", size_change)
rc_case("同じサイズ・同じ mtime で内容が変わった（SHA256 で検出）", same_size_change)
rc_case("目印が編集された", marker_edit)
rc_case(".cc-muse-keep が追加された", add_keep)
rc_case("シンボリックリンクに置き換えられた", to_symlink)
rc_case("新しい世代が消え、最新 5 世代に入った", remove_newer)


@case("recheck: 同じサイズ・同じ mtime の変更は中身の一覧では検出されず、SHA256 で検出される")
def _(p):
    d, a = one_candidate(p)
    same_size_change(p, d)
    fd = O.open_fixed_dir(p.gens)
    try:
        dfd = O.open_dir_at(fd, a.name)
        try:
            m = O.manifest_at(dfd)
        finally:
            os.close(dfd)
    finally:
        os.close(fd)
    eq(m, a.manifest, "中身の一覧は一致するはず")
    r = do_recheck(ctx(), a)
    assert_reason(r)
    if "SHA256" not in r:
        raise AssertionError(f"SHA256 による検出ではない: {r}")


@case("recheck: parent_fd が旧世代の置き場ではない → 理由")
def _(p):
    _d, a = one_candidate(p)
    fd = O.open_fixed_dir(p.bparent)
    try:
        assert_reason(G.recheck(ctx(), a, fd))
    finally:
        os.close(fd)


def main():
    try:
        for fn in CASES:
            fn()
    finally:
        F.cleanup_root(ROOT)
    ok = sum(1 for r, _ in RESULTS if r)
    ng = len(RESULTS) - ok
    print(f"結果: {ok} 件成功、{ng} 件失敗")
    sys.exit(1 if ng else 0)


if __name__ == "__main__":
    main()
