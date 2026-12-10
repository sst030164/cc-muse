# shellcheck shell=bash
# shellcheck disable=SC2034  # 結果の変数は読み込み側で使う
# 実行中の Blender・Unity 関連プロセスの判定（読み取りのみ。プロセスを終了させない）。
#
# 判定の規則は scripts/run_pipeline.sh の classify_process / check_running_processes と同じ
# （README「実行中のプロセスの確認」）。run_pipeline.sh の動作を変えないため、現時点では
# run_pipeline.sh からは読み込まず、同じ規則をここに複製している（共通化は別 PR。設計書 12 章）。
#
# このファイルは source して使う。呼び出し側で次の変数を定義すること:
#   PROC_ROOT          プロセス情報の読み取り元（通常 /proc。テストでのみ差し替える）
#   UNITY_INSTALL_DIR  Unity のインストール先
#   BLENDER_INSTALL_DIR Blender のインストール先
#   UNITY_CLI_BIN      Unity CLI の実体
# 結果:
#   PROC_BLOCKED  停止の理由になるプロセスの説明（配列）
#   PROC_ALLOWED  許可したプロセスの説明（配列）
# コマンドライン引数は判定にだけ使い、出力しない（認証情報が含まれる可能性があるため）。

readonly UNITY_CLI_BROKER_ARG="--internal-auth-broker-serve"

UNITY_INSTALL_REAL=""
BLENDER_INSTALL_REAL=""
UNITY_CLI_REAL=""
PROC_BLOCKED=()
PROC_ALLOWED=()

init_process_rules() {
    UNITY_INSTALL_REAL="$(realpath -e -- "${UNITY_INSTALL_DIR}" 2>/dev/null || true)"
    BLENDER_INSTALL_REAL="$(realpath -e -- "${BLENDER_INSTALL_DIR}" 2>/dev/null || true)"
    UNITY_CLI_REAL="$(realpath -e -- "${UNITY_CLI_BIN}" 2>/dev/null || true)"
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

# 実行ファイルのパスから分類する。該当しなければ none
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
        case "${name}" in
            Unity) echo editor ;;
            UnityShaderCompiler) echo editor_related ;;
            blender) echo blender ;;
            unity|Unity.Licensing.Client) echo unknown ;;
            *) echo none ;;
        esac
    fi
}

# プロセスを分類する。"分類<TAB>実行ファイルのパス" を出力する（分類は run_pipeline.sh と同じ）。
classify_process() {
    local pid="$1" dir="${PROC_ROOT}/$1" comm exe="" kind
    if ! comm="$(cat -- "${dir}/comm" 2>/dev/null)"; then
        if [[ ! -e "${dir}" || ! -e "${dir}/comm" ]]; then
            printf 'vanished\t\n'
        elif [[ ! -r "${dir}/comm" ]]; then
            printf 'unreadable\t(comm を読み取る権限がありません)\n'
        else
            printf 'unreadable\t(comm の読み取りに失敗しました)\n'
        fi
        return 0
    fi

    if exe="$(readlink -- "${dir}/exe" 2>/dev/null)"; then
        if [[ "${exe}" == *" (deleted)" ]]; then
            kind="$(classify_by_path "${exe% (deleted)}")"
            if [[ "${kind}" == none ]]; then printf 'none\t\n'; else printf 'unknown\t%s\n' "${exe}"; fi
            return 0
        fi
        kind="$(classify_by_path "${exe}")"
        if [[ "${kind}" == cli ]]; then
            local -a argv=()
            if mapfile -d '' -t argv <"${dir}/cmdline" 2>/dev/null \
                && (( ${#argv[@]} == 2 )) \
                && [[ "${argv[0]##*/}" == "unity" && "${argv[1]}" == "${UNITY_CLI_BROKER_ARG}" ]]; then
                kind=broker
            elif [[ ! -e "${dir}" ]]; then
                kind=vanished
            else
                kind=unknown
            fi
        fi
        printf '%s\t%s\n' "${kind}" "${exe}"
        return 0
    fi

    [[ -e "${dir}" ]] || { printf 'vanished\t\n'; return 0; }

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

    case "${comm}" in
        Unity|unity|blender|Unity.Licensing|UnityShaderComp)
            printf 'unknown\t(取得できません)\n' ;;
        *)
            printf 'none\t\n' ;;
    esac
}

# 全プロセスを判定し、PROC_BLOCKED / PROC_ALLOWED に結果を入れる。プロセスにシグナルは送らない。
#   $@: 判定から除外する PID（自身など）
scan_running_processes() {
    local dir pid result kind exe comm skip
    PROC_BLOCKED=()
    PROC_ALLOWED=()
    for dir in "${PROC_ROOT}"/[0-9]*; do
        pid="${dir##*/}"
        [[ "${pid}" =~ ^[0-9]+$ ]] || continue
        for skip in "$@"; do
            [[ "${pid}" == "${skip}" ]] && continue 2
        done
        result="$(classify_process "${pid}")" || result="unknown	(判定に失敗)"
        kind="${result%%$'\t'*}"; exe="${result#*$'\t'}"
        [[ "${kind}" == none || "${kind}" == vanished ]] && continue
        comm="$(cat -- "${dir}/comm" 2>/dev/null || echo '?')"
        case "${kind}" in
            broker) PROC_ALLOWED+=("PID ${pid}（Unity CLI 認証ブローカー: ${exe}）") ;;
            licensing) PROC_ALLOWED+=("PID ${pid}（Unity Licensing Client: ${exe}）") ;;
            blender) PROC_BLOCKED+=("PID ${pid}（Blender: ${exe}）") ;;
            editor) PROC_BLOCKED+=("PID ${pid}（Unity Editor: ${exe}）") ;;
            editor_related) PROC_BLOCKED+=("PID ${pid}（Unity Editor 関連プロセス: ${exe}、プロセス名 ${comm}）") ;;
            unreadable) PROC_BLOCKED+=("PID ${pid}（判別できないプロセス: ${exe}）") ;;
            *)
                if [[ "${comm}" == unity && "${exe}" == "(取得できません)" ]]; then
                    # 実行ファイルを確認できない Unity CLI。VM 交換前から残った認証ブローカーの可能性がある
                    PROC_BLOCKED+=("PID ${pid}（実行ファイルを確認できない Unity CLI。VM 交換・再起動の前から残った認証ブローカーの可能性があります。内容を確認して手動で終了してください）")
                else
                    PROC_BLOCKED+=("PID ${pid}（判別できない Unity・Blender 関連プロセス: 実行ファイル ${exe}、プロセス名 ${comm}）")
                fi ;;
        esac
    done
}
