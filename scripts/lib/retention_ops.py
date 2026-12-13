# 保持管理の apply（STEP 10-3e-3）の共通 API。判定の担当モジュール（retention_logs・retention_generations・
# retention_ziptmp・retention_staging）と、実行の担当（retention_apply）が共有する型と、fd 基準の読み取りの部品。
#
# このモジュール自身は読み取りだけを行う（作成・変更・削除・rename をしない）。変更を伴う操作は retention_apply だけが行う。
#
# ---------------------------------------------------------------------------------------------------------------
# 担当モジュールの契約（各モジュールは次の 3 つを公開する）
#
#   CATEGORY: str
#       分類名（"log" / "blender_generation" / "zip_tmp"・"zip_previous_tmp" / "blender_staging"）
#
#   plan(ctx: Ctx) -> list[Action]
#       読み取りだけで、実行してよい操作（削除・回収）の一覧を返す。判定に必要な条件をすべて満たすものだけを返し、
#       判定できないもの・少しでも疑わしいものは返さない（保護側）。返す順序は決定的にする（パスの順など）。
#       各 Action には、判定時の同一性（ident）と、ディレクトリなら中身の一覧（manifest_at の結果）を入れる。
#
#   recheck(ctx: Ctx, action: Action, parent_fd: int) -> str | None
#       ロックの保持中、操作の直前に呼ばれる。parent_fd は action.parent を O_NOFOLLOW で辿って開いたディレクトリ。
#       次をすべて行い、まだ実行してよければ None、そうでなければ理由（日本語）を返す:
#         1. lstat_at(parent_fd, action.name) の同一性が action.ident と same_object であること
#         2. 判定の全体をやり直すこと（履歴・状態ファイル・目印・SHA256・内容構成・経過日数・保護の条件など。
#            計画の時点の結果を信用しない）。内容は parent_fd からの相対（open_dir_at・sha256_at・read_small_at）で読む
#         3. ディレクトリなら manifest_at(...) が action.manifest と一致すること
#       例外を投げた場合は、実行側が「実行しない」として扱う（フェイルセーフ）。
#
# 実行側（retention_apply）は recheck の後に、削除はごみ箱（同じ親の .cc-muse-trash/）への renameat2(RENAME_NOREPLACE)、
# 回収は移動先への renameat2(RENAME_NOREPLACE) を行い、移動後の同一性・中身の一覧を再確認する。
# ---------------------------------------------------------------------------------------------------------------
import errno
import hashlib
import os
import stat
from dataclasses import dataclass, field

import retention as R

O_DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
O_FILE = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | getattr(os, "O_NONBLOCK", 0)
TRASH_NAME = ".cc-muse-trash"
MANIFEST_MAX_DEPTH = 8
MANIFEST_MAX_ENTRIES = 100000


class Unsafe(Exception):
    """判定・操作を続けられない（保護側に倒す）"""


@dataclass(frozen=True)
class Ident:
    dev: int
    ino: int
    uid: int
    ftype: str          # "dir" / "file" / "symlink" / "special"
    nlink: int
    size: int
    mtime_ns: int
    ctime_ns: int


def ftype_of(st):
    m = st.st_mode
    if stat.S_ISLNK(m):
        return "symlink"
    if stat.S_ISDIR(m):
        return "dir"
    if stat.S_ISREG(m):
        return "file"
    return "special"


def ident_of(st):
    return Ident(st.st_dev, st.st_ino, st.st_uid, ftype_of(st), st.st_nlink, st.st_size, st.st_mtime_ns, st.st_ctime_ns)


def same_object(a, b):
    """同じファイル・ディレクトリか（dev・inode・所有者・種類）。nlink・時刻は比べない（ディレクトリの nlink は中身で変わる）"""
    return a is not None and b is not None and (a.dev, a.ino, a.uid, a.ftype) == (b.dev, b.ino, b.uid, b.ftype)


@dataclass
class Action:
    op: str                       # "delete" / "adopt"
    category: str
    parent: str                   # 対象を含むディレクトリ（固定のパス。絶対パス）
    name: str                     # parent の中の名前（/ を含まない）
    ident: Ident
    manifest: tuple | None        # ディレクトリの中身の一覧（manifest_at）。ファイルは None
    size: int                     # 中の通常のファイルの合計（報告・上限の計算用）
    reason: str                   # 判定の理由（日本語）
    dest_parent: str | None = None    # adopt の移動先のディレクトリ
    dest_name: str | None = None      # adopt の移動先の名前
    extra: dict = field(default_factory=dict)   # 担当モジュールが recheck で使う追加情報（任意）

    @property
    def path(self):
        return os.path.join(self.parent, self.name)


@dataclass
class Ctx:
    now: int
    euid: int
    test_root: str
    # 固定のパス（retention と同じ。外部から指定できない）
    log_parent: str = R.LOG_PARENT
    state_dir: str = R.STATE_DIR
    history_file: str = R.HISTORY_FILE
    run_state_file: str = R.RUN_STATE_FILE
    blender_out: str = R.BLENDER_OUT
    blender_parent: str = R.BLENDER_PARENT
    blender_gens: str = R.BLENDER_GENS
    blender_staging_prefix: str = R.BLENDER_STAGING_PREFIX
    unity_dir: str = R.UNITY_DIR
    zip_path: str = R.ZIP_PATH
    zip_base: str = R.ZIP_BASE


def make_ctx():
    return Ctx(now=R.NOW, euid=R.EUID, test_root=R.TEST_ROOT)


# ----------------------------------------------------------------------------
# fd 基準の読み取り（シンボリックリンクを辿らない）
# ----------------------------------------------------------------------------
def check_name(name):
    if not name or name in (".", "..") or "/" in name or "\0" in name:
        raise Unsafe(f"名前が不正です: {name!r}")


def open_fixed_dir(path):
    """絶対パスを / から 1 要素ずつ O_NOFOLLOW で辿って開く（途中にシンボリックリンクがあれば失敗する）"""
    if not path.startswith("/") or path.endswith("/") or any(c in ("", ".", "..") for c in path.split("/")[1:]):
        raise Unsafe(f"固定のパスとして不正です: {path}")
    fd = os.open("/", O_DIR)
    try:
        for comp in path.split("/")[1:]:
            nfd = os.open(comp, O_DIR, dir_fd=fd)
            os.close(fd)
            fd = nfd
        return fd
    except OSError:
        os.close(fd)
        raise


def open_dir_at(parent_fd, name):
    check_name(name)
    return os.open(name, O_DIR, dir_fd=parent_fd)


def lstat_at(parent_fd, name):
    check_name(name)
    try:
        return os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except FileNotFoundError:
        return None


def ident_at(parent_fd, name):
    st = lstat_at(parent_fd, name)
    return None if st is None else ident_of(st)


def list_at(dirfd):
    """ディレクトリの名前の一覧（並べ替え済み）"""
    return sorted(os.listdir(dirfd))


def _open_file_at(dirfd, name):
    check_name(name)
    fd = os.open(name, O_FILE, dir_fd=dirfd)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise Unsafe(f"通常のファイルではありません: {name}")
    return fd


def read_small_at(dirfd, name, max_bytes):
    fd = _open_file_at(dirfd, name)
    try:
        chunks, n = [], 0
        while True:
            b = os.read(fd, 1 << 16)
            if not b:
                break
            n += len(b)
            if n > max_bytes:
                raise Unsafe(f"大きすぎます: {name}")
            chunks.append(b)
        return b"".join(chunks)
    finally:
        os.close(fd)


def sha256_at(dirfd, name):
    fd = _open_file_at(dirfd, name)
    try:
        h = hashlib.sha256()
        while True:
            b = os.read(fd, 1 << 20)
            if not b:
                break
            h.update(b)
        return h.hexdigest()
    finally:
        os.close(fd)


def manifest_at(dirfd, max_depth=MANIFEST_MAX_DEPTH, max_entries=MANIFEST_MAX_ENTRIES):
    """ディレクトリの中身の一覧（再帰。シンボリックリンクは辿らずに項目として記録する）。
    各項目: (相対パス, 種類, サイズ, dev, inode, 所有者, mtime_ns)。並べ替え済みの tuple を返す。
    深さ・件数の上限を超えたら Unsafe"""
    out = []

    def rec(fd, prefix, depth):
        for name in list_at(fd):
            st = os.stat(name, dir_fd=fd, follow_symlinks=False)
            t = ftype_of(st)
            rel = prefix + name
            out.append((rel, t, st.st_size if t == "file" else 0, st.st_dev, st.st_ino, st.st_uid, st.st_mtime_ns))
            if len(out) > max_entries:
                raise Unsafe("項目が多すぎます")
            if t == "dir":
                if depth + 1 > max_depth:
                    raise Unsafe(f"階層が深すぎます: {rel}")
                cfd = os.open(name, O_DIR, dir_fd=fd)
                try:
                    rec(cfd, rel + "/", depth + 1)
                finally:
                    os.close(cfd)

    rec(dirfd, "", 0)
    return tuple(sorted(out))


def manifest_size(manifest):
    return sum(e[2] for e in manifest or ())


def manifest_problems(manifest, dev, euid):
    """中身の一覧の問題（シンボリックリンク・特殊ファイル・別のファイルシステム・他の所有者）。なければ空の一覧"""
    probs = []
    for rel, t, _size, d, _ino, uid, _m in manifest or ():
        if t == "symlink":
            probs.append(f"シンボリックリンクがあります: {rel}")
        elif t == "special":
            probs.append(f"特殊ファイルがあります: {rel}")
        if d != dev:
            probs.append(f"別のファイルシステムの項目があります: {rel}")
        if uid != euid:
            probs.append(f"所有者が実行ユーザーではない項目があります: {rel}")
    return probs


def errno_name(e):
    return errno.errorcode.get(getattr(e, "errno", 0) or 0, "?")
