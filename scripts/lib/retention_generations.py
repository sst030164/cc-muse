# 保持管理の apply（STEP 10-3e-3）: Blender の旧世代（.sample-house.generations/<名前>）の自動削除の判定。
#
# 契約は retention_ops の先頭の説明のとおり（plan / recheck）。このモジュールは読み取りだけを行い、何も変更しない。
#
# 判定の規則は retention.evaluate_generations() をそのまま使い（最新 5 世代・直前 2 世代・14 日未満・legacy-*・
# 目印の欠落・不完全・run_id の不一致・SHA256 の不一致・想定外の構成・シンボリックリンク・所有者・別のファイルシステムは保護）、
# その "candidate" だけを対象にする。さらに fd 基準で独立に次を確認し、1 つでも満たさなければ対象にしない（保護側）:
#   - 実在のディレクトリ（シンボリックリンクではない）・所有者が実行ユーザー・旧世代の置き場と同じファイルシステム
#   - 中身がちょうど 3 ファイルと目印（すべて通常のファイル。サブディレクトリ・.cc-muse-keep などがない）
#   - 目印: format_version 1・run_id が名前（末尾の .N を除く）と一致・created_at が正しい形式・3 ファイルの SHA256 が一致
#   - legacy-* ではない。公開中の成果物（sample-house）と同じ実体ではない
# また、候補をすべて除いた後に有効な管理世代が 5 世代未満になる場合は何も返さない（フェイルセーフ）。
import os
import stat

import retention as R
import retention_ops as O

CATEGORY = "blender_generation"
EXPECTED = tuple(sorted(list(R.BLENDER_FILES) + [R.BLENDER_MARKER]))
# evaluate_generations() で、有効な管理世代（順位の対象）にだけ付く理由。これ以外の理由があれば有効な世代ではない
RANK_CODES = {"recent_generation", "newest", "retention", "future", "expired"}


# ----------------------------------------------------------------------------
# 内部
# ----------------------------------------------------------------------------
def _parse_marker(data):
    """目印の内容を解析する（retention.read_marker と同じ規則）。不正なら Unsafe"""
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        raise O.Unsafe("目印が UTF-8 ではありません")
    kv = {}
    for line in text.split("\n"):
        if not line:
            continue
        if "\t" not in line:
            raise O.Unsafe("目印に形式が不正な行があります")
        k, v = line.split("\t", 1)
        if k in kv:
            raise O.Unsafe(f"目印でキーが重複しています（{k}）")
        kv[k] = v
    return kv


def _is_valid_item(it):
    return it.category == CATEGORY and all(c in RANK_CODES for c in it.codes)


def _check_ctx(ctx):
    # 固定のパスは retention と同じでなければならない（evaluate_generations は retention の固定のパスを調べるため）
    if ctx.blender_gens != R.BLENDER_GENS or ctx.blender_out != R.BLENDER_OUT:
        raise O.Unsafe("Ctx の固定のパスが retention と一致しません")
    if os.path.dirname(ctx.blender_gens) == ctx.blender_out or ctx.blender_gens == ctx.blender_out:
        raise O.Unsafe("旧世代の置き場が公開中の成果物と重なっています")


def _gens_fd(ctx):
    """旧世代の置き場を開き、(fd, stat) を返す。実在のディレクトリ・所有者が実行ユーザーでなければ Unsafe"""
    fd = O.open_fixed_dir(ctx.blender_gens)
    try:
        st = os.fstat(fd)
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != ctx.euid:
            raise O.Unsafe("旧世代の置き場が通常のディレクトリではないか、所有者が実行ユーザーではありません")
        return fd, st
    except BaseException:
        os.close(fd)
        raise


def _published_key(ctx):
    """公開中の成果物（sample-house）の (dev, inode)。存在しなければ None。読めなければ Unsafe"""
    parent, name = os.path.split(ctx.blender_out)
    try:
        pfd = O.open_fixed_dir(parent)
    except FileNotFoundError:
        return None
    try:
        st = O.lstat_at(pfd, name)
        return None if st is None else (st.st_dev, st.st_ino)
    finally:
        os.close(pfd)


def _verify_gen(ctx, gens_fd, gens_st, name, published):
    """1 つの世代を fd 基準で独立に確認する。問題があれば Unsafe（理由は日本語）。
    戻り値: (ident, manifest, marker の内容, SHA256 の dict, サイズ)"""
    O.check_name(name)
    if name.startswith("legacy-"):
        raise O.Unsafe("legacy 世代です（常に保護）")
    m = R.GEN_NAME_RE.match(name)
    if not m:
        raise O.Unsafe("名前が想定の形式ではありません")
    base_rid = m.group(1)
    st = O.lstat_at(gens_fd, name)
    if st is None:
        raise O.Unsafe("ありません")
    ident = O.ident_of(st)
    if ident.ftype != "dir":
        raise O.Unsafe("実在のディレクトリではありません（シンボリックリンクなど）")
    if st.st_uid != ctx.euid:
        raise O.Unsafe(f"所有者が実行ユーザーではありません（UID {st.st_uid}）")
    if st.st_dev != gens_st.st_dev:
        raise O.Unsafe("旧世代の置き場と別のファイルシステムです")
    if published is not None and (st.st_dev, st.st_ino) == published:
        raise O.Unsafe("公開中の成果物と同じ実体です")
    dfd = O.open_dir_at(gens_fd, name)
    try:
        dst = os.fstat(dfd)
        if (dst.st_dev, dst.st_ino) != (st.st_dev, st.st_ino):
            raise O.Unsafe("確認の途中で入れ替わりました")
        manifest = O.manifest_at(dfd, max_depth=1, max_entries=16)
        names = tuple(e[0] for e in manifest)
        if names != EXPECTED:
            raise O.Unsafe("中身が 3 ファイルと目印ちょうどではありません: " + ", ".join(names))
        if any(e[1] != "file" for e in manifest):
            raise O.Unsafe("通常のファイルではない項目があります")
        probs = O.manifest_problems(manifest, gens_st.st_dev, ctx.euid)
        if probs:
            raise O.Unsafe("; ".join(probs))
        if O.lstat_at(dfd, R.KEEP_MARK) is not None:
            raise O.Unsafe(f"{R.KEEP_MARK} があります")
        kv = _parse_marker(O.read_small_at(dfd, R.BLENDER_MARKER, R.MARKER_MAX_BYTES))
        if kv.get("format_version") != "1":
            raise O.Unsafe("目印の format_version が 1 ではありません")
        if kv.get("run_id") != base_rid:
            raise O.Unsafe(f"目印の run_id（{kv.get('run_id', 'なし')}）が名前と一致しません")
        if R.iso_epoch(kv.get("created_at", "")) is None:
            raise O.Unsafe("目印の created_at がないか、形式が不正です")
        hashes = {}
        for f in R.BLENDER_FILES:
            want = kv.get("sha256." + f, "")
            if not R.HEX64_RE.match(want):
                raise O.Unsafe(f"目印に {f} の SHA256 がありません")
            got = O.sha256_at(dfd, f)
            if got != want:
                raise O.Unsafe(f"{f} の SHA256 が目印と一致しません")
            hashes[f] = got
        # 読み取りの間に中身が変わっていないこと
        if O.manifest_at(dfd, max_depth=1, max_entries=16) != manifest:
            raise O.Unsafe("確認の途中で中身が変わりました")
        return ident, manifest, kv, hashes, O.manifest_size(manifest)
    finally:
        os.close(dfd)


def _floor_ok(ctx, gens_fd, gens_st, published, valid_names, excluded):
    """excluded を除いた有効な管理世代が GEN_KEEP_NEWEST 以上あり、それらが独立の確認にも通ること"""
    remain = [n for n in valid_names if n not in excluded]
    if len(remain) < R.GEN_KEEP_NEWEST:
        return False
    ok = 0
    for n in remain:
        try:
            _verify_gen(ctx, gens_fd, gens_st, n, published)
            ok += 1
        except (O.Unsafe, OSError, ValueError):
            pass
    return ok >= R.GEN_KEEP_NEWEST


def _evaluate(ctx):
    """evaluate_generations() の結果を (名前 → Item, 有効な管理世代の名前の一覧) にする。置き場の直下のものだけ"""
    items, _notes = R.evaluate_generations()
    by_name, valid = {}, []
    for it in items:
        if it.category != CATEGORY or os.path.dirname(it.path) != ctx.blender_gens:
            continue
        name = os.path.basename(it.path)
        by_name[name] = it
        if _is_valid_item(it):
            valid.append(name)
    return by_name, sorted(valid)


# ----------------------------------------------------------------------------
# 公開する API
# ----------------------------------------------------------------------------
def plan(ctx):
    try:
        _check_ctx(ctx)
        by_name, valid = _evaluate(ctx)
        cands = sorted(n for n, it in by_name.items() if it.decision == "candidate")
        if not cands:
            return []
        published = _published_key(ctx)
        gens_fd, gens_st = _gens_fd(ctx)
    except (OSError, O.Unsafe, ValueError):
        return []
    try:
        actions = []
        for name in cands:
            it = by_name[name]
            try:
                ident, manifest, kv, hashes, size = _verify_gen(ctx, gens_fd, gens_st, name, published)
            except (O.Unsafe, OSError, ValueError):
                continue
            if not _is_valid_item(it):
                continue
            actions.append(O.Action(
                op="delete", category=CATEGORY, parent=ctx.blender_gens, name=name, ident=ident,
                manifest=manifest, size=size,
                reason="Blender の旧世代: " + " / ".join(it.reasons),
                extra={"marker": dict(kv), "sha256": dict(hashes)},
            ))
        # 公開中の成果物は決して対象にしない
        for a in actions:
            if a.parent != ctx.blender_gens or a.path == ctx.blender_out:
                return []
            if published is not None and (a.ident.dev, a.ident.ino) == published:
                return []
        # 5 世代の下限: 候補（R の候補すべて）を除いた後に有効な管理世代が 5 世代未満なら何もしない
        if not _floor_ok(ctx, gens_fd, gens_st, published, valid, set(cands)):
            return []
        return sorted(actions, key=lambda a: a.name)
    except (OSError, O.Unsafe, ValueError):
        return []
    finally:
        os.close(gens_fd)


def recheck(ctx, action, parent_fd):
    try:
        _check_ctx(ctx)
        name = action.name
        O.check_name(name)
        if action.op != "delete" or action.category != CATEGORY:
            return "操作または分類が想定と異なります"
        # 5. 公開中の成果物ではないこと（親が旧世代の置き場であること）
        if action.parent != ctx.blender_gens or action.path == ctx.blender_out:
            return "旧世代の置き場の直下ではありません（公開中の成果物は対象外）"
        gens_fd, gens_st = _gens_fd(ctx)
        try:
            pst = os.fstat(parent_fd)
            if (pst.st_dev, pst.st_ino) != (gens_st.st_dev, gens_st.st_ino):
                return "parent_fd が旧世代の置き場ではありません"
        finally:
            os.close(gens_fd)
        published = _published_key(ctx)
        # 1. 同一性
        cur = O.ident_at(parent_fd, name)
        if not O.same_object(cur, action.ident):
            return "計画の時点と別のもの（またはなくなった）です"
        if published is not None and (cur.dev, cur.ino) == published:
            return "公開中の成果物と同じ実体です"
        # 2. 判定のやり直し
        by_name, valid = _evaluate(ctx)
        it = by_name.get(name)
        if it is None or it.decision != "candidate" or not _is_valid_item(it):
            why = " / ".join(it.reasons) if it is not None else "見つかりません"
            return f"削除の候補ではなくなりました（{why}）"
        # 3. fd 基準の独立の確認（中身の一覧・目印・SHA256・.cc-muse-keep）
        try:
            ident, manifest, kv, hashes, _size = _verify_gen(ctx, parent_fd, pst, name, published)
        except O.Unsafe as e:
            return f"独立の確認に通りません（{e}）"
        if not O.same_object(ident, action.ident):
            return "確認の途中で入れ替わりました"
        if manifest != action.manifest:
            return "中身の一覧が計画の時点と一致しません"
        if kv != action.extra.get("marker"):
            return "目印の内容が計画の時点と一致しません"
        if hashes != action.extra.get("sha256"):
            return "SHA256 が計画の時点と一致しません"
        # 4. 5 世代の下限（この世代を除いても有効な管理世代が 5 世代以上あること）
        if not _floor_ok(ctx, parent_fd, pst, published, valid, {name}):
            return f"削除すると有効な管理世代が {R.GEN_KEEP_NEWEST} 世代未満になります"
        return None
    except (OSError, O.Unsafe, ValueError) as e:
        return f"再確認できません（{e}）"
