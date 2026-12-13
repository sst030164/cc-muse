#!/usr/bin/env bash
# Blender → Unity（シーン生成）→ Unity（WebGL ビルド）→ ZIP 化を逐次実行するパイプライン（Muse 用）。
#
# 使い方:
#   scripts/run_pipeline.sh [--pull] [--skip-fetch] [-h|--help]
#
#   --pull        実行前に git pull --ff-only origin main を行う（既定では行わない）
#   --skip-fetch  git fetch による最新 main の確認を省略する（ネットワークや SSH 承認ができない場合）
#
# 処理順序:
#   1. 事前確認（実行環境・必要コマンド・同時実行の有無・環境復旧の実行中・進行中でないこと・リポジトリの状態）
#   2. 検証用コピーの作成（固定パス。git archive HEAD:unity）と Unity 起動確認・ライセンスエラー検知
#   3. Blender による sample_house.blend・.fbx・.png の生成（scripts/run_blender_sample.sh）。実行ごとの一時領域に生成し、
#      3 ファイルを検証してから出力先と原子的に入れ替えて公開する（失敗・タイムアウト・中断時は既存の成果物を変更しない。STEP 10-3c）
#   4. Unity による FBX インポート・シーン生成（SampleHouseBuilder.Run）
#   5. Unity による WebGL ビルド（WebGLBuilder.Run）
#   6. WebGL 成果物の検証
#   7. ZIP ファイルへの圧縮
#   8. 結果サマリーの出力
#
# 終了コード:
#   0        成功
#   1〜26    Unity（SampleHouseBuilder / WebGLBuilder）が返した終了コードをそのまま返す
#   198      Unity のライセンスが無効（正規の再認証が必要）
#   60       事前確認の失敗（コマンド・ファイルがない、他の Blender/Unity が実行中、
#            環境復旧（restore_environment.sh・restore_unity_license.sh）の実行中・復旧セッションの進行中 など）
#   61       リポジトリの状態が不正（main でない、未コミットの変更がある、最新の main でない など）
#   62       検証用コピーの作成に失敗（固定パス以外の指定、危険なパス、git archive の失敗を含む）
#   63       Blender の処理が失敗（成果物の検証（FBX 以外）・一時領域の作成・公開の失敗を含む。既存の成果物は変更しない）
#   64       FBX の検証に失敗（シンボリックリンク・ハードリンク、Unity に渡す前の SHA256 の不一致を含む）
#   65       WebGL 成果物の検証に失敗
#   66       ZIP の作成・検証に失敗
#   2        引数が不正
#   130/143  SIGINT / SIGTERM による中断
#
# 環境復旧との関係（設計書 12 章）:
#   VM 交換後などは、先に scripts/restore_environment.sh で環境の確認と必要な復旧を行い、完了してから実行する。
#   このスクリプトは環境の復旧を行わない。復旧の実行中（復旧のロック）や、復旧セッションの進行中
#   （license-restore/current.state が同じ boot_id で途中の状態）は開始せず、終了コード 60 で停止する。

set -Eeuo pipefail

# ============================================================================
# テスト用のルート（テストでのみ使う）
#   CC_MUSE_PIPELINE_TEST_ROOT に、目印ファイル .cc-muse-pipeline-test-root を置いたディレクトリを指定すると、
#   /home/hatch（検証用コピー・復旧の状態ディレクトリ）と boot_id の読み取り先をその配下に置き換え、
#   テスト用の停止点を有効にする。実環境では指定しない。
# ============================================================================
TEST_ROOT=""
if [[ -n "${CC_MUSE_PIPELINE_TEST_ROOT:-}" ]]; then
    _tr="${CC_MUSE_PIPELINE_TEST_ROOT}"
    if [[ "${_tr}" != /* || "${_tr}" == "/" || ! -d "${_tr}" || -L "${_tr}" \
          || "$(realpath -e -- "${_tr}" 2>/dev/null)" != "${_tr}" \
          || ! -f "${_tr}/.cc-muse-pipeline-test-root" ]]; then
        printf '%s\n' "[run_pipeline] ERROR: CC_MUSE_PIPELINE_TEST_ROOT がテスト用のルートとして不正です" >&2
        exit 60
    fi
    TEST_ROOT="${_tr}"
    unset _tr
fi
readonly TEST_ROOT
readonly HATCH_ROOT="${TEST_ROOT}/home/hatch"

# ============================================================================
# 設定（環境変数で上書き可能）
# ============================================================================
REPO_DIR="${REPO_DIR:-/home/hatch/workspace/repositories/cc-muse}"
GIT_REMOTE="${GIT_REMOTE:-origin}"
GIT_BRANCH="${GIT_BRANCH:-main}"

BLENDER_BIN="${BLENDER_BIN:-/home/hatch/bin/blender}"
UNITY_RUN="${UNITY_RUN:-/home/hatch/bin/unity-run}"
# 事前確認で実行中の Blender・Unity を判定するためのインストール先（docs/environment.md を参照）
UNITY_INSTALL_DIR="${UNITY_INSTALL_DIR:-/home/hatch/tools/unity/6000.3.10f1}"
BLENDER_INSTALL_DIR="${BLENDER_INSTALL_DIR:-/home/hatch/tools/blender/blender-4.5.17-linux-x64}"
# Unity CLI（ライセンス認証に使用）。実行中でも許可するのは、このファイルの実体を実行ファイルとし、
# 引数が UNITY_CLI_BROKER_ARG だけの認証ブローカーのみ（事前確認を参照）
UNITY_CLI_BIN="${UNITY_CLI_BIN:-/home/hatch/tools/unity-cli/bin/unity}"
readonly UNITY_CLI_BROKER_ARG="--internal-auth-broker-serve"

# 検証用コピーは固定パスのみとする（作り直し時に削除するため、環境変数では変更できない）。
# TEST_PROJECT に別のパスが指定された場合は、何も削除せずに終了コード 62 で停止する。
readonly TESTS_ROOT="${HATCH_ROOT}/workspace/tests/cc-muse"
readonly TEST_PROJECT_FIXED="${TESTS_ROOT}/unity-repo-test"
readonly TEST_COPY_MARKER=".cc-muse-test-copy"           # パイプラインが作成した検証用コピーの目印
readonly TEST_STAGING_PREFIX="${TESTS_ROOT}/.unity-repo-test.staging."  # git archive の展開先（一時）
TEST_PROJECT_REQUESTED="${TEST_PROJECT:-${TEST_PROJECT_FIXED}}"
TEST_PROJECT="${TEST_PROJECT_FIXED}"

BLENDER_OUTPUT_DIR="${BLENDER_OUTPUT_DIR:-/home/hatch/workspace/output/cc-muse/blender/sample-house}"
WEBGL_OUTPUT_DIR="${WEBGL_OUTPUT_DIR:-/home/hatch/workspace/output/cc-muse/unity/sample-house-webgl}"
ZIP_PATH="${ZIP_PATH:-/home/hatch/workspace/output/cc-muse/unity/sample-house-webgl.zip}"
LOG_ROOT="${LOG_ROOT:-/home/hatch/workspace/logs/cc-muse}"
readonly PIPELINE_LOCK="${LOG_ROOT}/pipeline/.run_pipeline.lock"

# 環境復旧（restore_environment.sh・restore_unity_license.sh）と共有するパス（環境変数では変更できない）。
# 復旧のロックと復旧セッションの状態ファイルは読み取りと排他にだけ使い、書き換えない（状態ファイルの書き手は
# restore_unity_license.sh だけ）
readonly RESTORE_STATE_DIR="${HATCH_ROOT}/workspace/state/cc-muse"
readonly RESTORE_LOCK="${RESTORE_STATE_DIR}/.restore.lock"
readonly LR_DIR="${RESTORE_STATE_DIR}/license-restore"
readonly LR_STATE_FILE="${LR_DIR}/current.state"
readonly LR_STATE_MAX_BYTES=65536
readonly BOOT_ID_FILE="${TEST_ROOT}/proc/sys/kernel/random/boot_id"
# 実行履歴と実行中の状態（STEP 10-3a。復旧の状態ディレクトリ（0700）に置く）
readonly HISTORY_FILE="${RESTORE_STATE_DIR}/pipeline-history.tsv"
readonly RUN_STATE_FILE="${RESTORE_STATE_DIR}/pipeline-current.state"
readonly RESTORE_CHECK_CMD="scripts/restore_environment.sh --check-only"
readonly RESTORE_LICENSE_CMD="scripts/restore_environment.sh --license-mode split"

FBX_NAME="sample_house.fbx"
FETCH_TIMEOUT_SEC=120
MEM_WARN_MIB=600          # 実行前の MemAvailable がこれを下回ると警告（処理は継続）
MONITOR_INTERVAL_SEC=1

# 実行中のメモリの警告（STEP 10-3d）。診断のみで、処理は止めない（メモリ不足による自動停止はしない）。
# 環境変数で変更できる（0〜上限の整数。0 はその警告を無効にする。不正な値は警告して既定値を使い、処理は続ける）
#   変数名                               既定値  条件
#   CC_MUSE_MEM_LOW_AVAIL_MIB             256    MemAvailable がこの値（MiB）未満
#   CC_MUSE_MEM_SWAP_GROWTH_MIB           256    スワップ使用量が、ステップの開始時からこの値（MiB）以上増えた
#   CC_MUSE_MEM_PSI_SOME_AVG10_PCT        10     PSI（/proc/pressure/memory）の some avg10 がこの値（%）以上
#   CC_MUSE_MEM_WARN_REPEAT_SEC           60     条件が続く間、同じ種類の警告を再び出すまでの最短間隔（0 は再通知しない）
#   cgroup v2 の memory.events の oom_kill・max の増加は、常に警告する（取得できる場合）
MEM_LOW_AVAIL_MIB=256
MEM_SWAP_GROWTH_MIB=256
MEM_PSI_SOME_AVG10_PCT=10
MEM_WARN_REPEAT_SEC=60
# メモリの統計の読み取り元（テスト用ルートの指定時は mem_sources_init がその下の擬似ファイルに切り替える）
MEMINFO_FILE=/proc/meminfo
VMSTAT_FILE=/proc/vmstat
PSI_MEM_FILE=/proc/pressure/memory
CGROUP_MEM_DIR=""         # cgroup v2 のメモリの統計のディレクトリ（取得できない場合は空）
CGROUP_MEM_REASON=""
PSI_AVAILABLE=0
KILL_GRACE_SEC=15         # 中断時、SIGTERM から SIGKILL までの猶予

# 処理ごとのタイムアウト（秒。STEP 10-3b）。環境変数で上書きできる（正の整数のみ。不正な値は 60）
#   変数名                               既定値  対象
#   CC_MUSE_TIMEOUT_UNITY_STARTUP_SEC     900    2b. Unity 起動確認・ライセンスエラー検知
#   CC_MUSE_TIMEOUT_BLENDER_SEC           600    3. Blender（FBX 生成）
#   CC_MUSE_TIMEOUT_UNITY_SCENE_SEC       900    4. Unity（シーン生成）
#   CC_MUSE_TIMEOUT_WEBGL_SEC            3600    5. Unity（WebGL ビルド）
#   CC_MUSE_TIMEOUT_ZIP_SEC               300    7. ZIP 作成
TIMEOUT_UNITY_STARTUP_SEC=900
TIMEOUT_BLENDER_SEC=600
TIMEOUT_UNITY_SCENE_SEC=900
TIMEOUT_WEBGL_SEC=3600
TIMEOUT_ZIP_SEC=300
readonly TIMEOUT_MAX_SEC=604800   # 受け付ける上限（7 日）。桁あふれ・誤入力の防止

# ============================================================================
# 終了コード
# ============================================================================
EXIT_ARGS=2
EXIT_LICENSE=198
EXIT_PRECHECK=60
EXIT_GIT=61
EXIT_COPY=62
EXIT_BLENDER=63
EXIT_FBX=64
EXIT_WEBGL_VERIFY=65
EXIT_ZIP=66
EXIT_TIMEOUT=67           # 処理が上限時間を超えたため停止した（STEP 10-3b）

# ============================================================================
# 状態
# ============================================================================
DO_PULL=0
DO_FETCH=1
RUN_ID="$(date +%Y%m%d_%H%M%S)_$$"
RUN_LOG_DIR="${LOG_ROOT}/pipeline/${RUN_ID}"
PIPELINE_LOG="${RUN_LOG_DIR}/pipeline.log"
SUMMARY_FILE="${RUN_LOG_DIR}/summary.txt"
PIPELINE_START="$(date +%s)"

CURRENT_STEP="初期化"
CHILD_PID=""              # 監視中の子プロセス（setsid で独立したプロセスグループのリーダー）
CHILD_PGID=""             # 監視中の子プロセスのプロセスグループ ID（リーダー終了後も停止対象の特定に使う）
SELF_PGID="$(ps -o pgid= -p "$$" 2>/dev/null | tr -d ' ' || true)"  # パイプライン自身のプロセスグループ
STAGING_DIR=""            # 作成中の検証用コピー（一時）。中断・失敗時に削除する
ZIP_TMP=""                # 作成中の一時 ZIP。中断・失敗時に削除する
GIT_SHA="(未取得)"
SUMMARY_ROWS=()           # "ステップ|結果|終了コード|処理時間|ピークメモリ|最小 MemAvailable|最大スワップ使用量"
SUMMARY_NOTES=()
FINISHED=0
WEBGL_STEP_START=0

# 直近の run_monitored の計測結果
LAST_STATUS=0
LAST_DURATION=0
LAST_PEAK_KIB=0
LAST_MIN_AVAIL_KIB=0
LAST_MAX_SWAP_KIB=0

# ============================================================================
# ログ
# ============================================================================
ts() { date '+%Y-%m-%d %H:%M:%S'; }

log() {
    local line
    line="[$(ts)] [run_pipeline] $*"
    printf '%s\n' "${line}"
    if [[ -d "${RUN_LOG_DIR}" ]]; then printf '%s\n' "${line}" >>"${PIPELINE_LOG}"; fi
}

warn() { log "WARNING: $*"; }

err() {
    local line
    line="[$(ts)] [run_pipeline] ERROR: $*"
    printf '%s\n' "${line}" >&2
    if [[ -d "${RUN_LOG_DIR}" ]]; then printf '%s\n' "${line}" >>"${PIPELINE_LOG}"; fi
}

section() { log "========== $* =========="; }

# テスト用の停止点（テスト用のルートを指定した場合だけ有効）
test_hook() {
    [[ -n "${TEST_ROOT}" ]] || return 0
    if [[ "${CC_MUSE_PIPELINE_TEST_PAUSE_AT:-}" == "$1" ]]; then
        local pause_file="${TEST_ROOT}/pause.$1"
        : >"${pause_file}"
        while [[ -e "${pause_file}" ]]; do sleep 0.1; done
    fi
    return 0
}

usage() { sed -n '2,38p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

# ============================================================================
# 失敗・中断時の処理
# ============================================================================

# 失敗を記録して終了する（後続の処理は実行しない）
fail() {
    local code="$1"; shift
    err "$*"
    err "失敗したステップ: ${CURRENT_STEP}（終了コード ${code}）"
    err "ログ: ${RUN_LOG_DIR}"
    exit "${code}"
}

# プロセスグループ ID が停止対象として安全か（パイプライン自身・init・不正な値には送らない）。
# 数値の確認だけであり、これだけでは停止を許可しない（verify_group で起動したグループとの同一性も確認する）
is_safe_pgid() {
    local pgid="$1"
    [[ "${pgid}" =~ ^[0-9]+$ ]] || return 1
    (( pgid > 1 )) || return 1
    [[ "${pgid}" != "$$" ]] || return 1
    [[ -z "${SELF_PGID}" || "${pgid}" != "${SELF_PGID}" ]] || return 1
    return 0
}

# 指定したプロセスグループに属する、終了していない（ゾンビでない）プロセスを "PID コマンド" 形式で列挙する
group_members() {
    ps -e -o pid=,pgid=,stat=,comm= 2>/dev/null \
        | awk -v g="$1" '$2 == g && $3 !~ /^Z/ {print $1 " " $4}' 2>/dev/null || true
}

# ----------------------------------------------------------------------------
# 停止対象の同一性（STEP 10-3b）
#   PID・PGID の数値の一致だけでは停止を許可しない。起動時に記録した識別情報と照合する:
#   - リーダー: PID・/proc/PID/stat の starttime（CHILD_START）・親が このスクリプト（$$）
#   - グループ: CHILD_PGID（起動したリーダーの PID）と一致し、メンバーのうち少なくとも 1 つが、リーダーの生存を確認した間に
#     記録したプロセス（PID と starttime。CHILD_KNOWN）または起動したリーダー自身であること。所有者（実効 UID）が同じであること。
#     Linux では、グループに属するプロセスが 1 つでも残っている間は、その PGID の番号は再利用されない。
#     記録済みのメンバーが同じグループに残っていれば、そのグループは起動したグループである。
#   - 同一性を確認できない場合はシグナルを送らず、残っているプロセスを記録する（安全側）
# ----------------------------------------------------------------------------
CHILD_START=""            # 起動したリーダーの starttime（/proc/PID/stat の 22 番目）
CONFIRM_PENDING_FAULT=0   # テスト用の失敗点 pgid_pending_once を使ったか
declare -A CHILD_KNOWN=() # リーダーの生存を確認した間に記録した、グループのメンバー（PID → starttime）
STOPPING=0                # 停止処理の中（テスト用の失敗点の判定に使う）
STOP_PHASE=""             # before_term / after_term
STOP_RESULT=""            # none / term / kill / unsafe / refused / refused_kill
STOP_REMAINING=""         # 停止できなかった（残っている）プロセス

# テスト用の失敗点（CC_MUSE_PIPELINE_TEST_ROOT の指定時のみ）
#   カンマ区切りで複数指定できる（例: pgid_pending_once:3,stop_identity_unreadable）
test_fault() { [[ -n "${TEST_ROOT}" && ",${CC_MUSE_PIPELINE_TEST_FAIL_AT:-}," == *",$1,"* ]]; }

# /proc/PID/stat・status から識別情報を読む（外部コマンドを使わない）。読めなければ 1
#   結果: PI_STATE PI_PPID PI_PGRP PI_SID PI_START PI_UID（実効 UID）
proc_info() {
    local pid="$1" line rest k ruid euid
    local -a pf=()
    PI_STATE=""; PI_PPID=""; PI_PGRP=""; PI_SID=""; PI_START=""; PI_UID=""
    [[ "${pid}" =~ ^[1-9][0-9]*$ ]] || return 1
    if (( STOPPING == 1 )) && test_fault stop_identity_unreadable; then return 1; fi
    { IFS= read -r line <"/proc/${pid}/stat"; } 2>/dev/null || return 1
    rest="${line##*) }"
    read -r -a pf <<<"${rest}"
    (( ${#pf[@]} >= 20 )) || return 1
    PI_STATE="${pf[0]}"; PI_PPID="${pf[1]}"; PI_PGRP="${pf[2]}"; PI_SID="${pf[3]}"; PI_START="${pf[19]}"
    while IFS=$' \t' read -r k ruid euid _; do
        if [[ "${k}" == Uid: ]]; then PI_UID="${euid}"; : "${ruid}"; break; fi
    done 2>/dev/null <"/proc/${pid}/status" || true
    [[ "${PI_PPID}" =~ ^[0-9]+$ && "${PI_PGRP}" =~ ^[0-9]+$ && "${PI_SID}" =~ ^[0-9]+$ && "${PI_START}" =~ ^[0-9]+$ && "${PI_UID}" =~ ^[0-9]+$ ]] || return 1
    return 0
}

# 停止処理の中で、テスト用に同一性の不一致（PID・PGID の再利用）を模擬する
stop_identity_fault() {
    (( STOPPING == 1 )) || return 1
    test_fault leader_reused_before_stop && return 0
    test_fault pgid_reuse && return 0
    [[ "${STOP_PHASE}" == after_term ]] && test_fault leader_reused_after_term && return 0
    return 1
}

# 起動したリーダーの状態（PID・starttime・親で同一性を確認する）
#   0 = 同じプロセスとして動いている
#   2 = 同じプロセスだが終了済み（ゾンビ。bash がまだ回収していない。シグナルの対象ではない）
#   1 = 同一性を確認できない（識別情報を読めない・starttime や親が異なる・回収済み）
leader_state() {
    [[ -n "${CHILD_PID}" && -n "${CHILD_START}" ]] || return 1
    stop_identity_fault && return 1
    proc_info "${CHILD_PID}" || return 1
    [[ "${PI_START}" == "${CHILD_START}" && "${PI_PPID}" == "$$" ]] || return 1
    [[ "${PI_STATE}" != Z* ]] || return 2
    return 0
}

# 起動したリーダーが、同じプロセスとして動いているか（PID・starttime・親・ゾンビでない）
leader_is_ours() {
    local rc=0
    leader_state || rc=$?
    (( rc == 0 ))
}

# 監視中のコマンドが動いているか（識別情報を記録できた場合は同一性で判定する）
child_running() {
    if [[ -n "${CHILD_START}" ]]; then
        leader_is_ours
    else
        [[ -n "${CHILD_PID}" ]] && kill -0 "${CHILD_PID}" 2>/dev/null
    fi
}

# リーダーの生存を確認している間に、グループのメンバー（PID・starttime）を記録する（監視ループから呼ぶ）
record_group_members() {
    local p
    local -A seen=()
    [[ -n "${CHILD_PGID}" && "${CHILD_PGID}" == "${CHILD_PID}" ]] || return 0
    leader_is_ours || return 0
    while read -r p _; do
        [[ -n "${p}" ]] || continue
        if proc_info "${p}" && [[ "${PI_PGRP}" == "${CHILD_PGID}" && "${PI_STATE}" != Z* ]]; then
            seen[${p}]="${PI_START}"
        fi
    done <<<"$(group_members "${CHILD_PGID}")"
    # 一覧の取得の後もリーダーが同じグループで動いていれば、一覧はこのグループのもの
    leader_is_ours || return 0
    for p in "${!seen[@]}"; do CHILD_KNOWN[${p}]="${seen[${p}]}"; done
}

# 指定したグループが、起動したグループと同一か（数値の一致だけでは許可しない）。理由は VERIFY_REASON
verify_group() {
    local pgid="$1" p
    VERIFY_REASON=""
    if [[ -z "${pgid}" || "${pgid}" != "${CHILD_PGID}" ]]; then VERIFY_REASON="起動したプロセスグループではありません"; return 1; fi
    if stop_identity_fault; then VERIFY_REASON="記録した識別情報（starttime）と一致するメンバーがいません（PID・PGID の再利用の可能性）"; return 1; fi
    while read -r p _; do
        [[ -n "${p}" ]] || continue
        proc_info "${p}" || continue
        [[ "${PI_STATE}" != Z* && "${PI_PGRP}" == "${pgid}" && "${PI_SID}" == "${pgid}" && "${PI_UID}" == "${EUID}" ]] || continue
        if [[ "${p}" == "${CHILD_PID}" && -n "${CHILD_START}" && "${PI_START}" == "${CHILD_START}" ]]; then return 0; fi
        if [[ -n "${CHILD_KNOWN[${p}]:-}" && "${CHILD_KNOWN[${p}]}" == "${PI_START}" ]]; then return 0; fi
    done <<<"$(group_members "${pgid}")"
    VERIFY_REASON="記録した識別情報（PID・starttime・所有者）と一致するメンバーがいないか、識別情報を読めません"
    return 1
}

members_text() { group_members "$1" | tr '\n' ' ' | sed 's/ *$//'; }

# 停止を拒否した場合の診断（判定の後に呼ぶ。判定・シグナルの送信には影響しない）。
#   起動時の記録（PID・PGID・starttime・親）と、対象の現在の識別情報をログに残す。コマンドライン引数は出力しない
log_stop_diag() {
    local pgid="${1:-}" p job=no known
    child_job_running "${CHILD_PID:-}" && job=yes
    err "停止の診断: 段階 ${STOP_PHASE:-不明}、このスクリプト PID $$（PGID ${SELF_PGID:-不明}）、記録: リーダー PID ${CHILD_PID:-なし}・starttime ${CHILD_START:-なし}・PGID ${CHILD_PGID:-なし}・記録済みメンバー ${#CHILD_KNOWN[@]} 件、リーダーは未回収の子プロセス: ${job}"
    if [[ -n "${CHILD_PID:-}" ]]; then
        if proc_info "${CHILD_PID}"; then
            err "停止の診断: リーダー PID ${CHILD_PID}: 状態 ${PI_STATE}、親 ${PI_PPID}、PGID ${PI_PGRP}、SID ${PI_SID}、starttime ${PI_START}（記録 ${CHILD_START:-なし}）、UID ${PI_UID}"
        else
            err "停止の診断: リーダー PID ${CHILD_PID}: 識別情報を読めません（終了・回収済み、またはテスト用の失敗点）"
        fi
    fi
    [[ -n "${pgid}" ]] || return 0
    while read -r p _; do
        [[ -n "${p}" ]] || continue
        known="${CHILD_KNOWN[${p}]:-なし}"
        if proc_info "${p}"; then
            err "停止の診断: メンバー PID ${p}（$(cat -- "/proc/${p}/comm" 2>/dev/null || echo '?')）: 状態 ${PI_STATE}、親 ${PI_PPID}、PGID ${PI_PGRP}、SID ${PI_SID}、starttime ${PI_START}（記録 ${known}）、UID ${PI_UID}"
        else
            err "停止の診断: メンバー PID ${p}: 識別情報を読めません（記録 ${known}）"
        fi
    done <<<"$(group_members "${pgid}")"
}

# プロセスグループを停止する。リーダーが先に終了していても、同じグループに残った（記録済みのメンバーで同一性を確認できる）
# プロセスを停止する。SIGTERM を送り、KILL_GRACE_SEC 秒以内に終了しなければ、同一性を再確認してから SIGKILL を送る。
# 同一性を確認できない場合はシグナルを送らない。結果は STOP_RESULT・STOP_REMAINING
stop_group() {
    local prev="${STOPPING}"
    STOPPING=1
    stop_group_impl "$1"
    STOPPING="${prev}"
    STOP_PHASE=""
}
stop_group_impl() {
    local pgid="$1" members waited=0
    STOP_RESULT="none"; STOP_REMAINING=""; STOP_PHASE="before_term"
    [[ -n "${pgid}" ]] || return 0
    if ! is_safe_pgid "${pgid}"; then
        warn "プロセスグループ ID ${pgid} はパイプライン自身または不正な値のため、シグナルを送りません"
        STOP_RESULT="unsafe"
        STOP_REMAINING="$(members_text "${pgid}")"
        return 0
    fi
    members="$(members_text "${pgid}")"
    [[ -n "${members}" ]] || return 0
    if ! verify_group "${pgid}"; then
        err "プロセスグループ ${pgid} は起動したグループと同一であることを確認できないため、シグナルを送りません（${VERIFY_REASON}）。残っているプロセス: ${members}"
        STOP_RESULT="refused"; STOP_REMAINING="${members}"
        log_stop_diag "${pgid}"
        return 0
    fi

    warn "プロセスグループ ${pgid} のプロセスを停止します: ${members}"
    STOP_RESULT="term"
    kill -TERM -- "-${pgid}" 2>/dev/null || true
    STOP_PHASE="after_term"
    while [[ -n "$(group_members "${pgid}")" ]] && (( waited < KILL_GRACE_SEC )); do
        sleep 1
        waited=$((waited + 1))
    done
    members="$(members_text "${pgid}")"
    if [[ -n "${members}" ]]; then
        if ! verify_group "${pgid}"; then
            err "SIGTERM の後に残っているプロセスを、起動したグループと同一であると確認できないため、SIGKILL を送りません（${VERIFY_REASON}）: ${members}"
            STOP_RESULT="refused_kill"; STOP_REMAINING="${members}"
            log_stop_diag "${pgid}"
            return 0
        fi
        warn "SIGTERM から ${KILL_GRACE_SEC} 秒以内に停止しなかったため SIGKILL を送ります: ${members}"
        STOP_RESULT="kill"
        kill -KILL -- "-${pgid}" 2>/dev/null || true
        waited=0
        while [[ -n "$(group_members "${pgid}")" ]] && (( waited < 5 )); do
            sleep 1
            waited=$((waited + 1))
        done
    fi
    members="$(members_text "${pgid}")"
    if [[ -n "${members}" ]]; then
        err "プロセスグループ ${pgid} のプロセスが残っています: ${members}"
        STOP_REMAINING="${members}"
    fi
}

# 監視中の子プロセスとそのプロセスグループを停止する（バックグラウンドプロセスを残さない）。
# プロセスグループを確認できなかった場合などに、リーダーが残っていれば、同一性（PID・starttime・親）を確認できる場合だけ直接停止する
stop_child() {
    local prev="${STOPPING}"
    STOPPING=1
    stop_child_impl
    STOPPING="${prev}"
    STOP_PHASE=""
}
# bash がこの PID の子プロセスをまだ回収していない（実行中）か。回収前の PID は再利用されない
child_job_running() {
    local j
    for j in $(jobs -rp); do [[ "${j}" == "$1" ]] && return 0; done
    return 1
}
# 起動した子プロセスの識別情報を確認・記録する（1 回）。bash がまだ回収していない子プロセス（PID は再利用されない）について、
# 親がこのスクリプトであることを確認して starttime を記録し、setsid 済み（PGID・SID が自身の PID）ならグループも確定する。
# 戻り値: 0 = グループを確定、2 = リーダーの識別情報だけ記録（setsid の前）、1 = 確認できない
confirm_child() {
    child_job_running "${CHILD_PID}" || return 1
    proc_info "${CHILD_PID}" || return 1
    [[ "${PI_STATE}" != Z* && "${PI_PPID}" == "$$" ]] || return 1
    [[ -n "${CHILD_START}" ]] || CHILD_START="${PI_START}"
    [[ "${PI_START}" == "${CHILD_START}" ]] || return 1
    test_fault pgid_unconfirmed && return 2   # テスト用: グループを確定できない場合（リーダーの直接停止）を模擬する
    # テスト用: 指定したステップの最初の確認だけ setsid の前として扱う（グループの確定前に中断された場合を確実に再現する）
    if test_fault "pgid_pending_once:${CURRENT_STEP%%.*}" && (( CONFIRM_PENDING_FAULT == 0 )); then CONFIRM_PENDING_FAULT=1; return 2; fi
    if [[ "${PI_PGRP}" == "${CHILD_PID}" && "${PI_SID}" == "${CHILD_PID}" ]] && is_safe_pgid "${PI_PGRP}"; then
        CHILD_PGID="${PI_PGRP}"
        CHILD_KNOWN[${CHILD_PID}]="${PI_START}"
        return 0
    fi
    return 2
}
stop_child_impl() {
    local pid="${CHILD_PID}" pgid="${CHILD_PGID}" n skip_wait=0 lrc=0
    [[ -n "${pid}" || -n "${pgid}" ]] || return 0
    STOP_RESULT="none"; STOP_REMAINING=""
    # 起動直後（グループの確定の前）に中断された場合は、ここで確認する（回収前の子プロセスに限る）。
    # リーダーの識別情報だけを記録した後（setsid の前の確認の後）に中断された場合も、グループを確定できれば グループごと停止する
    # （同一性の確認は confirm_child のまま: 親・starttime・PGID・SID が一致する場合だけ確定する）
    if [[ -n "${pid}" && -z "${pgid}" ]]; then
        confirm_child && pgid="${CHILD_PGID}"
    fi
    if [[ -n "${pgid}" ]]; then stop_group_impl "${pgid}"; fi
    STOP_PHASE="before_term"
    if [[ -n "${pid}" ]] && child_job_running "${pid}"; then
        # リーダーがまだ回収されていない（グループの停止で終了しなかった、終了直後で回収前、またはグループを確認できなかった）
        lrc=0; leader_state || lrc=$?
        # 確認の間に bash が回収した（終了した）場合は、識別情報を読めなくても残留ではない（その PID にはシグナルを送らない）
        if (( lrc == 1 )) && ! child_job_running "${pid}"; then lrc=3; fi
        if (( lrc == 2 || lrc == 3 )); then
            # 終了済み（ゾンビで starttime・親が一致、または回収済み）。シグナルは送らず、下の wait で回収する
            log "リーダー（PID ${pid}）は終了済みです（$( (( lrc == 2 )) && echo 回収前 || echo 回収済み)）。シグナルは送りません"
        elif [[ "${STOP_RESULT}" == refused* || "${STOP_RESULT}" == unsafe ]] || (( lrc != 0 )); then
            if [[ "${STOP_RESULT}" != refused* ]]; then
                err "PID ${pid} を起動した子プロセスと同一であると確認できないため、シグナルを送りません"
                STOP_RESULT="refused"
                log_stop_diag "${pgid}"
            fi
            STOP_REMAINING="${STOP_REMAINING:-${pid}}"
            skip_wait=1
        else
            warn "リーダー（PID ${pid}）が残っているため、直接停止します"
            kill -TERM "${pid}" 2>/dev/null || true
            STOP_PHASE="after_term"
            [[ "${STOP_RESULT}" == none ]] && STOP_RESULT="term"
            for (( n = 0; n < 10; n++ )); do
                child_job_running "${pid}" || break
                sleep 0.1
            done
            if child_job_running "${pid}"; then
                lrc=0; leader_state || lrc=$?
                if (( lrc == 1 )) && ! child_job_running "${pid}"; then lrc=3; fi
                if (( lrc == 0 )); then
                    warn "リーダー（PID ${pid}）が SIGTERM で終了しないため SIGKILL を送ります"
                    kill -KILL "${pid}" 2>/dev/null || true
                    STOP_RESULT="kill"
                elif (( lrc == 2 || lrc == 3 )); then
                    log "リーダー（PID ${pid}）は SIGTERM で終了しました。SIGKILL は送りません"
                else
                    err "SIGTERM の後、PID ${pid} を起動した子プロセスと同一であると確認できないため、SIGKILL を送りません"
                    STOP_RESULT="refused_kill"; STOP_REMAINING="${pid}"; skip_wait=1
                    log_stop_diag "${pgid}"
                fi
            fi
        fi
    fi
    # 終了を確認できない（同一性を確認できず停止しなかった）プロセスは待たない
    if [[ -n "${pid}" ]] && (( skip_wait == 0 )); then wait "${pid}" 2>/dev/null || true; fi
    CHILD_PID=""
    CHILD_PGID=""
    CHILD_START=""
    CHILD_KNOWN=()
}

# 作成途中の一時ファイル・一時ディレクトリを削除する（パイプラインが作成した固定パターンのものだけ）
# 今回の一時 ZIP を削除する（公開の確定前で、同一性を確認できた場合だけ）
#   条件: パスが今回の実行のもの、通常のファイル（シンボリックリンクでない）、作成時に記録した dev・inode と一致、所有者が実行ユーザー、リンク数 1。
#   識別情報が不明（作成の前・記録の前に終了した、ログを読めない）・不一致・公開の確定後は、削除せずに警告する（保全を優先する）。
#   バックアップの一時ファイル（.previous.tmp.<実行 ID>）はこのスクリプトでは削除しない（残っていれば報告する）
remove_zip_temporaries() {
    local cur
    if [[ -n "${ZIP_TMP}" && "${ZIP_TMP}" == *".tmp.${RUN_ID}" && "${ZIP_TMP}" != *".previous.tmp.${RUN_ID}" ]] && [[ -e "${ZIP_TMP}" || -L "${ZIP_TMP}" ]]; then
        zip_read_tmp_identity
        cur="$(stat -c '%F|%d|%i|%u|%h' -- "${ZIP_TMP}" 2>/dev/null || true)"
        if [[ "${ZIP_COMMIT_STATE:-}" == committed ]]; then
            warn "ZIP の公開は確定済みのため、一時 ZIP のパスにあるものを削除しません（内容を確認して手動で削除してください）: ${ZIP_TMP}"
        elif [[ -z "${ZIP_TMP_INO:-}" || -z "${ZIP_TMP_DEV:-}" ]]; then
            warn "一時 ZIP の識別情報（dev・inode）を確認できないため削除しません（内容を確認して手動で削除してください）: ${ZIP_TMP}"
        elif [[ -L "${ZIP_TMP}" || "${cur}" != "regular file|${ZIP_TMP_DEV}|${ZIP_TMP_INO}|${EUID}|1" && "${cur}" != "regular empty file|${ZIP_TMP_DEV}|${ZIP_TMP_INO}|${EUID}|1" ]]; then
            warn "一時 ZIP が作成したもの（通常のファイル・dev・inode・所有者・リンク数）と一致しないため削除しません: ${ZIP_TMP}"
        else
            rm -f -- "${ZIP_TMP}" && log "作成途中の一時 ZIP を削除しました（既存の ZIP は変更していません）: ${ZIP_TMP}"
        fi
    fi
    if [[ -n "${ZIP_PREV_TMP:-}" ]] && [[ -e "${ZIP_PREV_TMP}" || -L "${ZIP_PREV_TMP}" ]]; then
        warn "ZIP のバックアップの一時ファイルが残っています（削除しません。内容を確認して手動で削除してください）: ${ZIP_PREV_TMP}"
    fi
    ZIP_PREV_TMP=""
}

cleanup_temporaries() {
    remove_zip_temporaries
    ZIP_TMP=""
    if [[ -n "${STAGING_DIR}" ]]; then
        remove_staging_dir "${STAGING_DIR}"
    fi
    STAGING_DIR=""
    # Blender の一時領域（公開前に失敗・中断した場合だけ残っている。目印の実行 ID が今回のものだけを削除する）
    if [[ -n "${BLENDER_STAGING:-}" ]]; then
        remove_blender_staging "${BLENDER_STAGING}"
    fi
    BLENDER_STAGING=""
}

on_signal() {
    local signal="$1" code="$2"
    trap - INT TERM
    INTERRUPT_SIGNAL="${signal}"
    err "${signal} を受信したため中断します（実行中のステップ: ${CURRENT_STEP}）"
    stop_child
    add_row "${CURRENT_STEP}" "中断" "${code}" no-metrics
    exit "${code}"
}

on_err() {
    local status="$1" line="$2" command="$3"
    err "想定外のエラー: ${BASH_SOURCE[1]:-run_pipeline.sh}:${line}: '${command}'（終了コード ${status}）"
}

on_exit() {
    local status="$?"
    trap - ERR
    set +e
    stop_child
    note_zip_state
    cleanup_temporaries
    record_run_end "${status}"
    if (( FINISHED == 0 )); then
        check_webgl_leftovers
        add_note "パイプラインは完了していません（終了コード ${status}、ステップ: ${CURRENT_STEP}）"
        print_summary "${status}"
    fi
    exit "${status}"
}

trap 'on_err "$?" "${LINENO}" "${BASH_COMMAND}"' ERR
trap 'on_signal SIGINT 130' INT
trap 'on_signal SIGTERM 143' TERM
trap on_exit EXIT

# ============================================================================
# メモリ・時間の計測
# ============================================================================

meminfo_kib() {
    # $1: MemAvailable / SwapTotal / SwapFree など
    awk -v key="$1:" '$1 == key {print $2; exit}' "${MEMINFO_FILE}" 2>/dev/null || echo 0
}

swap_used_kib() {
    local total free
    total="$(meminfo_kib SwapTotal)"; free="$(meminfo_kib SwapFree)"
    # 数値でない値は算術式に入れない（set -u で未定義の変数として扱われ、スクリプトが止まるため）。取得できない場合は 0
    if [[ "${total}" =~ ^[0-9]{1,18}$ && "${free}" =~ ^[0-9]{1,18}$ ]] && (( 10#${free} <= 10#${total} )); then
        echo $(( 10#${total} - 10#${free} ))
    else
        echo 0
    fi
}

# 指定 PID の子孫と、指定プロセスグループに属するプロセスの RSS 合計（KiB）。
# リーダーの終了後に残ったプロセスも数える。取得できない場合は 0（監視の失敗で本体を止めない）
tree_rss_kib() {
    ps -e -o pid=,ppid=,pgid=,rss= 2>/dev/null | awk -v root="$1" -v group="${2:-}" '
        { ppid[$1] = $2; pg[$1] = $3; rss[$1] = $4 }
        END {
            total = 0
            for (p in ppid) {
                if (group != "" && pg[p] == group) { total += rss[p]; continue }
                q = p; depth = 0
                while (q != "" && q != 0 && depth < 64) {
                    if (q == root) { total += rss[p]; break }
                    q = ppid[q]; depth++
                }
            }
            print total + 0
        }' 2>/dev/null || echo 0
}

# KiB を MiB（1 MiB = 1024 KiB）に四捨五入して表示する（整数演算。端数がちょうど 0.5 MiB の場合は切り上げ）。
# summary・pipeline.log の表示に使う。履歴（kib_to_mib）は切り捨てのため、同じ KiB の値でも最大 1 MiB 小さくなる。
# 数値でない値は 0 として表示する
fmt_mib() {
    local k="${1:-0}"
    [[ "${k}" =~ ^[0-9]{1,18}$ ]] || k=0
    echo "$(( (10#${k} + 512) / 1024 )) MiB"
}

show_memory() {
    log "メモリ状況（$1）:"
    if command -v free >/dev/null 2>&1; then
        free -h | sed 's/^/    /' | tee -a "${PIPELINE_LOG}"
    fi
    local avail
    avail="$(meminfo_kib MemAvailable)"
    if ! is_uint "${avail}"; then
        log "MemAvailable: 取得できません（${MEMINFO_FILE} の値がないか不正です）、スワップ使用量: $(fmt_mib "$(swap_used_kib)")"
        return 0
    fi
    log "MemAvailable: $(fmt_mib "${avail}")、スワップ使用量: $(fmt_mib "$(swap_used_kib)")"
    if (( PSI_AVAILABLE == 1 )) && mem_read_psi; then log "PSI（メモリ）: ${MS_PSI_TEXT}"; fi
    if [[ -n "${CGROUP_MEM_DIR}" ]]; then mem_read_cgroup || true; log "cgroup v2（メモリ）: $(mem_cgroup_text)"; fi
    if (( 10#${avail} / 1024 < MEM_WARN_MIB )); then
        warn "空きメモリが ${MEM_WARN_MIB} MiB 未満です。他のプロセスを停止してから実行することを推奨します（処理は継続します）"
    fi
}

# ============================================================================
# メモリの診断（STEP 10-3d）。診断の記録だけで、処理の継続・停止・終了コードには影響しない。
#   統計を読めない・値が不正な場合も、パイプラインを失敗させない（その値を使わずに続ける）。
#   毎秒の読み取りは bash の組み込みの read だけで行い、外部コマンドを起動しない（計測の負荷を増やさない）
# ============================================================================
is_uint() { [[ "${1:-}" =~ ^[0-9]{1,18}$ ]]; }

# KiB の値を「N MiB（K KiB）」で表示する（取得できない場合は「取得できません」）
fmt_kib() { if is_uint "${1:-}"; then echo "$(fmt_mib "$1")（$1 KiB）"; else echo "取得できません"; fi; }

# /proc/meminfo の MemAvailable とスワップ使用量（SwapTotal - SwapFree）を読む（KiB。欠落・不正は空）
MS_AVAIL=""; MS_SWAP_USED=""
mem_read_meminfo() {
    local k v avail="" total="" free=""
    MS_AVAIL=""; MS_SWAP_USED=""
    while read -r k v _ || [[ -n "${k}" ]]; do
        case "${k}" in
            MemAvailable:) avail="${v}" ;;
            SwapTotal:) total="${v}" ;;
            SwapFree:) free="${v}" ;;
        esac
    done 2>/dev/null <"${MEMINFO_FILE}" || true
    is_uint "${avail}" && MS_AVAIL="$(( 10#${avail} ))"
    if is_uint "${total}" && is_uint "${free}" && (( 10#${free} <= 10#${total} )); then
        MS_SWAP_USED="$(( 10#${total} - 10#${free} ))"
    fi
    [[ -n "${MS_AVAIL}" && -n "${MS_SWAP_USED}" ]]
}

# PSI（/proc/pressure/memory）を読む。some・full の avg10 を 0.01% 単位の整数で MS_PSI_SOME・MS_PSI_FULL に入れる
#   戻り値: 0 = 読めた / 1 = ない・読めない / 2 = 値が不正（MS_PSI_REASON に理由）
MS_PSI_SOME=""; MS_PSI_FULL=""; MS_PSI_TEXT=""; MS_PSI_REASON=""
mem_read_psi() {
    local kind a10 a60 _rest some="" full="" st="" ft=""
    MS_PSI_SOME=""; MS_PSI_FULL=""; MS_PSI_TEXT=""; MS_PSI_REASON=""
    if [[ ! -r "${PSI_MEM_FILE}" ]]; then
        MS_PSI_REASON="${PSI_MEM_FILE} がありません（カーネルが PSI に対応していない、または無効）"; return 1
    fi
    while read -r kind a10 a60 _rest || [[ -n "${kind}" ]]; do
        [[ "${kind}" == some || "${kind}" == full ]] || continue
        a10="${a10#avg10=}"; a60="${a60#avg60=}"
        if [[ ! "${a10}" =~ ^[0-9]{1,3}\.[0-9]{2}$ || ! "${a60}" =~ ^[0-9]{1,3}\.[0-9]{2}$ ]]; then
            MS_PSI_REASON="${PSI_MEM_FILE} の ${kind} の値が不正です"; return 2
        fi
        if [[ "${kind}" == some ]]; then
            some="$(( 10#${a10/./} ))"; st="some avg10=${a10}% avg60=${a60}%"
        else
            full="$(( 10#${a10/./} ))"; ft="full avg10=${a10}% avg60=${a60}%"
        fi
    done 2>/dev/null <"${PSI_MEM_FILE}" || true
    if [[ -z "${some}" ]]; then
        MS_PSI_REASON="${PSI_MEM_FILE} に some の行がありません"; return 2
    fi
    MS_PSI_SOME="${some}"; MS_PSI_FULL="${full}"
    MS_PSI_TEXT="${st}${ft:+、${ft}}"
    return 0
}

# 0.01% 単位の整数を「12.34%」で表示する
fmt_pct100() { if is_uint "${1:-}"; then printf '%d.%02d%%' "$(( $1 / 100 ))" "$(( $1 % 100 ))"; else echo "記録なし"; fi; }

# cgroup v2 のメモリの統計を読む（CGROUP_MEM_DIR がある場合だけ。KiB・件数）
#   memory.current・memory.peak（ない版もある）・memory.max（max は上限なし）・memory.swap.current・memory.events（oom・oom_kill・max・high）
#   戻り値: 0 = 読めた / 1 = 取得できない環境 / 2 = 値が不正、または読めないファイルがある（MS_CG_REASON に理由。読めた値は使う）
#   事前確認の時点であったファイル（CG_PRESENT）が実行中に読めなくなった場合（cgroup の削除・移動など）は、「値が不正」と分けて「読めません」と報告する
declare -A CG_PRESENT=()
MS_CG_CURRENT=""; MS_CG_PEAK=""; MS_CG_MAX=""; MS_CG_SWAP=""; MS_CG_OOM=""; MS_CG_OOM_KILL=""; MS_CG_EV_MAX=""; MS_CG_EV_HIGH=""; MS_CG_REASON=""
mem_read_cgroup() {
    local d="${CGROUP_MEM_DIR}" v k n f bad="" gone=""
    MS_CG_CURRENT=""; MS_CG_PEAK=""; MS_CG_MAX=""; MS_CG_SWAP=""; MS_CG_OOM=""; MS_CG_OOM_KILL=""; MS_CG_EV_MAX=""; MS_CG_EV_HIGH=""; MS_CG_REASON=""
    [[ -n "${d}" ]] || return 1
    # memory.current は必須。ほかは、あるものだけ読む（事前確認の時点であったものが読めなければ報告する）
    for f in memory.current memory.peak memory.max memory.swap.current memory.events; do
        if [[ ! -r "${d}/${f}" ]]; then
            [[ "${f}" == memory.current || -n "${CG_PRESENT[${f}]:-}" ]] && gone+=" ${f}"
        fi
    done
    v=""; { IFS= read -r v <"${d}/memory.current"; } 2>/dev/null || true
    if is_uint "${v}"; then MS_CG_CURRENT="$(( 10#${v} / 1024 ))"; elif [[ -r "${d}/memory.current" ]]; then bad+=" memory.current"; fi
    if [[ -r "${d}/memory.peak" ]]; then
        v=""; { IFS= read -r v <"${d}/memory.peak"; } 2>/dev/null || true
        if is_uint "${v}"; then MS_CG_PEAK="$(( 10#${v} / 1024 ))"; else bad+=" memory.peak"; fi
    fi
    if [[ -r "${d}/memory.max" ]]; then
        v=""; { IFS= read -r v <"${d}/memory.max"; } 2>/dev/null || true
        if [[ "${v}" == max ]]; then MS_CG_MAX="上限なし"
        elif is_uint "${v}"; then MS_CG_MAX="$(fmt_kib "$(( 10#${v} / 1024 ))")"
        else bad+=" memory.max"; fi
    fi
    if [[ -r "${d}/memory.swap.current" ]]; then
        v=""; { IFS= read -r v <"${d}/memory.swap.current"; } 2>/dev/null || true
        if is_uint "${v}"; then MS_CG_SWAP="$(( 10#${v} / 1024 ))"; else bad+=" memory.swap.current"; fi
    fi
    if [[ -r "${d}/memory.events" ]]; then
        while read -r k n _ || [[ -n "${k}" ]]; do
            case "${k}" in
                oom|oom_kill|max|high)
                    if ! is_uint "${n}"; then bad+=" memory.events(${k})"; continue; fi
                    case "${k}" in
                        oom) MS_CG_OOM="$(( 10#${n} ))" ;;
                        oom_kill) MS_CG_OOM_KILL="$(( 10#${n} ))" ;;
                        max) MS_CG_EV_MAX="$(( 10#${n} ))" ;;
                        high) MS_CG_EV_HIGH="$(( 10#${n} ))" ;;
                    esac ;;
            esac
        done 2>/dev/null <"${d}/memory.events" || true
    fi
    if [[ -n "${gone}" ]]; then MS_CG_REASON="読めません:${gone}（実行中に cgroup が削除・移動された可能性があります）"; fi
    if [[ -n "${bad}" ]]; then MS_CG_REASON+="${MS_CG_REASON:+。}値が不正:${bad}"; fi
    [[ -z "${MS_CG_REASON}" ]] || return 2
    return 0
}

# cgroup の統計の表示（直前の mem_read_cgroup の値）
mem_cgroup_text() {
    echo "memory.current $(fmt_kib "${MS_CG_CURRENT}")、memory.peak $(fmt_kib "${MS_CG_PEAK}")、memory.max ${MS_CG_MAX:-取得できません}、memory.swap.current $(fmt_kib "${MS_CG_SWAP}")、memory.events oom ${MS_CG_OOM:--}・oom_kill ${MS_CG_OOM_KILL:--}・max ${MS_CG_EV_MAX:--}・high ${MS_CG_EV_HIGH:--}"
}

# /proc/vmstat の oom_kill（システム全体の OOM killer の発動回数。Linux 4.13 以降）を MS_VM_OOM に入れる（読めなければ 1）
MS_VM_OOM=""
mem_read_vmstat_oom() {
    local k v
    MS_VM_OOM=""
    [[ -r "${VMSTAT_FILE}" ]] || return 1
    while read -r k v _ || [[ -n "${k}" ]]; do
        if [[ "${k}" == oom_kill ]]; then is_uint "${v}" && MS_VM_OOM="$(( 10#${v} ))"; break; fi
    done 2>/dev/null <"${VMSTAT_FILE}" || true
    [[ -n "${MS_VM_OOM}" ]]
}

# 統計の読み取り元を決め、取得できるかを記録する（事前確認で 1 回。取得できなくても続ける）
mem_sources_init() {
    local cgfile cgroot line path="" rc
    if [[ -n "${TEST_ROOT}" ]]; then
        # テスト用: 擬似の /proc・/sys/fs/cgroup を使う（/proc/meminfo は擬似のものがある場合だけ）
        [[ -e "${TEST_ROOT}/proc/meminfo" ]] && MEMINFO_FILE="${TEST_ROOT}/proc/meminfo"
        VMSTAT_FILE="${TEST_ROOT}/proc/vmstat"
        PSI_MEM_FILE="${TEST_ROOT}/proc/pressure/memory"
        cgfile="${TEST_ROOT}/proc/self/cgroup"; cgroot="${TEST_ROOT}/sys/fs/cgroup"
    else
        cgfile=/proc/self/cgroup; cgroot=/sys/fs/cgroup
    fi
    rc=0; mem_read_psi || rc=$?
    case "${rc}" in
        0) PSI_AVAILABLE=1; log "PSI（メモリ）: ${PSI_MEM_FILE} を記録します（${MS_PSI_TEXT}）" ;;
        2) PSI_AVAILABLE=1; warn "PSI（メモリ）: ${MS_PSI_REASON}。不正な値は使わずに続けます" ;;
        *) PSI_AVAILABLE=0; log "PSI（メモリ）: 取得できません（${MS_PSI_REASON}）。記録せずに続けます" ;;
    esac
    CGROUP_MEM_DIR=""; CGROUP_MEM_REASON=""
    if [[ -r "${cgfile}" ]]; then
        while IFS= read -r line; do
            [[ "${line}" == 0::* ]] && path="${line#0::}"
        done 2>/dev/null <"${cgfile}" || true
        if [[ -z "${path}" ]]; then
            CGROUP_MEM_REASON="cgroup v2 の統一階層ではありません（${cgfile} に 0:: の行がありません）"
        elif [[ "${path}" != /* || "${path}" == *..* ]]; then
            CGROUP_MEM_REASON="cgroup のパスが不正です"
        else
            path="${path%/}"
            if [[ -f "${cgroot}${path}/memory.current" ]]; then
                CGROUP_MEM_DIR="${cgroot}${path}"
            else
                CGROUP_MEM_REASON="${cgroot}${path}/memory.current がありません（ルートの cgroup、またはメモリのコントローラーが無効）"
            fi
        fi
    else
        CGROUP_MEM_REASON="${cgfile} を読めません"
    fi
    CG_PRESENT=()
    if [[ -n "${CGROUP_MEM_DIR}" ]]; then
        for line in memory.peak memory.max memory.swap.current memory.events; do
            [[ -r "${CGROUP_MEM_DIR}/${line}" ]] && CG_PRESENT[${line}]=1
        done
        rc=0; mem_read_cgroup || rc=$?
        log "cgroup v2（メモリ）: ${CGROUP_MEM_DIR} を記録します（$(mem_cgroup_text)）"
        (( rc != 2 )) || warn "cgroup v2（メモリ）: ${MS_CG_REASON}。不正な値は使わずに続けます"
    else
        log "cgroup v2（メモリ）: 取得できません（${CGROUP_MEM_REASON}）。記録せずに続けます"
    fi
    if mem_read_vmstat_oom; then
        log "OOM killer の記録（${VMSTAT_FILE} の oom_kill）: ${MS_VM_OOM}"
    else
        log "OOM killer の記録（${VMSTAT_FILE} の oom_kill）: 取得できません（OOM の疑いは、cgroup の記録がある場合だけ判断します）"
    fi
}

# メモリの警告の条件を環境変数から読み込む（不正な値は警告して既定値を使う。処理は止めない）
load_mem_settings() {
    local spec var target max val
    for spec in CC_MUSE_MEM_LOW_AVAIL_MIB:MEM_LOW_AVAIL_MIB:1048576 CC_MUSE_MEM_SWAP_GROWTH_MIB:MEM_SWAP_GROWTH_MIB:1048576 \
                CC_MUSE_MEM_PSI_SOME_AVG10_PCT:MEM_PSI_SOME_AVG10_PCT:100 CC_MUSE_MEM_WARN_REPEAT_SEC:MEM_WARN_REPEAT_SEC:86400; do
        IFS=: read -r var target max <<<"${spec}"
        [[ -n "${!var+x}" ]] || continue
        val="${!var}"
        if [[ "${val}" =~ ^[0-9]{1,7}$ ]] && (( 10#${val} <= max )); then
            printf -v "${target}" '%d' "$(( 10#${val} ))"
        else
            warn "環境変数 ${var} の値が不正なため、既定値 ${!target} を使います（0〜${max} の整数。メモリの警告は診断のみで、処理は止めません）"
        fi
    done
    log "メモリの警告の条件（診断のみ。0 は無効）: MemAvailable < ${MEM_LOW_AVAIL_MIB} MiB、スワップ使用量の増加 >= ${MEM_SWAP_GROWTH_MIB} MiB、PSI some avg10 >= ${MEM_PSI_SOME_AVG10_PCT}%、cgroup の oom_kill・max の増加。同じ警告の間隔 ${MEM_WARN_REPEAT_SEC} 秒"
}

# ---- ステップ（run_monitored）ごとの状態 ----
declare -A MEMW_ACTIVE=() MEMW_LAST=() MEMW_INVALID=()
MEMW_COUNT=0; MEMW_SUPPRESSED=0
MEMW_SWAP_START=""; MEMW_VM_OOM_START=""; MEMW_CG_OOM_KILL_START=""; MEMW_CG_MAX_START=""
MEMW_CG_OOM_KILL_SEEN=""; MEMW_CG_MAX_SEEN=""
MEMW_PSI_SOME_MAX=""; MEMW_PSI_FULL_MAX=""; MEMW_CG_CURRENT_MAX=""
MEM_SAMPLES_FILE=""

mem_step_begin() {
    MEMW_ACTIVE=(); MEMW_LAST=(); MEMW_INVALID=()
    MEMW_COUNT=0; MEMW_SUPPRESSED=0
    MEMW_PSI_SOME_MAX=""; MEMW_PSI_FULL_MAX=""; MEMW_CG_CURRENT_MAX=""
    mem_read_meminfo || true
    MEMW_SWAP_START="${MS_SWAP_USED}"
    MEMW_VM_OOM_START=""; mem_read_vmstat_oom && MEMW_VM_OOM_START="${MS_VM_OOM}"
    MEMW_CG_OOM_KILL_START=""; MEMW_CG_MAX_START=""
    if [[ -n "${CGROUP_MEM_DIR}" ]]; then
        mem_read_cgroup || true
        MEMW_CG_OOM_KILL_START="${MS_CG_OOM_KILL}"; MEMW_CG_MAX_START="${MS_CG_EV_MAX}"
    fi
    MEMW_CG_OOM_KILL_SEEN="${MEMW_CG_OOM_KILL_START}"; MEMW_CG_MAX_SEEN="${MEMW_CG_MAX_START}"
    if [[ -n "${RUN_LOG_DIR}" && -d "${RUN_LOG_DIR}" ]]; then
        MEM_SAMPLES_FILE="${RUN_LOG_DIR}/memory-samples.tsv"
        if [[ ! -e "${MEM_SAMPLES_FILE}" ]]; then
            ( umask 077; printf 'epoch\tstep\telapsed_sec\trss_kib\tmem_available_kib\tswap_used_kib\tpsi_some_avg10_pct\tpsi_full_avg10_pct\tcgroup_current_kib\n' >"${MEM_SAMPLES_FILE}" ) 2>/dev/null || MEM_SAMPLES_FILE=""
        fi
    else
        MEM_SAMPLES_FILE=""
    fi
}

# 不正な値を、ステップごとに 1 回だけ警告する
mem_invalid_once() {
    [[ -n "${MEMW_INVALID[$1]:-}" ]] && return 0
    MEMW_INVALID[$1]=1
    warn "メモリの診断: $2。この値は使わずに続けます（この値による警告の判定は、正常な値を読めるまで保留します。処理は継続します）"
}

# 警告を出すか（同じ種類は、条件が続く間 MEM_WARN_REPEAT_SEC 秒に 1 回まで。0 は再通知しない）
#   $1: 種類 $2: 条件の判定（1 = 成り立つ / 0 = 正常な値で成り立たない / 2 = 値が不明（読めない・不正）） $3: 警告の理由 $4: 経過秒 $5: 監視対象の RSS（KiB）
#   値が不明の場合は判定を保留する（発生中の警告を解消とせず、新しい警告も出さない）。解消は、正常な値で条件が成り立たない場合だけ
mem_warn_eval() {
    local kind="$1" cond="$2" reason="$3" elapsed="$4" rss="$5" now="${EPOCHSECONDS:-0}" last
    (( cond != 2 )) || return 0
    if (( cond == 0 )); then
        if [[ -n "${MEMW_ACTIVE[${kind}]:-}" ]]; then
            unset "MEMW_ACTIVE[${kind}]"
            log "メモリ警告の解消（${reason}）: ${CURRENT_STEP} の開始から ${elapsed} 秒。MemAvailable $(fmt_kib "${MS_AVAIL}")、スワップ使用量 $(fmt_kib "${MS_SWAP_USED}")"
        fi
        return 0
    fi
    last="${MEMW_LAST[${kind}]:-}"
    if [[ -n "${MEMW_ACTIVE[${kind}]:-}" ]] && { (( MEM_WARN_REPEAT_SEC == 0 )) || (( now - last < MEM_WARN_REPEAT_SEC )); }; then
        MEMW_SUPPRESSED=$(( MEMW_SUPPRESSED + 1 )); return 0
    fi
    MEMW_ACTIVE[${kind}]=1; MEMW_LAST[${kind}]="${now}"; MEMW_COUNT=$(( MEMW_COUNT + 1 ))
    local swap_delta="取得できません" psi="取得できません" cg="取得できません"
    if [[ -n "${MS_SWAP_USED}" && -n "${MEMW_SWAP_START}" ]]; then swap_delta="$(( (MS_SWAP_USED - MEMW_SWAP_START) / 1024 )) MiB"; fi
    [[ -n "${MS_PSI_SOME}" ]] && psi="${MS_PSI_TEXT}"
    [[ -n "${CGROUP_MEM_DIR}" ]] && cg="$(mem_cgroup_text)"
    warn "メモリ警告（${reason}）: ${CURRENT_STEP} の開始から ${elapsed} 秒。MemAvailable $(fmt_kib "${MS_AVAIL}")、スワップ使用量 $(fmt_kib "${MS_SWAP_USED}")（ステップの開始から ${swap_delta} 増加）、監視対象の RSS $(fmt_kib "${rss}")、PSI ${psi}、cgroup ${cg}（処理は継続します）"
}

# 1 回のサンプリング（run_monitored の毎秒の処理から呼ぶ。MS_AVAIL・MS_SWAP_USED は読み取り済み）
#   $1: 経過秒 $2: 監視対象の RSS（KiB）
mem_step_sample() {
    local elapsed="$1" rss="$2" rc cond cg_rc=1
    [[ -n "${MS_AVAIL}" ]] || mem_invalid_once meminfo "${MEMINFO_FILE} の MemAvailable を読めないか、値が不正です"
    [[ -n "${MS_SWAP_USED}" ]] || mem_invalid_once swap "${MEMINFO_FILE} の SwapTotal・SwapFree を読めないか、値が不正です"
    if (( PSI_AVAILABLE == 1 )); then
        rc=0; mem_read_psi || rc=$?
        if (( rc == 0 )); then
            if [[ -z "${MEMW_PSI_SOME_MAX}" ]] || (( MS_PSI_SOME > MEMW_PSI_SOME_MAX )); then MEMW_PSI_SOME_MAX="${MS_PSI_SOME}"; fi
            if [[ -n "${MS_PSI_FULL}" ]] && { [[ -z "${MEMW_PSI_FULL_MAX}" ]] || (( MS_PSI_FULL > MEMW_PSI_FULL_MAX )); }; then MEMW_PSI_FULL_MAX="${MS_PSI_FULL}"; fi
        else
            mem_invalid_once psi "PSI（メモリ）: ${MS_PSI_REASON}"
        fi
    fi
    if [[ -n "${CGROUP_MEM_DIR}" ]]; then
        cg_rc=0; mem_read_cgroup || cg_rc=$?
        (( cg_rc != 2 )) || mem_invalid_once cgroup "cgroup v2（メモリ）: ${MS_CG_REASON}"
        if [[ -n "${MS_CG_CURRENT}" ]] && { [[ -z "${MEMW_CG_CURRENT_MAX}" ]] || (( MS_CG_CURRENT > MEMW_CG_CURRENT_MAX )); }; then MEMW_CG_CURRENT_MAX="${MS_CG_CURRENT}"; fi
    fi
    # 警告の判定（値が不明なら 2 = 保留。無効にした警告は 0）
    cond=0
    if (( MEM_LOW_AVAIL_MIB > 0 )); then
        if [[ -z "${MS_AVAIL}" ]]; then cond=2; elif (( MS_AVAIL < MEM_LOW_AVAIL_MIB * 1024 )); then cond=1; fi
    fi
    mem_warn_eval low_avail "${cond}" "MemAvailable が ${MEM_LOW_AVAIL_MIB} MiB 未満" "${elapsed}" "${rss}"
    cond=0
    if (( MEM_SWAP_GROWTH_MIB > 0 )); then
        # ステップの開始時に読めなかった場合は、最初に読めた値を基準にする
        [[ -n "${MEMW_SWAP_START}" ]] || MEMW_SWAP_START="${MS_SWAP_USED}"
        if [[ -z "${MS_SWAP_USED}" ]]; then cond=2; elif (( MS_SWAP_USED - MEMW_SWAP_START >= MEM_SWAP_GROWTH_MIB * 1024 )); then cond=1; fi
    fi
    mem_warn_eval swap_growth "${cond}" "スワップ使用量がステップの開始から ${MEM_SWAP_GROWTH_MIB} MiB 以上増加" "${elapsed}" "${rss}"
    cond=0
    if (( MEM_PSI_SOME_AVG10_PCT > 0 && PSI_AVAILABLE == 1 )); then
        if [[ -z "${MS_PSI_SOME}" ]]; then cond=2; elif (( MS_PSI_SOME >= MEM_PSI_SOME_AVG10_PCT * 100 )); then cond=1; fi
    fi
    mem_warn_eval psi "${cond}" "PSI some avg10 が ${MEM_PSI_SOME_AVG10_PCT}% 以上" "${elapsed}" "${rss}"
    # cgroup の oom_kill・max は、前回の確認から増えた場合に警告する（増えるたびに 1 回。間隔の制限も同じ）
    #   読めない場合は保留（前回の値を保ち、解消としない）。基準がない場合は最初に読めた値を基準にする
    cond=0
    if [[ -n "${CGROUP_MEM_DIR}" ]]; then
        if [[ -z "${MS_CG_OOM_KILL}" ]]; then cond=2
        elif [[ -z "${MEMW_CG_OOM_KILL_SEEN}" ]]; then MEMW_CG_OOM_KILL_SEEN="${MS_CG_OOM_KILL}"
        elif (( MS_CG_OOM_KILL > MEMW_CG_OOM_KILL_SEEN )); then cond=1; MEMW_CG_OOM_KILL_SEEN="${MS_CG_OOM_KILL}"; fi
    fi
    if (( cond == 1 )) || [[ -n "${MEMW_ACTIVE[cgroup_oom_kill]:-}" ]]; then
        mem_warn_eval cgroup_oom_kill "${cond}" "cgroup の OOM killer の記録（memory.events oom_kill）が増加" "${elapsed}" "${rss}"
    fi
    cond=0
    if [[ -n "${CGROUP_MEM_DIR}" ]]; then
        if [[ -z "${MS_CG_EV_MAX}" ]]; then cond=2
        elif [[ -z "${MEMW_CG_MAX_SEEN}" ]]; then MEMW_CG_MAX_SEEN="${MS_CG_EV_MAX}"
        elif (( MS_CG_EV_MAX > MEMW_CG_MAX_SEEN )); then cond=1; MEMW_CG_MAX_SEEN="${MS_CG_EV_MAX}"; fi
    fi
    if (( cond == 1 )) || [[ -n "${MEMW_ACTIVE[cgroup_max]:-}" ]]; then
        mem_warn_eval cgroup_max "${cond}" "cgroup のメモリの上限に到達（memory.events max が増加）" "${elapsed}" "${rss}"
    fi
    # 毎秒の記録（調査用。書けない場合は記録をやめて続ける）
    if [[ -n "${MEM_SAMPLES_FILE}" ]]; then
        local psi_s="-" psi_f="-"
        [[ -n "${MS_PSI_SOME}" ]] && printf -v psi_s '%d.%02d' "$(( MS_PSI_SOME / 100 ))" "$(( MS_PSI_SOME % 100 ))"
        [[ -n "${MS_PSI_FULL}" ]] && printf -v psi_f '%d.%02d' "$(( MS_PSI_FULL / 100 ))" "$(( MS_PSI_FULL % 100 ))"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${EPOCHSECONDS:-0}" "${CURRENT_STEP%%.*}" "${elapsed}" "${rss:--}" "${MS_AVAIL:--}" "${MS_SWAP_USED:--}" \
            "${psi_s}" "${psi_f}" "${MS_CG_CURRENT:--}" >>"${MEM_SAMPLES_FILE}" 2>/dev/null || MEM_SAMPLES_FILE=""
    fi
}

# ステップの終了時の記録（KiB の正確な値、PSI・cgroup の要約、警告の回数、OOM の疑いの診断）
#   $1: 終了コード（LAST_STATUS） $2: タイムアウトしたか（1/0。タイムアウトはこのスクリプトが停止したため、OOM の診断をしない）
mem_step_end() {
    local status="$1" timed_out="$2" vm_end="" vm_delta="" cg_delta="" counters=0 suspect=0 reasons="" detail
    log "計測値（KiB）: ピークメモリ ${LAST_PEAK_KIB}、最小 MemAvailable ${LAST_MIN_AVAIL_KIB}、最大スワップ使用量 ${LAST_MAX_SWAP_KIB}（summary・ログの MiB は四捨五入、履歴の MiB は切り捨て）"
    if (( PSI_AVAILABLE == 1 )); then
        log "PSI（メモリ）: このステップの some avg10 の最大 $(fmt_pct100 "${MEMW_PSI_SOME_MAX}")、full avg10 の最大 $(fmt_pct100 "${MEMW_PSI_FULL_MAX}")"
    fi
    if [[ -n "${CGROUP_MEM_DIR}" ]]; then
        mem_read_cgroup || true
        if [[ -n "${MS_CG_OOM_KILL}" && -n "${MEMW_CG_OOM_KILL_START}" ]]; then cg_delta="$(( MS_CG_OOM_KILL - MEMW_CG_OOM_KILL_START ))"; counters=1; fi
        log "cgroup v2（メモリ）: このステップの memory.current の最大 $(fmt_kib "${MEMW_CG_CURRENT_MAX}")、終了時 $(mem_cgroup_text)、oom_kill の増加 ${cg_delta:-取得できません}"
    fi
    if [[ -n "${MEMW_VM_OOM_START}" ]] && mem_read_vmstat_oom; then
        vm_end="${MS_VM_OOM}"; vm_delta="$(( vm_end - MEMW_VM_OOM_START ))"; counters=1
    fi
    if (( MEMW_COUNT > 0 || MEMW_SUPPRESSED > 0 )); then
        log "メモリ警告: ${MEMW_COUNT} 回（同じ警告の抑制 ${MEMW_SUPPRESSED} 回）"
        add_note "${CURRENT_STEP}: メモリ警告 ${MEMW_COUNT} 回（最小 MemAvailable $(fmt_mib "${LAST_MIN_AVAIL_KIB}")、最大スワップ使用量 $(fmt_mib "${LAST_MAX_SWAP_KIB}")。詳細は pipeline.log・memory-samples.tsv）"
    fi
    # OOM の疑いの診断（正常終了・タイムアウトでは行わない）。終了コード 137 だけでは OOM と断定しない
    (( status != 0 && timed_out == 0 )) || return 0
    if [[ -n "${vm_delta}" ]] && (( vm_delta > 0 )); then suspect=1; reasons+="、システム全体の OOM killer の記録（/proc/vmstat oom_kill）が ${vm_delta} 件増加（他のプロセスの可能性もあります）"; fi
    if [[ -n "${cg_delta}" ]] && (( cg_delta > 0 )); then suspect=1; reasons+="、cgroup の OOM killer の記録（memory.events oom_kill）が ${cg_delta} 件増加"; fi
    detail="最小 MemAvailable $(fmt_kib "${LAST_MIN_AVAIL_KIB}")、最大スワップ使用量 $(fmt_kib "${LAST_MAX_SWAP_KIB}")、ピークメモリ $(fmt_kib "${LAST_PEAK_KIB}")"
    (( PSI_AVAILABLE == 1 )) && detail+="、PSI some avg10 の最大 $(fmt_pct100 "${MEMW_PSI_SOME_MAX}")"
    [[ -n "${CGROUP_MEM_DIR}" ]] && detail+="、cgroup memory.current の最大 $(fmt_kib "${MEMW_CG_CURRENT_MAX}")、memory.peak $(fmt_kib "${MS_CG_PEAK}")"
    if (( suspect == 1 )); then
        (( status == 137 )) && reasons="、終了コード 137（SIGKILL による終了の可能性）${reasons}"
        warn "OOM の疑いがあります（断定ではありません）: ${CURRENT_STEP} が終了コード ${status} で終了${reasons}。${detail}"
        add_note "${CURRENT_STEP}: OOM の疑い（断定ではありません。終了コード ${status}${reasons}）。詳細は pipeline.log"
    elif (( status == 137 )); then
        if (( counters == 1 )); then
            warn "終了コード 137（SIGKILL による終了の可能性）ですが、OOM killer の記録は増えていません（OOM 以外の SIGKILL の可能性があります。OOM とは断定しません）。${detail}"
            add_note "${CURRENT_STEP}: 終了コード 137。OOM killer の記録は増えていません（OOM とは断定しません）"
        else
            warn "終了コード 137（SIGKILL による終了の可能性）です。OOM killer の記録を読めない環境のため、OOM かどうかは判断できません。${detail}"
            add_note "${CURRENT_STEP}: 終了コード 137。OOM killer の記録を読めないため、OOM かどうかは判断できません"
        fi
    fi
    return 0
}

# コマンドを独立したプロセスグループで実行し、終了まで子孫プロセス込みのメモリを監視する。
# 結果は LAST_* に格納する。コマンドの終了コードはそのまま LAST_STATUS に入れる（このスクリプトは止めない）。
#   [--timeout <秒>]: 上限時間。経過時間がこれに達してもコマンドが終了していなければ、
#                     自分が起動したプロセスグループを stop_child（stop_group）で停止し、LAST_TIMED_OUT=1 にする
#                     （LAST_STATUS は EXIT_TIMEOUT。コマンドの終了コード・ログの内容より優先する）
#   $1: 標準出力・標準エラーの保存先
#   $2...: コマンド
LAST_TIMED_OUT=0
LAST_TIMEOUT_SEC=0
LAST_TIMEOUT_ELAPSED=0
LAST_STOP_RESULT=""
LAST_STOP_REMAINING=""
run_monitored() {
    local limit=0
    if [[ "${1:-}" == --timeout ]]; then limit="$2"; shift 2; fi
    local out_file="$1"; shift
    LAST_TIMED_OUT=0; LAST_TIMEOUT_SEC="${limit}"; LAST_TIMEOUT_ELAPSED=0; LAST_STOP_RESULT=""; LAST_STOP_REMAINING=""
    # 標準出力のログはログディレクトリ（0700）の中に 0600 で作る（既存のファイルの権限は変えない）
    ( umask 077; : >>"${out_file}" ) 2>/dev/null || true
    local start peak=0 min_avail="" max_swap=0 rss
    start="$(date +%s)"
    mem_read_meminfo || true
    min_avail="${MS_AVAIL}"; max_swap="${MS_SWAP_USED:-0}"
    mem_step_begin || true   # メモリの診断（STEP 10-3d。失敗しても続ける）

    # setsid: 独立したプロセスグループで実行し、中断時にグループごと停止できるようにする
    # 8>&- 9>&- : 復旧・パイプラインのロック用ファイル記述子を子プロセスに引き継がない
    #             （子が残ってもロックを保持し続けないように）
    setsid -w "$@" >"${out_file}" 2>&1 </dev/null 8>&- 9>&- &
    CHILD_PID=$!
    # setsid によりリーダーの PID がそのままプロセスグループ ID になる。
    # 実際にそうなったことを確認できるまでは、グループ単位のシグナル送信に使わない。
    # 確認と同時に、リーダーの識別情報（starttime）を記録する（親がこのスクリプトで、PGID・SID が自身の PID であること）
    CHILD_PGID=""; CHILD_START=""; CHILD_KNOWN=()
    local tries=0 pgid="" rc
    while (( tries < 50 )); do
        rc=0; confirm_child || rc=$?
        (( rc == 0 )) && break
        if (( rc == 1 )); then pgid=""; break; fi   # 既に終了している（または識別情報を読めない）
        pgid="pending"
        # テスト用（pgid_unconfirmed）: グループを確定できない状態を待たずに確定させ、リーダーの直接停止の経路へ確実に進める
        if test_fault pgid_unconfirmed; then break; fi
        # テスト用の停止点（グループの確定前。リーダーの識別情報だけを記録した状態で中断されたときの経路を確認する）
        if (( tries == 0 )); then test_hook "pgid_pending:${CURRENT_STEP%%.*}"; fi
        sleep 0.1
        tries=$((tries + 1))
    done
    if [[ -z "${CHILD_PGID}" ]] && child_job_running "${CHILD_PID}"; then
        warn "子プロセス（PID ${CHILD_PID}）のプロセスグループを確認できません。中断時は、同一性を確認できる場合にこのプロセスのみを停止します"
    fi
    if [[ -z "${CHILD_PGID}" && -z "${pgid}" ]]; then
        CHILD_PGID="${CHILD_PID}"   # 即座に終了した場合。残ったプロセスの確認に使う（停止には同一性の確認が必要）
    fi

    while child_running; do
        record_group_members
        rss="$(tree_rss_kib "${CHILD_PID}" "${CHILD_PGID}")" || rss=0
        (( ${rss:-0} > peak )) && peak="${rss}"
        # MemAvailable・スワップ使用量（/proc/meminfo を組み込みの read で読む。読めない・不正な値は使わない）
        mem_read_meminfo || true
        if [[ -n "${MS_AVAIL}" ]] && (( MS_AVAIL > 0 )) && { [[ -z "${min_avail}" ]] || (( MS_AVAIL < min_avail )); }; then min_avail="${MS_AVAIL}"; fi
        if [[ -n "${MS_SWAP_USED}" ]] && (( MS_SWAP_USED > max_swap )); then max_swap="${MS_SWAP_USED}"; fi
        # メモリの診断（警告・PSI・cgroup・毎秒の記録。診断のみで、停止の判定には使わない）
        mem_step_sample "$(( ${EPOCHSECONDS:-${start}} - start ))" "${rss:-0}" || true
        # タイムアウトの判定（経過時間が上限に達しても終了していない）
        if (( limit > 0 )) && (( $(date +%s) - start >= limit )); then
            LAST_TIMED_OUT=1
            LAST_TIMEOUT_ELAPSED=$(( $(date +%s) - start ))
            err "タイムアウト: ${CURRENT_STEP} が上限 ${limit} 秒を超えました（経過 ${LAST_TIMEOUT_ELAPSED} 秒）。起動したプロセスグループを停止します"
            break
        fi
        sleep "${MONITOR_INTERVAL_SEC}"
    done

    if (( LAST_TIMED_OUT == 1 )); then
        # 自分が起動したプロセスグループだけを停止する（SIGTERM、KILL_GRACE_SEC 秒後も残れば SIGKILL）
        STOP_RESULT=""; STOP_REMAINING=""
        stop_child
        LAST_STOP_RESULT="${STOP_RESULT:-none}"
        LAST_STOP_REMAINING="${STOP_REMAINING}"
        log "停止処理の結果: STOP_RESULT=${LAST_STOP_RESULT}、STOP_REMAINING=${LAST_STOP_REMAINING:-なし}"
        LAST_STATUS="${EXIT_TIMEOUT}"
    else
        LAST_STATUS=0
        wait "${CHILD_PID}" || LAST_STATUS=$?
        CHILD_PID=""
        # リーダーの終了後も同じグループにプロセスが残っていれば停止する（次のステップと並行させない）。
        # 停止は、リーダーの生存中に記録したメンバーで同一性を確認できる場合だけ
        if [[ -n "${CHILD_PGID}" && -n "$(group_members "${CHILD_PGID}")" ]]; then
            warn "コマンドの終了後もプロセスが残っています。停止してから次へ進みます"
            stop_group "${CHILD_PGID}"
            if [[ -n "${STOP_REMAINING}" ]]; then
                add_note "${CURRENT_STEP}: コマンドの終了後に残ったプロセスを停止できませんでした（$(describe_stop_result "${STOP_RESULT}")）。ps で確認してください: ${STOP_REMAINING}"
            fi
        fi
        CHILD_PGID=""; CHILD_START=""; CHILD_KNOWN=()
    fi
    LAST_DURATION=$(( $(date +%s) - start ))
    LAST_PEAK_KIB="${peak}"
    LAST_MIN_AVAIL_KIB="${min_avail:-0}"
    LAST_MAX_SWAP_KIB="${max_swap}"
    log "終了コード ${LAST_STATUS}、処理時間 ${LAST_DURATION} 秒、ピークメモリ（子プロセス込み、${MONITOR_INTERVAL_SEC} 秒間隔のサンプリング）$(fmt_mib "${peak}")、最小 MemAvailable $(fmt_mib "${LAST_MIN_AVAIL_KIB}")、最大スワップ使用量 $(fmt_mib "${max_swap}")"
    mem_step_end "${LAST_STATUS}" "${LAST_TIMED_OUT}" || true
}

# 停止の結果（STOP_RESULT）を表示用の文に変換する
describe_stop_result() {
    case "$1" in
        none|"") echo "停止の対象なし（停止の時点で終了していた）" ;;
        term) echo "SIGTERM で停止した（SIGKILL は送っていない）" ;;
        kill) echo "SIGTERM から ${KILL_GRACE_SEC} 秒以内に停止しなかったため SIGKILL で停止した" ;;
        unsafe) echo "停止対象のプロセスグループ ID が不正なため、シグナルを送らなかった" ;;
        refused) echo "停止対象が起動したプロセス（グループ）と同一であることを確認できないため、シグナルを送らなかった" ;;
        refused_kill) echo "SIGTERM の後、停止対象の同一性を確認できなくなったため、SIGKILL を送らなかった" ;;
        *) echo "$1" ;;
    esac
}

# 直前の run_monitored がタイムアウトした場合、ログ・サマリーに記録して EXIT_TIMEOUT で終了する。
# Unity の終了コード・ログのライセンスエラーの判定より前に呼ぶ（タイムアウトを優先する）
check_timeout() {
    (( LAST_TIMED_OUT == 1 )) || return 0
    local stop
    stop="$(describe_stop_result "${LAST_STOP_RESULT}")"
    add_row "${CURRENT_STEP}" "タイムアウト" "${EXIT_TIMEOUT}"
    add_note "タイムアウト: ${CURRENT_STEP}（上限 ${LAST_TIMEOUT_SEC} 秒、経過 ${LAST_TIMEOUT_ELAPSED} 秒）。停止処理: ${stop}。終了コード ${EXIT_TIMEOUT}"
    if [[ -n "${LAST_STOP_REMAINING}" ]]; then
        add_note "停止未完了: 停止できなかったプロセスが残っています。ps で確認してください（このスクリプトは同一性を確認できないプロセスにシグナルを送りません）: ${LAST_STOP_REMAINING}"
        err "停止未完了: 停止できなかったプロセスが残っています: ${LAST_STOP_REMAINING}"
    fi
    err "停止処理: ${stop}"
    fail "${EXIT_TIMEOUT}" "${CURRENT_STEP} がタイムアウトしました（上限 ${LAST_TIMEOUT_SEC} 秒、経過 ${LAST_TIMEOUT_ELAPSED} 秒）。上限は環境変数で変更できます（README「タイムアウト」を参照）"
}

# 処理ごとのタイムアウトを環境変数から読み込む（正の整数のみ。不正な値は 60）
load_timeouts() {
    local spec var target val
    for spec in CC_MUSE_TIMEOUT_UNITY_STARTUP_SEC:TIMEOUT_UNITY_STARTUP_SEC CC_MUSE_TIMEOUT_BLENDER_SEC:TIMEOUT_BLENDER_SEC \
                CC_MUSE_TIMEOUT_UNITY_SCENE_SEC:TIMEOUT_UNITY_SCENE_SEC CC_MUSE_TIMEOUT_WEBGL_SEC:TIMEOUT_WEBGL_SEC \
                CC_MUSE_TIMEOUT_ZIP_SEC:TIMEOUT_ZIP_SEC; do
        var="${spec%%:*}"; target="${spec#*:}"
        [[ -n "${!var+x}" ]] || continue
        val="${!var}"
        if [[ ! "${val}" =~ ^[1-9][0-9]{0,8}$ ]] || (( val > TIMEOUT_MAX_SEC )); then
            add_row "${CURRENT_STEP}" "失敗" "${EXIT_PRECHECK}" no-metrics
            fail "${EXIT_PRECHECK}" "環境変数 ${var} の値が不正です（1〜${TIMEOUT_MAX_SEC} の整数で指定してください）"
        fi
        printf -v "${target}" '%s' "${val}"
    done
    log "タイムアウト（秒）: Unity 起動確認 ${TIMEOUT_UNITY_STARTUP_SEC}、Blender ${TIMEOUT_BLENDER_SEC}、Unity シーン生成 ${TIMEOUT_UNITY_SCENE_SEC}、WebGL ビルド ${TIMEOUT_WEBGL_SEC}、ZIP 作成 ${TIMEOUT_ZIP_SEC}"
}

# ============================================================================
# サマリー
# ============================================================================

add_row() {
    # $1: ステップ名 $2: 結果 $3: 終了コード（計測値は LAST_* を使う。$4 を no-metrics にすると計測値なし）
    if [[ "${4:-}" == "no-metrics" ]]; then
        SUMMARY_ROWS+=("$1|$2|$3|-|-|-|-")
    else
        SUMMARY_ROWS+=("$1|$2|$3|${LAST_DURATION} 秒|$(fmt_mib "${LAST_PEAK_KIB}")|$(fmt_mib "${LAST_MIN_AVAIL_KIB}")|$(fmt_mib "${LAST_MAX_SWAP_KIB}")")
    fi
}

add_note() { SUMMARY_NOTES+=("$*"); }

print_summary() {
    local status="$1" row
    {
        echo "==================== パイプライン結果サマリー ===================="
        echo "結果           : $([[ "${status}" == 0 ]] && echo 成功 || echo "失敗（終了コード ${status}）")"
        echo "実行 ID        : ${RUN_ID}"
        echo "コミット       : ${GIT_SHA}"
        echo "全体の処理時間 : $(( $(date +%s) - PIPELINE_START )) 秒"
        echo
        # 列: ステップ | 結果 | 終了コード | 処理時間 | ピークメモリ（子プロセス込み） | 最小 MemAvailable | 最大スワップ使用量
        echo "ステップ | 結果 | 終了コード | 処理時間 | ピークメモリ（子プロセス込み） | 最小 MemAvailable | 最大スワップ使用量"
        for row in "${SUMMARY_ROWS[@]+"${SUMMARY_ROWS[@]}"}"; do
            echo "${row//|/ | }"
        done
        echo "（メモリは MiB = KiB / 1024 を四捨五入。実行履歴の MiB は切り捨てのため最大 1 MiB 小さい。正確な値は pipeline.log の「計測値（KiB）」）"
        echo
        for row in "${SUMMARY_NOTES[@]+"${SUMMARY_NOTES[@]}"}"; do
            echo "- ${row}"
        done
        echo
        echo "ログ           : ${RUN_LOG_DIR}"
        echo "=================================================================="
    } | { if [[ -d "${RUN_LOG_DIR}" ]]; then ( umask 077; : >>"${SUMMARY_FILE}" ) 2>/dev/null; chmod 0600 -- "${SUMMARY_FILE}" 2>/dev/null; fi; tee "${SUMMARY_FILE}" 2>/dev/null; } || true
    if [[ -f "${SUMMARY_FILE}" ]]; then cat "${SUMMARY_FILE}" >>"${PIPELINE_LOG}" 2>/dev/null || true; fi
}

# ============================================================================
# Unity
# ============================================================================

# Unity の終了コードとログからライセンス無効を検知した場合は再認証を案内して停止する
check_unity_license() {
    local status="$1" log_file="$2"
    local license_error=0
    if (( status == EXIT_LICENSE )); then
        license_error=1
    elif [[ -f "${log_file}" ]] && grep -qiE 'no valid unity (editor )?licen[cs]e|licen[cs]e (is )?(not active|invalid|expired|activation failed)|failed to (activate|validate) licen[cs]e' "${log_file}"; then
        license_error=1
    fi

    if (( license_error == 1 )); then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_LICENSE}"
        add_note "Unity のライセンスが無効です。VM 交換などで machine-id が変わった可能性があります"
        err "Unity のライセンスが無効です（Unity の終了コード ${status}）。"
        err "Unity CLI による正規の手順で再認証してから、再度実行してください（ブラウザでのユーザー操作が必要）。"
        err "このスクリプトは再認証を行いません。machine-id の変更やライセンス認証の回避は行わないでください。"
        guide_license_restore
        fail "${EXIT_LICENSE}" "Unity のライセンスエラーを検知しました。ログ: ${log_file}"
    fi
}

# unity-run を逐次実行する。終了コードは LAST_STATUS に入る
#   $1: ログ名 $2...: 追加の引数
run_unity() {
    local name="$1"; shift
    local log_file="${RUN_LOG_DIR}/unity_${name}.log"
    local out_file="${RUN_LOG_DIR}/unity_${name}.stdout.log"
    local limit
    case "${name}" in
        startup_check) limit="${TIMEOUT_UNITY_STARTUP_SEC}" ;;
        scene) limit="${TIMEOUT_UNITY_SCENE_SEC}" ;;
        webgl) limit="${TIMEOUT_WEBGL_SEC}" ;;
        *) limit="${TIMEOUT_WEBGL_SEC}" ;;
    esac
    log "Unity を実行します: ${name}（ログ: ${log_file}、タイムアウト ${limit} 秒）"
    run_monitored --timeout "${limit}" "${out_file}" "${UNITY_RUN}" \
        -batchmode -nographics -quit \
        -projectPath "${TEST_PROJECT}" \
        -logFile "${log_file}" \
        "$@"
    if [[ "${name}" == webgl ]]; then
        WEBGL_PEAK_KIB="${LAST_PEAK_KIB}"; WEBGL_MIN_AVAIL_KIB="${LAST_MIN_AVAIL_KIB}"; WEBGL_MAX_SWAP_KIB="${LAST_MAX_SWAP_KIB}"
    fi
    check_timeout   # タイムアウトはライセンスエラーの検知より優先する
    check_unity_license "${LAST_STATUS}" "${log_file}"
}

show_unity_log_lines() {
    # $1: ログファイル $2: 接頭辞（[SampleHouseBuilder] など）
    if [[ -f "$1" ]]; then
        grep -F "$2" "$1" | tail -n 40 | sed 's/^/    /' | tee -a "${PIPELINE_LOG}" || true
    fi
}

# ============================================================================
# 実行中の Blender・Unity の確認
# ============================================================================

# プロセス情報の読み取り元（テストでのみ差し替える。環境変数では変更できない）
PROC_ROOT="/proc"

# 判定に使うパス（init_process_rules で実体パスに解決する）
UNITY_INSTALL_REAL=""
BLENDER_INSTALL_REAL=""
UNITY_CLI_REAL=""

init_process_rules() {
    UNITY_INSTALL_REAL="$(realpath -e -- "${UNITY_INSTALL_DIR}" 2>/dev/null || true)"
    BLENDER_INSTALL_REAL="$(realpath -e -- "${BLENDER_INSTALL_DIR}" 2>/dev/null || true)"
    UNITY_CLI_REAL="$(realpath -e -- "${UNITY_CLI_BIN}" 2>/dev/null || true)"
    [[ -n "${UNITY_INSTALL_REAL}" ]] || warn "Unity のインストール先が見つかりません（Unity Editor は実行ファイル名で判定します）: ${UNITY_INSTALL_DIR}"
    [[ -n "${BLENDER_INSTALL_REAL}" ]] || warn "Blender のインストール先が見つかりません（Blender は実行ファイル名で判定します）: ${BLENDER_INSTALL_DIR}"
    [[ -n "${UNITY_CLI_REAL}" ]] || warn "Unity CLI が見つかりません（認証ブローカーは許可されません）: ${UNITY_CLI_BIN}"
}

# パスがディレクトリ（実体パス・指定どおりのパスのいずれか）の配下にあるか
path_under() {
    local path="$1" dir
    shift
    for dir in "$@"; do
        [[ -n "${dir}" ]] || continue
        [[ "${path}" == "${dir%/}/"* ]] && return 0
    done
    return 1
}

# 実行ファイルのパス（またはその候補）から分類する。該当しなければ none
#   $1: パス
classify_by_path() {
    local path="$1" name="${1##*/}"
    if [[ -n "${UNITY_CLI_REAL}" && "${path}" == "${UNITY_CLI_REAL}" ]]; then
        echo cli
    elif path_under "${path}" "${UNITY_INSTALL_REAL}" "${UNITY_INSTALL_DIR}"; then
        case "${name}" in
            Unity) echo editor ;;
            Unity.Licensing.Client) echo licensing ;;
            *) echo editor_related ;;
        esac
    elif path_under "${path}" "${BLENDER_INSTALL_REAL}" "${BLENDER_INSTALL_DIR}"; then
        echo blender
    else
        # インストール先の外にある場合は、Unity Editor・Blender 本体の実行ファイル名と完全に一致するものだけを対象にする
        case "${name}" in
            Unity) echo editor ;;
            UnityShaderCompiler) echo editor_related ;;
            blender) echo blender ;;
            # Unity CLI の実行ファイル名と同じだが、設定した Unity CLI ではないもの、
            # インストール先の外の Licensing Client は確認できないため停止する
            unity|Unity.Licensing.Client) echo unknown ;;
            *) echo none ;;
        esac
    fi
}

# プロセスを分類する。結果は "分類<TAB>実行ファイルのパス" の形式で出力する。
#   none         Blender・Unity に関係しないプロセス
#   vanished     判定中に終了したプロセス
#   blender      Blender（インストール先の実行ファイル、または実行ファイル名が blender）
#   editor       Unity Editor（実行ファイル名が Unity）
#   editor_related  Unity のインストール先にある Editor 以外の実行ファイル（シェーダーコンパイラなどの子プロセス）
#   licensing    Unity のインストール先にある Unity Licensing Client（常駐していても許可）
#   broker       Unity CLI の認証ブローカー（許可）
#   unknown      Unity・Blender に関係する可能性があるが判別できないプロセス
#   unreadable   /proc/PID/comm を読み取る権限がなく、判別できないプロセス
# コマンドライン引数は判定にだけ使い、出力しない（認証情報が含まれる可能性があるため）。
classify_process() {
    local pid="$1" dir="${PROC_ROOT}/$1" comm exe="" kind
    if ! comm="$(cat -- "${dir}/comm" 2>/dev/null)"; then
        if [[ ! -e "${dir}" || ! -e "${dir}/comm" ]]; then
            printf 'vanished\t\n'     # 読み取りの直前に終了した
        elif [[ ! -r "${dir}/comm" ]]; then
            printf 'unreadable\t(comm を読み取る権限がありません)\n'
        else
            printf 'unreadable\t(comm の読み取りに失敗しました)\n'
        fi
        return 0
    fi

    if exe="$(readlink -- "${dir}/exe" 2>/dev/null)"; then
        if [[ "${exe}" == *" (deleted)" ]]; then
            # 実行ファイルが削除・置換されている。Unity・Blender に該当し得るなら判別できないとして停止する
            kind="$(classify_by_path "${exe% (deleted)}")"
            if [[ "${kind}" == none ]]; then printf 'none\t\n'; else printf 'unknown\t%s\n' "${exe}"; fi
            return 0
        fi
        kind="$(classify_by_path "${exe}")"
        if [[ "${kind}" == cli ]]; then
            # 認証ブローカー: 実行ファイルの実体パスが一致し、引数が UNITY_CLI_BROKER_ARG だけの場合のみ
            local -a argv=()
            if mapfile -d '' -t argv <"${dir}/cmdline" 2>/dev/null \
                && (( ${#argv[@]} == 2 )) \
                && [[ "${argv[0]##*/}" == "unity" && "${argv[1]}" == "${UNITY_CLI_BROKER_ARG}" ]]; then
                kind=broker
            elif [[ ! -e "${dir}" ]]; then
                kind=vanished
            else
                kind=unknown   # 認証ブローカー以外の Unity CLI（ログイン処理など）
            fi
        fi
        printf '%s\t%s\n' "${kind}" "${exe}"
        return 0
    fi

    # 実行ファイルのパスを取得できない（権限がない、カーネルスレッド、判定中に終了 など）
    [[ -e "${dir}" ]] || { printf 'vanished\t\n'; return 0; }

    # コマンドラインの先頭（argv[0]）がインストール先を指していれば、それを手がかりにする（ログには出さない）。
    # argv[0] は任意に設定できるため、ここで許可するのは Licensing Client だけ（プロセス名も一致する場合）とし、
    # 認証ブローカーは許可しない。
    local argv0=""
    argv0="$(tr '\0' '\n' <"${dir}/cmdline" 2>/dev/null | head -n 1 || true)"
    if [[ "${argv0}" == /* ]]; then
        kind="$(classify_by_path "${argv0}")"
        case "${kind}" in
            licensing)
                if [[ "${comm}" == "Unity.Licensing" ]]; then
                    printf 'licensing\t(取得できません。コマンドラインの実行ファイルで確認)\n'
                else
                    printf 'unknown\t(取得できません)\n'
                fi
                return 0 ;;
            editor|editor_related|blender|cli|unknown)
                printf 'unknown\t(取得できません)\n'
                return 0 ;;
        esac
    fi

    # Unity Editor・Blender・Unity CLI の実行ファイル名から決まるプロセス名（comm は 15 文字まで）と一致すれば停止する
    case "${comm}" in
        Unity|unity|blender|Unity.Licensing|UnityShaderComp)
            printf 'unknown\t(取得できません)\n' ;;
        *)
            printf 'none\t\n' ;;
    esac
}

# Blender・Unity Editor とその関連プロセス、判別できない Unity 関連プロセスが実行中なら停止する。
# Unity CLI の認証ブローカーと Unity Licensing Client は許可する（終了させない）。
check_running_processes() {
    local dir pid result kind exe comm blocked=() allowed=()
    for dir in "${PROC_ROOT}"/[0-9]*; do
        pid="${dir##*/}"
        [[ "${pid}" =~ ^[0-9]+$ ]] || continue
        [[ "${pid}" != "$$" && "${pid}" != "${BASHPID}" ]] || continue
        result="$(classify_process "${pid}")" || result="unknown	(判定に失敗)"
        kind="${result%%$'\t'*}"; exe="${result#*$'\t'}"
        [[ "${kind}" == none || "${kind}" == vanished ]] && continue
        comm="$(cat -- "${dir}/comm" 2>/dev/null || echo '?')"
        case "${kind}" in
            broker) allowed+=("PID ${pid}（Unity CLI 認証ブローカー: ${exe}）") ;;
            licensing) allowed+=("PID ${pid}（Unity Licensing Client: ${exe}）") ;;
            blender) blocked+=("PID ${pid}（Blender: ${exe}）") ;;
            editor) blocked+=("PID ${pid}（Unity Editor: ${exe}）") ;;
            editor_related) blocked+=("PID ${pid}（Unity Editor 関連プロセス: ${exe}、プロセス名 ${comm}）") ;;
            unreadable) blocked+=("PID ${pid}（判別できないプロセス: ${exe}）") ;;
            *) blocked+=("PID ${pid}（判別できない Unity・Blender 関連プロセス: 実行ファイル ${exe}、プロセス名 ${comm}）") ;;
        esac
    done

    local item
    for item in "${allowed[@]+"${allowed[@]}"}"; do
        log "実行中のプロセスを許可します: ${item}"
    done
    if (( ${#blocked[@]} > 0 )); then
        for item in "${blocked[@]}"; do
            err "実行中のプロセス: ${item}"
        done
        guide_env_check
        fail "${EXIT_PRECHECK}" "Blender・Unity Editor、または判別できない Unity・Blender 関連プロセスが実行中です。終了してから実行してください（コマンドライン引数はログに出力していません）"
    fi
    log "実行中の Blender・Unity Editor はありません"
}

# ============================================================================
# 環境復旧との排他・案内（設計書 10.2・12 章）
# ============================================================================

# 環境の確認を案内する（環境に関する事前確認の失敗。Git・検証用コピーの問題には使わない）
guide_env_check() {
    err "実行環境の状態は ${RESTORE_CHECK_CMD} で確認できます（確認だけを行い、環境は変更しません）。"
    add_note "実行環境の確認: ${RESTORE_CHECK_CMD}"
}

# ライセンスの復旧を案内する（Unity のライセンス無効 198）
guide_license_restore() {
    err "環境とライセンスの状態を ${RESTORE_CHECK_CMD} で確認し、ライセンスの復旧が必要な場合は"
    err "${RESTORE_LICENSE_CMD} で正規の手順により復旧してください（復旧の完了後にこのスクリプトを再実行します）。"
    add_note "環境の確認: ${RESTORE_CHECK_CMD}。ライセンスの復旧: ${RESTORE_LICENSE_CMD}（完了後に再実行）"
}

# 環境に関する事前確認の失敗（60）。環境の確認を案内して停止する
fail_env() {
    err "$*"
    guide_env_check
    err "失敗したステップ: ${CURRENT_STEP}（終了コード ${EXIT_PRECHECK}）"
    err "ログ: ${RUN_LOG_DIR}"
    exit "${EXIT_PRECHECK}"
}

# 復旧の状態ディレクトリを使えることを確認する（restore_environment.sh の ensure_private_dir と同じ条件:
# シンボリックリンクでない・所有者が実行ユーザー・権限 0700。ない場合は 0700 で作成する）
ensure_restore_state_dir() {
    local dir="${RESTORE_STATE_DIR}" owner d
    for d in "${HATCH_ROOT}" "${HATCH_ROOT}/workspace" "${HATCH_ROOT}/workspace/state"; do
        [[ ! -L "${d}" ]] || return 1
    done
    mkdir -p -- "${HATCH_ROOT}/workspace/state" 2>/dev/null || return 1
    [[ ! -L "${dir}" ]] || return 1
    if [[ ! -d "${dir}" ]]; then
        mkdir -p -- "${dir}" 2>/dev/null || return 1
    fi
    [[ -d "${dir}" && ! -L "${dir}" ]] || return 1
    owner="$(stat -c '%u' -- "${dir}" 2>/dev/null || true)"
    [[ "${owner}" == "$(id -u)" ]] || return 1
    chmod 0700 -- "${dir}" 2>/dev/null || return 1
    return 0
}

# 復旧のロック（fd 8）→ パイプラインのロック（fd 9）の順に、いずれも待たずに取得する。
# restore_environment.sh・restore_unity_license.sh と同じ順序・同じファイル。どちらもスクリプトの終了まで保持し、
# 終了時（正常・異常・中断）にファイル記述子とともに解放される。子プロセスには引き継がない（run_monitored を参照）
acquire_locks() {
    local old_umask
    if ! ensure_restore_state_dir; then
        fail_env "復旧の状態ディレクトリを使用できません（シンボリックリンク、所有者が実行ユーザーでない、または権限を 0700 にできない）: ${RESTORE_STATE_DIR}"
    fi
    [[ ! -L "${RESTORE_LOCK}" ]] || fail_env "ロックファイルがシンボリックリンクです: ${RESTORE_LOCK}"
    old_umask="$(umask)"
    umask 077
    if ! exec 8>>"${RESTORE_LOCK}"; then
        umask "${old_umask}"
        fail_env "復旧のロックファイルを開けません: ${RESTORE_LOCK}"
    fi
    umask "${old_umask}"
    if ! flock -n 8; then
        err "環境復旧（restore_environment.sh・restore_unity_license.sh）が実行中です（${RESTORE_LOCK}）。"
        err "復旧の実行中はパイプラインを開始しません。復旧の終了を待ち、${RESTORE_CHECK_CMD} で環境を確認してから再実行してください。"
        add_note "環境復旧の実行中のため開始しませんでした。終了後に ${RESTORE_CHECK_CMD} で確認してから再実行"
        fail "${EXIT_PRECHECK}" "環境復旧が実行中です（復旧のロックを取得できません）"
    fi
    log "復旧のロックを取得しました: ${RESTORE_LOCK}"
    test_hook after_restore_lock

    mkdir -p -- "${LOG_ROOT}/pipeline"
    [[ ! -L "${PIPELINE_LOCK}" ]] || fail_env "ロックファイルがシンボリックリンクです: ${PIPELINE_LOCK}"
    exec 9>>"${PIPELINE_LOCK}" || fail_env "パイプラインのロックファイルを開けません: ${PIPELINE_LOCK}"
    flock -n 9 || fail "${EXIT_PRECHECK}" "別の run_pipeline.sh が実行中です"
    log "パイプラインのロックを取得しました: ${PIPELINE_LOCK}"
    test_hook after_locks
}

# 復旧セッションの状態ファイル（license-restore/current.state）を読み取りだけで検証する。
# 形式は restore_unity_license.sh の load_state、進行中の判定は restore_environment.sh の lr_in_progress と同じ。
# 結果: LR_CHECK=none / finished / old_boot / in_progress / invalid（LR_CHECK_ERROR に理由）
LR_CHECK=""; LR_CHECK_ERROR=""
LR_SESSION=""; LR_PHASE=""; LR_BOOT=""; LR_REASON=""
read_restore_session() {
    local f="${LR_STATE_FILE}" line key val mode owner size boot
    local -A seen=()
    LR_CHECK=invalid; LR_CHECK_ERROR=""
    LR_SESSION=""; LR_PHASE=""; LR_BOOT=""; LR_REASON=""
    if [[ -L "${LR_DIR}" ]] || { [[ -e "${LR_DIR}" ]] && [[ ! -d "${LR_DIR}" ]]; }; then
        LR_CHECK_ERROR="状態ディレクトリがシンボリックリンクか、ディレクトリではありません: ${LR_DIR}"; return 0
    fi
    if [[ ! -e "${f}" && ! -L "${f}" ]]; then
        LR_CHECK=none; return 0
    fi
    if [[ -L "${f}" || ! -f "${f}" ]]; then
        LR_CHECK_ERROR="通常のファイルではありません"; return 0
    fi
    owner="$(stat -c '%u' -- "${f}" 2>/dev/null || true)"
    if [[ "${owner}" != "$(id -u)" ]]; then
        LR_CHECK_ERROR="所有者が実行ユーザーではありません"; return 0
    fi
    mode="$(stat -c '%a' -- "${f}" 2>/dev/null || true)"
    if [[ ! "${mode}" =~ ^[0-7]{3,4}$ ]] || (( (8#${mode}) & 8#077 )); then
        LR_CHECK_ERROR="権限が 0600 ではありません（${mode:-不明}）"; return 0
    fi
    size="$(stat -c '%s' -- "${f}" 2>/dev/null || true)"
    if [[ ! "${size}" =~ ^[0-9]+$ ]] || (( size > LR_STATE_MAX_BYTES )); then
        LR_CHECK_ERROR="サイズが不正です（${size:-不明} バイト）"; return 0
    fi
    if [[ ! -r "${f}" ]]; then
        LR_CHECK_ERROR="読み取れません"; return 0
    fi
    while IFS= read -r line || [[ -n "${line}" ]]; do
        [[ -n "${line}" ]] || continue
        if [[ "${line}" != *$'\t'* ]]; then LR_CHECK_ERROR="形式が不正な行があります"; return 0; fi
        key="${line%%$'\t'*}"; val="${line#*$'\t'}"
        if [[ ! "${key}" =~ ^[a-z_]{1,40}$ ]]; then LR_CHECK_ERROR="形式が不正なキーがあります"; return 0; fi
        if [[ -n "${seen[${key}]:-}" ]]; then LR_CHECK_ERROR="キーが重複しています: ${key}"; return 0; fi
        seen[${key}]=1
        case "${key}" in
            session_id) LR_SESSION="${val}" ;;
            phase) LR_PHASE="${val}" ;;
            boot_id) LR_BOOT="${val}" ;;
            reason) LR_REASON="${val}" ;;
        esac
    done <"${f}" || { LR_CHECK_ERROR="読み取りに失敗しました"; return 0; }
    if [[ ! "${LR_SESSION}" =~ ^[0-9a-f]{20}$ ]]; then LR_CHECK_ERROR="session_id が不正です"; return 0; fi
    case "${LR_PHASE}" in
        preparing|prepared|login_started|logged_in|activated|cleaned|verified|aborted|cleanup_pending) ;;
        *) LR_CHECK_ERROR="phase が不正です"; LR_PHASE=""; return 0 ;;
    esac
    if [[ ! "${LR_BOOT}" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
        LR_CHECK_ERROR="boot_id が不正です"; return 0
    fi
    # reason は表示と verify_invalid の判定にだけ使う（書き手が制御文字を除いている。表示用に念のため除く）
    LR_REASON="$(printf '%s' "${LR_REASON}" | tr -d '\000-\037\177' | cut -c1-120)"
    # 終了した状態（verified・aborted、verify で無効と判定された cleaned）は boot_id によらず通過する
    case "${LR_PHASE}" in
        verified|aborted) LR_CHECK=finished; return 0 ;;
        cleaned) if [[ "${LR_REASON}" == verify_invalid ]]; then LR_CHECK=finished; return 0; fi ;;
    esac
    # 途中の状態: 同じ boot_id なら進行中。現在の boot_id を確認できなければ判定できない（安全側で停止）
    boot="$(cat -- "${BOOT_ID_FILE}" 2>/dev/null || true)"
    if [[ ! "${boot}" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
        LR_CHECK_ERROR="現在の boot_id を確認できません（${BOOT_ID_FILE}）"; return 0
    fi
    if [[ "${LR_BOOT}" != "${boot}" ]]; then
        LR_CHECK=old_boot; return 0
    fi
    LR_CHECK=in_progress
}

# 復旧セッションが進行中なら開始しない（両方のロックの取得後に呼ぶ。状態ファイル・プロセスには何もしない）
check_restore_session() {
    read_restore_session
    case "${LR_CHECK}" in
        none)
            log "ライセンスの復旧セッションの記録はありません" ;;
        finished)
            log "ライセンスの復旧セッション ${LR_SESSION} は終了しています（状態 ${LR_PHASE}${LR_REASON:+、${LR_REASON}}）" ;;
        old_boot)
            log "ライセンスの復旧セッション ${LR_SESSION}（状態 ${LR_PHASE}）は VM 交換・再起動の前のものです（boot_id 不一致）。記録としてだけ扱い、状態ファイル・プロセスには何もしません"
            add_note "VM 交換・再起動の前の復旧セッションの記録があります（${LR_SESSION}、状態 ${LR_PHASE}）。パイプラインの実行には影響しません" ;;
        in_progress)
            err "ライセンスの復旧セッション ${LR_SESSION} が進行中です（状態 ${LR_PHASE}${LR_REASON:+、${LR_REASON}}）。復旧の途中ではパイプラインを開始しません。"
            err "新しい復旧セッションを作るのではなく、既存の復旧を続きから再開して完了させてください: ${RESTORE_LICENSE_CMD}"
            err "（再実行すると、進行中のセッションの続きから再開します。状態は ${RESTORE_CHECK_CMD} または scripts/restore_unity_license.sh status で確認できます）"
            add_note "ライセンスの復旧セッション ${LR_SESSION}（状態 ${LR_PHASE}）が進行中のため開始しませんでした。${RESTORE_LICENSE_CMD} で再開・完了してから再実行"
            fail "${EXIT_PRECHECK}" "ライセンスの復旧セッションが進行中です: ${LR_STATE_FILE}" ;;
        *)
            err "ライセンスの復旧セッションの状態ファイルを検証できません（${LR_CHECK_ERROR}）: ${LR_STATE_FILE}"
            err "復旧の途中である可能性を否定できないため開始しません（状態ファイル・プロセスには何もしていません。自動では削除しません）。"
            guide_env_check
            fail "${EXIT_PRECHECK}" "復旧セッションの状態ファイルを検証できません: ${LR_STATE_FILE}" ;;
    esac
}

# ============================================================================
# 実行履歴・実行中の状態・未完了の実行の検知（STEP 10-3a。設計書 12.3）
#
#   pipeline-history.tsv   : 実行履歴（追記のみ。start / end / interrupted）。0600
#   pipeline-current.state : 実行中の状態（キー<TAB>値）。各ステップの開始時に原子的に置き換え、
#                            end の記録後に削除する。VM 交換・SIGKILL では残り、次回の実行が検知する。0600
#   いずれも状態ディレクトリ（0700）に置き、パイプラインのロックを保持している間だけ読み書きする。
#   不正な状態ファイル・履歴は自動で削除・上書きせず、終了コード 60 で停止して手動での確認を案内する。
# ============================================================================
readonly HISTORY_VERSION=1
readonly HISTORY_HEADER=$'#version\tevent\trun_id\trecorded_at\tboot_id\tgit_sha\tresult\texit_code\tstep\telapsed_sec\twebgl_peak_mib\twebgl_min_avail_mib\twebgl_max_swap_mib\tzip_sha256\tlog_dir\tdetail'
readonly RUN_STATE_VERSION=1
readonly RUN_STATE_MAX_BYTES=65536

PARENT_LOG_WARNING=""      # 既存のログの親ディレクトリに other の権限がある場合の警告
RUN_STARTED=0             # start を記録し、実行中の状態ファイルを作成した
RUN_STATE_FINISHED=0      # end を記録した（または記録を試みた）
INTERRUPT_SIGNAL=""       # SIGINT / SIGTERM
BOOT_ID_NOW=""
SELF_STARTTIME=""
WEBGL_PEAK_KIB=""; WEBGL_MIN_AVAIL_KIB=""; WEBGL_MAX_SWAP_KIB=""
ZIP_SHA256=""

now_iso() { date '+%Y-%m-%dT%H:%M:%S%z'; }

# 履歴・状態ファイルに書く値から、タブ・改行・制御文字を除く
tsv_value() {
    local v
    v="$(printf '%s' "${1:-}" | tr '\t\r\n' '   ' | tr -d '\000-\010\013\014\016-\037\177')"
    printf '%s' "${v:--}"
}

kib_to_mib() { if [[ "${1:-}" =~ ^[0-9]+$ ]]; then echo $(( $1 / 1024 )); else echo -; fi; }

# /proc/PID/stat の starttime（22 番目の項目）。コマンド名の括弧の後から数える
proc_starttime() {
    local stat rest
    stat="$(cat -- "/proc/$1/stat" 2>/dev/null)" || return 1
    rest="${stat##*) }"
    # rest の 1 番目が state（3 番目の項目）なので、starttime は rest の 20 番目
    awk '{print $20}' <<<"${rest}"
}

read_boot_id_now() {
    BOOT_ID_NOW="$(cat -- "${BOOT_ID_FILE}" 2>/dev/null || true)"
    [[ "${BOOT_ID_NOW}" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]
}

# 不正な履歴・状態ファイルの案内（手動での確認。自動では削除・上書きしない）
fail_record() {
    err "$1"
    err "内容を確認してください。このスクリプトは履歴・状態ファイルを削除・上書きしません。"
    err "確認の手順は README の「実行履歴と中断の検知」を参照してください（状態ファイル: ${RUN_STATE_FILE}、履歴: ${HISTORY_FILE}）。"
    add_note "履歴・状態ファイルの確認が必要なため開始しませんでした: $1"
    fail "${EXIT_PRECHECK}" "$1"
}

# 通常のファイル・シンボリックリンクでない・所有者が実行ユーザー・グループとその他に権限がない、を確認する
#   $1: パス $2: 上限サイズ。問題があれば理由を表示して 1 を返す
private_file_ok() {
    local f="$1" max="$2" owner mode size
    if [[ -L "${f}" || ! -f "${f}" ]]; then echo "通常のファイルではありません（シンボリックリンク・ディレクトリなど）"; return 1; fi
    owner="$(stat -c '%u' -- "${f}" 2>/dev/null || true)"
    if [[ "${owner}" != "$(id -u)" ]]; then echo "所有者が実行ユーザーではありません"; return 1; fi
    mode="$(stat -c '%a' -- "${f}" 2>/dev/null || true)"
    if [[ ! "${mode}" =~ ^[0-7]{3,4}$ ]] || (( (8#${mode}) & 8#077 )); then echo "権限が 0600 ではありません（${mode:-不明}）"; return 1; fi
    size="$(stat -c '%s' -- "${f}" 2>/dev/null || true)"
    if [[ ! "${size}" =~ ^[0-9]+$ ]] || { (( max > 0 )) && (( size > max )); }; then echo "サイズが不正です（${size:-不明} バイト）"; return 1; fi
    [[ -r "${f}" ]] || { echo "読み取れません"; return 1; }
    return 0
}

# 読み取りに失敗した理由（エラーの文言）を得る（診断用。判定には使わない。ファイルを最後まで読み、成功した場合はその旨を返す）
read_error_reason() {
    local err
    if err="$( { cat -- "$1" >/dev/null; } 2>&1 )"; then
        echo "理由不明。再確認では読み取れたため、一時的な失敗の可能性があります"
    else
        err="${err%%$'\n'*}"; echo "${err##*: }"
    fi
}

# 履歴の見出し行を確認する（判定の条件は従来どおり: 1 行目が改行で終わり、HISTORY_HEADER と一致すること）。
# 開けない・読み取りエラー・シグナルによる中断は 2、空・改行の前に終わっている・内容が異なるは 1 を返し、理由を出力する。
# 内容が異なる場合は、長さ・最初に異なる位置・CR・BOM の有無だけを出力する（行の内容そのものは出力しない）
#   $1: 読むパス
check_history_header() {
    local f="$1" fd="" out err rest rc line size i n LC_ALL=C
    local -r mark="@@cc-muse-history-read@@"
    if ! { exec {fd}<"${f}"; } 2>/dev/null; then
        echo "見出し行を読み取れません（開けません: $(read_error_reason "${f}")）"; return 2
    fi
    # 読み取りエラーの文言（read の標準エラー）・終了コード・読み取った内容を区切って受け取る（記述子は同じものを使う）
    out="$( { IFS= read -r -u "${fd}" line; printf '\n%s\n%d\n%s.' "${mark}" "$?" "${line}"; } 2>&1 )"
    exec {fd}<&-
    err="${out%%$'\n'"${mark}"$'\n'*}"
    rest="${out#*$'\n'"${mark}"$'\n'}"
    rc="${rest%%$'\n'*}"; line="${rest#*$'\n'}"; line="${line%.}"
    if [[ -n "${err}" ]]; then
        err="${err%%$'\n'*}"; echo "見出し行を読み取れません（読み取りエラー: ${err##*: }）"; return 2
    fi
    if (( rc > 128 )); then
        echo "見出し行を読み取れません（シグナルで中断されました。read の終了コード ${rc}）"; return 2
    fi
    if (( rc != 0 )); then
        if [[ -n "${line}" ]]; then
            echo "見出し行が改行で終わっていません（ファイルの終わり。${#line} バイト）"; return 1
        fi
        size="$(stat -c %s -- "${f}" 2>/dev/null || echo '?')"
        if [[ "${size}" == 0 ]]; then
            echo "履歴が空です（見出し行がありません）"; return 1
        fi
        echo "見出し行を読み取れません（read の終了コード ${rc}、ファイル ${size} バイト）"; return 2
    fi
    [[ "${line}" == "${HISTORY_HEADER}" ]] && return 0
    n=${#line}; (( ${#HISTORY_HEADER} < n )) && n=${#HISTORY_HEADER}
    for (( i = 0; i < n; i++ )); do [[ "${line:i:1}" == "${HISTORY_HEADER:i:1}" ]] || break; done
    echo "見出し行（形式・バージョン）が想定と異なります（長さ ${#line} バイト、期待 ${#HISTORY_HEADER} バイト。最初に異なる位置: $(( i + 1 )) バイト目。CR: $([[ "${line}" == *$'\r'* ]] && echo あり || echo なし)、BOM: $([[ "${line}" == $'\xef\xbb\xbf'* ]] && echo あり || echo なし)）"
    return 1
}

# 履歴ファイルの全体（見出し行と全レコード）を検証する（読み取りのみ）。
#   問題があれば理由（行番号を含む）を表示して、内容の不正は 1、読み取りの失敗は 2 を返す。ルールは README「実行履歴と中断の検知」を参照
#   - 見出し行が HISTORY_HEADER と一致し、ファイルが改行で終わる。制御文字（タブ・改行以外）を含まない
#   - 各レコード: 16 列、空の列がない、version=1、event・run_id・recorded_at・boot_id・git_sha・result・exit_code・
#     elapsed_sec・メモリ・zip_sha256・detail の形式が event ごとに正しい
#   - 同じ run_id: start・end・interrupted はそれぞれ 1 件まで。end・interrupted は start の後で、同じ boot_id。
#     end と interrupted の両方はない。interrupted の detected_by は別の run_id
#   - 読み取りの失敗（開けない・読み取りエラー・シグナルによる中断、tail・tr・awk の失敗）は、内容の不正と区別して報告する。
#     読み取りに失敗した確認は通過させない（診断用の区別で、自動の再試行はせず、検証の条件・履歴の形式は変えない）
#   $1: 確認の場面（ensure / start / end / interrupted。テスト用の失敗点の指定にだけ使う）
validate_history() {
    local ctx="${1:-}" f="${HISTORY_FILE}" hf tf cf af out rc=0
    hf="${f}"; tf="${f}"; cf="${f}"; af="${f}"
    # テスト用の失敗点（CC_MUSE_PIPELINE_TEST_ROOT の指定時のみ）: 読むパスを差し替えて、実際の open・read の失敗を起こす
    #   history_<種類>:<確認の場面（ensure / start / end / interrupted）>。判定の条件は変えない
    if [[ -n "${TEST_ROOT}" && -n "${ctx}" ]]; then
        if test_fault "history_open_fail:${ctx}"; then hf="${TEST_ROOT}/.cc-muse-no-such-history"; fi
        if test_fault "history_read_eio:${ctx}"; then hf=/proc/self/mem; fi
        if test_fault "history_read_isdir:${ctx}"; then hf="${TEST_ROOT}"; fi
        if test_fault "history_tail_eio:${ctx}"; then tf=/proc/self/mem; fi
        if test_fault "history_tr_fail:${ctx}"; then cf="${TEST_ROOT}"; fi   # tr は入力のリダイレクトで読むため、ディレクトリで実際の読み取りエラーを起こす
        if test_fault "history_awk_eio:${ctx}"; then af=/proc/self/mem; fi
    fi
    check_history_header "${hf}" || return $?
    # 最後の行が改行で終わること（読み取りに失敗した場合は、改行で終わっているとはみなさない）
    if ! out="$(LC_ALL=C tail -c 1 -- "${tf}" 2>/dev/null)"; then
        echo "最後の 1 バイトを読み取れません（tail: $(read_error_reason "${tf}")）"; return 2
    fi
    if [[ -n "${out}" ]]; then
        echo "最後の行が改行で終わっていません（書き込みが途中で終わった可能性があります）"; return 1
    fi
    # 制御文字（タブ・改行以外）を含まないこと（読み取りに失敗した場合は、含まないとはみなさない。
    # 2>/dev/null を入力のリダイレクトより前に置き、開けない場合のエラーが標準エラーに出ないようにする）
    if ! out="$(LC_ALL=C tr -d '\t\n\040-\176\200-\377' 2>/dev/null <"${cf}" | wc -c)"; then
        echo "制御文字の確認でファイルを読み取れません（tr: $(read_error_reason "${cf}")）"; return 2
    fi
    if [[ "${out}" != 0 ]]; then
        echo "制御文字（タブ・改行以外）を含んでいます"; return 1
    fi
    out="$(LC_ALL=C awk -F'\t' '
        function bad(msg) { printf "行 %d: %s\n", NR, msg; failed = 1; exit 1 }
        function isnum(v) { return v ~ /^[0-9]+$/ }
        function isrunid(v,  t) { t = v; gsub(/[0-9]/, "d", t); return t ~ /^dddddddd_dddddd_d+$/ }
        function isuuid(v,  t) { t = v; gsub(/[0-9a-f]/, "x", t); return t == "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx" }
        function ishex(v, n) { return length(v) == n && v ~ /^[0-9a-f]+$/ }
        function istime(v,  t) { t = v; gsub(/[0-9]/, "d", t); return t == "dddd-dd-ddTdd:dd:dd+dddd" || t == "dddd-dd-ddTdd:dd:dd-dddd" }
        NR == 1 { next }
        {
            if (NF != 16) bad("列数が 16 ではありません（" NF " 列）")
            for (i = 1; i <= 16; i++) if ($i == "") bad(i " 列目が空です（必須）")
            if ($1 != "1") bad("version が 1 ではありません（" $1 "）")
            ev = $2; id = $3
            if (ev != "start" && ev != "end" && ev != "interrupted") bad("event が不正です（" ev "）")
            if (!isrunid(id)) bad("run_id の形式が不正です")
            if (!istime($4)) bad("recorded_at の形式が不正です")
            if (!isuuid($5)) bad("boot_id の形式が不正です")
            if ($6 != "-" && !ishex($6, 40)) bad("git_sha の形式が不正です")
            for (i = 11; i <= 13; i++) if ($i != "-" && !isnum($i)) bad(i " 列目（メモリ）の形式が不正です")
            if ($14 != "-" && !ishex($14, 64)) bad("zip_sha256 の形式が不正です")
            if ($15 == "-") bad("log_dir がありません")
            if (ev == "start") {
                if ($7 != "-" || $8 != "-") bad("start の result・exit_code は - です")
                if (!isnum($10)) bad("elapsed_sec の形式が不正です")
                if ($16 != "-") bad("start の detail は - です")
                if (id in st) bad("同じ run_id の start が重複しています（" id "）")
                st[id] = NR; boot[id] = $5
            } else if (ev == "end") {
                if ($7 != "success" && $7 != "failure" && $7 != "interrupted") bad("end の result が不正です（" $7 "）")
                if (!isnum($8) || length($8) > 3 || $8 + 0 > 255) bad("exit_code の形式が不正です（" $8 "）")
                if ($7 == "success" && $8 + 0 != 0) bad("result success の exit_code が 0 ではありません")
                if ($7 != "success" && $8 + 0 == 0) bad("result " $7 " の exit_code が 0 です")
                if (!isnum($10)) bad("elapsed_sec の形式が不正です")
                if ($7 == "interrupted" && $16 != "SIGINT" && $16 != "SIGTERM") bad("中断の end の detail がシグナル名ではありません")
                if ($7 != "interrupted" && $16 != "-") bad("end の detail が不正です")
                if (id in en) bad("同じ run_id の end が重複しています（" id "）")
                if (id in it) bad("同じ run_id に interrupted と end の両方があります（" id "）")
                if (!(id in st)) bad("start のない end があります（" id "）")
                if (boot[id] != $5) bad("end の boot_id が start と異なります（" id "）")
                en[id] = NR
            } else {
                if ($7 != "vm_swap_or_reboot" && $7 != "abnormal_exit") bad("interrupted の result が不正です（" $7 "）")
                if ($8 != "-" || $10 != "-") bad("interrupted の exit_code・elapsed_sec は - です")
                if ($16 !~ /^detected_by=/ || !isrunid(substr($16, 13)) || substr($16, 13) == id) bad("interrupted の detail（detected_by）が不正です")
                if (id in it) bad("同じ run_id の interrupted が重複しています（" id "）")
                if (id in en) bad("同じ run_id に end と interrupted の両方があります（" id "）")
                if (!(id in st)) bad("start のない interrupted があります（" id "）")
                if (boot[id] != $5) bad("interrupted の boot_id が start と異なります（" id "）")
                it[id] = NR
            }
        }
    ' "${af}" 2>/dev/null)" || rc=$?
    if (( rc == 1 )); then
        printf '%s\n' "${out}"; return 1             # 内容の不正（行番号と理由）
    elif (( rc != 0 )); then
        echo "レコードの確認でファイルを読み取れません（awk の終了コード ${rc}: $(read_error_reason "${af}")）"; return 2
    fi
    return 0
}

# 履歴ファイルを確認する（なければ 0600 で作成し、見出し行を書く）。不正なら停止する（自動では修復・削除・上書きしない）
ensure_history_file() {
    local why rc
    if [[ ! -e "${HISTORY_FILE}" && ! -L "${HISTORY_FILE}" ]]; then
        if ! ( umask 077; set -o noclobber; printf '%s\n' "${HISTORY_HEADER}" >"${HISTORY_FILE}" ) 2>/dev/null; then
            fail_record "実行履歴を作成できません: ${HISTORY_FILE}"
        fi
        log "実行履歴を作成しました: ${HISTORY_FILE}"
        return 0
    fi
    why="$(private_file_ok "${HISTORY_FILE}" 0)" || fail_record "実行履歴を使用できません（${why}）: ${HISTORY_FILE}"
    rc=0; why="$(validate_history ensure)" || rc=$?
    if (( rc == 2 )); then
        fail_record "実行履歴を読み取れません（${why//$'\n'/ }）: ${HISTORY_FILE}"
    elif (( rc != 0 )); then
        fail_record "実行履歴の内容が不正です（${why//$'\n'/ }）: ${HISTORY_FILE}"
    fi
}

# 履歴に 1 行を追記する（失敗したら 1 を返す）。列は HISTORY_HEADER の順
#   $1: event $2: run_id $3: boot_id $4: git_sha $5: result $6: exit_code $7: step $8: elapsed_sec
#   $9: webgl_peak_mib $10: webgl_min_avail_mib $11: webgl_max_swap_mib $12: zip_sha256 $13: log_dir $14: detail
#   失敗した場合は、失敗した確認・処理と理由を HISTORY_ERROR に残す（診断用。履歴の内容・追記する行は含めない）
HISTORY_ERROR=""
append_history() {
    local line i why rc
    HISTORY_ERROR=""
    if [[ -n "${TEST_ROOT}" && "${CC_MUSE_PIPELINE_TEST_FAIL_AT:-}" == "history_$1" ]]; then   # テスト用の失敗点
        HISTORY_ERROR="test_fault: テスト用の失敗点（history_$1）"; return 1
    fi
    line="${HISTORY_VERSION}"$'\t'"$(tsv_value "$1")"$'\t'"$(tsv_value "$2")"$'\t'"$(now_iso)"
    for (( i = 3; i <= 14; i++ )); do
        line+=$'\t'"$(tsv_value "${!i:-}")"
    done
    # 追記の前に、置き換え・シンボリックリンク化されていないこと、内容が正しいことを再確認する
    if ! why="$(private_file_ok "${HISTORY_FILE}" 0)"; then
        HISTORY_ERROR="private_file_ok: ${why:-理由不明}"; return 1
    fi
    rc=0; why="$(validate_history "$1")" || rc=$?
    if (( rc != 0 )); then
        why="${why//$'\n'/ }"
        if (( rc == 2 )); then
            HISTORY_ERROR="validate_history（読み取りの失敗）: ${why:-理由不明}"
        else
            HISTORY_ERROR="validate_history: ${why:-理由不明}"   # 内容の不正（従来どおりの文言）
        fi
        return 1
    fi
    if ! why="$( { printf '%s\n' "${line}" >>"${HISTORY_FILE}"; } 2>&1 )"; then
        why="${why//$'\n'/ }"; HISTORY_ERROR="printf（追記）: ${why:-理由不明}"; return 1
    fi
    return 0
}

# 履歴に、指定した run_id・event の行がいくつあるか（validate_history で検証した後に使う）
history_count() {
    awk -F'\t' -v id="$1" -v ev="$2" 'NR > 1 && $3 == id && $2 == ev { n++ } END { print n + 0 }' "${HISTORY_FILE}" 2>/dev/null || echo 0
}

# 実行中の状態ファイルを原子的に置き換える（同じディレクトリの一時ファイルに書いてから mv）。失敗したら 1
write_run_state() {
    local tmp
    if [[ -L "${RUN_STATE_FILE}" ]] || { [[ -e "${RUN_STATE_FILE}" ]] && [[ ! -f "${RUN_STATE_FILE}" ]]; }; then
        return 1
    fi
    tmp="$(umask 077; mktemp -p "${RESTORE_STATE_DIR}" ".pipeline-current.state.tmp.XXXXXX" 2>/dev/null)" || return 1
    if ! {
        printf 'format_version\t%s\n' "${RUN_STATE_VERSION}"
        printf 'run_id\t%s\n' "${RUN_ID}"
        printf 'boot_id\t%s\n' "${BOOT_ID_NOW}"
        printf 'git_sha\t%s\n' "$(tsv_value "${GIT_SHA_RECORDED:-}")"
        printf 'pid\t%s\n' "$$"
        printf 'pid_starttime\t%s\n' "${SELF_STARTTIME}"
        printf 'started_at\t%s\n' "${RUN_STARTED_AT}"
        printf 'started_epoch\t%s\n' "${PIPELINE_START}"
        printf 'step\t%s\n' "$(tsv_value "${CURRENT_STEP}")"
        printf 'updated_at\t%s\n' "$(now_iso)"
        printf 'log_dir\t%s\n' "$(tsv_value "${RUN_LOG_DIR}")"
        printf 'phase\t%s\n' "${RUN_STATE_PHASE}"
        printf 'exit_code\t%s\n' "${RUN_STATE_EXIT:--}"
    } >"${tmp}" 2>/dev/null; then
        rm -f -- "${tmp}"; return 1
    fi
    if [[ -n "${TEST_ROOT}" && "${CC_MUSE_PIPELINE_TEST_FAIL_AT:-}" == "state_write:${CURRENT_STEP%%.*}" ]]; then
        rm -f -- "${tmp}"; return 1   # テスト用: 置き換えの直前で失敗させる（元のファイルは変わらない）
    fi
    sync -- "${tmp}" 2>/dev/null || true
    if ! mv -f -T -- "${tmp}" "${RUN_STATE_FILE}" 2>/dev/null; then
        rm -f -- "${tmp}"; return 1
    fi
    return 0
}

RUN_STARTED_AT=""
RUN_STATE_PHASE="running"
RUN_STATE_EXIT=""
GIT_SHA_RECORDED=""

# 各ステップの開始時に、実行中の状態（現在のステップ・コミット）を更新する。失敗しても処理は続ける
update_run_state() {
    (( RUN_STARTED == 1 && RUN_STATE_FINISHED == 0 )) || return 0
    [[ "${GIT_SHA}" =~ ^[0-9a-f]{40}$ ]] && GIT_SHA_RECORDED="${GIT_SHA}"
    if ! write_run_state; then
        warn "実行中の状態ファイルを更新できませんでした（前回の内容のまま残っています）: ${RUN_STATE_FILE}"
    fi
}

# 前回の実行の状態ファイルを検証して読み取る（読み取りのみ）。結果は PR_*。不正なら停止する
PR_RUN_ID=""; PR_BOOT=""; PR_SHA=""; PR_PID=""; PR_START=""; PR_STEP=""; PR_LOG=""; PR_PHASE=""; PR_EXIT=""; PR_STARTED_AT=""
read_previous_state() {
    local f="${RUN_STATE_FILE}" why line key val n=0
    local -A seen=() kv=()
    why="$(private_file_ok "${f}" "${RUN_STATE_MAX_BYTES}")" || fail_record "前回の実行の状態ファイルを使用できません（${why}）: ${f}"
    while IFS= read -r line || [[ -n "${line}" ]]; do
        [[ -n "${line}" ]] || continue
        n=$((n + 1))
        [[ "${line}" == *$'\t'* ]] || fail_record "前回の実行の状態ファイルに形式が不正な行があります: ${f}"
        key="${line%%$'\t'*}"; val="${line#*$'\t'}"
        [[ "${key}" =~ ^[a-z_]{1,40}$ ]] || fail_record "前回の実行の状態ファイルに形式が不正なキーがあります: ${f}"
        [[ -z "${seen[${key}]:-}" ]] || fail_record "前回の実行の状態ファイルでキーが重複しています（${key}）: ${f}"
        seen[${key}]=1; kv[${key}]="${val}"
    done <"${f}"
    [[ "${kv[format_version]:-}" == "${RUN_STATE_VERSION}" ]] || fail_record "前回の実行の状態ファイルの形式・バージョンが想定と異なります: ${f}"
    PR_RUN_ID="${kv[run_id]:-}"; PR_BOOT="${kv[boot_id]:-}"; PR_SHA="${kv[git_sha]:-}"
    PR_PID="${kv[pid]:-}"; PR_START="${kv[pid_starttime]:-}"; PR_STEP="${kv[step]:-}"
    PR_LOG="${kv[log_dir]:-}"; PR_PHASE="${kv[phase]:-}"; PR_EXIT="${kv[exit_code]:-}"; PR_STARTED_AT="${kv[started_at]:-}"
    [[ "${PR_RUN_ID}" =~ ^[0-9]{8}_[0-9]{6}_[0-9]+$ ]] || fail_record "前回の実行の状態ファイルの run_id が不正です: ${f}"
    [[ "${PR_BOOT}" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || fail_record "前回の実行の状態ファイルの boot_id が不正です: ${f}"
    [[ "${PR_PID}" =~ ^[1-9][0-9]{0,9}$ ]] || fail_record "前回の実行の状態ファイルの pid が不正です: ${f}"
    [[ "${PR_START}" =~ ^[0-9]{1,20}$ ]] || fail_record "前回の実行の状態ファイルの pid_starttime が不正です: ${f}"
    [[ "${PR_SHA}" == - || "${PR_SHA}" =~ ^[0-9a-f]{40}$ ]] || fail_record "前回の実行の状態ファイルの git_sha が不正です: ${f}"
    case "${PR_PHASE}" in
        running|finished) ;;
        *) fail_record "前回の実行の状態ファイルの phase が不正です: ${f}" ;;
    esac
    [[ "${PR_RUN_ID}" != "${RUN_ID}" ]] || fail_record "前回の実行の状態ファイルの run_id が今回と同じです: ${f}"
}

# 前回の実行が完了していない（実行中の状態ファイルが残っている）場合の確認と記録。
# 両方のロックの取得後・今回の start の記録前に呼ぶ。状態ファイルが正常で、履歴と整合する場合だけ
# interrupted を記録して状態ファイルを削除する。それ以外は停止する（自動では削除・上書きしない）
check_previous_run() {
    local starts ends interrupts cur_start reason detail
    if [[ ! -e "${RUN_STATE_FILE}" && ! -L "${RUN_STATE_FILE}" ]]; then
        log "前回の実行は完了しています（実行中の状態ファイルはありません）"
        return 0
    fi
    warn "前回の実行の状態ファイルが残っています: ${RUN_STATE_FILE}"
    read_previous_state
    ensure_history_file
    log "前回の実行: run_id ${PR_RUN_ID}、開始 ${PR_STARTED_AT}、最終ステップ ${PR_STEP}、PID ${PR_PID}、ログ ${PR_LOG}"
    starts="$(history_count "${PR_RUN_ID}" start)"
    ends="$(history_count "${PR_RUN_ID}" end)"
    interrupts="$(history_count "${PR_RUN_ID}" interrupted)"
    if (( starts != 1 )); then
        fail_record "前回の実行（${PR_RUN_ID}）の start の記録が履歴に ${starts} 件あり、状態ファイルと整合しません"
    fi
    if (( ends > 0 )); then
        fail_record "前回の実行（${PR_RUN_ID}）は履歴では終了（end）していますが、状態ファイルが残っています"
    fi
    if [[ "${PR_PHASE}" == finished ]]; then
        fail_record "前回の実行（${PR_RUN_ID}、終了コード ${PR_EXIT}）は終了しましたが、履歴に end を記録できていません"
    fi
    read_boot_id_now || fail_record "現在の boot_id を確認できないため、前回の実行の状態を判定できません（${BOOT_ID_FILE}）"
    log "パイプラインのロックは今回の実行が保持しています（ロックを取得できたことだけでは、前回の実行の終了を断定しません）"
    if [[ "${PR_BOOT}" != "${BOOT_ID_NOW}" ]]; then
        reason="vm_swap_or_reboot"
        detail="VM 交換・再起動による中断の可能性"
        log "前回の実行の boot_id が現在と異なります。${detail}があります（前回のプロセスには何もしません）"
    else
        cur_start="$(proc_starttime "${PR_PID}" 2>/dev/null || true)"
        if [[ -n "${cur_start}" && "${cur_start}" == "${PR_START}" ]]; then
            fail_record "前回の実行のプロセス（PID ${PR_PID}）が同じ識別情報（starttime）で存在します。前回の実行が終了していない可能性があります。プロセスを確認してください（このスクリプトはシグナルを送りません）"
        fi
        if [[ -n "${cur_start}" ]]; then
            log "前回の実行の PID ${PR_PID} は別のプロセス（starttime が異なる）に再利用されています。そのプロセスには何もしません"
        else
            log "前回の実行の PID ${PR_PID} のプロセスは存在しません"
        fi
        reason="abnormal_exit"
        detail="前回実行の異常終了の可能性"
        log "同じ boot_id で前回の実行の終了記録がありません。${detail}があります（SIGKILL・強制終了など。断定はできません）"
    fi
    if (( interrupts > 0 )); then
        log "前回の実行（${PR_RUN_ID}）の未完了は既に履歴に記録されています（重複して記録しません）"
    else
        append_history interrupted "${PR_RUN_ID}" "${PR_BOOT}" "${PR_SHA}" "${reason}" - "${PR_STEP}" - - - - - "${PR_LOG}" "detected_by=${RUN_ID}" \
            || fail_record "前回の実行（${PR_RUN_ID}）の未完了を履歴に記録できません（${HISTORY_ERROR:-理由不明}）: ${HISTORY_FILE}"
        log "前回の実行（${PR_RUN_ID}）の未完了を履歴に記録しました（${reason}）"
    fi
    add_note "前回の実行（${PR_RUN_ID}、最終ステップ ${PR_STEP}）は完了していません: ${detail}。前回のログ: ${PR_LOG}"
    # 履歴に記録した後でだけ、検証済みの状態ファイルを片付ける
    rm -f -- "${RUN_STATE_FILE}" || fail_record "前回の実行の状態ファイルを片付けられません: ${RUN_STATE_FILE}"
}

# 今回の実行の開始を記録する（状態ファイル → 履歴の start の順。ロックの保持中）
record_run_start() {
    read_boot_id_now || fail_record "現在の boot_id を確認できないため、実行の記録を開始できません（${BOOT_ID_FILE}）"
    SELF_STARTTIME="$(proc_starttime "$$" 2>/dev/null || true)"
    [[ "${SELF_STARTTIME}" =~ ^[0-9]+$ ]] || fail_record "このプロセスの識別情報（starttime）を取得できません"
    ensure_history_file
    if (( $(history_count "${RUN_ID}" start) + $(history_count "${RUN_ID}" end) + $(history_count "${RUN_ID}" interrupted) > 0 )); then
        fail_record "今回の実行 ID（${RUN_ID}）の記録が既に履歴にあります"
    fi
    RUN_STARTED_AT="$(now_iso)"
    RUN_STATE_PHASE="running"
    write_run_state || fail_record "実行中の状態ファイルを作成できません: ${RUN_STATE_FILE}"
    if ! append_history start "${RUN_ID}" "${BOOT_ID_NOW}" - - - "${CURRENT_STEP}" 0 - - - - "${RUN_LOG_DIR}" ""; then
        # 状態ファイルは start の記録と対になるため、作成した直後のものに限り片付ける
        rm -f -- "${RUN_STATE_FILE}"
        fail_record "実行履歴に start を記録できません（${HISTORY_ERROR:-理由不明}）: ${HISTORY_FILE}"
    fi
    RUN_STARTED=1
    log "実行履歴に記録しました（start）: ${HISTORY_FILE}"
}

# 終了を記録する（on_exit から。end の記録後に状態ファイルを削除する。失敗しても終了コードは変えない）
record_run_end() {
    local status="$1" result elapsed
    (( RUN_STARTED == 1 && RUN_STATE_FINISHED == 0 )) || return 0
    RUN_STATE_FINISHED=1
    if [[ -n "${INTERRUPT_SIGNAL}" ]]; then
        result="interrupted"
    elif (( status == 0 )); then
        result="success"
    else
        result="failure"
    fi
    elapsed=$(( $(date +%s) - PIPELINE_START ))
    [[ "${GIT_SHA}" =~ ^[0-9a-f]{40}$ ]] && GIT_SHA_RECORDED="${GIT_SHA}"
    if append_history end "${RUN_ID}" "${BOOT_ID_NOW}" "${GIT_SHA_RECORDED:-}" "${result}" "${status}" "${CURRENT_STEP}" "${elapsed}" \
            "$(kib_to_mib "${WEBGL_PEAK_KIB}")" "$(kib_to_mib "${WEBGL_MIN_AVAIL_KIB}")" "$(kib_to_mib "${WEBGL_MAX_SWAP_KIB}")" \
            "${ZIP_SHA256}" "${RUN_LOG_DIR}" "${INTERRUPT_SIGNAL}"; then
        if rm -f -- "${RUN_STATE_FILE}"; then
            log "実行履歴に記録しました（end、${result}、終了コード ${status}）"
        else
            warn "実行中の状態ファイルを削除できませんでした: ${RUN_STATE_FILE}（次回の実行で確認が必要です）"
        fi
    else
        # 状態ファイルに終了したことを残す（次回の実行で、履歴との不一致として確認を求める）
        RUN_STATE_PHASE="finished"; RUN_STATE_EXIT="${status}"
        err "実行履歴に end を記録できませんでした: ${HISTORY_FILE}（終了コード ${status} は変更しません。次回の実行で確認が必要です）"
        err "end を記録できなかった理由: ${HISTORY_ERROR:-不明}"
        if write_run_state; then
            log "実行中の状態ファイルに終了（phase finished、終了コード ${status}）を残しました: ${RUN_STATE_FILE}"
        else
            err "実行中の状態ファイルにも終了を残せませんでした（前回の内容のまま残っています）: ${RUN_STATE_FILE}"
        fi
        add_note "実行履歴に end を記録できませんでした（${HISTORY_FILE}。理由: ${HISTORY_ERROR:-不明}）"
    fi
}

# ============================================================================
# ログディレクトリ（新規作成するものを 0700、pipeline.log・summary.txt を 0600 にする）
#   既存の親ディレクトリ（logs/cc-muse/pipeline）の権限は変更しない（既存の運用で 2770 など）。
#   ただし、シンボリックリンク、所有者が実行ユーザーでない、その他（other）に権限がある場合は使用しない。
#   既存の実行ごとのディレクトリ・ファイルは変更しない。
# ============================================================================
setup_run_log_dir() {
    local parent="${LOG_ROOT}/pipeline" owner mode
    if [[ -L "${parent}" ]]; then
        printf '%s\n' "[run_pipeline] ERROR: ログの親ディレクトリがシンボリックリンクのため使用しません: ${parent}" >&2
        exit "${EXIT_PRECHECK}"
    fi
    if [[ ! -d "${parent}" ]]; then
        if ! mkdir -p -- "${LOG_ROOT}" 2>/dev/null || ! mkdir -m 0700 -- "${parent}" 2>/dev/null; then
            [[ -d "${parent}" && ! -L "${parent}" ]] || {
                printf '%s\n' "[run_pipeline] ERROR: ログの親ディレクトリを作成できません: ${parent}" >&2
                exit "${EXIT_PRECHECK}"
            }
        fi
    fi
    owner="$(stat -c '%u' -- "${parent}" 2>/dev/null || true)"
    mode="$(stat -c '%a' -- "${parent}" 2>/dev/null || true)"
    if [[ "${owner}" != "$(id -u)" ]] || [[ ! "${mode}" =~ ^[0-7]{3,4}$ ]]; then
        printf '%s\n' "[run_pipeline] ERROR: ログの親ディレクトリの所有者が実行ユーザーでないため使用しません（所有者 UID ${owner:-?}、権限 ${mode:-?}）: ${parent}" >&2
        exit "${EXIT_PRECHECK}"
    fi
    # 既存の親ディレクトリの権限は変更しない（互換性）。other に権限がある場合も、実行ごとのディレクトリ（0700）で保護する
    PARENT_LOG_WARNING=""
    if (( (8#${mode}) & 8#007 )); then
        PARENT_LOG_WARNING="ログの親ディレクトリにその他（other）の権限があります（権限 ${mode}。変更はしません。実行ごとのログディレクトリは 0700 で保護します）: ${parent}"
    fi
    if ! mkdir -m 0700 -- "${RUN_LOG_DIR}" 2>/dev/null || [[ -L "${RUN_LOG_DIR}" ]]; then
        printf '%s\n' "[run_pipeline] ERROR: ログディレクトリを作成できません: ${RUN_LOG_DIR}" >&2
        exit "${EXIT_PRECHECK}"
    fi
    # 親が setgid の場合に引き継ぐ setgid ビットも外し、0700 にする（新規作成したディレクトリのみ）
    chmod 00700 -- "${RUN_LOG_DIR}" 2>/dev/null || true
    ( umask 077; : >>"${PIPELINE_LOG}" ) 2>/dev/null || true
    chmod 0600 -- "${PIPELINE_LOG}" 2>/dev/null || true
}

# ============================================================================
# 1. 事前確認（リポジトリの状態を含む）
# ============================================================================
step_precheck() {
    CURRENT_STEP="1. 事前確認"
    section "${CURRENT_STEP}"

    local cmd missing=()
    for cmd in git tar python3 sha256sum setsid flock ps awk grep sed stat timeout free; do
        command -v "${cmd}" >/dev/null 2>&1 || missing+=("${cmd}")
    done
    if (( ${#missing[@]} > 0 )); then
        fail_env "必要なコマンドがありません: ${missing[*]}"
    fi
    load_timeouts
    load_mem_settings          # メモリの警告の条件（不正な値は既定値。処理は止めない）
    mem_sources_init || true   # PSI・cgroup v2・/proc/vmstat を取得できるか（取得できなくても続ける）

    [[ -x "${UNITY_RUN}" ]] || fail_env "unity-run が見つからないか実行できません: ${UNITY_RUN}"
    [[ -x "${BLENDER_BIN}" ]] || fail_env "Blender が見つからないか実行できません: ${BLENDER_BIN}"
    [[ -d "${REPO_DIR}/.git" ]] || fail "${EXIT_PRECHECK}" "リポジトリが見つかりません: ${REPO_DIR}"
    [[ -f "${REPO_DIR}/scripts/run_blender_sample.sh" ]] || fail "${EXIT_PRECHECK}" "scripts/run_blender_sample.sh が見つかりません"
    check_blender_output_path
    log "unity-run    : ${UNITY_RUN}"
    log "Blender      : ${BLENDER_BIN} -> $(readlink -f "${BLENDER_BIN}")"
    log "リポジトリ   : ${REPO_DIR}"

    # 環境復旧の実行中・パイプラインの多重起動を防ぐ（復旧のロック → パイプラインのロック。
    # ロックはスクリプト終了時に自動で解放される）。両方を取得した後で、復旧セッションの進行中を確認する
    acquire_locks
    check_restore_session
    # 前回の実行の未完了を確認してから、今回の実行の開始を記録する（ロックの保持中）
    check_previous_run
    record_run_start

    # Blender・Unity が他で実行中なら開始しない（並列実行を避ける）。Unity CLI の認証ブローカーだけは許可する
    init_process_rules
    check_running_processes

    check_repository
    update_run_state

    # 検証用コピーのパス（削除はしない。固定パス以外が指定されていればここで停止する）
    check_test_project_path
    check_existing_test_copy
    local leftover
    for leftover in "${TEST_STAGING_PREFIX}"*; do
        [[ -e "${leftover}" ]] || continue
        warn "以前の実行で残った一時ディレクトリがあります（自動では削除しません。内容を確認して手動で削除してください）: ${leftover}"
    done
    check_blender_leftovers

    show_memory "開始時"
    add_row "${CURRENT_STEP}" "成功" 0 no-metrics
}

# ============================================================================
# 2. 検証用コピーの作成と Unity 起動確認・ライセンスエラー検知
# ============================================================================
check_repository() {
    local branch status
    branch="$(git -C "${REPO_DIR}" rev-parse --abbrev-ref HEAD)"
    [[ "${branch}" == "${GIT_BRANCH}" ]] || fail "${EXIT_GIT}" "リポジトリが ${GIT_BRANCH} ブランチではありません（現在: ${branch}）"

    status="$(git -C "${REPO_DIR}" status --porcelain)"
    if [[ -n "${status}" ]]; then
        printf '%s\n' "${status}" | sed 's/^/    /' | tee -a "${PIPELINE_LOG}"
        fail "${EXIT_GIT}" "リポジトリの作業ツリーがクリーンではありません（git status を確認してください）"
    fi

    if (( DO_PULL == 1 )); then
        log "git pull --ff-only ${GIT_REMOTE} ${GIT_BRANCH} を実行します"
        timeout "${FETCH_TIMEOUT_SEC}" git -C "${REPO_DIR}" pull --ff-only "${GIT_REMOTE}" "${GIT_BRANCH}" 8>&- 9>&- \
            || fail "${EXIT_GIT}" "git pull に失敗しました"
    fi

    if (( DO_FETCH == 1 )); then
        log "最新の ${GIT_REMOTE}/${GIT_BRANCH} を確認します（git fetch、最大 ${FETCH_TIMEOUT_SEC} 秒）"
        timeout "${FETCH_TIMEOUT_SEC}" git -C "${REPO_DIR}" fetch --quiet "${GIT_REMOTE}" "${GIT_BRANCH}" 8>&- 9>&- \
            || fail "${EXIT_GIT}" "git fetch に失敗しました（SSH の承認が必要な場合があります。確認を省略する場合は --skip-fetch）"
        local head remote
        head="$(git -C "${REPO_DIR}" rev-parse HEAD)"
        remote="$(git -C "${REPO_DIR}" rev-parse "${GIT_REMOTE}/${GIT_BRANCH}")"
        if [[ "${head}" != "${remote}" ]]; then
            fail "${EXIT_GIT}" "ローカルの ${GIT_BRANCH}（${head:0:7}）が ${GIT_REMOTE}/${GIT_BRANCH}（${remote:0:7}）と一致しません。git pull --ff-only するか --pull を指定してください"
        fi
        log "ローカルの ${GIT_BRANCH} は ${GIT_REMOTE}/${GIT_BRANCH} と一致しています"
    else
        warn "--skip-fetch のため、最新の ${GIT_BRANCH} であるかは確認していません"
        add_note "最新の ${GIT_BRANCH} であるかは確認していません（--skip-fetch）"
    fi

    GIT_SHA="$(git -C "${REPO_DIR}" rev-parse HEAD)"
    log "使用するコミット: ${GIT_SHA}（$(git -C "${REPO_DIR}" log -1 --format=%s)）"
}

# 検証用コピーのパスを確認する（削除を伴わない確認。事前確認と削除直前の両方で呼ぶ）
#   - 指定されたパスが固定パスと文字列として一致すること（相対パス・".."・別名は受け付けない）
#   - 固定パスに至る各ディレクトリにシンボリックリンクがないこと
#   - 固定パス自体がシンボリックリンクやファイルでないこと
check_test_project_path() {
    local requested="${TEST_PROJECT_REQUESTED}"
    # 末尾のスラッシュだけは許容する
    while [[ "${requested}" == */ && "${requested}" != "/" ]]; do requested="${requested%/}"; done
    if [[ "${requested}" != "${TEST_PROJECT_FIXED}" ]]; then
        fail "${EXIT_COPY}" "検証用コピーは ${TEST_PROJECT_FIXED} 固定です。指定されたパスは使用・削除しません: ${TEST_PROJECT_REQUESTED}"
    fi

    # 親ディレクトリ（TESTS_ROOT）を実体パスで確認する（途中にシンボリックリンクがあれば一致しない）
    local dir
    for dir in "${HATCH_ROOT}" "${HATCH_ROOT}/workspace" "${HATCH_ROOT}/workspace/tests" "${TESTS_ROOT}"; do
        if [[ -L "${dir}" ]]; then
            fail "${EXIT_COPY}" "検証用コピーのパスにシンボリックリンクが含まれます: ${dir}"
        fi
    done
    if [[ -e "${TESTS_ROOT}" ]]; then
        [[ -d "${TESTS_ROOT}" ]] || fail "${EXIT_COPY}" "${TESTS_ROOT} がディレクトリではありません"
        [[ "$(realpath -e "${TESTS_ROOT}")" == "${TESTS_ROOT}" ]] \
            || fail "${EXIT_COPY}" "${TESTS_ROOT} の実体パスが一致しません（シンボリックリンクを含む可能性があります）"
    fi

    if [[ -L "${TEST_PROJECT_FIXED}" ]]; then
        fail "${EXIT_COPY}" "検証用コピーのパスがシンボリックリンクです。削除しません: ${TEST_PROJECT_FIXED}"
    fi
    if [[ -e "${TEST_PROJECT_FIXED}" && ! -d "${TEST_PROJECT_FIXED}" ]]; then
        fail "${EXIT_COPY}" "検証用コピーのパスにディレクトリ以外のものがあります。削除しません: ${TEST_PROJECT_FIXED}"
    fi
    if [[ -d "${TEST_PROJECT_FIXED}" ]] && [[ "$(realpath -e "${TEST_PROJECT_FIXED}")" != "${TEST_PROJECT_FIXED}" ]]; then
        fail "${EXIT_COPY}" "検証用コピーの実体パスが一致しません。削除しません: ${TEST_PROJECT_FIXED}"
    fi
}

# 既存の検証用コピーが、削除してよい検証用の Unity プロジェクトかを確認する。
#   - 空のディレクトリ、または
#   - ProjectSettings/ProjectVersion.txt があり、Git リポジトリではなく、
#     パイプラインが作成した目印（TEST_COPY_MARKER）があるか、
#     本リポジトリの Unity プロジェクトのコピー（Assets/Editor/SampleHouseBuilder.cs がある）であること
#     （後者はパイプライン導入前に手動で作成した検証用コピーからの移行用）
check_existing_test_copy() {
    local dir="${TEST_PROJECT_FIXED}"
    [[ -d "${dir}" ]] || return 0
    if [[ -z "$(ls -A -- "${dir}")" ]]; then
        return 0
    fi
    [[ -f "${dir}/ProjectSettings/ProjectVersion.txt" && ! -L "${dir}/ProjectSettings" ]] \
        || fail "${EXIT_COPY}" "既存のディレクトリが Unity プロジェクトではないため削除しません: ${dir}"
    [[ ! -e "${dir}/.git" ]] \
        || fail "${EXIT_COPY}" "既存のディレクトリが Git リポジトリのため削除しません: ${dir}"
    if [[ -f "${dir}/${TEST_COPY_MARKER}" ]]; then
        log "既存の検証用コピー（パイプラインが作成したもの）: $(head -n 1 "${dir}/${TEST_COPY_MARKER}" 2>/dev/null || true)"
    elif [[ -f "${dir}/Assets/Editor/SampleHouseBuilder.cs" ]]; then
        log "既存の検証用コピーはパイプライン導入前に作成されたものです。作り直して移行します"
    else
        fail "${EXIT_COPY}" "既存のディレクトリが本リポジトリの検証用コピーと確認できないため削除しません: ${dir}"
    fi
}

# パイプラインが作成した一時ディレクトリ（TEST_STAGING_PREFIX で始まる名前）だけを削除する
remove_staging_dir() {
    local dir="$1"
    case "${dir}" in
        "${TEST_STAGING_PREFIX}"?*) ;;
        *) warn "一時ディレクトリのパスが想定外のため削除しません: ${dir}"; return 0 ;;
    esac
    [[ "${dir}" != *"/../"* && "${dir}" != *"/.." ]] || { warn "削除しません: ${dir}"; return 0; }
    if [[ -d "${dir}" && ! -L "${dir}" ]]; then
        rm -rf --one-file-system -- "${dir}" && log "作成途中の検証用コピーを削除しました: ${dir}"
    fi
}

step_copy() {
    CURRENT_STEP="2. 検証用コピーの作成"
    update_run_state
    section "${CURRENT_STEP}"

    check_test_project_path
    mkdir -p "${TESTS_ROOT}"
    check_test_project_path

    # 1) 一時ディレクトリに Git 管理対象のファイルだけを取り出す
    #    （Library・Temp などのキャッシュや生成資産は含まれない。失敗時は一時ディレクトリごと削除する）
    STAGING_DIR="$(mktemp -d "${TEST_STAGING_PREFIX}XXXXXX")" \
        || fail "${EXIT_COPY}" "一時ディレクトリを作成できません: ${TESTS_ROOT}"
    if ! git -C "${REPO_DIR}" archive --format=tar "${GIT_SHA}:unity" | tar -x -C "${STAGING_DIR}"; then
        remove_staging_dir "${STAGING_DIR}"; STAGING_DIR=""
        fail "${EXIT_COPY}" "git archive による検証用コピーの作成に失敗しました（既存の検証用コピーは変更していません）"
    fi
    if [[ ! -f "${STAGING_DIR}/ProjectSettings/ProjectVersion.txt" ]]; then
        remove_staging_dir "${STAGING_DIR}"; STAGING_DIR=""
        fail "${EXIT_COPY}" "取り出したファイルに ProjectSettings/ProjectVersion.txt がありません（既存の検証用コピーは変更していません）"
    fi
    printf 'cc-muse run_pipeline.sh test copy: commit %s, run %s\n' "${GIT_SHA}" "${RUN_ID}" >"${STAGING_DIR}/${TEST_COPY_MARKER}"
    chmod 755 "${STAGING_DIR}"

    # 2) 削除直前に、固定パスであることと検証用の Unity プロジェクトであることを再確認してから置き換える
    check_test_project_path
    check_existing_test_copy
    if [[ -d "${TEST_PROJECT_FIXED}" ]]; then
        log "既存の検証用コピーを削除します: ${TEST_PROJECT_FIXED}"
        rm -rf --one-file-system -- "${TEST_PROJECT_FIXED}" \
            || fail "${EXIT_COPY}" "既存の検証用コピーを削除できません: ${TEST_PROJECT_FIXED}"
    fi
    mv -T -- "${STAGING_DIR}" "${TEST_PROJECT_FIXED}" \
        || fail "${EXIT_COPY}" "検証用コピーを配置できません: ${TEST_PROJECT_FIXED}"
    STAGING_DIR=""
    log "検証用コピーを作成しました: ${TEST_PROJECT}（$(find "${TEST_PROJECT}" -type f | wc -l) ファイル、コミット ${GIT_SHA:0:7}）"
    add_row "${CURRENT_STEP}" "成功" 0 no-metrics

    # Unity 起動確認・ライセンスエラー検知:
    #   Unity を検証用コピーで起動して終了し、終了コード 198 またはログのライセンスエラーを検知したら停止する。
    #   Blender の処理より前に行い、ライセンス無効時に後続の処理を無駄に実行しないようにする。
    #   プロジェクトの初期化（Library の作成）も兼ねる。処理時間・メモリはサマリーに記録する。
    #   終了コード 0 でも、ライセンスが後続のステップまで有効であることは保証しない（各 Unity 実行でも検知する）。
    CURRENT_STEP="2b. Unity 起動確認・ライセンスエラー検知"
    update_run_state
    section "${CURRENT_STEP}"
    show_memory "Unity 起動前"
    run_unity startup_check
    if (( LAST_STATUS != 0 )); then
        add_row "${CURRENT_STEP}" "失敗" "${LAST_STATUS}"
        fail "${LAST_STATUS}" "Unity の起動確認に失敗しました。ログ: ${RUN_LOG_DIR}/unity_startup_check.log"
    fi
    add_row "${CURRENT_STEP}" "成功" 0
    add_note "Unity 起動確認（ライセンスエラー検知）による追加の Unity 起動: ${LAST_DURATION} 秒、ピークメモリ $(fmt_mib "${LAST_PEAK_KIB}")"
}

# ============================================================================
# 3. Blender
# ============================================================================
# ----------------------------------------------------------------------------
# Blender 成果物の一時生成・検証・公開（STEP 10-3c）
#   既存の成果物（BLENDER_OUTPUT_DIR の sample_house.blend・.fbx・.png）は、今回の生成回の 3 ファイルをすべて検証するまで変更しない。
#   1. 出力先と同じ親ディレクトリに、実行ごとの一時領域 .<出力先名>.staging.<実行 ID>（0700、目印ファイル付き）を作り、Blender はそこに出力する
#   2. 3 ファイルの存在・通常のファイルであること（シンボリックリンク・ディレクトリ等は不可）・サイズ・更新時刻（今回の開始以降）・
#      所有者・リンク数と、一時領域に想定外のものがないことを検証する
#   3. 3 ファイルと目印（実行 ID・各ファイルの SHA256）を fsync してから、出力先ディレクトリと一時領域を renameat2(RENAME_EXCHANGE) で
#      原子的に入れ替える（出力先は通常のディレクトリのまま。パスは変わらない）。入れ替わった以前の世代は
#      .<出力先名>.generations/<実行 ID または legacy-日時> に移して保持する（以前の世代は自動では削除しない。
#      保持数の上限の管理は STEP 10-3e で設計する）
#   4. Unity に渡す前に、出力先の目印の実行 ID と FBX の SHA256 が今回検証したものと一致することを確認する
#   失敗・タイムアウト・中断時は、目印の実行 ID が今回のものである一時領域だけを削除する（入れ替え後に以前の世代が入った一時領域は削除しない）
# ----------------------------------------------------------------------------
readonly -a BLENDER_OUTPUT_FILES=(sample_house.blend sample_house.fbx sample_house.png)
readonly BLENDER_MARKER=".cc-muse-blender-generation"
BLENDER_OUT_PARENT=""; BLENDER_OUT_NAME=""; BLENDER_STAGING_PREFIX=""; BLENDER_GENERATIONS_DIR=""
BLENDER_STAGING=""        # 今回作成した一時領域（公開前の失敗・中断時だけ削除する）
BLENDER_FBX_SHA256=""     # 今回検証・公開した FBX の SHA256（Unity に渡す前に照合する）

# 公開処理（python3 標準ライブラリのみ。引数: 一時領域 出力先 以前の世代の置き場 実行 ID [テスト用のルート 失敗点 停止点]）
#   以前の世代は自動では削除しない（すべて保持する。保持数の上限の管理は STEP 10-3e で設計する）
#   公開の確定点は renameat2 の成功（出力先の入れ替え、または出力先がない場合の移動）。確定の直後に published を出力する
#   終了コード: 0 = 公開した
#               2 = 検証に失敗（確定前。出力先は変更していない）
#               3 = 公開に失敗（確定前。出力先は変更していない。RENAME_EXCHANGE・RENAME_NOREPLACE が使えない場合を含む）
#               5 = 確定後の処理（fsync・公開後の確認など）に失敗（出力先は今回の世代に更新済み。以前の世代は previous / previous_left の場所）
#   出力（キー<TAB>値）: published（exchange / new。確定の記録）、previous（以前の世代の移動先）、previous_left、fbx_sha256、warning、error
BLENDER_PUBLISH_PY='
import ctypes, errno, hashlib, os, re, signal, stat, sys, time

# 公開の途中で SIGINT・SIGTERM により中断されないようにする（処理は短時間で終わる。SIGKILL は防げない）
signal.signal(signal.SIGINT, signal.SIG_IGN)
signal.signal(signal.SIGTERM, signal.SIG_IGN)

staging, final, gens, run_id = sys.argv[1:5]
test_root, test_fault, test_pause = (sys.argv[5:8] + ["", "", ""])[:3]
FILES = ["sample_house.blend", "sample_house.fbx", "sample_house.png"]
MARKER = ".cc-muse-blender-generation"
RUN_ID_RE = re.compile(r"^[0-9]{8}_[0-9]{6}_[0-9]+$")
AT_FDCWD, RENAME_NOREPLACE, RENAME_EXCHANGE = -100, 1, 2
UNSUPPORTED = {errno.EINVAL, errno.ENOSYS, errno.EOPNOTSUPP, getattr(errno, "ENOTSUP", errno.EOPNOTSUPP)}
EUID = os.geteuid()
libc = ctypes.CDLL(None, use_errno=True)

def out(key, value):
    print(f"{key}\t{value}", flush=True)

def fail(code, msg):
    out("error", msg)
    sys.exit(code)

def fault(name):
    # テスト用の失敗点（カンマ区切りで複数指定できる）
    return bool(test_root) and name in test_fault.split(",")

def pause(name):
    if test_root and test_pause == name:
        p = os.path.join(test_root, "pause." + name)
        open(p, "w").close()
        while os.path.exists(p):
            time.sleep(0.1)

def renameat2(src, dst, flags):
    # 代替の実装は使わない（存在を確認してから rename する方法は、確認と rename の間に作られたものを置き換え得るため）
    fn = getattr(libc, "renameat2", None)
    if fn is None:
        raise OSError(errno.ENOSYS, "renameat2 is not available")
    if fn(AT_FDCWD, os.fsencode(src), AT_FDCWD, os.fsencode(dst), flags) != 0:
        e = ctypes.get_errno()
        raise OSError(e, os.strerror(e), src)

def fsync_path(path, directory=False):
    fd = os.open(path, os.O_RDONLY | (os.O_DIRECTORY if directory else 0) | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)

def real_dir(path):
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return None
    return st if stat.S_ISDIR(st.st_mode) else False

def read_marker(d):
    p = os.path.join(d, MARKER)
    try:
        st = os.lstat(p)
        if not stat.S_ISREG(st.st_mode) or st.st_size > 65536:
            return None
        kv = {}
        with open(p, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                k, _, v = line.rstrip("\n").partition("\t")
                kv[k] = v
        return kv
    except OSError:
        return None

def sha256_file(p):
    fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW)
    h = hashlib.sha256()
    with os.fdopen(fd, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

def previous_name(d):
    pm = read_marker(d)
    base = pm.get("run_id") if pm and RUN_ID_RE.match(pm.get("run_id", "")) else "legacy-" + time.strftime("%Y%m%d_%H%M%S")
    name, n = base, 1
    while os.path.lexists(os.path.join(gens, name)):
        n += 1
        name = f"{base}.{n}"
    return os.path.join(gens, name)

# ======== 確定前（ここでの失敗では出力先を変更していない。終了コード 2・3） ========
try:
    # ---- 1. 一時領域の再検証（通常のディレクトリ・目印・3 ファイルのみ・通常のファイル） ----
    st = real_dir(staging)
    if not st or st.st_uid != EUID:
        fail(2, f"一時領域が通常のディレクトリではないか、所有者が異なります: {staging}")
    m = read_marker(staging)
    if not m or m.get("run_id") != run_id:
        fail(2, f"一時領域の目印が今回の実行のものではありません: {staging}")
    unexpected = [e for e in sorted(os.listdir(staging)) if e not in FILES and e != MARKER]
    if unexpected:
        fail(2, "一時領域に想定外のものがあります: " + ", ".join(unexpected))
    hashes = {}
    for name in FILES:
        p = os.path.join(staging, name)
        try:
            fst = os.lstat(p)
        except FileNotFoundError:
            fail(2, f"{name} がありません")
        if not stat.S_ISREG(fst.st_mode) or fst.st_size == 0 or fst.st_nlink != 1 or fst.st_uid != EUID:
            fail(2, f"{name} が通常のファイルでないか、空・ハードリンク・所有者が異なります")
        hashes[name] = sha256_file(p)
        fsync_path(p)
    if fault("blender_publish_verify"):
        fail(2, "テスト用の失敗点（blender_publish_verify）")

    # 目印を、実行 ID と各ファイルの SHA256 を含む内容に置き換える（一時ファイルに書いてから rename）
    tmp = os.path.join(staging, MARKER + ".tmp")
    created_at = time.strftime("%Y-%m-%dT%H:%M:%S%z")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(f"format_version\t1\nrun_id\t{run_id}\ncreated_at\t{created_at}\n")
        for name in FILES:
            f.write(f"sha256.{name}\t{hashes[name]}\n")
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, 0o644)
    os.rename(tmp, os.path.join(staging, MARKER))

    # ---- 2. 出力先・以前の世代の置き場の確認（同じファイルシステム・通常のディレクトリ） ----
    parent = os.path.dirname(final)
    if os.stat(parent).st_dev != st.st_dev:
        fail(3, "一時領域が出力先と同じファイルシステムにありません")
    fst = real_dir(final)
    if fst is False:
        fail(3, f"出力先が通常のディレクトリではありません（シンボリックリンクなど）: {final}")
    if fst and fst.st_dev != st.st_dev:
        fail(3, f"出力先が別のファイルシステム（マウントポイント）です: {final}")
    gst = real_dir(gens)
    if gst is False:
        fail(3, f"以前の世代の置き場が通常のディレクトリではありません: {gens}")
    if gst is None:
        os.mkdir(gens, 0o755)
        fsync_path(parent, True)
    elif gst.st_dev != st.st_dev:
        fail(3, f"以前の世代の置き場が別のファイルシステムです: {gens}")

    # 公開するディレクトリの権限・グループを、既存の出力先に合わせる（ない場合は umask に従う）
    if fst:
        os.chmod(staging, stat.S_IMODE(fst.st_mode))
        if fst.st_gid != st.st_gid:
            try:
                os.chown(staging, -1, fst.st_gid)
            except OSError as e:
                out("warning", f"出力先のグループを引き継げませんでした: {e}")
    else:
        um = os.umask(0); os.umask(um)
        os.chmod(staging, 0o777 & ~um)
    fsync_path(staging, True)
    dest = previous_name(final) if fst else ""

    if fault("blender_publish_before"):
        fail(3, "テスト用の失敗点（blender_publish_before）")
    pause("blender_before_rename")

    # ---- 3. 公開（確定点）: 1 回の renameat2。対応していない場合は公開せずに失敗する ----
    if fst:
        method, flags, what = "exchange", RENAME_EXCHANGE, "RENAME_EXCHANGE"
    else:
        method, flags, what = "new", RENAME_NOREPLACE, "RENAME_NOREPLACE"
    try:
        if fault("blender_no_" + method):
            raise OSError(errno.EINVAL, f"テスト用の失敗点（blender_no_{method}）")
        renameat2(staging, final, flags)
    except OSError as e:
        if e.errno in UNSUPPORTED:
            fail(3, f"renameat2({what}) が使えないため公開しません（既存の成果物は維持します。ファイルシステム・カーネルの対応を確認してください）: {e}")
        fail(3, f"出力先に公開できません（renameat2({what})）: {e}")
except SystemExit:
    raise
except Exception as e:
    fail(3, f"公開前の処理で予期しないエラーが発生しました: {e!r}")

# ======== 確定後（ここからの失敗は、出力先は今回の世代に更新済み。終了コード 5） ========
out("published", method)
try:
    if fault("blender_after_commit"):
        raise OSError(errno.EIO, "テスト用の失敗点（blender_after_commit）")
    fsync_path(parent, True)
    pause("blender_after_exchange")
    if method == "exchange":
        # 一時領域のパスには以前の世代が入っている。以前の世代の置き場へ移して保持する（移せなければ一時領域のパスに残す）
        try:
            if fault("blender_previous_move"):
                raise OSError(errno.EIO, "テスト用の失敗点（blender_previous_move）")
            renameat2(staging, dest, RENAME_NOREPLACE)
            fsync_path(gens, True)
            fsync_path(parent, True)
            out("previous", dest)
        except OSError as e:
            out("previous_left", staging)
            out("warning", f"以前の世代を {gens} に移せませんでした（{staging} に残しています。自動では削除しません）: {e}")

    # ---- 4. 公開後の確認（出力先が今回の世代であること） ----
    pm = read_marker(final)
    if not pm or pm.get("run_id") != run_id:
        fail(5, "公開後の出力先の目印が今回の実行のものではありません")
    for name in FILES:
        p = os.path.join(final, name)
        fst2 = os.lstat(p)
        if fault("blender_post_verify") or not stat.S_ISREG(fst2.st_mode) or sha256_file(p) != hashes[name]:
            fail(5, f"公開後の {name} が検証したものと一致しません")
    out("fbx_sha256", hashes["sample_house.fbx"])
except SystemExit:
    raise
except Exception as e:
    fail(5, f"公開後の処理で失敗しました: {e!r}")

# 以前の世代は自動では削除しない（すべて保持する。保持数の上限の管理は STEP 10-3e で設計する）
sys.exit(0)
'

# 目印ファイルの実行 ID（通常のファイルの場合だけ）。読めなければ 1
blender_marker_run_id() {
    local f="$1/${BLENDER_MARKER}" key val
    [[ -f "${f}" && ! -L "${f}" ]] || return 1
    while IFS=$'\t' read -r key val; do
        if [[ "${key}" == run_id ]]; then printf '%s' "${val}"; return 0; fi
    done <"${f}"
    return 1
}

# 出力先のパスの確認（事前確認。ロックの取得前で、何も変更しない）
check_blender_output_path() {
    local p="${BLENDER_OUTPUT_DIR}"
    while [[ "${p}" == */ && "${p}" != / ]]; do p="${p%/}"; done
    if [[ "${p}" != /* || "${p}" == / || "${p}" == *//* || "${p}" == */./* || "${p}" == */../* || "${p}" == */. || "${p}" == */.. ]]; then
        fail "${EXIT_PRECHECK}" "Blender の出力先のパスが不正です（. や .. を含まない絶対パスを指定してください）: ${BLENDER_OUTPUT_DIR}"
    fi
    BLENDER_OUTPUT_DIR="${p}"
    BLENDER_OUT_PARENT="$(dirname -- "${p}")"; BLENDER_OUT_NAME="$(basename -- "${p}")"
    BLENDER_STAGING_PREFIX="${BLENDER_OUT_PARENT}/.${BLENDER_OUT_NAME}.staging."
    BLENDER_GENERATIONS_DIR="${BLENDER_OUT_PARENT}/.${BLENDER_OUT_NAME}.generations"
    if [[ -L "${p}" ]]; then
        fail "${EXIT_PRECHECK}" "Blender の出力先がシンボリックリンクです（成果物の保護のため使用しません。通常のディレクトリにしてください）: ${p}"
    fi
    if [[ -e "${p}" && ! -d "${p}" ]]; then
        fail "${EXIT_PRECHECK}" "Blender の出力先がディレクトリではありません: ${p}"
    fi
    if [[ -L "${BLENDER_GENERATIONS_DIR}" ]] || { [[ -e "${BLENDER_GENERATIONS_DIR}" ]] && [[ ! -d "${BLENDER_GENERATIONS_DIR}" ]]; }; then
        fail "${EXIT_PRECHECK}" "Blender の以前の世代の置き場が通常のディレクトリではありません（シンボリックリンクなど）: ${BLENDER_GENERATIONS_DIR}"
    fi
    if [[ -e "${BLENDER_OUT_PARENT}" && ! -d "${BLENDER_OUT_PARENT}" ]]; then
        fail "${EXIT_PRECHECK}" "Blender の出力先の親がディレクトリではありません: ${BLENDER_OUT_PARENT}"
    fi
    log "Blender 出力先: ${p}（一時領域 ${BLENDER_STAGING_PREFIX}<実行 ID>、以前の世代 ${BLENDER_GENERATIONS_DIR}）"
}

# 以前の実行で残った一時領域・公開中の成果物がない状態の確認（ロックの取得後。何も変更しない）
check_blender_leftovers() {
    local leftover
    for leftover in "${BLENDER_STAGING_PREFIX}"*; do
        [[ -e "${leftover}" || -L "${leftover}" ]] || continue
        warn "以前の実行で残った Blender の一時領域があります（自動では削除しません。強制終了で残った新しい成果物か、入れ替え後の以前の世代の可能性があります。内容を確認して手動で削除してください）: ${leftover}"
        add_note "以前の実行で残った Blender の一時領域があります（自動では削除しません）: ${leftover}"
    done
    if [[ ! -e "${BLENDER_OUTPUT_DIR}" ]] && compgen -G "${BLENDER_GENERATIONS_DIR}/*" >/dev/null; then
        warn "公開中の Blender の成果物がありません（以前の世代は ${BLENDER_GENERATIONS_DIR} にあります）。今回の生成が成功すれば公開します"
    fi
}

# 今回の一時領域を削除する（パスが今回のもので、通常のディレクトリで、目印の実行 ID が今回のものである場合だけ）。
# 入れ替え後に以前の世代が入った一時領域（目印が別の実行 ID・目印なし）は削除しない
remove_blender_staging() {
    local dir="$1" id
    [[ -n "${dir}" && "${dir}" == "${BLENDER_STAGING_PREFIX}${RUN_ID}" ]] || { warn "Blender の一時領域のパスが想定外のため削除しません: ${dir}"; return 0; }
    [[ -e "${dir}" || -L "${dir}" ]] || return 0
    if [[ -L "${dir}" || ! -d "${dir}" ]]; then warn "Blender の一時領域が通常のディレクトリではないため削除しません: ${dir}"; return 0; fi
    id="$(blender_marker_run_id "${dir}")" || id=""
    if [[ "${id}" != "${RUN_ID}" ]]; then
        warn "Blender の一時領域の目印が今回の実行のものではないため削除しません（以前の世代の可能性があります）: ${dir}"
        add_note "Blender の一時領域を残しました（目印が今回の実行のものではありません）: ${dir}"
        return 0
    fi
    rm -rf --one-file-system -- "${dir}" && log "Blender の一時領域を削除しました（既存の成果物は変更していません）: ${dir}"
}

# 一時領域を作る（出力先と同じ親ディレクトリ。0700。目印に実行 ID を書く）
prepare_blender_staging() {
    local dir="${BLENDER_STAGING_PREFIX}${RUN_ID}" dev_staging dev_parent
    if ! mkdir -p -- "${BLENDER_OUT_PARENT}" 2>/dev/null; then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_BLENDER}"
        fail "${EXIT_BLENDER}" "Blender の出力先の親ディレクトリを作成できません: ${BLENDER_OUT_PARENT}"
    fi
    if test_fault blender_staging_create || ! ( umask 077; mkdir -- "${dir}" ) 2>/dev/null; then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_BLENDER}"
        fail "${EXIT_BLENDER}" "Blender の一時領域を作成できません（既存の成果物は変更していません）: ${dir}"
    fi
    if ! ( umask 077; printf 'format_version\t1\nrun_id\t%s\n' "${RUN_ID}" >"${dir}/${BLENDER_MARKER}" ) 2>/dev/null; then
        rmdir -- "${dir}" 2>/dev/null || true
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_BLENDER}"
        fail "${EXIT_BLENDER}" "Blender の一時領域に目印を書けません（既存の成果物は変更していません）: ${dir}"
    fi
    BLENDER_STAGING="${dir}"
    dev_staging="$(stat -c %d -- "${dir}")"; dev_parent="$(stat -c %d -- "${BLENDER_OUT_PARENT}")"
    if [[ "${dev_staging}" != "${dev_parent}" ]] || { [[ -d "${BLENDER_OUTPUT_DIR}" ]] && [[ "$(stat -c %d -- "${BLENDER_OUTPUT_DIR}")" != "${dev_staging}" ]]; }; then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_BLENDER}"
        fail "${EXIT_BLENDER}" "Blender の一時領域が出力先と同じファイルシステムにありません（出力先がマウントポイントの可能性）: ${BLENDER_OUTPUT_DIR}"
    fi
    log "Blender の一時領域: ${dir}"
}

# 検証の失敗（既存の成果物は変更していない）
blender_verify_fail() {
    local code="$1"; shift
    add_row "${CURRENT_STEP}" "失敗" "${code}"
    fail "${code}" "$*（既存の成果物は変更していません: ${BLENDER_OUTPUT_DIR}）"
}

# 一時領域の 3 ファイルを検証する（FBX の問題は 64、それ以外は 63）
#   $1: Blender の開始時刻（epoch 秒）
verify_blender_staging() {
    local start="$1" name f code size mtime links uid extra
    if [[ -L "${BLENDER_STAGING}" || ! -d "${BLENDER_STAGING}" ]] || [[ "$(blender_marker_run_id "${BLENDER_STAGING}" || true)" != "${RUN_ID}" ]]; then
        blender_verify_fail "${EXIT_BLENDER}" "Blender の一時領域が想定と異なります（置き換えられた可能性）: ${BLENDER_STAGING}"
    fi
    log "生成されたファイルの検証:"
    for name in "${BLENDER_OUTPUT_FILES[@]}"; do
        f="${BLENDER_STAGING}/${name}"
        code="${EXIT_BLENDER}"; [[ "${name}" == "${FBX_NAME}" ]] && code="${EXIT_FBX}"
        if test_fault "blender_verify:${name}"; then blender_verify_fail "${code}" "テスト用の失敗点（${name} の検証）"; fi
        if [[ -L "${f}" ]]; then blender_verify_fail "${code}" "${name} がシンボリックリンクです（成果物として受け付けません）"; fi
        if [[ ! -e "${f}" ]]; then blender_verify_fail "${code}" "${name} が生成されていません"; fi
        if [[ ! -f "${f}" ]]; then blender_verify_fail "${code}" "${name} が通常のファイルではありません"; fi
        read -r size mtime links uid < <(stat -c '%s %Y %h %u' -- "${f}" 2>/dev/null || echo "x x x x") || true
        [[ "${size}" =~ ^[0-9]+$ && "${mtime}" =~ ^[0-9]+$ && "${links}" =~ ^[0-9]+$ && "${uid}" =~ ^[0-9]+$ ]] \
            || blender_verify_fail "${code}" "${name} の属性を読み取れません"
        (( size > 0 )) || blender_verify_fail "${code}" "${name} のサイズが 0 バイトです"
        (( mtime >= start )) || blender_verify_fail "${code}" "${name} が今回の生成で作成されていません（更新時刻が開始前）"
        (( links == 1 )) || blender_verify_fail "${code}" "${name} がハードリンクされています（成果物として受け付けません）"
        [[ "${uid}" == "${EUID}" ]] || blender_verify_fail "${code}" "${name} の所有者が実行ユーザーではありません"
        log "  ${name}: ${size} bytes"
    done
    extra="$(find "${BLENDER_STAGING}" -mindepth 1 -maxdepth 1 ! -name "${BLENDER_MARKER}" \
        ! -name sample_house.blend ! -name sample_house.fbx ! -name sample_house.png -printf '%f ' 2>/dev/null || true)"
    if [[ -n "${extra}" ]]; then blender_verify_fail "${EXIT_BLENDER}" "Blender の一時領域に想定外のものがあります: ${extra% }"; fi
}

# 検証した 3 ファイルを 1 つの世代として公開する（失敗した場合、出力先は変更していないか、以前の世代に戻している）
publish_blender_generation() {
    local log_file="${RUN_LOG_DIR}/blender_publish.log" rc=0 method previous left warning error final_id committed=0
    local -a args=("${BLENDER_STAGING}" "${BLENDER_OUTPUT_DIR}" "${BLENDER_GENERATIONS_DIR}" "${RUN_ID}")
    [[ -z "${TEST_ROOT}" ]] || args+=("${TEST_ROOT}" "${CC_MUSE_PIPELINE_TEST_FAIL_AT:-}" "${CC_MUSE_PIPELINE_TEST_PAUSE_AT:-}")
    ( umask 077; : >>"${log_file}" ) 2>/dev/null || true
    python3 -I -c "${BLENDER_PUBLISH_PY}" "${args[@]}" >"${log_file}" 2>&1 </dev/null 8>&- 9>&- || rc=$?
    sed 's/^/    /' "${log_file}" | tee -a "${PIPELINE_LOG}" || true
    method="$(awk -F'\t' '$1 == "published" {print $2}' "${log_file}" 2>/dev/null | tail -n 1)"
    previous="$(awk -F'\t' '$1 == "previous" {print $2}' "${log_file}" 2>/dev/null | tail -n 1)"
    left="$(awk -F'\t' '$1 == "previous_left" {print $2}' "${log_file}" 2>/dev/null | tail -n 1)"
    error="$(awk -F'\t' '$1 == "error" {print $2}' "${log_file}" 2>/dev/null | tail -n 1)"
    # 公開が確定したか: 確定の記録（published）があるか、出力先の目印が今回の実行のものになっている
    # （確定の直後に公開処理が強制終了された場合も、出力先の状態で判定する）。確定後は、一時領域のパスを削除の対象にしない
    final_id="$(blender_marker_run_id "${BLENDER_OUTPUT_DIR}")" || final_id=""
    if [[ -n "${method}" || "${final_id}" == "${RUN_ID}" ]]; then committed=1; BLENDER_STAGING=""; fi
    if (( rc != 0 )); then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_BLENDER}"
        if (( committed == 1 )); then
            add_note "Blender: 成果物の公開は確定済みです（出力先は今回の世代に更新済み）が、後続の処理に失敗しました。以前の世代: ${previous:-${left:-不明}}"
            fail "${EXIT_BLENDER}" "Blender の成果物の公開は確定済み（出力先 ${BLENDER_OUTPUT_DIR} は今回の世代に更新済み）ですが、後続の処理に失敗しました（${error:-終了コード ${rc}}）。以前の世代: ${previous:-${left:-不明}}（自動では削除しません。ログ: ${log_file}）"
        fi
        case "${rc}" in
            2|3) fail "${EXIT_BLENDER}" "Blender の成果物を公開できませんでした（${error:-詳細はログ}）。既存の成果物は変更していません: ${BLENDER_OUTPUT_DIR}（ログ: ${log_file}）" ;;
            *) fail "${EXIT_BLENDER}" "Blender の成果物の公開処理が、公開の確定前に異常終了しました（終了コード ${rc}。出力先の目印は今回の実行のものではありません）。既存の成果物は変更していません: ${BLENDER_OUTPUT_DIR}（ログ: ${log_file}）" ;;
        esac
    fi
    BLENDER_FBX_SHA256="$(awk -F'\t' '$1 == "fbx_sha256" {print $2}' "${log_file}" 2>/dev/null | tail -n 1)"
    if (( committed == 0 )) || [[ ! "${BLENDER_FBX_SHA256}" =~ ^[0-9a-f]{64}$ ]]; then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_FBX}"
        fail "${EXIT_FBX}" "公開した FBX の SHA256 を取得できません。出力先 ${BLENDER_OUTPUT_DIR} を確認してください（ログ: ${log_file}）"
    fi
    log "Blender の成果物を公開しました（方式: ${method}）: ${BLENDER_OUTPUT_DIR}"
    if [[ -n "${previous}" ]]; then
        log "以前の成果物を保持しました: ${previous}"
        add_note "Blender: 以前の成果物を ${previous} に保持しました"
    fi
    if [[ -n "${left}" ]]; then
        warn "以前の成果物を以前の世代の置き場に移せず、一時領域のパスに残しました（自動では削除しません）: ${left}"
        add_note "Blender: 以前の成果物が一時領域のパスに残っています（自動では削除しません）: ${left}"
    fi
    while IFS= read -r warning; do
        [[ -n "${warning}" ]] && warn "${warning}"
    done < <(awk -F'\t' '$1 == "warning" {print $2}' "${log_file}" 2>/dev/null)
}

# Unity に渡す FBX が、今回の生成回で検証・公開したものであることを確認する（目印の実行 ID と SHA256）
verify_published_fbx() {
    local f="${BLENDER_OUTPUT_DIR}/${FBX_NAME}" id sha
    id="$(blender_marker_run_id "${BLENDER_OUTPUT_DIR}")" || id=""
    if [[ -L "${BLENDER_OUTPUT_DIR}" || ! -d "${BLENDER_OUTPUT_DIR}" || "${id}" != "${RUN_ID}" || -z "${BLENDER_FBX_SHA256}" ]]; then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_FBX}"
        fail "${EXIT_FBX}" "Blender の出力先が今回の生成回のものではありません（目印の実行 ID: ${id:-なし}）: ${BLENDER_OUTPUT_DIR}"
    fi
    if [[ -L "${f}" || ! -f "${f}" ]]; then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_FBX}"
        fail "${EXIT_FBX}" "FBX が通常のファイルではありません（シンボリックリンクなど）: ${f}"
    fi
    sha="$(sha256sum <"${f}" | awk '{print $1}')"
    if [[ "${sha}" != "${BLENDER_FBX_SHA256}" ]]; then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_FBX}"
        fail "${EXIT_FBX}" "FBX が今回検証・公開したものと一致しません（SHA256 ${sha}、期待 ${BLENDER_FBX_SHA256}）: ${f}"
    fi
    log "Unity に渡す FBX: ${f}（今回の生成回で検証・公開したもの。SHA256 ${sha}）"
}

step_blender() {
    CURRENT_STEP="3. Blender（FBX 生成）"
    update_run_state
    section "${CURRENT_STEP}"
    show_memory "Blender 実行前"

    # 既存の成果物は変更せず、実行ごとの一時領域に生成する（STEP 10-3c）
    prepare_blender_staging
    local start
    start="$(date +%s)"
    log "scripts/run_blender_sample.sh を実行します（一時領域: ${BLENDER_STAGING}、公開先: ${BLENDER_OUTPUT_DIR}、タイムアウト ${TIMEOUT_BLENDER_SEC} 秒）"
    run_monitored --timeout "${TIMEOUT_BLENDER_SEC}" "${RUN_LOG_DIR}/blender.stdout.log" \
        "${REPO_DIR}/scripts/run_blender_sample.sh" \
        --output-dir "${BLENDER_STAGING}" \
        --log-dir "${RUN_LOG_DIR}/blender" \
        --blender "${BLENDER_BIN}"
    check_timeout   # 一時領域は終了時の後片付け（cleanup_temporaries）で削除する。既存の成果物は変更しない

    if (( LAST_STATUS != 0 )); then
        tail -n 20 "${RUN_LOG_DIR}/blender.stdout.log" | sed 's/^/    /' | tee -a "${PIPELINE_LOG}" || true
        add_row "${CURRENT_STEP}" "失敗" "${LAST_STATUS}"
        fail "${EXIT_BLENDER}" "Blender の処理が失敗しました（run_blender_sample.sh の終了コード ${LAST_STATUS}。既存の成果物は変更していません）。ログ: ${RUN_LOG_DIR}/blender.stdout.log"
    fi

    # 3 ファイルの検証（存在・通常のファイル・サイズ・今回の生成で作成されたこと）。すべて成功するまで既存の成果物は変更しない
    verify_blender_staging "${start}"
    # 3 ファイルを 1 つの世代として原子的に公開する
    publish_blender_generation
    test_hook after_blender_publish
    log "FBX: ${BLENDER_OUTPUT_DIR}/${FBX_NAME}（SHA256 ${BLENDER_FBX_SHA256}）"
    add_row "${CURRENT_STEP}" "成功" 0
}

# ============================================================================
# 4. Unity シーン生成
# ============================================================================
step_scene() {
    CURRENT_STEP="4. Unity（シーン生成）"
    update_run_state
    section "${CURRENT_STEP}"
    show_memory "Unity 実行前"

    # Unity に渡す FBX が、今回の生成回で検証・公開したものであることを確認する（STEP 10-3c）
    verify_published_fbx
    run_unity scene \
        -executeMethod SampleHouseBuilder.Run \
        -sampleHouseFbx "${BLENDER_OUTPUT_DIR}/${FBX_NAME}"
    show_unity_log_lines "${RUN_LOG_DIR}/unity_scene.log" "[SampleHouseBuilder]"

    if (( LAST_STATUS != 0 )); then
        add_row "${CURRENT_STEP}" "失敗" "${LAST_STATUS}"
        fail "${LAST_STATUS}" "SampleHouseBuilder.Run が失敗しました。ログ: ${RUN_LOG_DIR}/unity_scene.log"
    fi
    add_row "${CURRENT_STEP}" "成功" 0
}

# ============================================================================
# 5. Unity WebGL ビルド
# ============================================================================
step_webgl() {
    CURRENT_STEP="5. Unity（WebGL ビルド）"
    update_run_state
    section "${CURRENT_STEP}"
    show_memory "WebGL ビルド前"
    WEBGL_STEP_START="$(date +%s)"

    # 既存の正常な成果物は WebGLBuilder が保護する（一時ディレクトリにビルドし、成功時のみ入れ替える）
    run_unity webgl \
        -buildTarget WebGL \
        -executeMethod WebGLBuilder.Run \
        -webglOutput "${WEBGL_OUTPUT_DIR}"
    show_unity_log_lines "${RUN_LOG_DIR}/unity_webgl.log" "[WebGLBuilder]"

    if (( LAST_STATUS != 0 )); then
        add_row "${CURRENT_STEP}" "失敗" "${LAST_STATUS}"
        fail "${LAST_STATUS}" "WebGLBuilder.Run が失敗しました。ログ: ${RUN_LOG_DIR}/unity_webgl.log"
    fi
    add_row "${CURRENT_STEP}" "成功" 0
}

# ============================================================================
# 6. WebGL 成果物の検証
# ============================================================================
step_verify_webgl() {
    CURRENT_STEP="6. WebGL 成果物の検証"
    update_run_state
    section "${CURRENT_STEP}"

    local name file path problems=0
    name="$(basename "${WEBGL_OUTPUT_DIR}")"
    for file in index.html "Build/${name}.loader.js" "Build/${name}.framework.js" "Build/${name}.data" "Build/${name}.wasm"; do
        path="${WEBGL_OUTPUT_DIR}/${file}"
        if [[ ! -s "${path}" ]]; then
            err "  ${file}: 存在しないか空です"
            problems=$((problems + 1))
        else
            log "  ${file}: $(stat -c %s "${path}") bytes"
        fi
    done

    if [[ -f "${WEBGL_OUTPUT_DIR}/index.html" ]]; then
        if (( $(stat -c %Y "${WEBGL_OUTPUT_DIR}/index.html") < WEBGL_STEP_START )); then
            err "  index.html が今回のビルドで更新されていません"
            problems=$((problems + 1))
        fi
        if ! grep -qF "${name}.loader.js" "${WEBGL_OUTPUT_DIR}/index.html"; then
            err "  index.html が Build/${name}.loader.js を参照していません"
            problems=$((problems + 1))
        fi
    fi

    # 圧縮 Disabled でビルドしているため、圧縮済みファイルがあれば設定が反映されていない
    if find "${WEBGL_OUTPUT_DIR}/Build" -type f \( -name '*.gz' -o -name '*.br' -o -name '*.unityweb' \) 2>/dev/null | grep -q .; then
        err "  圧縮済みファイル（.gz / .br / .unityweb）があります。圧縮 Disabled の設定が反映されていない可能性があります"
        problems=$((problems + 1))
    fi

    if (( problems > 0 )); then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_WEBGL_VERIFY}" no-metrics
        fail "${EXIT_WEBGL_VERIFY}" "WebGL 成果物の検証に失敗しました（${problems} 件）: ${WEBGL_OUTPUT_DIR}"
    fi
    log "WebGL 成果物: ${WEBGL_OUTPUT_DIR}（合計 $(du -sb "${WEBGL_OUTPUT_DIR}" | awk '{print $1}') bytes）"
    add_row "${CURRENT_STEP}" "成功" 0 no-metrics
}

# 中断・失敗時に、WebGLBuilder の一時ディレクトリ・退避ディレクトリが残っていないかを確認する（削除はしない）
check_webgl_leftovers() {
    local parent name
    parent="$(dirname "${WEBGL_OUTPUT_DIR}")"; name="$(basename "${WEBGL_OUTPUT_DIR}")"
    if [[ -d "${parent}/.${name}.previous" ]]; then
        if [[ -d "${WEBGL_OUTPUT_DIR}" ]]; then
            add_note "WebGL の退避ディレクトリが残っています（次回の WebGLBuilder 実行時に削除されます）: ${parent}/.${name}.previous"
        else
            add_note "WebGL の成果物が ${parent}/.${name}.previous に退避されたままです（次回の WebGLBuilder 実行時に出力先へ戻されます）"
        fi
    fi
    if [[ -d "${parent}/.${name}.staging" ]]; then
        add_note "WebGL の一時ディレクトリが残っています（次回の WebGLBuilder 実行時に削除されます）: ${parent}/.${name}.staging"
    fi
}

# ============================================================================
# 7. ZIP
# ============================================================================
# ZIP の作成・検証（python3 標準ライブラリの zipfile を使う。STEP 10-3e-1）
#   引数: 成果物ディレクトリ 一時 ZIP（実行ごとの名前） [テスト用のルート 失敗点]
#   一時 ZIP を新規作成（O_EXCL・O_NOFOLLOW）して書き込み、正常に close した後に開き直して fsync し、
#   読み直して検証（CRC・index.html）・SHA256 を計算する。出力先（公開中の ZIP）には触れない（公開は ZIP_PUBLISH_PY）。
#   このステップだけをタイムアウトの監視下で実行する（タイムアウト・中断は必ず公開の確定前）
#   出力: 従来の「zip: …」の行と、キー<TAB>値の tmp_dev・tmp_ino・size・sha256
ZIP_PY='
import fnmatch, hashlib, os, stat, sys, zipfile

src, tmp = sys.argv[1], sys.argv[2]
test_root, test_fault = (sys.argv[3:5] + ["", ""])[:2]

def fault(name):
    return bool(test_root) and name in test_fault.split(",")

def out(key, value):
    print(f"{key}\t{value}", flush=True)

root_name = os.path.basename(os.path.normpath(src))
excluded_patterns = ["*.ulf", "*.alf", "*.log", ".env", ".env.*", "*.pem", "*.key",
                     "id_rsa*", "id_ed25519*", "credentials*", "secrets*"]
added, skipped = 0, []
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o666)
if fault("zip_no_identity"):
    # テスト用: 識別情報を出力せずに失敗する（後片付けは同一性を確認できないため削除しない）
    sys.exit("zip: テスト用の失敗点（zip_no_identity）")
cst = os.fstat(fd)
ino = cst.st_ino
out("tmp_dev", cst.st_dev)
out("tmp_ino", ino)
if fault("zip_replace_tmp"):
    # テスト用: 識別情報を出力した後に、一時 ZIP を別のファイルに置き換えて失敗する
    os.close(fd)
    os.link(tmp, os.path.join(test_root, "zip_tmp_original"))   # inode の再利用を避けるため、元のファイルをテスト用のルートに残す
    os.unlink(tmp)
    with open(tmp, "w") as f2:
        f2.write("other")
    sys.exit("zip: テスト用の失敗点（zip_replace_tmp）")
if fault("zip_chown_tmp"):
    os.fchown(fd, 12345, -1)
    sys.exit("zip: テスト用の失敗点（zip_chown_tmp）")
with os.fdopen(fd, "wb") as f:
    with zipfile.ZipFile(f, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for dirpath, dirnames, filenames in os.walk(src):
            dirnames.sort()
            for name in sorted(filenames):
                full = os.path.join(dirpath, name)
                rel = os.path.relpath(full, src)
                if os.path.islink(full) or any(fnmatch.fnmatch(name.lower(), p) for p in excluded_patterns):
                    skipped.append(rel)
                    continue
                zf.write(full, os.path.join(root_name, rel))
                added += 1
print(f"zip: added {added} files, skipped {len(skipped)}: {skipped}")

# 正常に close した後に、同じファイル（inode を照合）を開き直して fsync する
rfd = os.open(tmp, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
with os.fdopen(rfd, "rb") as f:
    st = os.fstat(f.fileno())
    if not stat.S_ISREG(st.st_mode) or st.st_ino != ino or st.st_dev != cst.st_dev:
        sys.exit("zip: 一時 ZIP が作成したものと異なります（置き換えられた可能性）")
    if fault("zip_fsync"):
        sys.exit("zip: テスト用の失敗点（zip_fsync）")
    os.fsync(f.fileno())
    print("zip: fsync OK")
    h = hashlib.sha256()
    for chunk in iter(lambda: f.read(1 << 20), b""):
        h.update(chunk)
    f.seek(0)
    with zipfile.ZipFile(f) as zf:
        bad = zf.testzip()
        if bad is not None:
            sys.exit(f"zip: CRC error in {bad}")
        if f"{root_name}/index.html" not in zf.namelist():
            sys.exit(f"zip: {root_name}/index.html not found")
    if fault("zip_verify"):
        sys.exit("zip: テスト用の失敗点（zip_verify）")
    out("size", st.st_size)
    out("sha256", h.hexdigest())
print("zip: integrity OK")
'

# ZIP の公開（python3 標準ライブラリのみ。タイムアウトの監視の外で、SIGINT・SIGTERM を無視して短時間で終える）
#   引数: 一時 ZIP 出力先 実行 ID 一時 ZIP の dev 一時 ZIP の inode 一時 ZIP の SHA256 [テスト用のルート 失敗点 停止点]
#   方針: 公開・バックアップの過程で、同一性（dev・inode・通常のファイル・所有者）を確認していないファイルを上書き・削除しない。
#     - 上書きを伴う rename は使わない。置き換えは renameat2(RENAME_EXCHANGE)（両方のファイルが残る）、新規は link・RENAME_NOREPLACE（既にあれば失敗）
#     - バックアップのハードリンクは、開いて fsync したファイル記述子から作る（/proc/self/fd 経由。パスの差し替えの影響を受けない）
#     - 名前を削除するのは、直前に同一性を確認した今回の一時的な名前だけ（データが別の名前で残る場合、または破棄するバックアップと確認した場合）
#   1. 一時 ZIP の再確認（通常のファイル・dev・inode・リンク数 1・所有者・SHA256）
#   2. 既存の ZIP がある場合のバックアップ（1 世代）: 既存の ZIP を開いて fsync し、そのファイル記述子から .<名前>.previous.tmp.<実行 ID> を作る。
#      .<名前>.previous と入れ替え（ない場合は RENAME_NOREPLACE）、親ディレクトリを fsync する。入れ替えで出てきた古いバックアップは、
#      最初に確認したもの（dev・inode）の場合だけ削除し、異なれば削除せずに残す。いずれかに失敗した場合は、新しい ZIP を公開せずに停止する
#   3. 公開（確定点）: 既存の ZIP がある場合は renameat2(RENAME_EXCHANGE) で一時 ZIP と入れ替え、ない場合は link（既にあれば失敗する）
#   4. 確定後: 一時 ZIP のパスに出てきたもの（入れ替えの場合）がバックアップしたもの（dev・inode）なら名前を削除する（データはバックアップに残る）。
#      異なる場合（公開の直前に出力先が置き換えられていた）は削除せずに残して 5。親ディレクトリの fsync、公開した ZIP の dev・inode・SHA256 の照合
#   終了コード: 0 = 公開した / 2 = 一時 ZIP の再確認に失敗（確定前） / 3 = バックアップ・公開に失敗（確定前。既存の ZIP は変更していない）
#               5 = 確定後の処理に失敗・異常を検出（出力先は今回の ZIP に更新済み）
#   出力（キー<TAB>値）: previous（バックアップ先）、previous_none、published（exchange / new。確定の記録）、sha256、warning、error
ZIP_PUBLISH_PY='
import ctypes, errno, hashlib, os, signal, stat, sys, time

signal.signal(signal.SIGINT, signal.SIG_IGN)
signal.signal(signal.SIGTERM, signal.SIG_IGN)

tmp, final, run_id, exp_dev, exp_ino, exp_sha = sys.argv[1:7]
test_root, test_fault, test_pause = (sys.argv[7:10] + ["", "", ""])[:3]
EUID = os.geteuid()
parent = os.path.dirname(final)
prev = os.path.join(parent, "." + os.path.basename(final) + ".previous")
prev_tmp = prev + ".tmp." + run_id
AT_FDCWD, RENAME_NOREPLACE, RENAME_EXCHANGE, AT_SYMLINK_FOLLOW = -100, 1, 2, 0x400
UNSUPPORTED = {errno.EINVAL, errno.ENOSYS, errno.EOPNOTSUPP, getattr(errno, "ENOTSUP", errno.EOPNOTSUPP)}
libc = ctypes.CDLL(None, use_errno=True)

def out(key, value):
    print(f"{key}\t{value}", flush=True)

def fail(code, msg):
    out("error", msg)
    sys.exit(code)

def fault(name):
    return bool(test_root) and name in test_fault.split(",")

def pause(name):
    if test_root and test_pause == name:
        p = os.path.join(test_root, "pause." + name)
        open(p, "w").close()
        while os.path.exists(p):
            time.sleep(0.1)

def renameat2(src, dst, flags):
    fn = getattr(libc, "renameat2", None)
    if fn is None:
        raise OSError(errno.ENOSYS, "renameat2 is not available")
    if fn(AT_FDCWD, os.fsencode(src), AT_FDCWD, os.fsencode(dst), flags) != 0:
        e = ctypes.get_errno()
        raise OSError(e, os.strerror(e), src)

def linkat_fd(fd, dst):
    # 開いているファイル記述子のファイルにハードリンクを作る（linkat(AT_FDCWD, "/proc/self/fd/N", AT_FDCWD, dst, AT_SYMLINK_FOLLOW)）。
    # パスを辿り直さないため、開いた後にパスが置き換えられても、開いたファイル自身へのリンクになる。dst が既にあれば失敗する
    fn = getattr(libc, "linkat", None)
    if fn is None:
        raise OSError(errno.ENOSYS, "linkat is not available")
    if fn(AT_FDCWD, os.fsencode(f"/proc/self/fd/{fd}"), AT_FDCWD, os.fsencode(dst), AT_SYMLINK_FOLLOW) != 0:
        e = ctypes.get_errno()
        raise OSError(e, os.strerror(e), dst)

def lstat_or_none(p):
    try:
        return os.lstat(p)
    except FileNotFoundError:
        return None

def same(st, ref):
    # 同じファイル: 通常のファイルで、dev・inode・所有者が一致する
    return st is not None and stat.S_ISREG(st.st_mode) and st.st_dev == ref.st_dev and st.st_ino == ref.st_ino and st.st_uid == ref.st_uid

def sha256_fd(fd):
    os.lseek(fd, 0, os.SEEK_SET)
    h = hashlib.sha256()
    while True:
        b = os.read(fd, 1 << 20)
        if not b:
            break
        h.update(b)
    return h.hexdigest()

def open_checked(p, ref):
    # パスを開き、開いたものが ref と同じファイルであることを確認する（ファイル記述子を返す）
    fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    if not same(os.fstat(fd), ref):
        os.close(fd)
        raise OSError(errno.ESTALE, "開いたファイルが確認したものと異なります（置き換えられた可能性）", p)
    return fd

def fsync_dir(p):
    fd = os.open(p, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)

def unlink_if_same(p, ref, min_links):
    # 直前に同一性（dev・inode・所有者・通常のファイル）とリンク数を確認した場合だけ、名前を削除する
    st = lstat_or_none(p)
    if not same(st, ref) or st.st_nlink < min_links:
        return False
    os.unlink(p)
    return True

# ======== 確定前（ここでの失敗では、公開中の ZIP を変更していない。終了コード 2・3） ========
try:
    # ---- 1. 一時 ZIP の再確認 ----
    if not exp_dev.isdigit() or not exp_ino.isdigit() or len(exp_sha) != 64:
        fail(2, "一時 ZIP の識別情報が不正です")
    tst = lstat_or_none(tmp)
    if tst is None or not stat.S_ISREG(tst.st_mode) or tst.st_dev != int(exp_dev) or tst.st_ino != int(exp_ino) \
            or tst.st_nlink != 1 or tst.st_uid != EUID:
        fail(2, f"一時 ZIP が作成・検証したものと異なります（通常のファイル・dev・inode・リンク数・所有者）: {tmp}")
    tfd = open_checked(tmp, tst)
    try:
        if fault("zip_publish_verify") or sha256_fd(tfd) != exp_sha:
            fail(2, f"一時 ZIP の SHA256 が検証したものと一致しません: {tmp}")
    finally:
        os.close(tfd)

    # ---- 2. 既存の ZIP のバックアップ（1 世代） ----
    fst = lstat_or_none(final)
    if fst is not None and not stat.S_ISREG(fst.st_mode):
        fail(3, f"ZIP の出力先が通常のファイルではありません（シンボリックリンクなど）: {final}")
    pst = lstat_or_none(prev)
    if pst is not None and not stat.S_ISREG(pst.st_mode):
        fail(3, f"ZIP のバックアップ先が通常のファイルではありません（シンボリックリンクなど）: {prev}")
    if fst is not None and (fst.st_dev != tst.st_dev or fst.st_uid != EUID):
        fail(3, f"ZIP の出力先が一時 ZIP と別のファイルシステムか、所有者が実行ユーザーではありません: {final}")
    if fst is not None:
        if os.path.lexists(prev_tmp):
            fail(3, f"ZIP のバックアップの一時ファイルが既にあります: {prev_tmp}")
        old_prev_left = ""
        try:
            # 既存の ZIP を開き（同一性を確認）、そのファイル記述子で fsync し、同じファイル記述子からハードリンクを作る
            ofd = open_checked(final, fst)
            try:
                if fault("zip_backup_fsync"):
                    raise OSError(errno.EIO, "テスト用の失敗点（zip_backup_fsync）")
                os.fsync(ofd)
                pause("zip_backup_after_open")
                if fault("zip_backup_link"):
                    raise OSError(errno.EPERM, "テスト用の失敗点（zip_backup_link）")
                linkat_fd(ofd, prev_tmp)
            finally:
                os.close(ofd)
            if not same(lstat_or_none(prev_tmp), fst):
                raise OSError(errno.ESTALE, "バックアップの一時ファイルが既存の ZIP と一致しません")
            pause("zip_backup_before_rename")
            if fault("zip_backup_rename"):
                raise OSError(errno.EIO, "テスト用の失敗点（zip_backup_rename）")
            if pst is not None:
                # 既存のバックアップと入れ替える（上書きしない）。入れ替えで一時的な名前に出てきたものを確認する
                renameat2(prev_tmp, prev, RENAME_EXCHANGE)
                if unlink_if_same(prev_tmp, pst, 1):
                    pass
                else:
                    old_prev_left = prev_tmp
            else:
                renameat2(prev_tmp, prev, RENAME_NOREPLACE)
            if fault("zip_backup_dirsync"):
                raise OSError(errno.EIO, "テスト用の失敗点（zip_backup_dirsync）")
            fsync_dir(parent)
            if not same(lstat_or_none(prev), fst):
                raise OSError(errno.ESTALE, "バックアップ先が既存の ZIP と一致しません（置き換えられた可能性）")
        except OSError as e:
            # バックアップの一時ファイルは、既存の ZIP と同じファイルで、データが出力先にも残る（リンク数 2 以上）場合だけ片付ける
            try:
                unlink_if_same(prev_tmp, fst, 2)
            except OSError:
                pass
            if e.errno in UNSUPPORTED:
                fail(3, f"renameat2 が使えないため、既存の ZIP をバックアップできません。新しい ZIP を公開しません（既存の ZIP は変更していません）: {e}")
            fail(3, f"既存の ZIP をバックアップ・永続化できないため、新しい ZIP を公開しません（既存の ZIP は変更していません）: {e}")
        if old_prev_left:
            out("warning", f"以前のバックアップが確認したものと異なるため削除せずに残しました（置き換えられた可能性）: {old_prev_left}")
        out("previous", prev)
    else:
        out("previous_none", final)

    if fault("zip_publish_before"):
        fail(3, "テスト用の失敗点（zip_publish_before）")
    pause("zip_before_commit")

    # ---- 3. 公開（確定点）。上書きはしない ----
    try:
        if fault("zip_commit"):
            raise OSError(errno.EIO, "テスト用の失敗点（zip_commit）")
        if fst is not None:
            method = "exchange"
            if fault("zip_no_exchange"):
                raise OSError(errno.EINVAL, "テスト用の失敗点（zip_no_exchange）")
            renameat2(tmp, final, RENAME_EXCHANGE)
        else:
            method = "new"
            os.link(tmp, final, follow_symlinks=False)
    except OSError as e:
        if e.errno in UNSUPPORTED:
            fail(3, f"renameat2(RENAME_EXCHANGE) が使えないため公開しません（既存の ZIP は変更していません）: {e}")
        if e.errno == errno.EEXIST:
            fail(3, f"公開の直前に ZIP の出力先が作られたため公開しません（上書きしません）: {final}")
        fail(3, f"ZIP を公開できません（既存の ZIP は変更していません）: {e}")
except SystemExit:
    raise
except Exception as e:
    fail(3, f"ZIP の公開前の処理で予期しないエラーが発生しました: {e!r}")

# ======== 確定後（ここからの失敗は、出力先は今回の ZIP に更新済み。終了コード 5） ========
out("published", method)
try:
    pause("zip_after_commit")
    anomaly = ""
    if method == "exchange":
        # 一時 ZIP のパスには、入れ替えの直前に出力先にあったものがある。バックアップしたもの（データはバックアップにも残る）なら名前を削除する
        if not unlink_if_same(tmp, fst, 2):
            anomaly = f"公開の直前に出力先が確認したものから置き換えられていました。置き換えていたものを削除せずに残しました: {tmp}"
    else:
        if not unlink_if_same(tmp, tst, 2):
            anomaly = f"一時 ZIP の名前が想定と異なるため削除せずに残しました: {tmp}"
    if fault("zip_after_commit"):
        raise OSError(errno.EIO, "テスト用の失敗点（zip_after_commit）")
    fsync_dir(parent)
    st = lstat_or_none(final)
    if fault("zip_post_verify") or not same(st, tst):
        fail(5, "公開後の ZIP が検証したものと一致しません")
    vfd = open_checked(final, tst)
    try:
        if sha256_fd(vfd) != exp_sha:
            fail(5, "公開後の ZIP の SHA256 が検証したものと一致しません")
    finally:
        os.close(vfd)
    if anomaly:
        fail(5, anomaly)
    out("sha256", exp_sha)
except SystemExit:
    raise
except Exception as e:
    fail(5, f"ZIP の公開後の処理で失敗しました: {e!r}")
sys.exit(0)
'

ZIP_TMP_DEV=""            # 一時 ZIP の dev・inode（作成時に記録。後片付け・公開の確定の判定で同一性の確認に使う）
ZIP_TMP_INO=""
ZIP_PREV_TMP=""           # バックアップの一時ファイル（削除はしない。残っていれば報告する）
ZIP_PUBLISH_LOG=""        # ZIP の公開の出力（中断時の状態の判定に使う）
ZIP_COMMIT_STATE=""       # none / committed（公開の確定の有無。終了時の報告に使う）

# 一時 ZIP の識別情報（dev・inode）を作成のログから読む（まだ読んでいない場合。中断時の後片付けでも使う）
zip_read_tmp_identity() {
    local f="${RUN_LOG_DIR}/zip.stdout.log" dev ino
    [[ -n "${ZIP_TMP_INO:-}" ]] && return 0
    [[ -f "${f}" ]] || return 0
    dev="$(awk -F'\t' '$1 == "tmp_dev" {print $2}' "${f}" 2>/dev/null | tail -n 1)"
    ino="$(awk -F'\t' '$1 == "tmp_ino" {print $2}' "${f}" 2>/dev/null | tail -n 1)"
    if [[ "${dev}" =~ ^[0-9]+$ && "${ino}" =~ ^[0-9]+$ ]]; then ZIP_TMP_DEV="${dev}"; ZIP_TMP_INO="${ino}"; fi
    return 0
}

# ZIP の公開が確定したか（確定の記録 published があるか、出力先の inode が一時 ZIP のもの）
zip_committed() {
    local ino
    [[ -n "${ZIP_PUBLISH_LOG}" && -f "${ZIP_PUBLISH_LOG}" ]] && awk -F'\t' '$1 == "published" { f = 1 } END { exit !f }' "${ZIP_PUBLISH_LOG}" && return 0
    zip_read_tmp_identity
    [[ -n "${ZIP_TMP_INO}" && -f "${ZIP_PATH}" && ! -L "${ZIP_PATH}" ]] || return 1
    ino="$(stat -c '%d %i' -- "${ZIP_PATH}" 2>/dev/null)" || return 1
    [[ "${ino}" == "${ZIP_TMP_DEV} ${ZIP_TMP_INO}" ]]
}

# 中断・失敗時の ZIP の状態を記録する（on_exit から。公開の処理の途中で終了した場合）
note_zip_state() {
    [[ -n "${ZIP_PUBLISH_LOG:-}" && "${ZIP_COMMIT_STATE:-}" == "" ]] || return 0
    if zip_committed; then
        ZIP_COMMIT_STATE=committed
        ZIP_SHA256="$(awk -F'\t' '$1 == "sha256" {print $2}' "${RUN_LOG_DIR}/zip.stdout.log" 2>/dev/null | tail -n 1)"
        [[ "${ZIP_SHA256}" =~ ^[0-9a-f]{64}$ ]] || ZIP_SHA256=""
        add_note "ZIP: 公開は確定済みです（出力先は今回の ZIP に更新済み）: ${ZIP_PATH}"
    else
        ZIP_COMMIT_STATE=none
        add_note "ZIP: 公開の確定前に終了しました（既存の ZIP は変更していません）: ${ZIP_PATH}"
    fi
}

# 以前の実行で残った一時 ZIP・バックアップの一時ファイルの報告（削除はしない）
check_zip_leftovers() {
    local dir="$1" base="$2" f
    for f in "${dir}/.${base}.tmp" "${dir}/.${base}.tmp."* "${dir}/.${base}.previous.tmp."*; do
        [[ -e "${f}" || -L "${f}" ]] || continue
        warn "以前の実行で残った ZIP の一時ファイルがあります（自動では削除しません。内容を確認して手動で削除してください）: ${f}"
        add_note "以前の実行で残った ZIP の一時ファイルがあります（自動では削除しません）: ${f}"
    done
}

step_zip() {
    CURRENT_STEP="7. ZIP 作成"
    update_run_state
    section "${CURRENT_STEP}"

    local zip_dir base zip_tmp prev rc=0 method previous error sha size
    local -a test_args=()
    zip_dir="$(dirname "${ZIP_PATH}")"; base="$(basename "${ZIP_PATH}")"
    zip_tmp="${zip_dir}/.${base}.tmp.${RUN_ID}"
    prev="${zip_dir}/.${base}.previous"
    [[ -z "${TEST_ROOT}" ]] || test_args=("${TEST_ROOT}" "${CC_MUSE_PIPELINE_TEST_FAIL_AT:-}")
    mkdir -p "${zip_dir}"
    # 公開先・バックアップ先は通常のファイル（またはない）であること（ZIP の作成前に確認する）
    if [[ -L "${ZIP_PATH}" ]] || { [[ -e "${ZIP_PATH}" ]] && [[ ! -f "${ZIP_PATH}" ]]; }; then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_ZIP}"
        fail "${EXIT_ZIP}" "ZIP の出力先が通常のファイルではありません（シンボリックリンクなど。既存のものは変更していません）: ${ZIP_PATH}"
    fi
    if [[ -L "${prev}" ]] || { [[ -e "${prev}" ]] && [[ ! -f "${prev}" ]]; }; then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_ZIP}"
        fail "${EXIT_ZIP}" "ZIP のバックアップ先が通常のファイルではありません（シンボリックリンクなど。既存のものは変更していません）: ${prev}"
    fi
    check_zip_leftovers "${zip_dir}" "${base}"

    # 1. 実行ごとの一時 ZIP に作成・fsync・検証する（タイムアウトの監視下。公開中の ZIP には触れない）。
    # 成果物フォルダごと格納する（展開すると <フォルダ名>/index.html になる）。
    # シンボリックリンク、ライセンス・認証情報・ログに該当するファイルは含めない。
    # 中断時に停止できるよう、Blender・Unity と同じく独立したプロセスグループで実行する。
    ZIP_TMP="${zip_tmp}"
    ZIP_PREV_TMP="${prev}.tmp.${RUN_ID}"
    log "ZIP を作成します（一時 ZIP: ${zip_tmp}、タイムアウト ${TIMEOUT_ZIP_SEC} 秒）"
    run_monitored --timeout "${TIMEOUT_ZIP_SEC}" "${RUN_LOG_DIR}/zip.stdout.log" python3 -I -c "${ZIP_PY}" "${WEBGL_OUTPUT_DIR}" "${zip_tmp}" "${test_args[@]+"${test_args[@]}"}"
    sed 's/^/    /' "${RUN_LOG_DIR}/zip.stdout.log" | tee -a "${PIPELINE_LOG}" || true
    zip_read_tmp_identity
    if (( LAST_TIMED_OUT == 1 )); then
        add_note "ZIP: タイムアウトは公開の確定前です（既存の ZIP・バックアップは変更していません）: ${ZIP_PATH}"
    fi
    check_timeout   # 一時 ZIP は終了時の後片付け（cleanup_temporaries）で削除する。既存の ZIP は変更しない
    if (( LAST_STATUS != 0 )); then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_ZIP}"
        add_note "ZIP: 作成または検証に失敗しました（公開の確定前。既存の ZIP・バックアップは変更していません）"
        fail "${EXIT_ZIP}" "ZIP の作成または検証に失敗しました（公開の確定前。既存の ZIP は変更していません。詳細: ${RUN_LOG_DIR}/zip.stdout.log）"
    fi
    sha="$(awk -F'\t' '$1 == "sha256" {print $2}' "${RUN_LOG_DIR}/zip.stdout.log" 2>/dev/null | tail -n 1)"
    size="$(awk -F'\t' '$1 == "size" {print $2}' "${RUN_LOG_DIR}/zip.stdout.log" 2>/dev/null | tail -n 1)"
    if [[ ! "${sha}" =~ ^[0-9a-f]{64}$ || ! "${size}" =~ ^[0-9]+$ || -z "${ZIP_TMP_INO}" ]]; then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_ZIP}"
        fail "${EXIT_ZIP}" "一時 ZIP の検証結果（inode・サイズ・SHA256）を取得できません（公開の確定前。既存の ZIP は変更していません）"
    fi

    # 2. バックアップ・公開（短時間。SIGINT・SIGTERM を無視する。タイムアウトの監視の外）
    ZIP_PUBLISH_LOG="${RUN_LOG_DIR}/zip_publish.log"
    local -a pargs=("${zip_tmp}" "${ZIP_PATH}" "${RUN_ID}" "${ZIP_TMP_DEV}" "${ZIP_TMP_INO}" "${sha}")
    [[ -z "${TEST_ROOT}" ]] || pargs+=("${TEST_ROOT}" "${CC_MUSE_PIPELINE_TEST_FAIL_AT:-}" "${CC_MUSE_PIPELINE_TEST_PAUSE_AT:-}")
    ( umask 077; : >>"${ZIP_PUBLISH_LOG}" ) 2>/dev/null || true
    python3 -I -c "${ZIP_PUBLISH_PY}" "${pargs[@]}" >"${ZIP_PUBLISH_LOG}" 2>&1 </dev/null 8>&- 9>&- || rc=$?
    sed 's/^/    /' "${ZIP_PUBLISH_LOG}" | tee -a "${PIPELINE_LOG}" || true
    method="$(awk -F'\t' '$1 == "published" {print $2}' "${ZIP_PUBLISH_LOG}" 2>/dev/null | tail -n 1)"
    previous="$(awk -F'\t' '$1 == "previous" {print $2}' "${ZIP_PUBLISH_LOG}" 2>/dev/null | tail -n 1)"
    error="$(awk -F'\t' '$1 == "error" {print $2}' "${ZIP_PUBLISH_LOG}" 2>/dev/null | tail -n 1)"
    if zip_committed; then
        ZIP_COMMIT_STATE=committed
        ZIP_SHA256="${sha}"   # 出力先は今回の ZIP（履歴の zip_sha256 は、確定した場合に記録する）
    else
        ZIP_COMMIT_STATE=none
    fi
    if (( rc != 0 )); then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_ZIP}"
        if [[ "${ZIP_COMMIT_STATE}" == committed ]]; then
            add_note "ZIP: 公開は確定済みです（出力先は今回の ZIP に更新済み。SHA256 ${sha}）が、後続の処理に失敗しました。バックアップ: ${previous:-なし}"
            fail "${EXIT_ZIP}" "ZIP の公開は確定済み（出力先 ${ZIP_PATH} は今回の ZIP に更新済み）ですが、後続の処理（fsync・公開後の照合など）に失敗、または異常を検出しました（${error:-終了コード ${rc}}。ログ: ${ZIP_PUBLISH_LOG}）"
        fi
        add_note "ZIP: 公開の確定前に失敗しました（既存の ZIP は変更していません）${previous:+。バックアップ ${previous} は更新済み}"
        fail "${EXIT_ZIP}" "ZIP を公開できませんでした（${error:-終了コード ${rc}}）。公開の確定前のため、既存の ZIP は変更していません: ${ZIP_PATH}（ログ: ${ZIP_PUBLISH_LOG}）"
    fi
    if [[ "${ZIP_COMMIT_STATE}" != committed ]]; then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_ZIP}"
        fail "${EXIT_ZIP}" "ZIP の公開の確定を確認できません（ログ: ${ZIP_PUBLISH_LOG}）"
    fi

    log "ZIP を公開しました（方式: ${method}）: ${ZIP_PATH}"
    while IFS= read -r error; do
        [[ -n "${error}" ]] && { warn "${error}"; add_note "ZIP: ${error}"; }
    done < <(awk -F'\t' '$1 == "warning" {print $2}' "${ZIP_PUBLISH_LOG}" 2>/dev/null)
    log "  サイズ : ${size} bytes"
    log "  SHA256 : ${sha}（一時 ZIP で検証し、公開後に照合したもの）"
    if [[ -n "${previous}" ]]; then
        log "  以前の ZIP のバックアップ: ${previous}"
        add_note "ZIP: 以前の ZIP を ${previous} に保持しました（1 世代）"
    fi
    add_note "ZIP: ${ZIP_PATH}（${size} bytes、SHA256 ${sha}）"
    add_row "${CURRENT_STEP}" "成功" 0
}

# ============================================================================
# Unity が生成・変更した設定ファイルの確認（失敗扱いにはしない）
# ============================================================================
report_settings_diff() {
    local out="${RUN_LOG_DIR}/unity_settings_diff.txt" f changed=0 added
    {
        echo "# 検証用コピーで Unity が変更したファイル（コミット ${GIT_SHA}）"
        while IFS= read -r f; do
            if ! git -C "${REPO_DIR}" show "${GIT_SHA}:unity/${f}" | cmp -s - "${TEST_PROJECT}/${f}"; then
                echo "changed: ${f}"
                changed=$((changed + 1))
            fi
        done < <(git -C "${REPO_DIR}" ls-tree -r --name-only "${GIT_SHA}:unity" | grep -E '^(ProjectSettings|Packages)/')
        echo "# リポジトリにないファイル（キャッシュ類と生成資産を除く）"
        diff <(git -C "${REPO_DIR}" ls-tree -r --name-only "${GIT_SHA}:unity" | sort) \
             <(cd "${TEST_PROJECT}" && find . -type f \
                 -not -path './Library/*' -not -path './Temp/*' -not -path './Logs/*' \
                 -not -path './UserSettings/*' -not -path './obj/*' \
                 -not -path "./${TEST_COPY_MARKER}" \
                 -not -path './Assets/Models/*.fbx' -not -path './Assets/Models/*.fbx.meta' \
                 -not -path './Assets/Scenes/SampleHouse.unity' -not -path './Assets/Scenes/SampleHouse.unity.meta' \
                 | sed 's#^\./##' | sort) | grep '^>' | sed 's/^> /added: /' || true
    } >"${out}" 2>&1 || true
    added="$(grep -c '^added:' "${out}" 2>/dev/null || true)"
    changed="$(grep -c '^changed:' "${out}" 2>/dev/null || true)"
    add_note "Unity による設定ファイルの差分: 変更 ${changed:-0} 件、追加 ${added:-0} 件（${out}）"
}

# ============================================================================
# メイン
# ============================================================================
main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --pull) DO_PULL=1; shift ;;
            --skip-fetch) DO_FETCH=0; shift ;;
            -h|--help) usage; FINISHED=1; exit 0 ;;
            *) printf '不明な引数: %s\n' "$1" >&2; usage >&2; FINISHED=1; exit "${EXIT_ARGS}" ;;
        esac
    done

    setup_run_log_dir
    log "パイプラインを開始します（実行 ID ${RUN_ID}、ログ ${RUN_LOG_DIR}）"
    [[ -z "${PARENT_LOG_WARNING}" ]] || warn "${PARENT_LOG_WARNING}"

    step_precheck
    step_copy
    step_blender
    step_scene
    step_webgl
    step_verify_webgl
    step_zip
    report_settings_diff

    CURRENT_STEP="8. 結果サマリー"
    FINISHED=1
    print_summary 0
    log "パイプラインが正常に完了しました"
}

main "$@"
