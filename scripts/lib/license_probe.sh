# shellcheck shell=bash
# shellcheck disable=SC2034  # 結果の変数は読み込み側で使う
# Unity Editor のライセンス確認（設計書 5.4）。
#   - ライセンス確認専用の最小プロジェクトを固定パスに作る（既存の検証用コピー・成果物には触れない）
#   - unity-run で Editor を起動・終了し、終了コードとログから 有効 / 無効 / 判定不能 を判定する
#   - Editor は独立したプロセスグループで起動し、タイムアウト・中断時はそのグループだけを停止する
#
# このファイルは source して使う（common.sh の後）。呼び出し側で次の変数を定義すること:
#   HATCH_ROOT          /home/hatch（テストでのみ差し替える）
#   PROBE_TESTS_ROOT    ${HATCH_ROOT}/workspace/tests/cc-muse
#   PROBE_DIR           ${PROBE_TESTS_ROOT}/license-probe（固定）
#   UNITY_RUN           ${HATCH_ROOT}/bin/unity-run
#   UNITY_VERSION       6000.3.10f1
#   PROBE_TIMEOUT_SEC   Editor 起動のタイムアウト
#   RUN_LOG_DIR         ログディレクトリ
# 結果:
#   PROBE_PREPARE_ERROR  プロジェクトを用意できなかった理由（成功時は空）
#   LICENSE_RESULT       valid / invalid / undeterminable
#   LICENSE_DETAIL       判定の根拠
#   PROBE_EXIT_CODE      unity-run の終了コード（タイムアウト時は timeout）

readonly PROBE_MARKER=".cc-muse-license-probe"
readonly PROBE_MARKER_HEADER="cc-muse license probe project"
# run_pipeline.sh の check_unity_license と同じパターン
readonly LICENSE_ERROR_PATTERN='no valid unity (editor )?licen[cs]e|licen[cs]e (is )?(not active|invalid|expired|activation failed)|failed to (activate|validate) licen[cs]e'
readonly EXIT_UNITY_LICENSE=198

PROBE_STAGING=""
PROBE_PREPARE_ERROR=""
LICENSE_RESULT=""
LICENSE_DETAIL=""
PROBE_EXIT_CODE=""
PROBE_LOG=""

# 作成途中の一時ディレクトリを削除する（スクリプトが作成した固定パターンのものだけ）
cleanup_probe_staging() {
    local dir="${PROBE_STAGING}"
    PROBE_STAGING=""
    [[ -n "${dir}" ]] || return 0
    case "${dir}" in
        "${PROBE_TESTS_ROOT}/.license-probe.staging."?*) ;;
        *) warn "一時ディレクトリのパスが想定外のため削除しません: ${dir}"; return 0 ;;
    esac
    [[ "${dir}" != *"/.."* ]] || { warn "削除しません: ${dir}"; return 0; }
    if [[ -d "${dir}" && ! -L "${dir}" ]]; then
        rm -rf --one-file-system -- "${dir}" && log "作成途中のライセンス確認用プロジェクトを削除しました: ${dir}"
    fi
}

_probe_fail() { PROBE_PREPARE_ERROR="$*"; return 1; }

# 固定パスに至るディレクトリにシンボリックリンクがないこと
_probe_check_parents() {
    local d
    for d in "${HATCH_ROOT}" "${HATCH_ROOT}/workspace" "${HATCH_ROOT}/workspace/tests" "${PROBE_TESTS_ROOT}"; do
        [[ ! -L "${d}" ]] || _probe_fail "ライセンス確認用プロジェクトのパスにシンボリックリンクが含まれます: ${d}" || return 1
    done
    if [[ -e "${PROBE_TESTS_ROOT}" ]]; then
        [[ -d "${PROBE_TESTS_ROOT}" ]] || _probe_fail "${PROBE_TESTS_ROOT} がディレクトリではありません" || return 1
        local real
        real="$(realpath -e -- "${PROBE_TESTS_ROOT}" || true)"
        [[ "${real}" == "${PROBE_TESTS_ROOT}" ]] \
            || _probe_fail "${PROBE_TESTS_ROOT} の実体パスが一致しません" || return 1
    fi
    return 0
}

# 既存のディレクトリがライセンス確認用プロジェクトとして再利用できるか（変更はしない）
_probe_check_existing() {
    local dir="${PROBE_DIR}" real head
    [[ ! -L "${dir}" ]] || _probe_fail "ライセンス確認用プロジェクトのパスがシンボリックリンクです。変更しません: ${dir}" || return 1
    [[ -d "${dir}" ]] || _probe_fail "ライセンス確認用プロジェクトのパスにディレクトリ以外のものがあります。変更しません: ${dir}" || return 1
    real="$(realpath -e -- "${dir}" || true)"
    [[ "${real}" == "${dir}" ]] || _probe_fail "ライセンス確認用プロジェクトの実体パスが一致しません。変更しません: ${dir}" || return 1
    head=""
    [[ -f "${dir}/${PROBE_MARKER}" && ! -L "${dir}/${PROBE_MARKER}" ]] && head="$(head -n 1 -- "${dir}/${PROBE_MARKER}" 2>/dev/null || true)"
    if [[ -L "${dir}/${PROBE_MARKER}" || ! -f "${dir}/${PROBE_MARKER}" || "${head}" != "${PROBE_MARKER_HEADER}" ]]; then
        _probe_fail "既存のディレクトリにライセンス確認用プロジェクトの目印（${PROBE_MARKER}）がないため、使用・変更しません: ${dir}" || return 1
    fi
    [[ -f "${dir}/ProjectSettings/ProjectVersion.txt" && ! -L "${dir}/ProjectSettings" && ! -L "${dir}/ProjectSettings/ProjectVersion.txt" ]] \
        || _probe_fail "既存のライセンス確認用プロジェクトに ProjectSettings/ProjectVersion.txt がありません。変更しません: ${dir}" || return 1
    grep -qxF "m_EditorVersion: ${UNITY_VERSION}" "${dir}/ProjectSettings/ProjectVersion.txt" \
        || _probe_fail "既存のライセンス確認用プロジェクトの Editor バージョンが ${UNITY_VERSION} ではありません。変更しません: ${dir}" || return 1
    return 0
}

# ライセンス確認用プロジェクトを用意する。既存（目印あり）なら再利用し、なければ一時ディレクトリに作ってから置く。
prepare_probe_project() {
    PROBE_PREPARE_ERROR=""
    _probe_check_parents || return 1
    if [[ -e "${PROBE_DIR}" || -L "${PROBE_DIR}" ]]; then
        _probe_check_existing || return 1
        log "既存のライセンス確認用プロジェクトを使用します: ${PROBE_DIR}"
        return 0
    fi

    mkdir -p -- "${PROBE_TESTS_ROOT}" || _probe_fail "${PROBE_TESTS_ROOT} を作成できません" || return 1
    _probe_check_parents || return 1
    PROBE_STAGING="$(mktemp -d -p "${PROBE_TESTS_ROOT}" .license-probe.staging.XXXXXX)" \
        || _probe_fail "一時ディレクトリを作成できません: ${PROBE_TESTS_ROOT}" || return 1
    mkdir -p -- "${PROBE_STAGING}/Assets" "${PROBE_STAGING}/Packages" "${PROBE_STAGING}/ProjectSettings"
    printf '{\n  "dependencies": {}\n}\n' >"${PROBE_STAGING}/Packages/manifest.json"
    printf 'm_EditorVersion: %s\n' "${UNITY_VERSION}" >"${PROBE_STAGING}/ProjectSettings/ProjectVersion.txt"
    {
        printf '%s\n' "${PROBE_MARKER_HEADER}"
        printf 'created\t%s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')"
        printf 'note\tscripts/restore_environment.sh がライセンス確認のために作成。手動で編集しないこと\n'
    } >"${PROBE_STAGING}/${PROBE_MARKER}"
    test_hook probe_staged
    # 作成中に他のものが置かれていないことを確認してから置く（mv -T は既存のディレクトリに入れ子にしない）
    if [[ -e "${PROBE_DIR}" || -L "${PROBE_DIR}" ]]; then
        cleanup_probe_staging
        _probe_fail "作成中にライセンス確認用プロジェクトのパスに別のものが置かれたため、変更しません: ${PROBE_DIR}" || return 1
    fi
    mv -T -- "${PROBE_STAGING}" "${PROBE_DIR}" || { cleanup_probe_staging; _probe_fail "ライセンス確認用プロジェクトを配置できません: ${PROBE_DIR}" || return 1; }
    PROBE_STAGING=""
    log "ライセンス確認用プロジェクトを作成しました: ${PROBE_DIR}"
    return 0
}

# unity-run で Editor を起動・終了し、ライセンスを判定する。プロジェクトは prepare_probe_project で用意済みであること。
run_license_probe() {
    PROBE_LOG="${RUN_LOG_DIR}/unity_license_probe.log"
    local out_file="${RUN_LOG_DIR}/unity_license_probe.stdout.log"
    local pattern_found=0
    log "Unity Editor を起動してライセンスを確認します（最大 ${PROBE_TIMEOUT_SEC} 秒。ログ: ${PROBE_LOG}）"
    run_supervised "${PROBE_TIMEOUT_SEC}" "${out_file}" "${UNITY_RUN}" \
        -batchmode -nographics -quit \
        -projectPath "${PROBE_DIR}" \
        -logFile "${PROBE_LOG}"
    chmod 0600 -- "${PROBE_LOG}" "${out_file}" 2>/dev/null || true

    if [[ -f "${PROBE_LOG}" ]] && grep -qiE "${LICENSE_ERROR_PATTERN}" "${PROBE_LOG}"; then
        pattern_found=1
    fi

    if (( LAST_STOP_FAILED == 1 )); then
        # 起動した Unity を停止できなかった・停止の対象を確認できなかった場合は、終了コード・ログにかかわらず判定不能とする
        PROBE_EXIT_CODE="$( (( LAST_TIMED_OUT == 1 )) && echo timeout || echo "${LAST_STATUS}")"
        LICENSE_RESULT=undeterminable
        LICENSE_DETAIL="ライセンス確認で起動した Unity のプロセスを停止できなかった、または停止の対象を確認できなかったため判定不能とします（手動で確認してください）"
    elif (( LAST_TIMED_OUT == 1 )); then
        PROBE_EXIT_CODE=timeout
        LICENSE_RESULT=undeterminable
        LICENSE_DETAIL="Unity Editor が ${PROBE_TIMEOUT_SEC} 秒以内に終了しませんでした（起動したプロセスグループを停止しました）"
        (( pattern_found == 1 )) && LICENSE_DETAIL+="。ログにライセンスエラーの記録がありますが、タイムアウトのため判定不能とします"
    else
        PROBE_EXIT_CODE="${LAST_STATUS}"
        if (( LAST_STATUS == EXIT_UNITY_LICENSE )); then
            LICENSE_RESULT=invalid
            LICENSE_DETAIL="Unity Editor の終了コードが ${EXIT_UNITY_LICENSE}（ライセンス無効）"
        elif (( pattern_found == 1 )); then
            LICENSE_RESULT=invalid
            LICENSE_DETAIL="Unity のログにライセンスエラーを検知（終了コード ${LAST_STATUS}）"
        elif [[ ! -s "${PROBE_LOG}" ]]; then
            LICENSE_RESULT=undeterminable
            LICENSE_DETAIL="Unity のログが作成されませんでした（終了コード ${LAST_STATUS}）"
        elif (( LAST_STATUS == 0 )); then
            LICENSE_RESULT=valid
            LICENSE_DETAIL="Unity Editor が終了コード 0 で終了し、ログにライセンスエラーはありません"
        else
            LICENSE_RESULT=undeterminable
            LICENSE_DETAIL="Unity Editor がライセンス以外の理由で失敗しました（終了コード ${LAST_STATUS}）"
        fi
    fi
    log "ライセンス確認: 終了コード ${PROBE_EXIT_CODE}、処理時間 ${LAST_DURATION} 秒、ピークメモリ（子プロセス込み、約 1 秒間隔）$(fmt_mib "${LAST_PEAK_KIB}")、最小 MemAvailable $(fmt_mib "${LAST_MIN_AVAIL_KIB}")"
}
