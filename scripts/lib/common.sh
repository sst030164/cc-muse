# shellcheck shell=bash
# shellcheck disable=SC2034  # 結果の変数は読み込み側で使う
# restore_environment.sh（および将来の restore_unity_license.sh）の共通処理。
#   - ログ（端末と restore.log。秘密情報は書かない。set -x は使わない）
#   - 確認項目の結果の記録（OK / WARN / NG / SKIP）
#   - 状態ファイル（キー<TAB>値。原子的な置き換え、eval を使わない読み込み）
#   - 独立したプロセスグループでの子プロセスの実行（タイムアウト・メモリ計測・グループ単位の停止）
#
# このファイルは source して使う。読み込んだだけでは何も実行しない。
# 呼び出し側で次の変数を定義すること:
#   LOG_PREFIX       ログの接頭辞（例: restore_environment）
#   RUN_LOG_DIR      呼び出しごとのログディレクトリ（作成前は空でもよい）
#   MAIN_LOG         restore.log のパス
#   KILL_GRACE_SEC   SIGTERM から SIGKILL までの猶予（秒）
#   SELF_PGID        自身のプロセスグループ ID（停止対象から除外する）

# ----------------------------------------------------------------------------
# ログ
# ----------------------------------------------------------------------------
ts() { date '+%Y-%m-%d %H:%M:%S'; }

_log_write() {
    # $1: 出力先（1 = 標準出力、2 = 標準エラー） $2: 行
    if [[ "$1" == 2 ]]; then printf '%s\n' "$2" >&2; else printf '%s\n' "$2"; fi
    if [[ -n "${MAIN_LOG:-}" && -d "${RUN_LOG_DIR:-/nonexistent}" ]]; then
        printf '%s\n' "$2" >>"${MAIN_LOG}" 2>/dev/null || true
    fi
}

log() { _log_write 1 "[$(ts)] [${LOG_PREFIX}] $*"; }
warn() { _log_write 1 "[$(ts)] [${LOG_PREFIX}] WARNING: $*"; }
err() { _log_write 2 "[$(ts)] [${LOG_PREFIX}] ERROR: $*"; }
section() { log "========== $* =========="; }

# 状態ファイル・サマリーに書く値から、タブ・改行・制御文字を取り除く
sanitize_value() {
    printf '%s' "$1" | tr '\t\r\n' '   ' | tr -d '\000-\010\013\014\016-\037\177'
}

# 文字列の SHA-256 の先頭 12 文字（machine-id をログに出すときに使う）
short_hash() {
    printf '%s' "$1" | sha256sum | cut -c1-12
}

# ----------------------------------------------------------------------------
# 確認項目の結果
# ----------------------------------------------------------------------------
# CHECK_ROWS: "項目<TAB>結果<TAB>区分<TAB>説明"（区分: env / proc / git / license / other）
CHECK_ROWS=()
CHECK_NG_ENV=0
CHECK_NG_PROC=0
CHECK_WARN=0

# $1: 項目キー（英数字と _。状態ファイルのキーに使う） $2: OK / WARN / NG / SKIP $3: 区分 $4: 説明
record() {
    local key="$1" status="$2" category="$3" message
    message="$(sanitize_value "$4")"
    CHECK_ROWS+=("${key}"$'\t'"${status}"$'\t'"${category}"$'\t'"${message}")
    case "${status}" in
        NG)
            case "${category}" in
                proc) CHECK_NG_PROC=$((CHECK_NG_PROC + 1)) ;;
                *) CHECK_NG_ENV=$((CHECK_NG_ENV + 1)) ;;
            esac
            err "[NG] ${key}: ${message}" ;;
        WARN) CHECK_WARN=$((CHECK_WARN + 1)); warn "[WARN] ${key}: ${message}" ;;
        *) log "[${status}] ${key}: ${message}" ;;
    esac
}

# ----------------------------------------------------------------------------
# 状態ファイル（キー<TAB>値）
# ----------------------------------------------------------------------------

# ディレクトリを 0700 で作成し、シンボリックリンクでないこと・所有者が自分であることを確認する
#   $1: パス
ensure_private_dir() {
    local dir="$1"
    if [[ -L "${dir}" ]]; then
        err "シンボリックリンクのため使用しません: ${dir}"
        return 1
    fi
    if [[ ! -d "${dir}" ]]; then
        mkdir -p -- "${dir}" 2>/dev/null || { err "ディレクトリを作成できません: ${dir}"; return 1; }
    fi
    if [[ "$(stat -c '%u' -- "${dir}" 2>/dev/null)" != "$(id -u)" ]]; then
        err "所有者が実行ユーザーではないため使用しません: ${dir}"
        return 1
    fi
    chmod 0700 -- "${dir}" 2>/dev/null || { err "権限を 0700 にできません: ${dir}"; return 1; }
    return 0
}

# 状態ファイルを原子的に置き換える。標準入力の内容を書く（キー<TAB>値 の行）
#   $1: 書き込み先
STATE_TMP=""
write_state_file() {
    local dest="$1" dir
    dir="$(dirname -- "${dest}")"
    if [[ -L "${dest}" ]] || { [[ -e "${dest}" ]] && [[ ! -f "${dest}" ]]; }; then
        err "状態ファイルが通常のファイルではないため書き込みません: ${dest}"
        cat >/dev/null
        return 1
    fi
    STATE_TMP="$(mktemp -p "${dir}" ".$(basename -- "${dest}").tmp.XXXXXX")" || { cat >/dev/null; return 1; }
    chmod 0600 -- "${STATE_TMP}"
    cat >"${STATE_TMP}" || { rm -f -- "${STATE_TMP}"; STATE_TMP=""; return 1; }
    sync -- "${STATE_TMP}" 2>/dev/null || true
    mv -f -- "${STATE_TMP}" "${dest}" || { rm -f -- "${STATE_TMP}"; STATE_TMP=""; return 1; }
    STATE_TMP=""
    sync -- "${dir}" 2>/dev/null || true
    return 0
}

# 作成途中の一時状態ファイルを削除する（中断時）
cleanup_state_tmp() {
    if [[ -n "${STATE_TMP}" && -f "${STATE_TMP}" && ! -L "${STATE_TMP}" ]]; then
        rm -f -- "${STATE_TMP}"
    fi
    STATE_TMP=""
}

# 状態ファイルからキーの値を読む（eval を使わない）。所有者が自分で、グループ・その他に書き込み権限がない通常ファイルのみ
#   $1: ファイル $2: キー
read_state_value() {
    local file="$1" want="$2" key value
    [[ -f "${file}" && ! -L "${file}" ]] || return 1
    [[ "$(stat -c '%u' -- "${file}")" == "$(id -u)" ]] || return 1
    (( (8#$(stat -c '%a' -- "${file}")) & 8#022 )) && return 1
    while IFS=$'\t' read -r key value; do
        if [[ "${key}" == "${want}" ]]; then
            printf '%s\n' "${value}"
            return 0
        fi
    done <"${file}"
    return 1
}

# ----------------------------------------------------------------------------
# 子プロセスの実行（独立したプロセスグループ）
# ----------------------------------------------------------------------------
CHILD_PID=""
CHILD_PGID=""
LAST_STATUS=0
LAST_TIMED_OUT=0
LAST_DURATION=0
LAST_PEAK_KIB=0
LAST_MIN_AVAIL_KIB=0

# プロセスグループ ID が停止対象として安全か（自身・init・不正な値には送らない）
is_safe_pgid() {
    local pgid="$1"
    [[ "${pgid}" =~ ^[0-9]+$ ]] || return 1
    (( pgid > 1 )) || return 1
    [[ "${pgid}" != "$$" ]] || return 1
    [[ -z "${SELF_PGID:-}" || "${pgid}" != "${SELF_PGID}" ]] || return 1
    return 0
}

# 指定したプロセスグループに属する、終了していない（ゾンビでない）プロセスを "PID コマンド" 形式で列挙する
group_members() {
    ps -e -o pid=,pgid=,stat=,comm= 2>/dev/null \
        | awk -v g="$1" '$2 == g && $3 !~ /^Z/ {print $1 " " $4}' 2>/dev/null || true
}

# 自身が起動したプロセスグループだけを停止する。SIGTERM → KILL_GRACE_SEC 秒 → SIGKILL
stop_group() {
    local pgid="$1" members waited=0
    [[ -n "${pgid}" ]] || return 0
    if ! is_safe_pgid "${pgid}"; then
        warn "プロセスグループ ID ${pgid} は自身または不正な値のため、シグナルを送りません"
        return 0
    fi
    members="$(group_members "${pgid}")"
    [[ -n "${members}" ]] || return 0
    warn "起動したプロセスグループ ${pgid} を停止します: $(echo "${members}" | tr '\n' ' ')"
    kill -TERM -- "-${pgid}" 2>/dev/null || true
    while [[ -n "$(group_members "${pgid}")" ]] && (( waited < KILL_GRACE_SEC * 5 )); do
        sleep 0.2
        waited=$((waited + 1))
    done
    members="$(group_members "${pgid}")"
    if [[ -n "${members}" ]]; then
        warn "SIGTERM から ${KILL_GRACE_SEC} 秒以内に停止しなかったため SIGKILL を送ります: $(echo "${members}" | tr '\n' ' ')"
        kill -KILL -- "-${pgid}" 2>/dev/null || true
        waited=0
        while [[ -n "$(group_members "${pgid}")" ]] && (( waited < 25 )); do
            sleep 0.2
            waited=$((waited + 1))
        done
    fi
    members="$(group_members "${pgid}")"
    if [[ -n "${members}" ]]; then
        err "プロセスグループ ${pgid} のプロセスが残っています: $(echo "${members}" | tr '\n' ' ')"
        return 1
    fi
    return 0
}

# 実行中の子プロセスとそのプロセスグループを停止する（中断・異常終了時）
stop_child() {
    local pid="${CHILD_PID}" pgid="${CHILD_PGID}"
    [[ -n "${pid}" || -n "${pgid}" ]] || return 0
    stop_group "${pgid}" || true
    # グループを確認できなかった場合は、起動した PID だけを停止する
    if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
        kill -TERM "${pid}" 2>/dev/null || true
        sleep 1
        kill -KILL "${pid}" 2>/dev/null || true
    fi
    if [[ -n "${pid}" ]]; then wait "${pid}" 2>/dev/null || true; fi
    CHILD_PID=""
    CHILD_PGID=""
}

meminfo_kib() {
    # $1: MemAvailable など。読み取り元は MEMINFO_FILE（既定 /proc/meminfo）
    awk -v key="$1:" '$1 == key {print $2; exit}' "${MEMINFO_FILE:-/proc/meminfo}" 2>/dev/null || echo 0
}

# 指定 PID の子孫と、指定プロセスグループに属するプロセスの RSS 合計（KiB）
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

# コマンドを独立したプロセスグループ（setsid）で実行し、終了またはタイムアウトまで待つ。
# 終了コードは LAST_STATUS（タイムアウト時は 124、LAST_TIMED_OUT=1）。このスクリプト自体は止めない。
# 標準入力は /dev/null、ロック用のファイル記述子（8・9）は引き継がない。
#   $1: タイムアウト（秒） $2: 標準出力・標準エラーの保存先 $3...: コマンド
run_supervised() {
    local limit="$1" out_file="$2"; shift 2
    local start now peak=0 min_avail rss avail tick=0 tries=0 pgid=""
    start="$(date +%s)"
    min_avail="$(meminfo_kib MemAvailable)"
    LAST_TIMED_OUT=0

    setsid -w "$@" >"${out_file}" 2>&1 </dev/null 8>&- 9>&- &
    CHILD_PID=$!
    # setsid によりリーダーの PID がプロセスグループ ID になる。確認できるまではグループ単位のシグナルに使わない
    CHILD_PGID=""
    while (( tries < 50 )); do
        pgid="$(ps -o pgid= -p "${CHILD_PID}" 2>/dev/null | tr -d ' ' || true)"
        if [[ "${pgid}" == "${CHILD_PID}" ]] && is_safe_pgid "${pgid}"; then
            CHILD_PGID="${pgid}"
            break
        fi
        [[ -n "${pgid}" ]] || break   # 既に終了している
        sleep 0.05
        tries=$((tries + 1))
    done
    if [[ -z "${CHILD_PGID}" && -z "${pgid}" ]]; then
        CHILD_PGID="${CHILD_PID}"     # 即座に終了した場合。残ったプロセスの確認にだけ使う（is_safe_pgid で再確認する）
    elif [[ -z "${CHILD_PGID}" ]]; then
        warn "子プロセス（PID ${CHILD_PID}）のプロセスグループを確認できません。停止時はこのプロセスのみを対象にします"
    fi

    while kill -0 "${CHILD_PID}" 2>/dev/null; do
        if (( tick % 5 == 0 )); then
            rss="$(tree_rss_kib "${CHILD_PID}" "${CHILD_PGID}")" || rss=0
            avail="$(meminfo_kib MemAvailable)" || avail="${min_avail}"
            (( ${rss:-0} > peak )) && peak="${rss}"
            (( ${avail:-0} > 0 && ${avail:-0} < ${min_avail:-0} )) && min_avail="${avail}"
        fi
        tick=$((tick + 1))
        now="$(date +%s)"
        if (( now - start >= limit )); then
            LAST_TIMED_OUT=1
            warn "タイムアウト（${limit} 秒）のため、起動したプロセスグループを停止します"
            break
        fi
        sleep 0.2
    done

    if (( LAST_TIMED_OUT == 1 )); then
        stop_child
        LAST_STATUS=124
    else
        LAST_STATUS=0
        wait "${CHILD_PID}" || LAST_STATUS=$?
        CHILD_PID=""
        # リーダーの終了後も同じグループに残ったプロセスは停止する（次の処理と並行させない）
        if [[ -n "${CHILD_PGID}" && -n "$(group_members "${CHILD_PGID}")" ]]; then
            warn "コマンドの終了後もプロセスが残っています。停止します"
            stop_group "${CHILD_PGID}" || true
        fi
        CHILD_PGID=""
    fi
    LAST_DURATION=$(( $(date +%s) - start ))
    LAST_PEAK_KIB="${peak}"
    LAST_MIN_AVAIL_KIB="${min_avail}"
}
