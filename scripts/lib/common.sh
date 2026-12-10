# shellcheck shell=bash
# shellcheck disable=SC2034  # 結果の変数は読み込み側で使う
# restore_environment.sh（および将来の restore_unity_license.sh）の共通処理。
#   - ログ（端末と restore.log。秘密情報は書かない。set -x は使わない）
#   - 確認項目の結果の記録（OK / WARN / NG / SKIP）
#   - 状態ファイル（キー<TAB>値。原子的な置き換え、eval を使わない読み込み）
#   - 独立したプロセスグループでの子プロセスの実行（タイムアウト・メモリ計測）と、
#     識別情報（PID・starttime・PGID）を再確認したうえでの停止（scripts/lib/owned_group.py）
#
# このファイルは source して使う。読み込んだだけでは何も実行しない。
# 呼び出し側で次の変数を定義すること:
#   LOG_PREFIX       ログの接頭辞（例: restore_environment）
#   RUN_LOG_DIR      呼び出しごとのログディレクトリ（作成前は空でもよい）
#   MAIN_LOG         restore.log のパス
#   KILL_GRACE_SEC   SIGTERM から SIGKILL までの猶予（秒）
#   TEST_ROOT        テスト用のルート（実環境では空。空でない場合だけテスト用の指定を受け付ける）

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
    local owner me
    owner="$(stat -c '%u' -- "${dir}" 2>/dev/null || true)"; me="$(id -u)"
    if [[ "${owner}" != "${me}" ]]; then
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
    # Bash 5.2 では [[ ]] 内のコマンド置換中の SIGINT で trap が壊れることがあるため、先に変数へ代入する
    local file="$1" want="$2" key value owner me
    [[ -f "${file}" && ! -L "${file}" ]] || return 1
    owner="$(stat -c '%u' -- "${file}")"; me="$(id -u)"
    [[ "${owner}" == "${me}" ]] || return 1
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
# 子プロセスの実行と停止
#
# 子プロセスは setsid で独立したセッション・プロセスグループにして起動し、起動直後に
# PID・starttime（/proc/PID/stat の 22 番目）・PGID・セッション ID を記録する。
# PGID = セッション ID = PID であることを確認できた場合だけ、そのグループを「自分が起動したもの」とする。
# 停止は owned_group.py が行い、各プロセスの識別情報を再確認してから pidfd でシグナルを送る（pidfd は必須。
# pidfd を使えない場合はシグナルを送らず、停止の失敗とする）。
# 識別情報を確認できない場合はシグナルを送らず、停止の失敗として報告する（LAST_STOP_FAILED=1）。
# 既存の Unity・Blender・認証関連のプロセスは別のセッションにあるため、停止の対象にならない。
# ----------------------------------------------------------------------------
OWNED_GROUP_HELPER="$(dirname -- "${BASH_SOURCE[0]}")/owned_group.py"
OWNED_KILL_WAIT_SEC=5
CHILD_PID=""
CHILD_START=""            # 起動したプロセスの starttime（クロックティック）
CHILD_PGID=""             # 確認できたプロセスグループ ID（= CHILD_PID）。確認できなければ空
LAST_STATUS=0
LAST_TIMED_OUT=0
LAST_STOP_FAILED=0        # 直近の run_supervised で、起動したプロセスを停止・確認できなかった
LAST_DURATION=0
LAST_PEAK_KIB=0
LAST_MIN_AVAIL_KIB=0
STOP_FAILURES=()          # 停止・確認に失敗した内容（サマリー用）

# /proc/PID/stat を読み、PI_STATE・PI_PGID・PI_SID・PI_START に入れる（実際の /proc を読む）。
# なければ 1 を返す。サブシェルを使わない（set -e・ERR の影響を受けないように条件文の中で呼ぶ）
PI_STATE=""; PI_PGID=""; PI_SID=""; PI_START=""
proc_identity() {
    local stat="" rest
    local -a f
    PI_STATE=""; PI_PGID=""; PI_SID=""; PI_START=""
    if ! read -r stat <"/proc/$1/stat"; then
        [[ -n "${stat}" ]] || return 1
    fi 2>/dev/null
    [[ "${stat}" == *") "* ]] || return 1
    rest="${stat##*) }"
    read -r -a f <<<"${rest}"
    if (( ${#f[@]} <= 19 )); then return 1; fi
    PI_STATE="${f[0]}"; PI_PGID="${f[2]}"; PI_SID="${f[3]}"; PI_START="${f[19]}"
    return 0
}

# 起動したプロセス（CHILD_PID）が、記録した starttime のまま動いているか（ゾンビは終了とみなす）
child_alive() {
    [[ -n "${CHILD_PID}" && -n "${CHILD_START}" ]] || return 1
    proc_identity "${CHILD_PID}" || return 1
    [[ "${PI_START}" == "${CHILD_START}" && "${PI_STATE}" != Z && "${PI_STATE}" != X ]]
}

# プロセスが終了済み（存在しない、またはゾンビ）か
proc_done() {
    if proc_identity "$1"; then [[ "${PI_STATE}" == Z || "${PI_STATE}" == X ]]; else return 0; fi
}

# PGID が PID と等しいプロセス（グループのメンバー）が残っているか。PID・PGID の数値だけで判定する（報告用）
group_has_processes() {
    ps -e -o pgid=,stat= 2>/dev/null | awk -v g="$1" '$1 == g && $2 !~ /^Z/ {found = 1} END {exit !found}'
}

stop_failed() {
    # $1: 内容
    LAST_STOP_FAILED=1
    STOP_FAILURES+=("$1")
    err "$1"
}

# 起動した子プロセスとそのプロセスグループを停止する（タイムアウト・中断・終了後の残留）。
# 識別情報を確認できない場合はシグナルを送らない。
stop_child() {
    local pid="${CHILD_PID}" start="${CHILD_START}" pgid="${CHILD_PGID}" rc kind line
    [[ -n "${pid}" ]] || return 0
    CHILD_PID=""; CHILD_START=""; CHILD_PGID=""

    if [[ -z "${start}" ]]; then
        if kill -0 "${pid}" 2>/dev/null || group_has_processes "${pid}"; then
            stop_failed "起動したプロセス（PID ${pid}）の識別情報（starttime）を記録できなかったため、シグナルを送りません。PID ${pid} とプロセスグループ ${pid} を手動で確認してください"
        fi
        return 0
    fi
    # PGID を起動中に確認できなかった場合も、判定は owned_group.py に任せる
    # （リーダーの PGID・セッション ID・starttime が一致しなければ、シグナルを送らずに拒否する）
    [[ -n "${pgid}" ]] || pgid="${pid}"

    local -a extra=()
    if [[ -n "${TEST_ROOT:-}" ]]; then
        [[ -z "${CC_MUSE_RESTORE_TEST_PAUSE_BEFORE_SIGNAL:-}" ]] || extra+=(--test-pause-before-signal "${TEST_ROOT}/pause.before_signal")
        [[ -z "${CC_MUSE_RESTORE_TEST_SUPPRESS_KILL:-}" ]] || extra+=(--test-suppress-kill)
        [[ -z "${CC_MUSE_RESTORE_TEST_NO_PIDFD:-}" ]] || extra+=(--test-no-pidfd)
        [[ -z "${CC_MUSE_RESTORE_TEST_PIDFD_OPEN_ERROR:-}" ]] || extra+=(--test-pidfd-open-error)
    fi
    rc=""
    while IFS=$'\t' read -r kind line; do
        case "${kind}" in
            rc) rc="${line}" ;;
            none) ;;
            refused|remaining|unidentifiable|failed) err "プロセスの停止: ${line}" ;;
            *) warn "プロセスの停止: ${line}" ;;
        esac
    done < <(python3 -I "${OWNED_GROUP_HELPER}" stop --leader "${pid}" --start "${start}" --pgid "${pgid}" \
                 --grace "${KILL_GRACE_SEC}" --kill-wait "${OWNED_KILL_WAIT_SEC}" "${extra[@]+"${extra[@]}"}" 8>&- 9>&- 2>&1; printf 'rc\t%s\n' "$?")
    [[ "${rc}" =~ ^[0-9]+$ ]] || rc=1
    case "${rc}" in
        0) ;;
        3) stop_failed "起動したプロセスグループ ${pgid} の真正性を確認できなかったため、シグナルを送っていません。手動で確認してください" ;;
        4) stop_failed "起動したプロセスグループ ${pgid} のプロセスが SIGKILL の後も残っています。手動で確認してください" ;;
        5) stop_failed "起動したプロセスグループ ${pgid} に、識別・停止できないプロセスがあります（pidfd を使えない、識別情報を読み取れない など）。そのプロセスにはシグナルを送っていません。手動で確認してください" ;;
        *) stop_failed "起動したプロセスグループ ${pgid} の停止処理に失敗しました（終了コード ${rc}）。手動で確認してください" ;;
    esac
    # 停止できた場合だけ終了状態を回収する（残っている・確認できない場合は待たない）
    if (( rc == 0 )); then reap_if_done "${pid}"; fi
}

# 起動したプロセスが終了済み（ゾンビまたは回収済み）なら終了状態を回収する。動いていれば待たない
reap_if_done() {
    if proc_done "$1"; then wait "$1" 2>/dev/null || true; fi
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

# コマンドを独立したセッション・プロセスグループ（setsid）で実行し、終了またはタイムアウトまで待つ。
# 終了コードは LAST_STATUS（タイムアウト時は 124、LAST_TIMED_OUT=1）。停止・確認に失敗した場合は LAST_STOP_FAILED=1。
# 標準入力は /dev/null、ロック用のファイル記述子（8・9）は引き継がない。
#   $1: タイムアウト（秒） $2: 標準出力・標準エラーの保存先 $3...: コマンド
run_supervised() {
    local limit="$1" out_file="$2"; shift 2
    local start_epoch now peak=0 min_avail rss avail tick=0 tries=0
    start_epoch="$(date +%s)"
    min_avail="$(meminfo_kib MemAvailable)"
    LAST_TIMED_OUT=0
    LAST_STOP_FAILED=0

    if [[ -n "${TEST_ROOT:-}" && -n "${CC_MUSE_RESTORE_TEST_NO_SETSID:-}" ]]; then
        "$@" >"${out_file}" 2>&1 </dev/null 8>&- 9>&- &      # テスト用: グループを確認できない状況を作る
    else
        setsid -w "$@" >"${out_file}" 2>&1 </dev/null 8>&- 9>&- &
    fi
    CHILD_PID=$!
    CHILD_START=""
    CHILD_PGID=""
    # 起動直後の識別情報を記録する。setsid の実行後に PGID = セッション ID = PID になったことを確認する
    while (( tries < 100 )); do
        if ! proc_identity "${CHILD_PID}"; then
            break   # 既に終了して回収された
        fi
        [[ -n "${CHILD_START}" ]] || CHILD_START="${PI_START}"
        if [[ "${PI_START}" != "${CHILD_START}" ]]; then CHILD_START=""; break; fi
        if [[ "${PI_PGID}" == "${CHILD_PID}" && "${PI_SID}" == "${CHILD_PID}" ]]; then
            CHILD_PGID="${CHILD_PID}"
            break
        fi
        if [[ "${PI_STATE}" == Z ]]; then break; fi
        sleep 0.05
        tries=$((tries + 1))
    done
    if [[ -z "${CHILD_START}" ]] && ! proc_done "${CHILD_PID}"; then
        LAST_TIMED_OUT=1   # 識別情報を記録できないまま動いている。待たずに stop_child で報告する（シグナルは送らない）
    fi
    if [[ -n "${CHILD_START}" && -z "${CHILD_PGID}" ]] && child_alive; then
        warn "起動したプロセス（PID ${CHILD_PID}）が独立したプロセスグループになっていることを確認できません。停止が必要になった場合は、識別情報を確認できないためシグナルを送りません"
    fi
    if [[ -n "${TEST_ROOT:-}" && -n "${CC_MUSE_RESTORE_TEST_CORRUPT_START:-}" && -n "${CHILD_START}" ]]; then
        CHILD_START=$(( CHILD_START + 100000000 ))   # テスト用: PID の再利用を模擬する（記録と一致しない）
    fi

    while (( LAST_TIMED_OUT == 0 )) && child_alive; do
        if (( tick % 5 == 0 )); then
            rss="$(tree_rss_kib "${CHILD_PID}" "${CHILD_PGID}")" || rss=0
            avail="$(meminfo_kib MemAvailable)" || avail="${min_avail}"
            (( ${rss:-0} > peak )) && peak="${rss}"
            (( ${avail:-0} > 0 && ${avail:-0} < ${min_avail:-0} )) && min_avail="${avail}"
        fi
        tick=$((tick + 1))
        now="$(date +%s)"
        if (( now - start_epoch >= limit )); then
            LAST_TIMED_OUT=1
            warn "タイムアウト（${limit} 秒）のため、起動したプロセスを停止します"
            break
        fi
        sleep 0.2
    done
    # 記録した starttime と一致しなくなった（PID の再利用を含む）がプロセスは存在する場合も、
    # 終了を待たずに stop_child で確認する（シグナルは識別情報が一致した場合だけ送られる）
    if (( LAST_TIMED_OUT == 0 )) && [[ -n "${CHILD_START}" ]] && ! proc_done "${CHILD_PID}" && ! child_alive; then
        LAST_TIMED_OUT=1
        warn "起動したプロセス（PID ${CHILD_PID}）の識別情報が記録と一致しません"
    fi
    if (( LAST_TIMED_OUT == 1 )); then
        stop_child
        LAST_STATUS=124
    else
        LAST_STATUS=0
        wait "${CHILD_PID}" || LAST_STATUS=$?
        # リーダーの終了後も同じグループに残ったプロセスがあれば停止する（次の処理と並行させない）
        if group_has_processes "${CHILD_PID}"; then
            warn "コマンドの終了後もプロセスが残っています。識別情報を確認して停止します"
            stop_child
        fi
        CHILD_PID=""; CHILD_START=""; CHILD_PGID=""
    fi
    LAST_DURATION=$(( $(date +%s) - start_epoch ))
    LAST_PEAK_KIB="${peak}"
    LAST_MIN_AVAIL_KIB="${min_avail}"
}
