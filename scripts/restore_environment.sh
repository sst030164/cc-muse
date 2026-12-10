#!/usr/bin/env bash
# shellcheck disable=SC2317  # trap から呼ばれる関数を到達不能と誤検知するため
# Muse の実行環境の確認と Unity ライセンスの判定（VM 交換後・ライセンスエラー時用）。
#
# 使い方:
#   scripts/restore_environment.sh [--check-only] [--skip-network] [--skip-unity] [-h|--help]
#
#   --check-only    確認だけを行う（パッケージの導入・認証・プロセスの終了・設定の変更をしない）
#   --skip-network  GitHub への接続確認（git ls-remote）を省略する。SSH・Git の設定ファイルの確認は行う
#   --skip-unity    Unity Editor によるライセンス確認を省略する（ライセンスは「未確認」として記録する）
#   -h, --help      使い方を表示する
#
# 現時点ではライセンスの復旧（restore_unity_license.sh）は未実装のため、--check-only の有無に
# かかわらず、ライセンスが無効なら復旧を行わずに終了コード 74 で停止する。
#
# 処理順序:
#   1. 前提確認（必要コマンド、ログ・状態ディレクトリ、多重起動・run_pipeline.sh 実行中の確認）
#   2. 実行環境の確認（OS、machine-id、boot_id、永続領域、ディスク、Blender、Unity、unity-run、メモリ など）
#   3. Git・SSH・GitHub 接続の確認（読み取りのみ。失敗は WARN）
#   4. 実行中の Blender・Unity 関連プロセスの確認（終了させない）
#   5. ライセンス確認（固定パスの最小プロジェクトで unity-run を起動し、有効・無効・判定不能を判定）
#   6. 結果サマリー・状態ファイルの記録
#
# 終了コード:
#   0        環境に問題がなく、ライセンスが有効（--skip-unity の場合はライセンス未確認）
#   2        引数が不正
#   70       前提確認の失敗（ロック取得不可、run_pipeline.sh 実行中、ログ・状態ディレクトリを作れない、想定外のエラー）
#   71       環境確認の失敗（OS・ツール・バージョン・ディスク・永続領域・ライセンス確認用プロジェクト）
#   73       Blender・Unity Editor・判別できない Unity 関連プロセスが実行中
#   74       ライセンス無効（終了コード 198 またはログのライセンスエラー）
#   75       ライセンス判定不能（タイムアウト、198 以外の失敗、ログなし）
#   130/143  SIGINT / SIGTERM による中断

set -Eeuo pipefail
umask 077

SCRIPT_PATH="$(realpath -e -- "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname -- "${SCRIPT_PATH}")"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=scripts/lib/process_check.sh
source "${SCRIPT_DIR}/lib/process_check.sh"
# shellcheck source=scripts/lib/license_probe.sh
source "${SCRIPT_DIR}/lib/license_probe.sh"

# ============================================================================
# 定数
# ============================================================================
readonly LOG_PREFIX="restore_environment"
readonly UNITY_VERSION="6000.3.10f1"
readonly BLENDER_VERSION="4.5.17"
readonly UNITY_CLI_VERSION="1.3.0"
# unity-run の既知の内容（docs/environment.md「実行ラッパー（unity-run）」）。表示・比較のみで変更しない
# shellcheck disable=SC2016
readonly UNITY_RUN_LINE='exec setpriv --reuid 0 --regid 65534 --clear-groups /home/hatch/bin/unity "$@"'

readonly EXIT_OK=0
readonly EXIT_ARGS=2
readonly EXIT_PREREQ=70
readonly EXIT_ENV=71
readonly EXIT_PROCESS=73
readonly EXIT_LICENSE_INVALID=74
readonly EXIT_LICENSE_UNKNOWN=75

MEM_WARN_MIB=600
PROBE_TIMEOUT_SEC=600
VERSION_TIMEOUT_SEC=60
GIT_TIMEOUT_SEC=60
KILL_GRACE_SEC=15

# ============================================================================
# テスト用のルート（テストでのみ使う）
#   CC_MUSE_RESTORE_TEST_ROOT に、目印ファイル .cc-muse-restore-test-root を置いたディレクトリを指定すると、
#   /home/hatch・/proc・/etc・/var の読み取り先をその配下に置き換える。実環境では指定しない。
# ============================================================================
TEST_ROOT=""
if [[ -n "${CC_MUSE_RESTORE_TEST_ROOT:-}" ]]; then
    _tr="${CC_MUSE_RESTORE_TEST_ROOT}"
    if [[ "${_tr}" != /* || "${_tr}" == "/" || ! -d "${_tr}" || -L "${_tr}" \
          || "$(realpath -e -- "${_tr}" 2>/dev/null)" != "${_tr}" \
          || ! -f "${_tr}/.cc-muse-restore-test-root" ]]; then
        printf '%s\n' "[restore_environment] ERROR: CC_MUSE_RESTORE_TEST_ROOT がテスト用のルートとして不正です" >&2
        exit "${EXIT_PREREQ}"
    fi
    TEST_ROOT="${_tr}"
    unset _tr
    _int_or_default() { if [[ "${1:-}" =~ ^[0-9]+$ ]] && (( $1 > 0 )); then echo "$1"; else echo "$2"; fi; }
    PROBE_TIMEOUT_SEC="$(_int_or_default "${CC_MUSE_RESTORE_TEST_PROBE_TIMEOUT:-}" "${PROBE_TIMEOUT_SEC}")"
    KILL_GRACE_SEC="$(_int_or_default "${CC_MUSE_RESTORE_TEST_KILL_GRACE:-}" "${KILL_GRACE_SEC}")"
    GIT_TIMEOUT_SEC="$(_int_or_default "${CC_MUSE_RESTORE_TEST_GIT_TIMEOUT:-}" "${GIT_TIMEOUT_SEC}")"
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
readonly OS_RELEASE_FILE="${TEST_ROOT}/etc/os-release"
readonly MACHINE_ID_FILE="${TEST_ROOT}/etc/machine-id"
readonly BOOT_ID_FILE="${PROC_ROOT}/sys/kernel/random/boot_id"
readonly MEMINFO_FILE="${PROC_ROOT}/meminfo"
readonly PROC_LOCKS_FILE="${PROC_ROOT}/locks"
readonly GIT_GLOBAL_EXPECTED="${TEST_ROOT}/var/lib/hatch/git/config"
readonly APT_LOCK_FILES=(
    "${TEST_ROOT}/var/lib/dpkg/lock-frontend"
    "${TEST_ROOT}/var/lib/dpkg/lock"
    "${TEST_ROOT}/var/lib/apt/lists/lock"
    "${TEST_ROOT}/var/cache/apt/archives/lock"
)

readonly BIN_DIR="${HATCH_ROOT}/bin"
readonly UNITY_RUN="${BIN_DIR}/unity-run"
readonly UNITY_LINK="${BIN_DIR}/unity"
readonly BLENDER_LINK="${BIN_DIR}/blender"
readonly UNITY_CLI_WRAPPER="${BIN_DIR}/unity-cli"
readonly UNITY_INSTALL_DIR="${HATCH_ROOT}/tools/unity/${UNITY_VERSION}"
readonly UNITY_EDITOR_BIN="${UNITY_INSTALL_DIR}/Editor/Unity"
readonly WEBGL_SUPPORT_DIR="${UNITY_INSTALL_DIR}/Editor/Data/PlaybackEngines/WebGLSupport"
readonly BLENDER_INSTALL_DIR="${HATCH_ROOT}/tools/blender/blender-${BLENDER_VERSION}-linux-x64"
readonly BLENDER_BIN_REAL="${BLENDER_INSTALL_DIR}/blender"
readonly UNITY_CLI_BIN="${HATCH_ROOT}/tools/unity-cli/bin/unity"
readonly REPO_DIR="${HATCH_ROOT}/workspace/repositories/cc-muse"
readonly SSH_CONFIG="${HATCH_ROOT}/.ssh/config"
readonly LOG_ROOT="${HATCH_ROOT}/workspace/logs/cc-muse"
readonly PIPELINE_LOCK="${LOG_ROOT}/pipeline/.run_pipeline.lock"
readonly STATE_DIR="${HATCH_ROOT}/workspace/state/cc-muse"
readonly RESTORE_LOCK="${STATE_DIR}/.restore.lock"
readonly STATUS_FILE="${STATE_DIR}/environment-status.tsv"
readonly HISTORY_FILE="${STATE_DIR}/machine-id-history.tsv"
readonly PROBE_TESTS_ROOT="${HATCH_ROOT}/workspace/tests/cc-muse"
readonly PROBE_DIR="${PROBE_TESTS_ROOT}/license-probe"

# ============================================================================
# 実行時の状態
# ============================================================================
CHECK_ONLY=0
SKIP_NETWORK=0
SKIP_UNITY=0
RUN_ID="$(date +%Y%m%d_%H%M%S)_$$"
RUN_LOG_DIR=""
MAIN_LOG=""
SUMMARY_FILE=""
START_EPOCH="$(date +%s)"
STATE_LOCKED=0
FINISHED=0
INTERRUPTED=""
CURRENT_STEP="初期化"
GIT_TMP=""
MACHINE_ID=""
PREV_MACHINE_ID=""
MACHINE_ID_CHANGE="unknown"   # changed / unchanged / first / unknown
BOOT_ID=""
LICENSE_STATE="not_run"       # valid / invalid / undeterminable / unchecked / not_run / interrupted
NOTES=()

usage() { sed -n '3,32p' "${SCRIPT_PATH}" | sed 's/^# \{0,1\}//'; }

add_note() { NOTES+=("$*"); }

# ============================================================================
# 終了処理
# ============================================================================
exit_meaning() {
    case "$1" in
        0) echo "環境に問題はありません" ;;
        2) echo "引数が不正" ;;
        70) echo "前提確認の失敗" ;;
        71) echo "環境確認の失敗" ;;
        73) echo "Blender・Unity 関連プロセスが実行中" ;;
        74) echo "Unity のライセンスが無効" ;;
        75) echo "Unity のライセンスを判定できません" ;;
        130) echo "SIGINT による中断" ;;
        143) echo "SIGTERM による中断" ;;
        *) echo "不明" ;;
    esac
}

license_label() {
    case "$1" in
        valid) echo "有効" ;;
        invalid) echo "無効" ;;
        undeterminable) echo "判定不能" ;;
        unchecked) echo "未確認（--skip-unity）" ;;
        interrupted) echo "中断（判定なし）" ;;
        *) echo "未実施" ;;
    esac
}

machine_id_label() {
    case "${MACHINE_ID_CHANGE}" in
        changed) echo "前回（$(short_hash "${PREV_MACHINE_ID}")）から変化しています" ;;
        unchanged) echo "前回から変化していません" ;;
        first) echo "比較できる記録がありません（初回）" ;;
        *) echo "確認できません" ;;
    esac
}

print_summary() {
    local status="$1" row key st cat msg item
    [[ -n "${SUMMARY_FILE}" ]] || return 0
    {
        echo "==================== 環境確認・ライセンス判定サマリー ===================="
        echo "結果           : 終了コード ${status}（$(exit_meaning "${status}")）"
        echo "実行 ID        : ${RUN_ID}"
        echo "オプション     : check-only=${CHECK_ONLY} skip-network=${SKIP_NETWORK} skip-unity=${SKIP_UNITY}"
        echo "処理時間       : $(( $(date +%s) - START_EPOCH )) 秒"
        if [[ -n "${MACHINE_ID}" ]]; then
            echo "machine-id     : $(short_hash "${MACHINE_ID}")（SHA-256 の先頭 12 文字）、$(machine_id_label)"
        else
            echo "machine-id     : 読み取れません"
        fi
        echo "boot_id        : ${BOOT_ID:-読み取れません}"
        echo "Unity ライセンス: $(license_label "${LICENSE_STATE}")${LICENSE_DETAIL:+（${LICENSE_DETAIL}）}"
        if [[ -n "${PROBE_EXIT_CODE}" ]]; then
            echo "Unity 起動     : 終了コード ${PROBE_EXIT_CODE}、${LAST_DURATION} 秒、ピークメモリ $(fmt_mib "${LAST_PEAK_KIB}")、最小 MemAvailable $(fmt_mib "${LAST_MIN_AVAIL_KIB}")"
        fi
        echo
        echo "項目 | 結果 | 説明"
        for row in "${CHECK_ROWS[@]+"${CHECK_ROWS[@]}"}"; do
            IFS=$'\t' read -r key st cat msg <<<"${row}"
            : "${cat}"
            echo "${key} | ${st} | ${msg}"
        done
        for item in "${STOP_FAILURES[@]+"${STOP_FAILURES[@]}"}"; do
            echo "- 停止・確認できなかったプロセス: ${item}"
        done
        if (( ${#NOTES[@]} > 0 )); then
            echo
            for item in "${NOTES[@]}"; do echo "- ${item}"; done
        fi
        echo
        echo "ログ           : ${RUN_LOG_DIR}"
        echo "========================================================================"
    } >"${SUMMARY_FILE}" 2>/dev/null || return 0
    cat -- "${SUMMARY_FILE}"
    cat -- "${SUMMARY_FILE}" >>"${MAIN_LOG}" 2>/dev/null || true
}

# 状態ファイル（最新の結果）と machine-id の履歴を記録する。ロックを保持している場合だけ書く
write_state() {
    local status="$1" row key st cat msg
    (( STATE_LOCKED == 1 )) || return 0
    {
        printf 'updated_at\t%s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')"
        printf 'run_id\t%s\n' "${RUN_ID}"
        printf 'exit_code\t%s\n' "${status}"
        printf 'check_only\t%s\nskip_network\t%s\nskip_unity\t%s\n' "${CHECK_ONLY}" "${SKIP_NETWORK}" "${SKIP_UNITY}"
        printf 'boot_id\t%s\n' "$(sanitize_value "${BOOT_ID}")"
        printf 'machine_id\t%s\n' "$(sanitize_value "${MACHINE_ID}")"
        printf 'machine_id_change\t%s\n' "${MACHINE_ID_CHANGE}"
        printf 'license\t%s\n' "${LICENSE_STATE}"
        printf 'license_detail\t%s\n' "$(sanitize_value "${LICENSE_DETAIL}")"
        printf 'license_recovery\t%s\n' "not_implemented"
        printf 'unity_exit_code\t%s\n' "${PROBE_EXIT_CODE}"
        if [[ -n "${PROBE_EXIT_CODE}" ]]; then
            printf 'unity_duration_sec\t%s\nunity_peak_rss_kib\t%s\nunity_min_mem_available_kib\t%s\n' \
                "${LAST_DURATION}" "${LAST_PEAK_KIB}" "${LAST_MIN_AVAIL_KIB}"
        fi
        printf 'process_stop_failures\t%s\n' "${#STOP_FAILURES[@]}"
        printf 'warn_count\t%s\nng_env_count\t%s\nng_process_count\t%s\n' "${CHECK_WARN}" "${CHECK_NG_ENV}" "${CHECK_NG_PROC}"
        for row in "${CHECK_ROWS[@]+"${CHECK_ROWS[@]}"}"; do
            IFS=$'\t' read -r key st cat msg <<<"${row}"
            : "${cat}"
            printf 'check.%s\t%s\n' "${key}" "${st}"
            printf 'check_message.%s\t%s\n' "${key}" "${msg}"
        done
    } | write_state_file "${STATUS_FILE}" || err "状態ファイルを書き込めませんでした: ${STATUS_FILE}"

    if [[ -n "${MACHINE_ID}" ]]; then
        if [[ -L "${HISTORY_FILE}" ]] || { [[ -e "${HISTORY_FILE}" ]] && [[ ! -f "${HISTORY_FILE}" ]]; }; then
            err "machine-id の履歴が通常のファイルではないため追記しません: ${HISTORY_FILE}"
        else
            if [[ ! -e "${HISTORY_FILE}" ]]; then
                printf '# time\tmachine_id\tboot_id\tlicense\trecovery\trun_id\n' >"${HISTORY_FILE}"
            fi
            chmod 0600 -- "${HISTORY_FILE}" 2>/dev/null || true
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$(sanitize_value "${MACHINE_ID}")" \
                "$(sanitize_value "${BOOT_ID}")" "${LICENSE_STATE}" "none" "${RUN_ID}" >>"${HISTORY_FILE}" \
                || err "machine-id の履歴に追記できませんでした: ${HISTORY_FILE}"
        fi
    fi
}

# 結果を記録して終了する
finish() {
    local status="$1"
    FINISHED=1
    print_summary "${status}"
    write_state "${status}"
    exit "${status}"
}

on_signal() {
    local signal="$1" code="$2"
    trap '' INT TERM   # 後片付けの間は、重ねて届いたシグナルで中断しない
    INTERRUPTED="${signal}"
    err "${signal} を受信したため中断します（実行中のステップ: ${CURRENT_STEP}）"
    exit "${code}"
}

on_err() {
    local status="$1" line="$2"
    # コマンドの内容は出力しない（引数に秘密情報が含まれる可能性を避ける）
    err "想定外のエラー: ${BASH_SOURCE[1]##*/}:${line}（終了コード ${status}）"
}

on_exit() {
    local status="$?"
    trap - ERR
    trap '' INT TERM   # 後片付けの間は、重ねて届いたシグナルで中断しない
    set +e
    # 起動したプロセスグループと作成途中のものだけを片付ける（既存のプロセスには触れない）
    stop_child
    cleanup_probe_staging
    cleanup_state_tmp
    if [[ -n "${GIT_TMP}" && -f "${GIT_TMP}" ]]; then rm -f -- "${GIT_TMP}"; fi
    if (( FINISHED == 0 )); then
        case "${status}" in
            0|2|70|71|73|74|75|130|143) ;;
            *) err "想定外の終了（終了コード ${status}）のため、終了コード ${EXIT_PREREQ} とします"; status="${EXIT_PREREQ}" ;;
        esac
        if [[ "${LICENSE_STATE}" == running ]]; then
            LICENSE_STATE=interrupted
            LICENSE_DETAIL="ライセンス確認の途中で終了しました（起動したプロセスグループは停止済み）"
        elif [[ "${LICENSE_STATE}" == not_run && -n "${INTERRUPTED}" ]]; then
            LICENSE_STATE=interrupted
        fi
        add_note "処理は完了していません（ステップ: ${CURRENT_STEP}）"
        print_summary "${status}"
        write_state "${status}"
    fi
    exit "${status}"
}

trap 'on_err "$?" "${LINENO}"' ERR
trap 'on_signal SIGINT 130' INT
trap 'on_signal SIGTERM 143' TERM
trap on_exit EXIT

# ============================================================================
# 1. 前提確認
# ============================================================================
parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            --check-only) CHECK_ONLY=1 ;;
            --skip-network) SKIP_NETWORK=1 ;;
            --skip-unity) SKIP_UNITY=1 ;;
            -h|--help) usage; FINISHED=1; exit "${EXIT_OK}" ;;
            *)
                printf '%s\n' "[restore_environment] ERROR: 不明な引数です（--help で使い方を表示）" >&2
                FINISHED=1
                exit "${EXIT_ARGS}" ;;
        esac
        shift
    done
}

prereq_fail() {
    err "$*"
    exit "${EXIT_PREREQ}"
}

step_prerequisites() {
    CURRENT_STEP="1. 前提確認"
    local cmd missing=()
    for cmd in awk cat chmod cut date df dirname flock git grep head id mkdir mktemp mv ps readlink realpath rm \
               sed setsid sha256sum sleep stat sync tr uname; do
        command -v "${cmd}" >/dev/null 2>&1 || missing+=("${cmd}")
    done
    if (( ${#missing[@]} > 0 )); then
        FINISHED=1
        printf '%s\n' "[restore_environment] ERROR: 必要なコマンドがありません: ${missing[*]}" >&2
        exit "${EXIT_PREREQ}"
    fi

    # ログディレクトリ（呼び出しごと。0700）
    if [[ ! -d "${HATCH_ROOT}" ]]; then
        FINISHED=1
        printf '%s\n' "[restore_environment] ERROR: 永続領域がありません: ${HATCH_ROOT}" >&2
        exit "${EXIT_ENV}"
    fi
    local d
    for d in "${HATCH_ROOT}/workspace" "${HATCH_ROOT}/workspace/logs" "${LOG_ROOT}" "${HATCH_ROOT}/workspace/state"; do
        if [[ -L "${d}" ]]; then
            FINISHED=1
            printf '%s\n' "[restore_environment] ERROR: シンボリックリンクのため使用しません: ${d}" >&2
            exit "${EXIT_PREREQ}"
        fi
    done
    if ! mkdir -p -- "${LOG_ROOT}" 2>/dev/null || ! ensure_private_dir "${LOG_ROOT}/restore" \
        || ! ensure_private_dir "${LOG_ROOT}/restore/${RUN_ID}"; then
        FINISHED=1
        printf '%s\n' "[restore_environment] ERROR: ログディレクトリを作成できません: ${LOG_ROOT}/restore/${RUN_ID}" >&2
        exit "${EXIT_PREREQ}"
    fi
    RUN_LOG_DIR="${LOG_ROOT}/restore/${RUN_ID}"
    MAIN_LOG="${RUN_LOG_DIR}/restore.log"
    SUMMARY_FILE="${RUN_LOG_DIR}/summary.txt"
    : >"${MAIN_LOG}"; chmod 0600 -- "${MAIN_LOG}"

    section "${CURRENT_STEP}"
    log "ログ: ${RUN_LOG_DIR}"
    [[ -z "${TEST_ROOT}" ]] || warn "テスト用のルートで実行しています: ${TEST_ROOT}"
    (( CHECK_ONLY == 1 )) && log "--check-only: 確認だけを行います（パッケージの導入・認証・プロセスの終了・設定の変更は行いません）"
    if (( CHECK_ONLY == 0 )); then
        log "ライセンスの復旧（restore_unity_license.sh）は未実装のため、確認と判定だけを行います"
    fi

    # 状態ディレクトリと多重起動の防止
    mkdir -p -- "${HATCH_ROOT}/workspace/state" 2>/dev/null || prereq_fail "状態ディレクトリを作成できません: ${STATE_DIR}"
    ensure_private_dir "${STATE_DIR}" || prereq_fail "状態ディレクトリを使用できません: ${STATE_DIR}"
    [[ ! -L "${RESTORE_LOCK}" ]] || prereq_fail "ロックファイルがシンボリックリンクです: ${RESTORE_LOCK}"
    exec 8>>"${RESTORE_LOCK}"
    flock -n 8 || prereq_fail "別の restore_environment.sh（または復旧処理）が実行中です（${RESTORE_LOCK}）"
    STATE_LOCKED=1
    log "ロックを取得しました: ${RESTORE_LOCK}"

    # パイプラインの実行中には確認しない（run_pipeline.sh のロックを非ブロッキングで取得する）
    mkdir -p -- "${LOG_ROOT}/pipeline" 2>/dev/null || prereq_fail "ディレクトリを作成できません: ${LOG_ROOT}/pipeline"
    [[ ! -L "${PIPELINE_LOCK}" ]] || prereq_fail "ロックファイルがシンボリックリンクです: ${PIPELINE_LOCK}"
    exec 9>>"${PIPELINE_LOCK}"
    flock -n 9 || prereq_fail "run_pipeline.sh が実行中です。終了してから実行してください"
    log "run_pipeline.sh は実行中ではありません（ロックを保持します）"
    test_hook after_lock
}

# ============================================================================
# 2. 実行環境の確認
# ============================================================================
os_release_value() {
    # $1: キー。値の引用符を外す（source しない）
    local line
    line="$(grep -m1 "^$1=" "${OS_RELEASE_FILE}" 2>/dev/null || true)"
    line="${line#*=}"; line="${line%\"}"; line="${line#\"}"
    printf '%s' "${line}"
}

check_os() {
    local id ver
    if [[ ! -r "${OS_RELEASE_FILE}" ]]; then
        record os NG env "${OS_RELEASE_FILE} を読み取れません"; return
    fi
    id="$(os_release_value ID)"; ver="$(os_release_value VERSION_ID)"
    if [[ "${id}" == ubuntu && "${ver}" == "24.04" ]]; then
        record os OK env "Ubuntu 24.04"
    else
        record os NG env "Ubuntu 24.04 ではありません（ID=${id} VERSION_ID=${ver}）"
    fi
}

check_arch() {
    local arch
    arch="$(uname -m)"
    if [[ "${arch}" == x86_64 ]]; then record arch OK env "x86_64"; else record arch NG env "x86_64 ではありません（${arch}）"; fi
}

check_machine_id() {
    local value=""
    if ! value="$(head -n 1 -- "${MACHINE_ID_FILE}" 2>/dev/null)" || [[ -z "${value}" ]]; then
        record machine_id WARN env "${MACHINE_ID_FILE} を読み取れません（ライセンスの判定には使いません）"
        return
    fi
    if [[ ! "${value}" =~ ^[0-9a-f]{32}$ ]]; then
        record machine_id WARN env "machine-id の形式が想定外です（ライセンスの判定には使いません）"
        return
    fi
    MACHINE_ID="${value}"

    # 前回の machine-id（履歴の最後の行）と比較する。ライセンスの判定には使わない
    local line="" t m rest
    if [[ -f "${HISTORY_FILE}" && ! -L "${HISTORY_FILE}" ]]; then
        line="$(grep -v '^#' -- "${HISTORY_FILE}" 2>/dev/null | tail -n 1 || true)"
    fi
    if [[ -z "${line}" ]]; then
        MACHINE_ID_CHANGE=first
    else
        IFS=$'\t' read -r t m rest <<<"${line}"
        : "${t}" "${rest}"
        PREV_MACHINE_ID="${m}"
        if [[ "${m}" == "${MACHINE_ID}" ]]; then MACHINE_ID_CHANGE=unchanged; else MACHINE_ID_CHANGE=changed; fi
    fi
    record machine_id OK env "$(short_hash "${MACHINE_ID}")（SHA-256 の先頭 12 文字）、$(machine_id_label)。ライセンスの判定には使いません"
    if [[ "${MACHINE_ID_CHANGE}" == changed ]]; then
        add_note "machine-id が前回の記録から変化しています（VM 交換の可能性）。ライセンスの有効・無効は Unity Editor の起動結果だけで判定します"
    fi
}

check_boot_id() {
    local value=""
    if value="$(head -n 1 -- "${BOOT_ID_FILE}" 2>/dev/null)" && [[ "${value}" =~ ^[0-9a-f-]{36}$ ]]; then
        BOOT_ID="${value}"
        record boot_id OK env "${BOOT_ID}"
    else
        record boot_id NG env "${BOOT_ID_FILE} を読み取れません"
    fi
}

check_user() {
    local uid
    uid="$(id -u)"
    if [[ "${uid}" == 0 ]]; then
        record user OK env "root"
    elif (( CHECK_ONLY == 1 )); then
        record user WARN env "root ではありません（uid ${uid}）。unity-run の実行に root が必要なため、ライセンス確認は失敗する可能性があります"
    else
        record user NG env "root で実行してください（uid ${uid}）"
    fi
}

check_persistent_area() {
    local missing=() d
    [[ -d "${HATCH_ROOT}" && -w "${HATCH_ROOT}" ]] || { record persistent_area NG env "${HATCH_ROOT} に書き込めません"; return; }
    for d in tools bin workspace; do
        [[ -d "${HATCH_ROOT}/${d}" ]] || missing+=("${HATCH_ROOT}/${d}")
    done
    if (( ${#missing[@]} > 0 )); then
        record persistent_area NG env "ディレクトリがありません: ${missing[*]}"
    else
        record persistent_area OK env "${HATCH_ROOT}（tools・bin・workspace あり）"
    fi
}

df_avail_kib() {
    df -Pk -- "$1" 2>/dev/null | awk 'NR == 2 {print $4}'
}

check_disk() {
    local hatch root tmp
    hatch="$(df_avail_kib "${HATCH_ROOT}")"
    if [[ ! "${hatch}" =~ ^[0-9]+$ ]]; then
        record disk_hatch NG env "${HATCH_ROOT} の空き容量を取得できません"
    elif (( hatch < 1024 * 1024 )); then
        record disk_hatch NG env "${HATCH_ROOT} の空き容量が 1 GiB 未満です（$(fmt_mib "${hatch}")）"
    elif (( hatch < 5 * 1024 * 1024 )); then
        record disk_hatch WARN env "${HATCH_ROOT} の空き容量が 5 GiB 未満です（$(fmt_mib "${hatch}")）"
    else
        record disk_hatch OK env "${HATCH_ROOT} の空き容量 $(fmt_mib "${hatch}")"
    fi
    root="$(df_avail_kib "${TEST_ROOT:-}/")"
    tmp="$(df_avail_kib "${TEST_ROOT}/tmp")"
    if [[ ! "${root}" =~ ^[0-9]+$ || ! "${tmp}" =~ ^[0-9]+$ ]]; then
        record disk_system WARN env "/ または /tmp の空き容量を取得できません"
    elif (( root < 500 * 1024 || tmp < 500 * 1024 )); then
        record disk_system WARN env "/ または /tmp の空き容量が 500 MiB 未満です（/: $(fmt_mib "${root}")、/tmp: $(fmt_mib "${tmp}")）"
    else
        record disk_system OK env "/: $(fmt_mib "${root}")、/tmp: $(fmt_mib "${tmp}")"
    fi
}

# 起動したプロセスを停止・確認できなかった場合は NG とする（ライセンス確認の Editor と並行させないため）
check_owned_stop() {
    if (( LAST_STOP_FAILED == 1 )); then
        record "owned_process_$(printf '%s' "$1" | tr -c '[:lower:]' '_')" NG env "$1 で起動したプロセスを停止・確認できませんでした（手動で確認してください）"
    fi
}

check_blender() {
    local real out first
    real="$(realpath -e -- "${BLENDER_LINK}" 2>/dev/null || true)"
    if [[ "${real}" != "${BLENDER_BIN_REAL}" || ! -x "${real}" ]]; then
        record blender NG env "${BLENDER_LINK} の実体が ${BLENDER_BIN_REAL} ではないか、実行できません（実体: ${real:-なし}）"
        return
    fi
    out="${RUN_LOG_DIR}/blender_version.log"
    run_supervised "${VERSION_TIMEOUT_SEC}" "${out}" "${BLENDER_LINK}" --version
    check_owned_stop "blender --version"
    first="$(grep -m1 '^Blender ' -- "${out}" 2>/dev/null || true)"
    if (( LAST_TIMED_OUT == 1 )); then
        record blender NG env "blender --version が ${VERSION_TIMEOUT_SEC} 秒以内に終了しませんでした"
    elif (( LAST_STATUS == 0 )) && [[ "${first}" =~ ^Blender\ 4\.5\.17([^0-9]|$) ]]; then
        record blender OK env "$(sanitize_value "${first}")"
    else
        record blender NG env "Blender ${BLENDER_VERSION} を確認できません（終了コード ${LAST_STATUS}、出力: $(sanitize_value "${first:-なし}")）"
    fi
}

check_unity_editor() {
    local real
    real="$(realpath -e -- "${UNITY_LINK}" 2>/dev/null || true)"
    if [[ "${real}" == "${UNITY_EDITOR_BIN}" && -x "${real}" ]]; then
        record unity_editor OK env "${UNITY_LINK} -> ${UNITY_EDITOR_BIN}"
    else
        record unity_editor NG env "${UNITY_LINK} の実体が ${UNITY_EDITOR_BIN} ではないか、実行できません（実体: ${real:-なし}）"
    fi
    if [[ -d "${WEBGL_SUPPORT_DIR}" ]]; then
        record webgl_support OK env "${WEBGL_SUPPORT_DIR}"
    else
        record webgl_support NG env "WebGL Build Support がありません: ${WEBGL_SUPPORT_DIR}"
    fi
}

check_unity_cli() {
    local out
    if [[ ! -x "${UNITY_CLI_WRAPPER}" || ! -x "${UNITY_CLI_BIN}" ]]; then
        record unity_cli WARN env "Unity CLI（${UNITY_CLI_WRAPPER}、${UNITY_CLI_BIN}）が見つからないか実行できません（ライセンス復旧に必要）"
        return
    fi
    out="${RUN_LOG_DIR}/.unity_cli_version.tmp"
    run_supervised "${VERSION_TIMEOUT_SEC}" "${out}" "${UNITY_CLI_WRAPPER}" --version
    check_owned_stop "unity-cli --version"
    # Unity CLI の出力はログに残さない（バージョンの一致だけを記録する）
    if (( LAST_TIMED_OUT == 0 && LAST_STATUS == 0 )) && grep -qF "${UNITY_CLI_VERSION}" -- "${out}" 2>/dev/null; then
        record unity_cli OK env "Unity CLI ${UNITY_CLI_VERSION}"
    else
        record unity_cli WARN env "Unity CLI のバージョン ${UNITY_CLI_VERSION} を確認できません（終了コード ${LAST_STATUS}）"
    fi
    rm -f -- "${out}"
}

check_unity_run() {
    if [[ ! -f "${UNITY_RUN}" || ! -x "${UNITY_RUN}" ]]; then
        record unity_run NG env "${UNITY_RUN} が見つからないか実行できません"
        return
    fi
    # シバン・空行・コメントを除いた内容が、既知の 1 行と完全に一致すること（変更はしない）。
    # 一致しない場合でも、ファイルの内容はログ・状態ファイル・画面に出力しない（秘密情報を含む可能性があるため）
    local lines
    lines="$(grep -v -e '^[[:space:]]*$' -e '^[[:space:]]*#' -- "${UNITY_RUN}" 2>/dev/null || true)"
    if [[ "${lines}" == "${UNITY_RUN_LINE}" ]]; then
        record unity_run OK env "内容が既知のものと一致"
    else
        record unity_run NG env "${UNITY_RUN} の内容が既知のもの（docs/environment.md「実行ラッパー（unity-run）」）と一致しません。内容はログに出力していません。ファイルを手動で確認してください（このスクリプトは変更しません）"
    fi
    lines=""
}

check_memory() {
    local avail
    avail="$(meminfo_kib MemAvailable)"
    if [[ ! "${avail}" =~ ^[0-9]+$ ]] || (( avail == 0 )); then
        record memory WARN env "MemAvailable を取得できません"
    elif (( avail / 1024 < MEM_WARN_MIB )); then
        record memory WARN env "MemAvailable が ${MEM_WARN_MIB} MiB 未満です（$(fmt_mib "${avail}")）。Unity の起動に失敗する可能性があります"
    else
        record memory OK env "MemAvailable $(fmt_mib "${avail}")"
    fi
}

check_keyring_tools() {
    local missing=() pkg cmd status
    for pkg in dbus-daemon gnome-keyring libsecret-tools; do
        status="$(dpkg-query -W -f='${db:Status-Abbrev}' "${pkg}" 2>/dev/null || true)"
        [[ "${status}" == "ii"* ]] || missing+=("パッケージ ${pkg}")
    done
    for cmd in dbus-daemon gnome-keyring-daemon secret-tool; do
        command -v "${cmd}" >/dev/null 2>&1 || missing+=("コマンド ${cmd}")
    done
    if (( ${#missing[@]} > 0 )); then
        record keyring_tools WARN env "ライセンス復旧に必要なものがありません: ${missing[*]}（この確認では導入しません）"
    else
        record keyring_tools OK env "dbus-daemon・gnome-keyring・libsecret-tools"
    fi
}

# apt のロックの状態（読み取りのみ。ロックを取得しない。設計書 7.2.1 の 2）
check_apt_state() {
    local held=() f inode dev major minor pid dir comm
    local -a fields
    local i
    for f in "${APT_LOCK_FILES[@]}"; do
        [[ -e "${f}" ]] || continue
        inode="$(stat -c '%i' -- "${f}" 2>/dev/null)" || continue
        dev="$(stat -c '%D' -- "${f}" 2>/dev/null)" || continue
        dev=$((16#${dev}))
        major=$(( (dev >> 8) & 0xfff )); minor=$(( (dev & 0xff) | ((dev >> 12) & 0xfff00) ))
        # /proc/locks の各行: "番号: [->] 種類 ... PID MAJ:MIN:INODE 開始 終了"（MAJ・MIN は 16 進数）
        while read -r -a fields; do
            for (( i = 1; i < ${#fields[@]}; i++ )); do
                if [[ "${fields[i]}" =~ ^([0-9a-f]+):([0-9a-f]+):([0-9]+)$ ]] \
                    && (( 16#${BASH_REMATCH[1]} == major && 16#${BASH_REMATCH[2]} == minor )) \
                    && [[ "${BASH_REMATCH[3]}" == "${inode}" ]]; then
                    pid="${fields[i-1]}"
                    held+=("${f##*/}（PID ${pid}）")
                fi
            done
        done < <(cat -- "${PROC_LOCKS_FILE}" 2>/dev/null || true)
    done
    for dir in "${PROC_ROOT}"/[0-9]*; do
        comm="$(cat -- "${dir}/comm" 2>/dev/null || true)"
        case "${comm}" in
            apt|apt-get|aptitude|dpkg|unattended-upgr|apt.systemd.dai) held+=("プロセス ${comm}（PID ${dir##*/}）") ;;
        esac
    done
    if (( ${#held[@]} > 0 )); then
        record apt_state WARN env "apt・dpkg が実行中です（プラットフォーム側の処理の可能性。この確認では何もしません）: ${held[*]}"
    else
        record apt_state OK env "apt・dpkg のロック・プロセスなし"
    fi
}

step_environment() {
    CURRENT_STEP="2. 実行環境の確認"
    section "${CURRENT_STEP}"
    check_os
    check_arch
    check_machine_id
    check_boot_id
    check_user
    check_persistent_area
    check_disk
    check_blender
    check_unity_editor
    check_unity_cli
    check_unity_run
    check_memory
    check_keyring_tools
    check_apt_state
}

# ============================================================================
# 3. Git・SSH・GitHub 接続の確認（読み取りのみ。設計書 9 章）
# ============================================================================
user_home() {
    local home
    home="$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6 || true)"
    printf '%s' "${home:-${HOME:-/root}}"
}

expand_tilde() {
    local p="$1" home
    # shellcheck disable=SC2088  # ssh -G が出力する文字どおりの "~/" を判定する
    if [[ "${p}" == "~/"* ]]; then
        home="$(user_home)"
        p="${home}/${p#\~/}"
    fi
    printf '%s' "${p}"
}

check_repository() {
    local branch dirty porcelain
    if [[ ! -d "${REPO_DIR}/.git" ]]; then
        record git_repository NG env "リポジトリがありません: ${REPO_DIR}"
        return 1
    fi
    branch="$(git -C "${REPO_DIR}" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
    # --no-optional-locks: 確認のためにインデックスを書き換えない
    if ! porcelain="$(git --no-optional-locks -C "${REPO_DIR}" status --porcelain 2>/dev/null)"; then
        record git_repository WARN git "git status を実行できません"
        return 0
    fi
    dirty="$(printf '%s' "${porcelain}" | grep -c . || true)"
    if [[ "${branch}" != main ]]; then
        record git_repository WARN git "main ブランチではありません（現在: ${branch}）"
    elif [[ "${dirty}" != 0 ]]; then
        record git_repository WARN git "作業ツリーに未コミットの変更があります（${dirty} 件。git status で確認してください）"
    else
        record git_repository OK git "main、作業ツリーはクリーン"
    fi
    return 0
}

check_ssh_files() {
    local uid mode g key path identity_ok=0 identity_found=() known_ok=0 kh
    uid="$(id -u)"
    if ! command -v ssh >/dev/null 2>&1; then
        record ssh_config WARN git "ssh コマンドがありません"
        return
    fi
    if [[ ! -f "${SSH_CONFIG}" ]]; then
        record ssh_config WARN git "${SSH_CONFIG} がありません"
        return
    fi
    mode="$(stat -c '%a' -- "${SSH_CONFIG}")"
    if [[ "$(stat -c '%u' -- "${SSH_CONFIG}")" != "${uid}" ]] || (( (8#${mode}) & 8#022 )); then
        record ssh_config WARN git "${SSH_CONFIG} の所有者が実行ユーザーでないか、グループ・その他に書き込み権限があります（モード ${mode}）"
    else
        record ssh_config OK git "${SSH_CONFIG}（モード ${mode}）"
    fi

    # ssh -G で解決した設定から、鍵と known_hosts のパスだけを取り出す（鍵の内容は読まない）
    g="$(ssh -G -F "${SSH_CONFIG}" github.com 2>/dev/null || true)"
    while read -r key path; do
        case "${key}" in
            identityfile)
                path="$(expand_tilde "${path}")"
                [[ -f "${path}" ]] || continue
                identity_found+=("${path}")
                mode="$(stat -c '%a' -- "${path}")"
                if [[ "$(stat -c '%u' -- "${path}")" == "${uid}" ]] && ! (( (8#${mode}) & 8#077 )); then
                    identity_ok=1
                fi ;;
        esac
    done <<<"${g}"
    if (( ${#identity_found[@]} == 0 )); then
        record ssh_key WARN git "ssh -G で解決した IdentityFile が見つかりません"
    elif (( identity_ok == 0 )); then
        record ssh_key WARN git "秘密鍵の所有者が実行ユーザーでないか、モードが 0600 より緩いです: ${identity_found[*]}"
    else
        record ssh_key OK git "秘密鍵のファイルあり（内容は読み取っていません）: ${identity_found[*]}"
    fi

    while read -r kh; do
        [[ -n "${kh}" ]] || continue
        kh="$(expand_tilde "${kh}")"
        [[ -f "${kh}" ]] || continue
        if ssh-keygen -F github.com -f "${kh}" >/dev/null 2>&1; then known_ok=1; break; fi
    done < <(awk '$1 == "userknownhostsfile" { for (i = 2; i <= NF; i++) print $i }' <<<"${g}")
    if (( known_ok == 1 )); then
        record ssh_known_hosts OK git "github.com の項目あり"
    else
        record ssh_known_hosts WARN git "known_hosts に github.com の項目がありません"
    fi
}

check_git_config() {
    local listing origins=() line origin rest kv user_items=() expected="file:${GIT_GLOBAL_EXPECTED}" o bad=()
    # 値は表示しない（user.* のみ表示する）
    listing="$(git config --global --show-origin --list 2>/dev/null || true)"
    if [[ -z "${listing}" ]]; then
        record git_global_config WARN git "Git の global 設定を読み取れません（${GIT_GLOBAL_EXPECTED} が使われていない可能性）"
    else
        while IFS=$'\t' read -r origin rest; do
            [[ -n "${origin}" ]] || continue
            [[ " ${origins[*]-} " == *" ${origin} "* ]] || origins+=("${origin}")
            kv="${rest}"
            [[ "${kv}" == user.* ]] && user_items+=("${kv}")
        done <<<"${listing}"
        for o in "${origins[@]}"; do
            [[ "${o}" == "${expected}" ]] || bad+=("${o}")
        done
        if (( ${#bad[@]} > 0 )); then
            record git_global_config WARN git "Git の global 設定の読み込み元が ${GIT_GLOBAL_EXPECTED} 以外です: ${bad[*]}"
        else
            record git_global_config OK git "${GIT_GLOBAL_EXPECTED}${user_items[*]:+（${user_items[*]}）}"
        fi
    fi
    if git -C "${REPO_DIR}" config --local --get core.sshCommand >/dev/null 2>&1; then
        record git_ssh_command OK git "リポジトリに core.sshCommand あり（値は表示しません）"
    else
        record git_ssh_command WARN git "リポジトリに core.sshCommand がありません（Muse ランタイムで除去された可能性。書き戻しません）"
    fi
}

check_github_connection() {
    local remote_sha local_sha reason
    if (( SKIP_NETWORK == 1 )); then
        record github SKIP git "--skip-network のため接続を確認していません"
        return
    fi
    if ! command -v ssh >/dev/null 2>&1; then
        record github WARN git "ssh コマンドがないため接続を確認できません"
        return
    fi
    GIT_TMP="${RUN_LOG_DIR}/.git_ls_remote.tmp"
    log "GitHub への接続を確認します（git ls-remote、読み取りのみ、最大 ${GIT_TIMEOUT_SEC} 秒）"
    # 既知のホスト鍵の追加・更新を行わない（StrictHostKeyChecking=yes、UpdateHostKeys=no）。対話もしない（BatchMode）
    run_supervised "${GIT_TIMEOUT_SEC}" "${GIT_TMP}" env \
        GIT_SSH_COMMAND="ssh -F ${SSH_CONFIG} -o BatchMode=yes -o StrictHostKeyChecking=yes -o UpdateHostKeys=no" \
        GIT_TERMINAL_PROMPT=0 \
        git -C "${REPO_DIR}" ls-remote origin refs/heads/main
    check_owned_stop "git ls-remote"
    remote_sha=""
    local sha ref
    while read -r sha ref; do
        if [[ "${ref}" == refs/heads/main && "${sha}" =~ ^[0-9a-f]{40}$ ]]; then remote_sha="${sha}"; break; fi
    done <"${GIT_TMP}"
    if (( LAST_TIMED_OUT == 1 )); then
        reason="タイムアウト（${GIT_TIMEOUT_SEC} 秒）"
    elif (( LAST_STATUS != 0 )) || [[ -z "${remote_sha}" ]]; then
        # 出力（URL を含み得る）はログに残さず、既知のメッセージで分類する
        if grep -q 'Permission denied' -- "${GIT_TMP}" 2>/dev/null; then reason="鍵が拒否されました（Permission denied）"
        elif grep -q 'Host key verification failed' -- "${GIT_TMP}" 2>/dev/null; then reason="ホスト鍵を確認できません（known_hosts）"
        elif grep -qi 'could not resolve' -- "${GIT_TMP}" 2>/dev/null; then reason="名前解決に失敗しました"
        else reason="終了コード ${LAST_STATUS}"
        fi
    fi
    rm -f -- "${GIT_TMP}"; GIT_TMP=""
    if [[ -n "${reason:-}" ]]; then
        record github WARN git "GitHub に接続できません: ${reason}（ライセンス確認は続行します）"
        add_note "GitHub への接続確認に失敗しました: ${reason}"
        return
    fi
    local_sha="$(git -C "${REPO_DIR}" rev-parse --verify -q refs/heads/main 2>/dev/null || true)"
    if [[ "${local_sha}" == "${remote_sha}" ]]; then
        record github OK git "接続成功。ローカルの main は origin の main（${remote_sha:0:7}）と一致"
    else
        record github WARN git "接続成功。ローカルの main（${local_sha:0:7}）が origin の main（${remote_sha:0:7}）と一致しません（git pull --ff-only が必要な可能性）"
    fi
}

step_git() {
    CURRENT_STEP="3. Git・SSH・GitHub の確認"
    section "${CURRENT_STEP}"
    if ! command -v git >/dev/null 2>&1; then
        record git_repository NG env "git コマンドがありません"
        return
    fi
    check_repository || return 0
    check_ssh_files
    check_git_config
    check_github_connection
}

# ============================================================================
# 4. 実行中のプロセスの確認（終了させない）
# ============================================================================
check_processes() {
    local item
    init_process_rules
    scan_running_processes "$$" "${BASHPID}"
    for item in "${PROC_ALLOWED[@]+"${PROC_ALLOWED[@]}"}"; do
        log "実行中のプロセスを許可します: ${item}"
    done
    if (( ${#PROC_BLOCKED[@]} > 0 )); then
        for item in "${PROC_BLOCKED[@]}"; do
            err "実行中のプロセス: ${item}"
        done
        record "processes$1" NG proc "Blender・Unity Editor、または判別できない Unity 関連プロセスが ${#PROC_BLOCKED[@]} 件実行中です（終了させていません。コマンドライン引数は記録していません）"
        return 1
    fi
    record "processes$1" OK proc "実行中の Blender・Unity Editor なし（許可したプロセス ${#PROC_ALLOWED[@]} 件）"
    return 0
}

step_processes() {
    CURRENT_STEP="4. 実行中のプロセスの確認"
    section "${CURRENT_STEP}"
    check_processes "" || true
    test_hook after_process_check
}

# ============================================================================
# 5. ライセンス確認
# ============================================================================
STEP_RC=0
step_license() {
    CURRENT_STEP="5. ライセンス確認"
    STEP_RC=0
    section "${CURRENT_STEP}"
    if (( SKIP_UNITY == 1 )); then
        LICENSE_STATE=unchecked
        LICENSE_DETAIL="--skip-unity のため Unity Editor を起動していません"
        record license SKIP license "${LICENSE_DETAIL}"
        return 0
    fi

    if ! prepare_probe_project; then
        record license_probe_project NG env "${PROBE_PREPARE_ERROR}"
        STEP_RC="${EXIT_ENV}"; return 0
    fi
    record license_probe_project OK env "${PROBE_DIR}"

    # 起動の直前にもう一度確認する（並列実行を避ける）
    if ! check_processes _before_probe; then
        STEP_RC="${EXIT_PROCESS}"; return 0
    fi
    test_hook before_probe

    LICENSE_STATE=running
    run_license_probe
    LICENSE_STATE="${LICENSE_RESULT}"
    case "${LICENSE_RESULT}" in
        valid)
            record license OK license "${LICENSE_DETAIL}" ;;
        invalid)
            record license NG license "${LICENSE_DETAIL}"
            STEP_RC="${EXIT_LICENSE_INVALID}" ;;
        *)
            record license NG license "${LICENSE_DETAIL}"
            STEP_RC="${EXIT_LICENSE_UNKNOWN}" ;;
    esac
}

guide_license_invalid() {
    err "Unity のライセンスが無効です（${LICENSE_DETAIL}）。"
    if [[ "${MACHINE_ID_CHANGE}" == changed ]]; then
        err "machine-id が前回の記録から変化しています（$(short_hash "${PREV_MACHINE_ID}") → $(short_hash "${MACHINE_ID}")）。VM 交換によりライセンスが無効化された可能性があります。"
    fi
    err "ライセンスの復旧処理（restore_unity_license.sh）はまだ実装されていないため、このスクリプトは復旧を行いません。"
    err "docs/environment.md「Unity ライセンス運用」に従い、Unity CLI による正規の手順で再認証してください（ブラウザでのユーザー操作が必要）。"
    err "machine-id の変更やライセンス認証の回避は行わないでください。再認証の後に、もう一度このスクリプトで確認してください:"
    err "  scripts/restore_environment.sh --check-only"
    add_note "ライセンスが無効です。復旧処理（restore_unity_license.sh）は未実装のため、正規の手順で手動で再認証してください（docs/environment.md「Unity ライセンス運用」）"
}

# ============================================================================
# メイン
# ============================================================================
main() {
    parse_args "$@"
    step_prerequisites
    step_environment
    step_git
    step_processes

    if (( CHECK_NG_ENV > 0 )); then
        add_note "環境確認で NG の項目があるため、ライセンス確認を行わずに停止しました"
        CURRENT_STEP="完了"
        finish "${EXIT_ENV}"
    fi
    if (( CHECK_NG_PROC > 0 )); then
        add_note "Blender・Unity 関連プロセスが実行中のため、ライセンス確認を行わずに停止しました。プロセスは終了させていません"
        CURRENT_STEP="完了"
        finish "${EXIT_PROCESS}"
    fi

    local rc
    step_license
    rc="${STEP_RC}"
    CURRENT_STEP="完了"
    case "${rc}" in
        0)
            if (( CHECK_WARN > 0 )); then add_note "WARN の項目が ${CHECK_WARN} 件あります（処理は継続しました）"; fi
            finish "${EXIT_OK}" ;;
        "${EXIT_LICENSE_INVALID}")
            guide_license_invalid
            finish "${EXIT_LICENSE_INVALID}" ;;
        "${EXIT_LICENSE_UNKNOWN}")
            err "Unity のライセンスを判定できませんでした（${LICENSE_DETAIL}）。ログ: ${PROBE_LOG}"
            add_note "ライセンスを判定できませんでした。Unity のログ（unity_license_probe.log）・メモリの状況を確認して再実行してください。machine-id の変化だけで無効とは判定していません"
            finish "${EXIT_LICENSE_UNKNOWN}" ;;
        *)
            finish "${rc}" ;;
    esac
}

main "$@"
