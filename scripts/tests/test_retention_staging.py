#!/usr/bin/env python3
# retention_staging（Blender の残留 staging の回収の判定）の単体テスト（Claude Code の作業コンテナ専用。Muse では使わない）。
#   python3 -B scripts/tests/test_retention_staging.py
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import retention_fixtures as F  # noqa: E402

ROOT = F.setup_root()

import retention as R  # noqa: E402
import retention_ops as O  # noqa: E402
import retention_staging as S  # noqa: E402

NOW = F.NOW
HOUR = 3600
SUFFIX = F.rid_at(2 * HOUR, 4000)       # 公開を行った実行（入れ替えの後に止まった）
OLD = F.rid_at(10 * F.DAY, 3000)        # 以前に公開されていた世代
STG = ".sample-house.staging." + SUFFIX

passed, failed = 0, 0


def check(name, cond, detail=""):
    global passed, failed
    if cond:
        passed += 1
        print(f"  ok: {name}")
    else:
        failed += 1
        print(f"  NG: {name}" + (f"（{detail}）" if detail else ""))


def ctx():
    return O.make_ctx()


def base(stg_age=2 * HOUR, pub_age=HOUR, gens=True):
    """公開後に残った旧世代の典型（staging = OLD の世代、公開中 = SUFFIX の世代）"""
    p = F.reset(ROOT)
    F.mk_published(p, rid=SUFFIX, age=pub_age)
    F.mk_staging(p, SUFFIX, OLD, stg_age, complete=True)
    if gens:
        os.makedirs(p.gens)
    return p


def stg_path(p):
    return os.path.join(p.bparent, STG)


def planned_names(c=None):
    return [a.name for a in S.plan(c or ctx())]


def desc_map(c=None):
    return {os.path.basename(path): (cls, why) for path, cls, why in S.describe(c or ctx())}


def do_recheck(a, c=None):
    c = c or ctx()
    fd = O.open_fixed_dir(a.parent)
    try:
        return S.recheck(c, a, fd)
    finally:
        os.close(fd)


def not_planned(name, mutate, expect_cls=None):
    p = base()
    mutate(p)
    got = planned_names()
    check(name + ": 計画しない", got == [], repr(got))
    if expect_cls:
        d = desc_map()
        cls = d.get(STG, ("なし", ""))[0]
        check(name + f": describe は {expect_cls}", cls == expect_cls, repr(d.get(STG)))


def rewrite_marker(p, fn):
    """目印を書き換え、時刻を元に戻す（経過時間の条件に影響させない）"""
    d = stg_path(p)
    m = os.path.join(d, F.MARKER)
    with open(m) as f:
        text = f.read()
    with open(m, "w") as f:
        f.write(fn(text))
    F.set_time(d, NOW - 2 * HOUR)


def keep_age(p):
    F.set_time(stg_path(p), NOW - 2 * HOUR)


try:
    print("== 計画: 正しい識別と回収 ==")
    p = base()
    snap = F.snapshot(ROOT)
    acts = S.plan(ctx())
    check("1 件を計画する", len(acts) == 1, repr(acts))
    if acts:
        a = acts[0]
        check("op は adopt・分類は blender_staging", a.op == "adopt" and a.category == S.CATEGORY == "blender_staging")
        check("対象は staging", a.parent == p.bparent and a.name == STG)
        check("移動先は旧世代の置き場の <以前の run_id>", a.dest_parent == p.gens and a.dest_name == OLD, f"{a.dest_parent} {a.dest_name}")
        check("ident はディレクトリ", a.ident.ftype == "dir")
        check("manifest は 4 項目", a.manifest is not None and len(a.manifest) == 4)
        check("size は 3 ファイル + 目印の合計", a.size == sum(os.path.getsize(os.path.join(stg_path(p), n)) for n in os.listdir(stg_path(p))))
        check("extra に目印・公開中の値", a.extra.get("marker_run_id") == OLD and a.extra.get("published_run_id") == SUFFIX
              and a.extra.get("suffix") == SUFFIX and "marker_text" in a.extra)
        check("理由は日本語", "以前の世代" in a.reason)
    check("計画は読み取りだけ", F.snapshot(ROOT) == snap)
    acts2 = S.plan(ctx())
    check("計画は決定的", [(x.name, x.dest_name, x.manifest, x.extra) for x in acts] ==
          [(x.name, x.dest_name, x.manifest, x.extra) for x in acts2])
    check("describe は adopt_candidate", desc_map().get(STG, ("",))[0] == "adopt_candidate")
    check("describe も読み取りだけ", F.snapshot(ROOT) == snap)

    print("== 計画: 複数の staging の順序 ==")
    p = base()
    suffix2 = F.rid_at(3 * HOUR, 4100)
    old2 = F.rid_at(11 * F.DAY, 3100)
    F.mk_staging(p, suffix2, old2, 2 * HOUR, complete=True)
    # 公開中は SUFFIX なので suffix2 は入れ替えの完了を確認できない（計画しない）
    check("公開中の run_id と一致する staging だけ", planned_names() == [STG], repr(planned_names()))
    d = desc_map()
    check("他方は unidentified", d.get(".sample-house.staging." + suffix2, ("",))[0] == "unidentified", repr(d))

    print("== 計画しないもの ==")
    p = F.reset(ROOT)
    F.mk_published(p, rid=F.rid_at(5 * HOUR, 3000), age=5 * HOUR)
    F.mk_staging(p, SUFFIX, SUFFIX, 2 * HOUR, complete=False)
    os.makedirs(p.gens)
    check("未公開成果物（目印の run_id = 名前）: 計画しない", planned_names() == [])
    check("未公開成果物: describe は unpublished", desc_map().get(STG, ("",))[0] == "unpublished", repr(desc_map()))

    p = F.reset(ROOT)
    F.mk_published(p, rid=F.rid_at(5 * HOUR, 3000), age=5 * HOUR)
    F.mk_staging(p, SUFFIX, SUFFIX, 2 * HOUR, complete=True)
    os.makedirs(p.gens)
    check("未公開成果物（完全な目印）: 計画しない", planned_names() == [])
    check("未公開成果物（完全な目印）: unpublished", desc_map().get(STG, ("",))[0] == "unpublished")

    not_planned("目印が不完全（SHA256 なし）",
                lambda p: rewrite_marker(p, lambda t: "".join(ln for ln in t.splitlines(True) if not ln.startswith("sha256."))),
                "incomplete")
    not_planned("目印の created_at なし",
                lambda p: rewrite_marker(p, lambda t: "".join(ln for ln in t.splitlines(True) if not ln.startswith("created_at"))),
                "incomplete")
    not_planned("目印のキーが重複", lambda p: rewrite_marker(p, lambda t: t + f"run_id\t{OLD}\n"), "unidentified")
    not_planned("目印に形式が不正な行", lambda p: rewrite_marker(p, lambda t: t + "garbage\n"), "unidentified")
    not_planned("目印の format_version が 2", lambda p: rewrite_marker(p, lambda t: t.replace("format_version\t1", "format_version\t2")),
                "incomplete")
    not_planned("目印の run_id が不正", lambda p: rewrite_marker(p, lambda t: t.replace(OLD, "bad")), "incomplete")

    def sha_mismatch(p):
        with open(os.path.join(stg_path(p), "sample_house.fbx"), "w") as f:
            f.write("changed\n")
        keep_age(p)
    not_planned("SHA256 の不一致", sha_mismatch, "incomplete")

    def extra_file(p):
        F.mk_file(os.path.join(stg_path(p), "extra.txt"), age=2 * HOUR)
        keep_age(p)
    not_planned("想定外のファイル", extra_file, "unidentified")

    def missing_file(p):
        os.unlink(os.path.join(stg_path(p), "sample_house.png"))
        keep_age(p)
    not_planned("ファイルが足りない", missing_file, "incomplete")

    def inner_symlink(p):
        f = os.path.join(stg_path(p), "sample_house.png")
        os.unlink(f)
        os.symlink("/etc/passwd", f)
        keep_age(p)
    not_planned("中にシンボリックリンク", inner_symlink, "unidentified")

    def inner_dir(p):
        f = os.path.join(stg_path(p), "sample_house.png")
        os.unlink(f)
        os.mkdir(f)
        keep_age(p)
    not_planned("中にディレクトリ", inner_dir, "unidentified")

    def hardlink(p):
        os.link(os.path.join(stg_path(p), "sample_house.png"), os.path.join(p.bparent, "hl"))
    not_planned("ハードリンクがある", hardlink, "unidentified")

    def staging_symlink(p):
        real = os.path.join(p.bparent, "real-staging")
        os.rename(stg_path(p), real)
        os.symlink(real, stg_path(p))
    not_planned("staging がシンボリックリンク", staging_symlink, "unidentified")

    def staging_file(p):
        import shutil
        shutil.rmtree(stg_path(p))
        F.mk_file(stg_path(p), age=2 * HOUR)
    not_planned("staging が通常のファイル", staging_file, "unidentified")

    def owner_dir(p):
        os.lchown(stg_path(p), 12345, -1)
        keep_age(p)
    not_planned("staging の所有者が異なる", owner_dir, "unidentified")

    def owner_file(p):
        os.lchown(os.path.join(stg_path(p), "sample_house.fbx"), 12345, -1)
        keep_age(p)
    not_planned("中のファイルの所有者が異なる", owner_file, "unidentified")

    def keep(p):
        F.mk_file(os.path.join(stg_path(p), R.KEEP_MARK), age=2 * HOUR)
        keep_age(p)
    not_planned(".cc-muse-keep がある", keep, "unidentified")

    def pub_other(p):
        F.write_generation(p.bout, F.rid_at(HOUR, 5000), NOW - HOUR)
    not_planned("公開中の run_id が名前と異なる", pub_other, "unidentified")

    def pub_incomplete(p):
        F.write_generation(p.bout, SUFFIX, NOW - HOUR, complete=False)
    not_planned("公開中の目印が不完全", pub_incomplete, "unidentified")

    def pub_missing(p):
        import shutil
        shutil.rmtree(p.bout)
    not_planned("公開中の出力先がない", pub_missing, "unidentified")

    def pub_symlink(p):
        real = os.path.join(p.bparent, "real-pub")
        os.rename(p.bout, real)
        os.symlink(real, p.bout)
    not_planned("公開中の出力先がシンボリックリンク", pub_symlink, "unidentified")

    def pub_owner(p):
        os.lchown(p.bout, 12345, -1)
    not_planned("公開中の出力先の所有者が異なる", pub_owner, "unidentified")

    def pub_older(p):
        # 公開中の created_at を staging より古くする
        F.write_generation(p.bout, SUFFIX, NOW - 3 * HOUR)
    not_planned("staging の created_at が公開中より新しい", pub_older, "unidentified")

    def pub_same_created(p):
        F.write_generation(p.bout, SUFFIX, NOW - 2 * HOUR)
    not_planned("staging の created_at が公開中と同じ", pub_same_created, "unidentified")

    def dest_dir(p):
        os.makedirs(os.path.join(p.gens, OLD))
    not_planned("移動先にディレクトリ", dest_dir, "unidentified")

    def dest_file(p):
        F.mk_file(os.path.join(p.gens, OLD))
    not_planned("移動先にファイル", dest_file, "unidentified")

    def dest_symlink(p):
        os.symlink("/nonexistent", os.path.join(p.gens, OLD))
    not_planned("移動先にシンボリックリンク（壊れたもの）", dest_symlink, "unidentified")

    def gens_missing(p):
        os.rmdir(p.gens)
    not_planned("旧世代の置き場がない", gens_missing, "unidentified")

    def gens_symlink(p):
        os.rmdir(p.gens)
        real = os.path.join(p.bparent, "real-gens")
        os.makedirs(real)
        os.symlink(real, p.gens)
    not_planned("旧世代の置き場がシンボリックリンク", gens_symlink, "unidentified")

    def gens_owner(p):
        os.lchown(p.gens, 12345, -1)
    not_planned("旧世代の置き場の所有者が異なる", gens_owner, "unidentified")

    def young(p):
        F.set_time(stg_path(p), NOW - 30 * 60)
    not_planned("最終更新から 1 時間未満", young, "unidentified")

    def young_entry(p):
        os.utime(os.path.join(stg_path(p), "sample_house.blend"), (NOW - 60, NOW - 60))
    not_planned("中のファイルの更新から 1 時間未満", young_entry, "unidentified")

    def future(p):
        F.set_time(stg_path(p), NOW + 10 * F.DAY)
    not_planned("更新日時が未来", future, "unidentified")

    p = base()
    F.write_run_state(p, SUFFIX)
    check("状態ファイルがある: 計画は空", S.plan(ctx()) == [])
    check("状態ファイルがある: describe は adopt_candidate にしない",
          desc_map().get(STG, ("",))[0] == "unidentified", repr(desc_map()))

    p = base()
    os.rename(stg_path(p), os.path.join(p.bparent, ".sample-house.staging.bad_name"))
    check("名前が実行 ID の形式ではない: 対象外", planned_names() == [] and desc_map() == {}, repr(desc_map()))

    p = F.reset(ROOT)
    check("出力先の親だけ: 計画・describe とも空", S.plan(ctx()) == [] and S.describe(ctx()) == [])

    print("== 再確認 ==")

    def planned():
        acts = S.plan(ctx())
        assert len(acts) == 1, acts
        return acts[0]

    p = base()
    a = planned()
    snap = F.snapshot(ROOT)
    check("通常は None", do_recheck(a) is None, repr(do_recheck(a)))
    check("再確認は読み取りだけ", F.snapshot(ROOT) == snap)

    def recheck_case(name, mutate):
        p = base()
        a = planned()
        mutate(p)
        snap = F.snapshot(ROOT)
        r = do_recheck(a)
        check(name + ": 理由を返す", isinstance(r, str) and r != "", repr(r))
        check(name + ": 変更しない", F.snapshot(ROOT) == snap)

    def replaced(p):
        d = stg_path(p)
        os.rename(d, os.path.join(p.bparent, "moved-away"))
        F.mk_staging(p, SUFFIX, OLD, 2 * HOUR, complete=True)
    recheck_case("staging が置き換えられた", replaced)

    def removed(p):
        import shutil
        shutil.rmtree(stg_path(p))
    recheck_case("staging がなくなった", removed)

    def same_size_change(p):
        f = os.path.join(stg_path(p), "sample_house.fbx")
        st = os.stat(f)
        with open(f, "r+b") as fh:
            b = fh.read()
            fh.seek(0)
            fh.write(bytes([b[0] ^ 1]) + b[1:])
        os.utime(f, ns=(st.st_atime_ns, st.st_mtime_ns))
        dst = os.stat(stg_path(p))
        os.utime(stg_path(p), ns=(dst.st_atime_ns, dst.st_mtime_ns))
    p = base()
    a = planned()
    same_size_change(p)
    fd = O.open_dir_at(O.open_fixed_dir(p.bparent), STG)
    try:
        same_manifest = O.manifest_at(fd) == a.manifest
    finally:
        os.close(fd)
    check("同じサイズの変更（mtime 復元）: manifest は同じ（SHA256 で検出する前提の確認）", same_manifest)
    r = do_recheck(a)
    check("同じサイズの変更: SHA256 の不一致を理由に返す", isinstance(r, str) and "SHA256" in r, repr(r))

    def marker_edited(p):
        m = os.path.join(stg_path(p), F.MARKER)
        st = os.stat(m)
        with open(m) as f:
            t = f.read()
        with open(m, "w") as f:
            f.write(t.replace("created_at\t", "created_at\t").replace("+0000", "+0100"))
        os.utime(m, ns=(st.st_atime_ns, st.st_mtime_ns))
    recheck_case("目印が書き換えられた", marker_edited)

    def pub_changed(p):
        F.write_generation(p.bout, F.rid_at(30 * 60, 6000), NOW - 30 * 60)
    recheck_case("公開中の出力先が別の実行に変わった", pub_changed)

    def dest_created(p):
        os.makedirs(os.path.join(p.gens, OLD))
    recheck_case("計画の後に移動先ができた", dest_created)

    def state_appeared(p):
        F.write_run_state(p, F.rid_at(0, 7000))
    recheck_case("計画の後に状態ファイルができた", state_appeared)

    def keep_added(p):
        F.mk_file(os.path.join(stg_path(p), R.KEEP_MARK), age=2 * HOUR)
    recheck_case("計画の後に .cc-muse-keep ができた", keep_added)

    def gens_removed(p):
        os.rmdir(p.gens)
    recheck_case("計画の後に旧世代の置き場がなくなった", gens_removed)

    p = base()
    a = planned()
    a.dest_name = "other"
    check("移動先の名前が改変された Action: 理由を返す", isinstance(do_recheck(a), str))
    p = base()
    a = planned()
    a.extra["marker_text"] = "x"
    check("計画時の目印と異なる Action: 理由を返す", isinstance(do_recheck(a), str))
finally:
    F.cleanup_root(ROOT)

print(f"結果: {passed} 件成功、{failed} 件失敗")
sys.exit(1 if failed else 0)
