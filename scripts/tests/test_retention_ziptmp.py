# retention_ziptmp（残留した一時 ZIP の自動削除の判定）の単体テスト（Claude Code の作業コンテナ専用。Muse では使わない）。
# 実行: python3 -B scripts/tests/test_retention_ziptmp.py
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import retention_fixtures as F  # noqa: E402

ROOT = F.setup_root()

import retention as R  # noqa: E402
import retention_ops as O  # noqa: E402
import retention_ziptmp as Z  # noqa: E402

NOW, DAY = F.NOW, F.DAY
ZB = "sample-house-webgl.zip"
RID = F.rid_at(10 * DAY, 4000)
OLD = 30 * DAY
passed = failed = 0


def check(cond, label):
    global passed, failed
    if cond:
        passed += 1
        print(f"  ok: {label}")
    else:
        failed += 1
        print(f"  NG: {label}")


def ctx():
    return O.make_ctx()


def names(actions):
    return [a.name for a in actions]


def setup(published=True):
    p = F.reset(ROOT)
    if published:
        F.mk_published(p)
        os.utime(p.zip, (NOW - OLD, NOW - OLD))
        os.utime(p.zip_prev, (NOW - OLD, NOW - OLD))
    return p


def tmp(p, name, age=OLD, data="tmpzip\n"):
    return F.mk_file(os.path.join(p.unity, name), data, age)


def do_recheck(action):
    fd = O.open_fixed_dir(action.parent)
    try:
        return Z.recheck(ctx(), action, fd)
    finally:
        os.close(fd)


def real_ctime_ok(path, limit):
    return os.lstat(path).st_ctime <= limit


T_LEG = f".{ZB}.tmp"
T_RID = f".{ZB}.tmp.{RID}"
T_PRV = f".{ZB}.previous.tmp.{RID}"


def test_patterns():
    print("[名前のパターン]")
    p = setup()
    for n in (T_LEG, T_RID, T_PRV):
        tmp(p, n)
    for n in (f".{ZB}.tmpx", f".{ZB}.tmp.abc", f".{ZB}.previous.tmp.abc", f".{ZB}.tmp.{RID}.x", "other.tmp"):
        tmp(p, n)
    acts = Z.plan(ctx())
    check(names(acts) == sorted([T_LEG, T_RID, T_PRV]), f"3 つのパターンだけが計画される: {names(acts)}")
    cats = {a.name: a.category for a in acts}
    check(cats.get(T_LEG) == "zip_tmp" and cats.get(T_RID) == "zip_tmp" and cats.get(T_PRV) == "zip_previous_tmp",
          "分類が正しい")
    check(all(a.op == "delete" and a.parent == p.unity and a.manifest is None and a.size == 7 for a in acts),
          "Action の op・parent・manifest・size")
    check(all(a.reason for a in acts), "理由がある")
    check(ZB not in names(acts) and f".{ZB}.previous" not in names(acts), "公開中の ZIP・バックアップは計画されない")


def test_published_never():
    print("[公開中の ZIP・バックアップ]")
    p = setup()
    os.utime(p.zip, (NOW - 400 * DAY,) * 2)
    os.utime(p.zip_prev, (NOW - 400 * DAY,) * 2)
    check(Z.plan(ctx()) == [], "古くても公開中の ZIP・.previous は計画されない")


def test_hardlinks():
    print("[ハードリンク]")
    p = setup()
    os.link(p.zip, os.path.join(p.unity, T_RID))
    os.link(p.zip_prev, os.path.join(p.unity, T_PRV))
    check(Z.plan(ctx()) == [], "公開中の ZIP・.previous のハードリンクは計画されない")
    # 公開中のファイルがなくても nlink 2 なら計画しない
    p = setup(published=False)
    tmp(p, T_RID)
    os.link(os.path.join(p.unity, T_RID), os.path.join(p.unity, "elsewhere"))
    check(Z.plan(ctx()) == [], "nlink 2 の一時 ZIP は計画されない")


def test_types():
    print("[種類・所有者]")
    p = setup()
    target = tmp(p, "target.bin")
    os.symlink(target, os.path.join(p.unity, T_RID))
    os.mkdir(os.path.join(p.unity, T_LEG))
    os.mkfifo(os.path.join(p.unity, T_PRV))
    for n in (T_LEG, T_PRV):
        os.utime(os.path.join(p.unity, n), (NOW - OLD,) * 2)
    before = F.snapshot(ROOT)
    check(Z.plan(ctx()) == [], "シンボリックリンク・ディレクトリ・FIFO は計画されない")
    check(F.snapshot(ROOT) == before and os.path.isfile(target), "リンク先を含めて変更されない")
    p = setup()
    f = tmp(p, T_RID)
    os.chown(f, 12345, 12345)
    os.utime(f, (NOW - OLD,) * 2)
    check(Z.plan(ctx()) == [], "所有者が実行ユーザーでなければ計画されない")


def test_age():
    print("[経過日数]")
    p = setup()
    f = tmp(p, T_RID, age=7 * DAY - 1)
    check(Z.plan(ctx()) == [], "7 日に 1 秒足りなければ計画されない")
    os.utime(f, (NOW - 7 * DAY,) * 2)
    if real_ctime_ok(f, NOW - 7 * DAY):
        check(names(Z.plan(ctx())) == [T_RID], "ちょうど 7 日なら計画される")
    else:
        print("  skip: 実際の ctime が NOW - 7 日より新しいため、ちょうど 7 日の確認を省略")
    p = setup()
    tmp(p, T_RID, age=-1 * DAY)
    check(Z.plan(ctx()) == [], "未来の mtime は計画されない")
    # mtime を非常に古くしても、経過日数は max(mtime, ctime) で測る（ctime は実時刻で設定できないため、理由の日数で確認）
    p = setup()
    f = tmp(p, T_RID, age=1000 * DAY)
    acts = Z.plan(ctx())
    exp = (NOW - os.lstat(f).st_ctime) / DAY
    check(len(acts) == 1 and f"{exp:.1f} 日" in acts[0].reason,
          f"経過日数は ctime 基準（{exp:.1f} 日。mtime の 1000 日ではない）: {acts[0].reason if acts else '-'}")


def test_state_and_misc():
    print("[状態ファイル・読み取り専用・決定的]")
    p = setup()
    tmp(p, T_RID)
    F.write_run_state(p, RID)
    check(Z.plan(ctx()) == [], "pipeline-current.state があれば何も計画しない")
    os.unlink(p.run_state)
    os.symlink("/nonexistent", p.run_state)
    check(Z.plan(ctx()) == [], "状態ファイルが壊れたシンボリックリンクでも何も計画しない")
    p = setup()
    for n in (T_PRV, T_RID, T_LEG):
        tmp(p, n)
    before = F.snapshot(ROOT)
    a1 = Z.plan(ctx())
    a2 = Z.plan(ctx())
    check(F.snapshot(ROOT) == before, "plan は何も変更しない")
    check(a1 == a2 and names(a1) == sorted(names(a1)), "結果が決定的（名前の順）")
    p = F.reset(ROOT)
    import shutil
    shutil.rmtree(p.unity)
    check(Z.plan(ctx()) == [], "ZIP のディレクトリがなければ空")
    os.symlink(p.bparent, p.unity)
    check(Z.plan(ctx()) == [], "ZIP のディレクトリがシンボリックリンクなら空")


def test_recheck():
    print("[recheck]")

    def fresh():
        p = setup()
        f = tmp(p, T_RID)
        acts = Z.plan(ctx())
        assert names(acts) == [T_RID]
        return p, f, acts[0]

    p, f, a = fresh()
    before = F.snapshot(ROOT)
    check(do_recheck(a) is None, "変更がなければ None")
    check(F.snapshot(ROOT) == before, "recheck は何も変更しない")

    p, f, a = fresh()
    other = tmp(p, "other.new")     # 先に作って inode の再利用を避ける
    os.rename(other, f)
    r = do_recheck(a)
    check(r is not None and "別のファイル" in r, f"同じ名前の別のファイルに置き換え → {r}")

    p, f, a = fresh()
    with open(f, "a") as fh:
        fh.write("more\n")
    os.utime(f, (NOW - OLD,) * 2)
    r = do_recheck(a)
    check(r is not None, f"内容・サイズの変更 → {r}")

    p, f, a = fresh()
    os.utime(f, (NOW - OLD - 1,) * 2)
    r = do_recheck(a)
    check(r is not None, f"mtime の変更 → {r}")

    p, f, a = fresh()
    os.link(f, os.path.join(p.unity, "extra-link"))
    r = do_recheck(a)
    check(r is not None, f"ハードリンクの追加 → {r}")

    p, f, a = fresh()
    os.rename(f, os.path.join(p.unity, "moved"))
    os.symlink(os.path.join(p.unity, "moved"), f)
    r = do_recheck(a)
    check(r is not None and os.path.isfile(os.path.join(p.unity, "moved")), f"シンボリックリンクに置き換え → {r}")

    p, f, a = fresh()
    F.write_run_state(p, RID)
    r = do_recheck(a)
    check(r is not None, f"状態ファイルの出現 → {r}")

    p, f, a = fresh()
    os.unlink(f)
    r = do_recheck(a)
    check(r is not None, f"対象の消失 → {r}")

    p, f, a = fresh()
    os.unlink(p.zip)
    os.link(f, p.zip)
    r = do_recheck(a)
    check(r is not None, f"公開中の ZIP として公開された（ハードリンク） → {r}")

    p, f, a = fresh()
    a.name = f".{ZB}.previous"
    r = do_recheck(a)
    check(r is not None, f"名前が対象外 → {r}")


def main():
    try:
        for t in (test_patterns, test_published_never, test_hardlinks, test_types, test_age,
                  test_state_and_misc, test_recheck):
            try:
                t()
            except Exception as e:  # noqa: BLE001
                global failed
                failed += 1
                print(f"  NG: {t.__name__} で例外: {e!r}")
    finally:
        F.cleanup_root(ROOT)
    print(f"結果: {passed} 件成功、{failed} 件失敗")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
