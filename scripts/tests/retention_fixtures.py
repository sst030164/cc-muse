# 保持管理（retention*）の Python 単体テスト用の擬似データ（Claude Code の作業コンテナ専用。Muse では使わない）。
#
# 使い方（各テストの先頭で、retention 系のモジュールを import する前に呼ぶ）:
#   import retention_fixtures as F
#   ROOT = F.setup_root()        # テスト用のルート（一時ディレクトリ）を作り、環境変数を設定し、scripts/lib を sys.path に加える
#   import retention, retention_ops ...
#   F.reset(ROOT)                # 各ケースの開始時に、擬似の /home/hatch を空にして作り直す
#
# retention は import 時にテスト用のルート・基準時刻を読むため、1 つのプロセスでは 1 つのルートを使う（ケースごとに reset する）。
# 基準時刻は NOW（2027-01-15T08:00:00Z）に固定し、TZ=UTC とする。
import hashlib
import os
import shutil
import sys
import tempfile
import time

NOW = 1800000000
DAY = 86400
BOOT = "0f0e0d0c-0b0a-4908-8706-050403020100"
BLENDER_FILES = ("sample_house.blend", "sample_house.fbx", "sample_house.png")
MARKER = ".cc-muse-blender-generation"
HISTORY_HEADER = ("#version\tevent\trun_id\trecorded_at\tboot_id\tgit_sha\tresult\texit_code\tstep\telapsed_sec\t"
                  "webgl_peak_mib\twebgl_min_avail_mib\twebgl_max_swap_mib\tzip_sha256\tlog_dir\tdetail")
LIB = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "lib")


def setup_root():
    if os.path.isdir("/home/hatch/tools"):
        sys.exit("このテストは Claude Code の作業コンテナ専用です（/home/hatch/tools があるため中止）")
    os.environ["TZ"] = "UTC"
    time.tzset()
    root = os.path.realpath(tempfile.mkdtemp(prefix="ccret."))
    open(os.path.join(root, ".cc-muse-pipeline-test-root"), "w").close()
    os.environ["CC_MUSE_PIPELINE_TEST_ROOT"] = root
    os.environ["CC_MUSE_RETENTION_TEST_NOW"] = str(NOW)
    if LIB not in sys.path:
        sys.path.insert(0, LIB)
    return root


def cleanup_root(root):
    shutil.rmtree(root, ignore_errors=True)


class P:
    """擬似の /home/hatch のパス"""
    def __init__(self, root):
        self.root = root
        self.hatch = root + "/home/hatch"
        self.log_parent = self.hatch + "/workspace/logs/cc-muse/pipeline"
        self.restore_logs = self.hatch + "/workspace/logs/cc-muse/restore"
        self.state = self.hatch + "/workspace/state/cc-muse"
        self.history = self.state + "/pipeline-history.tsv"
        self.run_state = self.state + "/pipeline-current.state"
        self.restore_lock = self.state + "/.restore.lock"
        self.pipeline_lock = self.log_parent + "/.run_pipeline.lock"
        self.bparent = self.hatch + "/workspace/output/cc-muse/blender"
        self.bout = self.bparent + "/sample-house"
        self.gens = self.bparent + "/.sample-house.generations"
        self.unity = self.hatch + "/workspace/output/cc-muse/unity"
        self.webgl = self.unity + "/sample-house-webgl"
        self.zip = self.unity + "/sample-house-webgl.zip"
        self.zip_prev = self.unity + "/.sample-house-webgl.zip.previous"


def reset(root):
    p = P(root)
    shutil.rmtree(root + "/home", ignore_errors=True)
    for d in (p.log_parent, p.state, p.bparent, p.unity):
        os.makedirs(d, exist_ok=True)
    os.chmod(p.state, 0o700)
    os.chmod(p.log_parent, 0o700)
    return p


def set_time(path, t):
    """path 以下（自身を含む）の atime・mtime を t にする（シンボリックリンクは辿らない）"""
    for dp, dns, fns in os.walk(path, topdown=False):
        for n in fns + dns:
            os.utime(os.path.join(dp, n), (t, t), follow_symlinks=False)
    os.utime(path, (t, t), follow_symlinks=False)


def rid_at(age, pid=1000):
    return time.strftime("%Y%m%d_%H%M%S", time.gmtime(NOW - age)) + f"_{pid}"


def iso(t):
    return time.strftime("%Y-%m-%dT%H:%M:%S+0000", time.gmtime(t))


# ---- ログと履歴 ----
def mk_log(p, age, pid=1000):
    rid = rid_at(age, pid)
    d = os.path.join(p.log_parent, rid)
    os.makedirs(d + "/blender")
    for f, c in (("pipeline.log", "log " + rid), ("summary.txt", "summary"), ("blender/blender.log", "b")):
        with open(os.path.join(d, f), "w") as fh:
            fh.write(c + "\n")
    os.chmod(d, 0o700)
    set_time(d, NOW - age)
    return rid, d


def hist_init(p):
    with open(p.history, "w") as f:
        f.write(HISTORY_HEADER + "\n")
    os.chmod(p.history, 0o600)


def _hist(p, cols):
    with open(p.history, "a") as f:
        f.write("\t".join(cols) + "\n")


def hist_start(p, rid, log_dir=None):
    _hist(p, ["1", "start", rid, iso(NOW), BOOT, "-", "-", "-", "1. 事前確認", "0", "-", "-", "-", "-",
              log_dir or os.path.join(p.log_parent, rid), "-"])


def hist_end(p, rid, result):
    code, detail = {"success": ("0", "-"), "failure": ("63", "-"), "interrupted": ("143", "SIGTERM")}[result]
    _hist(p, ["1", "end", rid, iso(NOW), BOOT, "-", result, code, "7. ZIP 作成", "10", "-", "-", "-", "-",
              os.path.join(p.log_parent, rid), detail])


def hist_vmswap(p, rid):
    _hist(p, ["1", "interrupted", rid, iso(NOW), BOOT, "-", "vm_swap_or_reboot", "-", "-", "-", "-", "-", "-", "-",
              os.path.join(p.log_parent, rid), "detected_by=20990101_000000_1"])


def run(p, age, result, pid=1000):
    """ログと履歴をまとめて作る。result: success / failure / interrupted / vmswap / start_only / unrecorded"""
    rid, d = mk_log(p, age, pid)
    if result == "start_only":
        hist_start(p, rid)
    elif result == "vmswap":
        hist_start(p, rid)
        hist_vmswap(p, rid)
    elif result != "unrecorded":
        hist_start(p, rid)
        hist_end(p, rid, result)
    return rid, d


def write_run_state(p, rid, log_dir=None):
    with open(p.run_state, "w") as f:
        f.write(f"format_version\t1\nrun_id\t{rid}\nboot_id\t{BOOT}\ngit_sha\t-\npid\t1\npid_starttime\t1\n"
                f"started_at\t-\nstarted_epoch\t1\nstep\t3. Blender\nupdated_at\t-\n"
                f"log_dir\t{log_dir or os.path.join(p.log_parent, rid)}\nphase\trunning\nexit_code\t-\n")
    os.chmod(p.run_state, 0o600)


# ---- Blender ----
def write_generation(d, name_rid, t, complete=True):
    """d に 3 ファイルと目印を書く（complete=False なら SHA256 のない目印。公開前の一時領域と同じ形）"""
    os.makedirs(d, exist_ok=True)
    hashes = {}
    for f in BLENDER_FILES:
        data = f"{name_rid} {f}\n".encode()
        with open(os.path.join(d, f), "wb") as fh:
            fh.write(data)
        hashes[f] = hashlib.sha256(data).hexdigest()
    with open(os.path.join(d, MARKER), "w") as fh:
        fh.write(f"format_version\t1\nrun_id\t{name_rid}\n")
        if complete:
            fh.write(f"created_at\t{iso(t)}\n")
            for f in BLENDER_FILES:
                fh.write(f"sha256.{f}\t{hashes[f]}\n")
    set_time(d, t)
    return d


def mk_gen(p, age, name=None):
    name = name or rid_at(age, 2000)
    return write_generation(os.path.join(p.gens, name), name.split(".")[0], NOW - age)


def mk_published(p, rid=None, age=0):
    """公開中の成果物（Blender の sample-house は目印付き）・WebGL・ZIP・ZIP のバックアップ"""
    rid = rid or rid_at(age, 3000)
    write_generation(p.bout, rid, NOW - age)
    os.makedirs(p.webgl + "/Build", exist_ok=True)
    with open(p.webgl + "/index.html", "w") as f:
        f.write("idx\n")
    with open(p.zip, "w") as f:
        f.write("zip\n")
    with open(p.zip_prev, "w") as f:
        f.write("prev\n")
    return rid


def mk_staging(p, suffix_rid, marker_rid, age, complete=True):
    """Blender の残留 staging（.sample-house.staging.<suffix_rid>）。
    marker_rid == suffix_rid かつ complete=False: 公開前に止まった新しい成果物。
    marker_rid != suffix_rid かつ complete=True: 入れ替え後に残った以前の世代"""
    return write_generation(os.path.join(p.bparent, ".sample-house.staging." + suffix_rid), marker_rid, NOW - age, complete)


# ---- 一時 ZIP ----
def mk_file(path, data="x\n", age=0):
    with open(path, "w") as f:
        f.write(data)
    os.utime(path, (NOW - age, NOW - age))
    return path


# ---- 読み取り専用・保全の確認 ----
def snapshot(root):
    """ルートの全体の状態（atime 以外）。変更がないことの確認に使う"""
    out = []
    for dp, dns, fns in os.walk(root):
        dns.sort()
        for n in sorted(dns + fns):
            q = os.path.join(dp, n)
            st = os.lstat(q)
            h = ""
            if os.path.isfile(q) and not os.path.islink(q):
                with open(q, "rb") as f:
                    h = hashlib.sha256(f.read()).hexdigest()
            out.append((os.path.relpath(q, root), st.st_mode, st.st_size, st.st_uid, st.st_mtime_ns, st.st_ctime_ns,
                        st.st_ino, st.st_nlink, os.readlink(q) if os.path.islink(q) else "", h))
    return out
