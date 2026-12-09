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
#   1. 事前確認（実行環境・必要コマンド・同時実行の有無・リポジトリの状態）
#   2. 検証用コピーの作成（固定パス。git archive HEAD:unity）と Unity 起動確認・ライセンスエラー検知
#   3. Blender による sample_house.fbx の生成（scripts/run_blender_sample.sh）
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
#   60       事前確認の失敗（コマンド・ファイルがない、他の Blender/Unity が実行中 など）
#   61       リポジトリの状態が不正（main でない、未コミットの変更がある、最新の main でない など）
#   62       検証用コピーの作成に失敗（固定パス以外の指定、危険なパス、git archive の失敗を含む）
#   63       Blender の処理が失敗
#   64       FBX の検証に失敗
#   65       WebGL 成果物の検証に失敗
#   66       ZIP の作成・検証に失敗
#   2        引数が不正
#   130/143  SIGINT / SIGTERM による中断

set -Eeuo pipefail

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
readonly TESTS_ROOT="/home/hatch/workspace/tests/cc-muse"
readonly TEST_PROJECT_FIXED="${TESTS_ROOT}/unity-repo-test"
readonly TEST_COPY_MARKER=".cc-muse-test-copy"           # パイプラインが作成した検証用コピーの目印
readonly TEST_STAGING_PREFIX="${TESTS_ROOT}/.unity-repo-test.staging."  # git archive の展開先（一時）
TEST_PROJECT_REQUESTED="${TEST_PROJECT:-${TEST_PROJECT_FIXED}}"
TEST_PROJECT="${TEST_PROJECT_FIXED}"

BLENDER_OUTPUT_DIR="${BLENDER_OUTPUT_DIR:-/home/hatch/workspace/output/cc-muse/blender/sample-house}"
WEBGL_OUTPUT_DIR="${WEBGL_OUTPUT_DIR:-/home/hatch/workspace/output/cc-muse/unity/sample-house-webgl}"
ZIP_PATH="${ZIP_PATH:-/home/hatch/workspace/output/cc-muse/unity/sample-house-webgl.zip}"
LOG_ROOT="${LOG_ROOT:-/home/hatch/workspace/logs/cc-muse}"

FBX_NAME="sample_house.fbx"
FETCH_TIMEOUT_SEC=120
MEM_WARN_MIB=600          # 実行前の MemAvailable がこれを下回ると警告（処理は継続）
MONITOR_INTERVAL_SEC=1
KILL_GRACE_SEC=15         # 中断時、SIGTERM から SIGKILL までの猶予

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

usage() { sed -n '2,32p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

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

# プロセスグループ ID が停止対象として安全か（パイプライン自身・init・不正な値には送らない）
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

# プロセスグループを停止する。リーダーが先に終了していても、同じグループに残ったプロセスを停止する。
# SIGTERM を送り、KILL_GRACE_SEC 秒以内に終了しなければ SIGKILL を送る。
stop_group() {
    local pgid="$1" members waited=0
    [[ -n "${pgid}" ]] || return 0
    if ! is_safe_pgid "${pgid}"; then
        warn "プロセスグループ ID ${pgid} はパイプライン自身または不正な値のため、シグナルを送りません"
        return 0
    fi
    members="$(group_members "${pgid}")"
    [[ -n "${members}" ]] || return 0

    warn "プロセスグループ ${pgid} のプロセスを停止します: $(echo "${members}" | tr '\n' ' ')"
    kill -TERM -- "-${pgid}" 2>/dev/null || true
    while [[ -n "$(group_members "${pgid}")" ]] && (( waited < KILL_GRACE_SEC )); do
        sleep 1
        waited=$((waited + 1))
    done
    members="$(group_members "${pgid}")"
    if [[ -n "${members}" ]]; then
        warn "SIGTERM から ${KILL_GRACE_SEC} 秒以内に停止しなかったため SIGKILL を送ります: $(echo "${members}" | tr '\n' ' ')"
        kill -KILL -- "-${pgid}" 2>/dev/null || true
        waited=0
        while [[ -n "$(group_members "${pgid}")" ]] && (( waited < 5 )); do
            sleep 1
            waited=$((waited + 1))
        done
    fi
    members="$(group_members "${pgid}")"
    if [[ -n "${members}" ]]; then
        err "プロセスグループ ${pgid} のプロセスが残っています: $(echo "${members}" | tr '\n' ' ')"
    fi
}

# 監視中の子プロセスとそのプロセスグループを停止する（バックグラウンドプロセスを残さない）
stop_child() {
    local pid="${CHILD_PID}" pgid="${CHILD_PGID}"
    [[ -n "${pid}" || -n "${pgid}" ]] || return 0
    stop_group "${pgid}"
    # プロセスグループの特定に失敗した場合など、リーダーだけが残っている場合は直接停止する
    if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
        kill -TERM "${pid}" 2>/dev/null || true
        sleep 1
        kill -KILL "${pid}" 2>/dev/null || true
    fi
    if [[ -n "${pid}" ]]; then wait "${pid}" 2>/dev/null || true; fi
    CHILD_PID=""
    CHILD_PGID=""
}

# 作成途中の一時ファイル・一時ディレクトリを削除する（パイプラインが作成した固定パターンのものだけ）
cleanup_temporaries() {
    if [[ -n "${ZIP_TMP}" && -f "${ZIP_TMP}" && ! -L "${ZIP_TMP}" ]]; then
        rm -f -- "${ZIP_TMP}" && log "作成途中の一時 ZIP を削除しました: ${ZIP_TMP}"
    fi
    ZIP_TMP=""
    if [[ -n "${STAGING_DIR}" ]]; then
        remove_staging_dir "${STAGING_DIR}"
    fi
    STAGING_DIR=""
}

on_signal() {
    local signal="$1" code="$2"
    trap - INT TERM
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
    cleanup_temporaries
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
    awk -v key="$1:" '$1 == key {print $2; exit}' /proc/meminfo 2>/dev/null || echo 0
}

swap_used_kib() {
    local total free
    total="$(meminfo_kib SwapTotal)"; free="$(meminfo_kib SwapFree)"
    echo $(( ${total:-0} - ${free:-0} ))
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

fmt_mib() { awk -v k="${1:-0}" 'BEGIN { printf "%.0f MiB", k / 1024 }'; }

show_memory() {
    log "メモリ状況（$1）:"
    if command -v free >/dev/null 2>&1; then
        free -h | sed 's/^/    /' | tee -a "${PIPELINE_LOG}"
    fi
    local avail
    avail="$(meminfo_kib MemAvailable)"
    log "MemAvailable: $(fmt_mib "${avail}")、スワップ使用量: $(fmt_mib "$(swap_used_kib)")"
    if (( ${avail:-0} / 1024 < MEM_WARN_MIB )); then
        warn "空きメモリが ${MEM_WARN_MIB} MiB 未満です。他のプロセスを停止してから実行することを推奨します（処理は継続します）"
    fi
}

# コマンドを独立したプロセスグループで実行し、終了まで子孫プロセス込みのメモリを監視する。
# 結果は LAST_* に格納する。コマンドの終了コードはそのまま LAST_STATUS に入れる（このスクリプトは止めない）。
#   $1: 標準出力・標準エラーの保存先
#   $2...: コマンド
run_monitored() {
    local out_file="$1"; shift
    local start peak=0 min_avail max_swap rss avail swap
    start="$(date +%s)"
    min_avail="$(meminfo_kib MemAvailable)"
    max_swap="$(swap_used_kib)"

    # setsid: 独立したプロセスグループで実行し、中断時にグループごと停止できるようにする
    # 9>&-  : パイプラインのロック用ファイル記述子を子プロセスに引き継がない
    setsid -w "$@" >"${out_file}" 2>&1 </dev/null 9>&- &
    CHILD_PID=$!
    # setsid によりリーダーの PID がそのままプロセスグループ ID になる。
    # 実際にそうなったことを確認できるまでは、グループ単位のシグナル送信に使わない。
    CHILD_PGID=""
    local tries=0 pgid
    while (( tries < 50 )); do
        pgid="$(ps -o pgid= -p "${CHILD_PID}" 2>/dev/null | tr -d ' ' || true)"
        if [[ "${pgid}" == "${CHILD_PID}" ]] && is_safe_pgid "${pgid}"; then
            CHILD_PGID="${pgid}"
            break
        fi
        [[ -n "${pgid}" ]] || break   # 既に終了している
        sleep 0.1
        tries=$((tries + 1))
    done
    if [[ -z "${CHILD_PGID}" ]] && kill -0 "${CHILD_PID}" 2>/dev/null; then
        warn "子プロセス（PID ${CHILD_PID}）のプロセスグループを確認できません。中断時はこのプロセスのみを停止します"
    fi
    if [[ -z "${CHILD_PGID}" && -z "${pgid}" ]]; then
        CHILD_PGID="${CHILD_PID}"   # 即座に終了した場合。残ったプロセスの確認にだけ使う（is_safe_pgid で再確認する）
    fi

    while kill -0 "${CHILD_PID}" 2>/dev/null; do
        rss="$(tree_rss_kib "${CHILD_PID}" "${CHILD_PGID}")" || rss=0
        avail="$(meminfo_kib MemAvailable)" || avail="${min_avail}"
        swap="$(swap_used_kib)" || swap="${max_swap}"
        (( ${rss:-0} > peak )) && peak="${rss}"
        (( ${avail:-0} > 0 && ${avail:-0} < min_avail )) && min_avail="${avail}"
        (( ${swap:-0} > max_swap )) && max_swap="${swap}"
        sleep "${MONITOR_INTERVAL_SEC}"
    done

    LAST_STATUS=0
    wait "${CHILD_PID}" || LAST_STATUS=$?
    CHILD_PID=""
    # リーダーの終了後も同じグループにプロセスが残っていれば停止する（次のステップと並行させない）
    if [[ -n "${CHILD_PGID}" && -n "$(group_members "${CHILD_PGID}")" ]]; then
        warn "コマンドの終了後もプロセスが残っています。停止してから次へ進みます"
        stop_group "${CHILD_PGID}"
    fi
    CHILD_PGID=""
    LAST_DURATION=$(( $(date +%s) - start ))
    LAST_PEAK_KIB="${peak}"
    LAST_MIN_AVAIL_KIB="${min_avail}"
    LAST_MAX_SWAP_KIB="${max_swap}"
    log "終了コード ${LAST_STATUS}、処理時間 ${LAST_DURATION} 秒、ピークメモリ（子プロセス込み、${MONITOR_INTERVAL_SEC} 秒間隔のサンプリング）$(fmt_mib "${peak}")、最小 MemAvailable $(fmt_mib "${min_avail}")、最大スワップ使用量 $(fmt_mib "${max_swap}")"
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
        echo
        for row in "${SUMMARY_NOTES[@]+"${SUMMARY_NOTES[@]}"}"; do
            echo "- ${row}"
        done
        echo
        echo "ログ           : ${RUN_LOG_DIR}"
        echo "=================================================================="
    } | tee "${SUMMARY_FILE}" 2>/dev/null || true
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
        fail "${EXIT_LICENSE}" "Unity のライセンスエラーを検知しました。ログ: ${log_file}"
    fi
}

# unity-run を逐次実行する。終了コードは LAST_STATUS に入る
#   $1: ログ名 $2...: 追加の引数
run_unity() {
    local name="$1"; shift
    local log_file="${RUN_LOG_DIR}/unity_${name}.log"
    local out_file="${RUN_LOG_DIR}/unity_${name}.stdout.log"
    log "Unity を実行します: ${name}（ログ: ${log_file}）"
    run_monitored "${out_file}" "${UNITY_RUN}" \
        -batchmode -nographics -quit \
        -projectPath "${TEST_PROJECT}" \
        -logFile "${log_file}" \
        "$@"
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
        fail "${EXIT_PRECHECK}" "Blender・Unity Editor、または判別できない Unity・Blender 関連プロセスが実行中です。終了してから実行してください（コマンドライン引数はログに出力していません）"
    fi
    log "実行中の Blender・Unity Editor はありません"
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
        fail "${EXIT_PRECHECK}" "必要なコマンドがありません: ${missing[*]}"
    fi

    [[ -x "${UNITY_RUN}" ]] || fail "${EXIT_PRECHECK}" "unity-run が見つからないか実行できません: ${UNITY_RUN}"
    [[ -x "${BLENDER_BIN}" ]] || fail "${EXIT_PRECHECK}" "Blender が見つからないか実行できません: ${BLENDER_BIN}"
    [[ -d "${REPO_DIR}/.git" ]] || fail "${EXIT_PRECHECK}" "リポジトリが見つかりません: ${REPO_DIR}"
    [[ -f "${REPO_DIR}/scripts/run_blender_sample.sh" ]] || fail "${EXIT_PRECHECK}" "scripts/run_blender_sample.sh が見つかりません"
    log "unity-run    : ${UNITY_RUN}"
    log "Blender      : ${BLENDER_BIN} -> $(readlink -f "${BLENDER_BIN}")"
    log "リポジトリ   : ${REPO_DIR}"

    # パイプラインの多重起動を防ぐ（ロックはスクリプト終了時に自動で解放される）
    mkdir -p "${LOG_ROOT}/pipeline"
    exec 9>"${LOG_ROOT}/pipeline/.run_pipeline.lock"
    flock -n 9 || fail "${EXIT_PRECHECK}" "別の run_pipeline.sh が実行中です"

    # Blender・Unity が他で実行中なら開始しない（並列実行を避ける）。Unity CLI の認証ブローカーだけは許可する
    init_process_rules
    check_running_processes

    check_repository

    # 検証用コピーのパス（削除はしない。固定パス以外が指定されていればここで停止する）
    check_test_project_path
    check_existing_test_copy
    local leftover
    for leftover in "${TEST_STAGING_PREFIX}"*; do
        [[ -e "${leftover}" ]] || continue
        warn "以前の実行で残った一時ディレクトリがあります（自動では削除しません。内容を確認して手動で削除してください）: ${leftover}"
    done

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
        timeout "${FETCH_TIMEOUT_SEC}" git -C "${REPO_DIR}" pull --ff-only "${GIT_REMOTE}" "${GIT_BRANCH}" \
            || fail "${EXIT_GIT}" "git pull に失敗しました"
    fi

    if (( DO_FETCH == 1 )); then
        log "最新の ${GIT_REMOTE}/${GIT_BRANCH} を確認します（git fetch、最大 ${FETCH_TIMEOUT_SEC} 秒）"
        timeout "${FETCH_TIMEOUT_SEC}" git -C "${REPO_DIR}" fetch --quiet "${GIT_REMOTE}" "${GIT_BRANCH}" \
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
    for dir in /home/hatch /home/hatch/workspace /home/hatch/workspace/tests "${TESTS_ROOT}"; do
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
step_blender() {
    CURRENT_STEP="3. Blender（FBX 生成）"
    section "${CURRENT_STEP}"
    show_memory "Blender 実行前"

    local fbx="${BLENDER_OUTPUT_DIR}/${FBX_NAME}" start
    start="$(date +%s)"
    log "scripts/run_blender_sample.sh を実行します（出力先: ${BLENDER_OUTPUT_DIR}）"
    run_monitored "${RUN_LOG_DIR}/blender.stdout.log" \
        "${REPO_DIR}/scripts/run_blender_sample.sh" \
        --output-dir "${BLENDER_OUTPUT_DIR}" \
        --log-dir "${RUN_LOG_DIR}/blender" \
        --blender "${BLENDER_BIN}"

    if (( LAST_STATUS != 0 )); then
        tail -n 20 "${RUN_LOG_DIR}/blender.stdout.log" | sed 's/^/    /' | tee -a "${PIPELINE_LOG}" || true
        add_row "${CURRENT_STEP}" "失敗" "${LAST_STATUS}"
        fail "${EXIT_BLENDER}" "Blender の処理が失敗しました（run_blender_sample.sh の終了コード ${LAST_STATUS}）。ログ: ${RUN_LOG_DIR}/blender.stdout.log"
    fi

    # FBX の検証（存在・サイズ・今回の実行で更新されたこと）
    if [[ ! -f "${fbx}" ]]; then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_FBX}"
        fail "${EXIT_FBX}" "FBX が見つかりません: ${fbx}"
    fi
    local size mtime
    size="$(stat -c %s "${fbx}")"; mtime="$(stat -c %Y "${fbx}")"
    if (( size == 0 )); then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_FBX}"
        fail "${EXIT_FBX}" "FBX のサイズが 0 バイトです: ${fbx}"
    fi
    if (( mtime < start )); then
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_FBX}"
        fail "${EXIT_FBX}" "FBX が今回の実行で更新されていません: ${fbx}"
    fi
    log "FBX: ${fbx}（${size} bytes）"
    add_row "${CURRENT_STEP}" "成功" 0
}

# ============================================================================
# 4. Unity シーン生成
# ============================================================================
step_scene() {
    CURRENT_STEP="4. Unity（シーン生成）"
    section "${CURRENT_STEP}"
    show_memory "Unity 実行前"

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
# ZIP の作成・検証（python3 標準ライブラリの zipfile を使う。引数: 成果物ディレクトリ 出力先）
ZIP_PY='
import fnmatch, os, sys, zipfile

src, dst = sys.argv[1], sys.argv[2]
root_name = os.path.basename(os.path.normpath(src))
excluded_patterns = ["*.ulf", "*.alf", "*.log", ".env", ".env.*", "*.pem", "*.key",
                     "id_rsa*", "id_ed25519*", "credentials*", "secrets*"]
added, skipped = 0, []
with zipfile.ZipFile(dst, "w", compression=zipfile.ZIP_DEFLATED) as zf:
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
with zipfile.ZipFile(dst) as zf:
    bad = zf.testzip()
    if bad is not None:
        sys.exit(f"zip: CRC error in {bad}")
    if f"{root_name}/index.html" not in zf.namelist():
        sys.exit(f"zip: {root_name}/index.html not found")
print("zip: integrity OK")
'

step_zip() {
    CURRENT_STEP="7. ZIP 作成"
    section "${CURRENT_STEP}"

    local zip_dir zip_tmp
    zip_dir="$(dirname "${ZIP_PATH}")"
    zip_tmp="${zip_dir}/.$(basename "${ZIP_PATH}").tmp"
    mkdir -p "${zip_dir}"
    [[ ! -L "${zip_tmp}" && ! -d "${zip_tmp}" ]] || fail "${EXIT_ZIP}" "一時 ZIP のパスにファイル以外のものがあります: ${zip_tmp}"
    rm -f -- "${zip_tmp}"

    # 一時ファイルに作成・検証してから置き換える（失敗・中断時は一時ファイルを削除し、既存の ZIP は変更しない）。
    # 成果物フォルダごと格納する（展開すると <フォルダ名>/index.html になる）。
    # シンボリックリンク、ライセンス・認証情報・ログに該当するファイルは含めない。
    # 中断時に停止できるよう、Blender・Unity と同じく独立したプロセスグループで実行する。
    ZIP_TMP="${zip_tmp}"
    run_monitored "${RUN_LOG_DIR}/zip.stdout.log" python3 -I -c "${ZIP_PY}" "${WEBGL_OUTPUT_DIR}" "${zip_tmp}"
    sed 's/^/    /' "${RUN_LOG_DIR}/zip.stdout.log" | tee -a "${PIPELINE_LOG}" || true
    if (( LAST_STATUS != 0 )); then
        rm -f -- "${zip_tmp}"; ZIP_TMP=""
        add_row "${CURRENT_STEP}" "失敗" "${EXIT_ZIP}"
        fail "${EXIT_ZIP}" "ZIP の作成または検証に失敗しました（既存の ZIP は変更していません。詳細: ${RUN_LOG_DIR}/zip.stdout.log）"
    fi

    mv -f -T -- "${zip_tmp}" "${ZIP_PATH}" || fail "${EXIT_ZIP}" "ZIP を配置できません: ${ZIP_PATH}"
    ZIP_TMP=""

    local size sha
    size="$(stat -c %s "${ZIP_PATH}")"
    sha="$(sha256sum "${ZIP_PATH}" | awk '{print $1}')"
    log "ZIP: ${ZIP_PATH}"
    log "  サイズ : ${size} bytes"
    log "  SHA256 : ${sha}"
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

    mkdir -p "${RUN_LOG_DIR}"
    log "パイプラインを開始します（実行 ID ${RUN_ID}、ログ ${RUN_LOG_DIR}）"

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
