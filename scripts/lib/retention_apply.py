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
JOURNAL_HEADER = ("#cc-muse retention journal v1\ttime\top_id\tevent\tcategory\tsource\ttarget\tdev\tino\tsize_bytes\t"
                  "manifest_sha256\tdetail")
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
#   ジャーナルの文字列は削除の権限として信用しない: 読み込み時に全行を厳格に検証し（event・category・op_id・source・target・
#   dev・ino・中身の一覧の SHA256・同じ target の記録の順序）、1 行でも不正なら復旧・削除・回収をすべて行わない。
#   source・target は分類ごとの固定の親の直下の、決まった形の名前だけを受け付ける（ごみ箱は <固定の親>/.cc-muse-trash/<op_id>.<seq>.<元の名前>）
# ----------------------------------------------------------------------------
JOURNAL_COLUMNS = 11
EV_DELETE = ("planned", "trashed", "deleted", "restored", "quarantined", "abandoned")
EV_ADOPT = ("planned_adopt", "adopted", "abandoned", "restored", "quarantined")
NEXT_EVENTS = {          # 同じ target の記録の順序（最初は planned・planned_adopt）
    None: {"planned", "planned_adopt"},
    "planned": {"trashed", "restored", "quarantined", "abandoned"},
    "trashed": {"deleted", "quarantined"},
    "planned_adopt": {"adopted", "abandoned", "restored", "quarantined"},
}
FINAL_EVENTS = {"deleted", "restored", "quarantined", "abandoned", "adopted"}
HEX64 = R.HEX64_RE
SEQ_RE = R.re.compile(r"^[0-9]{1,9}$")
MANIFESTS_DIR = "retention-manifests"


def category_parent(ctx, cat):
    return {"log": ctx.log_parent, "blender_generation": ctx.blender_gens, "zip_tmp": ctx.unity_dir,
            "zip_previous_tmp": ctx.unity_dir}.get(cat)


def source_name_ok(ctx, cat, name):
    zb = ctx.zip_base
    if cat == "log":
        return bool(R.RUN_ID_RE.match(name))
    if cat == "blender_generation":
        return bool(R.GEN_NAME_RE.match(name)) and not name.startswith("legacy-")
    if cat == "zip_tmp":
        return name == f".{zb}.tmp" or (name.startswith(f".{zb}.tmp.") and bool(R.RUN_ID_RE.match(name[len(f".{zb}.tmp."):])))
    if cat == "zip_previous_tmp":
        p = f".{zb}.previous.tmp."
        return name.startswith(p) and bool(R.RUN_ID_RE.match(name[len(p):]))
    if cat == "blender_staging":
        p = ctx.blender_staging_prefix
        return name.startswith(p) and bool(R.RUN_ID_RE.match(name[len(p):]))
    return False


def clean_path(p):
    return (p.startswith("/") and not p.endswith("/") and "\\" not in p
            and not any(c in ("", ".", "..") for c in p.split("/")[1:]))


def trash_target(ctx, cat, op_id, seq, source_name):
    return os.path.join(category_parent(ctx, cat), O.TRASH_NAME, f"{op_id}.{seq}.{source_name}")


def validate_row(ctx, c):
    """ジャーナルの 1 行の検証。不正なら理由を返す"""
    if len(c) != JOURNAL_COLUMNS:
        return f"列数が {JOURNAL_COLUMNS} ではありません"
    t, op, ev, cat, src, tgt, dev, ino, size, mhash, _detail = c
    if not R.TIME_RE.match(t):
        return "time の形式が不正です"
    if not R.RUN_ID_RE.match(op):
        return "op_id の形式が不正です"
    if ev == "error":
        return "" if tgt == "-" and cat in ("log", "blender_generation", "zip_tmp", "zip_previous_tmp", "blender_staging") else "error の記録が不正です"
    if cat in ("log", "blender_generation", "zip_tmp", "zip_previous_tmp"):
        if ev not in EV_DELETE:
            return f"分類 {cat} に event {ev} はありません"
        parent = category_parent(ctx, cat)
        if not clean_path(src) or os.path.dirname(src) != parent or not source_name_ok(ctx, cat, os.path.basename(src)):
            return "source が分類の固定の親の直下の想定の名前ではありません"
        tname = os.path.basename(tgt)
        if not clean_path(tgt) or os.path.dirname(tgt) != os.path.join(parent, O.TRASH_NAME):
            return "target がその分類の固定の親のごみ箱の直下ではありません"
        orig_op, _, rest = tname.partition(".")
        seq, _, name = rest.partition(".")
        if not R.RUN_ID_RE.match(orig_op) or not SEQ_RE.match(seq) or name != os.path.basename(src):
            return "target の名前が <op_id>.<seq>.<元の名前> ではありません"
        if ev == "planned" and orig_op != op:
            return "planned の target の op_id がこの記録の op_id と一致しません"
    elif cat == "blender_staging":
        if ev not in EV_ADOPT:
            return f"分類 {cat} に event {ev} はありません"
        if not clean_path(src) or os.path.dirname(src) != ctx.blender_parent or not source_name_ok(ctx, cat, os.path.basename(src)):
            return "source が staging の想定の場所・名前ではありません"
        if not clean_path(tgt) or os.path.dirname(tgt) != ctx.blender_gens or not R.RUN_ID_RE.match(os.path.basename(tgt)):
            return "target が generations の直下の実行 ID の名前ではありません"
    else:
        return f"分類が不正です（{cat}）"
    need_id = ev in ("planned", "trashed", "planned_adopt", "adopted")
    for v in (dev, ino):
        if not (v.isdigit() or (v == "-" and not need_id)):
            return "dev・ino の形式が不正です"
    if not (size.isdigit() or size == "-"):
        return "size_bytes の形式が不正です"
    if ev in ("planned", "trashed"):
        if not HEX64.match(mhash):
            return "中身の一覧の SHA256 がありません"
    elif mhash != "-" and not HEX64.match(mhash):
        return "中身の一覧の SHA256 の形式が不正です"
    return ""


class Journal:
    def __init__(self, ctx, op_id):
        self.ctx = ctx
        self.op_id = op_id
        self.path = os.path.join(ctx.state_dir, JOURNAL_NAME)
        self.records = []
        self.last = {}           # target → 最後の記録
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
                    why = validate_row(ctx, c)
                    if not why and c[2] != "error":
                        prev = self.last.get(c[5])
                        if c[2] not in NEXT_EVENTS.get(prev[2] if prev else None, set()):
                            why = f"同じ target の記録の順序が不正です（{prev[2] if prev else 'なし'} → {c[2]}）"
                        elif prev and (prev[3] != c[3] or prev[4] != c[4]):
                            why = "同じ target の記録で分類・source が異なります"
                        elif prev and c[7] != "-" and prev[7] != "-" and (c[6], c[7]) != (prev[6], prev[7]):
                            why = "同じ target の記録で dev・ino が異なります"
                    if why:
                        raise O.Unsafe(f"ジャーナルの行 {n} が不正です（{why}）。復旧・削除・回収をすべて行いません: {self.path}")
                    self.records.append(c)
                    if c[2] != "error":
                        self.last[c[5]] = c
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

    def write(self, event, category, source, target, dev="-", ino="-", size="-", mhash="-", detail="-"):
        cols = [time.strftime("%Y-%m-%dT%H:%M:%S%z"), self.op_id, event, category, source, target or "-",
                str(dev), str(ino), str(size), mhash or "-", detail or "-"]
        cols = [R.esc(c) for c in cols]
        if event != "error":
            why = validate_row(self.ctx, cols)
            if why:
                raise O.Unsafe(f"ジャーナルに書く記録が不正です（{why}）")
        if test_fault("journal_write:" + event):
            raise OSError(errno.EIO, f"テスト用の失敗点（journal_write:{event}）")
        os.write(self.fd, ("\t".join(cols) + "\n").encode())
        os.fsync(self.fd)
        self.records.append(cols)
        if event != "error":
            self.last[cols[5]] = cols

    def close(self):
        os.close(self.fd)


# ----------------------------------------------------------------------------
# 中身の一覧（manifest）の記録。移動の前に状態ディレクトリの retention-manifests/<op_id>.<seq>.tsv に書き、その SHA256 をジャーナルに記録する。
# 削除は、この記録と一致する項目（種類・dev・inode・所有者、ファイルはサイズ・mtime・リンク数 1）だけを行う
# ----------------------------------------------------------------------------
MANIFEST_HEADER = "#cc-muse retention manifest v1\trelpath\ttype\tsize\tdev\tino\tuid\tmtime_ns"


def tree_record(top_st, manifest):
    """"." を最上位の項目として、中身の一覧（manifest_at の結果）と合わせた辞書 relpath → (type, size, dev, ino, uid, mtime_ns)"""
    rec = {".": (O.ftype_of(top_st), top_st.st_size if stat.S_ISREG(top_st.st_mode) else 0, top_st.st_dev,
                 top_st.st_ino, top_st.st_uid, top_st.st_mtime_ns)}
    for rel, t, size, dev, ino, uid, mt in manifest or ():
        rec[rel] = (t, size, dev, ino, uid, mt)
    return rec


def manifest_bytes(rec):
    lines = [MANIFEST_HEADER]
    for rel in sorted(rec):
        t, size, dev, ino, uid, mt = rec[rel]
        lines.append("\t".join([R.esc(rel), t, str(size), str(dev), str(ino), str(uid), str(mt)]))
    return ("\n".join(lines) + "\n").encode()


def open_manifests_dir(ctx, create):
    sfd = O.open_fixed_dir(ctx.state_dir)
    try:
        st = O.lstat_at(sfd, MANIFESTS_DIR)
        if st is None:
            if not create:
                return None
            old = os.umask(0o077)
            try:
                os.mkdir(MANIFESTS_DIR, 0o700, dir_fd=sfd)
            finally:
                os.umask(old)
            os.fsync(sfd)
            st = O.lstat_at(sfd, MANIFESTS_DIR)
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != R.EUID or (st.st_mode & 0o077):
            raise O.Unsafe(f"中身の一覧の置き場が通常のディレクトリ（0700・実行ユーザーの所有）ではありません: {ctx.state_dir}/{MANIFESTS_DIR}")
        return O.open_dir_at(sfd, MANIFESTS_DIR)
    finally:
        os.close(sfd)


def write_manifest(ctx, name, rec):
    data = manifest_bytes(rec)
    mfd = open_manifests_dir(ctx, True)
    try:
        fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=mfd)
        try:
            os.write(fd, data)
            os.fsync(fd)
        finally:
            os.close(fd)
        os.fsync(mfd)
    finally:
        os.close(mfd)
    return R.hashlib.sha256(data).hexdigest()


def read_manifest(ctx, name, want_sha):
    """記録した中身の一覧を読む（SHA256 がジャーナルと一致する場合だけ）。読めない・一致しなければ None"""
    try:
        mfd = open_manifests_dir(ctx, False)
    except (OSError, O.Unsafe):
        return None
    if mfd is None:
        return None
    try:
        data = O.read_small_at(mfd, name, JOURNAL_MAX_BYTES)
    except (OSError, O.Unsafe):
        return None
    finally:
        os.close(mfd)
    if R.hashlib.sha256(data).hexdigest() != want_sha:
        return None
    rec = {}
    lines = data.decode("utf-8", "replace").split("\n")
    if lines[0] != MANIFEST_HEADER:
        return None
    for line in lines[1:]:
        if not line:
            continue
        c = line.split("\t")
        if len(c) != 7 or not all(x.lstrip("-").isdigit() for x in c[2:]):
            return None
        rec[c[0]] = (c[1], int(c[2]), int(c[3]), int(c[4]), int(c[5]), int(c[6]))
    return rec if "." in rec else None


def remove_manifest(ctx, name):
    try:
        mfd = open_manifests_dir(ctx, False)
        if mfd is not None:
            try:
                st = O.lstat_at(mfd, name)
                if st is not None and stat.S_ISREG(st.st_mode) and st.st_uid == R.EUID:
                    os.unlink(name, dir_fd=mfd)
            finally:
                os.close(mfd)
    except (OSError, O.Unsafe):
        pass   # 残っても害はない（次回以降も参照しない）


# ----------------------------------------------------------------------------
# ごみ箱と、記録と照合しながらの削除
# ----------------------------------------------------------------------------
def open_trash(parent_fd, parent_path, create=True):
    pst = os.fstat(parent_fd)
    st = O.lstat_at(parent_fd, O.TRASH_NAME)
    if st is None:
        if not create:
            return None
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


def remove_verified(dirfd, name, rec, rel="."):
    """dirfd の中の name を、記録（rec）と一致する項目だけ削除する。戻り値: 削除しなかった想定外の項目（相対パス）の一覧。
    記録にない項目・種類・dev・inode・所有者（ファイルはサイズ・mtime・リンク数 1）が一致しない項目は削除せず、
    その項目を含むディレクトリも残す。シンボリックリンクは辿らずにリンク自体を削除する"""
    O.check_name(name)
    st = O.lstat_at(dirfd, name)
    if st is None:
        return []                      # 削除済み（中断の前に削除した部分）
    e = rec.get(rel)
    t = O.ftype_of(st)
    if e is None or e[0] != t or (e[2], e[3], e[4]) != (st.st_dev, st.st_ino, st.st_uid):
        return [rel]
    if t == "file" and ((e[1], e[5]) != (st.st_size, st.st_mtime_ns) or st.st_nlink != 1):
        return [rel]
    if t == "dir":
        cfd = os.open(name, O.O_DIR, dir_fd=dirfd)
        bad = []
        try:
            if (os.fstat(cfd).st_dev, os.fstat(cfd).st_ino) != (st.st_dev, st.st_ino):
                return [rel]
            for child in O.list_at(cfd):
                if STOP["signal"]:
                    raise InterruptedError()
                if test_fault("remove_child"):
                    raise OSError(errno.EIO, "テスト用の失敗点（remove_child）")
                test_pause("remove_child")
                bad += remove_verified(cfd, child, rec, child if rel == "." else rel + "/" + child)
            if not bad:
                # 一覧の取得の後に追加されたもの（記録にない項目）が残っていれば、削除せずに想定外として残す
                bad += [(child if rel == "." else rel + "/" + child) for child in O.list_at(cfd)]
        finally:
            os.close(cfd)
        if not bad:
            try:
                os.rmdir(name, dir_fd=dirfd)
            except OSError as e:
                if e.errno in (errno.ENOTEMPTY, errno.EEXIST):
                    return [rel + "（削除の直前に項目が追加されました）"]
                raise
        return bad
    os.unlink(name, dir_fd=dirfd)
    return []


def protected_idents(ctx):
    """削除してはならないものの (dev, inode)（ごみ箱の中の項目と重ならないことの確認用）"""
    s = set()
    for p in (ctx.history_file, ctx.run_state_file, ctx.state_dir, os.path.join(ctx.state_dir, JOURNAL_NAME),
              os.path.join(ctx.state_dir, MANIFESTS_DIR), os.path.join(ctx.state_dir, "state-backups"),
              os.path.join(ctx.state_dir, "license-restore"), ctx.log_parent, ctx.blender_gens, ctx.blender_out,
              ctx.blender_parent, ctx.unity_dir, ctx.zip_path, os.path.join(ctx.unity_dir, f".{ctx.zip_base}.previous"),
              os.path.join(ctx.unity_dir, "sample-house-webgl"), os.path.join(ctx.unity_dir, ".sample-house-webgl.staging"),
              os.path.join(ctx.unity_dir, ".sample-house-webgl.previous")):
        st = R.lstat_or_none(p)
        if st is not None:
            s.add((st.st_dev, st.st_ino))
    return s


# ----------------------------------------------------------------------------
# 中断からの復旧（ジャーナルとごみ箱の照合）
#   疑わしいもの（記録と一致しない・記録が読めない・中身が追加・変更された）は削除も移動もせず、以降の操作をすべて止める（fatal）
# ----------------------------------------------------------------------------
def recover(ctx, journal, trash_parents):
    """戻り値: (問題の一覧, fatal)。fatal なら新しい操作を行わない"""
    problems, fatal = [], False
    prot = protected_idents(ctx)

    def stop(msg, cat, src, tgt, result="untouched"):
        nonlocal fatal
        fatal = True
        problems.append(msg)
        out("recovered", cat, src, tgt, "-", result, msg)

    for tgt, c in sorted(journal.last.items()):
        ev, cat, src, dev, ino, mhash = c[2], c[3], c[4], c[6], c[7], c[9]
        if ev in FINAL_EVENTS and ev != "quarantined":
            continue
        if validate_row(ctx, c):          # 念のため（読み込み時に検証済み）
            stop("ジャーナルの記録が不正です", cat, src, tgt)
            continue
        tparent, tname = os.path.dirname(tgt), os.path.basename(tgt)
        sparent, sname = os.path.dirname(src), os.path.basename(src)
        try:
            pfd = O.open_fixed_dir(os.path.dirname(tparent) if cat != "blender_staging" else tparent)
        except OSError:
            if ev != "quarantined":
                stop(f"移動先の親を開けません（触れません）: {tgt}", cat, src, tgt)
            continue
        tfd = None
        try:
            if cat == "blender_staging":
                tfd, owns = pfd, False
            else:
                tfd = open_trash(pfd, os.path.dirname(tparent), create=False)
                owns = True
            tst = O.lstat_at(tfd, tname) if tfd is not None else None
            if ev == "quarantined":
                if tst is not None:
                    stop(f"前回、確認が必要なため残したものがあります（手動で確認してください）: {tgt}", cat, src, tgt)
                continue
            if ev == "planned_adopt":
                if tst is not None and (str(tst.st_dev), str(tst.st_ino)) == (dev, ino):
                    journal.write("adopted", cat, src, tgt, tst.st_dev, tst.st_ino, "-", "-", "中断後の照合で移動済みを確認")
                    out("recovered", cat, src, tgt, "-", "adopted", "中断後の照合: 回収は完了していました")
                elif tst is None:
                    journal.write("abandoned", cat, src, tgt, dev, ino, "-", "-", "中断後の照合: 移動していません")
                    out("recovered", cat, src, tgt, "-", "abandoned", "中断後の照合: 回収は行われていませんでした（元の場所のまま）")
                else:
                    stop(f"回収先にあるものが記録と一致しません（触れません）: {tgt}", cat, src, tgt)
                continue
            if tst is None:
                if ev == "planned":
                    journal.write("abandoned", cat, src, tgt, dev, ino, "-", mhash, "中断後の照合: ごみ箱に移していません")
                    out("recovered", cat, src, tgt, "-", "abandoned", "中断後の照合: 削除は行われていませんでした（元の場所のまま）")
                else:
                    journal.write("deleted", cat, src, tgt, dev, ino, "-", mhash, "中断後の照合: 削除済みを確認")
                    remove_manifest(ctx, tname)
                    out("recovered", cat, src, tgt, "-", "deleted", "中断後の照合: 削除は完了していました")
                continue
            if ((str(tst.st_dev), str(tst.st_ino)) != (dev, ino) or tst.st_uid != R.EUID
                    or (tst.st_dev, tst.st_ino) in prot):
                stop(f"ごみ箱の項目がジャーナルの記録（dev・inode・所有者）と一致しないため触れません: {tgt}", cat, src, tgt)
                continue
            rec = read_manifest(ctx, tname, mhash)
            if rec is None:
                stop(f"中身の一覧の記録を読めない、または SHA256 が一致しないため触れません: {tgt}", cat, src, tgt)
                continue
            if ev == "planned":
                # 移動後の照合の前に止まった → 中身が記録と完全に一致する場合だけ元の場所に戻す
                cur = tree_record(tst, manifest_of(tfd, tname, O.ftype_of(tst)))
                if cur != rec:
                    journal.write("quarantined", cat, src, tgt, tst.st_dev, tst.st_ino, "-", mhash, "中断後の照合: 中身が記録と異なる")
                    stop(f"ごみ箱の中身が記録と異なるため残しました（手動で確認してください）: {tgt}", cat, src, tgt, "quarantined")
                    continue
                sfd = O.open_fixed_dir(sparent)
                try:
                    if O.lstat_at(sfd, sname) is None:
                        renameat2(tfd, tname, sfd, sname, RENAME_NOREPLACE)
                        os.fsync(sfd)
                        os.fsync(tfd)
                        journal.write("restored", cat, src, tgt, tst.st_dev, tst.st_ino, "-", mhash, "中断後の照合: 移動後の照合の前に止まったため元に戻した")
                        remove_manifest(ctx, tname)
                        out("recovered", cat, src, tgt, "-", "restored", "中断後の照合: 照合の前に止まったため元の場所に戻しました")
                    else:
                        journal.write("quarantined", cat, src, tgt, tst.st_dev, tst.st_ino, "-", mhash, "元の場所が使われている")
                        stop(f"元の場所が使われているため、ごみ箱に残しました（手動で確認してください）: {tgt}", cat, src, tgt, "quarantined")
                finally:
                    os.close(sfd)
                continue
            # trashed: 記録と一致する項目だけ削除を再開する
            bad = remove_verified(tfd, tname, rec)
            os.fsync(tfd)
            if bad:
                journal.write("quarantined", cat, src, tgt, tst.st_dev, tst.st_ino, "-", mhash,
                              "記録にない・変更された項目: " + ", ".join(bad[:5]))
                stop(f"ごみ箱の中に記録にない・変更された項目があるため、それを残して止めました（{', '.join(bad[:5])}）: {tgt}",
                     cat, src, tgt, "quarantined")
                continue
            journal.write("deleted", cat, src, tgt, tst.st_dev, tst.st_ino, "-", mhash, "中断後に削除を再開して完了")
            remove_manifest(ctx, tname)
            out("recovered", cat, src, tgt, "-", "deleted", "中断後の照合: 記録と一致する項目の削除を再開して完了しました")
        finally:
            if tfd is not None and tfd != pfd:
                os.close(tfd)
            os.close(pfd)
    # ジャーナルにないごみ箱の項目（触れない。止める）
    for parent in trash_parents:
        try:
            pfd = O.open_fixed_dir(parent)
        except OSError:
            continue
        try:
            tfd = open_trash(pfd, parent, create=False)
            if tfd is None:
                continue
            try:
                for n in O.list_at(tfd):
                    p = os.path.join(parent, O.TRASH_NAME, n)
                    if p not in journal.last:
                        fatal = True
                        problems.append(f"ジャーナルにないごみ箱の項目があります（触れません。手動で確認してください）: {p}")
            finally:
                os.close(tfd)
        except O.Unsafe as e:
            fatal = True
            problems.append(str(e))
        finally:
            os.close(pfd)
    return problems, fatal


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
        rec = tree_record(st, m1)
        test_pause("before_rename")
        mhash = "-"
        if action.op == "delete":
            trash_fd = open_trash(parent_fd, action.parent)
            tname = f"{journal.op_id}.{seq}.{action.name}"
            target = os.path.join(action.parent, O.TRASH_NAME, tname)
            dst_fd, dst_name = trash_fd, tname
            mhash = write_manifest(ctx, tname, rec)     # 移動の前に中身の一覧を記録する（削除の照合に使う）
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
                      st.st_dev, st.st_ino, action.size, mhash, action.reason)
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
                journal.write("restored", action.category, action.path, target, nst.st_dev, nst.st_ino, "-", mhash,
                              "移動後の照合で不一致のため元に戻した")
                if action.op == "delete":
                    remove_manifest(ctx, dst_name)
                return "restored", "移動したものが再判定したものと一致しないため、元の場所に戻しました"
            journal.write("quarantined", action.category, action.path, target, "-", "-", "-", mhash, "移動後の照合で不一致")
            return "quarantined", "移動したものが再判定したものと一致しません。元の場所が使われているため、移動先に残しました（削除しません）"
        if action.op == "adopt":
            journal.write("adopted", action.category, action.path, target, nst.st_dev, nst.st_ino, action.size)
            return "adopted", f"回収しました: {target}"
        journal.write("trashed", action.category, action.path, target, nst.st_dev, nst.st_ino, action.size, mhash)
        test_pause("after_trashed")
        bad = remove_verified(trash_fd, dst_name, rec)
        os.fsync(trash_fd)
        if bad:
            journal.write("quarantined", action.category, action.path, target, nst.st_dev, nst.st_ino, "-", mhash,
                          "記録にない・変更された項目: " + ", ".join(bad[:5]))
            return "quarantined", f"ごみ箱の中に記録にない・変更された項目があるため、それを残して止めました: {', '.join(bad[:5])}"
        journal.write("deleted", action.category, action.path, target, nst.st_dev, nst.st_ino, action.size, mhash)
        remove_manifest(ctx, dst_name)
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
        problems, fatal = recover(ctx, journal, trash_parents)
        for p in problems:
            log(f"WARNING: {p}")
        if STOP["signal"]:
            return EXIT_INTERRUPTED
        if fatal:
            log("ERROR: 中断からの復旧で確認が必要なものがあるため、新しい削除・回収は行いません（ごみ箱とジャーナルを手動で確認してください）")
            return EXIT_ABORTED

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
                    journal.write("error", a.category, a.path, "-", "-", "-", "-", "-", repr(e))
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
