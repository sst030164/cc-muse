# 保持管理の apply（STEP 10-3e-3）: 古いログ・Blender の旧世代・残留一時 ZIP の削除と、残留 staging の回収を実行する。
#   scripts/prune_outputs.sh --apply からだけ呼ぶ（python3 -I -B）。自動では実行しない（run_pipeline.sh からは呼ばない）。
#
# 安全機構（README「保持管理の apply」）
#   1. 復旧のロック → パイプラインのロックの順に、待たずに取得する（run_pipeline.sh と同じファイル・順序）。取れなければ何もしない
#   2. 前提の確認（フェイルセーフ）: 実行中の状態ファイル（pipeline-current.state）がある、ライセンスの復旧が進行中・不正、
#      ジャーナルが不正、ログの親がない、などの場合は何もしない
#   3. 中断からの復旧: ジャーナルとごみ箱を照合し、途中で止まった削除を再開する（ジャーナルと一致しないものには触れない）
#   4. 計画: 担当モジュール（retention_logs・retention_generations・retention_ziptmp・retention_staging）の plan（読み取りのみ）
#   5. 1 件ごとに: 担当モジュールの recheck（ロックの保持中、操作の直前に判定をやり直す）→ 中身の一覧の再取得 →
#      ジャーナルに planned → renameat2(RENAME_NOREPLACE) でごみ箱（同じ親の .cc-muse-trash/）または移動先へ →
#      ディレクトリの fsync → 移動後の同一性（dev・inode・所有者・種類）と中身の一覧の照合（不一致なら元に戻す）→ ジャーナル →
#      （削除なら）ごみ箱の中を fd 基準で削除（シンボリックリンクは辿らずにリンク自体を削除、別のファイルシステムには入らない）
#   6. 上限: 1 回の削除の件数・容量、回収の件数。超える分は実行しない
#   7. SIGINT・SIGTERM: 実行中の 1 件の移動・記録を終えてから止まる（ごみ箱の中の削除は次回に再開できる）。SIGKILL・VM 交換は 3 で復旧する
#   予期しないエラーは、その時点で以降の操作をすべてやめる（フェイルセーフ）
import ctypes
import errno
import fcntl
import os
import signal
import stat
import sys
import time

# python3 -I は、スクリプトのディレクトリを sys.path に加えない（3.11 以降）。同じディレクトリのモジュールだけを読むため、明示的に加える
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import retention as R           # noqa: E402
import retention_ops as O       # noqa: E402

EXIT_OK = 0
EXIT_USAGE = 2
EXIT_REFUSED = 3      # ロックを取得できない・前提を満たさない（何も変更していない）
EXIT_ABORTED = 4      # 操作の途中で異常を検出して中止した（それまでの操作はジャーナルに記録）
EXIT_INTERRUPTED = 5  # SIGINT・SIGTERM で中断した（実行中の 1 件を終えてから）

MAX_DELETE_COUNT = 50
MAX_DELETE_BYTES = 2 * 1024 ** 3
MAX_ADOPT_COUNT = 10
JOURNAL_NAME = "retention-journal.tsv"
JOURNAL_HEADER = "#cc-muse retention journal v1\ttime\top_id\tevent\tcategory\tsource\ttarget\tdev\tino\tsize_bytes\tdetail"
JOURNAL_MAX_BYTES = 64 * 1024 * 1024
LR_STATE_MAX_BYTES = 65536

AT_FDCWD = -100
RENAME_NOREPLACE = 1
_libc = ctypes.CDLL(None, use_errno=True)

STOP = {"signal": None}


def log(msg):
    sys.stderr.write(f"[prune_outputs] {msg}\n")
    sys.stderr.flush()


def out(*cols):
    sys.stdout.write("\t".join(R.esc(c) for c in cols) + "\n")
    sys.stdout.flush()


def test_fault(name):
    v = os.environ.get("CC_MUSE_RETENTION_TEST_FAIL_AT", "")
    return bool(R.TEST_ROOT) and name in v.split(",")


_PAUSED = set()


def test_pause(name):
    # テスト用の停止点: <テスト用のルート>/pause.<名前> を作り、消されるまで待つ（1 回の実行で各停止点は 1 回だけ）
    if R.TEST_ROOT and os.environ.get("CC_MUSE_RETENTION_TEST_PAUSE_AT", "") == name and name not in _PAUSED:
        _PAUSED.add(name)
        p = os.path.join(R.TEST_ROOT, "pause." + name)
        fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        os.write(fd, str(os.getpid()).encode())   # テストがこのプロセスにだけシグナルを送るため
        os.close(fd)
        while os.path.exists(p):
            time.sleep(0.05)


def test_int(name, default):
    v = os.environ.get(name, "")
    if R.TEST_ROOT and v.isdigit():
        return int(v)
    return default


def renameat2(src_fd, src, dst_fd, dst, flags):
    fn = getattr(_libc, "renameat2", None)
    if fn is None:
        raise OSError(errno.ENOSYS, "renameat2 is not available")
    if fn(src_fd, os.fsencode(src), dst_fd, os.fsencode(dst), flags) != 0:
        e = ctypes.get_errno()
        raise OSError(e, os.strerror(e), src)


# ----------------------------------------------------------------------------
# ロック
# ----------------------------------------------------------------------------
def open_lock(dir_path, name):
    dfd = O.open_fixed_dir(dir_path)
    try:
        st = os.fstat(dfd)
        if st.st_uid != R.EUID:
            raise O.Unsafe(f"ロックのディレクトリの所有者が実行ユーザーではありません: {dir_path}")
        old = os.umask(0o077)
        try:
            fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=dfd)
        finally:
            os.umask(old)
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            os.close(fd)
            raise O.Unsafe(f"ロックファイルが通常のファイルではありません: {dir_path}/{name}")
        return fd
    finally:
        os.close(dfd)


def acquire_locks(ctx):
    """戻り値: (fd の一覧, エラー)。エラーがあれば取得したロックは解放済み"""
    fds = []
    try:
        for d, n, label in ((ctx.state_dir, ".restore.lock", "復旧のロック"),
                            (ctx.log_parent, ".run_pipeline.lock", "パイプラインのロック")):
            fd = open_lock(d, n)
            fds.append(fd)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise O.Unsafe(f"{label}を取得できません（環境復旧・パイプライン・別の保持管理が実行中です）: {d}/{n}")
            test_pause("after_lock_" + ("restore" if n == ".restore.lock" else "pipeline"))
        return fds, ""
    except (OSError, O.Unsafe) as e:
        for fd in fds:
            os.close(fd)
        return [], str(e)


# ----------------------------------------------------------------------------
# 前提の確認
# ----------------------------------------------------------------------------
def boot_id():
    try:
        with open(R.TEST_ROOT + "/proc/sys/kernel/random/boot_id") as f:
            return f.read().strip()
    except OSError:
        return ""


def license_restore_check(ctx):
    """ライセンスの復旧のセッションが進行中・不正でないか（run_pipeline.sh の read_restore_session と同じ考え方）。問題なければ ''"""
    p = os.path.join(ctx.state_dir, "license-restore", "current.state")
    st = R.lstat_or_none(p)
    if st is None:
        return ""
    data, why = R.private_file(p, LR_STATE_MAX_BYTES)
    if data is None:
        return f"ライセンスの復旧の状態ファイルを読めません（{why}）"
    kv = {}
    for line in data.decode("utf-8", "replace").split("\n"):
        if not line:
            continue
        if "\t" not in line:
            return "ライセンスの復旧の状態ファイルの形式が不正です"
        k, v = line.split("\t", 1)
        if k in kv:
            return "ライセンスの復旧の状態ファイルでキーが重複しています"
        kv[k] = v
    phase, reason, boot = kv.get("phase", ""), kv.get("reason", ""), kv.get("boot_id", "")
    if phase in ("verified", "aborted") or (phase == "cleaned" and reason == "verify_invalid"):
        return ""
    if boot and boot != boot_id():
        return ""   # VM 交換・再起動の前のセッション（プロセスは存在しない）
    return f"ライセンスの復旧が進行中です（phase {phase or '不明'}）"


def preconditions(ctx):
    if R.lstat_or_none(ctx.run_state_file) is not None:
        return "実行中の状態ファイル（pipeline-current.state）があります（パイプラインの実行中、または前回の実行が未解決）"
    why = license_restore_check(ctx)
    if why:
        return why
    return ""


# ----------------------------------------------------------------------------
# ジャーナル（状態ディレクトリの retention-journal.tsv。追記のみ。記録ごとに fsync）
# ----------------------------------------------------------------------------
class Journal:
    def __init__(self, ctx, op_id):
        self.op_id = op_id
        self.path = os.path.join(ctx.state_dir, JOURNAL_NAME)
        self.records = []
        dfd = O.open_fixed_dir(ctx.state_dir)
        try:
            st = O.lstat_at(dfd, JOURNAL_NAME)
            if st is not None:
                if not stat.S_ISREG(st.st_mode) or st.st_uid != R.EUID or st.st_nlink != 1:
                    raise O.Unsafe(f"ジャーナルが通常のファイルではないか、所有者・リンク数が想定と異なります: {self.path}")
                data = O.read_small_at(dfd, JOURNAL_NAME, JOURNAL_MAX_BYTES).decode("utf-8")
                if not data.endswith("\n") or not data.startswith(JOURNAL_HEADER + "\n"):
                    raise O.Unsafe(f"ジャーナルの形式が不正です（見出し・改行での終わり）: {self.path}")
                for n, line in enumerate(data[:-1].split("\n")[1:], start=2):
                    c = line.split("\t")
                    if len(c) != 10:
                        raise O.Unsafe(f"ジャーナルの行 {n} の列数が不正です: {self.path}")
                    self.records.append(c)
            old = os.umask(0o077)
            try:
                self.fd = os.open(JOURNAL_NAME, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW | os.O_CLOEXEC,
                                  0o600, dir_fd=dfd)
            finally:
                os.umask(old)
            if st is None:
                os.write(self.fd, (JOURNAL_HEADER + "\n").encode())
                os.fsync(self.fd)
                os.fsync(dfd)
        finally:
            os.close(dfd)

    def write(self, event, category, source, target, dev="-", ino="-", size="-", detail="-"):
        cols = [time.strftime("%Y-%m-%dT%H:%M:%S%z"), self.op_id, event, category, source, target or "-",
                str(dev), str(ino), str(size), detail or "-"]
        cols = [R.esc(c) for c in cols]
        if test_fault("journal_write:" + event):
            raise OSError(errno.EIO, f"テスト用の失敗点（journal_write:{event}）")
        os.write(self.fd, ("\t".join(cols) + "\n").encode())
        os.fsync(self.fd)
        self.records.append(cols)

    def close(self):
        os.close(self.fd)


# ----------------------------------------------------------------------------
# ごみ箱と fd 基準の削除
# ----------------------------------------------------------------------------
def open_trash(parent_fd, parent_path):
    pst = os.fstat(parent_fd)
    st = O.lstat_at(parent_fd, O.TRASH_NAME)
    if st is None:
        old = os.umask(0o077)
        try:
            os.mkdir(O.TRASH_NAME, 0o700, dir_fd=parent_fd)
        finally:
            os.umask(old)
        os.fsync(parent_fd)
        st = O.lstat_at(parent_fd, O.TRASH_NAME)
    if (st is None or not stat.S_ISDIR(st.st_mode) or st.st_uid != R.EUID or st.st_dev != pst.st_dev
            or (st.st_mode & 0o077)):
        raise O.Unsafe(f"ごみ箱が通常のディレクトリ（0700・実行ユーザーの所有・同じファイルシステム）ではありません: {parent_path}/{O.TRASH_NAME}")
    return O.open_dir_at(parent_fd, O.TRASH_NAME)


def remove_tree_at(dirfd, name, dev):
    """dirfd の中の name を削除する（ディレクトリなら中身から。シンボリックリンクは辿らずにリンク自体を削除。別のファイルシステムには入らない）"""
    O.check_name(name)
    st = os.stat(name, dir_fd=dirfd, follow_symlinks=False)
    if st.st_dev != dev:
        raise O.Unsafe(f"別のファイルシステムの項目があるため削除しません: {name}")
    if stat.S_ISDIR(st.st_mode):
        cfd = os.open(name, O.O_DIR, dir_fd=dirfd)
        try:
            if os.fstat(cfd).st_ino != st.st_ino:
                raise O.Unsafe(f"削除の途中で置き換えられました: {name}")
            for child in O.list_at(cfd):
                if STOP["signal"]:
                    raise InterruptedError()
                if test_fault("remove_child"):
                    raise OSError(errno.EIO, "テスト用の失敗点（remove_child）")
                test_pause("remove_child")
                remove_tree_at(cfd, child, dev)
        finally:
            os.close(cfd)
        os.rmdir(name, dir_fd=dirfd)
    else:
        os.unlink(name, dir_fd=dirfd)


# ----------------------------------------------------------------------------
# 中断からの復旧（ジャーナルとごみ箱の照合）
# ----------------------------------------------------------------------------
def journal_state(journal):
    """target（ごみ箱の中・移動先のパス）ごとに、最後の記録を返す"""
    last = {}
    for c in journal.records:
        ev, cat, src, tgt = c[2], c[3], c[4], c[5]
        if ev in ("planned", "planned_adopt", "trashed", "deleted", "restored", "quarantined", "adopted",
                  "abandoned", "error"):
            last[tgt] = c
    return last


def recover(ctx, journal, trash_parents):
    """途中で止まった操作を照合して片付ける。戻り値: 問題の一覧（報告用）"""
    problems = []
    last = journal_state(journal)
    for tgt, c in sorted(last.items()):
        ev, cat, src = c[2], c[3], c[4]
        ino = c[7]          # 列: 0 time 1 op_id 2 event 3 category 4 source 5 target 6 dev 7 ino 8 size 9 detail
        if ev in ("deleted", "restored", "adopted", "abandoned", "quarantined", "error"):
            continue
        tparent, tname = os.path.dirname(tgt), os.path.basename(tgt)
        sparent, sname = os.path.dirname(src), os.path.basename(src)
        try:
            tfd = O.open_fixed_dir(tparent)
        except OSError:
            tfd = None
        try:
            tst = O.lstat_at(tfd, tname) if tfd is not None else None
            if ev == "planned_adopt":
                if tst is not None and str(tst.st_ino) == ino:
                    journal.write("adopted", cat, src, tgt, tst.st_dev, tst.st_ino, "-", "中断後の照合で移動済みを確認")
                    out("recovered", cat, src, tgt, "-", "adopted", "中断後の照合: 回収は完了していました")
                else:
                    journal.write("abandoned", cat, src, tgt, "-", ino, "-", "中断後の照合: 移動していません")
                    out("recovered", cat, src, tgt, "-", "abandoned", "中断後の照合: 回収は行われていませんでした（元の場所のまま）")
                continue
            if tst is None:
                if ev == "planned":
                    journal.write("abandoned", cat, src, tgt, "-", ino, "-", "中断後の照合: ごみ箱に移していません")
                    out("recovered", cat, src, tgt, "-", "abandoned", "中断後の照合: 削除は行われていませんでした（元の場所のまま）")
                else:   # trashed: 削除は完了していた（deleted の記録の前に止まった）
                    journal.write("deleted", cat, src, tgt, "-", ino, "-", "中断後の照合: 削除済みを確認")
                    out("recovered", cat, src, tgt, "-", "deleted", "中断後の照合: 削除は完了していました")
                continue
            if str(tst.st_ino) != ino or tst.st_uid != R.EUID:
                problems.append(f"ごみ箱の項目がジャーナルと一致しないため触れません: {tgt}")
                out("recovered", cat, src, tgt, "-", "untouched", "ジャーナルの記録と inode・所有者が一致しません（触れません）")
                continue
            if ev == "planned":
                # ごみ箱への移動の後、移動後の照合の前に止まった（中身の照合ができない）→ 元の場所が空いていれば戻す（保護側）
                sfd = O.open_fixed_dir(sparent)
                try:
                    if O.lstat_at(sfd, sname) is None:
                        renameat2(tfd, tname, sfd, sname, RENAME_NOREPLACE)
                        os.fsync(sfd)
                        os.fsync(tfd)
                        journal.write("restored", cat, src, tgt, tst.st_dev, tst.st_ino, "-", "中断後の照合: 移動後の照合の前に止まったため元に戻した")
                        out("recovered", cat, src, tgt, "-", "restored", "中断後の照合: 照合の前に止まったため元の場所に戻しました")
                    else:
                        journal.write("quarantined", cat, src, tgt, tst.st_dev, tst.st_ino, "-", "元の場所が使われているためごみ箱に残した")
                        problems.append(f"ごみ箱に残しました（元の場所が使われています）: {tgt}")
                        out("recovered", cat, src, tgt, "-", "quarantined", "元の場所が使われているため、ごみ箱に残しました（削除しません）")
                finally:
                    os.close(sfd)
                continue
            # trashed: 削除を再開する
            remove_tree_at(tfd, tname, tst.st_dev)
            os.fsync(tfd)
            journal.write("deleted", cat, src, tgt, tst.st_dev, tst.st_ino, "-", "中断後に削除を再開して完了")
            out("recovered", cat, src, tgt, "-", "deleted", "中断後の照合: ごみ箱の中の削除を再開して完了しました")
        finally:
            if tfd is not None:
                os.close(tfd)
    # ジャーナルにないごみ箱の項目（触れない。報告のみ）
    known = set(last.keys())
    for parent in trash_parents:
        tpath = os.path.join(parent, O.TRASH_NAME)
        try:
            tfd = O.open_fixed_dir(tpath)
        except OSError:
            continue
        try:
            for n in O.list_at(tfd):
                p = os.path.join(tpath, n)
                if p not in known:
                    problems.append(f"ジャーナルにないごみ箱の項目があります（触れません）: {p}")
                elif journal_state(journal)[p][2] == "quarantined":
                    problems.append(f"ごみ箱に残した項目があります（手動で確認してください）: {p}")
        finally:
            os.close(tfd)
    return problems


# ----------------------------------------------------------------------------
# 1 件の実行
# ----------------------------------------------------------------------------
class Abort(Exception):
    pass


def manifest_of(parent_fd, name, ftype):
    if ftype != "dir":
        return None
    fd = O.open_dir_at(parent_fd, name)
    try:
        return O.manifest_at(fd)
    finally:
        os.close(fd)


def execute(ctx, journal, module, action, seq):
    """戻り値: (結果, 詳細)。結果: deleted / adopted / skipped / restored / quarantined"""
    O.check_name(action.name)
    parent_fd = O.open_fixed_dir(action.parent)
    dest_fd = trash_fd = None
    try:
        reason = module.recheck(ctx, action, parent_fd)
        if reason:
            return "skipped", "直前の再判定で対象外: " + reason
        st = O.lstat_at(parent_fd, action.name)
        if st is None or not O.same_object(O.ident_of(st), action.ident):
            return "skipped", "直前の再判定の後に置き換えられました"
        m1 = manifest_of(parent_fd, action.name, action.ident.ftype)
        if action.manifest is not None and m1 != action.manifest:
            return "skipped", "直前の再判定の後に中身が変わりました"
        test_pause("before_rename")
        if action.op == "delete":
            trash_fd = open_trash(parent_fd, action.parent)
            tname = f"{journal.op_id}.{seq}.{action.name}"
            target = os.path.join(action.parent, O.TRASH_NAME, tname)
            dst_fd, dst_name = trash_fd, tname
        elif action.op == "adopt":
            dest_fd = O.open_fixed_dir(action.dest_parent)
            if os.fstat(dest_fd).st_dev != os.fstat(parent_fd).st_dev:
                return "skipped", "移動先が別のファイルシステムです"
            target = os.path.join(action.dest_parent, action.dest_name)
            dst_fd, dst_name = dest_fd, action.dest_name
            O.check_name(dst_name)
        else:
            raise Abort(f"不明な操作です: {action.op}")
        journal.write("planned" if action.op == "delete" else "planned_adopt", action.category, action.path, target,
                      st.st_dev, st.st_ino, action.size, action.reason)
        if test_fault("rename:" + action.category):
            raise OSError(errno.EIO, f"テスト用の失敗点（rename:{action.category}）")
        renameat2(parent_fd, action.name, dst_fd, dst_name, RENAME_NOREPLACE)
        os.fsync(dst_fd)
        os.fsync(parent_fd)
        test_pause("after_rename")
        # 移動後の照合（移動したものが、再判定したものと同じか）
        nst = O.lstat_at(dst_fd, dst_name)
        m2 = manifest_of(dst_fd, dst_name, action.ident.ftype) if nst is not None and O.ftype_of(nst) == "dir" else None
        if nst is None or not O.same_object(O.ident_of(nst), action.ident) or m2 != m1:
            if nst is not None and O.lstat_at(parent_fd, action.name) is None:
                renameat2(dst_fd, dst_name, parent_fd, action.name, RENAME_NOREPLACE)
                os.fsync(dst_fd)
                os.fsync(parent_fd)
                journal.write("restored", action.category, action.path, target, nst.st_dev, nst.st_ino, "-",
                              "移動後の照合で不一致のため元に戻した")
                return "restored", "移動したものが再判定したものと一致しないため、元の場所に戻しました"
            journal.write("quarantined", action.category, action.path, target, "-", "-", "-", "移動後の照合で不一致")
            return "quarantined", "移動したものが再判定したものと一致しません。元の場所が使われているため、移動先に残しました（削除しません）"
        if action.op == "adopt":
            journal.write("adopted", action.category, action.path, target, nst.st_dev, nst.st_ino, action.size)
            return "adopted", f"回収しました: {target}"
        journal.write("trashed", action.category, action.path, target, nst.st_dev, nst.st_ino, action.size)
        test_pause("after_trashed")
        remove_tree_at(trash_fd, dst_name, nst.st_dev)
        os.fsync(trash_fd)
        journal.write("deleted", action.category, action.path, target, nst.st_dev, nst.st_ino, action.size)
        return "deleted", "削除しました"
    finally:
        for fd in (parent_fd, dest_fd, trash_fd):
            if fd is not None:
                os.close(fd)


# ----------------------------------------------------------------------------
# 本体
# ----------------------------------------------------------------------------
def load_modules():
    import retention_generations
    import retention_logs
    import retention_staging
    import retention_ziptmp
    # 削除を先に、回収を最後に行う（回収した世代は、同じ実行の削除の計画に含まれない）
    return [retention_logs, retention_generations, retention_ziptmp, retention_staging]


def collect_plans(ctx, modules):
    plans = []
    for m in modules:
        for a in m.plan(ctx):
            plans.append((m, a))
    return plans


def on_signal(signum, _frame):
    STOP["signal"] = signal.Signals(signum).name


def main():
    ctx = O.make_ctx()
    op_id = time.strftime("%Y%m%d_%H%M%S") + f"_{os.getpid()}"
    max_count = test_int("CC_MUSE_RETENTION_TEST_MAX_COUNT", MAX_DELETE_COUNT)
    max_bytes = test_int("CC_MUSE_RETENTION_TEST_MAX_BYTES", MAX_DELETE_BYTES)
    max_adopt = test_int("CC_MUSE_RETENTION_TEST_MAX_ADOPT", MAX_ADOPT_COUNT)
    sys.stdout.write(f"# cc-muse retention apply v1（op_id {op_id}。削除・回収を実行します）\n")
    sys.stdout.write("event\tcategory\tpath\ttarget\tsize_bytes\tresult\tdetail\n")
    sys.stdout.flush()

    try:
        modules = load_modules()
    except Exception as e:   # noqa: BLE001  担当モジュールを読み込めない場合は何もしない
        log(f"ERROR: 判定のモジュールを読み込めないため、何もしません: {e!r}")
        return EXIT_REFUSED

    if R.lstat_or_none(ctx.log_parent) is None:
        log(f"ERROR: ログの親ディレクトリがないため、何もしません（ロックを取得できません）: {ctx.log_parent}")
        return EXIT_REFUSED
    locks, why = acquire_locks(ctx)
    if why:
        log(f"ERROR: {why}。何もしません")
        return EXIT_REFUSED
    signal.signal(signal.SIGINT, on_signal)
    signal.signal(signal.SIGTERM, on_signal)
    journal = None
    try:
        why = preconditions(ctx)
        if why:
            log(f"ERROR: {why}。何もしません")
            return EXIT_REFUSED
        try:
            journal = Journal(ctx, op_id)
        except (OSError, O.Unsafe, UnicodeDecodeError) as e:
            log(f"ERROR: ジャーナルを使用できないため、何もしません: {e}")
            return EXIT_REFUSED

        # 中断からの復旧
        trash_parents = [ctx.log_parent, ctx.blender_gens, ctx.unity_dir]
        problems = recover(ctx, journal, trash_parents)
        for p in problems:
            log(f"WARNING: {p}")
        if STOP["signal"]:
            return EXIT_INTERRUPTED

        plans = collect_plans(ctx, modules)
        count = adopt_count = 0
        total = 0
        aborted = False
        for seq, (m, a) in enumerate(plans, start=1):
            if STOP["signal"]:
                out("skip", a.category, a.path, a.dest_name or "-", a.size, "skipped", f"{STOP['signal']} により中断")
                continue
            if aborted:
                out("skip", a.category, a.path, a.dest_name or "-", a.size, "skipped", "異常を検出したため以降を中止")
                continue
            if a.op == "delete" and (count + 1 > max_count or total + a.size > max_bytes):
                out("skip", a.category, a.path, "-", a.size, "skipped", f"1 回の上限（{max_count} 件・{max_bytes} バイト）を超えるため実行しません")
                continue
            if a.op == "adopt" and adopt_count + 1 > max_adopt:
                out("skip", a.category, a.path, a.dest_name, a.size, "skipped", f"1 回の回収の上限（{max_adopt} 件）を超えるため実行しません")
                continue
            try:
                result, detail = execute(ctx, journal, m, a, seq)
            except InterruptedError:
                result, detail = "interrupted", "ごみ箱の中の削除の途中で中断しました（次回の --apply で再開します）"
            except Exception as e:   # noqa: BLE001  フェイルセーフ: 以降の操作をすべてやめる
                result, detail = "error", f"予期しないエラーのため中止しました: {e!r}"
                aborted = True
                try:
                    journal.write("error", a.category, a.path, "-", "-", "-", "-", repr(e))
                except OSError:
                    pass
            if result == "deleted":
                count += 1
                total += a.size
            elif result == "adopted":
                adopt_count += 1
            elif result == "quarantined":
                aborted = True
            out("apply", a.category, a.path, a.dest_name or "-", a.size, result, detail)
        sys.stdout.write(f"# summary\tdeleted {count}（{total} バイト）\tadopted {adopt_count}\tplanned {len(plans)}\n")
        if STOP["signal"]:
            return EXIT_INTERRUPTED
        return EXIT_ABORTED if aborted else EXIT_OK
    finally:
        if journal is not None:
            journal.close()
        for fd in locks:
            os.close(fd)


if __name__ == "__main__":
    if sys.argv[1:] != ["--apply"]:
        sys.stderr.write("retention_apply.py は prune_outputs.sh --apply から実行してください\n")
        sys.exit(EXIT_USAGE)
    sys.exit(main())
