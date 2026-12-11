#!/usr/bin/env bash
# ok・ng は常に 0 を返すため A && ok || ng の形を使う
# shellcheck disable=SC2015,SC2016
# restore_environment.sh（統一の入口）と restore_unity_license.sh の統合テスト（Claude Code の作業コンテナ専用。Muse では実行しない）。
#
# 前提: root で実行し、dbus-daemon・dbus-send・gnome-keyring-daemon・secret-tool・python3・git・flock・setsid が導入済みであること。
# テスト用のルート（/tmp/ccrit.*）の下に、restore_environment.sh の環境確認に必要な擬似の /home/hatch・/etc・/proc と、
# restore_unity_license.sh の隔離環境に必要なもの（実際の dbus-daemon・gnome-keyring-daemon、apt・dpkg-query のスタブ、
# Unity CLI のスタブ）を作る。Unity Editor（unity-run が呼ぶ setpriv）は PATH のスタブに置き換え、
# R/stub/unity-mode（valid・invalid・undeterminable）でライセンス確認の結果を決める。
# 実際の Unity アカウント・ライセンス・apt・既存のキーリングには触れない。
#
# 使い方: bash scripts/tests/test_restore_integration.sh [ケース名,ケース名,...]
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_SCRIPT="$(cd "${HERE}/.." && pwd)/restore_environment.sh"
LIC_SCRIPT="$(cd "${HERE}/.." && pwd)/restore_unity_license.sh"
FILTER="${1:-}"

if [[ -d /home/hatch/tools ]]; then
    echo "このテストは Claude Code の作業コンテナ専用です（/home/hatch/tools があるため中止）" >&2
    exit 2
fi
if [[ "$(id -u)" -ne 0 ]]; then
    echo "root で実行してください" >&2
    exit 2
fi
for t in dbus-daemon dbus-send gnome-keyring-daemon secret-tool python3 flock setsid git; do
    command -v "${t}" >/dev/null || { echo "missing: ${t}" >&2; exit 2; }
done

WORK="$(mktemp -d /tmp/ccrit.XXXXXX)"   # UNIX ソケットのパス長の上限に収めるため短いパスにする
STUB="${WORK}/stubbin"
mkdir -p "${STUB}"
PASSED=0; FAILED=0
FAILED_NAMES=()
CASE=""; CASE_FAILED=0; CASE_DIR=""; R=""; H=""; RUN_N=0; RC=0; OUT=""
EXTRA_ENV=()
CASE_PIDS=()

ok() { echo "  ok: $*"; }
ng() { echo "  NG: $*"; CASE_FAILED=1; }

TEST_URL_SECRET="TESTSECRETcodechallenge0123456789abcdefABCDEF"
TEST_TOKEN_SECRET="TESTTOKENeyJhbGciOiJIUzI1NiJ9xyzxyzxyz0123456789"

# ----------------------------------------------------------------------------
# スタブ（PATH）
# ----------------------------------------------------------------------------
# setpriv（unity-run が exec する）→ 偽の Unity Editor。R/stub/unity-mode で結果を決める
cat >"${STUB}/setpriv" <<'EOF'
#!/bin/bash
R="${CC_MUSE_RESTORE_TEST_ROOT}"
S="$R/stub"
log=""; prev=""
for a in "$@"; do [[ "$prev" == -logFile ]] && log="$a"; prev="$a"; done
{ echo "editor DBUS=${DBUS_SESSION_BUS_ADDRESS:-} KEYRING=${GNOME_KEYRING_CONTROL:-}"; } >>"$S/unity-calls"
mode=valid; [[ -s "$S/unity-mode" ]] && mode="$(cat "$S/unity-mode")"
case "$mode" in
    valid) echo "Fake Unity started" >"$log"; echo "Exiting batchmode successfully now!" >>"$log"; exit 0 ;;
    invalid) echo "Fake Unity started" >"$log"; exit 198 ;;
    undeterminable) echo "Fake Unity: Scripts have compiler errors." >"$log"; exit 1 ;;
esac
exit 99
EOF
chmod +x "${STUB}/setpriv"

# ----------------------------------------------------------------------------
# テスト用のルート
# ----------------------------------------------------------------------------
make_root() {
    R="${CASE_DIR}/r"
    H="${R}/home/hatch"
    mkdir -p "${R}"
    touch "${R}/.cc-muse-restore-test-root"
    mkdir -p "${H}/workspace" "${H}/bin" "${R}/proc/sys/kernel/random" "${R}/usr/bin" "${R}/tmp" "${R}/etc" \
        "${R}/var/lib/dpkg" "${R}/var/lib/apt/lists" "${R}/var/cache/apt/archives" "${R}/var/lib/hatch/git" "${R}/stub"
    cat /proc/sys/kernel/random/boot_id >"${R}/proc/sys/kernel/random/boot_id"
    : >"${R}/proc/locks"
    printf 'MemTotal:        8000000 kB\nMemAvailable:    2000000 kB\n' >"${R}/proc/meminfo"
    printf 'NAME="Ubuntu"\nID=ubuntu\nVERSION_ID="24.04"\n' >"${R}/etc/os-release"
    MID="0123456789abcdef0123456789abcdef"
    echo "${MID}" >"${R}/etc/machine-id"
    local f t
    for f in var/lib/dpkg/lock-frontend var/lib/dpkg/lock var/lib/apt/lists/lock var/cache/apt/archives/lock; do : >"${R}/${f}"; done
    for t in dbus-daemon dbus-send gnome-keyring-daemon secret-tool python3; do
        ln -s "$(command -v "${t}")" "${R}/usr/bin/${t}"
    done
    printf '%s\n' gnome-keyring libsecret-1-0 libsecret-tools >"${R}/stub/installed"
    cat >"${R}/usr/bin/dpkg-query" <<'EOF'
#!/bin/bash
R="$(cd "$(dirname "$0")/../.." && pwd)"
pkg="${!#}"
if grep -qx -- "$pkg" "$R/stub/installed" 2>/dev/null; then printf 'install ok installed'; exit 0; fi
printf 'unknown ok not-installed'; exit 1
EOF
    cat >"${R}/usr/bin/apt-get" <<'EOF'
#!/bin/bash
R="$(cd "$(dirname "$0")/../.." && pwd)"
echo "$*" >>"$R/stub/apt-calls"
action=ok
[[ -s "$R/stub/apt-plan" ]] && action="$(head -n 1 "$R/stub/apt-plan")"
case "$action" in
    ok) [[ " $* " == *" install "* ]] && printf '%s\n' gnome-keyring libsecret-1-0 libsecret-tools >>"$R/stub/installed"; exit 0 ;;
    fail) echo "E: Unable to locate package something" >&2; exit 100 ;;
esac
EOF
    chmod +x "${R}/usr/bin/dpkg-query" "${R}/usr/bin/apt-get"

    # Blender・Unity（環境確認用。実体は実行されない）
    local bdir="${H}/tools/blender/blender-4.5.17-linux-x64" udir="${H}/tools/unity/6000.3.10f1"
    mkdir -p "${bdir}" "${udir}/Editor/Data/PlaybackEngines/WebGLSupport" "${H}/tools/unity-cli/bin"
    printf '#!/bin/bash\necho "Blender 4.5.17 LTS"\n' >"${bdir}/blender"
    printf '#!/bin/bash\necho "real Unity must not be executed directly" >&2\nexit 97\n' >"${udir}/Editor/Unity"
    printf '#!/bin/bash\necho "1.3.0"\n' >"${H}/tools/unity-cli/bin/unity"
    chmod +x "${bdir}/blender" "${udir}/Editor/Unity" "${H}/tools/unity-cli/bin/unity"
    ln -s "${bdir}/blender" "${H}/bin/blender"
    ln -s "${udir}/Editor/Unity" "${H}/bin/unity"
    # 実機と同じ unity-run（setpriv は PATH のスタブ）
    printf '#!/bin/bash\nexec setpriv --reuid 0 --regid 65534 --clear-groups /home/hatch/bin/unity "$@"\n' >"${H}/bin/unity-run"
    chmod +x "${H}/bin/unity-run"
    make_cli_stub

    # Git（--skip-network で実行する。接続はしない）
    export GIT_CONFIG_GLOBAL="${R}/var/lib/hatch/git/config"
    git config --file "${GIT_CONFIG_GLOBAL}" user.name "Test User"
    local repo="${H}/workspace/repositories/cc-muse"
    mkdir -p "${repo}"
    git -C "${repo}" init -q -b main
    git -C "${repo}" -c user.email=t@example.invalid commit -q --allow-empty -m init

    # 既存の成果物（変更されないことを確認する）
    mkdir -p "${H}/workspace/output/cc-muse/unity/sample-house-webgl"
    echo "<html></html>" >"${H}/workspace/output/cc-muse/unity/sample-house-webgl/index.html"
    STATE="${H}/workspace/state/cc-muse"
}

# Unity CLI のスタブ（auth login・license activate・license status。R/stub/mode.<コマンド> の先頭行で動作を決め、1 行ずつ消費する）
make_cli_stub() {
    {
        printf '#!/bin/bash\n'
        printf 'URL="https://login.example.invalid/authorize?client_id=cc&code_challenge=%s&state=st4te"\n' "${TEST_URL_SECRET}"
        printf 'TOKEN="%s"\n' "${TEST_TOKEN_SECRET}"
        cat <<'STUB'
R="$(cd "$(dirname "$0")/../../.." && pwd)"
S="$R/stub"
exec {SNZ}<> <(:)
snooze() { read -r -t "$1" -u "${SNZ}" _ || true; }
if [[ "${1:-}" == --internal-auth-broker-serve ]]; then
    echo "$$" >>"$S/broker-pids"
    if [[ -e "$S/broker-ignore-term" ]]; then trap '' TERM; else trap 'exit 0' TERM; fi
    while :; do snooze 0.2; done
fi
key="${1:-}-${2:-}"
printf '%s\n' "$*" >>"$S/cli-calls"
echo "$key $$" >>"$S/cli-pids"
mode=ok
if [[ -s "$S/mode.$key" ]]; then mode="$(head -n 1 "$S/mode.$key")"; sed -i '1d' "$S/mode.$key"; fi
trap 'exit 143' TERM
case "$key" in
auth-login)
    echo "If the browser does not open, visit: $URL"
    echo "debug access_token=$TOKEN"
    while [[ ! -e "$S/approve" ]]; do snooze 0.1; done
    [[ "$mode" == fail ]] && { echo "Error: authentication failed"; exit 3; }
    echo "Logged in successfully as tester@example.invalid"
    exit 0 ;;
license-activate)
    case "$mode" in
        fail) echo "Error: Maximum number of activations reached for this license"; exit 1 ;;
        broker) ( setsid "$0" --internal-auth-broker-serve </dev/null >/dev/null 2>&1 & ); snooze 0.5 ;;
    esac
    # 有効化に成功したら、Unity Editor の確認も有効になる（R/stub/unity-mode-after-activate で上書きできる）
    if [[ -s "$S/unity-mode-after-activate" ]]; then cp "$S/unity-mode-after-activate" "$S/unity-mode"; else echo valid >"$S/unity-mode"; fi
    echo "License activated successfully"
    exit 0 ;;
license-status)
    echo "License: Unity Personal"
    echo "Status: Assigned"
    exit 0 ;;
*) echo "unexpected command"; exit 64 ;;
esac
STUB
    } >"${H}/bin/unity-cli"
    chmod +x "${H}/bin/unity-cli"
}

LR_STATE_REL="home/hatch/workspace/state/cc-muse/license-restore/current.state"
lr_val() { awk -F'\t' -v k="$1" '$1 == k { print $2; exit }' "${R}/${LR_STATE_REL}" 2>/dev/null; }
env_val() { awk -F'\t' -v k="$1" '$1 == k { print $2; exit }' "${STATE}/environment-status.tsv" 2>/dev/null; }

begin() {
    CASE="$1"
    if [[ -n "${FILTER}" && ",${FILTER}," != *",${CASE},"* ]]; then
        return 1
    fi
    CASE_FAILED=0
    CASE_DIR="${WORK}/${CASE}"
    RUN_N=0
    EXTRA_ENV=(CC_MUSE_RESTORE_TEST_TERM_WAIT=2 CC_MUSE_RESTORE_TEST_APT_POLL=1 CC_MUSE_RESTORE_TEST_STOP_RESPONSE=5
               CC_MUSE_RESTORE_TEST_FAST_POLL=1 CC_MUSE_RESTORE_TEST_JOB_RESPONSE=10)
    CASE_PIDS=()
    mkdir -p "${CASE_DIR}"
    make_root
    echo invalid >"${R}/stub/unity-mode"
    echo "== ${CASE}"
    return 0
}

kill_case_processes() {
    local p cmd pids=()
    for p in /proc/[0-9]*; do
        p="${p#/proc/}"
        cmd="$(tr '\0' ' ' <"/proc/${p}/cmdline" 2>/dev/null || true)"
        [[ "${cmd}" == *"${CASE_DIR}"* ]] && pids+=("${p}")
    done
    pids+=("${CASE_PIDS[@]+"${CASE_PIDS[@]}"}")
    (( ${#pids[@]} > 0 )) || return 0
    kill -TERM "${pids[@]}" 2>/dev/null
    sleep 0.5
    kill -KILL "${pids[@]}" 2>/dev/null
    return 0
}

end_case() {
    kill_case_processes
    if (( CASE_FAILED == 0 )); then
        PASSED=$((PASSED + 1)); echo "  => PASS"
    else
        FAILED=$((FAILED + 1)); FAILED_NAMES+=("${CASE}"); echo "  => FAIL（出力: ${CASE_DIR}）"
    fi
}

# restore_environment.sh を実行する（別のセッションから実行したことにするため setsid を使う。標準入力は /dev/null）
run_env() {
    RUN_N=$((RUN_N + 1))
    OUT="${CASE_DIR}/out.${RUN_N}.env"
    env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" PATH="${STUB}:${PATH}" \
        setsid -w timeout 300 bash "${ENV_SCRIPT}" --skip-network "$@" </dev/null >"${OUT}" 2>&1
    RC=$?
}
run_lic() {
    RUN_N=$((RUN_N + 1))
    OUT="${CASE_DIR}/out.${RUN_N}.lic"
    env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" PATH="${STUB}:${PATH}" \
        timeout 300 bash "${LIC_SCRIPT}" "$@" </dev/null >"${OUT}" 2>&1
    RC=$?
}

expect_rc() { [[ "${RC}" == "$1" ]] && ok "exit ${RC}" || { ng "exit expected $1, got ${RC}"; sed 's/^/      | /' "${OUT}" | tail -30; }; }
expect_out() { grep -qE -- "$1" "${OUT}" && ok "output: $1" || ng "output lacks: $1"; }
expect_no_out() { grep -qE -- "$1" "${OUT}" && ng "output has: $1" || ok "output lacks: $1"; }
expect_phase() { local p; p="$(lr_val phase)"; [[ "${p}" == "$1" ]] && ok "phase=${p}" || ng "phase expected $1, got ${p:-<none>}"; }
expect_env() { local v; v="$(env_val "$1")"; [[ "${v}" == "$2" ]] && ok "status $1=${v}" || ng "status $1=${v:-<none>} (expected $2)"; }
history_last_recovery() { grep -v '^#' "${STATE}/machine-id-history.tsv" 2>/dev/null | tail -n 1 | cut -f5; }
expect_history() { local v; v="$(history_last_recovery)"; [[ "${v}" == "$1" ]] && ok "history recovery=${v}" || ng "history recovery=${v:-<none>} (expected $1)"; }
cli_calls() { grep -c -- "$1" "${R}/stub/cli-calls" 2>/dev/null || true; }
# Unity CLI の認証・ライセンスのジョブ（環境確認の unity-cli --version は除く）
no_cli_jobs() { ! grep -qE '^(auth|license) ' "${R}/stub/cli-calls" 2>/dev/null; }

alive() { local s; s="$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)"; [[ -n "${s}" && "${s}" != Z ]]; }
iso_dirs() { compgen -G "${R}/tmp/cc-muse-license.*" || true; }
expect_no_iso() { [[ -z "$(iso_dirs)" ]] && ok "no isolation directory" || ng "isolation directory remains: $(iso_dirs)"; }
case_daemons() {
    local p cmd
    for p in /proc/[0-9]*; do
        p="${p#/proc/}"
        alive "${p}" || continue
        case "$(cat "/proc/${p}/comm" 2>/dev/null)" in dbus-daemon|gnome-keyring-d) ;; *) continue ;; esac
        cmd="$(tr '\0' ' ' <"/proc/${p}/cmdline" 2>/dev/null || true)"
        [[ "${cmd}" == *"${R}/tmp/"* ]] && echo "${p}"
    done
}
expect_no_daemons() {
    local i d
    for (( i = 0; i < 30; i++ )); do d="$(case_daemons)"; [[ -z "${d}" ]] && break; sleep 0.1; done
    [[ -z "${d}" ]] && ok "no session daemons left" || ng "session daemons left: ${d}"
}
expect_locks_free() {
    flock -n "${STATE}/.restore.lock" true && ok "restore lock free" || ng "restore lock still held"
    local pl="${H}/workspace/logs/cc-muse/pipeline/.run_pipeline.lock"
    if [[ ! -e "${pl}" ]] || flock -n "${pl}" true; then ok "pipeline lock free"; else ng "pipeline lock still held"; fi
}
wait_file() { local i; for (( i = 0; i < ${2:-100}; i++ )); do [[ -e "$1" ]] && return 0; sleep 0.1; done; return 1; }

# URL・トークンが端末への出力以外（ログ・状態ファイル・履歴）に現れないこと
expect_no_secret_files() {
    local pat="${CASE_DIR}/secret.pat"
    printf '%s\n%s\n' "${TEST_URL_SECRET}" "${TEST_TOKEN_SECRET}" >"${pat}"
    if grep -rlF -f "${pat}" "${R}" 2>/dev/null | grep -v "/stub/\|/home/hatch/bin/unity-cli$"; then
        ng "URL/token found in files"
    else
        ok "no URL/token in logs/state"
    fi
    if grep -rqF -- "${MID}" "${H}/workspace/logs" 2>/dev/null; then ng "full machine-id in logs"; else ok "machine-id not in logs"; fi
}

# prepared（77）まで進める
to_prepared() {
    run_env
    [[ "${RC}" == 77 ]] || { ng "expected 77 to reach prepared, got ${RC}"; sed 's/^/      | /' "${OUT}" | tail -30; return 1; }
    return 0
}
# login_started（78）まで進める
to_signin() {
    to_prepared || return 1
    run_env --user-ready
    [[ "${RC}" == 78 ]] || { ng "expected 78 to reach login_started, got ${RC}"; sed 's/^/      | /' "${OUT}" | tail -30; return 1; }
    return 0
}

# ============================================================================
# ケース
# ============================================================================
t_valid_skip() {
    begin valid_skip || return 0
    echo valid >"${R}/stub/unity-mode"
    run_env
    expect_rc 0
    expect_env license valid
    expect_env license_recovery not_needed
    expect_env license_mode auto:split
    expect_history not_needed
    [[ ! -e "${R}/${LR_STATE_REL}" ]] && no_cli_jobs && ok "restore_unity_license.sh not invoked" || ng "recovery started"
    [[ ! -e "${STATE}/license-restore" ]] && ok "no license-restore state dir" || ng "license-restore dir created"
    expect_locks_free
    end_case
}

# 既定（端末なし → split）: 無効 → prepare → 77 → --user-ready で 78（URL）→ 別のセッションから再実行で完了
t_split_full_flow() {
    begin split_full_flow || return 0
    run_env
    expect_rc 77
    expect_env license invalid
    expect_env license_recovery awaiting_user_ready
    expect_env license_recovery_phase prepared
    expect_env exit_code 77
    expect_history awaiting_user_ready
    expect_phase prepared
    expect_out 'restore_environment.sh --skip-network --user-ready'
    expect_no_out 'login.example.invalid'
    no_cli_jobs && ok "Unity CLI not started before --user-ready" || ng "CLI started"
    local sup sid; sup="$(lr_val supervisor_pid)"; sid="$(lr_val session_id)"
    alive "${sup}" && ok "supervisor kept for the next step" || ng "supervisor gone"
    expect_locks_free
    # 同じ状態で再実行しても、新しい prepare はしない（同じセッション）
    run_env
    expect_rc 77
    [[ "$(lr_val session_id)" == "${sid}" ]] && ok "same session reused (idempotent)" || ng "new session created"
    expect_out '進行中です（状態 prepared）'
    # --user-ready: URL を端末に表示して 78
    run_env --user-ready
    expect_rc 78
    expect_out 'https://login.example.invalid/authorize'
    expect_phase login_started
    expect_env license_recovery awaiting_signin
    expect_env license recovering
    expect_history awaiting_signin
    expect_no_secret_files
    expect_locks_free
    # ユーザーがサインインした（別のセッションから再実行する）
    touch "${R}/stub/approve"
    run_env
    expect_rc 0
    expect_phase verified
    expect_env license valid
    expect_env license_recovery completed
    expect_env license_recovery_phase verified
    expect_env exit_code 0
    expect_history completed
    expect_out 'restore_unity_license.sh login-wait'
    [[ "$(cli_calls 'license activate')" == 1 ]] && ok "activate called once" || ng "activate calls $(cli_calls 'license activate')"
    grep -q '^editor DBUS= KEYRING=$' "${R}/stub/unity-calls" && ok "verify ran without private D-Bus/keyring" || ng "editor env: $(cat "${R}/stub/unity-calls")"
    expect_no_iso
    expect_no_daemons
    alive "${sup}" && ng "supervisor still alive" || ok "supervisor stopped"
    expect_no_secret_files
    expect_locks_free
    # 完了後の再実行: 有効なので何もしない
    run_env
    expect_rc 0
    expect_env license_recovery not_needed
    [[ "$(cli_calls 'license activate')" == 1 ]] && ok "no further activate" || ng "activate called again"
    end_case
}

# interactive（端末あり）: restore_unity_license.sh run を使う
t_interactive_run() {
    begin interactive_run || return 0
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_ASSUME_TTY=1)
    touch "${R}/stub/approve"
    RUN_N=$((RUN_N + 1)); OUT="${CASE_DIR}/out.${RUN_N}.env"
    printf 'yes\n' | env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" PATH="${STUB}:${PATH}" \
        timeout 300 bash "${ENV_SCRIPT}" --skip-network >"${OUT}" 2>&1
    RC=$?
    expect_rc 0
    expect_out 'restore_unity_license.sh run'
    expect_env license_mode auto:interactive
    expect_env license_recovery completed
    expect_phase verified
    expect_no_iso
    expect_no_daemons
    expect_locks_free
    end_case
    # 準備完了の確認に yes 以外: run が後片付けをして 76（セッションは中止）
    begin interactive_declined || return 0
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_ASSUME_TTY=1)
    RUN_N=$((RUN_N + 1)); OUT="${CASE_DIR}/out.${RUN_N}.env"
    printf 'no\n' | env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" PATH="${STUB}:${PATH}" \
        timeout 300 bash "${ENV_SCRIPT}" --skip-network --license-mode interactive >"${OUT}" 2>&1
    RC=$?
    expect_rc 76
    expect_phase aborted
    expect_env license_recovery failed
    expect_env license_recovery_exit_code 84
    no_cli_jobs && ok "Unity CLI not started" || ng "CLI started"
    expect_no_iso
    expect_no_daemons
    end_case
    # interactive で prepared から再開: 準備完了の確認（yes）→ login（完了まで待つ）→ 完了
    begin interactive_resume || return 0
    to_prepared || { end_case; return; }
    touch "${R}/stub/approve"
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_ASSUME_TTY=1)
    RUN_N=$((RUN_N + 1)); OUT="${CASE_DIR}/out.${RUN_N}.env"
    printf 'yes\n' | env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" PATH="${STUB}:${PATH}" \
        timeout 300 bash "${ENV_SCRIPT}" --skip-network >"${OUT}" 2>&1
    RC=$?
    expect_rc 0
    expect_out 'login --user-ready'
    expect_phase verified
    expect_env license_recovery completed
    end_case
}

t_mode_none_and_check_only() {
    begin mode_none_check_only || return 0
    run_env --license-mode none
    expect_rc 74
    expect_env license_recovery not_attempted
    [[ ! -e "${R}/${LR_STATE_REL}" ]] && ok "no recovery session" || ng "recovery started"
    run_env --check-only
    expect_rc 74
    expect_env license_recovery not_attempted
    # 進行中のセッションがあっても、--check-only・none・--skip-unity では再開しない（状態も変えない）
    to_prepared || { end_case; return; }
    local before; before="$(cat "${R}/${LR_STATE_REL}")"
    run_env --check-only
    expect_out '--check-only のため再開しません'
    [[ "$(cat "${R}/${LR_STATE_REL}")" == "${before}" ]] && ok "state unchanged by --check-only" || ng "state changed"
    run_env --license-mode none
    expect_rc 74
    expect_out '--license-mode none のため再開しません'
    run_env --skip-unity
    expect_rc 0
    expect_env license_recovery skipped
    expect_out '--skip-unity のため再開しません'
    [[ "$(cat "${R}/${LR_STATE_REL}")" == "${before}" ]] && ok "state unchanged" || ng "state changed"
    no_cli_jobs && ok "Unity CLI not started" || ng "CLI started"
    end_case
}

t_undeterminable_no_recovery() {
    begin undeterminable_no_recovery || return 0
    echo undeterminable >"${R}/stub/unity-mode"
    run_env
    expect_rc 75
    expect_env license undeterminable
    [[ ! -e "${R}/${LR_STATE_REL}" ]] && ok "no recovery on undeterminable" || ng "recovery started"
    end_case
}

t_prepare_failures() {
    begin prepare_apt_failure || return 0
    : >"${R}/stub/installed"
    echo fail >"${R}/stub/apt-plan"
    run_env
    expect_rc 76
    expect_env license_recovery failed
    expect_env license_recovery_exit_code 81
    expect_env license_recovery_last_command prepare
    expect_no_iso
    expect_locks_free
    end_case

    begin prepare_isolation_failure || return 0
    rm -f "${R}/usr/bin/dbus-daemon"
    run_env
    expect_rc 72
    expect_env license_recovery isolation_failed
    expect_env license_recovery_exit_code 82
    expect_no_iso
    expect_no_daemons
    expect_locks_free
    end_case
}

t_login_failure() {
    begin login_failure || return 0
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_LOGIN_TIMEOUT=20)
    echo fail >"${R}/stub/mode.auth-login"
    to_signin || { end_case; return; }
    touch "${R}/stub/approve"
    run_env
    expect_rc 76
    expect_phase prepared
    expect_env license_recovery failed
    expect_env license_recovery_exit_code 84
    expect_out '残り 2 回'
    expect_out 'restore_environment.sh --skip-network --user-ready'
    [[ "$(cli_calls 'license activate')" == 0 ]] && ok "no activate after failed login" || ng "activate called"
    # 再実行（--user-ready なし）では URL を発行しない
    run_env
    expect_rc 77
    [[ "$(cli_calls 'auth login')" == 1 ]] && ok "no automatic login retry" || ng "login retried"
    # 明示的に再試行 → 成功
    run_env --user-ready
    expect_rc 78
    run_env
    expect_rc 0
    expect_phase verified
    end_case
}

t_activate_failure() {
    begin activate_failure || return 0
    echo fail >"${R}/stub/mode.license-activate"
    to_signin || { end_case; return; }
    touch "${R}/stub/approve"
    run_env
    expect_rc 76
    expect_phase logged_in
    [[ "$(lr_val activate_state)" == failed ]] && ok "activate_state=failed" || ng "activate_state=$(lr_val activate_state)"
    expect_env license_recovery_exit_code 85
    expect_out '--retry-activate'
    # 再実行しても activate を自動では再試行しない
    run_env
    expect_rc 76
    [[ "$(cli_calls 'license activate')" == 1 ]] && ok "activate not retried automatically" || ng "activate calls $(cli_calls 'license activate')"
    expect_phase logged_in
    # 明示的に再試行 → 成功
    run_env --retry-activate
    expect_rc 0
    [[ "$(cli_calls 'license activate')" == 2 ]] && ok "activate retried once with --retry-activate" || ng "activate calls $(cli_calls 'license activate')"
    expect_phase verified
    expect_no_iso
    expect_no_daemons
    end_case
}

t_verify_failures() {
    begin verify_invalid || return 0
    echo invalid >"${R}/stub/unity-mode-after-activate"
    to_signin || { end_case; return; }
    touch "${R}/stub/approve"
    run_env
    expect_rc 76
    expect_phase cleaned
    expect_env license invalid
    expect_env license_recovery_exit_code 87
    expect_no_iso
    expect_no_daemons
    # 再実行: verify_invalid の cleaned は再開せず、確認し直して新しい復旧セッションを準備する（サインインが再び必要）
    local old; old="$(lr_val session_id)"
    run_env
    expect_rc 77
    [[ "$(lr_val session_id)" != "${old}" ]] && ok "new session prepared" || ng "same session"
    compgen -G "${STATE}/license-restore/history/*_${old}_*.state" >/dev/null && ok "old session archived" || ng "old session not archived"
    [[ "$(cli_calls 'license activate')" == 1 ]] && ok "no automatic re-activation" || ng "activate called again"
    end_case

    begin verify_undeterminable || return 0
    echo undeterminable >"${R}/stub/unity-mode-after-activate"
    to_signin || { end_case; return; }
    touch "${R}/stub/approve"
    run_env
    expect_rc 75
    expect_phase cleaned
    expect_env license_recovery undeterminable
    # 再実行: verify から再開する（activate は再実行しない）
    echo valid >"${R}/stub/unity-mode"
    run_env
    expect_rc 0
    expect_phase verified
    expect_out 'restore_unity_license.sh verify'
    [[ "$(cli_calls 'license activate')" == 1 ]] && ok "activate not repeated" || ng "activate repeated"
    end_case
}

# VM 交換（boot_id の変化）: 以前のセッションは再開せず、そのプロセスにも何もしない
t_vm_swap() {
    begin vm_swap || return 0
    to_prepared || { end_case; return; }
    local sup old iso; sup="$(lr_val supervisor_pid)"; old="$(lr_val session_id)"; iso="$(lr_val iso_dir)"
    # 監視プロセスが boot_id の変化に反応しないよう停止しておく（このスクリプトがシグナルを送らないことを確認する）
    kill -STOP "${sup}"
    echo "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" >"${R}/proc/sys/kernel/random/boot_id"
    run_env --user-ready
    expect_out 'VM 交換・再起動の前のものです（boot_id 不一致）。再開せず'
    [[ -d "${iso}" ]] && ok "old isolation directory untouched" || ng "old isolation directory removed"
    alive "${sup}" && ok "old supervisor not signalled" || ng "old supervisor gone"
    [[ "$(awk '{print $3}' "/proc/${sup}/stat")" == T ]] && ok "old supervisor still stopped (no SIGCONT/SIGTERM)" || ng "old supervisor state changed"
    compgen -G "${STATE}/license-restore/history/*_${old}_*.state" >/dev/null && ok "old state archived to history" || ng "old state not archived"
    # 新しいセッションは prepare まで進み、--user-ready で URL を表示する（新しい boot_id で）
    [[ "$(lr_val session_id)" != "${old}" ]] && ok "new session" || ng "same session"
    expect_rc 78
    [[ "$(lr_val boot_id)" == "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" ]] && ok "new session has new boot_id" || ng "boot_id $(lr_val boot_id)"
    kill -CONT "${sup}" 2>/dev/null
    end_case
}

# ロックの競合・デッドロックの防止
t_locks() {
    begin lock_contention || return 0
    mkdir -p "${STATE}" "${H}/workspace/logs/cc-muse/pipeline"
    chmod 700 "${H}/workspace/state" "${STATE}" 2>/dev/null
    ( exec 7>>"${STATE}/.restore.lock"; flock -n 7; touch "${CASE_DIR}/held"; sleep 30 ) &
    CASE_PIDS+=("$!")
    wait_file "${CASE_DIR}/held"
    run_env
    expect_rc 70
    expect_out '別の restore_environment.sh'
    [[ ! -e "${R}/${LR_STATE_REL}" ]] && ok "no recovery while locked" || ng "recovery started"
    kill_case_processes; CASE_PIDS=()
    ( exec 7>>"${H}/workspace/logs/cc-muse/pipeline/.run_pipeline.lock"; flock -n 7; touch "${CASE_DIR}/held2"; sleep 30 ) &
    CASE_PIDS+=("$!")
    wait_file "${CASE_DIR}/held2"
    run_env
    expect_rc 70
    expect_out 'run_pipeline.sh が実行中'
    end_case

    # 子（restore_unity_license.sh）の実行中: ロックは親から引き継がれ、他の実行は待たずに失敗する（デッドロックしない）
    begin lock_inherited || return 0
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_PAUSE_AT=after_iso)
    RUN_N=$((RUN_N + 1)); OUT="${CASE_DIR}/out.${RUN_N}.env"
    env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" PATH="${STUB}:${PATH}" \
        timeout 300 bash "${ENV_SCRIPT}" --skip-network </dev/null >"${OUT}" 2>&1 &
    local bg=$! main_out="${OUT}"
    CASE_PIDS+=("${bg}")
    if wait_file "${R}/pause.after_iso" 600; then
        flock -n "${STATE}/.restore.lock" true && ng "restore lock free during child" || ok "restore lock held during child"
        local t0; t0=$(date +%s)
        local saved_extra=("${EXTRA_ENV[@]}")
        EXTRA_ENV=("${saved_extra[@]:0:${#saved_extra[@]}-1}")
        run_env
        expect_rc 70
        run_lic prepare
        expect_rc 80
        expect_out '実行中です'
        run_lic --lock-held-by-parent prepare
        expect_rc 80
        (( $(date +%s) - t0 < 60 )) && ok "contenders failed fast (no deadlock)" || ng "contenders took too long"
        EXTRA_ENV=("${saved_extra[@]}")
        rm -f "${R}/pause.after_iso"
    else
        ng "child did not reach after_iso"
    fi
    wait "${bg}"; RC=$?; OUT="${main_out}"
    expect_rc 77
    expect_out 'ロックを引き継ぎました'
    expect_phase prepared
    expect_locks_free
    end_case

    # --lock-held-by-parent の検証（引き継いだ fd がロックファイルでない・保持できない場合は 80。開き直さない）
    begin lock_flag_validation || return 0
    mkdir -p "${STATE}" "${H}/workspace/logs/cc-muse/pipeline"
    run_lic --lock-held-by-parent prepare
    expect_rc 80
    expect_out 'fd 8'
    RUN_N=$((RUN_N + 1)); OUT="${CASE_DIR}/out.${RUN_N}.lic"
    env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" PATH="${STUB}:${PATH}" \
        bash "${LIC_SCRIPT}" --lock-held-by-parent prepare 8>>"${CASE_DIR}/other.lock" 9>>"${CASE_DIR}/other2.lock" </dev/null >"${OUT}" 2>&1
    RC=$?
    expect_rc 80
    expect_out 'fd 8'
    run_lic --lock-held-by-parent status
    expect_rc 2
    run_lic --lock-held-by-parent
    expect_rc 2
    [[ ! -e "${R}/${LR_STATE_REL}" ]] && ok "nothing prepared" || ng "prepared"
    end_case
}

# 監視プロセスの消失
t_supervisor_lost() {
    begin supervisor_lost_prepared || return 0
    to_prepared || { end_case; return; }
    kill -KILL "$(lr_val supervisor_pid)"
    sleep 0.3
    run_env --user-ready
    expect_rc 76
    expect_out 'restore_unity_license.sh cleanup'
    no_cli_jobs && ok "Unity CLI not started without supervisor" || ng "CLI started"
    run_lic cleanup
    expect_rc 0
    expect_phase aborted
    run_env
    expect_rc 77
    expect_phase prepared
    end_case

    begin supervisor_lost_login || return 0
    to_signin || { end_case; return; }
    kill -KILL "$(lr_val supervisor_pid)"
    sleep 0.3
    run_env
    expect_rc 79
    expect_phase cleanup_pending
    expect_env license_recovery cleanup_pending
    expect_env license_recovery_exit_code 89
    # 再実行: 後片付け → 中止 → 確認し直して新しいセッションを準備（ログインの再試行は --user-ready が必要）
    run_env
    expect_rc 77
    expect_phase prepared
    expect_out 'cleanup'
    [[ "$(cli_calls 'auth login')" == 1 ]] && ok "login not retried automatically" || ng "login retried"
    end_case
}

# 後片付けの失敗: 安全に停止し（79）、再実行で再試行する
t_cleanup_failure() {
    begin cleanup_failure || return 0
    echo broker >"${R}/stub/mode.license-activate"
    touch "${R}/stub/broker-ignore-term"
    to_signin || { end_case; return; }
    touch "${R}/stub/approve"
    run_env
    expect_rc 79
    expect_phase cleanup_pending
    expect_env license_recovery cleanup_pending
    expect_env license_recovery_exit_code 88
    expect_out 'SIGKILL は送りません'
    local b; b="$(head -n 1 "${R}/stub/broker-pids")"
    alive "${b}" && ok "broker ignoring SIGTERM is left running (no SIGKILL)" || ng "broker killed"
    # 再実行しても終了しないプロセスが残る間は 79 のまま
    run_env
    expect_rc 79
    # 利用者が手動で対処した後に再実行 → 後片付け → verify → 完了
    kill -KILL "${b}"; sleep 0.3
    run_env
    expect_rc 0
    expect_phase verified
    expect_no_iso
    expect_no_daemons
    end_case
}

# 中断（Ctrl-C）: 親子とも中断し、再実行で続きから再開する
t_interrupt() {
    begin interrupt_login_wait || return 0
    to_signin || { end_case; return; }
    RUN_N=$((RUN_N + 1)); OUT="${CASE_DIR}/out.${RUN_N}.env"
    env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" PATH="${STUB}:${PATH}" \
        setsid python3 -I -c 'import os, signal, sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])' \
        /bin/bash "${ENV_SCRIPT}" --skip-network </dev/null >"${OUT}" 2>&1 &
    local bg=$!
    CASE_PIDS+=("${bg}")
    local i
    for (( i = 0; i < 300; i++ )); do grep -q 'login-wait' "${OUT}" 2>/dev/null && break; sleep 0.1; done
    sleep 1
    kill -INT -- "-${bg}"   # 端末の Ctrl-C と同じく、プロセスグループ全体に送る
    wait "${bg}"; RC=$?
    expect_rc 130
    expect_env license_recovery interrupted
    expect_env exit_code 130
    expect_phase login_started
    expect_locks_free
    touch "${R}/stub/approve"
    run_env
    expect_rc 0
    expect_phase verified
    end_case
}

# 既存のスクリプトの回帰: restore_unity_license.sh の各サブコマンドは単独でも従来どおり動く
t_standalone_regression() {
    begin standalone_regression || return 0
    run_lic prepare
    expect_rc 0
    expect_phase prepared
    run_lic login --user-ready --detach
    expect_rc 0
    expect_out 'https://login.example.invalid/authorize'
    touch "${R}/stub/approve"
    run_lic login-wait; expect_rc 0; expect_phase logged_in
    run_lic activate; expect_rc 0; expect_phase activated
    run_lic cleanup; expect_rc 0; expect_phase cleaned
    echo valid >"${R}/stub/unity-mode"
    run_lic verify; expect_rc 0; expect_phase verified
    run_lic status; expect_rc 0
    expect_no_iso
    expect_no_daemons
    expect_locks_free
    # 統一の入口は、復旧済み（verified）の記録があっても有効なら何もしない
    run_env
    expect_rc 0
    expect_env license_recovery not_needed
    end_case
}

t_static() {
    begin static || return 0
    bash -n "${ENV_SCRIPT}" && bash -n "${LIC_SCRIPT}" && ok "bash -n" || ng "bash -n"
    if command -v shellcheck >/dev/null; then
        LANG=C.UTF-8 shellcheck -x "${ENV_SCRIPT}" "${LIC_SCRIPT}" "${BASH_SOURCE[0]}" && ok "shellcheck" || ng "shellcheck"
    fi
    end_case
}

t_static
t_valid_skip
t_split_full_flow
t_interactive_run
t_mode_none_and_check_only
t_undeterminable_no_recovery
t_prepare_failures
t_login_failure
t_activate_failure
t_verify_failures
t_vm_swap
t_locks
t_supervisor_lost
t_cleanup_failure
t_interrupt
t_standalone_regression

echo
echo "PASSED: ${PASSED}  FAILED: ${FAILED}"
if (( FAILED > 0 )); then
    echo "失敗したケース: ${FAILED_NAMES[*]}"
    echo "作業ディレクトリ: ${WORK}"
    exit 1
fi
[[ -n "${KEEP_WORK:-}" ]] || rm -rf "${WORK}"
exit 0
