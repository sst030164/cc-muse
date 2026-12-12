#!/usr/bin/env bash
# ok・ng は常に 0 を返すため A && ok || ng の形を使う
# shellcheck disable=SC2015,SC2016,SC2317,SC2012
# run_pipeline.sh の環境復旧との排他（復旧のロック・復旧セッションの状態）と案内のテスト
# （Claude Code の作業コンテナ専用。Muse では実行しない）。
#
# テスト用のルート（CC_MUSE_PIPELINE_TEST_ROOT）の下に擬似の /home/hatch と boot_id を作り、
# Unity（unity-run）と Blender をスタブに置き換えて run_pipeline.sh を実際に実行する。
# 実際の Unity・Blender・ライセンス・/home/hatch には触れない。
#
# 使い方: bash scripts/tests/test_run_pipeline_restore_lock.sh [ケース名,ケース名,...]
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_REPO="$(cd "${HERE}/../.." && pwd)"
PIPELINE="${SRC_REPO}/scripts/run_pipeline.sh"
ENV_SCRIPT="${SRC_REPO}/scripts/restore_environment.sh"
FILTER="${1:-}"

if [[ -d /home/hatch/tools ]]; then
    echo "このテストは Claude Code の作業コンテナ専用です（/home/hatch/tools があるため中止）" >&2
    exit 2
fi
for t in git flock setsid python3 sha256sum; do
    command -v "${t}" >/dev/null || { echo "missing: ${t}" >&2; exit 2; }
done

WORK="$(realpath -e -- "$(mktemp -d "${TMPDIR:-/tmp}/ccpl.XXXXXX")")"
PASSED=0; FAILED=0
FAILED_NAMES=()
CASE=""; CASE_FAILED=0; R=""; H=""; RC=0; OUT=""
BG_PIDS=()

ok() { echo "  ok: $*"; }
ng() { echo "  NG: $*"; CASE_FAILED=1; }

cleanup_all() {
    local p
    for p in "${BG_PIDS[@]+"${BG_PIDS[@]}"}"; do kill "${p}" 2>/dev/null || true; done
    wait 2>/dev/null || true
    rm -rf -- "${WORK}"
}
trap cleanup_all EXIT

# ----------------------------------------------------------------------------
# スタブ
# ----------------------------------------------------------------------------
STUB="${WORK}/stub"
mkdir -p "${STUB}"

# 自身が開いているファイル記述子の参照先を記録する（ロックの引き継ぎの確認用）
cat >"${STUB}/fdlist.sh" <<'EOF'
fdlist() {
    local f
    for f in /proc/$$/fd/*; do printf '%s -> %s\n' "${f##*/}" "$(readlink "${f}" 2>/dev/null)"; done
}
EOF

# unity-run のスタブ。-executeMethod で動作を変える。
#   R/stub-unity-mode: license198（起動確認で 198）/ pause（起動確認で R/unity.paused を作り、削除されるまで待つ）
cat >"${STUB}/unity-run" <<'EOF'
#!/bin/bash
R="${STUB_ROOT:?}"
# shellcheck source=/dev/null
. "$(dirname "$0")/fdlist.sh"
log=""; method=""; out=""; prev=""
for a in "$@"; do
    case "${prev}" in
        -logFile) log="${a}" ;;
        -executeMethod) method="${a}" ;;
        -webglOutput) out="${a}" ;;
    esac
    prev="${a}"
done
name="${method:-startup_check}"
echo "${name}" >>"${R}/unity-calls"
fdlist >"${R}/fds.unity.${name}"
mode="$(cat "${R}/stub-unity-mode" 2>/dev/null || true)"
echo "Fake Unity ${name}" >"${log}"
case "${name}" in
    startup_check)
        if [[ "${mode}" == license198 ]]; then exit 198; fi
        if [[ "${mode}" == pause ]]; then
            : >"${R}/unity.paused"
            while [[ -e "${R}/unity.paused" ]]; do sleep 0.1; done
        fi
        exit 0 ;;
    SampleHouseBuilder.Run) echo "[SampleHouseBuilder] ok" >>"${log}"; exit 0 ;;
    WebGLBuilder.Run)
        n="$(basename "${out}")"
        mkdir -p "${out}/Build"
        echo "<script src=\"Build/${n}.loader.js\"></script>" >"${out}/index.html"
        for f in loader.js framework.js data wasm; do echo "x" >"${out}/Build/${n}.${f}"; done
        echo "[WebGLBuilder] ok" >>"${log}"
        exit 0 ;;
esac
exit 1
EOF

# Blender のスタブ（run_blender_sample.sh から呼ばれる）
cat >"${STUB}/blender" <<'EOF'
#!/bin/bash
R="${STUB_ROOT:?}"
# shellcheck source=/dev/null
. "$(dirname "$0")/fdlist.sh"
fdlist >"${R}/fds.blender"
od=""; prev=""
for a in "$@"; do [[ "${prev}" == --output-dir ]] && od="${a}"; prev="${a}"; done
for f in sample_house.blend sample_house.fbx sample_house.png; do echo "x" >"${od}/${f}"; done
echo "Blender stub done"
exit 0
EOF
chmod +x "${STUB}/unity-run" "${STUB}/blender"

# ----------------------------------------------------------------------------
# テスト用のリポジトリ（main。origin はローカルの bare リポジトリ）
# ----------------------------------------------------------------------------
REPO="${WORK}/repo"
ORIGIN="${WORK}/origin.git"
mkdir -p "${REPO}/scripts" "${REPO}/blender/scripts" "${REPO}/unity/ProjectSettings"
cp "${SRC_REPO}/scripts/run_blender_sample.sh" "${REPO}/scripts/"
cp "${SRC_REPO}/blender/scripts/create_sample_house.py" "${REPO}/blender/scripts/"
cp "${SRC_REPO}/unity/ProjectSettings/ProjectVersion.txt" "${REPO}/unity/ProjectSettings/"
(
    cd "${REPO}" && git init -q -b main && git config user.email t@example.invalid && git config user.name test \
        && git add -A && git commit -q -m init \
        && git init -q --bare -b main "${ORIGIN}" && git remote add origin "${ORIGIN}" && git push -q origin main 2>/dev/null \
        && git fetch -q origin
) || { echo "テスト用リポジトリを作成できません" >&2; exit 2; }

# ----------------------------------------------------------------------------
# ケースの準備・実行
# ----------------------------------------------------------------------------
BOOT_NOW="$(cat /proc/sys/kernel/random/boot_id)"
BOOT_OLD="00000000-1111-2222-3333-444444444444"

case_begin() {
    CASE="$1"; CASE_FAILED=0
    echo "== ${CASE}"
    R="${WORK}/case-${CASE}"
    H="${R}/home/hatch"
    mkdir -p "${R}/proc/sys/kernel/random" "${H}/workspace"
    touch "${R}/.cc-muse-pipeline-test-root"
    printf '%s\n' "${BOOT_NOW}" >"${R}/proc/sys/kernel/random/boot_id"
}

case_end() {
    if (( CASE_FAILED == 0 )); then PASSED=$((PASSED + 1)); else FAILED=$((FAILED + 1)); FAILED_NAMES+=("${CASE}"); fi
}

selected() { [[ -z "${FILTER}" || ",${FILTER}," == *",$1,"* ]]; }

STATE_DIR_REL="workspace/state/cc-muse"
restore_lock() { echo "${H}/${STATE_DIR_REL}/.restore.lock"; }
pipeline_lock() { echo "${H}/workspace/logs/cc-muse/pipeline/.run_pipeline.lock"; }
state_file() { echo "${H}/${STATE_DIR_REL}/license-restore/current.state"; }

pipeline_env() {
    env CC_MUSE_PIPELINE_TEST_ROOT="${R}" STUB_ROOT="${R}" \
        LOG_ROOT="${H}/workspace/logs/cc-muse" \
        REPO_DIR="${REPO}" UNITY_RUN="${UNITY_RUN_OVERRIDE:-${STUB}/unity-run}" BLENDER_BIN="${STUB}/blender" \
        UNITY_INSTALL_DIR="${H}/tools/unity/6000.3.10f1" \
        BLENDER_INSTALL_DIR="${H}/tools/blender/blender-4.5.17-linux-x64" \
        UNITY_CLI_BIN="${H}/tools/unity-cli/bin/unity" \
        BLENDER_OUTPUT_DIR="${H}/workspace/output/cc-muse/blender/sample-house" \
        WEBGL_OUTPUT_DIR="${H}/workspace/output/cc-muse/unity/sample-house-webgl" \
        ZIP_PATH="${H}/workspace/output/cc-muse/unity/sample-house-webgl.zip" \
        "$@"
}

# 実行して RC・OUT に結果を入れる
run_pipeline() {
    RC=0
    OUT="$(pipeline_env bash "${PIPELINE}" "$@" 2>&1)" || RC=$?
    printf '%s\n' "${OUT}" >"${R}/last.out"
}

# バックグラウンドで実行する（BGPID。出力は R/bg.out、終了コードは R/bg.rc）
BGPID=""
run_pipeline_bg() {
    ( pipeline_env bash "${PIPELINE}" "$@" >"${R}/bg.out" 2>&1; echo $? >"${R}/bg.rc" ) &
    BGPID=$!
    BG_PIDS+=("${BGPID}")
}

wait_file() {
    local f="$1" n=0
    while [[ ! -e "${f}" ]] && (( n < 300 )); do sleep 0.1; n=$((n + 1)); done
    [[ -e "${f}" ]]
}

wait_bg() {
    local n=0
    while [[ ! -e "${R}/bg.rc" ]] && (( n < 600 )); do sleep 0.1; n=$((n + 1)); done
    wait "${BGPID}" 2>/dev/null || true
    RC="$(cat "${R}/bg.rc" 2>/dev/null || echo none)"
    OUT="$(cat "${R}/bg.out" 2>/dev/null || true)"
}

# ロックが他のプロセスに保持されているか（保持されていれば 0）
lock_held() { ! flock -n "$1" true 2>/dev/null; }

# 他のプロセスとしてロックを保持する（HOLDER_PID）
HOLDER_PID=""
hold_lock() {
    local f="$1"
    mkdir -p "$(dirname "${f}")"
    rm -f "${R}/holder.ready"
    flock -n "${f}" bash -c 'touch "$1"; exec sleep 60' _ "${R}/holder.ready" &
    HOLDER_PID=$!
    BG_PIDS+=("${HOLDER_PID}")
    wait_file "${R}/holder.ready"
}
release_holder() { kill "${HOLDER_PID}" 2>/dev/null; wait "${HOLDER_PID}" 2>/dev/null || true; HOLDER_PID=""; }

# 復旧セッションの状態ファイル（restore_unity_license.sh の write_current_state と同じ形式）を作る
#   $1: phase $2: boot_id $3: reason
write_state() {
    local f d
    f="$(state_file)"; d="$(dirname "${f}")"
    mkdir -p "${d}"; chmod 0700 "${H}/${STATE_DIR_REL}" "${d}"
    {
        printf 'session_id\t%s\n' "0123456789abcdef0123"
        printf 'phase\t%s\n' "$1"
        printf 'boot_id\t%s\n' "$2"
        printf 'iso_dir\t\n'
        printf 'supervisor_pid\t\n'
        printf 'supervisor_starttime\t\n'
        printf 'supervisor_exe\t\n'
        printf 'supervisor_launched\tno\n'
        printf 'created_at\t2026-12-11T10:00:00+0900\n'
        printf 'updated_at\t2026-12-11T10:05:00+0900\n'
        printf 'last_exit_code\t0\n'
        printf 'reason\t%s\n' "${3:-}"
        printf 'log_dir\t\n'
        printf 'login_attempts\t0\n'
        printf 'apt\t\n'
        printf 'login_request_id\t\n'
        printf 'login_url_at\t\n'
        printf 'login_deadline\t\n'
        printf 'activate_attempts\t0\n'
        printf 'activate_request_id\t\n'
        printf 'activate_job\t\n'
        printf 'activate_state\t\n'
    } >"${f}"
    chmod 0600 "${f}"
}

# 復旧セッションの状態ファイルと、そのディレクトリ（license-restore）の内容。
# 親ディレクトリ（..、復旧の状態ディレクトリ）は除く: パイプラインが実行履歴・実行中の状態ファイルを書く（STEP 10-3a）ため
# 更新時刻が変わり、ls は分単位で表示するので、実行が分の境界をまたぐと状態ファイルが変わっていなくても差分になる
state_fingerprint() {
    local f; f="$(state_file)"
    if [[ -e "${f}" || -L "${f}" ]]; then stat -c '%a %s %Y %i' -- "${f}"; sha256sum <"${f}"; else echo none; fi
    ls -la "$(dirname "${f}")" 2>/dev/null | sed 1d | awk '$NF != ".."'
}

out_has() { grep -qF -- "$1" <<<"${OUT}" && ok "出力: $1" || ng "出力に「$1」がありません"; }
out_lacks() { ! grep -qF -- "$1" <<<"${OUT}" && ok "出力に「$1」なし" || ng "出力に「$1」があります"; }
rc_is() { [[ "${RC}" == "$1" ]] && ok "終了コード $1" || ng "終了コード ${RC}（期待 $1）"; }
unity_not_called() { [[ ! -e "${R}/unity-calls" ]] && ok "Unity は起動していない" || ng "Unity が起動された: $(tr '\n' ' ' <"${R}/unity-calls")"; }
locks_free() {
    ! lock_held "$(restore_lock)" && ok "終了後に復旧のロックは解放" || ng "終了後も復旧のロックが保持されている"
    if [[ -e "$(pipeline_lock)" ]]; then
        ! lock_held "$(pipeline_lock)" && ok "終了後にパイプラインのロックは解放" || ng "終了後もパイプラインのロックが保持されている"
    fi
}

# 同じ boot_id で進行中の状態 → 60（状態ファイルは変更しない。再開の案内）
blocked_phase_case() {
    local name="$1" phase="$2" reason="${3:-}" before after
    selected "${name}" || return 0
    case_begin "${name}"
    write_state "${phase}" "${BOOT_NOW}" "${reason}"
    before="$(state_fingerprint)"
    run_pipeline --skip-fetch
    rc_is 60
    out_has "ライセンスの復旧セッション 0123456789abcdef0123 が進行中です（状態 ${phase}"
    out_has "新しい復旧セッションを作るのではなく、既存の復旧を続きから再開"
    out_has "scripts/restore_environment.sh --license-mode split"
    unity_not_called
    after="$(state_fingerprint)"
    [[ "${before}" == "${after}" ]] && ok "状態ファイル・ディレクトリは変更されていない" || ng "状態ファイルが変更された"
    locks_free
    case_end
}

# 通過する状態（スタブの起動確認を 198 にして、事前確認を通過したことを確かめる）
pass_state_case() {
    local name="$1" phase="$2" boot="$3" reason="${4:-}" expect_log="$5" before after
    selected "${name}" || return 0
    case_begin "${name}"
    write_state "${phase}" "${boot}" "${reason}"
    echo license198 >"${R}/stub-unity-mode"
    before="$(state_fingerprint)"
    run_pipeline --skip-fetch
    rc_is 198
    out_has "${expect_log}"
    out_has "1. 事前確認"
    grep -q '^startup_check$' "${R}/unity-calls" 2>/dev/null && ok "事前確認を通過して Unity の起動確認まで進んだ" || ng "起動確認まで進んでいない"
    after="$(state_fingerprint)"
    [[ "${before}" == "${after}" ]] && ok "状態ファイル・ディレクトリは変更されていない" || ng "状態ファイルが変更された"
    case_end
}

# 状態ファイルを検証できない → 60（安全側。状態ファイルには何もしない）
invalid_state_case() {
    local name="$1" expect="$2" before after
    selected "${name}" || return 0
    case_begin "${name}"
    write_state prepared "${BOOT_NOW}" ""
    "${@:3}"
    before="$(state_fingerprint)"
    run_pipeline --skip-fetch
    rc_is 60
    out_has "ライセンスの復旧セッションの状態ファイルを検証できません（${expect}"
    out_has "scripts/restore_environment.sh --check-only"
    out_lacks "--license-mode split"
    unity_not_called
    after="$(state_fingerprint)"
    [[ "${before}" == "${after}" ]] && ok "状態ファイル・ディレクトリは変更されていない" || ng "状態ファイルが変更された"
    case_end
}

# ============================================================================
# ケース
# ============================================================================

# 通常のパイプライン（回帰）: git fetch を含めて最後まで成功する。復旧のロックを取得し、状態ファイルなしで通過する
if selected regression; then
    case_begin regression
    run_pipeline
    rc_is 0
    out_has "復旧のロックを取得しました: $(restore_lock)"
    out_has "パイプラインのロックを取得しました: $(pipeline_lock)"
    out_has "ライセンスの復旧セッションの記録はありません"
    out_has "ローカルの main は origin/main と一致しています"
    out_has "パイプラインが正常に完了しました"
    [[ -s "${H}/workspace/output/cc-muse/unity/sample-house-webgl.zip" ]] && ok "ZIP が作成された" || ng "ZIP がない"
    [[ "$(tr '\n' ' ' <"${R}/unity-calls")" == "startup_check SampleHouseBuilder.Run WebGLBuilder.Run " ]] \
        && ok "Unity の実行順序は従来どおり" || ng "Unity の実行順序: $(tr '\n' ' ' <"${R}/unity-calls")"
    [[ "$(stat -c %a "${H}/${STATE_DIR_REL}")" == 700 ]] && ok "状態ディレクトリは 0700" || ng "状態ディレクトリの権限: $(stat -c %a "${H}/${STATE_DIR_REL}")"
    [[ "$(stat -c %a "$(restore_lock)")" == 600 ]] && ok "復旧のロックファイルは 0600" || ng "復旧のロックファイルの権限: $(stat -c %a "$(restore_lock)")"
    [[ ! -e "${H}/${STATE_DIR_REL}/license-restore" ]] && ok "復旧セッションのディレクトリを作成していない" || ng "license-restore が作成された"
    locks_free
    # 2 回目（既存の成果物・検証用コピーがある状態）も成功する
    run_pipeline --skip-fetch
    rc_is 0
    case_end
fi

# 子プロセス（Unity・Blender）にロックのファイル記述子を引き継がない
if selected fd_not_inherited; then
    case_begin fd_not_inherited
    run_pipeline --skip-fetch
    rc_is 0
    for f in fds.unity.startup_check fds.unity.SampleHouseBuilder.Run fds.unity.WebGLBuilder.Run fds.blender; do
        if [[ ! -s "${R}/${f}" ]]; then ng "${f} が記録されていない"; continue; fi
        ! grep -qE '\.restore\.lock|\.run_pipeline\.lock' "${R}/${f}" && ok "${f}: ロックのファイルを開いていない" \
            || ng "${f}: ロックを引き継いでいる: $(grep -E 'lock' "${R}/${f}" | tr '\n' ' ')"
        ! grep -qE '^(8|9) ->' "${R}/${f}" && ok "${f}: fd 8・9 なし" || ng "${f}: fd 8・9 がある"
    done
    case_end
fi

# 復旧のロック（fd 8）→ パイプラインのロック（fd 9）の順に取得し、実行中は両方を保持する
if selected lock_order; then
    case_begin lock_order
    ( pipeline_env CC_MUSE_PIPELINE_TEST_PAUSE_AT=after_restore_lock bash "${PIPELINE}" --skip-fetch >"${R}/bg.out" 2>&1; echo $? >"${R}/bg.rc" ) &
    BGPID=$!; BG_PIDS+=("${BGPID}")
    if wait_file "${R}/pause.after_restore_lock"; then
        lock_held "$(restore_lock)" && ok "復旧のロックを先に取得している" || ng "停止点で復旧のロックが保持されていない"
        ! lock_held "$(pipeline_lock)" && ok "この時点ではパイプラインのロックは未取得" || ng "パイプラインのロックが先に取得されている"
        rm -f "${R}/pause.after_restore_lock"
    else
        ng "停止点 after_restore_lock に到達しない"
    fi
    wait_bg
    rc_is 0
    # 実行中（Unity の起動確認の最中）は両方を保持している
    rm -f "${R}/bg.rc" "${R}/bg.out" "${R}/unity-calls"
    echo pause >"${R}/stub-unity-mode"
    run_pipeline_bg --skip-fetch
    if wait_file "${R}/unity.paused"; then
        lock_held "$(restore_lock)" && ok "Unity の実行中も復旧のロックを保持" || ng "Unity の実行中に復旧のロックが解放されている"
        lock_held "$(pipeline_lock)" && ok "Unity の実行中もパイプラインのロックを保持" || ng "Unity の実行中にパイプラインのロックが解放されている"
        rm -f "${R}/unity.paused"
    else
        ng "スタブの Unity が停止点に到達しない"
    fi
    wait_bg
    rc_is 0
    locks_free
    case_end
fi

# 復旧のロックの取得に成功（記録された結果）
if selected restore_lock_ok; then
    case_begin restore_lock_ok
    echo license198 >"${R}/stub-unity-mode"
    run_pipeline --skip-fetch
    rc_is 198
    out_has "復旧のロックを取得しました"
    case_end
fi

# 復旧のロックが他（restore_environment.sh など）に保持されている → 60。パイプラインのロックの取得・Unity の起動に進まない
if selected restore_lock_busy; then
    case_begin restore_lock_busy
    hold_lock "$(restore_lock)"
    run_pipeline --skip-fetch
    rc_is 60
    out_has "環境復旧（restore_environment.sh・restore_unity_license.sh）が実行中です"
    out_has "scripts/restore_environment.sh --check-only"
    out_lacks "--license-mode split"
    out_lacks "パイプラインのロックを取得しました"
    unity_not_called
    [[ ! -e "$(pipeline_lock)" ]] && ok "パイプラインのロックファイルを開いていない（順序）" || ng "復旧のロックの前にパイプラインのロックを開いている"
    release_holder
    case_end
fi

# 両方のロックが他に保持されている → 復旧のロックの競合として報告する（取得順序の確認）
if selected both_locks_busy; then
    case_begin both_locks_busy
    hold_lock "$(restore_lock)"; h1="${HOLDER_PID}"
    hold_lock "$(pipeline_lock)"; h2="${HOLDER_PID}"
    run_pipeline --skip-fetch
    rc_is 60
    out_has "環境復旧（restore_environment.sh・restore_unity_license.sh）が実行中です"
    out_lacks "別の run_pipeline.sh が実行中です"
    HOLDER_PID="${h1}"; release_holder; HOLDER_PID="${h2}"; release_holder
    case_end
fi

# パイプラインのロックの競合 → 60。復旧の案内は出さない（環境の問題ではない）。復旧のロックは解放される
if selected pipeline_lock_busy; then
    case_begin pipeline_lock_busy
    hold_lock "$(pipeline_lock)"
    run_pipeline --skip-fetch
    rc_is 60
    out_has "別の run_pipeline.sh が実行中です"
    out_lacks "restore_environment.sh"
    unity_not_called
    ! lock_held "$(restore_lock)" && ok "終了後に復旧のロックは解放" || ng "復旧のロックが残っている"
    release_holder
    case_end
fi

# 同時起動: 実行中のパイプラインがあれば 2 つ目は 60。実行中は restore_environment.sh も開始できない
if selected concurrent; then
    case_begin concurrent
    echo pause >"${R}/stub-unity-mode"
    run_pipeline_bg --skip-fetch
    if wait_file "${R}/unity.paused"; then
        first_bg="${BGPID}"
        run_pipeline --skip-fetch
        rc_is 60
        out_has "環境復旧（restore_environment.sh・restore_unity_license.sh）が実行中です"
        # restore_environment.sh（テスト用のルート）も、パイプラインの実行中は開始しない
        touch "${R}/.cc-muse-restore-test-root"
        RC=0
        OUT="$(CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${ENV_SCRIPT}" --check-only 2>&1)" || RC=$?
        rc_is 70
        out_has "run_pipeline.sh）が実行中です"
        BGPID="${first_bg}"
        rm -f "${R}/unity.paused"
    else
        ng "1 つ目のパイプラインが Unity の起動確認に到達しない"
    fi
    wait_bg
    rc_is 0
    locks_free
    case_end
fi

# 異常終了（SIGTERM）でもロックを解放し、子プロセスを残さない
if selected sigterm_release; then
    case_begin sigterm_release
    echo pause >"${R}/stub-unity-mode"
    ( setsid -w bash -c 'echo $$ >"$1"; shift; exec "$@"' _ "${R}/pl.pid" \
        env CC_MUSE_PIPELINE_TEST_ROOT="${R}" STUB_ROOT="${R}" LOG_ROOT="${H}/workspace/logs/cc-muse" \
        REPO_DIR="${REPO}" UNITY_RUN="${STUB}/unity-run" BLENDER_BIN="${STUB}/blender" \
        UNITY_INSTALL_DIR="${H}/tools/unity/6000.3.10f1" BLENDER_INSTALL_DIR="${H}/tools/blender/x" UNITY_CLI_BIN="${H}/tools/unity-cli/bin/unity" \
        BLENDER_OUTPUT_DIR="${H}/out/b" WEBGL_OUTPUT_DIR="${H}/out/u/sample-house-webgl" ZIP_PATH="${H}/out/u/s.zip" \
        bash "${PIPELINE}" --skip-fetch >"${R}/bg.out" 2>&1; echo $? >"${R}/bg.rc" ) &
    BGPID=$!; BG_PIDS+=("${BGPID}")
    if wait_file "${R}/unity.paused"; then
        kill -TERM "$(cat "${R}/pl.pid")"
        wait_bg
        rc_is 143
        locks_free
        sleep 0.5
        ! pgrep -f "${STUB}/unity-run" >/dev/null && ok "スタブの Unity は停止された" || ng "スタブの Unity が残っている"
    else
        ng "Unity の起動確認に到達しない"; wait_bg
    fi
    case_end
fi

# 同じ boot_id で進行中の状態 → 60
blocked_phase_case state_preparing preparing
blocked_phase_case state_prepared prepared
blocked_phase_case state_login_started login_started login_requested
blocked_phase_case state_logged_in logged_in
blocked_phase_case state_activated activated
blocked_phase_case state_cleanup_pending cleanup_pending supervisor_lost_during_activate
blocked_phase_case state_cleaned_unverified cleaned ""
blocked_phase_case state_cleaned_undeterminable cleaned verify_undeterminable

# 通過する状態
pass_state_case state_verified verified "${BOOT_NOW}" "" "ライセンスの復旧セッション 0123456789abcdef0123 は終了しています（状態 verified）"
pass_state_case state_aborted aborted "${BOOT_NOW}" prepare_failed "ライセンスの復旧セッション 0123456789abcdef0123 は終了しています（状態 aborted"
pass_state_case state_cleaned_verify_invalid cleaned "${BOOT_NOW}" verify_invalid "は終了しています（状態 cleaned、verify_invalid）"
pass_state_case state_old_boot prepared "${BOOT_OLD}" "" "VM 交換・再起動の前のものです（boot_id 不一致）。記録としてだけ扱い"
pass_state_case state_old_boot_cleanup_pending cleanup_pending "${BOOT_OLD}" supervisor_lost_during_login "VM 交換・再起動の前のものです"

# 状態ファイルなし（license-restore ディレクトリはある）→ 通過
if selected state_none; then
    case_begin state_none
    mkdir -p "${H}/${STATE_DIR_REL}/license-restore"
    echo license198 >"${R}/stub-unity-mode"
    run_pipeline --skip-fetch
    rc_is 198
    out_has "ライセンスの復旧セッションの記録はありません"
    case_end
fi

# 状態ファイルを検証できない → 60
corrupt_line() { printf 'garbage-without-tab\n' >>"$(state_file)"; }
bad_phase() { sed -i 's/^phase\t.*/phase\tunknown_phase/' "$(state_file)"; }
dup_key() { printf 'phase\tverified\n' >>"$(state_file)"; }
bad_boot() { sed -i 's/^boot_id\t.*/boot_id\tnot-a-boot-id/' "$(state_file)"; }
bad_session() { sed -i 's/^session_id\t.*/session_id\tXYZ/' "$(state_file)"; }
perm_0644() { chmod 0644 "$(state_file)"; }
perm_0640() { chmod 0640 "$(state_file)"; }
as_symlink() { local f; f="$(state_file)"; mv "${f}" "${f}.real"; ln -s "${f}.real" "${f}"; }
as_dir() { local f; f="$(state_file)"; rm -f "${f}"; mkdir "${f}"; }
other_owner() { chown 65534 "$(state_file)"; }
too_large() { head -c 70000 /dev/zero | tr '\0' 'a' | sed 's/^/x\t/' >>"$(state_file)"; }
no_boot_now() { rm -f "${R}/proc/sys/kernel/random/boot_id"; }
empty_file() { : >"$(state_file)"; }

invalid_state_case state_invalid_line "形式が不正な行があります" corrupt_line
invalid_state_case state_invalid_phase "phase が不正です" bad_phase
invalid_state_case state_invalid_dup "キーが重複しています: phase" dup_key
invalid_state_case state_invalid_boot "boot_id が不正です" bad_boot
invalid_state_case state_invalid_session "session_id が不正です" bad_session
invalid_state_case state_invalid_empty "session_id が不正です" empty_file
invalid_state_case state_perm_0644 "権限が 0600 ではありません（644）" perm_0644
invalid_state_case state_perm_0640 "権限が 0600 ではありません（640）" perm_0640
invalid_state_case state_symlink "通常のファイルではありません" as_symlink
invalid_state_case state_dir "通常のファイルではありません" as_dir
if [[ "$(id -u)" -eq 0 ]]; then
    invalid_state_case state_other_owner "所有者が実行ユーザーではありません" other_owner
fi
invalid_state_case state_too_large "サイズが不正です" too_large
invalid_state_case state_boot_unreadable "現在の boot_id を確認できません" no_boot_now

# license-restore がシンボリックリンク → 60
if selected state_lrdir_symlink; then
    case_begin state_lrdir_symlink
    mkdir -p "${H}/${STATE_DIR_REL}" "${R}/elsewhere"
    ln -s "${R}/elsewhere" "${H}/${STATE_DIR_REL}/license-restore"
    run_pipeline --skip-fetch
    rc_is 60
    out_has "状態ディレクトリがシンボリックリンクか、ディレクトリではありません"
    unity_not_called
    case_end
fi

# 状態ディレクトリ・ロックファイルがシンボリックリンク → 60（環境の確認を案内）
if selected state_dir_symlink; then
    case_begin state_dir_symlink
    mkdir -p "${H}/workspace/state" "${R}/elsewhere"
    ln -s "${R}/elsewhere" "${H}/${STATE_DIR_REL}"
    run_pipeline --skip-fetch
    rc_is 60
    out_has "復旧の状態ディレクトリを使用できません"
    out_has "scripts/restore_environment.sh --check-only"
    [[ -z "$(ls -A "${R}/elsewhere")" ]] && ok "リンク先には何も作成していない" || ng "リンク先にファイルが作成された"
    case_end
fi
if selected restore_lock_symlink; then
    case_begin restore_lock_symlink
    mkdir -p "${H}/${STATE_DIR_REL}"; chmod 0700 "${H}/${STATE_DIR_REL}"
    ln -s "${R}/target" "$(restore_lock)"
    run_pipeline --skip-fetch
    rc_is 60
    out_has "ロックファイルがシンボリックリンクです: $(restore_lock)"
    [[ ! -e "${R}/target" ]] && ok "リンク先を作成していない" || ng "リンク先が作成された"
    case_end
fi
if selected pipeline_lock_symlink; then
    case_begin pipeline_lock_symlink
    mkdir -p "$(dirname "$(pipeline_lock)")"
    ln -s "${R}/target" "$(pipeline_lock)"
    run_pipeline --skip-fetch
    rc_is 60
    out_has "ロックファイルがシンボリックリンクです: $(pipeline_lock)"
    ! lock_held "$(restore_lock)" && ok "復旧のロックは解放" || ng "復旧のロックが残っている"
    case_end
fi

# Unity のライセンス無効（198）→ 環境の確認とライセンスの復旧（split）を案内する
if selected license_198; then
    case_begin license_198
    echo license198 >"${R}/stub-unity-mode"
    run_pipeline --skip-fetch
    rc_is 198
    out_has "正規の手順で再認証"
    out_has "scripts/restore_environment.sh --check-only"
    out_has "scripts/restore_environment.sh --license-mode split"
    grep -qF -- "--license-mode split" "$(ls -d "${H}"/workspace/logs/cc-muse/pipeline/2*/ | tail -n 1)summary.txt" \
        && ok "サマリーにも案内がある" || ng "サマリーに案内がない"
    case_end
fi

# 環境に関する事前確認の失敗（unity-run がない）→ 60 と環境の確認の案内（ライセンス復旧の案内は出さない）
if selected env_precheck_fail; then
    case_begin env_precheck_fail
    UNITY_RUN_OVERRIDE="${R}/no-such-unity-run" run_pipeline --skip-fetch
    rc_is 60
    out_has "unity-run が見つからないか実行できません"
    out_has "scripts/restore_environment.sh --check-only"
    out_lacks "--license-mode split"
    case_end
fi

# Git の不一致（61）→ 復旧の案内は出さない
if selected git_mismatch; then
    case_begin git_mismatch
    gitwork="${WORK}/gitwork-${CASE}"
    git clone -q -b main "${ORIGIN}" "${gitwork}" && (cd "${gitwork}" && git config user.email t@example.invalid && git config user.name t \
        && git commit -q --allow-empty -m next && git push -q origin main)
    run_pipeline
    rc_is 61
    out_has "origin/main"
    out_lacks "restore_environment.sh"
    # 後続のケースのためにテスト用リポジトリを origin に合わせる
    git -C "${REPO}" pull -q --ff-only origin main
    case_end
fi

echo
echo "結果: ${PASSED} 件成功、${FAILED} 件失敗"
if (( FAILED > 0 )); then
    printf '  失敗: %s\n' "${FAILED_NAMES[@]}"
    exit 1
fi
exit 0
