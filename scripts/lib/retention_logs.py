# 保持管理の apply（STEP 10-3e-3）: パイプラインのログ（logs/cc-muse/pipeline/<run_id>/）の自動削除の判定。
#
# 契約は retention_ops の先頭の説明を参照（plan(ctx) / recheck(ctx, action, parent_fd)）。
# 保持の規則は retention.evaluate_logs() をそのまま使う（ここでは再実装しない）。
#   - 最新 20 件・success 30 日・failure / interrupted 90 日・履歴にないもの 30 日・start だけのもの・
#     最新の success / failure / interrupted・.cc-muse-keep・状態ファイルからの参照・構成の異常は保護
#   - 履歴・状態ファイルが不正なら判定不能
# このモジュールはさらに保護側に倒す:
#   - 判定不能（undetermined）のログ・履歴や状態ファイルの注記が 1 件でもあれば、何も返さない
#   - pipeline-current.state が存在すれば（実行中・未解決の可能性）、何も返さない
#   - fd 基準で開き直し、種類・所有者・ファイルシステム・中身の一覧（manifest_at）を確かめたものだけを返す
#
# このモジュールは読み取りだけを行う（作成・変更・削除・rename をしない）。
import os

import retention as R
import retention_ops as O

CATEGORY = "log"


def _context_problem(ctx):
    """判定の全体を止める理由（なければ None）と、evaluate_logs の結果"""
    if os.path.lexists(ctx.run_state_file):
        return "実行中の状態ファイル（pipeline-current.state）があります（実行中、または未解決の可能性）", None
    items, notes = R.evaluate_logs()
    if notes:
        return "ログの判定に注記があります（履歴・状態ファイル・ログの親の問題）: " + " / ".join(notes), None
    logs = [it for it in items if it.category == CATEGORY]
    und = [it for it in logs if it.decision == "undetermined"]
    if und:
        return f"判定不能のログがあります（{len(und)} 件。例: {und[0].path}）", None
    return None, logs


def _inspect(ctx, parent_fd, parent_dev, name):
    """名前の対象を fd 基準で調べる。戻り値: (ident, manifest, 問題の理由 または None)"""
    if not R.RUN_ID_RE.match(name):
        return None, None, "名前が実行 ID の形式ではありません"
    st = O.lstat_at(parent_fd, name)
    if st is None:
        return None, None, "対象がありません"
    ident = O.ident_of(st)
    if ident.ftype != "dir":
        return ident, None, f"通常のディレクトリではありません（{ident.ftype}）"
    if ident.uid != ctx.euid:
        return ident, None, f"所有者が実行ユーザーではありません（UID {ident.uid}）"
    if ident.dev != parent_dev:
        return ident, None, "ログの親と別のファイルシステムです"
    dfd = O.open_dir_at(parent_fd, name)
    try:
        dst = os.fstat(dfd)
        if (dst.st_dev, dst.st_ino) != (ident.dev, ident.ino):
            return ident, None, "開いたディレクトリが lstat の対象と一致しません"
        manifest = O.manifest_at(dfd)
        keep = O.lstat_at(dfd, R.KEEP_MARK) is not None
    finally:
        os.close(dfd)
    probs = O.manifest_problems(manifest, parent_dev, ctx.euid)
    if probs:
        return ident, manifest, "中身に問題があります: " + " / ".join(probs)
    if keep:
        return ident, manifest, f"{R.KEEP_MARK} があります"
    return ident, manifest, None


def plan(ctx):
    why, logs = _context_problem(ctx)
    if why is not None:
        return []
    cands = sorted((it for it in logs if it.decision == "candidate"
                    and os.path.dirname(it.path) == ctx.log_parent), key=lambda it: os.path.basename(it.path))
    if not cands:
        return []
    actions = []
    try:
        pfd = O.open_fixed_dir(ctx.log_parent)
    except (OSError, O.Unsafe):
        return []
    try:
        parent_dev = os.fstat(pfd).st_dev
        for it in cands:
            name = os.path.basename(it.path)
            try:
                ident, manifest, prob = _inspect(ctx, pfd, parent_dev, name)
            except (OSError, O.Unsafe, ValueError):
                continue
            if prob is not None:
                continue
            actions.append(O.Action(op="delete", category=CATEGORY, parent=ctx.log_parent, name=name, ident=ident,
                                    manifest=manifest, size=O.manifest_size(manifest),
                                    reason=" / ".join(it.reasons) or "保持期間を経過したログ"))
    finally:
        os.close(pfd)
    return actions


def recheck(ctx, action, parent_fd):
    try:
        return _recheck(ctx, action, parent_fd)
    except (OSError, O.Unsafe, ValueError) as e:
        return f"再確認できません（{type(e).__name__}: {e}）"


def _recheck(ctx, action, parent_fd):
    if action.category != CATEGORY or action.op != "delete":
        return f"このモジュールの操作ではありません（{action.category}・{action.op}）"
    if action.parent != ctx.log_parent:
        return f"親が固定のログの親ではありません: {action.parent}"
    O.check_name(action.name)
    # parent_fd が固定のログの親そのものであること
    pst = os.fstat(parent_fd)
    fixed = O.open_fixed_dir(ctx.log_parent)
    try:
        fst = os.fstat(fixed)
    finally:
        os.close(fixed)
    if (pst.st_dev, pst.st_ino) != (fst.st_dev, fst.st_ino):
        return "parent_fd が固定のログの親と一致しません"
    # 1. 同一性
    cur = O.ident_at(parent_fd, action.name)
    if not O.same_object(cur, action.ident):
        return "対象が計画の時点と別のもの（または存在しない）です"
    # 2. 判定の全体をやり直す
    why, logs = _context_problem(ctx)
    if why is not None:
        return why
    path = os.path.join(ctx.log_parent, action.name)
    it = next((x for x in logs if x.path == path), None)
    if it is None:
        return "再判定の結果に対象がありません"
    if it.decision != "candidate":
        return f"再判定で削除の候補ではありません（{it.decision}: {' / '.join(it.reasons) or '-'}）"
    # 3. fd 基準で中身を確かめる
    ident, manifest, prob = _inspect(ctx, parent_fd, pst.st_dev, action.name)
    if prob is not None:
        return prob
    if not O.same_object(ident, action.ident):
        return "対象が計画の時点と別のものです"
    if manifest != action.manifest:
        return "中身の一覧が計画の時点と一致しません"
    return None
