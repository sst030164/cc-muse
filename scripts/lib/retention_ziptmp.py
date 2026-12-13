# 保持管理の apply（STEP 10-3e-3）の担当モジュール: 残留した一時 ZIP の自動削除の判定。
#
# 対象は ZIP のディレクトリ（固定のパス ctx.unity_dir）の直下にある、次の名前の通常のファイルだけとする。
#   .<zip>.tmp                       以前の版の固定名の一時 ZIP（分類 zip_tmp）
#   .<zip>.tmp.<RUN_ID>              ZIP 作成中の一時ファイル（分類 zip_tmp）
#   .<zip>.previous.tmp.<RUN_ID>     公開時のバックアップの一時ファイル（分類 zip_previous_tmp）
# 公開中の ZIP（<zip>）とそのバックアップ（.<zip>.previous）、その他の名前は対象にしない。
#
# 削除してよいのは、次をすべて満たすものだけ（1 つでも満たさなければ保護側に倒して返さない）:
#   - パイプラインの実行中の状態ファイル（pipeline-current.state）がない（どの形でも存在すれば何も返さない）
#   - 通常のファイル（シンボリックリンク・ディレクトリ・特殊ファイルは対象外。リンクは辿らない）
#   - 所有者が実行ユーザー、ZIP のディレクトリと同じファイルシステム、ハードリンクの数が 1
#   - 公開中の ZIP・バックアップと同じファイル（dev・inode）ではない
#   - 経過日数（ctx.now - max(mtime, ctime)）が MIN_AGE_DAYS 日以上で、未来の日時ではない
#
# このモジュールは読み取りだけを行う（作成・変更・削除・rename をしない）。
import os
import stat

import retention as R
import retention_ops as O

CATEGORIES = ("zip_tmp", "zip_previous_tmp")
CATEGORY = "zip_tmp"
MIN_AGE_DAYS = 7
DAY_SEC = 86400


def classify(zip_base, name):
    """名前から分類を返す（対象の名前でなければ None）"""
    legacy = f".{zip_base}.tmp"
    if name == legacy:
        return "zip_tmp"
    pfx_prev = f".{zip_base}.previous.tmp."
    if name.startswith(pfx_prev):
        return "zip_previous_tmp" if R.RUN_ID_RE.match(name[len(pfx_prev):]) else None
    pfx_tmp = legacy + "."
    if name.startswith(pfx_tmp):
        return "zip_tmp" if R.RUN_ID_RE.match(name[len(pfx_tmp):]) else None
    return None


def _state_file_present(ctx):
    try:
        os.lstat(ctx.run_state_file)
        return True
    except FileNotFoundError:
        return False
    except OSError:
        return True     # 確認できない場合は存在するものとして扱う（保護側）


def _protected_ids(dirfd, zip_base):
    """公開中の ZIP とバックアップの (dev, inode) の集合"""
    ids = set()
    for n in (zip_base, f".{zip_base}.previous"):
        st = O.lstat_at(dirfd, n)
        if st is not None:
            ids.add((st.st_dev, st.st_ino))
    return ids


def _judge(ctx, name, st, dir_dev, protected):
    """判定の本体。削除してよければ (分類, 理由)、そうでなければ (None, 保護の理由)"""
    cat = classify(ctx.zip_base, name)
    if cat is None:
        return None, "一時 ZIP の名前ではありません"
    if st is None:
        return None, "存在しません"
    if not stat.S_ISREG(st.st_mode):
        return None, "通常のファイルではありません"
    if st.st_uid != ctx.euid:
        return None, f"所有者が実行ユーザーではありません（uid {st.st_uid}）"
    if st.st_dev != dir_dev:
        return None, "ZIP のディレクトリと別のファイルシステムです"
    if st.st_nlink != 1:
        return None, f"ハードリンクの数が 1 ではありません（{st.st_nlink}）"
    if (st.st_dev, st.st_ino) in protected:
        return None, "公開中の ZIP またはそのバックアップと同じファイルです"
    newest = max(st.st_mtime, st.st_ctime)
    if newest > ctx.now + R.FUTURE_TOLERANCE_SEC:
        return None, "更新日時が未来です"
    age = ctx.now - newest
    if age < MIN_AGE_DAYS * DAY_SEC:
        return None, f"経過日数が {MIN_AGE_DAYS} 日未満です（{age / DAY_SEC:.1f} 日）"
    kind = "公開時のバックアップの一時 ZIP" if cat == "zip_previous_tmp" else "作成中の一時 ZIP"
    return cat, f"残留した{kind}です（最終更新から {age / DAY_SEC:.1f} 日経過。実行中の状態ファイルなし）"


def plan(ctx):
    if _state_file_present(ctx):
        return []
    try:
        dirfd = O.open_fixed_dir(ctx.unity_dir)
    except (OSError, O.Unsafe):
        return []
    try:
        dir_dev = os.fstat(dirfd).st_dev
        protected = _protected_ids(dirfd, ctx.zip_base)
        actions = []
        for name in O.list_at(dirfd):
            if classify(ctx.zip_base, name) is None:
                continue
            try:
                st = O.lstat_at(dirfd, name)
            except (OSError, O.Unsafe):
                continue
            cat, reason = _judge(ctx, name, st, dir_dev, protected)
            if cat is None:
                continue
            actions.append(O.Action(op="delete", category=cat, parent=ctx.unity_dir, name=name,
                                    ident=O.ident_of(st), manifest=None, size=st.st_size, reason=reason))
        return actions
    except (OSError, O.Unsafe):
        return []
    finally:
        os.close(dirfd)


def recheck(ctx, action, parent_fd):
    try:
        if action.op != "delete" or action.category not in CATEGORIES:
            return f"この担当モジュールの操作ではありません（{action.op} / {action.category}）"
        if action.parent != ctx.unity_dir:
            return f"親のディレクトリが ZIP のディレクトリではありません: {action.parent}"
        if classify(ctx.zip_base, action.name) != action.category:
            return f"名前と分類が一致しません: {action.name}"
        if _state_file_present(ctx):
            return "実行中の状態ファイル（pipeline-current.state）があります"
        st = O.lstat_at(parent_fd, action.name)
        if st is None:
            return "対象がなくなりました"
        cur = O.ident_of(st)
        if not O.same_object(cur, action.ident):
            return "対象が計画の時点と別のファイルに置き換わっています"
        a = action.ident
        if (cur.size, cur.mtime_ns, cur.ctime_ns) != (a.size, a.mtime_ns, a.ctime_ns):
            return "対象の内容・時刻が計画の時点から変わっています"
        if cur.nlink != 1:
            return f"ハードリンクの数が 1 ではありません（{cur.nlink}）"
        dir_dev = os.fstat(parent_fd).st_dev
        protected = _protected_ids(parent_fd, ctx.zip_base)
        cat, reason = _judge(ctx, action.name, st, dir_dev, protected)
        if cat is None:
            return reason
        if cat != action.category:
            return "分類が計画の時点と異なります"
        return None
    except (OSError, O.Unsafe) as e:
        return f"再確認できません（{e}）"
