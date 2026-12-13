# 保持管理の apply（STEP 10-3e-3）の担当モジュール: Blender の残留 staging（.sample-house.staging.<RUN_ID>）の回収の判定。
#
# 対象は「公開後に残った旧世代」だけとする。run_pipeline.sh の公開処理は、staging（目印の run_id = 今回の実行 ID）と
# 公開中の sample-house を renameat2(RENAME_EXCHANGE) で入れ替え、その後に staging のパスに残った以前の世代を
# .sample-house.generations/<以前の run_id> へ移す。入れ替えの後・移動の前に止まった場合、staging には以前の世代が残る。
# これを、公開処理が行うはずだった移動と同じ移動先（.sample-house.generations/<目印の run_id>）へ回収する。
#
# 次のものは回収しない（判定だけで、計画に入れない）:
#   - 未公開成果物（目印の run_id = 名前の実行 ID。入れ替えの前に止まった新しい成果物）
#   - 目印・内容が不完全なもの、SHA256 が一致しないもの、想定外の構成のもの
#   - 公開中の sample-house が、名前の実行 ID の入れ替えの完了を示していないもの
#   - 移動先に何かがあるもの（上書き・.N の付け替えをしない）
#   - 実行中（状態ファイルがある）・作成・変更から 1 時間未満・.cc-muse-keep があるもの
#
# このモジュールは読み取りだけを行う（作成・変更・削除・rename をしない）。移動は retention_apply が
# renameat2(RENAME_NOREPLACE) で行う。契約は retention_ops の先頭を参照。
import os
import re
import stat

import retention as R
import retention_ops as O

CATEGORY = "blender_staging"
MIN_AGE_SEC = 3600

SUFFIX_RE = re.compile(r"^[0-9]{8}_[0-9]{6}_[0-9]+$")
EXPECTED = tuple(sorted(list(R.BLENDER_FILES) + [R.BLENDER_MARKER]))
MARKER_KEYS = ("format_version", "run_id", "created_at") + tuple("sha256." + f for f in R.BLENDER_FILES)

ADOPT = "adopt_candidate"
UNPUBLISHED = "unpublished"
INCOMPLETE = "incomplete"
UNIDENTIFIED = "unidentified"


class _Stop(Exception):
    """判定の打ち切り（分類と理由を持つ）"""

    def __init__(self, cls, reason):
        super().__init__(reason)
        self.cls = cls
        self.reason = reason


# ----------------------------------------------------------------------------
# 目印
# ----------------------------------------------------------------------------
def parse_marker(data):
    """目印の内容を解析する。(kv, 問題の一覧) を返す。形式の問題があれば kv は None"""
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return None, ["目印が UTF-8 ではありません"]
    if text and not text.endswith("\n"):
        return None, ["目印の最後の行が改行で終わっていません"]
    kv = {}
    for line in text.split("\n")[:-1] if text else []:
        if "\t" not in line:
            return None, ["目印に形式が不正な行があります"]
        k, v = line.split("\t", 1)
        if k in kv:
            return None, [f"目印でキーが重複しています（{k}）"]
        kv[k] = v
    return kv, []


def marker_completeness(kv):
    """完全な目印（format_version・run_id・created_at・3 ファイルの SHA256）か。問題の一覧を返す"""
    probs = []
    unknown = sorted(k for k in kv if k not in MARKER_KEYS)
    if unknown:
        probs.append("目印に想定外のキーがあります: " + ", ".join(unknown))
    if kv.get("format_version") != "1":
        probs.append("目印の format_version が 1 ではありません")
    if not R.RUN_ID_RE.match(kv.get("run_id", "")):
        probs.append("目印の run_id がないか、形式が不正です")
    if R.iso_epoch(kv.get("created_at", "")) is None:
        probs.append("目印の created_at がないか、形式が不正です")
    for f in R.BLENDER_FILES:
        if not R.HEX64_RE.match(kv.get("sha256." + f, "")):
            probs.append(f"目印に {f} の SHA256 がありません")
    return probs


def _read_marker_at(dirfd):
    data = O.read_small_at(dirfd, R.BLENDER_MARKER, R.MARKER_MAX_BYTES)
    kv, probs = parse_marker(data)
    return data, kv, probs


# ----------------------------------------------------------------------------
# 周辺の確認（状態ファイル・公開中の出力先・旧世代の置き場）
# ----------------------------------------------------------------------------
def state_file_present(ctx):
    """状態ファイル（実行中の目印）があるか。確認できない場合は Unsafe（保護側）"""
    d, base = os.path.split(ctx.run_state_file)
    try:
        fd = O.open_fixed_dir(d)
    except FileNotFoundError:
        return False
    try:
        return O.lstat_at(fd, base) is not None
    finally:
        os.close(fd)


def _published(ctx):
    """公開中の出力先の目印（完全なもの）。(run_id, created_at の epoch, 目印の値) を返す。だめなら _Stop"""
    try:
        fd = O.open_fixed_dir(ctx.blender_out)
    except FileNotFoundError:
        raise _Stop(UNIDENTIFIED, "公開中の出力先がありません")
    except (OSError, O.Unsafe) as e:
        raise _Stop(UNIDENTIFIED, f"公開中の出力先を通常のディレクトリとして開けません（{e}）")
    try:
        st = os.fstat(fd)
        if st.st_uid != ctx.euid:
            raise _Stop(UNIDENTIFIED, f"公開中の出力先の所有者が実行ユーザーではありません（UID {st.st_uid}）")
        try:
            _data, kv, probs = _read_marker_at(fd)
        except (OSError, O.Unsafe) as e:
            raise _Stop(UNIDENTIFIED, f"公開中の出力先の目印を読めません（{e}）")
        if kv is None or marker_completeness(kv):
            raise _Stop(UNIDENTIFIED, "公開中の出力先の目印が不完全です: " + "、".join(probs or marker_completeness(kv)))
        return kv["run_id"], R.iso_epoch(kv["created_at"]), kv
    finally:
        os.close(fd)


def _dest_check(ctx, parent_dev, dest_name):
    """旧世代の置き場が通常のディレクトリで、移動先の名前に何もないこと。だめなら _Stop"""
    try:
        gfd = O.open_fixed_dir(ctx.blender_gens)
    except FileNotFoundError:
        raise _Stop(UNIDENTIFIED, f"旧世代の置き場がありません: {ctx.blender_gens}")
    except (OSError, O.Unsafe) as e:
        raise _Stop(UNIDENTIFIED, f"旧世代の置き場を通常のディレクトリとして開けません（{e}）")
    try:
        gst = os.fstat(gfd)
        if gst.st_uid != ctx.euid:
            raise _Stop(UNIDENTIFIED, f"旧世代の置き場の所有者が実行ユーザーではありません（UID {gst.st_uid}）")
        if R.test_dev_override(ctx.blender_gens, gst.st_dev) != parent_dev:
            raise _Stop(UNIDENTIFIED, "旧世代の置き場が別のファイルシステムです")
        if O.lstat_at(gfd, dest_name) is not None:
            raise _Stop(UNIDENTIFIED, f"移動先がすでにあります（上書きしません）: {os.path.join(ctx.blender_gens, dest_name)}")
    finally:
        os.close(gfd)


# ----------------------------------------------------------------------------
# 1 つの staging の判定（plan・recheck・describe で共通）
# ----------------------------------------------------------------------------
def _judge(ctx, parent_fd, name):
    """staging 1 件を判定する。回収してよければ dict を返し、そうでなければ _Stop を投げる。読み取りだけ"""
    suffix = name[len(ctx.blender_staging_prefix):]
    path = os.path.join(ctx.blender_parent, name)
    pst = os.fstat(parent_fd)
    parent_dev = R.test_dev_override(ctx.blender_parent, pst.st_dev)

    # ---- 2. 本体（通常のディレクトリ・所有者・同じファイルシステム） ----
    st = O.lstat_at(parent_fd, name)
    if st is None:
        raise _Stop(UNIDENTIFIED, "見つかりません")
    ident = O.ident_of(st)
    if ident.ftype == "symlink":
        raise _Stop(UNIDENTIFIED, "シンボリックリンクです（辿りません）")
    if ident.ftype != "dir":
        raise _Stop(UNIDENTIFIED, "通常のディレクトリではありません")
    if st.st_uid != ctx.euid:
        raise _Stop(UNIDENTIFIED, f"所有者が実行ユーザーではありません（UID {st.st_uid}）")
    dev = R.test_dev_override(path, st.st_dev)
    if dev != parent_dev:
        raise _Stop(UNIDENTIFIED, "別のファイルシステムです")

    dfd = O.open_dir_at(parent_fd, name)
    try:
        dst = os.fstat(dfd)
        if not O.same_object(O.ident_of(dst), ident):
            raise _Stop(UNIDENTIFIED, "判定の途中で置き換えられました")
        if O.lstat_at(dfd, R.KEEP_MARK) is not None:
            raise _Stop(UNIDENTIFIED, f"{R.KEEP_MARK} があります（保護）")

        # ---- 3. 内容の構成（3 ファイル + 目印だけ。すべて通常のファイル） ----
        manifest = O.manifest_at(dfd)
        probs = O.manifest_problems(manifest, st.st_dev, ctx.euid)
        if probs:
            raise _Stop(UNIDENTIFIED, "想定外の構成: " + "、".join(probs))
        names = tuple(e[0] for e in manifest)
        if names != EXPECTED:
            extra = [n for n in names if n not in EXPECTED]
            missing = [n for n in EXPECTED if n not in names]
            parts = []
            if extra:
                parts.append("想定外のものがあります: " + ", ".join(extra))
            if missing:
                parts.append("ファイルが足りません: " + ", ".join(missing))
            # 目印があれば未公開成果物かどうかだけは見分ける
            cls = INCOMPLETE if not extra else UNIDENTIFIED
            if R.BLENDER_MARKER in names:
                try:
                    _d, kv0, _p = _read_marker_at(dfd)
                    if kv0 is not None and kv0.get("run_id") == suffix:
                        cls = UNPUBLISHED
                except (OSError, O.Unsafe):
                    pass
            raise _Stop(cls, "、".join(parts))
        for e in manifest:
            if e[1] != "file":
                raise _Stop(UNIDENTIFIED, f"通常のファイルではありません: {e[0]}")
        for f in EXPECTED:
            fst = O.lstat_at(dfd, f)
            if fst is None or not stat.S_ISREG(fst.st_mode) or fst.st_nlink != 1:
                raise _Stop(UNIDENTIFIED, f"通常のファイルでないか、ハードリンクがあります: {f}")

        # ---- 4・5. 目印（完全・未公開成果物ではない） ----
        try:
            data, kv, mprobs = _read_marker_at(dfd)
        except (OSError, O.Unsafe) as e:
            raise _Stop(UNIDENTIFIED, f"目印を読めません（{e}）")
        if kv is None:
            raise _Stop(UNIDENTIFIED, "、".join(mprobs))
        if kv.get("run_id") == suffix:
            raise _Stop(UNPUBLISHED, "目印の run_id が名前の実行 ID と同じです（公開前に止まった未公開成果物。回収しません）")
        cprobs = marker_completeness(kv)
        if cprobs:
            raise _Stop(INCOMPLETE, "目印が不完全です: " + "、".join(cprobs))
        for f in R.BLENDER_FILES:
            if O.sha256_at(dfd, f) != kv["sha256." + f]:
                raise _Stop(INCOMPLETE, f"{f} の SHA256 が目印と一致しません")
        old_rid = kv["run_id"]
        created = R.iso_epoch(kv["created_at"])

        # ---- 8. 経過時間（本体の mtime・ctime と中身の mtime の最も新しいもの） ----
        newest = max([dst.st_mtime_ns, dst.st_ctime_ns] + [e[6] for e in manifest]) // 1_000_000_000
        if newest > ctx.now:
            raise _Stop(UNIDENTIFIED, "更新日時が未来です（保護）")
        if ctx.now - newest < MIN_AGE_SEC:
            raise _Stop(UNIDENTIFIED, f"最終更新から {MIN_AGE_SEC // 3600} 時間未満です（保護）")
        if created > ctx.now + R.FUTURE_TOLERANCE_SEC:
            raise _Stop(UNIDENTIFIED, "目印の created_at が未来です（保護）")
    finally:
        os.close(dfd)

    # ---- 6. 公開中の出力先が、名前の実行 ID の入れ替えの完了を示していること ----
    pub_rid, pub_created, _pkv = _published(ctx)
    if pub_rid != suffix:
        raise _Stop(UNIDENTIFIED, f"公開中の出力先の run_id（{pub_rid}）が名前の実行 ID ではありません"
                                  "（入れ替えの完了を確認できません）")
    if old_rid == pub_rid:
        raise _Stop(UNIDENTIFIED, "目印の run_id が公開中の出力先と同じです")
    if not created < pub_created:
        raise _Stop(UNIDENTIFIED, "目印の created_at が公開中の出力先より新しいか同じです")

    # ---- 7. 移動先 ----
    _dest_check(ctx, parent_dev, old_rid)

    return {
        "ident": ident,
        "manifest": manifest,
        "marker_text": data.decode("utf-8"),
        "marker": dict(kv),
        "old_run_id": old_rid,
        "published_run_id": pub_rid,
        "published_created_at": _pkv["created_at"],
        "newest": newest,
    }


def _staging_names(ctx, parent_fd):
    pre = ctx.blender_staging_prefix
    return [n for n in O.list_at(parent_fd) if n.startswith(pre) and SUFFIX_RE.match(n[len(pre):])]


# ----------------------------------------------------------------------------
# 契約の関数
# ----------------------------------------------------------------------------
def plan(ctx):
    """回収してよい staging の一覧（読み取りだけ）。順序は名前の順"""
    try:
        if state_file_present(ctx):
            return []
        parent_fd = O.open_fixed_dir(ctx.blender_parent)
    except (OSError, O.Unsafe):
        return []
    actions = []
    try:
        for name in _staging_names(ctx, parent_fd):
            try:
                r = _judge(ctx, parent_fd, name)
            except (_Stop, OSError, O.Unsafe, ValueError):
                continue
            kv = r["marker"]
            actions.append(O.Action(
                op="adopt", category=CATEGORY, parent=ctx.blender_parent, name=name,
                ident=r["ident"], manifest=r["manifest"], size=O.manifest_size(r["manifest"]),
                reason=(f"公開後に残った以前の世代（run_id {r['old_run_id']}）です。公開中の出力先は"
                        f" {r['published_run_id']} で、入れ替えの完了を確認しました。旧世代の置き場へ回収します"),
                dest_parent=ctx.blender_gens, dest_name=r["old_run_id"],
                extra={
                    "suffix": name[len(ctx.blender_staging_prefix):],
                    "marker_text": r["marker_text"],
                    "marker_run_id": kv["run_id"],
                    "marker_created_at": kv["created_at"],
                    "marker_sha256": {f: kv["sha256." + f] for f in R.BLENDER_FILES},
                    "published_run_id": r["published_run_id"],
                    "published_created_at": r["published_created_at"],
                },
            ))
    finally:
        os.close(parent_fd)
    return actions


def recheck(ctx, action, parent_fd):
    """操作の直前の再確認。実行してよければ None、そうでなければ理由（日本語）"""
    try:
        if action.op != "adopt" or action.category != CATEGORY:
            return "操作の種類が想定と異なります"
        if action.parent != ctx.blender_parent or action.dest_parent != ctx.blender_gens:
            return "対象・移動先のパスが固定のパスと異なります"
        pre = ctx.blender_staging_prefix
        if not action.name.startswith(pre) or not SUFFIX_RE.match(action.name[len(pre):]):
            return "名前が staging の形式ではありません"
        if state_file_present(ctx):
            return "状態ファイルがあります（実行中の可能性があるため回収しません）"
        cur = O.ident_at(parent_fd, action.name)
        if not O.same_object(cur, action.ident):
            return "計画の時点と同じものではありません（置き換えられたか、なくなりました）"
        try:
            r = _judge(ctx, parent_fd, action.name)
        except _Stop as e:
            return e.reason
        if not O.same_object(r["ident"], action.ident):
            return "計画の時点と同じものではありません"
        if r["manifest"] != action.manifest:
            return "中身の一覧が計画の時点と異なります"
        if r["marker_text"] != action.extra.get("marker_text"):
            return "目印の内容が計画の時点と異なります"
        if r["old_run_id"] != action.dest_name:
            return "移動先の名前が目印の run_id と一致しません"
        if r["published_run_id"] != action.extra.get("published_run_id"):
            return "公開中の出力先が計画の時点と異なります"
        return None
    except (OSError, O.Unsafe, ValueError) as e:
        return f"再確認できません（{e}）"


def describe(ctx):
    """見つかったすべての staging の (パス, 分類, 理由)。分類: adopt_candidate / unpublished / incomplete / unidentified"""
    out = []
    try:
        parent_fd = O.open_fixed_dir(ctx.blender_parent)
    except (OSError, O.Unsafe):
        return out
    try:
        try:
            running = state_file_present(ctx)
        except (OSError, O.Unsafe):
            running = None
        for name in _staging_names(ctx, parent_fd):
            path = os.path.join(ctx.blender_parent, name)
            try:
                r = _judge(ctx, parent_fd, name)
            except _Stop as e:
                out.append((path, e.cls, e.reason))
                continue
            except (OSError, O.Unsafe, ValueError) as e:
                out.append((path, UNIDENTIFIED, f"判定できません（{e}）"))
                continue
            if running is not False:
                out.append((path, UNIDENTIFIED, f"以前の世代（run_id {r['old_run_id']}）と見られますが、"
                                                "状態ファイルがあるか確認できないため回収しません"))
                continue
            out.append((path, ADOPT, f"公開後に残った以前の世代（run_id {r['old_run_id']}）です。"
                                     f"{os.path.join(ctx.blender_gens, r['old_run_id'])} へ回収できます"))
    finally:
        os.close(parent_fd)
    return out
