#!/usr/bin/env python3
# ログ・成果物の保持管理の判定と報告（STEP 10-3e-2）。読み取り専用。
#
#   使い方は scripts/prune_outputs.sh を参照（このファイルは prune_outputs.sh から python3 -I -B で実行する）。
#   python3 retention.py --mode report|dry-run
#
#   このプログラムは、ファイル・ディレクトリを作成・変更・削除・移動しない（unlink・rename・rmtree・mkdir・open の書き込みを使わない）。
#   ただし、読み取り（scandir・read・SHA256 の計算）により、マウントの設定（relatime など）によっては atime（最終アクセス時刻）が更新され得る。
#   ロックを取得しないため、パイプラインの実行中は、複数のファイルを読む間の一貫性（スナップショットとしての一貫性）を保証しない。
#   シンボリックリンクは辿らない（lstat・scandir(follow_symlinks=False)・O_NOFOLLOW）。ロックも取得しない（パイプラインの実行を妨げないため）。
#   対象のディレクトリは /home/hatch の下の固定のパスで、外部から指定できない（テスト用のルートの指定時だけ、その下に置き換える）。
#   判定できない場合は保護側に倒す（削除の候補にしない）。削除の機能（apply）はない。
#
#   標準ライブラリのみ。Python 3.11 以降で動く構文だけを使う（Muse の python3 は 3.12）。
import datetime
import hashlib
import os
import re
import signal
import stat
import sys
import time

# ----------------------------------------------------------------------------
# 保持の条件（暫定値。Muse の容量の実測の後に確定する。README「ログ・成果物の保持管理」）
# ----------------------------------------------------------------------------
LOG_KEEP_NEWEST = 20            # パイプラインのログ: 新しい順にこの件数は常に保護
LOG_MIN_AGE_SEC = 24 * 3600     # 作成からこの時間未満は保護
LOG_SUCCESS_DAYS = 30           # success: この日数以上で候補
LOG_FAILURE_DAYS = 90           # failure・interrupted: この日数以上で候補
LOG_UNRECORDED_DAYS = 30        # 履歴にないログ: この日数以上で候補
GEN_KEEP_NEWEST = 5             # Blender の旧世代: 新しい順にこの世代数は保護
GEN_KEEP_RECENT = 2             # 直前の世代（新しい順にこの世代数）は保護
GEN_MIN_AGE_DAYS = 14           # この日数未満は保護
FUTURE_TOLERANCE_SEC = 300      # 現在時刻よりこれ以上先の日時は「未来日時」として保護

KEEP_MARK = ".cc-muse-keep"
TRASH_NAME = ".cc-muse-trash"     # apply（retention_apply）のごみ箱。各対象の親ディレクトリの中に作る
RUN_ID_RE = re.compile(r"^([0-9]{8})_([0-9]{6})_([0-9]+)$")
GEN_NAME_RE = re.compile(r"^([0-9]{8}_[0-9]{6}_[0-9]+)(\.([2-9]|[1-9][0-9]+))?$")
UUID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
TIME_RE = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[+-][0-9]{4}$")
HEX40_RE = re.compile(r"^[0-9a-f]{40}$")
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
NUM_RE = re.compile(r"^[0-9]+$")
HISTORY_HEADER = ("#version\tevent\trun_id\trecorded_at\tboot_id\tgit_sha\tresult\texit_code\tstep\telapsed_sec\t"
                  "webgl_peak_mib\twebgl_min_avail_mib\twebgl_max_swap_mib\tzip_sha256\tlog_dir\tdetail")
HISTORY_MAX_BYTES = 64 * 1024 * 1024
STATE_MAX_BYTES = 65536
MARKER_MAX_BYTES = 65536
BLENDER_FILES = ("sample_house.blend", "sample_house.fbx", "sample_house.png")
BLENDER_MARKER = ".cc-muse-blender-generation"
WALK_MAX_DEPTH = 4              # ログディレクトリの中の想定の深さ（blender/ など）。これより深いものは想定外の構成
WALK_MAX_ENTRIES = 100000
EUID = os.geteuid()

CATEGORY_LABEL = {
    "log": "パイプラインのログ",
    "blender_generation": "Blender の旧世代",
    "blender_staging": "残留 staging（Blender）",
    "zip_tmp": "残留一時 ZIP",
    "zip_previous_tmp": "残留一時 ZIP（バックアップ用）",
    "fixed": "常時保護",
}
CATEGORY_ORDER = ["log", "blender_generation", "blender_staging", "zip_tmp", "zip_previous_tmp", "fixed"]


def die(msg, code=2):
    sys.stderr.write(f"[retention] ERROR: {msg}\n")
    sys.exit(code)


# ----------------------------------------------------------------------------
# 対象のパス（固定。テスト用のルートの指定時だけ、その下に置き換える）
# ----------------------------------------------------------------------------
def resolve_test_root():
    tr = os.environ.get("CC_MUSE_PIPELINE_TEST_ROOT", "")
    if not tr:
        return ""
    try:
        st = os.lstat(tr)
    except OSError:
        die("CC_MUSE_PIPELINE_TEST_ROOT がテスト用のルートとして不正です")
    if (not tr.startswith("/") or tr == "/" or not stat.S_ISDIR(st.st_mode) or os.path.realpath(tr) != tr
            or not os.path.isfile(os.path.join(tr, ".cc-muse-pipeline-test-root"))):
        die("CC_MUSE_PIPELINE_TEST_ROOT がテスト用のルートとして不正です")
    return tr


TEST_ROOT = resolve_test_root()
HATCH = TEST_ROOT + "/home/hatch"
LOG_ROOT = HATCH + "/workspace/logs/cc-muse"
LOG_PARENT = LOG_ROOT + "/pipeline"
STATE_DIR = HATCH + "/workspace/state/cc-muse"
HISTORY_FILE = STATE_DIR + "/pipeline-history.tsv"
RUN_STATE_FILE = STATE_DIR + "/pipeline-current.state"
BLENDER_OUT = HATCH + "/workspace/output/cc-muse/blender/sample-house"
BLENDER_PARENT = os.path.dirname(BLENDER_OUT)
BLENDER_NAME = os.path.basename(BLENDER_OUT)
BLENDER_GENS = f"{BLENDER_PARENT}/.{BLENDER_NAME}.generations"
BLENDER_STAGING_PREFIX = f".{BLENDER_NAME}.staging."
UNITY_DIR = HATCH + "/workspace/output/cc-muse/unity"
WEBGL_OUT = UNITY_DIR + "/sample-house-webgl"
ZIP_PATH = UNITY_DIR + "/sample-house-webgl.zip"
ZIP_BASE = os.path.basename(ZIP_PATH)


def now_epoch():
    # テスト用のルートの指定時だけ、判定の基準時刻を固定できる（同じ入力に対する判定の安定性の確認用）
    v = os.environ.get("CC_MUSE_RETENTION_TEST_NOW", "")
    if TEST_ROOT and v:
        if not NUM_RE.match(v):
            die("CC_MUSE_RETENTION_TEST_NOW が不正です")
        return int(v)
    return int(time.time())


def test_dev_override(path, st_dev):
    # テスト用: 指定したパス（テスト用のルートからの相対パス）を別のファイルシステムとして扱う（bind mount を使わずに確認するため）
    v = os.environ.get("CC_MUSE_RETENTION_TEST_FOREIGN_DEV", "")
    if TEST_ROOT and v:
        for rel in v.split(","):
            if rel and path == os.path.join(TEST_ROOT, rel):
                return st_dev + 1000003
    return st_dev


NOW = now_epoch()


# ----------------------------------------------------------------------------
# 共通
# ----------------------------------------------------------------------------
def lstat_or_none(p):
    try:
        st = os.lstat(p)
    except FileNotFoundError:
        return None
    return st


def fmt_time(t):
    if t is None:
        return "-"
    return time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(t))


def run_id_epoch(run_id):
    m = RUN_ID_RE.match(run_id)
    if not m:
        return None
    try:
        return int(time.mktime(time.strptime(m.group(1) + m.group(2), "%Y%m%d%H%M%S")))
    except (ValueError, OverflowError):
        return None


def iso_epoch(v):
    if not TIME_RE.match(v):
        return None
    try:
        return int(datetime.datetime.strptime(v, "%Y-%m-%dT%H:%M:%S%z").timestamp())
    except (ValueError, OverflowError):
        return None


def esc(s):
    # TSV の 1 列に入れるため、バックスラッシュ・タブ・改行・制御文字をエスケープする
    s = str(s)
    out = []
    for ch in s:
        o = ord(ch)
        if ch == "\\":
            out.append("\\\\")
        elif ch == "\t":
            out.append("\\t")
        elif ch == "\n":
            out.append("\\n")
        elif o < 0x20 or o == 0x7f:
            out.append(f"\\x{o:02x}")
        else:
            out.append(ch)
    return "".join(out)


def kind_of(st):
    m = st.st_mode
    if stat.S_ISLNK(m):
        return "symlink"
    if stat.S_ISDIR(m):
        return "dir"
    if stat.S_ISREG(m):
        return "file"
    return "special"


class Item:
    def __init__(self, category, path):
        self.category = category
        self.path = path
        self.kind = "-"
        self.size = 0
        self.entries = 0
        self.basis_time = None
        self.basis_source = "-"
        self.history = "-"
        self.decision = "protect"
        self.codes = []
        self.reasons = []

    def add(self, code, reason):
        if code not in self.codes:
            self.codes.append(code)
            self.reasons.append(reason)


def walk(root, root_st, max_depth=WALK_MAX_DEPTH):
    """root（ディレクトリ）の下を、シンボリックリンクを辿らずに調べる（読み取りのみ）。
    戻り値: (合計サイズ, 項目数, 問題の一覧[(code, reason)], 最新の mtime)"""
    total, count, problems, newest = 0, 0, [], root_st.st_mtime
    root_dev = test_dev_override(root, root_st.st_dev)
    stack = [(root, 0)]
    while stack:
        d, depth = stack.pop()
        try:
            with os.scandir(d) as it:
                ents = sorted(it, key=lambda e: e.name)
        except OSError as e:
            problems.append(("unreadable", f"読み取れないディレクトリがあります: {os.path.relpath(d, root)}（{e.strerror}）"))
            continue
        for e in ents:
            p = os.path.join(d, e.name)
            try:
                st = os.lstat(p)
            except OSError as ex:
                problems.append(("unreadable", f"状態を取得できない項目があります: {os.path.relpath(p, root)}（{ex.strerror}）"))
                continue
            count += 1
            if count > WALK_MAX_ENTRIES:
                problems.append(("too_many", f"項目が多すぎます（{WALK_MAX_ENTRIES} 件を超えます）"))
                return total, count, problems, newest
            newest = max(newest, st.st_mtime)
            rel = os.path.relpath(p, root)
            k = kind_of(st)
            if k == "symlink":
                problems.append(("symlink_inside", f"シンボリックリンクがあります: {rel}"))
                continue
            if k == "special":
                problems.append(("special_inside", f"特殊ファイルがあります: {rel}"))
                continue
            if test_dev_override(p, st.st_dev) != root_dev:
                problems.append(("foreign_fs_inside", f"別のファイルシステムの項目があります: {rel}"))
                continue
            if st.st_uid != EUID:
                problems.append(("owner_inside", f"所有者が実行ユーザーではない項目があります: {rel}（UID {st.st_uid}）"))
            if k == "file":
                total += st.st_size
            elif k == "dir":
                if depth + 1 >= max_depth:
                    problems.append(("too_deep", f"想定より深い階層があります: {rel}"))
                    continue
                stack.append((p, depth + 1))
    return total, count, problems, newest


def size_only(path):
    """常時保護・残留の報告用のサイズ（読み取りのみ。シンボリックリンクは辿らない）"""
    st = lstat_or_none(path)
    if st is None:
        return None
    k = kind_of(st)
    if k == "dir":
        total, count, problems, newest = walk(path, st, max_depth=64)
        return k, total, count, problems, newest, st
    return k, (st.st_size if k == "file" else 0), 0, [], st.st_mtime, st


# ----------------------------------------------------------------------------
# 履歴（pipeline-history.tsv）と実行中の状態（pipeline-current.state）の読み取り（読み取りのみ。検証の規則は run_pipeline.sh の validate_history と同じ）
# ----------------------------------------------------------------------------
class HistoryError(Exception):
    pass


def private_file(path, max_bytes):
    st = lstat_or_none(path)
    if st is None:
        return None, "ありません"
    if stat.S_ISLNK(st.st_mode):
        return None, "シンボリックリンクです"
    if not stat.S_ISREG(st.st_mode):
        return None, "通常のファイルではありません"
    if st.st_uid != EUID:
        return None, f"所有者が実行ユーザーではありません（UID {st.st_uid}）"
    if max_bytes and st.st_size > max_bytes:
        return None, f"大きすぎます（{st.st_size} バイト）"
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    except OSError as e:
        return None, f"開けません（{e.strerror}）"
    try:
        chunks = []
        while True:
            b = os.read(fd, 1 << 20)
            if not b:
                break
            chunks.append(b)
            if max_bytes and sum(len(c) for c in chunks) > max_bytes:
                return None, "読み取り中に大きさの上限を超えました"
        return b"".join(chunks), ""
    except OSError as e:
        return None, f"読み取りエラー（{e.strerror}）"
    finally:
        os.close(fd)


def load_history():
    """戻り値: (runs, order, error)。runs[run_id] = {"start": bool, "end": result または None, "interrupted": result または None, "log_dir": str}
    error が空でない場合は判定不能（履歴を読めない・形式が不正）"""
    data, why = private_file(HISTORY_FILE, HISTORY_MAX_BYTES)
    if data is None:
        return None, None, f"実行履歴を読めません（{why}）: {HISTORY_FILE}"
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return None, None, f"実行履歴が UTF-8 ではありません: {HISTORY_FILE}"
    if not text.endswith("\n"):
        return None, None, f"実行履歴の最後の行が改行で終わっていません: {HISTORY_FILE}"
    if re.search(r"[\x00-\x08\x0b-\x1f\x7f]", text):
        return None, None, f"実行履歴に制御文字（タブ・改行以外）があります: {HISTORY_FILE}"
    lines = text[:-1].split("\n")
    if lines[0] != HISTORY_HEADER:
        return None, None, f"実行履歴の見出し行（形式・バージョン）が想定と異なります: {HISTORY_FILE}"
    runs, order, boot = {}, [], {}
    try:
        for n, line in enumerate(lines[1:], start=2):
            def bad(msg):
                raise HistoryError(f"行 {n}: {msg}")
            c = line.split("\t")
            if len(c) != 16:
                bad(f"列数が 16 ではありません（{len(c)} 列）")
            if any(v == "" for v in c):
                bad("空の列があります")
            if c[0] != "1":
                bad("version が 1 ではありません")
            ev, rid = c[1], c[2]
            if ev not in ("start", "end", "interrupted"):
                bad("event が不正です")
            if not RUN_ID_RE.match(rid):
                bad("run_id の形式が不正です")
            if not TIME_RE.match(c[3]):
                bad("recorded_at の形式が不正です")
            if not UUID_RE.match(c[4]):
                bad("boot_id の形式が不正です")
            if c[5] != "-" and not HEX40_RE.match(c[5]):
                bad("git_sha の形式が不正です")
            for i in (10, 11, 12):
                if c[i] != "-" and not NUM_RE.match(c[i]):
                    bad("メモリの列の形式が不正です")
            if c[13] != "-" and not HEX64_RE.match(c[13]):
                bad("zip_sha256 の形式が不正です")
            if c[14] == "-":
                bad("log_dir がありません")
            why = log_ref_error(c[14], rid)
            if why:
                raise HistoryError(f"行 {n}: log_dir の参照先が run_id と対応しません（{why}）: {c[14]}")
            if rid in runs and runs[rid]["log_dir"] != c[14]:
                raise HistoryError(f"行 {n}: 同じ run_id の log_dir が記録ごとに異なります: {c[14]}")
            r = runs.get(rid)
            if ev == "start":
                if c[6] != "-" or c[7] != "-":
                    bad("start の result・exit_code は - です")
                if not NUM_RE.match(c[9]):
                    bad("elapsed_sec の形式が不正です")
                if c[15] != "-":
                    bad("start の detail は - です")
                if r is not None:
                    bad("同じ run_id の start が重複しています")
                runs[rid] = {"start": True, "end": None, "interrupted": None, "log_dir": c[14]}
                order.append(rid)
                boot[rid] = c[4]
            elif ev == "end":
                res, code = c[6], c[7]
                if res not in ("success", "failure", "interrupted"):
                    bad("end の result が不正です")
                if not NUM_RE.match(code) or len(code) > 3 or int(code) > 255:
                    bad("exit_code の形式が不正です")
                if (res == "success") != (int(code) == 0):
                    bad("result と exit_code が整合しません")
                if not NUM_RE.match(c[9]):
                    bad("elapsed_sec の形式が不正です")
                if res == "interrupted" and c[15] not in ("SIGINT", "SIGTERM"):
                    bad("中断の end の detail がシグナル名ではありません")
                if res != "interrupted" and c[15] != "-":
                    bad("end の detail が不正です")
                if r is None:
                    bad("start のない end があります")
                if r["end"] is not None:
                    bad("同じ run_id の end が重複しています")
                if r["interrupted"] is not None:
                    bad("同じ run_id に interrupted と end の両方があります")
                if boot[rid] != c[4]:
                    bad("end の boot_id が start と異なります")
                r["end"] = res
            else:
                if c[6] not in ("vm_swap_or_reboot", "abnormal_exit"):
                    bad("interrupted の result が不正です")
                if c[7] != "-" or c[9] != "-":
                    bad("interrupted の exit_code・elapsed_sec は - です")
                d = c[15]
                if not d.startswith("detected_by=") or not RUN_ID_RE.match(d[12:]) or d[12:] == rid:
                    bad("interrupted の detail（detected_by）が不正です")
                if r is None:
                    bad("start のない interrupted があります")
                if r["interrupted"] is not None:
                    bad("同じ run_id の interrupted が重複しています")
                if r["end"] is not None:
                    bad("同じ run_id に end と interrupted の両方があります")
                if boot[rid] != c[4]:
                    bad("interrupted の boot_id が start と異なります")
                r["interrupted"] = c[6]
    except HistoryError as e:
        return None, None, f"実行履歴の内容が不正、または log_dir の参照が矛盾しています（{e}）: {HISTORY_FILE}"
    return runs, order, ""


def log_ref_error(path, rid):
    """履歴・状態ファイルの log_dir が、固定のログの親の直接の子で、名前が run_id と一致するか（文字列で検証する。辿らない）。
    一致すれば ""、矛盾・不正なら理由を返す"""
    if not path.startswith("/"):
        return "絶対パスではありません"
    parts = path.split("/")[1:]
    if path.endswith("/") or any(c in ("", ".", "..") for c in parts):
        return "空の要素・.・.. を含むか、/ で終わります"
    parent, name = os.path.dirname(path), os.path.basename(path)
    if parent != LOG_PARENT:
        return f"固定のログの親（{LOG_PARENT}）の直接の子ではありません"
    if name != rid:
        return f"ログディレクトリの名前（{name}）が run_id（{rid}）と一致しません（別の実行のログを指しています）"
    return ""


def run_result(r):
    if r is None:
        return "unrecorded"
    if r["end"] is not None:
        return r["end"]                  # success / failure / interrupted
    if r["interrupted"] is not None:
        return "interrupted"             # vm_swap_or_reboot / abnormal_exit
    return "start_only"


def load_run_state():
    """戻り値: (参照されているログディレクトリの名前 または None, error)。ファイルがなければ (None, "")"""
    st = lstat_or_none(RUN_STATE_FILE)
    if st is None:
        return None, ""
    data, why = private_file(RUN_STATE_FILE, STATE_MAX_BYTES)
    if data is None:
        return None, f"実行中の状態ファイルを読めません（{why}）: {RUN_STATE_FILE}"
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return None, f"実行中の状態ファイルが UTF-8 ではありません: {RUN_STATE_FILE}"
    kv = {}
    for line in text.split("\n"):
        if not line:
            continue
        if "\t" not in line:
            return None, f"実行中の状態ファイルに形式が不正な行があります: {RUN_STATE_FILE}"
        k, v = line.split("\t", 1)
        if not re.match(r"^[a-z_]{1,40}$", k):
            return None, f"実行中の状態ファイルに形式が不正なキーがあります: {RUN_STATE_FILE}"
        if k in kv:
            return None, f"実行中の状態ファイルでキーが重複しています（{k}）: {RUN_STATE_FILE}"
        kv[k] = v
    if kv.get("format_version") != "1":
        return None, f"実行中の状態ファイルの形式・バージョンが想定と異なります: {RUN_STATE_FILE}"
    rid = kv.get("run_id", "")
    if not RUN_ID_RE.match(rid):
        return None, f"実行中の状態ファイルの run_id が不正です: {RUN_STATE_FILE}"
    ld = kv.get("log_dir", "")
    why = log_ref_error(ld, rid)
    if why:
        return None, f"実行中の状態ファイルの log_dir の参照先が run_id と対応しません（{why}）: {RUN_STATE_FILE}"
    return {"run_id": rid, "log_dir": ld}, ""


# ----------------------------------------------------------------------------
# パイプラインのログ
# ----------------------------------------------------------------------------
def evaluate_logs():
    items, notes = [], []
    pst = lstat_or_none(LOG_PARENT)
    if pst is None:
        notes.append(f"ログの親ディレクトリがありません: {LOG_PARENT}")
        return items, notes
    if kind_of(pst) != "dir" or pst.st_uid != EUID:
        it = Item("log", LOG_PARENT)
        it.kind = kind_of(pst)
        it.decision = "undetermined"
        it.add("parent_invalid", "ログの親ディレクトリが通常のディレクトリではないか、所有者が実行ユーザーではないため、中を調べません")
        items.append(it)
        return items, notes
    parent_dev = test_dev_override(LOG_PARENT, pst.st_dev)

    runs, order, herr = load_history()
    state, serr = load_run_state()
    context_errors = [e for e in (herr, serr) if e]
    notes.extend(context_errors)

    latest = {}
    if runs is not None:
        for rid in order:                 # 履歴の順（追記のみ）で、後のものほど新しい
            res = run_result(runs[rid])
            latest[res] = rid             # success / failure / interrupted ごとに最後のもの
    protected_latest = {latest.get("success"): "最新の success", latest.get("failure"): "最新の failure",
                        latest.get("interrupted"): "最新の interrupted"}

    try:
        with os.scandir(LOG_PARENT) as itr:
            names = sorted(e.name for e in itr)
    except OSError as e:
        it = Item("log", LOG_PARENT)
        it.decision = "undetermined"
        it.add("parent_unreadable", f"ログの親ディレクトリを読み取れません（{e.strerror}）")
        items.append(it)
        return items, notes

    run_dirs = []
    for name in names:
        path = os.path.join(LOG_PARENT, name)
        if name in (".run_pipeline.lock", TRASH_NAME):
            continue                      # 常時保護・ごみ箱（evaluate_fixed で報告する）
        it = Item("log", path)
        st = lstat_or_none(path)
        if st is None:
            continue
        it.kind = kind_of(st)
        rid_ok = RUN_ID_RE.match(name) is not None
        t = run_id_epoch(name) if rid_ok else None
        it.basis_time, it.basis_source = (t, "run_id") if t is not None else (int(st.st_mtime), "mtime")
        if runs is not None:
            it.history = run_result(runs.get(name)) if rid_ok else "-"
        else:
            it.history = "unknown"
        newest = st.st_mtime
        if it.kind == "symlink":
            it.add("symlink", "シンボリックリンクです（辿りません）")
        elif it.kind != "dir":
            it.add("special" if it.kind == "special" else "not_dir", "通常のディレクトリではありません（特殊ファイル・通常のファイル）")
            it.size = st.st_size if it.kind == "file" else 0
        else:
            if test_dev_override(path, st.st_dev) != parent_dev:
                it.add("foreign_fs", "別のファイルシステムです")
            else:
                total, count, problems, newest = walk(path, st)
                it.size, it.entries = total, count
                for code, reason in problems:
                    it.add(code, "想定外の構成: " + reason)
            if st.st_uid != EUID:
                it.add("owner", f"所有者が実行ユーザーではありません（UID {st.st_uid}）")
            if lstat_or_none(os.path.join(path, KEEP_MARK)) is not None:
                it.add("keep_mark", f"{KEEP_MARK} があります（調査中などの保護）")
        if not rid_ok:
            it.add("unexpected_name", "名前が実行 ID の形式ではありません（想定外の名前）")
        it._newest = newest
        it._t = t
        items.append(it)
        if rid_ok:
            run_dirs.append(it)

    # 新しい順（実行 ID の日時、同じ日時は PID の大きい順）
    def sort_key(it):
        m = RUN_ID_RE.match(os.path.basename(it.path))
        return (it._t if it._t is not None else 0, int(m.group(3)))
    run_dirs.sort(key=sort_key, reverse=True)
    rank = {id(it): i + 1 for i, it in enumerate(run_dirs)}

    for it in items:
        name = os.path.basename(it.path)
        r = rank.get(id(it))
        if r is not None and r <= LOG_KEEP_NEWEST:
            it.add("newest", f"新しい順に {r} 件目（最新 {LOG_KEEP_NEWEST} 件を保護）")
        t = it.basis_time
        if (t is not None and t > NOW + FUTURE_TOLERANCE_SEC) or it._newest > NOW + FUTURE_TOLERANCE_SEC:
            it.add("future", "日時が未来です（時計のずれの可能性）")
        elif t is not None and min(NOW - t, NOW - it._newest) < LOG_MIN_AGE_SEC:
            it.add("recent", "作成・更新から 24 時間未満です")
        if name in protected_latest and name:
            it.add("latest_result", protected_latest[name] + "です")
        if it.history == "start_only":
            it.add("start_only", "履歴に start だけがあります（実行中、または未完了の可能性）")
        if state is not None and name == state["run_id"] and it.path == state["log_dir"]:
            it.add("current_state", "実行中の状態ファイル（pipeline-current.state）から参照されています")
        if context_errors:
            it.decision = "undetermined"
            for e in context_errors:
                it.add("context_error", "判定不能: " + e)
            continue
        if it.codes:
            it.decision = "protect"
            continue
        limit = {"success": LOG_SUCCESS_DAYS, "failure": LOG_FAILURE_DAYS, "interrupted": LOG_FAILURE_DAYS,
                 "unrecorded": LOG_UNRECORDED_DAYS}.get(it.history)
        if limit is None or t is None:
            it.decision = "undetermined"
            it.add("unknown_result", "実行結果・日時を判定できません")
            continue
        age = NOW - t
        if age >= limit * 86400:
            it.decision = "candidate"
            it.add("expired", f"{it.history} のログで {limit} 日以上経過（将来の削除候補）")
        else:
            it.decision = "protect"
            it.add("retention", f"{it.history} のログの保持期間（{limit} 日）内です")
    return items, notes


# ----------------------------------------------------------------------------
# Blender の旧世代（.sample-house.generations/）
# ----------------------------------------------------------------------------
def read_marker(dpath):
    p = os.path.join(dpath, BLENDER_MARKER)
    data, why = private_file(p, MARKER_MAX_BYTES)
    if data is None:
        return None, f"目印（{BLENDER_MARKER}）を読めません（{why}）"
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return None, "目印が UTF-8 ではありません"
    kv = {}
    for line in text.split("\n"):
        if not line:
            continue
        if "\t" not in line:
            return None, "目印に形式が不正な行があります"
        k, v = line.split("\t", 1)
        if k in kv:
            return None, f"目印でキーが重複しています（{k}）"
        kv[k] = v
    return kv, ""


def sha256_file(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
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


def evaluate_generations():
    items, notes = [], []
    gst = lstat_or_none(BLENDER_GENS)
    if gst is None:
        notes.append(f"Blender の旧世代の置き場はありません: {BLENDER_GENS}")
        return items, notes
    if kind_of(gst) != "dir" or gst.st_uid != EUID:
        it = Item("blender_generation", BLENDER_GENS)
        it.kind = kind_of(gst)
        it.decision = "undetermined"
        it.add("parent_invalid", "旧世代の置き場が通常のディレクトリではないか、所有者が実行ユーザーではないため、中を調べません")
        items.append(it)
        return items, notes
    gdev = test_dev_override(BLENDER_GENS, gst.st_dev)
    try:
        with os.scandir(BLENDER_GENS) as itr:
            names = sorted(e.name for e in itr)
    except OSError as e:
        it = Item("blender_generation", BLENDER_GENS)
        it.decision = "undetermined"
        it.add("parent_unreadable", f"旧世代の置き場を読み取れません（{e.strerror}）")
        items.append(it)
        return items, notes

    valid = []
    for name in names:
        if name == TRASH_NAME:
            continue                      # ごみ箱（evaluate_fixed で報告する）
        path = os.path.join(BLENDER_GENS, name)
        st = lstat_or_none(path)
        if st is None:
            continue
        it = Item("blender_generation", path)
        it.kind = kind_of(st)
        it.basis_time, it.basis_source = int(st.st_mtime), "mtime"
        items.append(it)
        if it.kind == "symlink":
            it.add("symlink", "シンボリックリンクです（辿りません）")
            continue
        if it.kind != "dir":
            it.add("not_dir", "通常のディレクトリではありません")
            it.size = st.st_size if it.kind == "file" else 0
            continue
        if test_dev_override(path, st.st_dev) != gdev:
            it.add("foreign_fs", "別のファイルシステムです")
            continue
        total, count, problems, _ = walk(path, st)
        it.size, it.entries = total, count
        for code, reason in problems:
            it.add(code, "想定外の構成: " + reason)
        if st.st_uid != EUID:
            it.add("owner", f"所有者が実行ユーザーではありません（UID {st.st_uid}）")
        if name.startswith("legacy-"):
            it.add("legacy", "legacy 世代です（常に保護）")
            continue
        m = GEN_NAME_RE.match(name)
        if not m:
            it.add("unexpected_name", "名前が想定の形式（実行 ID・legacy-）ではありません")
            continue
        base_rid = m.group(1)
        try:
            with os.scandir(path) as itr:
                content = sorted(e.name for e in itr)
        except OSError as e:
            it.add("unreadable", f"中を読み取れません（{e.strerror}）")
            continue
        expected = sorted(list(BLENDER_FILES) + [BLENDER_MARKER])
        extra = [c for c in content if c not in expected]
        missing = [c for c in expected if c not in content]
        if extra:
            it.add("unexpected_file", "想定外のファイルがあります: " + ", ".join(extra))
        if missing:
            it.add("missing_file", "ファイルが足りません: " + ", ".join(missing))
        if lstat_or_none(os.path.join(path, KEEP_MARK)) is not None:
            it.add("keep_mark", f"{KEEP_MARK} があります")
        kv, why = read_marker(path)
        if kv is None:
            it.add("marker_invalid", why)
            continue
        if kv.get("format_version") != "1":
            it.add("marker_invalid", "目印の format_version が 1 ではありません")
        if kv.get("run_id") != base_rid:
            it.add("marker_run_id", f"目印の run_id（{kv.get('run_id', 'なし')}）が名前と一致しません")
        created = iso_epoch(kv.get("created_at", ""))
        if created is None:
            it.add("marker_invalid", "目印の created_at がないか、形式が不正です（目印が不完全）")
        else:
            it.basis_time, it.basis_source = created, "marker.created_at"
        for f in BLENDER_FILES:
            want = kv.get("sha256." + f, "")
            if not HEX64_RE.match(want):
                it.add("marker_incomplete", f"目印に {f} の SHA256 がありません（目印が不完全）")
                continue
            fp = os.path.join(path, f)
            fst = lstat_or_none(fp)
            if fst is None or not stat.S_ISREG(fst.st_mode):
                continue                  # missing_file・想定外の構成として記録済み
            try:
                got = sha256_file(fp)
            except OSError as e:
                it.add("unreadable", f"{f} を読み取れません（{e.strerror}）")
                continue
            if got != want:
                it.add("sha256_mismatch", f"{f} の SHA256 が目印と一致しません")
        if not it.codes:
            valid.append(it)

    # 有効な管理世代だけで順位を付ける（目印の created_at の新しい順。同じ日時は名前の大きい順）
    valid.sort(key=lambda it: (it.basis_time, os.path.basename(it.path)), reverse=True)
    for r, it in enumerate(valid, start=1):
        it._rank = r
    for it in items:
        if it.codes:
            it.decision = "protect"
            continue
        r = getattr(it, "_rank", None)
        t = it.basis_time
        if t > NOW + FUTURE_TOLERANCE_SEC:
            it.add("future", "作成日時が未来です（時計のずれの可能性）")
        if r is not None and r <= GEN_KEEP_RECENT:
            it.add("recent_generation", f"直前の {GEN_KEEP_RECENT} 世代です（新しい順に {r} 世代目）")
        elif r is not None and r <= GEN_KEEP_NEWEST:
            it.add("newest", f"新しい順に {r} 世代目（最新 {GEN_KEEP_NEWEST} 世代を保護）")
        if NOW - t < GEN_MIN_AGE_DAYS * 86400:
            it.add("retention", f"作成から {GEN_MIN_AGE_DAYS} 日未満です")
        if it.codes:
            it.decision = "protect"
        else:
            it.decision = "candidate"
            it.add("expired", f"最新 {GEN_KEEP_NEWEST} 世代より古く、{GEN_MIN_AGE_DAYS} 日以上経過（将来の削除候補）")
    return items, notes


# ----------------------------------------------------------------------------
# 残留一時ファイル（報告のみ。削除の候補にはしない）
# ----------------------------------------------------------------------------
def leftover_item(category, path, extra=None):
    it = Item(category, path)
    res = size_only(path)
    if res is None:
        return None
    k, total, count, problems, newest, st = res
    it.kind, it.size, it.entries = k, total, count
    it.basis_time, it.basis_source = int(st.st_mtime), "mtime"
    it.decision = "report_only"
    it.add("leftover", "以前の実行で残った一時ファイルです（報告のみ。自動では回収・削除しません）")
    if k == "symlink":
        it.add("symlink", "シンボリックリンクです（辿りません）")
    if st.st_uid != EUID:
        it.add("owner", f"所有者が実行ユーザーではありません（UID {st.st_uid}）")
    for code, reason in problems:
        it.add(code, "想定外の構成: " + reason)
    if extra:
        extra(it, st)
    return it


def evaluate_leftovers():
    items, notes = [], []

    def staging_detail(it, st):
        if it.kind != "dir":
            return
        try:
            with os.scandir(it.path) as itr:
                content = sorted(e.name for e in itr)
        except OSError as e:
            it.add("unreadable", f"中を読み取れません（{e.strerror}）")
            return
        it.add("content", "内容: " + (", ".join(content) if content else "（空）"))
        kv, why = read_marker(it.path)
        if kv is None:
            it.add("marker", why)
            return
        complete = all(HEX64_RE.match(kv.get("sha256." + f, "")) for f in BLENDER_FILES)
        it.add("marker", f"目印の run_id: {kv.get('run_id', 'なし')}、SHA256 の記録: {'あり（3 ファイル）' if complete else 'なし・不完全'}")

    pst = lstat_or_none(BLENDER_PARENT)
    if pst is not None and kind_of(pst) == "dir":
        try:
            with os.scandir(BLENDER_PARENT) as itr:
                names = sorted(e.name for e in itr)
        except OSError as e:
            names = []
            notes.append(f"Blender の出力先の親を読み取れません（{e.strerror}）: {BLENDER_PARENT}")
        for name in names:
            if name.startswith(BLENDER_STAGING_PREFIX):
                it = leftover_item("blender_staging", os.path.join(BLENDER_PARENT, name), staging_detail)
                if it:
                    items.append(it)

    zst = lstat_or_none(ZIP_PATH)

    def zip_detail(it, st):
        if it.kind != "file":
            return
        it.add("links", f"リンク数 {st.st_nlink}")
        if zst is not None and st.st_dev == zst.st_dev and st.st_ino == zst.st_ino:
            it.add("same_as_zip", "公開中の ZIP と同じファイル（ハードリンク）です")

    ust = lstat_or_none(UNITY_DIR)
    if ust is not None and kind_of(ust) == "dir":
        try:
            with os.scandir(UNITY_DIR) as itr:
                names = sorted(e.name for e in itr)
        except OSError as e:
            names = []
            notes.append(f"ZIP のディレクトリを読み取れません（{e.strerror}）: {UNITY_DIR}")
        for name in names:
            path = os.path.join(UNITY_DIR, name)
            if name.startswith(f".{ZIP_BASE}.previous.tmp."):
                it = leftover_item("zip_previous_tmp", path, zip_detail)
            elif name == f".{ZIP_BASE}.tmp" or name.startswith(f".{ZIP_BASE}.tmp."):
                it = leftover_item("zip_tmp", path, zip_detail)
            else:
                continue
            if it:
                items.append(it)
    return items, notes


# ----------------------------------------------------------------------------
# 常時保護（報告のみ）
# ----------------------------------------------------------------------------
def evaluate_fixed():
    items = []

    def add(path, reason, code):
        res = size_only(path)
        if res is None:
            return
        k, total, count, problems, newest, st = res
        it = Item("fixed", path)
        it.kind, it.size, it.entries = k, total, count
        it.basis_time, it.basis_source = int(st.st_mtime), "mtime"
        it.decision = "protect"
        it.add(code, reason)
        items.append(it)

    sst = lstat_or_none(STATE_DIR)
    if sst is not None and kind_of(sst) == "dir":
        try:
            with os.scandir(STATE_DIR) as itr:
                names = sorted(e.name for e in itr)
        except OSError:
            names = []
        for name in names:
            p = os.path.join(STATE_DIR, name)
            if name == "pipeline-history.tsv":
                add(p, "実行履歴（常に保護）", "history")
            elif name == "pipeline-current.state":
                add(p, "実行中の状態ファイル（常に保護）", "current_state_file")
            elif name.startswith("pipeline-current.state.checked"):
                add(p, "確認済みとして退避した状態ファイル（checked。常に保護）", "checked_state")
            elif name == "state-backups":
                add(p, "復旧の証拠（state-backups。常に保護）", "state_backups")
            elif name == "retention-journal.tsv":
                add(p, "保持管理（apply）の操作ジャーナル（常に保護）", "journal")
            elif name == "retention-manifests":
                add(p, "保持管理（apply）の中身の一覧の記録（常に保護。中断した削除の照合に使う）", "journal")
            elif name == "license-restore":
                add(p, "ライセンスの復旧の状態（常に保護）", "license_restore")
            else:
                add(p, "復旧・パイプラインの状態（常に保護）", "state")
    elif sst is not None:
        add(STATE_DIR, "状態ディレクトリ（常に保護）", "state")
    add(LOG_ROOT + "/restore", "復旧のログ（常に保護）", "restore_logs")
    add(LOG_PARENT + "/.run_pipeline.lock", "パイプラインのロック（常に保護）", "lock")
    add(BLENDER_OUT, "公開中の Blender の成果物（対象外。常に保護）", "published_blender")
    add(WEBGL_OUT, "公開中の WebGL の成果物（常に保護）", "published_webgl")
    add(ZIP_PATH, "現在の WebGL ZIP（常に保護）", "published_zip")
    add(f"{UNITY_DIR}/.{ZIP_BASE}.previous", "ZIP のバックアップ（1 世代。常に保護）", "zip_previous")
    add(f"{UNITY_DIR}/.{os.path.basename(WEBGL_OUT)}.staging", "WebGLBuilder の管理下の staging（常に保護）", "webgl_builder")
    add(f"{UNITY_DIR}/.{os.path.basename(WEBGL_OUT)}.previous", "WebGLBuilder の管理下の previous（常に保護）", "webgl_builder")
    for parent in (LOG_PARENT, BLENDER_GENS, UNITY_DIR):
        add(f"{parent}/{TRASH_NAME}", "apply のごみ箱（中断した削除は、次回の --apply がジャーナルと照合して片付けます）", "trash")
    return items


# ----------------------------------------------------------------------------
# 出力
# ----------------------------------------------------------------------------
def disk_free(path):
    p = path
    while p and p != "/":
        st = lstat_or_none(p)
        if st is not None and kind_of(st) == "dir":
            break
        p = os.path.dirname(p)
    try:
        v = os.statvfs(p or "/")
        return p or "/", v.f_bavail * v.f_frsize, v.f_blocks * v.f_frsize
    except OSError:
        return p or "/", None, None


def human(n):
    if n is None:
        return "取得できません"
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if n < 1024 or unit == "TiB":
            return f"{n:.1f} {unit}" if unit != "B" else f"{n} B"
        n /= 1024.0
    return str(n)


TSV_COLUMNS = ["category", "path", "type", "size_bytes", "entries", "basis_time", "basis_source", "age_days",
               "history_result", "decision", "reason_codes", "reason"]


def tsv_rows(items):
    rows = []
    for it in items:
        age = "-" if it.basis_time is None else f"{(NOW - it.basis_time) / 86400:.2f}"
        rows.append([it.category, it.path, it.kind, str(it.size), str(it.entries), fmt_time(it.basis_time), it.basis_source,
                     age, it.history, it.decision, ",".join(it.codes) or "-", " / ".join(it.reasons) or "-"])
    return rows


def sort_items(items):
    return sorted(items, key=lambda it: (CATEGORY_ORDER.index(it.category), it.path))


def print_dry_run(items, notes):
    w = sys.stdout.write
    w("# cc-muse retention dry-run v1（読み取り専用。ファイル・ディレクトリの作成・変更・削除はしていません（読み取りによる atime の更新を除く）。decision の candidate は将来の削除候補で、削除はしません）\n")
    w(f"# now\t{fmt_time(NOW)}\n")
    for n in notes:
        w(f"# note\t{esc(n)}\n")
    w("\t".join(TSV_COLUMNS) + "\n")
    for row in tsv_rows(sort_items(items)):
        w("\t".join(esc(v) for v in row) + "\n")


def print_report(items, notes):
    w = sys.stdout.write
    w("cc-muse 保持管理の報告（report。読み取り専用。ファイル・ディレクトリの作成・変更・削除はしていません（読み取りによる atime の更新を除く）。削除・移動の機能はありません）\n")
    w(f"判定の基準時刻: {fmt_time(NOW)}\n")
    root, free, total = disk_free(HATCH)
    w(f"ディスクの空き容量: {human(free)}（全体 {human(total)}、{root}）\n")
    for n in notes:
        w(f"注記: {n}\n")
    for cat in CATEGORY_ORDER:
        its = [it for it in items if it.category == cat]
        w(f"\n== {CATEGORY_LABEL[cat]}\n")
        if not its:
            w("  対象なし\n")
            continue
        size = sum(it.size for it in its)
        entries = sum(it.entries for it in its)
        w(f"  件数: {len(its)}（中の項目数 {entries}）、使用容量: {human(size)}（{size} バイト）\n")
        by = {}
        for it in its:
            by.setdefault(it.decision, []).append(it)
        cand = by.get("candidate", [])
        w(f"  将来の削除候補: {len(cand)} 件、{human(sum(it.size for it in cand))}（{sum(it.size for it in cand)} バイト。今回の機能では削除しません）\n")
        prot = by.get("protect", [])
        w(f"  保護: {len(prot)} 件\n")
        reasons = {}
        for it in prot:
            for code, reason in zip(it.codes, it.reasons):
                key = code
                reasons.setdefault(key, [0, reason])
                reasons[key][0] += 1
        for code in sorted(reasons):
            cnt, reason = reasons[code]
            w(f"    - {code}: {cnt} 件（例: {reason}）\n")
        und = by.get("undetermined", [])
        if und:
            w(f"  判定不能（保護側として扱う）: {len(und)} 件\n")
            seen = set()
            for it in und:
                for code, reason in zip(it.codes, it.reasons):
                    if code in ("context_error", "parent_invalid", "parent_unreadable", "unknown_result") and reason not in seen:
                        seen.add(reason)
                        w(f"    - {reason}\n")
        adopt = by.get("adopt_candidate", [])
        if adopt:
            w(f"  回収候補（--apply で generations へ移動。削除はしません）: {len(adopt)} 件\n")
            for it in sorted(adopt, key=lambda x: x.path):
                w(f"    - {it.path}: {' / '.join(it.reasons)}\n")
        rep = by.get("report_only", [])
        if rep:
            w(f"  報告のみ（自動では回収・削除しません）: {len(rep)} 件\n")
            for it in sorted(rep, key=lambda x: x.path):
                age = "-" if it.basis_time is None else f"{(NOW - it.basis_time) / 86400:.1f} 日"
                w(f"    - {it.path}（{it.kind}、{human(it.size)}、経過 {age}）: {' / '.join(it.reasons[1:]) or '-'}\n")
        if cand:
            w("  将来の削除候補の一覧:\n")
            for it in sorted(cand, key=lambda x: x.path):
                w(f"    - {it.path}（{human(it.size)}、{fmt_time(it.basis_time)}、{it.history}）\n")
    w("\n詳細（1 件ごとの判定と理由）は --dry-run で TSV 形式で表示します。\n")


def annotate_with_apply_plans(items, notes):
    """apply（--apply）の計画を判定に反映する（読み取りのみ）。dry-run・report の candidate は apply が削除し得るものと一致させる。
    - ログ・Blender の旧世代: apply の追加の確認（fd 基準の再検証、実行中の状態ファイルの有無など）で対象外になるものは protect（apply_check）
    - 残留一時 ZIP: apply の条件（7 日以上など）を満たすものは candidate
    - 残留 staging: 公開後に残った旧世代と識別できたものは adopt_candidate（generations への回収候補）"""
    try:
        # python3 -I は、スクリプトのディレクトリを sys.path に加えない（3.11 以降）。同じディレクトリのモジュールだけを読む。
        # 担当モジュールが import する retention は、このモジュール自身（__main__）を使う（判定の基準時刻・パスを共有する）
        here = os.path.dirname(os.path.abspath(__file__))
        if here not in sys.path:
            sys.path.insert(0, here)
        sys.modules.setdefault("retention", sys.modules[__name__])
        import retention_ops as O
        mods = []
        for name in ("retention_logs", "retention_generations", "retention_ziptmp", "retention_staging"):
            mods.append(__import__(name))
        ctx = O.make_ctx()
        planned = {}
        for m in mods:
            for a in m.plan(ctx):
                planned[a.path] = a
        described = {}
        st_mod = mods[3]
        for path, cls, reason in st_mod.describe(ctx):
            described[path] = (cls, reason)
    except Exception as e:   # noqa: BLE001  apply の計画を作れない場合は従来の判定のまま（apply も実行しない）
        notes.append(f"apply の計画を作れません（dry-run・report は従来の判定のまま表示します）: {e!r}")
        return
    for it in items:
        a = planned.get(it.path)
        if it.category in ("log", "blender_generation") and it.decision == "candidate" and a is None:
            it.decision = "protect"
            it.add("apply_check", "apply の追加の確認（fd 基準の再検証・実行中の状態ファイルの有無など）を満たさないため削除しません")
        elif it.category in ("zip_tmp", "zip_previous_tmp") and it.decision == "report_only" and a is not None:
            it.decision = "candidate"
            it.reasons[it.codes.index("leftover")] = "以前の実行で残った一時ファイルです"
            it.add("expired", "7 日以上経過した残留一時 ZIP です（--apply で削除します）")
        elif it.category == "blender_staging" and it.decision == "report_only":
            if a is not None and a.op == "adopt":
                it.decision = "adopt_candidate"
                it.reasons[it.codes.index("leftover")] = "以前の実行で残った一時領域です"
                it.add("adoptable", f"公開後に残った旧世代と識別しました（--apply で {a.dest_parent}/{a.dest_name} へ回収します）")
            elif it.path in described:
                cls, reason = described[it.path]
                it.add("staging_" + cls, reason)


def main(argv):
    mode = None
    args = list(argv)
    while args:
        a = args.pop(0)
        if a == "--mode" and args:
            mode = args.pop(0)
        else:
            die(f"不明な引数です: {a}")
    if mode not in ("report", "dry-run"):
        die("--mode report または --mode dry-run を指定してください")
    # 出力先が途中で閉じられた場合（head など）は、既定の動作（SIGPIPE で終了）にする
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    try:
        sys.stdout.reconfigure(errors="backslashreplace")
    except AttributeError:
        pass
    items, notes = [], []
    for fn in (evaluate_logs, evaluate_generations, evaluate_leftovers):
        i, n = fn()
        items.extend(i)
        notes.extend(n)
    items.extend(evaluate_fixed())
    annotate_with_apply_plans(items, notes)
    if mode == "dry-run":
        print_dry_run(items, notes)
    else:
        print_report(items, notes)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
