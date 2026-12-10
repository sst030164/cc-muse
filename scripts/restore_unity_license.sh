#!/usr/bin/env bash
# shellcheck disable=SC2317  # trap から呼ばれる関数を到達不能と誤検知するため
# Unity ライセンス復旧セッションの準備・状態確認・後片付け（監視プロセス・専用 D-Bus・一時キーリングの管理）。
#
# 使い方:
#   scripts/restore_unity_license.sh prepare   復旧セッションを準備する（パッケージ確認、隔離ディレクトリ、
#                                              監視プロセス、専用 D-Bus・キーリングの起動、隔離の検証）
#   scripts/restore_unity_license.sh status    復旧セッションの状態を表示する（読み取りのみ。何も変更しない）
#   scripts/restore_unity_license.sh cleanup   監視プロセスに停止を依頼し、復旧セッションで起動したプロセスだけを
#                                              停止して、隔離ディレクトリを削除する（再実行可能）
#   scripts/restore_unity_license.sh -h | --help
#
# login・login-wait・activate・verify・run は未実装（後続の STEP で実装する）。指定した場合は終了コード 2 で停止する。
# このスクリプトは Unity CLI を起動しない。Unity ライセンスの有効化・返却を行わない。
#
# 安全上の制約:
#   - HOME・既存の D-Bus・既存のキーリング・Unity の設定とライセンスファイルを変更しない
#   - キーリングのパスワードは監視プロセスのメモリ上でだけ生成・保持し、標準入力で渡す（引数・環境変数・ログ・状態ファイルに書かない）
#   - シグナルは pidfd でだけ送り、送る前に識別情報（PID・starttime・uid・exe・boot_id）を再確認する。SIGKILL は送らない
#   - 開始前から存在したプロセス・他のセッションのプロセス・プラットフォーム側の apt・dpkg にはシグナルを送らない
#   - 隔離が成立しなければ停止する（既存のキーリング・セッションバスへのフォールバックはしない）
#
# 終了コード（設計書 11.2）:
#   0        成功（prepare: prepared。status: 表示できた。cleanup: 後片付けの完了、または対象なし）
#   2        引数が不正、または未実装のサブコマンド
#   80       前提・順序の不正（root でない、ロック、パイプライン実行中、Blender・Unity が実行中、状態ファイルの不整合、
#            監視プロセスの識別不一致、復旧セッションが進行中・cleanup_pending）
#   81       パッケージ導入の失敗・タイムアウト（理由: apt_lock_timeout・apt_lock_contention・apt_failed・apt_timeout・
#            dpkg_interrupted・packages_missing_after_install）
#   82       D-Bus・キーリング・監視プロセスの起動失敗（dbus-daemon・python3 がない、subreaper・pidfd が使えない場合を含む）
#   83       隔離の検証の失敗（I1〜I8）
#   88       後片付けの未完了（識別できない・SIGTERM で終了しないプロセス、削除できないディレクトリ）。状態は cleanup_pending
#   130/143  SIGINT / SIGTERM による中断

set -Eeuo pipefail
umask 077

SCRIPT_PATH="$(realpath -e -- "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname -- "${SCRIPT_PATH}")"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=scripts/lib/process_check.sh
source "${SCRIPT_DIR}/lib/process_check.sh"

# ============================================================================
# 定数
# ============================================================================
readonly LOG_PREFIX="restore_unity_license"
readonly UNITY_VERSION="6000.3.10f1"
readonly BLENDER_VERSION="4.5.17"
readonly PACKAGES=(gnome-keyring libsecret-1-0 libsecret-tools)
readonly REQUIRED_TOOLS=(dbus-daemon dbus-send gnome-keyring-daemon secret-tool)
readonly SUP_PY="${SCRIPT_DIR}/lib/license_supervisor.py"

readonly EXIT_OK=0
readonly EXIT_ARGS=2
readonly EXIT_PREREQ=80
readonly EXIT_APT=81
readonly EXIT_START=82
readonly EXIT_ISOLATION=83
readonly EXIT_CLEANUP=88

# 時間（秒。設計書 10.4）
APT_POLL_SEC=30
APT_WAIT_MAX_SEC=1800
APT_TIMEOUT_SEC=900
APT_CONTENTION_RETRIES=2
SELF_TIMEOUT_SEC=10
READY_TIMEOUT_SEC=40
TERM_WAIT_SEC=15
STOP_RESPONSE_SEC=60
HEARTBEAT_STALE_SEC=30
MAX_LIFETIME_SEC=10800
KILL_GRACE_SEC=15   # common.sh の変数（このスクリプトでは SIGKILL を使う処理を呼ばない）

# ============================================================================
# テスト用のルート（テストでのみ使う）
#   CC_MUSE_RESTORE_TEST_ROOT に、目印ファイル .cc-muse-restore-test-root を置いたディレクトリを指定すると、
#   /home/hatch・/proc（プロセス一覧・ロック・boot_id）・/var・/tmp・/usr/bin の参照先をその配下に置き換え、
#   待ち時間を短縮できる。実環境では指定しない。
# ============================================================================
TEST_ROOT=""
SUP_TEST_ARGS=()
HELPER_TEST_ARGS=()
if [[ -n "${CC_MUSE_RESTORE_TEST_ROOT:-}" ]]; then
    _tr="${CC_MUSE_RESTORE_TEST_ROOT}"
    if [[ "${_tr}" != /* || "${_tr}" == "/" || ! -d "${_tr}" || -L "${_tr}" \
          || "$(realpath -e -- "${_tr}" 2>/dev/null)" != "${_tr}" \
          || ! -f "${_tr}/.cc-muse-restore-test-root" ]]; then
        printf '%s\n' "[restore_unity_license] ERROR: CC_MUSE_RESTORE_TEST_ROOT がテスト用のルートとして不正です" >&2
        exit "${EXIT_PREREQ}"
    fi
    TEST_ROOT="${_tr}"
    unset _tr
    _num_or_default() { if [[ "${1:-}" =~ ^[0-9]+$ ]] && (( $1 > 0 )); then echo "$1"; else echo "$2"; fi; }
    APT_POLL_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_APT_POLL:-}" "${APT_POLL_SEC}")"
    APT_WAIT_MAX_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_APT_WAIT_MAX:-}" "${APT_WAIT_MAX_SEC}")"
    APT_TIMEOUT_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_APT_TIMEOUT:-}" "${APT_TIMEOUT_SEC}")"
    TERM_WAIT_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_TERM_WAIT:-}" "${TERM_WAIT_SEC}")"
    STOP_RESPONSE_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_STOP_RESPONSE:-}" "${STOP_RESPONSE_SEC}")"
    SELF_TIMEOUT_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_SELF_TIMEOUT:-}" "${SELF_TIMEOUT_SEC}")"
    READY_TIMEOUT_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_READY_TIMEOUT:-}" "${READY_TIMEOUT_SEC}")"
    MAX_LIFETIME_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_MAX_LIFETIME:-}" "${MAX_LIFETIME_SEC}")"
    # 監視プロセス・補助処理へのテスト用の指定（許可したものだけ）
    for _f in ${CC_MUSE_RESTORE_TEST_SUP_FLAGS:-}; do
        case "${_f}" in
            no-pidfd|pidfd-open-error|no-subreaper) SUP_TEST_ARGS+=("--test-${_f}") ;;
            untrackable-comm=[A-Za-z0-9_.-]*) SUP_TEST_ARGS+=("--test-untrackable-comm" "${_f#untrackable-comm=}") ;;
            pidfd-fail-comm=[A-Za-z0-9_.-]*) SUP_TEST_ARGS+=("--test-pidfd-fail-comm" "${_f#pidfd-fail-comm=}") ;;
        esac
    done
    for _f in ${CC_MUSE_RESTORE_TEST_HELPER_FLAGS:-}; do
        case "${_f}" in
            no-pidfd|pidfd-open-error) HELPER_TEST_ARGS+=("--test-${_f}") ;;
            unreadable-pid=[0-9]*) HELPER_TEST_ARGS+=("--test-unreadable-pid" "${_f#unreadable-pid=}") ;;
        esac
    done
    unset _f
fi

# テスト用の停止点・失敗点（テスト用のルートを指定した場合だけ有効）
test_hook() {
    [[ -n "${TEST_ROOT}" ]] || return 0
    if [[ "${CC_MUSE_RESTORE_TEST_PAUSE_AT:-}" == "$1" ]]; then
        local pause_file="${TEST_ROOT}/pause.$1"
        : >"${pause_file}"
        while [[ -e "${pause_file}" ]]; do sleep 0.1; done
    fi
    if [[ "${CC_MUSE_RESTORE_TEST_FAIL_AT:-}" == "$1" ]]; then
        err "テスト用の失敗点: $1"
        exit 1
    fi
}

# ============================================================================
# パス（テスト用のルートの配下に置き換え可能）
# ============================================================================
readonly HATCH_ROOT="${TEST_ROOT}/home/hatch"
readonly PROC_ROOT="${TEST_ROOT}/proc"
readonly BOOT_ID_FILE="${PROC_ROOT}/sys/kernel/random/boot_id"
readonly PROC_LOCKS_FILE="${PROC_ROOT}/locks"
readonly APT_LOCK_FILES=(
    "${TEST_ROOT}/var/lib/dpkg/lock-frontend"
    "${TEST_ROOT}/var/lib/dpkg/lock"
    "${TEST_ROOT}/var/lib/apt/lists/lock"
    "${TEST_ROOT}/var/cache/apt/archives/lock"
)
readonly TOOLS_DIR="${TEST_ROOT}/usr/bin"
readonly PYTHON="${TOOLS_DIR}/python3"
readonly DPKG_QUERY="${TOOLS_DIR}/dpkg-query"
readonly APT_GET="${TOOLS_DIR}/apt-get"
readonly ISO_PARENT="${TEST_ROOT}/tmp"
readonly ISO_PREFIX="cc-muse-license."
readonly ISO_MARKER=".cc-muse-license-session"

readonly UNITY_INSTALL_DIR="${HATCH_ROOT}/tools/unity/${UNITY_VERSION}"
readonly BLENDER_INSTALL_DIR="${HATCH_ROOT}/tools/blender/blender-${BLENDER_VERSION}-linux-x64"
readonly UNITY_CLI_BIN="${HATCH_ROOT}/tools/unity-cli/bin/unity"
readonly LOG_ROOT="${HATCH_ROOT}/workspace/logs/cc-muse"
readonly PIPELINE_LOCK="${LOG_ROOT}/pipeline/.run_pipeline.lock"
readonly STATE_DIR="${HATCH_ROOT}/workspace/state/cc-muse"
readonly RESTORE_LOCK="${STATE_DIR}/.restore.lock"
readonly LR_DIR="${STATE_DIR}/license-restore"
readonly CURRENT_STATE="${LR_DIR}/current.state"
readonly HISTORY_DIR="${LR_DIR}/history"

# ============================================================================
# 実行時の状態
# ============================================================================
SUBCOMMAND=""
RUN_ID="$(date +%Y%m%d_%H%M%S)_$$"
RUN_LOG_DIR=""
MAIN_LOG=""
APT_LOG=""
FINISHED=0
CURRENT_STEP="初期化"
BOOT_ID=""
PREP_STAGE=0          # 0: 隔離ディレクトリ作成前 1: 作成後 2: 監視プロセス起動後 3: 完了
APT_CHILD=""
APT_CHILD_START=""
APT_REASON=""
APT_RAN="no"
APT_WAITED_SEC=0
APT_HOLDERS=()
MISSING_PKGS=()
FAIL_REASON=""
HELPER_OUT=""

# 状態ファイル（current.state）の値
S_SESSION_ID=""; S_PHASE=""; S_BOOT_ID=""; S_ISO=""
S_SUP_PID=""; S_SUP_START=""; S_SUP_EXE=""
S_SUP_LAUNCHED=""     # no / yes（監視プロセスを起動しようとしたか。記録がなければ起動した可能性があるものとして扱う）
S_CREATED_AT=""; S_LAST_EXIT=""; S_REASON=""; S_LOG_DIR=""; S_LOGIN_ATTEMPTS="0"
S_APT=""
STATE_STATUS="none"   # none / ok / invalid / boot_mismatch
STATE_ERROR=""

usage() { sed -n '3,35p' "${SCRIPT_PATH}" | sed 's/^# \{0,1\}//'; }

# ============================================================================
# 終了処理
# ============================================================================
exit_meaning() {
    case "$1" in
        0) echo "成功" ;;
        2) echo "引数が不正" ;;
        80) echo "前提・順序の不正" ;;
        81) echo "パッケージ導入の失敗" ;;
        82) echo "D-Bus・キーリング・監視プロセスの起動失敗" ;;
        83) echo "隔離の検証の失敗" ;;
        88) echo "後片付けの未完了" ;;
        130) echo "SIGINT による中断" ;;
        143) echo "SIGTERM による中断" ;;
        *) echo "不明" ;;
    esac
}

on_signal() {
    local signal="$1" code="$2"
    trap '' INT TERM
    err "${signal} を受信したため中断します（実行中のステップ: ${CURRENT_STEP}）"
    exit "${code}"
}

on_err() {
    local status="$1" line="$2"
    err "想定外のエラー: ${BASH_SOURCE[1]##*/}:${line}（終了コード ${status}）"
}

on_exit() {
    local status="$?"
    trap - ERR
    trap '' INT TERM
    set +e
    stop_apt_child
    cleanup_state_tmp
    if [[ "${SUBCOMMAND}" == prepare ]] && (( PREP_STAGE >= 1 && PREP_STAGE < 3 )); then
        abort_prepare "${status}"
    fi
    if (( FINISHED == 0 )); then
        case "${status}" in
            0|2|80|81|82|83|88|130|143) ;;
            *) err "想定外の終了（終了コード ${status}）のため、終了コード ${EXIT_PREREQ} とします"; status="${EXIT_PREREQ}" ;;
        esac
    fi
    if [[ -n "${MAIN_LOG}" ]]; then
        log "終了コード ${status}（$(exit_meaning "${status}")）"
    fi
    exit "${status}"
}

trap 'on_err "$?" "${LINENO}"' ERR
trap 'on_signal SIGINT 130' INT
trap 'on_signal SIGTERM 143' TERM
trap on_exit EXIT

fail() {
    # $1: 終了コード 以降: メッセージ
    local code="$1"
    shift
    err "$*"
    exit "${code}"
}

# ============================================================================
# 補助処理（license_supervisor.py）
# ============================================================================
helper() {
    "${PYTHON}" -I "${SUP_PY}" "$@" --boot-id-file "${BOOT_ID_FILE}" "${HELPER_TEST_ARGS[@]+"${HELPER_TEST_ARGS[@]}"}"
}

# 補助処理を実行し、標準出力を HELPER_OUT に入れる（ERR を発生させない）。戻り値は補助処理の終了コード
helper_capture() {
    local rc=0
    HELPER_OUT="$(helper "$@" 2>>"${MAIN_LOG:-/dev/null}")" || rc=$?
    return "${rc}"
}

# HELPER_OUT から キー<TAB>値 の値を取り出す（最初の 1 行）
helper_value() {
    local key="$1" line
    while IFS= read -r line; do
        if [[ "${line%%$'\t'*}" == "${key}" ]]; then
            printf '%s' "${line#*$'\t'}"
            return 0
        fi
    done <<<"${HELPER_OUT}"
    return 1
}

random_hex() { od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'; }

read_boot_id() {
    BOOT_ID=""
    BOOT_ID="$(cat -- "${BOOT_ID_FILE}" 2>/dev/null || true)"
    [[ "${BOOT_ID}" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]
}

# ============================================================================
# 状態ファイル（current.state。書き手はこのスクリプトだけ）
# ============================================================================
reset_state_vars() {
    S_SESSION_ID=""; S_PHASE=""; S_BOOT_ID=""; S_ISO=""
    S_SUP_PID=""; S_SUP_START=""; S_SUP_EXE=""; S_SUP_LAUNCHED=""
    S_CREATED_AT=""; S_LAST_EXIT=""; S_REASON=""; S_LOG_DIR=""; S_LOGIN_ATTEMPTS="0"; S_APT=""
}

iso_path_ok() {
    local p="$1"
    [[ "$(dirname -- "${p}")" == "${ISO_PARENT}" && "$(basename -- "${p}")" =~ ^cc-muse-license\.[A-Za-z0-9]{8}$ ]]
}

# 状態ファイルを読み、STATE_STATUS（none / ok / invalid / boot_mismatch）を設定する。eval を使わない
load_state() {
    local line key val mode
    local -A seen=()
    reset_state_vars
    STATE_STATUS="none"; STATE_ERROR=""
    if [[ ! -e "${CURRENT_STATE}" && ! -L "${CURRENT_STATE}" ]]; then
        return 0
    fi
    STATE_STATUS="invalid"
    if [[ -L "${CURRENT_STATE}" || ! -f "${CURRENT_STATE}" ]]; then
        STATE_ERROR="通常のファイルではありません"; return 0
    fi
    if [[ "$(stat -c '%u' -- "${CURRENT_STATE}")" != "$(id -u)" ]]; then
        STATE_ERROR="所有者が実行ユーザーではありません"; return 0
    fi
    mode="$(stat -c '%a' -- "${CURRENT_STATE}")"
    if (( (8#${mode}) & 8#077 )); then
        STATE_ERROR="権限が 0600 ではありません（${mode}）"; return 0
    fi
    while IFS= read -r line || [[ -n "${line}" ]]; do
        [[ -n "${line}" ]] || continue
        if [[ "${line}" != *$'\t'* ]]; then STATE_ERROR="形式が不正な行があります"; return 0; fi
        key="${line%%$'\t'*}"; val="${line#*$'\t'}"
        if [[ ! "${key}" =~ ^[a-z_]{1,40}$ ]]; then STATE_ERROR="形式が不正なキーがあります"; return 0; fi
        if [[ -n "${seen[${key}]:-}" ]]; then STATE_ERROR="キーが重複しています: ${key}"; return 0; fi
        seen[${key}]=1
        case "${key}" in
            session_id) S_SESSION_ID="${val}" ;;
            phase) S_PHASE="${val}" ;;
            boot_id) S_BOOT_ID="${val}" ;;
            iso_dir) S_ISO="${val}" ;;
            supervisor_pid) S_SUP_PID="${val}" ;;
            supervisor_starttime) S_SUP_START="${val}" ;;
            supervisor_exe) S_SUP_EXE="${val}" ;;
            supervisor_launched) S_SUP_LAUNCHED="${val}" ;;
            created_at) S_CREATED_AT="${val}" ;;
            last_exit_code) S_LAST_EXIT="${val}" ;;
            reason) S_REASON="${val}" ;;
            log_dir) S_LOG_DIR="${val}" ;;
            login_attempts) S_LOGIN_ATTEMPTS="${val}" ;;
            apt) S_APT="${val}" ;;
            updated_at) ;;
            *) ;;
        esac
    done <"${CURRENT_STATE}"
    if [[ ! "${S_SESSION_ID}" =~ ^[0-9a-f]{20}$ ]]; then STATE_ERROR="session_id が不正です"; return 0; fi
    case "${S_PHASE}" in
        preparing|prepared|login_started|logged_in|activated|cleaned|verified|aborted|cleanup_pending) ;;
        *) STATE_ERROR="phase が不正です"; return 0 ;;
    esac
    if [[ ! "${S_BOOT_ID}" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
        STATE_ERROR="boot_id が不正です"; return 0
    fi
    if [[ -n "${S_ISO}" ]] && ! iso_path_ok "${S_ISO}"; then STATE_ERROR="iso_dir が不正です"; return 0; fi
    if [[ -n "${S_SUP_PID}${S_SUP_START}${S_SUP_EXE}" ]]; then
        if [[ ! "${S_SUP_PID}" =~ ^[1-9][0-9]{0,9}$ || ! "${S_SUP_START}" =~ ^[0-9]{1,20}$ || "${S_SUP_EXE}" != /* ]]; then
            STATE_ERROR="監視プロセスの識別情報が不正です"; return 0
        fi
    fi
    case "${S_SUP_LAUNCHED}" in
        no|yes) ;;
        "") S_SUP_LAUNCHED=yes ;;   # 記録がない場合は安全側（起動した可能性がある）
        *) STATE_ERROR="supervisor_launched が不正です"; return 0 ;;
    esac
    if [[ -z "${S_ISO}" && -n "${S_SUP_PID}" ]]; then STATE_ERROR="監視プロセスの記録に対応する隔離ディレクトリがありません"; return 0; fi
    if [[ "${S_BOOT_ID}" != "${BOOT_ID}" ]]; then
        STATE_STATUS="boot_mismatch"; return 0
    fi
    STATE_STATUS="ok"
}

write_current_state() {
    {
        printf 'session_id\t%s\n' "${S_SESSION_ID}"
        printf 'phase\t%s\n' "${S_PHASE}"
        printf 'boot_id\t%s\n' "${S_BOOT_ID}"
        printf 'iso_dir\t%s\n' "${S_ISO}"
        printf 'supervisor_pid\t%s\n' "${S_SUP_PID}"
        printf 'supervisor_starttime\t%s\n' "${S_SUP_START}"
        printf 'supervisor_exe\t%s\n' "$(sanitize_value "${S_SUP_EXE}")"
        printf 'supervisor_launched\t%s\n' "${S_SUP_LAUNCHED:-yes}"
        printf 'created_at\t%s\n' "${S_CREATED_AT}"
        printf 'updated_at\t%s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')"
        printf 'last_exit_code\t%s\n' "${S_LAST_EXIT}"
        printf 'reason\t%s\n' "$(sanitize_value "${S_REASON}")"
        printf 'log_dir\t%s\n' "${S_LOG_DIR}"
        printf 'login_attempts\t%s\n' "${S_LOGIN_ATTEMPTS}"
        printf 'apt\t%s\n' "$(sanitize_value "${S_APT}")"
    } | write_state_file "${CURRENT_STATE}"
}

set_phase() {
    # $1: phase $2: 終了コード $3: 理由
    S_PHASE="$1"; S_LAST_EXIT="$2"; S_REASON="${3:-}"
    write_current_state || err "状態ファイルを書き込めませんでした: ${CURRENT_STATE}"
    log "状態: ${S_PHASE}${S_REASON:+（${S_REASON}）}"
}

# boot_id が異なる記録（VM 交換・再起動前のもの）を履歴に移す。プロセスには何もしない
archive_state() {
    local why="$1" dest
    ensure_private_dir "${HISTORY_DIR}" || return 1
    dest="${HISTORY_DIR}/$(date +%Y%m%d_%H%M%S)_${S_SESSION_ID:-unknown}_$$.state"
    mv -- "${CURRENT_STATE}" "${dest}" || return 1
    log "以前の復旧セッションの記録を履歴に移しました（${why}）: ${dest}"
}

# ============================================================================
# 前提確認（ログ・ロック）
# ============================================================================
setup_run_log() {
    local d
    if [[ ! -d "${HATCH_ROOT}" ]]; then
        printf '%s\n' "[restore_unity_license] ERROR: 永続領域がありません: ${HATCH_ROOT}" >&2
        exit "${EXIT_PREREQ}"
    fi
    for d in "${HATCH_ROOT}/workspace" "${HATCH_ROOT}/workspace/logs" "${LOG_ROOT}" "${HATCH_ROOT}/workspace/state"; do
        if [[ -L "${d}" ]]; then
            printf '%s\n' "[restore_unity_license] ERROR: シンボリックリンクのため使用しません: ${d}" >&2
            exit "${EXIT_PREREQ}"
        fi
    done
    if ! mkdir -p -- "${LOG_ROOT}" 2>/dev/null || ! ensure_private_dir "${LOG_ROOT}/restore" \
        || ! ensure_private_dir "${LOG_ROOT}/restore/${RUN_ID}"; then
        printf '%s\n' "[restore_unity_license] ERROR: ログディレクトリを作成できません: ${LOG_ROOT}/restore/${RUN_ID}" >&2
        exit "${EXIT_PREREQ}"
    fi
    RUN_LOG_DIR="${LOG_ROOT}/restore/${RUN_ID}"
    MAIN_LOG="${RUN_LOG_DIR}/restore.log"
    : >"${MAIN_LOG}"; chmod 0600 -- "${MAIN_LOG}"
    log "${SUBCOMMAND}: ログ: ${RUN_LOG_DIR}"
    [[ -z "${TEST_ROOT}" ]] || warn "テスト用のルートで実行しています: ${TEST_ROOT}"
}

prerequisites() {
    CURRENT_STEP="前提確認"
    local cmd missing=()
    for cmd in cat chmod date dirname flock id mkdir mktemp mv od readlink realpath rm sed sleep stat sync timeout tr; do
        command -v "${cmd}" >/dev/null 2>&1 || missing+=("${cmd}")
    done
    if (( ${#missing[@]} > 0 )); then
        printf '%s\n' "[restore_unity_license] ERROR: 必要なコマンドがありません: ${missing[*]}" >&2
        exit "${EXIT_PREREQ}"
    fi
    if [[ "$(id -u)" != 0 ]]; then
        printf '%s\n' "[restore_unity_license] ERROR: root で実行してください" >&2
        exit "${EXIT_PREREQ}"
    fi
    setup_run_log
    section "前提確認"
    mkdir -p -- "${HATCH_ROOT}/workspace/state" 2>/dev/null || fail "${EXIT_PREREQ}" "状態ディレクトリを作成できません: ${STATE_DIR}"
    ensure_private_dir "${STATE_DIR}" || fail "${EXIT_PREREQ}" "状態ディレクトリを使用できません: ${STATE_DIR}"
    ensure_private_dir "${LR_DIR}" || fail "${EXIT_PREREQ}" "状態ディレクトリを使用できません: ${LR_DIR}"
    [[ ! -L "${RESTORE_LOCK}" ]] || fail "${EXIT_PREREQ}" "ロックファイルがシンボリックリンクです: ${RESTORE_LOCK}"
    exec 8>>"${RESTORE_LOCK}"
    flock -n 8 || fail "${EXIT_PREREQ}" "別の restore_environment.sh・restore_unity_license.sh が実行中です（${RESTORE_LOCK}）"
    mkdir -p -- "${LOG_ROOT}/pipeline" 2>/dev/null || fail "${EXIT_PREREQ}" "ディレクトリを作成できません: ${LOG_ROOT}/pipeline"
    [[ ! -L "${PIPELINE_LOCK}" ]] || fail "${EXIT_PREREQ}" "ロックファイルがシンボリックリンクです: ${PIPELINE_LOCK}"
    exec 9>>"${PIPELINE_LOCK}"
    flock -n 9 || fail "${EXIT_PREREQ}" "run_pipeline.sh が実行中です。終了してから実行してください"
    log "ロックを取得しました（${RESTORE_LOCK}、run_pipeline.sh のロック）"
    read_boot_id || fail "${EXIT_PREREQ}" "boot_id を読み取れません: ${BOOT_ID_FILE}"
    log "boot_id: ${BOOT_ID}"
    [[ -x "${PYTHON}" ]] || fail "${EXIT_START}" "python3 がありません: ${PYTHON}"
    test_hook after_lock
}

# ============================================================================
# apt（設計書 7.2.1。ロックは取得せずに読み取りだけで判定し、プラットフォーム側の処理には触れない）
# ============================================================================
check_missing_packages() {
    local p st
    MISSING_PKGS=()
    for p in "${PACKAGES[@]}"; do
        st=""
        if [[ -x "${DPKG_QUERY}" ]]; then
            # shellcheck disable=SC2016  # ${Status} は dpkg-query の書式
            st="$("${DPKG_QUERY}" -W -f='${Status}' "${p}" 2>/dev/null)" || st=""
        fi
        [[ "${st}" == "install ok installed" ]] || MISSING_PKGS+=("${p}")
    done
}

# apt・dpkg のロックを保持しているもの（/proc/locks の inode 一致と、プロセス名）を APT_HOLDERS に入れる
apt_lock_holders() {
    local f inode dev major minor pid dir comm start
    local -a fields
    local i line
    APT_HOLDERS=()
    for f in "${APT_LOCK_FILES[@]}"; do
        [[ -e "${f}" ]] || continue
        inode="$(stat -c '%i' -- "${f}" 2>/dev/null)" || continue
        dev="$(stat -c '%D' -- "${f}" 2>/dev/null)" || continue
        dev=$((16#${dev}))
        major=$(( (dev >> 8) & 0xfff )); minor=$(( (dev & 0xff) | ((dev >> 12) & 0xfff00) ))
        [[ -r "${PROC_LOCKS_FILE}" ]] || continue
        while IFS= read -r line; do
            read -r -a fields <<<"${line}"
            for (( i = 1; i < ${#fields[@]}; i++ )); do
                if [[ "${fields[i]}" =~ ^([0-9a-f]+):([0-9a-f]+):([0-9]+)$ ]] \
                    && (( 16#${BASH_REMATCH[1]} == major && 16#${BASH_REMATCH[2]} == minor )) \
                    && [[ "${BASH_REMATCH[3]}" == "${inode}" ]]; then
                    pid="${fields[i-1]}"
                    comm="$(cat -- "${PROC_ROOT}/${pid}/comm" 2>/dev/null || echo '?')"
                    APT_HOLDERS+=("${f##*/}: PID ${pid}（${comm}）")
                fi
            done
        done <"${PROC_LOCKS_FILE}"
    done
    for dir in "${PROC_ROOT}"/[0-9]*; do
        [[ -d "${dir}" ]] || continue
        comm="$(cat -- "${dir}/comm" 2>/dev/null || true)"
        case "${comm}" in
            apt|apt-get|aptitude|dpkg|unattended-upgr|apt.systemd.dai|apt-check|packagekitd)
                start="$(sed -n 's/.*) [A-Za-z] \([0-9-]* \)\{18\}\([0-9]*\).*/\2/p' "${dir}/stat" 2>/dev/null || true)"
                APT_HOLDERS+=("プロセス ${comm}（PID ${dir##*/}、starttime ${start:-?}）") ;;
        esac
    done
}

# ロックの解放を待つ（APT_POLL_SEC 間隔、2 回連続の解放で完了）。上限は APT_WAIT_DEADLINE（通算）
APT_WAIT_START=0
APT_WAIT_DEADLINE=0
wait_apt_released() {
    local consecutive=0 now
    while :; do
        apt_lock_holders
        now="$(date +%s)"
        if (( ${#APT_HOLDERS[@]} == 0 )); then
            consecutive=$((consecutive + 1))
            if (( consecutive >= 2 )); then
                log "apt・dpkg のロック・プロセスがないことを 2 回連続で確認しました"
                return 0
            fi
            log "apt・dpkg のロック・プロセスなし（1 回目）。${APT_POLL_SEC} 秒後に再確認します"
        else
            consecutive=0
            log "apt・dpkg を待っています（経過 $((now - APT_WAIT_START)) 秒、上限 ${APT_WAIT_MAX_SEC} 秒）: ${APT_HOLDERS[*]}"
            if (( now >= APT_WAIT_DEADLINE )); then
                return 1
            fi
        fi
        sleep "${APT_POLL_SEC}"
        APT_WAITED_SEC=$(( $(date +%s) - APT_WAIT_START ))
    done
}

stop_apt_child() {
    # 自身が起動した apt-get（timeout 経由）だけに SIGTERM を送る。未回収の直接の子のため PID の再利用はない
    [[ -n "${APT_CHILD}" ]] || return 0
    proc_identity "${APT_CHILD}" || true
    if [[ -n "${PI_START}" && "${PI_START}" == "${APT_CHILD_START}" && "${PI_STATE}" != Z ]]; then
        warn "実行中の apt-get（PID ${APT_CHILD}）に SIGTERM を送ります（SIGKILL は送りません）"
        kill -TERM "${APT_CHILD}" 2>/dev/null || true
        local i
        for (( i = 0; i < TERM_WAIT_SEC * 10; i++ )); do
            proc_identity "${APT_CHILD}" || true
            [[ -z "${PI_START}" || "${PI_STATE}" == Z ]] && break
            sleep 0.1
        done
    fi
    wait "${APT_CHILD}" 2>/dev/null || true
    APT_CHILD=""
}

# apt-get を実行して分類する: ok / contention / dpkg_interrupted / apt_timeout / apt_failed
APT_RESULT=""
run_apt() {
    local out rc=0
    out="$(mktemp -p "${RUN_LOG_DIR}" .apt.XXXXXX)"
    log "実行: apt-get $*（タイムアウト ${APT_TIMEOUT_SEC} 秒、出力は apt.log）"
    APT_RAN="yes"
    DEBIAN_FRONTEND=noninteractive timeout -s TERM "${APT_TIMEOUT_SEC}" \
        "${APT_GET}" -o DPkg::Lock::Timeout=120 "$@" </dev/null >"${out}" 2>&1 8>&- 9>&- &
    APT_CHILD=$!
    proc_identity "${APT_CHILD}" || true
    APT_CHILD_START="${PI_START}"
    wait "${APT_CHILD}" || rc=$?
    APT_CHILD=""
    { printf '===== apt-get %s (rc=%s) =====\n' "$*" "${rc}"; cat -- "${out}"; } >>"${APT_LOG}"
    if (( rc == 0 )); then
        APT_RESULT=ok
    elif (( rc == 124 )); then
        APT_RESULT=apt_timeout
    elif grep -q 'dpkg was interrupted' -- "${out}"; then
        APT_RESULT=dpkg_interrupted
    elif grep -Eq 'Could not get lock|Unable to acquire the dpkg frontend lock|Unable to lock directory|is held by process' -- "${out}"; then
        APT_RESULT=contention
    else
        APT_RESULT=apt_failed
    fi
    rm -f -- "${out}"
    log "apt-get $1: 終了コード ${rc}（${APT_RESULT}）"
}

apt_fail() {
    APT_REASON="$1"
    S_APT="reason=${APT_REASON} ran=${APT_RAN} waited=${APT_WAITED_SEC}s"
    # 隔離ディレクトリ・監視プロセスを作る前の失敗。理由を状態ファイルに記録する（状態 aborted）
    S_SESSION_ID="$(random_hex 10)"; S_BOOT_ID="${BOOT_ID}"; S_ISO=""
    S_SUP_PID=""; S_SUP_START=""; S_SUP_EXE=""; S_SUP_LAUNCHED=no
    S_CREATED_AT="$(date '+%Y-%m-%dT%H:%M:%S%z')"; S_LOG_DIR="${RUN_LOG_DIR}"; S_LOGIN_ATTEMPTS=0
    set_phase aborted "${EXIT_APT}" "${APT_REASON}"
    fail "${EXIT_APT}" "$2"
}

ensure_packages() {
    CURRENT_STEP="パッケージの確認"
    section "パッケージの確認"
    APT_LOG="${RUN_LOG_DIR}/apt.log"
    check_missing_packages
    if (( ${#MISSING_PKGS[@]} == 0 )); then
        log "必要なパッケージは導入済みです（${PACKAGES[*]}）。apt を実行しません"
        S_APT="installed ran=no"
        return 0
    fi
    log "不足しているパッケージ: ${MISSING_PKGS[*]}"
    : >"${APT_LOG}"; chmod 0600 -- "${APT_LOG}"
    APT_WAIT_START="$(date +%s)"
    APT_WAIT_DEADLINE=$((APT_WAIT_START + APT_WAIT_MAX_SEC))
    local contention=0
    while :; do
        CURRENT_STEP="apt のロック解放の待機"
        if ! wait_apt_released; then
            apt_fail apt_lock_timeout "apt・dpkg が ${APT_WAIT_MAX_SEC} 秒以内に終了しませんでした（apt は実行していません）。保持しているもの: ${APT_HOLDERS[*]}。プラットフォーム側の処理が終わってから再実行してください"
        fi
        APT_WAITED_SEC=$(( $(date +%s) - APT_WAIT_START ))
        check_missing_packages
        if (( ${#MISSING_PKGS[@]} == 0 )); then
            log "待機中に必要なパッケージが導入済みになりました。apt を実行しません"
            S_APT="installed_while_waiting ran=${APT_RAN} waited=${APT_WAITED_SEC}s"
            return 0
        fi
        CURRENT_STEP="パッケージの導入"
        run_apt update
        if [[ "${APT_RESULT}" == ok ]]; then
            run_apt install -y --no-install-recommends "${PACKAGES[@]}"
        fi
        case "${APT_RESULT}" in
            ok) break ;;
            contention)
                contention=$((contention + 1))
                if (( contention > APT_CONTENTION_RETRIES )) || (( $(date +%s) >= APT_WAIT_DEADLINE )); then
                    apt_fail apt_lock_contention "apt のロック競合が続いたため中止しました（競合 ${contention} 回）。プラットフォーム側の処理が終わってから再実行してください"
                fi
                warn "apt のロック競合を検出しました（${contention} 回目）。ロックの解放を待って再試行します" ;;
            dpkg_interrupted)
                apt_fail dpkg_interrupted "dpkg が中断された状態です。dpkg --configure -a は自動では実行しません。プラットフォーム側の処理が終わった後に、状態を確認して手動で対応してください" ;;
            apt_timeout)
                apt_fail apt_timeout "apt-get が ${APT_TIMEOUT_SEC} 秒以内に終了しませんでした（SIGTERM のみ送信）。部分的に導入されたパッケージは削除していません" ;;
            *)
                apt_fail apt_failed "apt-get が失敗しました（詳細は ${APT_LOG}）" ;;
        esac
    done
    check_missing_packages
    if (( ${#MISSING_PKGS[@]} > 0 )); then
        apt_fail packages_missing_after_install "導入後もパッケージが不足しています: ${MISSING_PKGS[*]}"
    fi
    S_APT="installed_by_apt ran=yes waited=${APT_WAITED_SEC}s"
    log "パッケージを導入しました"
}

# ============================================================================
# 隔離ディレクトリ
# ============================================================================
make_iso_dir() {
    local iso sub
    ensure_private_dir "${ISO_PARENT}" >/dev/null 2>&1 || [[ -d "${ISO_PARENT}" && ! -L "${ISO_PARENT}" ]] \
        || fail "${EXIT_START}" "隔離ディレクトリの親を使用できません: ${ISO_PARENT}"
    iso="$(mktemp -d "${ISO_PARENT}/${ISO_PREFIX}XXXXXXXX")" || fail "${EXIT_START}" "隔離ディレクトリを作成できません"
    S_ISO="${iso}"
    PREP_STAGE=1
    chmod 0700 -- "${iso}"
    for sub in runtime runtime/keyring data supervisor login; do
        mkdir -m 0700 -- "${iso}/${sub}"
    done
    printf 'session_id\t%s\nboot_id\t%s\n' "${S_SESSION_ID}" "${BOOT_ID}" | write_state_file "${iso}/${ISO_MARKER}"
    [[ "$(stat -c '%u %a' -- "${iso}")" == "$(id -u) 700" ]] || fail "${EXIT_START}" "隔離ディレクトリの所有者・権限が想定と異なります: ${iso}"
    log "隔離ディレクトリ: ${iso}"
}

# 隔離ディレクトリを削除してよいか確認してから削除する。削除した（または存在しない）場合 0
safe_remove_iso() {
    local iso="$1" marker_sid marker_bid
    [[ -n "${iso}" ]] || return 0
    if [[ ! -e "${iso}" && ! -L "${iso}" ]]; then
        return 0
    fi
    if ! iso_path_ok "${iso}" || [[ -L "${iso}" || ! -d "${iso}" ]]; then
        err "隔離ディレクトリの形式が想定と異なるため削除しません: ${iso}"
        return 1
    fi
    if [[ "$(stat -c '%u' -- "${iso}")" != "$(id -u)" ]]; then
        err "隔離ディレクトリの所有者が実行ユーザーではないため削除しません: ${iso}"
        return 1
    fi
    marker_sid="$(read_state_value "${iso}/${ISO_MARKER}" session_id 2>/dev/null)" || marker_sid=""
    marker_bid="$(read_state_value "${iso}/${ISO_MARKER}" boot_id 2>/dev/null)" || marker_bid=""
    if [[ "${marker_sid}" != "${S_SESSION_ID}" || "${marker_bid}" != "${BOOT_ID}" ]]; then
        err "隔離ディレクトリの目印（セッション ID・boot_id）が一致しないため削除しません: ${iso}"
        return 1
    fi
    rm -rf --one-file-system -- "${iso}" 2>/dev/null || true
    if [[ -e "${iso}" || -L "${iso}" ]]; then
        err "隔離ディレクトリを削除できませんでした: ${iso}"
        return 1
    fi
    log "隔離ディレクトリを削除しました: ${iso}"
}

# ============================================================================
# 監視プロセスへの停止依頼と後片付け（7.7）
# ============================================================================
CLEANUP_NOTES=()

sup_args() {
    printf '%s\n' --session-id "${S_SESSION_ID}" --boot-id "${BOOT_ID}" \
        --sup-pid "${S_SUP_PID:-0}" --sup-start "${S_SUP_START:-0}" --sup-exe "${S_SUP_EXE:-/}"
}

inspect_session() {
    local -a args
    mapfile -t args < <(sup_args)
    helper_capture inspect --iso "${S_ISO}" "${args[@]}"
}

stop_result_value() {
    # $1: キー。stop-result（監視プロセスが書く）のセッション ID・boot_id を確認してから読む
    local f="${S_ISO}/supervisor/stop-result" sid bid
    sid="$(read_state_value "${f}" session_id 2>/dev/null)" || return 1
    bid="$(read_state_value "${f}" boot_id 2>/dev/null)" || return 1
    [[ "${sid}" == "${S_SESSION_ID}" && "${bid}" == "${BOOT_ID}" ]] || return 1
    read_state_value "${f}" "$1" 2>/dev/null
}

supervisor_alive() {
    inspect_session || return 1
    [[ "$(helper_value supervisor || true)" == alive ]]
}

# 監視プロセスに停止を依頼する。戻り値: 0 停止を確認 / 1 未完了 / 3 監視プロセスなし（消失）
#   依頼は supervisor/request（監視プロセスが 0.2 秒間隔で確認する）で行い、SIGUSR1 は起床の通知として送る。
#   監視プロセスを識別できない場合は、依頼もシグナルも行わない
request_supervisor_stop() {
    local rid rc=0 i before_finished res sig_out kind
    local -a args
    mapfile -t args < <(sup_args)
    inspect_session || true
    kind="$(helper_value supervisor || echo unknown)"
    case "${kind}" in
        alive) ;;
        gone) log "監視プロセス（PID ${S_SUP_PID}）は既に終了しています"; return 3 ;;
        *)
            CLEANUP_NOTES+=("監視プロセス（PID ${S_SUP_PID}）を識別できないため、停止の依頼・シグナルを行いませんでした（${kind}）")
            return 1 ;;
    esac
    before_finished="$(stop_result_value finished_at || true)"
    rid="$(random_hex 8)"
    if [[ -d "${S_ISO}/supervisor" && ! -L "${S_ISO}/supervisor" ]]; then
        printf 'session_id\t%s\nboot_id\t%s\nrequest_id\t%s\naction\tstop\nrequested_at\t%s\n' \
            "${S_SESSION_ID}" "${BOOT_ID}" "${rid}" "$(date '+%Y-%m-%dT%H:%M:%S%z')" \
            | write_state_file "${S_ISO}/supervisor/request" || warn "停止依頼を書き込めませんでした"
    fi
    rc=0; helper_capture signal-supervisor "${args[@]}" --signal USR1 || rc=$?
    sig_out="${HELPER_OUT//$'\t'/ }"
    case "${rc}" in
        0) log "監視プロセス（PID ${S_SUP_PID}）に停止を依頼しました（依頼 ID ${rid}）" ;;
        10) log "監視プロセス（PID ${S_SUP_PID}）は終了しています"; return 3 ;;
        *) warn "監視プロセスへの通知（SIGUSR1）を送れませんでした（${sig_out}）。シグナルは送らず、依頼ファイルの確認を待ちます（依頼 ID ${rid}）" ;;
    esac
    test_hook after_stop_request
    for (( i = 0; i < STOP_RESPONSE_SEC * 5; i++ )); do
        [[ "$(stop_result_value request_id || true)" == "${rid}" ]] && break
        sleep 0.2
    done
    if [[ "$(stop_result_value request_id || true)" != "${rid}" ]]; then
        warn "監視プロセスが ${STOP_RESPONSE_SEC} 秒以内に応答しないため、SIGTERM を送ります"
        rc=0; helper_capture signal-supervisor "${args[@]}" --signal TERM || rc=$?
        if (( rc == 10 )); then
            log "監視プロセスは終了しています"
            return 3
        elif (( rc != 0 )); then
            CLEANUP_NOTES+=("監視プロセス（PID ${S_SUP_PID}）が停止依頼に応答せず、識別情報の確認・pidfd の取得ができないため SIGTERM を送りませんでした（${HELPER_OUT//$'\t'/ }）")
            return 1
        fi
        for (( i = 0; i < STOP_RESPONSE_SEC * 5; i++ )); do
            res="$(stop_result_value finished_at || true)"
            [[ -n "${res}" && "${res}" != "${before_finished}" ]] && break
            sleep 0.2
        done
        res="$(stop_result_value finished_at || true)"
        if [[ -z "${res}" || "${res}" == "${before_finished}" ]]; then
            if supervisor_alive; then
                CLEANUP_NOTES+=("監視プロセス（PID ${S_SUP_PID}）が停止依頼・SIGTERM に応答しません")
                return 1
            fi
            return 3
        fi
    fi
    res="$(stop_result_value result || true)"
    log "監視プロセスの停止結果: ${res:-不明}（停止: $(stop_result_value stopped || echo '?')、終了しない: $(stop_result_value not_exited || echo '?')、識別できない: $(stop_result_value unidentified || echo '?')）"
    # 監視プロセス自身の終了を確認する
    for (( i = 0; i < TERM_WAIT_SEC * 5; i++ )); do
        supervisor_alive || break
        sleep 0.2
    done
    if supervisor_alive; then
        CLEANUP_NOTES+=("監視プロセス（PID ${S_SUP_PID}）が停止結果を書いた後も終了しません")
        return 1
    fi
    [[ "${res}" == complete ]] || return 1
    return 0
}

# 復旧セッションの後片付け。0: 完了 / 1: 未完了（cleanup_pending）
cleanup_session() {
    CURRENT_STEP="後片付け"
    section "後片付け（セッション ${S_SESSION_ID}）"
    local rc=0 sup_rc=0 line holders refs unver cons result
    local -a args expect=()
    mapfile -t args < <(sup_args)
    CLEANUP_NOTES=()
    if [[ -n "${S_ISO}" && ( -e "${S_ISO}" || -L "${S_ISO}" ) ]]; then
        if [[ -L "${S_ISO}" ]] || ! iso_path_ok "${S_ISO}"; then
            CLEANUP_NOTES+=("隔離ディレクトリが想定と異なります（シンボリックリンク・形式）: ${S_ISO}")
            return 1
        fi
    fi
    # 監視プロセスの起動が記録されている場合、追跡記録（supervisor/tracked）がなければ完了としない
    [[ "${S_SUP_LAUNCHED}" != no ]] && expect=(--expect-tracked)
    if [[ "${S_SUP_LAUNCHED}" != no && -n "${S_ISO}" && ! -d "${S_ISO}" ]]; then
        CLEANUP_NOTES+=("監視プロセスの起動を記録していますが、隔離ディレクトリ（追跡記録を含む）がありません。停止対象がないことを確認できません: ${S_ISO}")
        return 1
    fi
    if [[ -n "${S_SUP_PID}" ]]; then
        request_supervisor_stop || sup_rc=$?
        if (( sup_rc == 1 )); then
            # 監視プロセスを識別できない・応答しない場合、そのプロセスが管理している追跡プロセスには触れない
            if ! supervisor_alive && [[ "$(helper_value supervisor || true)" == gone ]]; then
                sup_rc=3
            else
                return 1
            fi
        fi
    elif [[ "${S_SUP_LAUNCHED}" != no ]]; then
        CLEANUP_NOTES+=("監視プロセスの起動を記録していますが、識別情報（PID・starttime）の記録がないため、停止対象がないことを確認できません")
        return 1
    elif [[ -n "${S_ISO}" && ( -e "${S_ISO}/supervisor/self" || -e "${S_ISO}/supervisor/tracked" ) ]]; then
        CLEANUP_NOTES+=("監視プロセスの起動記録が状態ファイルにないため、識別できません（${S_ISO}/supervisor を確認してください）")
        return 1
    fi
    # 追跡記録に基づく停止（監視プロセスが消失した場合）と、全追跡プロセスの終了・記録の整合性の確認
    if [[ -n "${S_ISO}" && -d "${S_ISO}" ]]; then
        if (( sup_rc == 3 )); then
            log "監視プロセスがないため、追跡記録に基づいて識別情報を再確認し、SIGTERM で停止します（識別できないプロセスにはシグナルを送りません）"
            rc=0; helper_capture stop-tracked --iso "${S_ISO}" "${args[@]}" "${expect[@]+"${expect[@]}"}" \
                --term-wait "${TERM_WAIT_SEC}" || rc=$?
            while IFS= read -r line; do [[ -n "${line}" ]] && log "  ${line//$'\t'/ }"; done <<<"${HELPER_OUT}"
        fi
        rc=0; helper_capture stop-tracked --iso "${S_ISO}" "${args[@]}" "${expect[@]+"${expect[@]}"}" --check-only || rc=$?
        cons="$(helper_value consistency || true)"
        result="$(helper_value result || true)"
        while IFS= read -r line; do
            if [[ "${line}" == proc$'\t'* && "${line}" != *$'\t'exited ]]; then
                line="${line#proc$'\t'}"
                CLEANUP_NOTES+=("終了を確認できないプロセス: ${line//$'\t'/ }")
            fi
        done <<<"${HELPER_OUT}"
        case "$(helper_value tracked || true)" in
            absent) [[ "${S_SUP_LAUNCHED}" != no ]] && CLEANUP_NOTES+=("監視プロセスの起動を記録していますが、追跡記録（supervisor/tracked）がありません。停止対象がなかったことを確認できません") ;;
            invalid*) CLEANUP_NOTES+=("追跡記録（supervisor/tracked）が不正です（$(helper_value tracked | cut -f2- || true)）") ;;
            unverified*) CLEANUP_NOTES+=("追跡記録を確認できません（boot_id 不一致）") ;;
        esac
        [[ "${cons}" == mismatch* ]] && CLEANUP_NOTES+=("追跡記録と停止結果（stop-result）・状態ファイルが整合しません（${cons//$'\t'/ }）")
        [[ "${cons}" == unverified* ]] && report_iso_refs
        if (( rc != 0 )) || [[ "${result}" != complete ]]; then
            return 1
        fi
        case "${cons}" in
            ok*) ;;
            not_started)
                if [[ "${S_SUP_LAUNCHED}" != no ]]; then
                    CLEANUP_NOTES+=("監視プロセスの起動記録と追跡記録の確認結果が一致しません"); return 1
                fi ;;
            *) CLEANUP_NOTES+=("追跡記録の整合性を確認できません（${cons:-結果なし}）"); return 1 ;;
        esac
        inspect_session || true
        holders="$(helper_value socket_holders || echo '?')"
        if [[ "${holders}" != "-" ]]; then
            CLEANUP_NOTES+=("隔離ディレクトリ内のソケットを使用しているプロセスがあります（PID ${holders}）")
            return 1
        fi
        if [[ "$(helper_value iso_sockets || echo '?')" != 0 ]]; then
            CLEANUP_NOTES+=("隔離ディレクトリ内に bind されたままの UNIX ソケットがあります（$(helper_value iso_sockets || echo '?') 個。保持しているプロセスを確認できません）")
            return 1
        fi
        refs="$(helper_value iso_refs || echo '?')"
        unver="$(helper_value iso_unverified || echo '?')"
        report_iso_refs
        if [[ "${refs}" != "-" || "${unver}" != "-" ]]; then
            return 1
        fi
        while IFS= read -r line; do
            if [[ "${line}" == preexisting$'\t'* ]]; then
                line="${line#preexisting$'\t'}"
                log "開始前から存在したプロセス: ${line//$'\t'/ }"
            fi
        done <<<"${HELPER_OUT}"
    fi
    if ! safe_remove_iso "${S_ISO}"; then
        CLEANUP_NOTES+=("隔離ディレクトリを削除しませんでした: ${S_ISO}")
        return 1
    fi
    return 0
}

# inspect・stop-tracked の隔離ディレクトリへの関与の判定（iso_detail 行）を記録する。
#   ref・unverified は CLEANUP_NOTES に（削除しない）、warn は警告としてログに残す（削除を妨げない）
report_iso_refs() {
    local line kind pid cls comm start detail legacy=0
    while IFS= read -r line; do
        [[ "${line}" == iso_detail$'\t'* ]] || continue
        IFS=$'\t' read -r _ kind pid cls comm start detail <<<"${line}"
        case "${kind}" in
            ref) CLEANUP_NOTES+=("隔離ディレクトリを参照しているプロセスがあります: PID ${pid}（${comm}、starttime ${start}、${detail}）") ;;
            unverified)
                [[ "${cls}" == legacy_baseline ]] && legacy=1
                CLEANUP_NOTES+=("隔離ディレクトリを参照していないことを確認できないプロセスがあります: PID ${pid}（${comm}、starttime ${start}、${cls}、${detail}）") ;;
            warn) warn "読み取れない項目があるプロセスを、隔離環境に関与していないものとして扱います: PID ${pid}（${comm}、starttime ${start}、${cls}、${detail}）" ;;
        esac
    done <<<"${HELPER_OUT}"
    if (( legacy )); then
        CLEANUP_NOTES+=("開始前のプロセスの記録（baseline.json の procs）がない旧形式のセッションのため、読み取れないプロセスが開始前から存在したことを確認できません。手動での確認が必要です（README の「旧形式のセッションの手動確認」を参照）")
    fi
}

report_cleanup_pending() {
    local n
    for n in "${CLEANUP_NOTES[@]+"${CLEANUP_NOTES[@]}"}"; do err "後片付け: ${n}"; done
    err "後片付けが完了していません。隔離ディレクトリは残しています。SIGKILL は送っていません"
    err "内容を確認したうえで、scripts/restore_unity_license.sh cleanup を再実行してください（状態は scripts/restore_unity_license.sh status で確認できます）"
}

# prepare の途中で失敗・中断した場合の後片付け（10.3・6.8）
abort_prepare() {
    local status="$1"
    CURRENT_STEP="prepare の中断・失敗の後片付け"
    if (( PREP_STAGE == 1 )); then
        if safe_remove_iso "${S_ISO}"; then
            set_phase aborted "${status}" "${FAIL_REASON:-prepare_failed}"
        else
            set_phase cleanup_pending "${status}" "${FAIL_REASON:-prepare_failed}"
            report_cleanup_pending
        fi
    else
        if cleanup_session; then
            set_phase aborted "${status}" "${FAIL_REASON:-prepare_failed}"
            log "起動したプロセスを停止し、隔離ディレクトリを削除しました"
        else
            set_phase cleanup_pending "${status}" "${FAIL_REASON:-prepare_failed}"
            report_cleanup_pending
        fi
    fi
    PREP_STAGE=0
}

# ============================================================================
# prepare
# ============================================================================
start_supervisor() {
    CURRENT_STEP="監視プロセスの起動"
    section "監視プロセスの起動"
    local sup_log="${RUN_LOG_DIR}/supervisor.log" i self_pid self_start state reason python_real
    python_real="$(realpath -e -- "${PYTHON}" 2>/dev/null)" || fail "${EXIT_START}" "python3 の実体パスを取得できません: ${PYTHON}"
    : >"${sup_log}"; chmod 0600 -- "${sup_log}"
    # 起動する前に「起動した」ことを記録する（この後に中断しても、追跡記録の欠落を未起動と取り違えない）
    S_SUP_LAUNCHED=yes
    write_current_state || fail "${EXIT_PREREQ}" "状態ファイルを書き込めません: ${CURRENT_STATE}"
    # ロックのファイル記述子を引き継がない。監視プロセスは自身で setsid する
    "${PYTHON}" -I "${SUP_PY}" serve --iso "${S_ISO}" --session-id "${S_SESSION_ID}" --tools-dir "${TOOLS_DIR}" \
        --log-dir "${RUN_LOG_DIR}" --boot-id-file "${BOOT_ID_FILE}" --term-wait "${TERM_WAIT_SEC}" \
        --max-lifetime "${MAX_LIFETIME_SEC}" "${SUP_TEST_ARGS[@]+"${SUP_TEST_ARGS[@]}"}" \
        </dev/null >>"${sup_log}" 2>&1 8>&- 9>&- &
    S_SUP_PID=$!
    proc_identity "${S_SUP_PID}" || true
    S_SUP_START="${PI_START}"
    # exec の前に /proc/PID/exe を読むと bash を指すことがあるため、python3 の実体パスを期待値とし、
    # supervisor/self の出現後に、実際の実行ファイルと監視プロセス自身の記録の両方と一致することを確認する
    S_SUP_EXE="${python_real}"
    PREP_STAGE=2
    if [[ -z "${S_SUP_START}" || -z "${S_SUP_EXE}" ]]; then
        S_SUP_PID=""; S_SUP_START=""; S_SUP_EXE=""
        write_current_state || true
        FAIL_REASON=supervisor_identity_unavailable
        fail "${EXIT_START}" "監視プロセスの識別情報を取得できませんでした"
    fi
    write_current_state || fail "${EXIT_PREREQ}" "状態ファイルを書き込めません: ${CURRENT_STATE}"
    log "監視プロセス: PID ${S_SUP_PID}、starttime ${S_SUP_START}、実行ファイル ${S_SUP_EXE}（ログ ${sup_log}）"
    test_hook after_supervisor_launch
    # supervisor/self の出現（10 秒）と、記録との一致
    for (( i = 0; i < SELF_TIMEOUT_SEC * 10; i++ )); do
        [[ -f "${S_ISO}/supervisor/self" ]] && break
        sleep 0.1
    done
    self_pid="$(read_state_value "${S_ISO}/supervisor/self" pid 2>/dev/null)" || self_pid=""
    self_start="$(read_state_value "${S_ISO}/supervisor/self" starttime 2>/dev/null)" || self_start=""
    if [[ "${self_pid}" != "${S_SUP_PID}" || "${self_start}" != "${S_SUP_START}" \
          || "$(read_state_value "${S_ISO}/supervisor/self" session_id 2>/dev/null || true)" != "${S_SESSION_ID}" \
          || "$(read_state_value "${S_ISO}/supervisor/self" exe 2>/dev/null || true)" != "${S_SUP_EXE}" ]]; then
        FAIL_REASON=supervisor_not_confirmed
        fail "${EXIT_START}" "監視プロセスの起動を確認できませんでした（${SELF_TIMEOUT_SEC} 秒以内に supervisor/self が記録と一致しない）"
    fi
    # 生存していれば、実際の実行ファイルも確認する（起動に失敗して既に終了している場合は supervisor/self の記録で判断する）
    proc_identity "${S_SUP_PID}" || true
    if [[ "${PI_START}" == "${S_SUP_START}" && "${PI_STATE}" != Z \
          && "$(readlink -- "/proc/${S_SUP_PID}/exe" 2>/dev/null || true)" != "${S_SUP_EXE}" ]]; then
        FAIL_REASON=supervisor_not_confirmed
        fail "${EXIT_START}" "監視プロセスの実行ファイルが想定と異なります"
    fi
    log "監視プロセスの起動を確認しました"
    # D-Bus・キーリングの起動（監視プロセスが行う）
    for (( i = 0; i < READY_TIMEOUT_SEC * 10; i++ )); do
        state="$(read_state_value "${S_ISO}/supervisor/self" state 2>/dev/null || true)"
        [[ "${state}" == ready || "${state}" == failed || "${state}" == stopped || "${state}" == stop_incomplete ]] && break
        sleep 0.1
    done
    reason="$(read_state_value "${S_ISO}/supervisor/self" reason 2>/dev/null || true)"
    case "${state}" in
        ready) ;;
        failed|stopped|stop_incomplete)
            FAIL_REASON="${reason:-start_failed}"
            case "${reason}" in
                dbus_address_mismatch|keyring_control_mismatch|secrets_owner_mismatch)
                    # 起動はしたが、隔離された場所・所有者になっていない（隔離の失敗。6.8）
                    fail "${EXIT_ISOLATION}" "隔離を確認できないため停止します（理由: ${reason}、詳細は ${sup_log}）。既存のキーリング・D-Bus へのフォールバックは行いません" ;;
            esac
            fail "${EXIT_START}" "監視プロセスによる D-Bus・キーリングの起動に失敗しました（理由: ${reason:-不明}、詳細は ${sup_log}）" ;;
        *)
            FAIL_REASON=start_timeout
            fail "${EXIT_START}" "D-Bus・キーリングの起動を ${READY_TIMEOUT_SEC} 秒以内に確認できませんでした" ;;
    esac
    log "専用 D-Bus（PID $(read_state_value "${S_ISO}/supervisor/self" dbus_pid 2>/dev/null || echo '?')）・キーリング（PID $(read_state_value "${S_ISO}/supervisor/self" keyring_pid 2>/dev/null || echo '?')）が起動しました"
}

# 隔離の検証。$1: full / recheck。戻り値: 0 合格 / 1 不合格
verify_isolation() {
    local mode="$1" rc=0 line
    local -a extra=()
    [[ "${mode}" == recheck ]] && extra=(--recheck)
    helper_capture verify --iso "${S_ISO}" --session-id "${S_SESSION_ID}" --tools-dir "${TOOLS_DIR}" \
        --log-dir "${RUN_LOG_DIR}" "${extra[@]+"${extra[@]}"}" || rc=$?
    while IFS= read -r line; do
        [[ -n "${line}" ]] || continue
        case "${line}" in
            check$'\t'*$'\t'FAIL$'\t'*) err "  ${line//$'\t'/ }" ;;
            *) log "  ${line//$'\t'/ }" ;;
        esac
    done <<<"${HELPER_OUT}"
    return "${rc}"
}

# 同じ boot_id の prepared セッションを再利用できるか（監視プロセスの生存・識別一致・heartbeat・隔離の再確認）
try_reuse() {
    local age
    log "既存の復旧セッション ${S_SESSION_ID}（prepared）の再利用を確認します"
    inspect_session || return 1
    [[ "$(helper_value supervisor || true)" == alive ]] || { warn "監視プロセスが生存していないか、識別情報が一致しません"; return 1; }
    [[ "$(helper_value self || true)" == ok && "$(helper_value self_state || true)" == ready ]] \
        || { warn "監視プロセスの記録（supervisor/self）が一致しないか、ready ではありません"; return 1; }
    age="$(helper_value heartbeat_age || echo 999999)"
    if [[ ! "${age}" =~ ^[0-9]+$ ]] || (( age > HEARTBEAT_STALE_SEC )); then
        warn "監視プロセスの heartbeat が途絶えています（${age} 秒）"
        return 1
    fi
    verify_isolation recheck || { warn "隔離の再確認に失敗しました"; return 1; }
    return 0
}

cmd_prepare() {
    prerequisites
    CURRENT_STEP="既存の復旧セッションの確認"
    section "既存の復旧セッションの確認"
    load_state
    case "${STATE_STATUS}" in
        none) log "既存の復旧セッションはありません" ;;
        invalid) fail "${EXIT_PREREQ}" "状態ファイルが不正です（${STATE_ERROR}）: ${CURRENT_STATE}。内容を確認してください（自動では削除しません）" ;;
        boot_mismatch)
            warn "状態ファイルは VM 交換・再起動の前のものです（boot_id 不一致）。プロセスには何もせず、履歴に移します"
            archive_state "boot_id 不一致" || fail "${EXIT_PREREQ}" "状態ファイルを履歴に移せませんでした"
            reset_state_vars ;;
        ok)
            case "${S_PHASE}" in
                aborted|cleaned|verified)
                    log "以前の復旧セッション ${S_SESSION_ID} は ${S_PHASE} です"
                    archive_state "終了済みのセッション" || fail "${EXIT_PREREQ}" "状態ファイルを履歴に移せませんでした"
                    reset_state_vars ;;
                prepared)
                    if try_reuse; then
                        log "既存の復旧セッション ${S_SESSION_ID} を再利用します（隔離ディレクトリ ${S_ISO}）"
                        FINISHED=1
                        print_prepared
                        exit "${EXIT_OK}"
                    fi
                    fail "${EXIT_PREREQ}" "既存の復旧セッション ${S_SESSION_ID} を再利用できません。scripts/restore_unity_license.sh cleanup を実行してから、prepare をやり直してください" ;;
                *)
                    fail "${EXIT_PREREQ}" "復旧セッション ${S_SESSION_ID} が進行中です（状態: ${S_PHASE}）。scripts/restore_unity_license.sh status で確認し、cleanup を実行してください" ;;
            esac ;;
    esac

    CURRENT_STEP="実行中のプロセスの確認"
    section "実行中のプロセスの確認"
    init_process_rules
    scan_running_processes "$$" "${BASHPID}"
    local item
    for item in "${PROC_ALLOWED[@]+"${PROC_ALLOWED[@]}"}"; do log "許可: ${item}"; done
    if (( ${#PROC_BLOCKED[@]} > 0 )); then
        for item in "${PROC_BLOCKED[@]}"; do err "実行中: ${item}"; done
        fail "${EXIT_PREREQ}" "Blender・Unity 関連のプロセスが実行中です。終了してから実行してください（このスクリプトは終了させません）"
    fi
    log "Blender・Unity Editor は実行されていません"

    CURRENT_STEP="開始前の記録"
    section "開始前の記録（既存のキーリング・セッションバス・関連プロセス）"
    local baseline="${RUN_LOG_DIR}/baseline.json" line rc=0
    helper_capture baseline --out "${baseline}" --hatch-root "${HATCH_ROOT}" --tools-dir "${TOOLS_DIR}" || rc=$?
    (( rc == 0 )) || fail "${EXIT_START}" "開始前の記録に失敗しました（終了コード ${rc}）"
    while IFS= read -r line; do [[ -n "${line}" ]] && log "  ${line//$'\t'/ }"; done <<<"${HELPER_OUT}"

    ensure_packages

    CURRENT_STEP="必要なコマンドの確認"
    local t missing=()
    for t in "${REQUIRED_TOOLS[@]}"; do
        [[ -x "${TOOLS_DIR}/${t}" ]] || missing+=("${t}")
    done
    (( ${#missing[@]} == 0 )) || fail "${EXIT_START}" "必要なコマンドがありません: ${missing[*]}（パッケージ名を推測して導入しません）"

    CURRENT_STEP="隔離ディレクトリの作成"
    section "隔離ディレクトリの作成"
    S_SESSION_ID="$(random_hex 10)"
    S_BOOT_ID="${BOOT_ID}"
    S_CREATED_AT="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    S_LOG_DIR="${RUN_LOG_DIR}"
    S_LOGIN_ATTEMPTS=0
    S_SUP_LAUNCHED=no
    make_iso_dir
    S_PHASE=preparing
    write_current_state || fail "${EXIT_PREREQ}" "状態ファイルを書き込めません: ${CURRENT_STATE}"
    log "復旧セッション ID: ${S_SESSION_ID}"
    cp -- "${baseline}" "${S_ISO}/baseline.json"
    chmod 0600 -- "${S_ISO}/baseline.json"
    test_hook after_iso

    start_supervisor
    test_hook after_ready

    CURRENT_STEP="隔離の検証"
    section "隔離の検証（I1〜I8）"
    if ! verify_isolation full; then
        FAIL_REASON=isolation_failed
        err "隔離を確認できないため停止します（既存のキーリング・D-Bus へのフォールバックは行いません。I6・I7 で変化を検出した場合も、元に戻す操作は行いません）"
        err "手動対応: I6・I7 の場合は変化したファイル・所有者を確認してください。I1〜I5 の場合は gnome-keyring-daemon・dbus-daemon の版と対応オプションを確認してください"
        exit "${EXIT_ISOLATION}"
    fi
    test_hook after_verify
    PREP_STAGE=3
    set_phase prepared 0 ""
    FINISHED=1
    print_prepared
    exit "${EXIT_OK}"
}

print_prepared() {
    log "復旧セッションの準備が完了しました（セッション ${S_SESSION_ID}、状態 prepared）"
    log "状態の確認: scripts/restore_unity_license.sh status"
    log "後片付け:   scripts/restore_unity_license.sh cleanup"
    log "（login・activate・verify は未実装です。後続の STEP で追加します）"
}

# ============================================================================
# cleanup
# ============================================================================
leftover_iso_dirs() {
    local d
    for d in "${ISO_PARENT}/${ISO_PREFIX}"*; do
        [[ -e "${d}" || -L "${d}" ]] || continue
        [[ "${d}" == "${S_ISO}" ]] && continue
        printf '%s\n' "${d}"
    done
}

cmd_cleanup() {
    prerequisites
    CURRENT_STEP="状態の確認"
    load_state
    local d
    case "${STATE_STATUS}" in
        none)
            log "復旧セッションの記録はありません。後片付けの対象はありません"
            while IFS= read -r d; do
                [[ -n "${d}" ]] && warn "記録のない隔離ディレクトリがあります（安全を確認できないため削除しません。内容を確認してください）: ${d}"
            done < <(leftover_iso_dirs)
            FINISHED=1; exit "${EXIT_OK}" ;;
        invalid)
            fail "${EXIT_PREREQ}" "状態ファイルが不正です（${STATE_ERROR}）: ${CURRENT_STATE}。プロセス・ディレクトリには何もしません。内容を確認してください" ;;
        boot_mismatch)
            warn "状態ファイルは VM 交換・再起動の前のものです（boot_id 不一致）。プロセス・ディレクトリには何もせず、履歴に移します"
            archive_state "boot_id 不一致" || fail "${EXIT_PREREQ}" "状態ファイルを履歴に移せませんでした"
            FINISHED=1; exit "${EXIT_OK}" ;;
    esac
    log "復旧セッション ${S_SESSION_ID}（状態 ${S_PHASE}）"
    if [[ "${S_PHASE}" == aborted || "${S_PHASE}" == cleaned || "${S_PHASE}" == verified ]] \
        && [[ -z "${S_ISO}" || ( ! -e "${S_ISO}" && ! -L "${S_ISO}" ) ]]; then
        log "後片付けは完了しています。対象はありません"
        FINISHED=1; exit "${EXIT_OK}"
    fi
    if cleanup_session; then
        local final=aborted
        [[ "${S_PHASE}" == activated || "${S_PHASE}" == cleaned || "${S_PHASE}" == verified ]] && final=cleaned
        [[ "${S_PHASE}" == verified ]] && final=verified
        set_phase "${final}" 0 ""
        log "後片付けが完了しました（状態 ${final}）。既存のキーリング・Unity のライセンスファイルは変更していません"
        FINISHED=1; exit "${EXIT_OK}"
    fi
    set_phase cleanup_pending "${EXIT_CLEANUP}" cleanup_incomplete
    report_cleanup_pending
    FINISHED=1; exit "${EXIT_CLEANUP}"
}

# ============================================================================
# status（読み取りのみ。ロック・ログ・状態ファイルを作成・変更しない）
# ============================================================================
say() { printf '%s\n' "$*"; }

cmd_status() {
    MAIN_LOG=""
    if ! read_boot_id; then
        say "ERROR: boot_id を読み取れません"
        FINISHED=1; exit "${EXIT_PREREQ}"
    fi
    load_state
    local d line need="no" age kind
    say "==================== Unity ライセンス復旧セッション ===================="
    case "${STATE_STATUS}" in
        none)
            say "復旧セッション : なし"
            while IFS= read -r d; do
                [[ -n "${d}" ]] && { say "記録のない隔離ディレクトリ: ${d}（内容を確認してください）"; need="要確認"; }
            done < <(leftover_iso_dirs)
            say "後片付けの要否 : ${need}"
            FINISHED=1; exit "${EXIT_OK}" ;;
        invalid)
            say "状態ファイル   : 不正（${STATE_ERROR}）: ${CURRENT_STATE}"
            say "後片付けの要否 : 要確認（状態ファイルの内容を確認してください）"
            FINISHED=1; exit "${EXIT_PREREQ}" ;;
        boot_mismatch)
            say "復旧セッション : ${S_SESSION_ID}（VM 交換・再起動の前の記録。boot_id 不一致）"
            say "状態           : ${S_PHASE}"
            say "後片付けの要否 : 記録の整理のみ（cleanup または prepare で履歴に移します。プロセスには何もしません）"
            FINISHED=1; exit "${EXIT_OK}" ;;
    esac
    say "復旧セッション : ${S_SESSION_ID}"
    say "状態           : ${S_PHASE}${S_REASON:+（${S_REASON}）}"
    say "boot_id        : 一致"
    say "作成           : ${S_CREATED_AT}"
    say "隔離ディレクトリ: ${S_ISO:-なし}"
    case "${S_PHASE}" in
        preparing|prepared|login_started|logged_in|activated|cleanup_pending) need="yes" ;;
    esac
    if [[ -n "${S_ISO}" ]]; then
        inspect_session || true
        say "  状態         : $(helper_value iso_dir || echo '?')"
        [[ "$(helper_value iso_dir || true)" != absent ]] && need="yes"
        if [[ -n "${S_SUP_PID}" ]]; then
            kind="$(helper_value supervisor || echo '?')"
            case "${kind}" in
                alive) say "監視プロセス   : 生存（PID ${S_SUP_PID}、識別情報一致）" ;;
                gone) say "監視プロセス   : 終了（PID ${S_SUP_PID}）" ;;
                *) say "監視プロセス   : 識別できません（PID ${S_SUP_PID}。シグナルは送りません）"; need="yes" ;;
            esac
        else
            say "監視プロセス   : 記録なし"
        fi
        if [[ "$(helper_value iso_dir || true)" != ok ]]; then
            say "後片付けの要否 : ${need}"
            say "========================================================================"
            FINISHED=1; exit "${EXIT_OK}"
        fi
        if helper_value self_state >/dev/null; then
            say "  記録         : $(helper_value self || echo '?')、状態 $(helper_value self_state || echo '?')$( r="$(helper_value self_reason || true)"; [[ -n "${r}" ]] && printf '（%s）' "${r}")"
        fi
        age="$(helper_value heartbeat_age || true)"
        if [[ "${age}" =~ ^[0-9]+$ ]]; then
            if (( age > HEARTBEAT_STALE_SEC )); then
                say "  heartbeat    : ${age} 秒前（途絶。${HEARTBEAT_STALE_SEC} 秒超）"
            else
                say "  heartbeat    : ${age} 秒前"
            fi
        else
            say "  heartbeat    : $(helper_value heartbeat || echo 'なし')"
        fi
        if helper_value stop_result >/dev/null || helper_value stop_reason >/dev/null; then
            say "  停止結果     : $(helper_value stop_result || echo '?')（理由 $(helper_value stop_reason || echo '?')、終了しない: $(helper_value stop_not_exited || echo '?')、識別できない: $(helper_value stop_unidentified || echo '?')）"
        fi
        say "追跡プロセス   : $(helper_value tracked || echo '?')"
        while IFS= read -r line; do
            if [[ "${line}" == proc$'\t'* ]]; then
                line="${line#proc$'\t'}"
                say "  PID ${line%%$'\t'*} ${line#*$'\t'}" | tr '\t' ' '
                [[ "${line}" == *$'\t'running || "${line}" == *$'\t'unidentified ]] && need="yes"
            fi
        done <<<"${HELPER_OUT}"
        say "隔離内ソケットの使用: $(helper_value socket_holders || echo '?')（bind されたまま: $(helper_value iso_sockets || echo '?')）"
        say "隔離ディレクトリの参照: $(helper_value iso_refs || echo '?')（参照を確認できない: $(helper_value iso_unverified || echo '?')、警告: $(helper_value iso_warn || echo '?')、開始前の記録: $(helper_value baseline || echo '?')）"
    fi
    say "後片付けの要否 : ${need}"
    say "========================================================================"
    FINISHED=1; exit "${EXIT_OK}"
}

# ============================================================================
# 引数
# ============================================================================
main() {
    if (( $# == 0 )); then
        usage >&2
        FINISHED=1; exit "${EXIT_ARGS}"
    fi
    case "$1" in
        -h|--help|help) usage; FINISHED=1; exit "${EXIT_OK}" ;;
        prepare|status|cleanup)
            SUBCOMMAND="$1"
            if (( $# > 1 )); then
                printf '%s\n' "[restore_unity_license] ERROR: ${1} は引数を取りません（--help で使い方を表示）" >&2
                FINISHED=1; exit "${EXIT_ARGS}"
            fi ;;
        login|login-wait|activate|verify|run)
            printf '%s\n' "[restore_unity_license] ERROR: ${1} は未実装です（後続の STEP で実装します）。現在使えるのは prepare・status・cleanup です" >&2
            FINISHED=1; exit "${EXIT_ARGS}" ;;
        *)
            printf '%s\n' "[restore_unity_license] ERROR: 不明なサブコマンドです（--help で使い方を表示）" >&2
            FINISHED=1; exit "${EXIT_ARGS}" ;;
    esac
    case "${SUBCOMMAND}" in
        prepare) cmd_prepare ;;
        status) cmd_status ;;
        cleanup) cmd_cleanup ;;
    esac
}

main "$@"
