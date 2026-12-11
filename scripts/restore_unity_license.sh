#!/usr/bin/env bash
# shellcheck disable=SC2317  # trap から呼ばれる関数を到達不能と誤検知するため
# Unity ライセンス復旧（設計書 7 章）。専用 D-Bus・一時キーリングの隔離環境で Unity CLI による認証・有効化を行う。
#
# 使い方:
#   scripts/restore_unity_license.sh prepare        復旧セッションを準備する（パッケージ確認、隔離ディレクトリ、
#                                                   監視プロセス、専用 D-Bus・キーリングの起動、隔離の検証）
#   scripts/restore_unity_license.sh login --user-ready [--detach]
#                                                   サインイン URL を発行して表示する（ブラウザでサインインできる
#                                                   状態になってから実行する）。--detach は URL の表示後に終了する
#   scripts/restore_unity_license.sh login-wait     サインインの完了を待って判定する（別のシェルから実行してよい）
#   scripts/restore_unity_license.sh activate       Unity Personal ライセンスを有効化し、license status で確認する
#   scripts/restore_unity_license.sh cleanup        監視プロセスに停止を依頼し、復旧セッションで起動したプロセスだけを
#                                                   停止して、隔離ディレクトリを削除する（再実行可能）
#   scripts/restore_unity_license.sh verify         専用 D-Bus・キーリングなしで Unity Editor を起動し、ライセンスを確認する
#   scripts/restore_unity_license.sh run            対話モード（prepare → 準備完了の確認 → login → activate → cleanup → verify）
#   scripts/restore_unity_license.sh status         復旧セッションの状態を表示する（読み取りのみ。何も変更しない）
#   scripts/restore_unity_license.sh -h | --help
#
#   通常は scripts/restore_environment.sh（統一の入口）から呼び出される。その場合、restore_environment.sh は
#   自身が取得したロックを引き継ぐ内部用の引数 --lock-held-by-parent をサブコマンドの前に付ける（設計書 10.2）。
#   各サブコマンドを直接実行してもよい（その場合はこのスクリプトがロックを取得する）。
#
# 安全上の制約:
#   - Unity CLI（auth login・license activate・license status）はすべて監視プロセスの直接の子として起動する
#   - サインイン URL は端末（標準出力）にだけ表示し、ログ・状態ファイル・結果ファイルに書かない。トークン・認証コード・パスワードを記録しない
#   - HOME・既存の D-Bus・既存のキーリング・Unity の設定とライセンスファイルを変更しない
#   - キーリングのパスワードは監視プロセスのメモリ上でだけ生成・保持し、標準入力で渡す（引数・環境変数・ログ・状態ファイルに書かない）
#   - シグナルは pidfd でだけ送り、送る前に識別情報（PID・starttime・uid・exe・boot_id）を再確認する。SIGKILL は送らない
#     （例外: verify のライセンス確認で起動した Unity Editor のプロセスグループ。設計書 8.1）
#   - 開始前から存在したプロセス・他のセッションのプロセス・追跡外の認証ブローカーにはシグナルを送らない
#   - サインイン・有効化を自動で再試行しない。auth logout・license return を実行しない
#   - 隔離が成立しなければ停止する（既存のキーリング・セッションバスへのフォールバックはしない）
#
# 終了コード（設計書 11.2）:
#   0        成功（login --detach は URL を表示した時点で 0）
#   2        引数が不正
#   80       前提・順序の不正（root でない、ロック、パイプライン実行中、Blender・Unity が実行中、状態ファイルの不整合、
#            フェーズの順序違反、監視プロセスの識別不一致・heartbeat の途絶、run を端末以外から実行した）
#   81       パッケージ導入の失敗・タイムアウト
#   82       D-Bus・キーリング・監視プロセスの起動失敗
#   83       隔離の検証の失敗（I1〜I9。login・activate の直前の再確認を含む）。Unity CLI は起動していない
#   84       ユーザーの準備未完了、URL が出力されない、サインインの失敗・タイムアウト・中止、試行回数超過
#   85       license activate の失敗・タイムアウト（有効化上限の可能性を含む）
#   86       license status が Unity Personal / Assigned でない、または判定できない
#   87       verify: Unity Editor の起動確認でライセンス無効（198）
#   88       後片付けの未完了（識別できない・SIGTERM で終了しないプロセス、削除できないディレクトリ）。状態は cleanup_pending
#   89       ログインの結果不明（監視プロセスの消失、結果ファイルの欠落・不一致、heartbeat の途絶、期限超過）
#   90       verify: ライセンスを判定できない（タイムアウト、198 以外の失敗。設計書 11.2 への追加）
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
readonly EXIT_LOGIN=84
readonly EXIT_ACTIVATE=85
readonly EXIT_STATUS=86
readonly EXIT_VERIFY_INVALID=87
readonly EXIT_CLEANUP=88
readonly EXIT_LOGIN_UNKNOWN=89
readonly EXIT_VERIFY_UNKNOWN=90
readonly LOGIN_MAX_ATTEMPTS=3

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
USER_READY_TIMEOUT_SEC=1800    # run: ユーザーの準備完了の待機
URL_TIMEOUT_SEC=30             # URL の出現（監視プロセスが管理する）
LOGIN_TIMEOUT_SEC=330          # auth login（URL の発行から。監視プロセスが管理する）
LOGIN_WAIT_GRACE_SEC=30        # login-wait は期限 + この秒数まで待つ
ACTIVATE_TIMEOUT_SEC=120
STATUS_TIMEOUT_SEC=60
JOB_RESPONSE_SEC=15            # 監視プロセスがジョブの依頼に応答するまで
POLL_SEC=2                     # login-wait の結果ファイルの再読み込みの間隔
PROBE_TIMEOUT_SEC=600          # verify の Unity Editor 起動
KILL_GRACE_SEC=15   # common.sh の変数。verify の Unity Editor（スクリプトの直接の子プロセスグループ）だけに使う（設計書 8.1 の例外）

# ============================================================================
# テスト用のルート（テストでのみ使う）
#   CC_MUSE_RESTORE_TEST_ROOT に、目印ファイル .cc-muse-restore-test-root を置いたディレクトリを指定すると、
#   /home/hatch・/proc（プロセス一覧・ロック・boot_id）・/var・/tmp・/usr/bin の参照先をその配下に置き換え、
#   待ち時間を短縮できる。実環境では指定しない。
# ============================================================================
TEST_ROOT=""
SUP_TEST_ARGS=()
HELPER_TEST_ARGS=()
MY_UID="$(id -u)"
if [[ -n "${CC_MUSE_RESTORE_TEST_ROOT:-}" ]]; then
    _tr="${CC_MUSE_RESTORE_TEST_ROOT}"
    _tr_real="$(realpath -e -- "${_tr}" 2>/dev/null || true)"
    if [[ "${_tr}" != /* || "${_tr}" == "/" || ! -d "${_tr}" || -L "${_tr}" \
          || "${_tr_real}" != "${_tr}" \
          || ! -f "${_tr}/.cc-muse-restore-test-root" ]]; then
        printf '%s\n' "[restore_unity_license] ERROR: CC_MUSE_RESTORE_TEST_ROOT がテスト用のルートとして不正です" >&2
        exit "${EXIT_PREREQ}"
    fi
    TEST_ROOT="${_tr}"
    unset _tr _tr_real
    _num_or_default() { if [[ "${1:-}" =~ ^[0-9]+$ ]] && (( $1 > 0 )); then echo "$1"; else echo "$2"; fi; }
    APT_POLL_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_APT_POLL:-}" "${APT_POLL_SEC}")"
    APT_WAIT_MAX_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_APT_WAIT_MAX:-}" "${APT_WAIT_MAX_SEC}")"
    APT_TIMEOUT_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_APT_TIMEOUT:-}" "${APT_TIMEOUT_SEC}")"
    TERM_WAIT_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_TERM_WAIT:-}" "${TERM_WAIT_SEC}")"
    STOP_RESPONSE_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_STOP_RESPONSE:-}" "${STOP_RESPONSE_SEC}")"
    SELF_TIMEOUT_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_SELF_TIMEOUT:-}" "${SELF_TIMEOUT_SEC}")"
    READY_TIMEOUT_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_READY_TIMEOUT:-}" "${READY_TIMEOUT_SEC}")"
    MAX_LIFETIME_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_MAX_LIFETIME:-}" "${MAX_LIFETIME_SEC}")"
    USER_READY_TIMEOUT_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_USER_READY_TIMEOUT:-}" "${USER_READY_TIMEOUT_SEC}")"
    URL_TIMEOUT_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_URL_TIMEOUT:-}" "${URL_TIMEOUT_SEC}")"
    LOGIN_TIMEOUT_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_LOGIN_TIMEOUT:-}" "${LOGIN_TIMEOUT_SEC}")"
    LOGIN_WAIT_GRACE_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_LOGIN_GRACE:-}" "${LOGIN_WAIT_GRACE_SEC}")"
    ACTIVATE_TIMEOUT_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_ACTIVATE_TIMEOUT:-}" "${ACTIVATE_TIMEOUT_SEC}")"
    STATUS_TIMEOUT_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_STATUS_TIMEOUT:-}" "${STATUS_TIMEOUT_SEC}")"
    JOB_RESPONSE_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_JOB_RESPONSE:-}" "${JOB_RESPONSE_SEC}")"
    PROBE_TIMEOUT_SEC="$(_num_or_default "${CC_MUSE_RESTORE_TEST_PROBE_TIMEOUT:-}" "${PROBE_TIMEOUT_SEC}")"
    [[ -n "${CC_MUSE_RESTORE_TEST_FAST_POLL:-}" ]] && POLL_SEC=0.2
    # 監視プロセス・補助処理へのテスト用の指定（許可したものだけ）
    for _f in ${CC_MUSE_RESTORE_TEST_SUP_FLAGS:-}; do
        case "${_f}" in
            no-pidfd|pidfd-open-error|no-subreaper) SUP_TEST_ARGS+=("--test-${_f}") ;;
            untrackable-comm=[A-Za-z0-9_.-]*) SUP_TEST_ARGS+=("--test-untrackable-comm" "${_f#untrackable-comm=}") ;;
            pidfd-fail-comm=[A-Za-z0-9_.-]*) SUP_TEST_ARGS+=("--test-pidfd-fail-comm" "${_f#pidfd-fail-comm=}") ;;
            tracked-limit=[0-9]*) SUP_TEST_ARGS+=("--tracked-limit" "${_f#tracked-limit=}") ;;
            tracked-hard-limit=[0-9]*) SUP_TEST_ARGS+=("--tracked-hard-limit" "${_f#tracked-hard-limit=}") ;;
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
readonly UNITY_CLI_BIN="${HATCH_ROOT}/tools/unity-cli/bin/unity"   # process_check.sh の判定に使う実体
readonly UNITY_CLI="${HATCH_ROOT}/bin/unity-cli"        # Unity CLI（監視プロセスが直接の子として起動する）
readonly UNITY_RUN="${HATCH_ROOT}/bin/unity-run"        # verify の Unity Editor 起動（license_probe.sh）
readonly PROBE_TESTS_ROOT="${HATCH_ROOT}/workspace/tests/cc-muse"
readonly PROBE_DIR="${PROBE_TESTS_ROOT}/license-probe"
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
LOCK_FROM_PARENT=no     # --lock-held-by-parent（restore_environment.sh の内部用）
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
LOGIN_PENDING=0       # login の依頼後、URL を表示する前（中断時は CLI の停止を依頼する）
ACTIVE_JOB=""         # activate・status の実行中（中断時は CLI の停止を依頼する）
ACTIVE_JOB_ATTEMPT=""
RUN_ACTIVE=0          # run の実行中（失敗・中断時に cleanup を行う）
CLEANUP_DONE=0        # この呼び出しで後片付けを行った

# 状態ファイル（current.state）の値
S_SESSION_ID=""; S_PHASE=""; S_BOOT_ID=""; S_ISO=""
S_SUP_PID=""; S_SUP_START=""; S_SUP_EXE=""
S_SUP_LAUNCHED=""     # no / yes（監視プロセスを起動しようとしたか。記録がなければ起動した可能性があるものとして扱う）
S_CREATED_AT=""; S_LAST_EXIT=""; S_REASON=""; S_LOG_DIR=""; S_LOGIN_ATTEMPTS="0"
S_APT=""
S_LOGIN_RID=""         # 現在の試行のログイン依頼 ID（結果ファイルとの照合に使う）
S_LOGIN_URL_AT=""      # URL の発行時刻（epoch。監視プロセスの記録）
S_LOGIN_DEADLINE=""    # サインインの期限（epoch。URL の発行 + 330 秒）
S_ACT_ATTEMPTS="0"     # activate・status の依頼の通し番号
S_ACT_RID=""; S_ACT_JOB=""
S_ACTIVATE_STATE=""    # "" / unknown（有効化の成否が不明。次の activate は先に status を確認する）/ failed / ok
STATE_STATUS="none"   # none / ok / invalid / boot_mismatch
STATE_ERROR=""

usage() { sed -n '3,/^# *130\/143/p' "${SCRIPT_PATH}" | sed 's/^# \{0,1\}//'; }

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
        84) echo "サインインの失敗・タイムアウト・中止" ;;
        85) echo "ライセンス有効化の失敗" ;;
        86) echo "license status の不一致・判定不能" ;;
        87) echo "ライセンス無効（verify）" ;;
        88) echo "後片付けの未完了" ;;
        89) echo "ログインの結果不明" ;;
        90) echo "ライセンス判定不能（verify）" ;;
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

# 中断が「while read ... < 隔離ディレクトリ内のファイル」の途中で起きると、trap はそのリダイレクトを開いたまま実行される。
# 後片付けの「隔離ディレクトリを参照するプロセスがない」確認で自分自身（と、それを引き継ぐ子）が検出されないよう、先に閉じる
close_iso_fds() {
    [[ -n "${S_ISO:-}" ]] || return 0
    local p fd t
    for p in "/proc/${BASHPID}/fd/"*; do
        fd="${p##*/}"
        [[ "${fd}" =~ ^[0-9]+$ ]] || continue
        t="$(readlink -- "${p}" 2>/dev/null || true)"
        if [[ "${t}" == "${S_ISO}/"* ]]; then
            eval "exec ${fd}<&-" 2>/dev/null || true
        fi
    done
}

on_exit() {
    local status="$?"
    trap - ERR
    trap '' INT TERM
    set +e
    close_iso_fds
    stop_apt_child
    stop_child            # verify の Unity Editor（run_supervised で起動したプロセスグループ。起動していなければ何もしない）
    cleanup_state_tmp
    cleanup_probe_staging
    if (( PREP_STAGE >= 1 && PREP_STAGE < 3 )); then
        abort_prepare "${status}"
    fi
    if (( LOGIN_PENDING == 1 )); then
        interrupt_login "${status}"
    fi
    if [[ -n "${ACTIVE_JOB}" ]]; then
        interrupt_activate "${status}"
    fi
    if (( RUN_ACTIVE == 1 && status != 0 )); then
        run_cleanup_on_failure "${status}"
    fi
    if (( FINISHED == 0 )); then
        case "${status}" in
            0|2|80|81|82|83|84|85|86|87|88|89|90|130|143) ;;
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
    S_LOGIN_RID=""; S_LOGIN_URL_AT=""; S_LOGIN_DEADLINE=""; S_ACT_ATTEMPTS="0"; S_ACT_RID=""; S_ACT_JOB=""
    S_ACTIVATE_STATE=""
}

iso_path_ok() {
    local p="$1" d b
    d="$(dirname -- "${p}")"; b="$(basename -- "${p}")"
    [[ "${d}" == "${ISO_PARENT}" && "${b}" =~ ^cc-muse-license\.[A-Za-z0-9]{8}$ ]]
}

# 状態ファイルを読み、STATE_STATUS（none / ok / invalid / boot_mismatch）を設定する。eval を使わない
load_state() {
    local line key val mode owner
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
    owner="$(stat -c '%u' -- "${CURRENT_STATE}")"
    if [[ "${owner}" != "${MY_UID}" ]]; then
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
            login_request_id) S_LOGIN_RID="${val}" ;;
            login_url_at) S_LOGIN_URL_AT="${val}" ;;
            login_deadline) S_LOGIN_DEADLINE="${val}" ;;
            activate_attempts) S_ACT_ATTEMPTS="${val}" ;;
            activate_request_id) S_ACT_RID="${val}" ;;
            activate_job) S_ACT_JOB="${val}" ;;
            activate_state) S_ACTIVATE_STATE="${val}" ;;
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
    if [[ ! "${S_LOGIN_ATTEMPTS}" =~ ^[0-9]{1,3}$ || ! "${S_ACT_ATTEMPTS}" =~ ^[0-9]{1,3}$ ]]; then
        STATE_ERROR="試行回数が不正です"; return 0
    fi
    if [[ ( -n "${S_LOGIN_RID}" && ! "${S_LOGIN_RID}" =~ ^[0-9a-f]{16}$ ) || ( -n "${S_ACT_RID}" && ! "${S_ACT_RID}" =~ ^[0-9a-f]{16}$ ) ]]; then
        STATE_ERROR="依頼 ID が不正です"; return 0
    fi
    if [[ ( -n "${S_LOGIN_URL_AT}" && ! "${S_LOGIN_URL_AT}" =~ ^[0-9]{1,12}$ ) || ( -n "${S_LOGIN_DEADLINE}" && ! "${S_LOGIN_DEADLINE}" =~ ^[0-9]{1,12}$ ) ]]; then
        STATE_ERROR="ログインの期限が不正です"; return 0
    fi
    case "${S_ACT_JOB}" in ""|activate|status) ;; *) STATE_ERROR="activate_job が不正です"; return 0 ;; esac
    case "${S_ACTIVATE_STATE}" in ""|unknown|failed|ok) ;; *) STATE_ERROR="activate_state が不正です"; return 0 ;; esac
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
        printf 'login_request_id\t%s\n' "${S_LOGIN_RID}"
        printf 'login_url_at\t%s\n' "${S_LOGIN_URL_AT}"
        printf 'login_deadline\t%s\n' "${S_LOGIN_DEADLINE}"
        printf 'activate_attempts\t%s\n' "${S_ACT_ATTEMPTS}"
        printf 'activate_request_id\t%s\n' "${S_ACT_RID}"
        printf 'activate_job\t%s\n' "${S_ACT_JOB}"
        printf 'activate_state\t%s\n' "${S_ACTIVATE_STATE}"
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

# 引き継いだ fd $1 がファイル $2 を指していること（デバイス・inode の一致。シンボリックリンク・通常ファイル以外は不可）
inherited_lock_ok() {
    local fd="$1" file="$2" a b
    [[ -e "/proc/self/fd/${fd}" && -f "${file}" && ! -L "${file}" ]] || return 1
    a="$(stat -L -c '%d:%i' -- "/proc/self/fd/${fd}" 2>/dev/null)" || return 1
    b="$(stat -c '%d:%i' -- "${file}" 2>/dev/null)" || return 1
    [[ -n "${a}" && "${a}" == "${b}" ]]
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
    if [[ "${MY_UID}" != 0 ]]; then
        printf '%s\n' "[restore_unity_license] ERROR: root で実行してください" >&2
        exit "${EXIT_PREREQ}"
    fi
    setup_run_log
    section "前提確認"
    mkdir -p -- "${HATCH_ROOT}/workspace/state" 2>/dev/null || fail "${EXIT_PREREQ}" "状態ディレクトリを作成できません: ${STATE_DIR}"
    ensure_private_dir "${STATE_DIR}" || fail "${EXIT_PREREQ}" "状態ディレクトリを使用できません: ${STATE_DIR}"
    ensure_private_dir "${LR_DIR}" || fail "${EXIT_PREREQ}" "状態ディレクトリを使用できません: ${LR_DIR}"
    [[ ! -L "${RESTORE_LOCK}" ]] || fail "${EXIT_PREREQ}" "ロックファイルがシンボリックリンクです: ${RESTORE_LOCK}"
    mkdir -p -- "${LOG_ROOT}/pipeline" 2>/dev/null || fail "${EXIT_PREREQ}" "ディレクトリを作成できません: ${LOG_ROOT}/pipeline"
    [[ ! -L "${PIPELINE_LOCK}" ]] || fail "${EXIT_PREREQ}" "ロックファイルがシンボリックリンクです: ${PIPELINE_LOCK}"
    if [[ "${LOCK_FROM_PARENT}" == yes ]]; then
        # restore_environment.sh から呼ばれた場合（設計書 10.2）: 親が取得したロックの fd 8・9 を引き継ぐ。
        # ロックファイルを開き直すと別のオープンファイル記述になり、親のロックと競合して取得できない（デッドロックはしないが失敗する）。
        # fd が同じファイルを指していることを確認し、同じ記述への flock -n（親が保持していれば成功する）で保持を確かめる。
        # 解放（flock -u）はしない。この fd を閉じても、親が同じ記述を開いている間はロックは保持される
        inherited_lock_ok 8 "${RESTORE_LOCK}" \
            || fail "${EXIT_PREREQ}" "親プロセスから引き継いだ fd 8 が ${RESTORE_LOCK} ではありません（--lock-held-by-parent は restore_environment.sh の内部用です）"
        flock -n 8 || fail "${EXIT_PREREQ}" "別の restore_environment.sh・restore_unity_license.sh、または run_pipeline.sh が実行中です（${RESTORE_LOCK}）"
        inherited_lock_ok 9 "${PIPELINE_LOCK}" \
            || fail "${EXIT_PREREQ}" "親プロセスから引き継いだ fd 9 が run_pipeline.sh のロックではありません（--lock-held-by-parent は restore_environment.sh の内部用です）"
        flock -n 9 || fail "${EXIT_PREREQ}" "run_pipeline.sh が実行中です。終了してから実行してください"
        log "親プロセス（restore_environment.sh）が取得したロックを引き継ぎました（${RESTORE_LOCK}、run_pipeline.sh のロック）"
    else
        exec 8>>"${RESTORE_LOCK}"
        flock -n 8 || fail "${EXIT_PREREQ}" "別の restore_environment.sh・restore_unity_license.sh、または run_pipeline.sh が実行中です（${RESTORE_LOCK}）"
        exec 9>>"${PIPELINE_LOCK}"
        flock -n 9 || fail "${EXIT_PREREQ}" "run_pipeline.sh が実行中です。終了してから実行してください"
        log "ロックを取得しました（${RESTORE_LOCK}、run_pipeline.sh のロック）"
    fi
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
    local iso_mode
    iso_mode="$(stat -c '%u %a' -- "${iso}")"
    [[ "${iso_mode}" == "${MY_UID} 700" ]] || fail "${EXIT_START}" "隔離ディレクトリの所有者・権限が想定と異なります: ${iso}"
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
    local iso_owner
    iso_owner="$(stat -c '%u' -- "${iso}")"
    if [[ "${iso_owner}" != "${MY_UID}" ]]; then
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

# inspect の procinfo 行（pid starttime owner= ident= exe= pidfd= stop= terminable=）を表示用の文に変える
procinfo_text() {
    local pf owner="?" ident="?" exe="?" pidfd="?" stop="?" term="?" rest
    IFS=$'\t' read -r -a pf <<<"$1"
    for rest in "${pf[@]:2}"; do
        case "${rest}" in
            owner=*) owner="${rest#owner=}" ;;
            ident=*) ident="${rest#ident=}" ;;
            exe=*) exe="${rest#exe=}" ;;
            pidfd=*) pidfd="${rest#pidfd=}" ;;
            stop=*) stop="${rest#stop=}" ;;
            terminable=*) term="${rest#terminable=}" ;;
        esac
    done
    case "${exe}" in ok) exe="読み取り可" ;; unreadable) exe="読み取り不能" ;; esac
    case "${pidfd}" in held) pidfd="保持" ;; released) pidfd="解放済み" ;; none) pidfd="なし" ;; esac
    case "${stop}" in
        supervisor_and_tracked) stop="監視プロセス・追跡記録" ;;
        supervisor_only) stop="監視プロセスのみ" ;;
        none) stop="しない" ;;
        legacy) stop="旧形式の記録（追跡記録による停止: ${term}）" ;;
    esac
    printf '所有=%s 同一性=%s exe=%s pidfd=%s 停止=%s' "${owner}" "${ident}" "${exe}" "${pidfd}" "${stop}"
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
    helper_is supervisor alive
}

# helper_value の値と比較する（Bash 5.2 では [[ ]] 内のコマンド置換中の SIGINT で trap が壊れることがあるため、先に変数へ代入する）
helper_is() {
    local v
    v="$(helper_value "$1" || true)"
    [[ "${v}" == "$2" ]]
}

# 監視プロセスに停止を依頼する。戻り値: 0 停止を確認 / 1 未完了 / 3 監視プロセスなし（消失）
#   依頼は supervisor/request（監視プロセスが 0.2 秒間隔で確認する）で行い、SIGUSR1 は起床の通知として送る。
#   監視プロセスを識別できない場合は、依頼もシグナルも行わない
request_supervisor_stop() {
    local rid rc=0 i before_finished res sig_out kind got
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
        got="$(stop_result_value request_id || true)"
        [[ "${got}" == "${rid}" ]] && break
        sleep 0.2
    done
    got="$(stop_result_value request_id || true)"
    if [[ "${got}" != "${rid}" ]]; then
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
            if ! supervisor_alive && helper_is supervisor gone; then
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
        local nd_pids=()
        while IFS= read -r line; do
            if [[ "${line}" == proc$'\t'* && "${line}" != *$'\t'exited ]]; then
                line="${line#proc$'\t'}"
                CLEANUP_NOTES+=("終了を確認できないプロセス: ${line//$'\t'/ }")
                [[ "${line}" == *$'\t'exe_unreadable_no_signal ]] && nd_pids+=("${line%%$'\t'*}")
            fi
        done <<<"${HELPER_OUT}"
        if (( ${#nd_pids[@]} > 0 )); then
            CLEANUP_NOTES+=("exe を読めないプロセス（PID ${nd_pids[*]}）は、監視プロセスが記録時から保持していた pidfd でだけ停止できます。監視プロセスが消失したため、自動ではシグナルを送りません。不要であることを確認したうえで kill -TERM <PID> で終了させ、cleanup を再実行してください")
        fi
        local tracked_v
        tracked_v="$(helper_value tracked || true)"
        case "${tracked_v}" in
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
        if ! helper_is iso_sockets 0; then
            CLEANUP_NOTES+=("隔離ディレクトリ内に bind されたままの UNIX ソケットがあります（$(helper_value iso_sockets || echo '?') 個。保持しているプロセスを確認できません）")
            return 1
        fi
        refs="$(helper_value iso_refs || echo '?')"
        unver="$(helper_value iso_unverified || echo '?')"
        report_untracked_brokers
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

# 追跡外の認証ブローカー（8.8）を報告する（シグナルは送らない）
report_untracked_brokers() {
    local line
    while IFS= read -r line; do
        [[ "${line}" == untracked_broker$'\t'* ]] || continue
        line="${line#untracked_broker$'\t'}"
        warn "追跡外の認証ブローカー: PID ${line//$'\t'/ }。復旧処理が起動したと確認できないため、自動では終了しません。不要であることを確認したうえで kill -TERM <PID> で終了してください"
    done <<<"${HELPER_OUT}"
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
    local sup_log="${RUN_LOG_DIR}/supervisor.log" i self_pid self_start state reason python_real self_sid self_exe real_exe
    python_real="$(realpath -e -- "${PYTHON}" 2>/dev/null)" || fail "${EXIT_START}" "python3 の実体パスを取得できません: ${PYTHON}"
    : >"${sup_log}"; chmod 0600 -- "${sup_log}"
    # 起動する前に「起動した」ことを記録する（この後に中断しても、追跡記録の欠落を未起動と取り違えない）
    S_SUP_LAUNCHED=yes
    write_current_state || fail "${EXIT_PREREQ}" "状態ファイルを書き込めません: ${CURRENT_STATE}"
    # ロックのファイル記述子を引き継がない。監視プロセスは自身で setsid する
    "${PYTHON}" -I "${SUP_PY}" serve --iso "${S_ISO}" --session-id "${S_SESSION_ID}" --tools-dir "${TOOLS_DIR}" \
        --log-dir "${RUN_LOG_DIR}" --boot-id-file "${BOOT_ID_FILE}" --term-wait "${TERM_WAIT_SEC}" \
        --max-lifetime "${MAX_LIFETIME_SEC}" --unity-cli "${UNITY_CLI}" --url-timeout "${URL_TIMEOUT_SEC}" \
        --login-timeout "${LOGIN_TIMEOUT_SEC}" --activate-timeout "${ACTIVATE_TIMEOUT_SEC}" \
        --status-timeout "${STATUS_TIMEOUT_SEC}" "${SUP_TEST_ARGS[@]+"${SUP_TEST_ARGS[@]}"}" \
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
    self_sid="$(read_state_value "${S_ISO}/supervisor/self" session_id 2>/dev/null || true)"
    self_exe="$(read_state_value "${S_ISO}/supervisor/self" exe 2>/dev/null || true)"
    if [[ "${self_pid}" != "${S_SUP_PID}" || "${self_start}" != "${S_SUP_START}" \
          || "${self_sid}" != "${S_SESSION_ID}" || "${self_exe}" != "${S_SUP_EXE}" ]]; then
        FAIL_REASON=supervisor_not_confirmed
        fail "${EXIT_START}" "監視プロセスの起動を確認できませんでした（${SELF_TIMEOUT_SEC} 秒以内に supervisor/self が記録と一致しない）"
    fi
    # 生存していれば、実際の実行ファイルも確認する（起動に失敗して既に終了している場合は supervisor/self の記録で判断する）
    proc_identity "${S_SUP_PID}" || true
    real_exe="$(readlink -- "/proc/${S_SUP_PID}/exe" 2>/dev/null || true)"
    if [[ "${PI_START}" == "${S_SUP_START}" && "${PI_STATE}" != Z && "${real_exe}" != "${S_SUP_EXE}" ]]; then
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
    helper_is supervisor alive || { warn "監視プロセスが生存していないか、識別情報が一致しません"; return 1; }
    { helper_is self ok && helper_is self_state ready; } \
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
    do_prepare
    FINISHED=1
    exit "${EXIT_OK}"
}

# prepare の本体（ロックは呼び出し側で取得済み）。成功時は戻る（prepared）。失敗時は終了する
do_prepare() {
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
                        print_prepared
                        return 0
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
    print_prepared
}

print_prepared() {
    log "復旧セッションの準備が完了しました（セッション ${S_SESSION_ID}、状態 prepared）"
    (( RUN_ACTIVE == 1 )) && return 0
    log "次の手順: ブラウザで Unity ID にサインインできる状態になってから、scripts/restore_unity_license.sh login --user-ready --detach"
    log "          を実行してください（URL の有効時間は約 5 分。URL の発行から ${LOGIN_TIMEOUT_SEC} 秒で打ち切ります）"
    log "状態の確認: scripts/restore_unity_license.sh status"
    log "後片付け:   scripts/restore_unity_license.sh cleanup"
}

# ============================================================================
# 監視プロセスへのジョブの依頼と結果ファイル（7.4・7.5）
#   依頼は supervisor/request（このスクリプトだけが書く）、応答は supervisor/response、
#   結果は supervisor/login-result・activate-result・status-result（監視プロセスだけが書く）。
#   結果ファイルは所有者・モード 0600・セッション ID・boot_id・監視プロセス・試行番号・依頼 ID を確認してから使う。
# ============================================================================
declare -A JR=()       # 直近に読んだ結果ファイル
JR_STATUS=""           # ok / missing / invalid / mismatch
JR_DETAIL=""
RESP_ACCEPTED=""; RESP_REASON=""

# 監視プロセスが書くファイルの検査（通常のファイル・所有者が実行ユーザー・0600）
private_file_ok() {
    local f="$1"
    local m
    [[ -f "${f}" && ! -L "${f}" ]] || return 1
    m="$(stat -c '%u %a' -- "${f}" 2>/dev/null || true)"
    [[ "${m}" == "${MY_UID} 600" ]]
}

# 結果ファイルを読む。$1: ファイル名 $2: ジョブ $3: 試行番号 $4: 依頼 ID
load_result() {
    local f="${S_ISO}/supervisor/$1" job="$2" attempt="$3" rid="$4" key val line
    JR=(); JR_STATUS=missing; JR_DETAIL=""
    if [[ ! -e "${f}" && ! -L "${f}" ]]; then
        JR_DETAIL="結果ファイルがありません"; return 0
    fi
    JR_STATUS=invalid
    if ! private_file_ok "${f}"; then
        JR_DETAIL="結果ファイルの種類・所有者・権限が想定と異なります"; return 0
    fi
    while IFS= read -r line || [[ -n "${line}" ]]; do
        [[ -n "${line}" ]] || continue
        [[ "${line}" == *$'\t'* ]] || { JR_DETAIL="結果ファイルの形式が不正です"; JR=(); return 0; }
        key="${line%%$'\t'*}"; val="${line#*$'\t'}"
        [[ "${key}" =~ ^[a-z_]{1,40}$ ]] || { JR_DETAIL="結果ファイルのキーが不正です"; JR=(); return 0; }
        [[ -z "${JR[${key}]+x}" ]] || { JR_DETAIL="結果ファイルのキーが重複しています"; JR=(); return 0; }
        JR[${key}]="${val}"
    done <"${f}"
    case "${JR[state]:-}" in
        running|terminating|exited|timed_out|cancelled) ;;
        *) JR_DETAIL="結果ファイルの state が不正です"; return 0 ;;
    esac
    if [[ "${JR[state]}" == exited && ! "${JR[exit_code]:-}" =~ ^[0-9]{1,3}$ ]]; then
        JR_DETAIL="結果ファイルの exit_code が不正です"; return 0
    fi
    JR_STATUS=mismatch
    if [[ "${JR[session_id]:-}" != "${S_SESSION_ID}" || "${JR[boot_id]:-}" != "${BOOT_ID}" ]]; then
        JR_DETAIL="結果ファイルのセッション ID・boot_id が一致しません"; return 0
    fi
    if [[ "${JR[supervisor_pid]:-}" != "${S_SUP_PID}" || "${JR[supervisor_starttime]:-}" != "${S_SUP_START}" ]]; then
        JR_DETAIL="結果ファイルの監視プロセスが記録と一致しません"; return 0
    fi
    if [[ "${JR[job]:-}" != "${job}" || "${JR[attempt]:-}" != "${attempt}" || "${JR[request_id]:-}" != "${rid}" ]]; then
        JR_DETAIL="結果ファイルの試行番号・依頼 ID が現在の試行と一致しません（以前の試行の結果は使いません）"; return 0
    fi
    JR_STATUS=ok
}

result_final() { [[ "${JR_STATUS}" == ok && ( "${JR[state]}" == exited || "${JR[state]}" == timed_out || "${JR[state]}" == cancelled ) ]]; }

# 監視プロセスが jobs に対応し、ready・識別情報一致・heartbeat が新しいこと。戻り値: 0 / 1（理由は SUP_CHECK）
SUP_CHECK=""
supervisor_ready_for_jobs() {
    local age kind jobs
    SUP_CHECK=""
    if ! inspect_session; then SUP_CHECK="状態を確認できません"; return 1; fi
    kind="$(helper_value supervisor || true)"
    case "${kind}" in
        alive) ;;
        gone) SUP_CHECK="gone"; return 1 ;;
        *) SUP_CHECK="unidentified"; return 1 ;;
    esac
    helper_is self ok || { SUP_CHECK="supervisor/self が記録と一致しません"; return 1; }
    helper_is self_state ready || { SUP_CHECK="監視プロセスが ready ではありません（$(helper_value self_state || echo '?')）"; return 1; }
    age="$(helper_value heartbeat_age || echo 999999)"
    if [[ ! "${age}" =~ ^[0-9]+$ ]] || (( age > HEARTBEAT_STALE_SEC )); then
        SUP_CHECK="heartbeat が途絶えています（${age} 秒）"; return 1
    fi
    jobs="$(read_state_value "${S_ISO}/supervisor/self" jobs 2>/dev/null || true)"
    if [[ "${jobs}" != v1 ]]; then
        SUP_CHECK="no_jobs"; return 1
    fi
    return 0
}

require_supervisor_for_jobs() {
    supervisor_ready_for_jobs && return 0
    case "${SUP_CHECK}" in
        gone) fail "${EXIT_PREREQ}" "監視プロセス（PID ${S_SUP_PID}）が終了しています。scripts/restore_unity_license.sh cleanup を実行してから、prepare からやり直してください" ;;
        unidentified) fail "${EXIT_PREREQ}" "監視プロセス（PID ${S_SUP_PID}）を識別できません（シグナル・依頼は行いません）。status で確認し、cleanup を実行してください" ;;
        no_jobs) fail "${EXIT_PREREQ}" "監視プロセスが Unity CLI の実行に対応していません（以前の版で prepare したセッション）。cleanup を実行してから、prepare からやり直してください" ;;
        *) fail "${EXIT_PREREQ}" "監視プロセスを使用できません（${SUP_CHECK}）。status で確認し、cleanup を実行してください" ;;
    esac
}

# 監視プロセスに依頼を書き、SIGUSR1 で通知して応答を待つ。$1: action $2: job $3: attempt $4: request_id
#   戻り値: 0 応答あり（RESP_ACCEPTED・RESP_REASON） / 1 応答なし・通知できない
send_job_request() {
    local action="$1" job="$2" attempt="$3" rid="$4" rc=0 i f="${S_ISO}/supervisor/response" r_rid r_sid r_bid
    local -a args
    RESP_ACCEPTED=""; RESP_REASON=""
    mapfile -t args < <(sup_args)
    [[ -d "${S_ISO}/supervisor" && ! -L "${S_ISO}/supervisor" ]] || return 1
    printf 'session_id\t%s\nboot_id\t%s\nrequest_id\t%s\naction\t%s\njob\t%s\nattempt\t%s\nrequested_at\t%s\n' \
        "${S_SESSION_ID}" "${BOOT_ID}" "${rid}" "${action}" "${job}" "${attempt}" "$(date '+%Y-%m-%dT%H:%M:%S%z')" \
        | write_state_file "${S_ISO}/supervisor/request" || return 1
    helper_capture signal-supervisor "${args[@]}" --signal USR1 || rc=$?
    if (( rc != 0 )); then
        warn "監視プロセスへの通知（SIGUSR1）を送れませんでした（${HELPER_OUT//$'\t'/ }）。依頼ファイルの確認を待ちます"
        (( rc == 10 )) && return 1
    fi
    for (( i = 0; i < JOB_RESPONSE_SEC * 10; i++ )); do
        r_rid=""; r_sid=""; r_bid=""
        if private_file_ok "${f}"; then
            r_rid="$(read_state_value "${f}" request_id 2>/dev/null || true)"
            r_sid="$(read_state_value "${f}" session_id 2>/dev/null || true)"
            r_bid="$(read_state_value "${f}" boot_id 2>/dev/null || true)"
        fi
        if [[ "${r_rid}" == "${rid}" && "${r_sid}" == "${S_SESSION_ID}" && "${r_bid}" == "${BOOT_ID}" ]]; then
            RESP_ACCEPTED="$(read_state_value "${f}" accepted 2>/dev/null || true)"
            RESP_REASON="$(read_state_value "${f}" reason 2>/dev/null || true)"
            return 0
        fi
        sleep 0.1
    done
    return 1
}

# 実行中のジョブの停止（SIGTERM）を監視プロセスに依頼する。$1: job $2: attempt
request_job_cancel() {
    local rid
    rid="$(random_hex 8)"
    if send_job_request cancel "$1" "$2" "${rid}"; then
        log "監視プロセスに Unity CLI（${1}、試行 ${2}）の停止を依頼しました（${RESP_REASON}）"
        return 0
    fi
    warn "監視プロセスに Unity CLI（${1}、試行 ${2}）の停止を依頼できませんでした。cleanup で停止してください"
    return 1
}

# CLI の定型文（監視プロセスが許可リストで絞ったもの。URL・トークンを含まない）をログに出し、削除する
report_cli_messages() {
    local f="${S_ISO}/login/messages" line n=0
    if private_file_ok "${f}"; then
        while IFS= read -r line && (( n < 40 )); do
            [[ -n "${line}" ]] && log "  Unity CLI: $(sanitize_value "${line}")"
            n=$((n + 1))
        done <"${f}"
    fi
    rm -f -- "${f}" 2>/dev/null || true
}

remove_login_url() {
    local f="${S_ISO}/login/url"
    [[ -n "${S_ISO}" && ( -e "${f}" || -L "${f}" ) ]] && rm -f -- "${f}" 2>/dev/null
    return 0
}

# 状態ファイルの確認（login・login-wait・activate・verify 用）。不正・boot_id 不一致なら停止する
require_state() {
    load_state
    case "${STATE_STATUS}" in
        none) fail "${EXIT_PREREQ}" "復旧セッションがありません。scripts/restore_unity_license.sh prepare を実行してください" ;;
        invalid) fail "${EXIT_PREREQ}" "状態ファイルが不正です（${STATE_ERROR}）: ${CURRENT_STATE}。内容を確認してください（自動では削除しません）" ;;
        boot_mismatch) fail "${EXIT_PREREQ}" "状態ファイルは VM 交換・再起動の前のものです（boot_id 不一致）。プロセスには何もしません。cleanup で履歴に移してから、prepare からやり直してください" ;;
    esac
}

# login・activate の直前の隔離の再確認（6.7）。失敗した場合は 6.8 のとおり後片付けして 83 で終了する
recheck_isolation_or_abort() {
    CURRENT_STEP="隔離の再確認"
    section "隔離の再確認（I1〜I3・I5〜I7・I9）"
    verify_isolation recheck && return 0
    err "隔離を確認できないため、Unity CLI を起動せずに停止します（既存のキーリング・D-Bus へのフォールバックは行いません）"
    CLEANUP_DONE=1
    if cleanup_session; then
        set_phase aborted "${EXIT_ISOLATION}" isolation_recheck_failed
    else
        set_phase cleanup_pending "${EXIT_ISOLATION}" isolation_recheck_failed
        report_cleanup_pending
    fi
    FINISHED=1
    exit "${EXIT_ISOLATION}"
}

# ============================================================================
# login（7.3・7.4）
# ============================================================================
# ログインの試行の扱い（PR #13 レビュー対応）:
#   依頼を送る前に状態を login_started にし、その試行が完了したこと（結果ファイルの最終結果と、現在の Unity CLI が
#   終了したこと（cli_exited=yes））を確認できた場合だけ prepared に戻す。停止を依頼しただけでは戻さない。
#   確認できない場合は「結果不明」として login_started のまま保持し、追加の login は受け付けない（自動の再試行もしない）。
#   login-wait の再実行で、その時点の結果ファイルから判定し直せる。

# 現在の試行が完了したか（最終結果があり、Unity CLI の終了を監視プロセスが確認している）。JR を更新する
login_attempt_settled() {
    load_result login-result login "$1" "$2"
    result_final && [[ "${JR[cli_exited]:-}" == yes ]]
}

# 停止を依頼した後、試行の完了を待つ（SIGTERM 後の終了待ち + 余裕）。$1: 試行 $2: 依頼 ID。戻り値 0 完了 / 1 確認できない
wait_login_settled() {
    local i n=$(( (TERM_WAIT_SEC + 10) * 5 ))
    for (( i = 0; i < n; i++ )); do
        login_attempt_settled "$1" "$2" && return 0
        if (( i % 10 == 9 )) && ! supervisor_alive; then
            login_attempt_settled "$1" "$2" && return 0
            return 1
        fi
        sleep 0.2
    done
    login_attempt_settled "$1" "$2"
}

# 結果不明として保持して終了する（監視プロセスが消失していれば cleanup_pending）。$1: 理由 $2: 説明
login_unknown_or_lost() {
    local kind
    if ! supervisor_alive && ! helper_is supervisor alive; then
        kind="$(helper_value supervisor || echo unknown)"
        login_supervisor_lost "${kind}"
    fi
    set_phase login_started "${EXIT_LOGIN_UNKNOWN}" "$1"
    fail "${EXIT_LOGIN_UNKNOWN}" "$2。Unity CLI の終了とこの試行の結果を確認できないため、結果不明として扱います（状態は login_started のまま。追加の login は受け付けず、自動では再試行しません）。scripts/restore_unity_license.sh login-wait で再確認するか、cleanup を実行してください"
}

cmd_login() {
    local user_ready="$1" detach="$2"
    if [[ "${user_ready}" != yes ]]; then
        printf '%s\n' "[restore_unity_license] ERROR: login には --user-ready が必要です。ブラウザで Unity ID にサインインできる状態になってから、--user-ready を付けて実行してください（URL の有効時間は約 5 分）" >&2
        FINISHED=1; exit "${EXIT_LOGIN}"
    fi
    prerequisites
    require_state
    case "${S_PHASE}" in
        prepared) ;;
        logged_in|activated|cleaned|verified)
            log "復旧セッション ${S_SESSION_ID} はサインイン済みです（状態 ${S_PHASE}）。何もしません"
            FINISHED=1; exit "${EXIT_OK}" ;;
        login_started)
            fail "${EXIT_PREREQ}" "サインインの試行 ${S_LOGIN_ATTEMPTS} が完了していません（${S_REASON:-完了待ち}）。この試行の完了を確認するまで追加の login は受け付けません。scripts/restore_unity_license.sh login-wait で判定するか、cleanup を実行してください" ;;
        *)
            fail "${EXIT_PREREQ}" "login を実行できる状態ではありません（状態 ${S_PHASE}）。status で確認してください" ;;
    esac
    do_login
    if [[ "${detach}" == yes ]]; then
        log "URL を表示しました。ブラウザでサインインした後、scripts/restore_unity_license.sh login-wait で完了を判定してください（別のシェルから実行できます）"
        FINISHED=1; exit "${EXIT_OK}"
    fi
    do_login_wait
    FINISHED=1; exit "${EXIT_OK}"
}

# URL の発行と表示。成功時は login_started で戻る。失敗時は終了する
do_login() {
    local attempt rid i url="" deadline_s now kind
    CURRENT_STEP="login"
    section "サインイン（復旧セッション ${S_SESSION_ID}）"
    if (( S_LOGIN_ATTEMPTS >= LOGIN_MAX_ATTEMPTS )); then
        fail "${EXIT_LOGIN}" "サインインの試行回数が上限（${LOGIN_MAX_ATTEMPTS} 回）に達しています。scripts/restore_unity_license.sh cleanup を実行してから、prepare からやり直してください"
    fi
    [[ -x "${UNITY_CLI}" ]] || fail "${EXIT_PREREQ}" "Unity CLI がありません: ${UNITY_CLI}"
    require_supervisor_for_jobs
    recheck_isolation_or_abort
    CURRENT_STEP="login（URL の発行）"
    attempt=$((S_LOGIN_ATTEMPTS + 1))
    rid="$(random_hex 8)"
    # 依頼の前に試行を記録する（中断しても試行回数に数える）
    S_LOGIN_ATTEMPTS="${attempt}"; S_LOGIN_RID="${rid}"; S_LOGIN_URL_AT=""; S_LOGIN_DEADLINE=""
    write_current_state || fail "${EXIT_PREREQ}" "状態ファイルを書き込めません: ${CURRENT_STATE}"
    remove_login_url
    LOGIN_PENDING=1
    # 依頼の前に login_started にする（この試行の完了を確認するまで、中断・強制終了されても追加の login を受け付けない）
    set_phase login_started 0 login_requested
    if ! send_job_request login login "${attempt}" "${rid}"; then
        LOGIN_PENDING=0
        login_unknown_or_lost login_request_unanswered "監視プロセスがログインの依頼に ${JOB_RESPONSE_SEC} 秒以内に応答しませんでした（試行 ${attempt}。Unity CLI が起動したかどうかを確認できません）"
    fi
    if [[ "${RESP_ACCEPTED}" != yes ]]; then
        # 受け付けられなかった依頼では、監視プロセスは Unity CLI を起動していない
        LOGIN_PENDING=0
        if [[ "${RESP_REASON}" == tracked_limit ]]; then
            set_phase prepared "${EXIT_PREREQ}" "login_refused:tracked_limit"
            fail "${EXIT_PREREQ}" "追跡記録の件数が上限に達しているため、監視プロセスが新しい Unity CLI の起動を拒否しました（試行 ${attempt}。追跡記録は削除していません）。scripts/restore_unity_license.sh cleanup を実行してから、prepare からやり直してください"
        fi
        set_phase prepared "${EXIT_LOGIN}" "login_refused:${RESP_REASON}"
        fail "${EXIT_LOGIN}" "監視プロセスがログインの依頼を受け付けませんでした（理由: ${RESP_REASON:-不明}、試行 ${attempt}）"
    fi
    log "Unity CLI（auth login）を監視プロセスの子として起動しました（試行 ${attempt}/${LOGIN_MAX_ATTEMPTS}）。URL の出力を待ちます（最大 ${URL_TIMEOUT_SEC} 秒）"
    test_hook login_requested
    for (( i = 0; i < (URL_TIMEOUT_SEC + 10) * 5; i++ )); do
        if [[ -e "${S_ISO}/login/url" ]]; then
            if private_file_ok "${S_ISO}/login/url"; then
                IFS= read -r url <"${S_ISO}/login/url" || true
            fi
            remove_login_url
            break
        fi
        load_result login-result login "${attempt}" "${rid}"
        if result_final; then
            break
        fi
        if (( i % 10 == 9 )) && ! supervisor_alive; then
            kind="$(helper_value supervisor || echo unknown)"
            LOGIN_PENDING=0
            S_LOGIN_RID="${rid}"
            set_phase cleanup_pending "${EXIT_LOGIN_UNKNOWN}" "supervisor_lost_during_login"
            fail "${EXIT_LOGIN_UNKNOWN}" "URL の発行中に監視プロセスが消失しました（${kind}）。Unity CLI の終了コードは不明です。scripts/restore_unity_license.sh cleanup を実行してください"
        fi
        sleep 0.2
    done
    if [[ -z "${url}" ]]; then
        LOGIN_PENDING=0
        if ! login_attempt_settled "${attempt}" "${rid}"; then
            result_final || request_job_cancel login "${attempt}" || true
            if ! wait_login_settled "${attempt}" "${rid}"; then
                report_cli_messages
                login_unknown_or_lost login_url_timeout_unknown "Unity CLI が ${URL_TIMEOUT_SEC} 秒以内に URL を出力しませんでした（試行 ${attempt}）。停止を依頼しましたが、終了を確認できません"
            fi
        fi
        report_cli_messages
        if [[ "${JR[state]}" == exited ]]; then
            set_phase prepared "${EXIT_LOGIN}" login_no_url
            fail "${EXIT_LOGIN}" "Unity CLI が URL を出力せずに終了しました（終了コード ${JR[exit_code]}、試行 ${attempt}）。自動では再試行しません。再試行する場合は login --user-ready を再実行してください（残り $((LOGIN_MAX_ATTEMPTS - attempt)) 回）"
        fi
        set_phase prepared "${EXIT_LOGIN}" login_url_timeout
        fail "${EXIT_LOGIN}" "Unity CLI が ${URL_TIMEOUT_SEC} 秒以内に URL を出力しませんでした（試行 ${attempt}。CLI の終了を確認しました）。自動では再試行しません（残り $((LOGIN_MAX_ATTEMPTS - attempt)) 回）"
    fi
    if [[ ! "${url}" =~ ^https://[^[:space:]]{1,4000}$ ]]; then
        url=""
        LOGIN_PENDING=0
        request_job_cancel login "${attempt}" || true
        if ! wait_login_settled "${attempt}" "${rid}"; then
            login_unknown_or_lost login_url_invalid_unknown "Unity CLI の URL の形式が想定と異なるため表示しませんでした（試行 ${attempt}）。停止を依頼しましたが、終了を確認できません"
        fi
        set_phase prepared "${EXIT_LOGIN}" login_url_invalid
        fail "${EXIT_LOGIN}" "Unity CLI の URL の形式が想定と異なるため、表示しません（試行 ${attempt}。CLI の終了を確認しました）"
    fi
    load_result login-result login "${attempt}" "${rid}"
    S_LOGIN_URL_AT="${JR[url_at]:-}"
    S_LOGIN_DEADLINE="${JR[deadline]:-}"
    if [[ ! "${S_LOGIN_URL_AT}" =~ ^[0-9]+$ || ! "${S_LOGIN_DEADLINE}" =~ ^[0-9]+$ ]]; then
        now="$(date +%s)"
        S_LOGIN_URL_AT="${now}"; S_LOGIN_DEADLINE=$((now + LOGIN_TIMEOUT_SEC))
    fi
    deadline_s="$(date -d "@${S_LOGIN_DEADLINE}" '+%H:%M:%S' 2>/dev/null || echo "${S_LOGIN_DEADLINE}")"
    # URL は端末（標準出力）にだけ表示する。ログ（restore.log）・状態ファイルには書かない
    printf '\n%s\n\n%s\n\n%s\n\n' \
        "==== ブラウザで次の URL を開き、Unity ID でサインインしてください（期限 ${deadline_s}、約 $((S_LOGIN_DEADLINE - $(date +%s))) 秒） ====" \
        "${url}" \
        "==== この URL は他の人と共有しないでください。ログには記録していません ===="
    url=""
    log "サインイン URL を端末に表示しました（試行 ${attempt}、期限 ${deadline_s}。URL はログに記録していません）"
    LOGIN_PENDING=0
    set_phase login_started 0 ""
    test_hook login_url_shown
}

# ============================================================================
# login-wait（7.4 の「完了の判定」）
# ============================================================================
cmd_login_wait() {
    prerequisites
    require_state
    case "${S_PHASE}" in
        login_started) do_login_wait; FINISHED=1; exit "${EXIT_OK}" ;;
        logged_in|activated|cleaned|verified)
            log "サインインは完了しています（状態 ${S_PHASE}）"
            FINISHED=1; exit "${EXIT_OK}" ;;
        prepared)
            # 判定済みの試行（失敗・タイムアウト）は、同じ判定を返す（状態は変えない）
            if [[ -n "${S_LOGIN_RID}" && -n "${S_ISO}" ]]; then
                load_result login-result login "${S_LOGIN_ATTEMPTS}" "${S_LOGIN_RID}"
                if result_final; then
                    report_login_failure_detail
                    fail "${EXIT_LOGIN}" "直前のサインイン（試行 ${S_LOGIN_ATTEMPTS}）は失敗と判定済みです（${JR[state]}）。再試行する場合は login --user-ready を実行してください（残り $((LOGIN_MAX_ATTEMPTS - S_LOGIN_ATTEMPTS)) 回）"
                fi
            fi
            fail "${EXIT_PREREQ}" "サインインの完了待ちではありません（状態 prepared）。login --user-ready を実行してください" ;;
        *)
            fail "${EXIT_PREREQ}" "サインインの完了待ちではありません（状態 ${S_PHASE}）。status で確認してください" ;;
    esac
}

report_login_failure_detail() {
    case "${JR[state]}" in
        exited) err "Unity CLI（auth login）が終了コード ${JR[exit_code]} で終了しました" ;;
        timed_out) err "サインインがタイムアウトしました（${JR[reason]:-timeout}。監視プロセスが SIGTERM を送りました）" ;;
        cancelled) err "サインインが中止されました（${JR[reason]:-cancelled}）" ;;
    esac
    if [[ "${JR[cli_exited]:-}" == no ]]; then
        warn "Unity CLI（PID ${JR[cli_pid]:-?}）は SIGTERM の後も終了していません（SIGKILL は送りません）。cleanup で再確認します"
    fi
}

# 判定する。logged_in で戻る。それ以外は終了する
do_login_wait() {
    local attempt="${S_LOGIN_ATTEMPTS}" rid="${S_LOGIN_RID}" limit now hb kind sup_age
    CURRENT_STEP="login-wait"
    section "サインインの完了の判定（試行 ${attempt}）"
    [[ -n "${rid}" ]] || fail "${EXIT_LOGIN_UNKNOWN}" "状態ファイルにサインインの依頼 ID の記録がないため、判定できません（状態は変更しません）"
    if [[ "${S_LOGIN_DEADLINE}" =~ ^[0-9]+$ ]]; then
        limit=$((S_LOGIN_DEADLINE + LOGIN_WAIT_GRACE_SEC))
        log "サインインの完了を待っています（期限 $(date -d "@${S_LOGIN_DEADLINE}" '+%H:%M:%S' 2>/dev/null || echo "${S_LOGIN_DEADLINE}")。Ctrl+C で待機だけを中止できます。Unity CLI と監視プロセスは動作を続けます）"
    else
        # URL の表示前に中断・結果不明になった試行: 監視プロセスの URL の期限の判定を待つ
        limit=$(( $(date +%s) + URL_TIMEOUT_SEC + TERM_WAIT_SEC + LOGIN_WAIT_GRACE_SEC ))
        log "URL を表示していない試行（試行 ${attempt}）の結果を確認します"
    fi
    while :; do
        load_result login-result login "${attempt}" "${rid}"
        if [[ "${JR_STATUS}" != ok ]]; then
            if ! supervisor_alive && ! helper_is supervisor alive; then
                login_supervisor_lost "$(helper_value supervisor || echo unknown)"
            fi
            report_cli_messages
            fail "${EXIT_LOGIN_UNKNOWN}" "ログインの結果を判定できません（${JR_DETAIL}）。状態は変更しません。status で確認し、必要なら cleanup を実行してください"
        fi
        case "${JR[state]}" in
            exited)
                report_cli_messages
                if [[ "${JR[exit_code]}" == 0 ]]; then
                    S_LOGIN_URL_AT=""; S_LOGIN_DEADLINE=""
                    set_phase logged_in 0 ""
                    log "サインインに成功しました（試行 ${attempt}）。次は scripts/restore_unity_license.sh activate を実行してください"
                    return 0
                fi
                report_login_failure_detail
                set_phase prepared "${EXIT_LOGIN}" login_failed
                fail "${EXIT_LOGIN}" "サインインに失敗しました（試行 ${attempt}、終了コード ${JR[exit_code]}）。自動では再試行しません。再試行する場合は login --user-ready を再実行してください（残り $((LOGIN_MAX_ATTEMPTS - attempt)) 回）" ;;
            timed_out|cancelled)
                report_cli_messages
                report_login_failure_detail
                if [[ "${JR[cli_exited]:-}" != yes ]]; then
                    # 停止を依頼した（SIGTERM を送った）だけでは prepared に戻さない
                    login_unknown_or_lost "login_${JR[state]}_cli_not_exited" "サインインは ${JR[state]} になりましたが、Unity CLI（PID ${JR[cli_pid]:-?}）は SIGTERM の後も終了していません（試行 ${attempt}。SIGKILL は送りません）"
                fi
                set_phase prepared "${EXIT_LOGIN}" "login_${JR[state]}"
                fail "${EXIT_LOGIN}" "サインインが完了しませんでした（試行 ${attempt}、${JR[state]}）。自動では再試行しません。再試行する場合は login --user-ready を再実行してください（残り $((LOGIN_MAX_ATTEMPTS - attempt)) 回）" ;;
        esac
        # running・terminating: 監視プロセスの生存・識別情報・heartbeat を確認して待つ
        if ! supervisor_alive; then
            kind="$(helper_value supervisor || echo unknown)"
            # 消失の直前に最終結果が書かれていれば、それで判定する
            load_result login-result login "${attempt}" "${rid}"
            result_final && continue
            login_supervisor_lost "${kind}"
        fi
        now="$(date +%s)"
        if [[ -z "${S_LOGIN_DEADLINE}" && "${JR[deadline]:-}" =~ ^[0-9]+$ ]]; then
            S_LOGIN_URL_AT="${JR[url_at]:-}"; S_LOGIN_DEADLINE="${JR[deadline]}"
            limit=$((S_LOGIN_DEADLINE + LOGIN_WAIT_GRACE_SEC))
        fi
        hb="${JR[heartbeat_at]:-0}"
        [[ "${hb}" =~ ^[0-9]+$ ]] || hb=0
        sup_age="$(helper_value heartbeat_age || echo 999999)"
        [[ "${sup_age}" =~ ^[0-9]+$ ]] || sup_age=999999
        if (( now - hb > HEARTBEAT_STALE_SEC || sup_age > HEARTBEAT_STALE_SEC )); then
            fail "${EXIT_LOGIN_UNKNOWN}" "監視プロセスの heartbeat が ${HEARTBEAT_STALE_SEC} 秒を超えて途絶えています。ログインの結果を判定できません（状態は変更しません）。status で確認し、cleanup を実行してください"
        fi
        if (( now > limit )); then
            request_job_cancel login "${attempt}" || true
            if wait_login_settled "${attempt}" "${rid}"; then
                continue   # 試行の完了を確認できた。最終結果で判定する
            fi
            report_cli_messages
            login_unknown_or_lost login_result_unknown "期限（URL の発行から ${LOGIN_TIMEOUT_SEC} 秒 + ${LOGIN_WAIT_GRACE_SEC} 秒）を過ぎても結果が確定しません（試行 ${attempt}）。停止を依頼しましたが、終了を確認できません"
        fi
        test_hook login_wait_poll
        sleep "${POLL_SEC}"
    done
}

login_supervisor_lost() {
    S_REASON=""
    set_phase cleanup_pending "${EXIT_LOGIN_UNKNOWN}" supervisor_lost_during_login
    fail "${EXIT_LOGIN_UNKNOWN}" "監視プロセス（PID ${S_SUP_PID}）が消失し（${1:-gone}）、ログインの最終結果がありません。Unity CLI の終了コードは不明です。scripts/restore_unity_license.sh cleanup を実行してください（追跡記録に基づいて停止します）"
}

# login の中断（URL の表示前）: CLI の停止を依頼し、終了を確認できた場合だけ prepared に戻す（10.3）
interrupt_login() {
    local status="$1"
    LOGIN_PENDING=0
    CURRENT_STEP="login の中断の後片付け"
    warn "URL の表示前に login を中断しました。監視プロセスに Unity CLI の停止を依頼します"
    request_job_cancel login "${S_LOGIN_ATTEMPTS}" || true
    remove_login_url
    rm -f -- "${S_ISO}/login/messages" 2>/dev/null || true
    [[ "${S_PHASE}" == login_started ]] || return 0
    if wait_login_settled "${S_LOGIN_ATTEMPTS}" "${S_LOGIN_RID}"; then
        set_phase prepared "${status}" login_interrupted
    elif ! supervisor_alive && ! helper_is supervisor alive; then
        set_phase cleanup_pending "${status}" supervisor_lost_during_login
        warn "監視プロセスが消失しています。scripts/restore_unity_license.sh cleanup を実行してください"
    else
        set_phase login_started "${status}" login_interrupted_unknown
        warn "Unity CLI の終了を確認できないため、結果不明として扱います（状態 login_started のまま。追加の login は受け付けません）。login-wait で再確認するか、cleanup を実行してください"
    fi
    return 0
}

# ============================================================================
# activate（7.5・7.6）
# ============================================================================
cmd_activate() {
    prerequisites
    require_state
    case "${S_PHASE}" in
        logged_in) do_activate ;;
        activated)
            # 有効化済み: license status の確認のみ（10.1）
            require_supervisor_for_jobs
            recheck_isolation_or_abort
            if ! run_status_check; then
                fail "${EXIT_STATUS}" "license status で Unity Personal / Assigned を確認できません（状態は activated のまま）"
            fi
            log "有効化済みです（license status: Unity Personal / Assigned）" ;;
        cleaned|verified) log "有効化は完了し、後片付けも済んでいます（状態 ${S_PHASE}）。何もしません" ;;
        *) fail "${EXIT_PREREQ}" "activate を実行できる状態ではありません（状態 ${S_PHASE}。サインインの完了が必要です）" ;;
    esac
    FINISHED=1; exit "${EXIT_OK}"
}

# ジョブ（activate・status）を実行して最終結果を JR に読む。$1: job $2: タイムアウト（監視プロセスが管理）
#   戻り値: 0 最終結果あり / 1 監視プロセスの消失・応答なし（JOB_FAIL に理由）
JOB_FAIL=""
run_cli_job() {
    local job="$1" limit="$2" attempt rid i end
    JOB_FAIL=""
    attempt=$((S_ACT_ATTEMPTS + 1))
    rid="$(random_hex 8)"
    S_ACT_ATTEMPTS="${attempt}"; S_ACT_RID="${rid}"; S_ACT_JOB="${job}"
    [[ "${job}" == activate ]] && S_ACTIVATE_STATE=unknown   # 依頼の前に「成否不明」とする（中断・消失に備える）
    write_current_state || fail "${EXIT_PREREQ}" "状態ファイルを書き込めません: ${CURRENT_STATE}"
    ACTIVE_JOB="${job}"; ACTIVE_JOB_ATTEMPT="${attempt}"
    if ! send_job_request "${job}" "${job}" "${attempt}" "${rid}"; then
        JOB_FAIL="監視プロセスが依頼に ${JOB_RESPONSE_SEC} 秒以内に応答しませんでした"
        return 1
    fi
    if [[ "${RESP_ACCEPTED}" != yes ]]; then
        ACTIVE_JOB=""
        [[ "${job}" == activate ]] && S_ACTIVATE_STATE=""
        write_current_state || true
        JOB_FAIL="監視プロセスが依頼を受け付けませんでした（${RESP_REASON:-不明}）"
        return 1
    fi
    log "Unity CLI（license ${job}）を監視プロセスの子として起動しました（タイムアウト ${limit} 秒。監視プロセスが管理）"
    test_hook "${job}_requested"
    end=$(( $(date +%s) + limit + TERM_WAIT_SEC + 15 ))
    for (( i = 0; ; i++ )); do
        load_result "${job}-result" "${job}" "${attempt}" "${rid}"
        if result_final; then
            ACTIVE_JOB=""
            report_cli_messages
            return 0
        fi
        if [[ "${JR_STATUS}" == invalid || "${JR_STATUS}" == mismatch ]]; then
            JOB_FAIL="結果ファイルを使用できません（${JR_DETAIL}）"
            return 1
        fi
        if (( i % 5 == 4 )) && ! supervisor_alive; then
            load_result "${job}-result" "${job}" "${attempt}" "${rid}"
            result_final && { ACTIVE_JOB=""; report_cli_messages; return 0; }
            ACTIVE_JOB=""
            JOB_FAIL="supervisor_lost"
            return 1
        fi
        if (( $(date +%s) > end )); then
            JOB_FAIL="監視プロセスが期限内に結果を書きませんでした"
            return 1
        fi
        sleep 0.2
    done
}

# license status を実行し、Unity Personal / Assigned を確認する。0: 一致 / 1: 不一致・判定不能（STATUS_DETAIL）
STATUS_DETAIL=""
run_status_check() {
    STATUS_DETAIL=""
    CURRENT_STEP="license status"
    if ! run_cli_job status "${STATUS_TIMEOUT_SEC}"; then
        job_lost_check
        STATUS_DETAIL="判定できません（${JOB_FAIL}）"
        return 1
    fi
    case "${JR[state]}" in
        exited)
            if [[ "${JR[exit_code]}" != 0 ]]; then
                STATUS_DETAIL="license status が終了コード ${JR[exit_code]} で終了しました（判定できません）"; return 1
            fi
            log "license status: Unity Personal=${JR[personal]:-?}、Assigned=${JR[assigned]:-?}"
            if [[ "${JR[personal]:-}" == yes && "${JR[assigned]:-}" == yes ]]; then
                return 0
            fi
            STATUS_DETAIL="license status の出力に Unity Personal と Assigned の両方がありません（Personal=${JR[personal]:-?}、Assigned=${JR[assigned]:-?}）"
            return 1 ;;
        *)
            STATUS_DETAIL="license status が完了しませんでした（${JR[state]}、${JR[reason]:-}。判定できません）"
            return 1 ;;
    esac
}

# 監視プロセスが消失した場合は、有効化の成否不明のまま cleanup_pending にして終了する
job_lost_check() {
    [[ "${JOB_FAIL}" == supervisor_lost ]] || return 0
    [[ "${S_ACTIVATE_STATE}" == ok ]] || S_ACTIVATE_STATE=unknown
    set_phase cleanup_pending "${EXIT_ACTIVATE}" supervisor_lost_during_activate
    fail "${EXIT_ACTIVATE}" "Unity CLI の実行中に監視プロセス（PID ${S_SUP_PID}）が消失しました。有効化の成否は不明です。scripts/restore_unity_license.sh cleanup を実行してください（Unity ID のアカウントページで有効化の状況を確認できます）"
}

# 有効化。activated で戻る。失敗時は終了する
do_activate() {
    CURRENT_STEP="activate"
    section "ライセンスの有効化（復旧セッション ${S_SESSION_ID}）"
    require_supervisor_for_jobs
    recheck_isolation_or_abort
    if [[ "${S_ACTIVATE_STATE}" == unknown ]]; then
        # 前回の activate の成否が不明（中断・タイムアウト）。再度 activate する前に status を確認する
        log "前回の license activate の成否が不明のため、先に license status を確認します"
        if run_status_check; then
            S_ACTIVATE_STATE=ok
            set_phase activated 0 ""
            log "license status で Unity Personal / Assigned を確認しました。license activate は再実行しません"
            return 0
        fi
        fail "${EXIT_STATUS}" "前回の license activate の成否が不明で、license status でも確認できません（${STATUS_DETAIL}）。license activate は再実行しません。status・ログを確認し、cleanup してから prepare からやり直すか、Unity ID のアカウントページで確認してください"
    fi
    CURRENT_STEP="license activate"
    if ! run_cli_job activate "${ACTIVATE_TIMEOUT_SEC}"; then
        job_lost_check
        write_current_state || true
        fail "${EXIT_ACTIVATE}" "license activate の結果を確認できません（${JOB_FAIL}）。成否不明として記録しました。次の activate は先に license status を確認します"
    fi
    case "${JR[state]}" in
        exited)
            if [[ "${JR[exit_code]}" != 0 ]]; then
                S_ACTIVATE_STATE=failed
                set_phase logged_in "${EXIT_ACTIVATE}" activate_failed
                err "license activate が終了コード ${JR[exit_code]} で失敗しました。自動では再試行しません"
                err "有効化の上限に達している可能性があります。その場合は Unity ID のアカウントページで不要になった有効化（過去の VM など）を解除してから再実行してください（このスクリプトはライセンスの返却を行いません）"
                fail "${EXIT_ACTIVATE}" "ライセンスの有効化に失敗しました"
            fi ;;
        *)
            S_ACTIVATE_STATE=unknown
            set_phase logged_in "${EXIT_ACTIVATE}" "activate_${JR[state]}"
            fail "${EXIT_ACTIVATE}" "license activate が ${ACTIVATE_TIMEOUT_SEC} 秒以内に完了しませんでした（${JR[state]}、${JR[reason]:-}）。成否不明として記録しました。次の activate は先に license status を確認します（自動では再試行しません）" ;;
    esac
    log "license activate が終了コード 0 で終了しました。license status で確認します"
    if ! run_status_check; then
        S_ACTIVATE_STATE=unknown
        set_phase logged_in "${EXIT_STATUS}" activate_status_mismatch
        fail "${EXIT_STATUS}" "${STATUS_DETAIL}。成否不明として記録しました（次の activate は先に license status を確認します）"
    fi
    S_ACTIVATE_STATE=ok
    set_phase activated 0 ""
    log "Unity Personal ライセンスを有効化しました（license status: Unity Personal / Assigned）。次は scripts/restore_unity_license.sh cleanup を実行してください"
}

# activate の中断: CLI の停止を依頼し、成否不明として logged_in のままにする（10.3）
interrupt_activate() {
    local status="$1" job="${ACTIVE_JOB}"
    ACTIVE_JOB=""
    CURRENT_STEP="activate の中断の後片付け"
    warn "license ${job} の実行中に中断しました。監視プロセスに Unity CLI の停止を依頼します"
    request_job_cancel "${job}" "${ACTIVE_JOB_ATTEMPT}" || true
    if [[ "${job}" == activate ]]; then
        S_ACTIVATE_STATE=unknown
        warn "有効化の成否は不明です。次の activate は、license activate を再実行する前に license status で確認します"
    fi
    [[ "${S_PHASE}" == logged_in || "${S_PHASE}" == activated ]] && set_phase "${S_PHASE}" "${status}" "${job}_interrupted"
    return 0
}

# ============================================================================
# verify（7.8）
# ============================================================================
cmd_verify() {
    prerequisites
    require_state
    case "${S_PHASE}" in
        cleaned|verified) ;;
        *) fail "${EXIT_PREREQ}" "verify を実行できる状態ではありません（状態 ${S_PHASE}。activate の後に cleanup が完了している必要があります）" ;;
    esac
    do_verify
    FINISHED=1; exit "${EXIT_OK}"
}

do_verify() {
    local item
    CURRENT_STEP="verify"
    section "ライセンスの確認（専用 D-Bus・キーリングなし。Unity Editor の起動）"
    # 復旧セッションのプロセス・隔離ディレクトリが残っていないこと（cleanup の完了）
    if [[ -n "${S_ISO}" && ( -e "${S_ISO}" || -L "${S_ISO}" ) ]]; then
        fail "${EXIT_PREREQ}" "復旧セッションの隔離ディレクトリが残っています（${S_ISO}）。cleanup を完了させてください"
    fi
    init_process_rules
    scan_running_processes "$$" "${BASHPID}"
    for item in "${PROC_ALLOWED[@]+"${PROC_ALLOWED[@]}"}"; do log "許可: ${item}"; done
    if (( ${#PROC_BLOCKED[@]} > 0 )); then
        for item in "${PROC_BLOCKED[@]}"; do err "実行中: ${item}"; done
        fail "${EXIT_PREREQ}" "Blender・Unity 関連のプロセスが実行中です。終了してから verify を実行してください（このスクリプトは終了させません）"
    fi
    [[ -x "${UNITY_RUN}" ]] || fail "${EXIT_PREREQ}" "unity-run がありません: ${UNITY_RUN}"
    # コールド状態: 復旧セッション・既存セッションの D-Bus・キーリングの指定を渡さない（6.3）
    unset DBUS_SESSION_BUS_ADDRESS DBUS_STARTER_ADDRESS DBUS_STARTER_BUS_TYPE GNOME_KEYRING_CONTROL GNOME_KEYRING_PID
    if ! prepare_probe_project; then
        fail "${EXIT_VERIFY_UNKNOWN}" "ライセンス確認用プロジェクトを用意できません（${PROBE_PREPARE_ERROR}）"
    fi
    run_license_probe
    case "${LICENSE_RESULT}" in
        valid)
            set_phase verified 0 ""
            log "Unity Editor がライセンスを認識しました（${LICENSE_DETAIL}）。復旧は完了です" ;;
        invalid)
            set_phase "${S_PHASE}" "${EXIT_VERIFY_INVALID}" verify_invalid
            fail "${EXIT_VERIFY_INVALID}" "Unity Editor のライセンスが無効です（${LICENSE_DETAIL}。ログ ${PROBE_LOG}）。ライセンスファイルの有無だけでは有効と判定していません" ;;
        *)
            set_phase "${S_PHASE}" "${EXIT_VERIFY_UNKNOWN}" verify_undeterminable
            fail "${EXIT_VERIFY_UNKNOWN}" "ライセンスを判定できませんでした（${LICENSE_DETAIL}。ログ ${PROBE_LOG}）。verify を再実行できます" ;;
    esac
}

# ============================================================================
# run（7.9。対話モード）
# ============================================================================
print_split_mode() {
    cat <<'EOS'
run は端末から対話的に実行する必要があります。端末を使えない場合は、次の分割モードで実行してください:
  1. scripts/restore_unity_license.sh prepare
  2. ブラウザで Unity ID にサインインできる状態にしてから:
     scripts/restore_unity_license.sh login --user-ready --detach   （表示された URL をブラウザで開いてサインインする）
  3. scripts/restore_unity_license.sh login-wait
  4. scripts/restore_unity_license.sh activate
  5. scripts/restore_unity_license.sh cleanup
  6. scripts/restore_unity_license.sh verify
EOS
}

cmd_run() {
    local tty=0 ans=""
    if [[ -t 0 && -t 1 ]]; then tty=1; fi
    [[ -n "${TEST_ROOT}" && -n "${CC_MUSE_RESTORE_TEST_ASSUME_TTY:-}" ]] && tty=1
    if (( tty == 0 )); then
        print_split_mode >&2
        FINISHED=1; exit "${EXIT_PREREQ}"
    fi
    prerequisites      # ロックはここで 1 回だけ取得し、各フェーズで取り直さない
    RUN_ACTIVE=1
    do_prepare
    CURRENT_STEP="準備完了の確認"
    section "準備完了の確認"
    printf '%s\n' "ブラウザで Unity ID にサインインできる状態になったら yes と入力してください（${USER_READY_TIMEOUT_SEC} 秒以内。それ以外の入力で中止します）:"
    if ! IFS= read -r -t "${USER_READY_TIMEOUT_SEC}" ans || [[ "${ans}" != yes ]]; then
        fail "${EXIT_LOGIN}" "準備完了を確認できなかったため、URL を発行せずに中止します（後片付けを行います）"
    fi
    log "準備完了を確認しました"
    load_state
    do_login
    do_login_wait
    do_activate
    CURRENT_STEP="後片付け"
    CLEANUP_DONE=1
    if ! cleanup_session; then
        set_phase cleanup_pending "${EXIT_CLEANUP}" cleanup_incomplete
        report_cleanup_pending
        RUN_ACTIVE=0
        fail "${EXIT_CLEANUP}" "有効化は完了しましたが、後片付けが完了していません"
    fi
    set_phase cleaned 0 ""
    log "後片付けが完了しました（状態 cleaned）"
    do_verify
    RUN_ACTIVE=0
    log "run: すべてのフェーズが完了しました"
    FINISHED=1; exit "${EXIT_OK}"
}

# run の途中で失敗・中断した場合の後片付け（7.9）
run_cleanup_on_failure() {
    local status="$1" final
    RUN_ACTIVE=0
    (( CLEANUP_DONE == 0 )) || return 0
    load_state
    [[ "${STATE_STATUS}" == ok ]] || return 0
    case "${S_PHASE}" in
        aborted|cleaned|verified) return 0 ;;
    esac
    CLEANUP_DONE=1
    warn "run の途中で終了するため、後片付けを行います（終了コード ${status}）"
    final=aborted
    [[ "${S_PHASE}" == activated || "${S_ACTIVATE_STATE}" == ok ]] && final=cleaned
    if cleanup_session; then
        set_phase "${final}" "${status}" "${S_REASON:-run_failed}"
        log "後片付けが完了しました（状態 ${final}）"
    else
        set_phase cleanup_pending "${status}" "${S_REASON:-run_failed}"
        report_cleanup_pending
    fi
    return 0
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
    CLEANUP_DONE=1
    if cleanup_session; then
        local final=aborted
        # activate に成功していれば（cleanup_pending からの再実行を含む）cleaned（7.7）
        [[ "${S_PHASE}" == activated || "${S_PHASE}" == cleaned || "${S_PHASE}" == verified || "${S_ACTIVATE_STATE}" == ok ]] && final=cleaned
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
    local d line need="no" age kind tl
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
    say "サインイン試行 : ${S_LOGIN_ATTEMPTS}/${LOGIN_MAX_ATTEMPTS}$( [[ "${S_PHASE}" == login_started && -n "${S_LOGIN_DEADLINE}" ]] && printf '（完了待ち。期限 %s）' "$(date -d "@${S_LOGIN_DEADLINE}" '+%H:%M:%S' 2>/dev/null || echo "${S_LOGIN_DEADLINE}")")"
    [[ -n "${S_ACTIVATE_STATE}" ]] && say "有効化の状態   : ${S_ACTIVATE_STATE}$( [[ "${S_ACTIVATE_STATE}" == unknown ]] && printf '（成否不明。次の activate は先に license status を確認します）')"
    case "${S_PHASE}" in
        preparing|prepared|login_started|logged_in|activated|cleanup_pending) need="yes" ;;
    esac
    if [[ -n "${S_ISO}" ]]; then
        inspect_session || true
        say "  状態         : $(helper_value iso_dir || echo '?')"
        helper_is iso_dir absent || need="yes"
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
        if ! helper_is iso_dir ok; then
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
        tl="$(read_state_value "${S_ISO}/supervisor/self" tracked_limit 2>/dev/null || true)"
        if [[ -n "${tl}" ]]; then
            say "追跡記録の上限 : ${tl}（新しい Unity CLI は起動しません。記録は削除していません。cleanup は実行できます）"
        fi
        while IFS= read -r line; do
            if [[ "${line}" == proc$'\t'* ]]; then
                line="${line#proc$'\t'}"
                say "  PID ${line%%$'\t'*} ${line#*$'\t'}" | tr '\t' ' '
                [[ "${line}" == *$'\t'running || "${line}" == *$'\t'unidentified ]] && need="yes"
            elif [[ "${line}" == procinfo$'\t'* ]]; then
                say "    $(procinfo_text "${line#procinfo$'\t'}")"
            fi
        done <<<"${HELPER_OUT}"
        say "隔離内ソケットの使用: $(helper_value socket_holders || echo '?')（bind されたまま: $(helper_value iso_sockets || echo '?')）"
        say "隔離ディレクトリの参照: $(helper_value iso_refs || echo '?')（参照を確認できない: $(helper_value iso_unverified || echo '?')、警告: $(helper_value iso_warn || echo '?')、開始前の記録: $(helper_value baseline || echo '?')）"
        while IFS= read -r line; do
            case "${line}" in
                job_*$'\t'*)
                    line="${line#job_}"
                    say "Unity CLI（${line%%$'\t'*}）: $(printf '%s' "${line#*$'\t'}" | tr '\t' ' ')（状態 試行 終了コード 理由）" ;;
                untracked_broker$'\t'*)
                    line="${line#untracked_broker$'\t'}"
                    say "追跡外の認証ブローカー: PID ${line//$'\t'/ }（自動では終了しません。不要であることを確認したうえで kill -TERM <PID> で終了してください）" ;;
            esac
        done <<<"${HELPER_OUT}"
    fi
    say "後片付けの要否 : ${need}"
    say "========================================================================"
    FINISHED=1; exit "${EXIT_OK}"
}

# ============================================================================
# 引数
# ============================================================================
LOGIN_USER_READY=no
LOGIN_DETACH=no
main() {
    # 内部用: restore_environment.sh が、自身の取得したロック（fd 8・9）を引き継いで呼び出す場合だけ先頭に付ける（設計書 10.2）。
    # 環境変数ではなく引数で渡す。status は読み取りのみでロックを使わないため対象外
    if [[ "${1:-}" == --lock-held-by-parent ]]; then
        LOCK_FROM_PARENT=yes
        shift
        case "${1:-}" in
            prepare|login|login-wait|activate|cleanup|verify|run) ;;
            *)
                printf '%s\n' "[restore_unity_license] ERROR: --lock-held-by-parent の後には prepare・login・login-wait・activate・cleanup・verify・run のいずれかを指定してください" >&2
                FINISHED=1; exit "${EXIT_ARGS}" ;;
        esac
    fi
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
        login-wait|activate|verify|run)
            SUBCOMMAND="$1"
            if (( $# > 1 )); then
                printf '%s\n' "[restore_unity_license] ERROR: ${1} は引数を取りません（--help で使い方を表示）" >&2
                FINISHED=1; exit "${EXIT_ARGS}"
            fi ;;
        login)
            SUBCOMMAND=login
            shift
            local a
            for a in "$@"; do
                case "${a}" in
                    --user-ready) LOGIN_USER_READY=yes ;;
                    --detach) LOGIN_DETACH=yes ;;
                    *)
                        printf '%s\n' "[restore_unity_license] ERROR: login の引数が不正です: ${a}（login --user-ready [--detach]）" >&2
                        FINISHED=1; exit "${EXIT_ARGS}" ;;
                esac
            done ;;
        *)
            printf '%s\n' "[restore_unity_license] ERROR: 不明なサブコマンドです（--help で使い方を表示）" >&2
            FINISHED=1; exit "${EXIT_ARGS}" ;;
    esac
    case "${SUBCOMMAND}" in
        prepare) cmd_prepare ;;
        status) cmd_status ;;
        cleanup) cmd_cleanup ;;
        login) cmd_login "${LOGIN_USER_READY}" "${LOGIN_DETACH}" ;;
        login-wait) cmd_login_wait ;;
        activate) cmd_activate ;;
        verify) cmd_verify ;;
        run) cmd_run ;;
    esac
}

main "$@"
