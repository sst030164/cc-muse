#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2317,SC2119,SC2120,SC2012,SC2013,SC2016  # テスト用の簡潔な書き方を許容する
# restore_environment.sh のスタブテスト（Claude Code on the web などの開発環境用。Muse では実行しない）。
#
# 実環境の /home/hatch・/proc・Unity・GitHub には触れない。テスト用のルート（一時ディレクトリ）に
# 偽の /home/hatch・/proc・/etc を作り、unity-run が呼ぶ setpriv・ssh・ssh-keygen をスタブに置き換えて実行する。
#
# 使い方:
#   scripts/tests/test_restore_environment.sh [ケース名の部分一致...]

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET="$(cd "${SCRIPT_DIR}/.." && pwd)/restore_environment.sh"

if [[ -e /home/hatch/tools ]]; then
    echo "このテストは Muse（/home/hatch/tools がある環境）では実行しません" >&2
    exit 2
fi
command -v git >/dev/null && command -v setsid >/dev/null && command -v flock >/dev/null \
    || { echo "git・setsid・flock が必要です" >&2; exit 2; }

WORK="$(mktemp -d /tmp/test_restore_env.XXXXXX)"
STUB="${WORK}/stubbin"
mkdir -p "${STUB}"
PASS=0
FAIL=0
FAILED_CASES=()
CASE=""
CASE_FAIL=0
BG_PIDS=()      # テストが起動した既存プロセスの代わり（ブローカー・Editor など）

ok() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$*"; }
ng() { FAIL=$((FAIL + 1)); CASE_FAIL=1; printf '  NG   %s\n' "$*"; }

cleanup_all() {
    local p
    for p in "${BG_PIDS[@]+"${BG_PIDS[@]}"}" $(cat "${WORK}/bg.pids" 2>/dev/null); do kill -KILL "${p}" 2>/dev/null; done
    rm -rf "${WORK}"
}
[[ -n "${KEEP_WORK:-}" ]] || trap cleanup_all EXIT

want() {
    # 引数のケース名フィルタ
    local f
    (( ${#FILTERS[@]} == 0 )) && return 0
    for f in "${FILTERS[@]}"; do [[ "$1" == "${f}" ]] && return 0; done
    return 1
}
FILTERS=("$@")

# ----------------------------------------------------------------------------
# スタブ
# ----------------------------------------------------------------------------
# setpriv（unity-run が exec する）→ 偽の Unity Editor
cat >"${STUB}/setpriv" <<'EOF'
#!/bin/bash
root="${CC_MUSE_RESTORE_TEST_ROOT}"
printf '%s\n' "$@" >"${root}/unity.args"
echo "$$" >>"${root}/unity.pids"
logfile=""; proj=""
args=("$@")
for (( i = 0; i < ${#args[@]}; i++ )); do
    case "${args[i]}" in
        -logFile) logfile="${args[i+1]}" ;;
        -projectPath) proj="${args[i+1]}" ;;
    esac
done
w() { [[ -n "${logfile}" ]] && printf '%s\n' "$@" >>"${logfile}"; }
case "${FAKE_UNITY_MODE:-ok}" in
    ok) w "Fake Unity started" "Exiting batchmode successfully now!"; mkdir -p "${proj}/Library"; exit 0 ;;
    198) w "Fake Unity started"; exit 198 ;;
    exit1) w "Fake Unity: Scripts have compiler errors."; exit 1 ;;
    licerr) w "[Licensing::Module] Error: No valid Unity Editor license found."; exit 1 ;;
    licerr0) w "LICENSE SYSTEM: License is not active"; exit 0 ;;
    nolog) exit 0 ;;
    leftover) w "Fake Unity started"; sleep 300 & echo "$!" >>"${root}/unity.pids"; exit 0 ;;
    timeout)
        w "Fake Unity started"
        sleep 300 & echo "$!" >>"${root}/unity.pids"
        : >"${root}/unity.started"
        wait ;;
    timeout_ignore_term)
        trap '' TERM
        w "Fake Unity started"
        (trap '' TERM; exec sleep 300) & echo "$!" >>"${root}/unity.pids"
        : >"${root}/unity.started"
        while true; do sleep 1; done ;;
esac
exit 99
EOF

# ssh: -G は設定の解決結果を返す。それ以外は GitHub の代わりに手元の bare リポジトリへ接続する
cat >"${STUB}/ssh" <<'EOF'
#!/bin/bash
root="${CC_MUSE_RESTORE_TEST_ROOT}"
for a in "$@"; do
    if [[ "${a}" == "-G" ]]; then
        printf 'user git\nidentityfile %s\nuserknownhostsfile %s %s\n' \
            "${root}/home/hatch/.ssh/id_ed25519" "${root}/home/hatch/.ssh/known_hosts" "${root}/home/hatch/.ssh/known_hosts2"
        exit 0
    fi
done
printf '%s\n' "$@" >"${root}/ssh.args"
case "${FAKE_SSH_MODE:-ok}" in
    ok) exec git-upload-pack "${FAKE_ORIGIN}" ;;
    fail) echo "git@github.invalid: Permission denied (publickey)." >&2; exit 255 ;;
    hang) echo "$$" >>"${root}/ssh.pids"; exec sleep 300 ;;
esac
EOF

cat >"${STUB}/ssh-keygen" <<'EOF'
#!/bin/bash
host=""; file=""
while (( $# > 0 )); do
    case "$1" in -F) host="$2"; shift ;; -f) file="$2"; shift ;; esac
    shift
done
grep -q "^${host} " "${file}" 2>/dev/null
EOF
chmod +x "${STUB}"/*

# ----------------------------------------------------------------------------
# テスト用のルート
# ----------------------------------------------------------------------------
add_proc() {
    # $1: PID $2: comm $3: exe（空なら作らない） $4...: argv
    local d="${ROOT}/proc/$1"
    mkdir -p "${d}"
    printf '%s\n' "$2" >"${d}/comm"
    [[ -n "$3" ]] && ln -s "$3" "${d}/exe"
    shift 3
    if (( $# > 0 )); then printf '%s\0' "$@" >"${d}/cmdline"; else : >"${d}/cmdline"; fi
}

# 実際に動いている無関係のプロセス（既存の Unity・ブローカーの代わり。終了させられないことを確認する）
start_bg() {
    setsid sleep 1000 </dev/null >/dev/null 2>&1 &
    # $( ) の中で呼ばれるため、配列ではなくファイルに記録する（終了時に停止する）
    echo "$!" >>"${WORK}/bg.pids"
    echo "$!"
}

make_root() {
    CASE_DIR="${WORK}/${CASE}"
    ROOT="${CASE_DIR}/root"
    H="${ROOT}/home/hatch"
    mkdir -p "${ROOT}"
    : >"${ROOT}/.cc-muse-restore-test-root"
    mkdir -p "${ROOT}/etc" "${ROOT}/tmp" "${ROOT}/proc/sys/kernel/random" "${ROOT}/var/lib/hatch/git"
    printf 'NAME="Ubuntu"\nID=ubuntu\nVERSION_ID="24.04"\n' >"${ROOT}/etc/os-release"
    MID="0123456789abcdef0123456789abcdef"
    echo "${MID}" >"${ROOT}/etc/machine-id"
    echo "11111111-2222-3333-4444-555555555555" >"${ROOT}/proc/sys/kernel/random/boot_id"
    printf 'MemTotal:        8000000 kB\nMemAvailable:    2000000 kB\n' >"${ROOT}/proc/meminfo"
    : >"${ROOT}/proc/locks"

    mkdir -p "${H}/bin" "${H}/workspace"
    local bdir="${H}/tools/blender/blender-4.5.17-linux-x64"
    mkdir -p "${bdir}"
    printf '#!/bin/bash\necho "Blender 4.5.17 LTS"\necho "build date: test"\n' >"${bdir}/blender"
    chmod +x "${bdir}/blender"
    ln -s "${bdir}/blender" "${H}/bin/blender"
    local udir="${H}/tools/unity/6000.3.10f1"
    mkdir -p "${udir}/Editor/Data/PlaybackEngines/WebGLSupport"
    printf '#!/bin/bash\necho "real Unity must not be executed directly" >&2\nexit 97\n' >"${udir}/Editor/Unity"
    chmod +x "${udir}/Editor/Unity"
    ln -s "${udir}/Editor/Unity" "${H}/bin/unity"
    mkdir -p "${H}/tools/unity-cli/bin"
    printf '#!/bin/bash\necho "1.3.0"\n' >"${H}/tools/unity-cli/bin/unity"
    chmod +x "${H}/tools/unity-cli/bin/unity"
    printf '#!/bin/bash\nexec "%s" "$@"\n' "${H}/tools/unity-cli/bin/unity" >"${H}/bin/unity-cli"
    chmod +x "${H}/bin/unity-cli"
    # 実機と同じ内容（setpriv は PATH のスタブが受け取る）
    # shellcheck disable=SC2016
    printf '#!/bin/bash\nexec setpriv --reuid 0 --regid 65534 --clear-groups /home/hatch/bin/unity "$@"\n' >"${H}/bin/unity-run"
    chmod +x "${H}/bin/unity-run"

    # SSH（鍵はダミー。内容がログに出ないことを確認する）
    mkdir -p "${H}/.ssh"; chmod 700 "${H}/.ssh"
    printf 'Host github.com\n  IdentityFile %s\n' "${H}/.ssh/id_ed25519" >"${H}/.ssh/config"
    DUMMY_KEY="DUMMY-PRIVATE-KEY-${RANDOM}${RANDOM}"
    echo "${DUMMY_KEY}" >"${H}/.ssh/id_ed25519"
    chmod 600 "${H}/.ssh/config" "${H}/.ssh/id_ed25519"
    echo "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITEST" >"${H}/.ssh/known_hosts"

    # Git（origin は ssh:// の URL。ssh スタブが手元の bare リポジトリにつなぐ）
    export GIT_CONFIG_GLOBAL="${ROOT}/var/lib/hatch/git/config"
    git config --file "${GIT_CONFIG_GLOBAL}" user.name "Test User"
    git config --file "${GIT_CONFIG_GLOBAL}" init.defaultBranch main
    REPO="${H}/workspace/repositories/cc-muse"
    mkdir -p "${REPO}"
    git -C "${REPO}" init -q -b main
    git -C "${REPO}" -c user.email=t@example.invalid commit -q --allow-empty -m init
    FAKE_ORIGIN="${CASE_DIR}/origin.git"
    git clone -q --bare "${REPO}" "${FAKE_ORIGIN}"
    git -C "${REPO}" remote add origin "ssh://git@github.invalid/sst030164/cc-muse.git"
    git -C "${REPO}" config core.sshCommand "ssh -F /home/hatch/.ssh/config"
    export FAKE_ORIGIN

    # 既存の検証用コピー・WebGL 成果物（変更されないことを確認する）
    mkdir -p "${H}/workspace/tests/cc-muse/unity-repo-test/ProjectSettings" "${H}/workspace/output/cc-muse/unity/sample-house-webgl"
    echo "m_EditorVersion: 6000.3.10f1" >"${H}/workspace/tests/cc-muse/unity-repo-test/ProjectSettings/ProjectVersion.txt"
    echo "existing" >"${H}/workspace/tests/cc-muse/unity-repo-test/.cc-muse-test-copy"
    echo "<html></html>" >"${H}/workspace/output/cc-muse/unity/sample-house-webgl/index.html"
    echo "zip" >"${H}/workspace/output/cc-muse/unity/sample-house-webgl.zip"
    ARTIFACTS_BEFORE="$(snapshot_artifacts)"
    PROBE="${H}/workspace/tests/cc-muse/license-probe"
    STATE="${H}/workspace/state/cc-muse"
}

snapshot_artifacts() {
    (cd "${H}/workspace" && find tests/cc-muse/unity-repo-test output -exec stat -c '%n %s %Y %a' {} \; | sort
     find tests/cc-muse/unity-repo-test output -type f -exec sha256sum {} \; | sort)
}

begin() {
    CASE="$1"
    CASE_FAIL=0
    echo "== ${CASE}"
    unset FAKE_UNITY_MODE FAKE_SSH_MODE CC_MUSE_RESTORE_TEST_PROBE_TIMEOUT CC_MUSE_RESTORE_TEST_KILL_GRACE \
          CC_MUSE_RESTORE_TEST_GIT_TIMEOUT CC_MUSE_RESTORE_TEST_PAUSE_AT CC_MUSE_RESTORE_TEST_FAIL_AT \
          CC_MUSE_RESTORE_TEST_NO_SETSID CC_MUSE_RESTORE_TEST_CORRUPT_START CC_MUSE_RESTORE_TEST_SUPPRESS_KILL \
          CC_MUSE_RESTORE_TEST_PAUSE_BEFORE_SIGNAL CC_MUSE_RESTORE_TEST_NO_PIDFD CC_MUSE_RESTORE_TEST_PIDFD_OPEN_ERROR
    make_root
}

end_case() {
    check_no_residue
    check_artifacts_unchanged
    check_no_secrets
    if (( CASE_FAIL == 1 )); then FAILED_CASES+=("${CASE}"); fi
}

# 同期実行（シグナルを送らないケース）
run() {
    env CC_MUSE_RESTORE_TEST_ROOT="${ROOT}" PATH="${STUB}:${PATH}" \
        timeout 180 "${TARGET}" "$@" >"${CASE_DIR}/stdout.txt" 2>"${CASE_DIR}/stderr.txt"
    RC=$?
}

# バックグラウンド実行（$! がスクリプト自身になるよう、SIGINT の無視を解除して exec する）
run_bg() {
    env CC_MUSE_RESTORE_TEST_ROOT="${ROOT}" PATH="${STUB}:${PATH}" \
        python3 -I -c 'import os, signal, sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])' \
        "${TARGET}" "$@" >"${CASE_DIR}/stdout.txt" 2>"${CASE_DIR}/stderr.txt" &
    BG=$!
}

wait_file() {
    local f="$1" i=0
    while [[ ! -e "${f}" ]] && (( i < 300 )); do sleep 0.1; i=$((i + 1)); done
    [[ -e "${f}" ]]
}

check_rc() { [[ "${RC}" == "$1" ]] && ok "exit code $1" || ng "exit code ${RC} (expected $1)"; }

run_dir() { ls -d "${H}/workspace/logs/cc-muse/restore/"*/ 2>/dev/null | tail -n 1; }

summary_has() { grep -qF -- "$1" "$(run_dir)/summary.txt" 2>/dev/null && ok "summary: $1" || ng "summary lacks: $1"; }
out_has() { cat "${CASE_DIR}/stdout.txt" "${CASE_DIR}/stderr.txt" | grep -qF -- "$1" && ok "output: $1" || ng "output lacks: $1"; }
out_lacks() { cat "${CASE_DIR}/stdout.txt" "${CASE_DIR}/stderr.txt" | grep -qF -- "$1" && ng "output has: $1" || ok "output lacks: $1"; }

state_val() { awk -F'\t' -v k="$1" '$1 == k {print $2; exit}' "${STATE}/environment-status.tsv" 2>/dev/null; }
check_state() { local v; v="$(state_val "$1")"; [[ "${v}" == "$2" ]] && ok "state $1=$2" || ng "state $1=${v} (expected $2)"; }

unity_invoked() { [[ -e "${ROOT}/unity.args" ]]; }

check_no_residue() {
    local p st
    for p in $(cat "${ROOT}/unity.pids" "${ROOT}/ssh.pids" 2>/dev/null); do
        st="$(ps -o stat= -p "${p}" 2>/dev/null | tr -d ' ')"
        if [[ -n "${st}" && "${st}" != Z* ]]; then ng "leftover process ${p}"; kill -KILL "${p}" 2>/dev/null; fi
    done
    ok "no leftover probe processes"
    # ロックが解放されていること
    if [[ -e "${STATE}/.restore.lock" ]]; then
        flock -n "${STATE}/.restore.lock" true && ok "restore lock released" || ng "restore lock still held"
    fi
    local pl="${H}/workspace/logs/cc-muse/pipeline/.run_pipeline.lock"
    if [[ ! -e "${pl}" ]] || flock -n "${pl}" true; then ok "pipeline lock released"; else ng "pipeline lock still held"; fi
    # 作成途中の一時ディレクトリが残っていないこと
    if compgen -G "${H}/workspace/tests/cc-muse/.license-probe.staging.*" >/dev/null; then ng "staging dir left"; else ok "no staging dir"; fi
    if compgen -G "${STATE}/.*.tmp.*" >/dev/null; then ng "state tmp left"; else ok "no state tmp"; fi
}

check_artifacts_unchanged() {
    [[ "$(snapshot_artifacts)" == "${ARTIFACTS_BEFORE}" ]] && ok "existing test copy / WebGL artifacts unchanged" || ng "existing artifacts changed"
}

check_no_secrets() {
    local d
    d="$(run_dir)"
    [[ -n "${d}" ]] || return 0
    if grep -rqF -- "${DUMMY_KEY}" "${d}" "${CASE_DIR}/stdout.txt" "${CASE_DIR}/stderr.txt" "${STATE}" 2>/dev/null; then ng "private key content leaked"; else ok "no private key content in logs"; fi
    if grep -rqF -- "github.invalid" "${d}" "${CASE_DIR}/stdout.txt" "${CASE_DIR}/stderr.txt" 2>/dev/null; then ng "remote URL leaked"; else ok "no remote URL in logs"; fi
    if grep -rqF -- "${MID}" "${d}" "${CASE_DIR}/stdout.txt" "${CASE_DIR}/stderr.txt" 2>/dev/null; then ng "full machine-id in logs"; else ok "machine-id not in logs (hash only)"; fi
    local bad
    bad="$(find "${d}" "${STATE}" -newer "${ROOT}/.cc-muse-restore-test-root" \( -type f ! -perm 600 ! -name '.restore.lock' -o -type d ! -perm 700 \) -print 2>/dev/null)"
    [[ -z "${bad}" ]] && ok "log/state modes 0700/0600" || ng "bad modes: ${bad}"
}

# ============================================================================
# ケース
# ============================================================================

if want normal; then
    begin normal
    BROKER="$(start_bg)"
    add_proc "${BROKER}" unity "${H}/tools/unity-cli/bin/unity" unity --internal-auth-broker-serve
    add_proc 4242 Unity.Licensing "${H}/tools/unity/6000.3.10f1/Editor/Data/Resources/Licensing/Client/Unity.Licensing.Client" x
    add_proc 4343 bash /usr/bin/bash bash
    run
    check_rc 0
    summary_has "Unity ライセンス: 有効"
    check_state license valid
    check_state exit_code 0
    check_state check.github OK
    check_state check.unity_run OK
    check_state machine_id "${MID}"
    check_state machine_id_change first
    check_state license_recovery not_needed
    [[ -f "${PROBE}/.cc-muse-license-probe" && -f "${PROBE}/ProjectSettings/ProjectVersion.txt" && -f "${PROBE}/Packages/manifest.json" && -d "${PROBE}/Assets" ]] \
        && ok "probe project created" || ng "probe project missing"
    expected="$(printf '%s\n' --reuid 0 --regid 65534 --clear-groups /home/hatch/bin/unity -batchmode -nographics -quit -projectPath "${PROBE}" -logFile "$(run_dir)unity_license_probe.log")"
    [[ "$(cat "${ROOT}/unity.args")" == "${expected}" ]] && ok "unity-run arguments" || ng "unity-run arguments: $(tr '\n' ' ' <"${ROOT}/unity.args")"
    grep -q "ls-remote\|git-upload-pack" "${ROOT}/ssh.args" && ok "ssh used for ls-remote" || ng "ssh not used"
    grep -qx -- "-F" "${ROOT}/ssh.args" && grep -qx "BatchMode=yes" "${ROOT}/ssh.args" && grep -qx "StrictHostKeyChecking=yes" "${ROOT}/ssh.args" \
        && ok "ssh -F / BatchMode / StrictHostKeyChecking" || ng "ssh options: $(tr '\n' ' ' <"${ROOT}/ssh.args")"
    kill -0 "${BROKER}" 2>/dev/null && ok "pre-existing broker still running" || ng "broker was killed"
    out_has "認証ブローカー"
    [[ "$(grep -vc '^#' "${STATE}/machine-id-history.tsv")" == 1 ]] && ok "history appended" || ng "history"
    [[ "$(git -C "${REPO}" config --get core.sshCommand)" == "ssh -F /home/hatch/.ssh/config" ]] && ok "git config untouched" || ng "git config changed"
    end_case

    # 2 回目: 既存のプロジェクトを再利用し、machine-id は unchanged
    : >"${ROOT}/unity.args.prev"
    run
    check_rc 0
    out_has "既存のライセンス確認用プロジェクトを使用します"
    check_state machine_id_change unchanged
    [[ "$(grep -vc '^#' "${STATE}/machine-id-history.tsv")" == 2 ]] && ok "history appended (2 rows)" || ng "history rows"
    end_case
fi

if want unity198; then
    begin unity198
    export FAKE_UNITY_MODE=198
    # 復旧を行わない従来の動作（--license-mode none）。既定の動作（復旧）は test_restore_integration.sh で確認する
    run --license-mode none
    check_rc 74
    check_state license invalid
    check_state license_recovery not_attempted
    out_has "--license-mode none のため、復旧は行いません"
    [[ ! -e "${STATE}/license-restore" ]] && ok "restore_unity_license.sh not invoked" || ng "license-restore state created"
    out_has "正規の手順で再認証"
    summary_has "Unity ライセンス: 無効"
    end_case
fi

if want unity_exit1; then
    begin unity_exit1
    export FAKE_UNITY_MODE=exit1
    run
    check_rc 75
    check_state license undeterminable
    check_state unity_exit_code 1
    end_case
fi

if want license_log; then
    begin license_log
    export FAKE_UNITY_MODE=licerr
    run --license-mode none
    check_rc 74
    check_state license invalid
    out_has "ライセンスエラーを検知"
    end_case
    begin license_log_exit0
    export FAKE_UNITY_MODE=licerr0
    run --check-only
    check_rc 74
    check_state license invalid
    end_case
fi

if want nolog; then
    begin nolog
    export FAKE_UNITY_MODE=nolog
    run
    check_rc 75
    out_has "ログが作成されませんでした"
    end_case
fi

if want probe_timeout; then
    begin probe_timeout
    BROKER="$(start_bg)"
    add_proc "${BROKER}" unity "${H}/tools/unity-cli/bin/unity" unity --internal-auth-broker-serve
    export FAKE_UNITY_MODE=timeout CC_MUSE_RESTORE_TEST_PROBE_TIMEOUT=3
    run
    check_rc 75
    check_state license undeterminable
    check_state unity_exit_code timeout
    kill -0 "${BROKER}" 2>/dev/null && ok "pre-existing broker still running" || ng "broker was killed"
    end_case

    begin probe_timeout_ignore_term
    export FAKE_UNITY_MODE=timeout_ignore_term CC_MUSE_RESTORE_TEST_PROBE_TIMEOUT=2 CC_MUSE_RESTORE_TEST_KILL_GRACE=2
    run
    check_rc 75
    out_has "SIGKILL を送ります"
    end_case

    begin probe_leftover_child
    export FAKE_UNITY_MODE=leftover
    run
    check_rc 0
    out_has "コマンドの終了後もプロセスが残っています"
    end_case
fi

# 起動したプロセスのうち、まだ動いているものがあることを確認してから片付ける（シグナルを送らなかったことの確認）
expect_unity_alive_then_cleanup() {
    local p alive=0
    for p in $(cat "${ROOT}/unity.pids" 2>/dev/null); do
        if ps -o stat= -p "${p}" 2>/dev/null | grep -qv '^Z'; then alive=$((alive + 1)); fi
    done
    (( alive > 0 )) && ok "probe processes were not signalled (${alive} alive)" || ng "probe processes were signalled"
    for p in $(cat "${ROOT}/unity.pids" 2>/dev/null); do kill -KILL "${p}" 2>/dev/null; done
    : >"${ROOT}/unity.pids"
}

# 指定したファイルに記録したプロセスが動いていることを確認してから片付ける
expect_alive_then_cleanup() {
    local file="$1" p alive=0
    for p in $(cat "${file}" 2>/dev/null); do
        if ps -o stat= -p "${p}" 2>/dev/null | grep -qv '^Z'; then alive=$((alive + 1)); fi
    done
    (( alive > 0 )) && ok "processes were not signalled (${alive} alive)" || ng "processes were signalled"
    for p in $(cat "${file}" 2>/dev/null); do kill -KILL "${p}" 2>/dev/null; done
    : >"${file}"
}

# Blender・Unity CLI のスタブを、終了後もプロセスを残すものにする（残ったプロセスの停止を確認する）
leave_child_stub() {
    # $1: スタブのパス $2: 出力する行
    printf '#!/bin/bash\necho "%s"\nsleep 300 </dev/null >/dev/null 2>&1 &\necho "$!" >>"${CC_MUSE_RESTORE_TEST_ROOT}/unity.pids"\nexit 0\n' "$2" >"$1"
    chmod +x "$1"
}

if want stop; then
    begin stop_term_vanishes
    export FAKE_UNITY_MODE=timeout CC_MUSE_RESTORE_TEST_PROBE_TIMEOUT=2
    run
    check_rc 75
    out_has "SIGTERM を送りました"
    out_has "起動したプロセスは終了しました"
    out_lacks "SIGKILL を送ります"
    check_state process_stop_failures 0
    check_state unity_exit_code timeout
    end_case

    begin stop_vanishes_before_signal
    export FAKE_UNITY_MODE=timeout CC_MUSE_RESTORE_TEST_PROBE_TIMEOUT=2 CC_MUSE_RESTORE_TEST_PAUSE_BEFORE_SIGNAL=1
    run_bg
    if wait_file "${ROOT}/pause.before_signal"; then
        for p in $(cat "${ROOT}/unity.pids"); do kill -KILL "${p}" 2>/dev/null; done
        sleep 0.3
        rm -f "${ROOT}/pause.before_signal"
    else
        ng "pause not reached"
    fi
    wait "${BG}"; RC=$?
    check_rc 75
    out_has "シグナルを送る前に終了しました"
    out_lacks "SIGTERM を送りました"
    check_state process_stop_failures 0
    end_case

    begin stop_pid_reuse
    export FAKE_UNITY_MODE=timeout CC_MUSE_RESTORE_TEST_CORRUPT_START=1
    run
    check_rc 75
    out_has "PID が再利用された可能性"
    out_has "シグナルは送っていません"
    check_state license undeterminable
    check_state process_stop_failures 1
    summary_has "停止・確認できなかったプロセス"
    expect_unity_alive_then_cleanup
    end_case

    begin stop_pgid_unverified
    export FAKE_UNITY_MODE=timeout CC_MUSE_RESTORE_TEST_NO_SETSID=1 CC_MUSE_RESTORE_TEST_PROBE_TIMEOUT=7
    run
    check_rc 75
    out_has "独立したプロセスグループになっていることを確認できません"
    out_has "シグナルは送っていません"
    check_state license undeterminable
    check_state process_stop_failures 1
    expect_unity_alive_then_cleanup
    end_case

    begin stop_needs_sigkill
    export FAKE_UNITY_MODE=timeout_ignore_term CC_MUSE_RESTORE_TEST_PROBE_TIMEOUT=2 CC_MUSE_RESTORE_TEST_KILL_GRACE=2
    run
    check_rc 75
    out_has "SIGKILL を送ります"
    out_has "SIGKILL を送りました"
    out_has "起動したプロセスは終了しました"
    check_state process_stop_failures 0
    check_state license undeterminable
    end_case

    begin stop_remains_after_sigkill
    export FAKE_UNITY_MODE=timeout_ignore_term CC_MUSE_RESTORE_TEST_PROBE_TIMEOUT=2 CC_MUSE_RESTORE_TEST_KILL_GRACE=1 CC_MUSE_RESTORE_TEST_SUPPRESS_KILL=1
    run
    check_rc 75
    out_has "SIGKILL の後も終了していません"
    check_state license undeterminable
    check_state process_stop_failures 1
    summary_has "停止できなかった、または停止の対象を確認できなかったため判定不能"
    expect_unity_alive_then_cleanup
    end_case

    begin stop_no_pidfd_probe
    export FAKE_UNITY_MODE=timeout CC_MUSE_RESTORE_TEST_PROBE_TIMEOUT=2 CC_MUSE_RESTORE_TEST_NO_PIDFD=1
    run
    check_rc 75
    out_has "pidfd API"
    out_lacks "を送りました"
    check_state license undeterminable
    check_state process_stop_failures 1
    expect_unity_alive_then_cleanup
    end_case

    begin stop_pidfd_open_error_probe
    export FAKE_UNITY_MODE=timeout CC_MUSE_RESTORE_TEST_PROBE_TIMEOUT=2 CC_MUSE_RESTORE_TEST_PIDFD_OPEN_ERROR=1
    run
    check_rc 75
    out_has "pidfd_open に失敗しました（PermissionError）"
    out_lacks "を送りました"
    check_state license undeterminable
    check_state process_stop_failures 1
    expect_unity_alive_then_cleanup
    end_case

    begin stop_no_pidfd_blender
    leave_child_stub "${H}/tools/blender/blender-4.5.17-linux-x64/blender" "Blender 4.5.17 LTS"
    export CC_MUSE_RESTORE_TEST_NO_PIDFD=1
    run
    check_rc 71
    check_state check.owned_process_blender___version NG
    check_state process_stop_failures 1
    unity_invoked && ng "unity invoked" || ok "unity not invoked"
    expect_alive_then_cleanup "${ROOT}/unity.pids"
    end_case

    begin stop_no_pidfd_unity_cli
    leave_child_stub "${H}/tools/unity-cli/bin/unity" "1.3.0"
    export CC_MUSE_RESTORE_TEST_NO_PIDFD=1
    run
    check_rc 71
    check_state check.owned_process_unity_cli___version NG
    unity_invoked && ng "unity invoked" || ok "unity not invoked"
    expect_alive_then_cleanup "${ROOT}/unity.pids"
    end_case

    begin stop_no_pidfd_github
    export FAKE_SSH_MODE=hang CC_MUSE_RESTORE_TEST_GIT_TIMEOUT=2 CC_MUSE_RESTORE_TEST_NO_PIDFD=1
    run
    check_rc 71
    check_state check.owned_process_git_ls_remote NG
    unity_invoked && ng "unity invoked" || ok "unity not invoked"
    expect_alive_then_cleanup "${ROOT}/ssh.pids"
    end_case

    begin stop_failure_overrides_exit_code
    # Unity が 0 で終了しても、残ったプロセスを停止できなければ「有効」とはしない
    export FAKE_UNITY_MODE=leftover CC_MUSE_RESTORE_TEST_SUPPRESS_KILL=1 CC_MUSE_RESTORE_TEST_KILL_GRACE=1
    # leftover の子は SIGTERM で終了するため、SIGTERM を無視する子にする
    cat >"${CASE_DIR}/setpriv" <<'EOF'
#!/bin/bash
root="${CC_MUSE_RESTORE_TEST_ROOT}"
echo "$$" >>"${root}/unity.pids"
for (( i = 1; i <= $#; i++ )); do [[ "${!i}" == -logFile ]] && { j=$((i + 1)); echo "Fake Unity ok" >"${!j}"; }; done
(trap '' TERM; exec sleep 300) & echo "$!" >>"${root}/unity.pids"
exit 0
EOF
    chmod +x "${CASE_DIR}/setpriv"
    env CC_MUSE_RESTORE_TEST_ROOT="${ROOT}" PATH="${CASE_DIR}:${STUB}:${PATH}" timeout 180 "${TARGET}" \
        >"${CASE_DIR}/stdout.txt" 2>"${CASE_DIR}/stderr.txt"; RC=$?
    check_rc 75
    check_state unity_exit_code 0
    check_state license undeterminable
    expect_unity_alive_then_cleanup
    end_case
fi

# ----------------------------------------------------------------------------
# owned_group.py の単体テスト（実際のプロセスで、真正性を確認できない場合にシグナルを送らないこと）
# ----------------------------------------------------------------------------
HELPER="$(cd "${SCRIPT_DIR}/.." && pwd)/lib/owned_group.py"
stat_start() { awk '{ sub(/.*\) /, ""); split($0, f, " "); print f[20] }' "/proc/$1/stat"; }
helper() { python3 -I "${HELPER}" stop "$@" --grace 2 --kill-wait 2 >"${CASE_DIR}/helper.txt" 2>&1; HRC=$?; }
helper_has() { grep -qF -- "$1" "${CASE_DIR}/helper.txt" && ok "helper: $1" || ng "helper lacks: $1 ($(cat "${CASE_DIR}/helper.txt"))"; }
alive() { ps -o stat= -p "$1" 2>/dev/null | grep -qv '^Z'; }
helper_lacks() { grep -qF -- "$1" "${CASE_DIR}/helper.txt" && ng "helper has: $1 ($(cat "${CASE_DIR}/helper.txt"))" || ok "helper lacks: $1"; }
helper_bg() { python3 -I "${HELPER}" stop "$@" --grace 2 --kill-wait 2 >"${CASE_DIR}/helper.txt" 2>&1 & HBG=$!; }

# 停止の対象にするグループ: リーダー（sleep）と、SIGUSR1 で setsid するメンバー（python3）
make_group() {
    rm -f "${CASE_DIR}/member.pid" "${CASE_DIR}/leader.pid"
    # サブシェルから起動し、テスト本体の子にしない（終了時のジョブ通知を出さない）
    ( setsid bash -c 'python3 -I -c "
import os, signal, time
signal.signal(signal.SIGUSR1, lambda *a: os.setsid())
for _ in range(600): time.sleep(0.5)
" </dev/null >/dev/null 2>&1 & echo $! >"$1"; exec sleep 300' _ "${CASE_DIR}/member.pid" </dev/null >/dev/null 2>&1 &
      echo "$!" >"${CASE_DIR}/leader.pid" )
    LEADER="$(cat "${CASE_DIR}/leader.pid")"
    echo "${LEADER}" >>"${WORK}/bg.pids"
    wait_file "${CASE_DIR}/member.pid"
    sleep 0.3
    MEMBER="$(cat "${CASE_DIR}/member.pid")"
    echo "${MEMBER}" >>"${WORK}/bg.pids"
    LSTART="$(stat_start "${LEADER}")"
}
group_alive() {
    alive "${LEADER}" && alive "${MEMBER}" && ok "leader and member not signalled" || ng "group was signalled"
}
cleanup_group() {
    kill -KILL "${LEADER}" "${MEMBER}" 2>/dev/null
}

if want helper; then
    begin helper_unexpected_member
    # リーダーが終了し、子だけがグループに残った状態を作る
    setsid bash -c 'sleep 300 </dev/null >/dev/null 2>&1 & echo $! >"$1"; exit 0' _ "${CASE_DIR}/child.pid" &
    LEADER=$!
    wait "${LEADER}"
    CHILD="$(cat "${CASE_DIR}/child.pid")"; BG_PIDS+=("${CHILD}")
    CSTART="$(stat_start "${CHILD}")"
    # 記録した starttime より前から存在するメンバー → 想定外のプロセスとして拒否
    helper --leader "${LEADER}" --start $((CSTART + 1000)) --pgid "${LEADER}"
    [[ "${HRC}" == 3 ]] && ok "refused (exit 3)" || ng "helper exit ${HRC}"
    helper_has "起動したものと確認できないプロセス"
    alive "${CHILD}" && ok "unexpected member not signalled" || ng "unexpected member was signalled"
    # 対照: 正しい starttime なら停止できる
    helper --leader "${LEADER}" --start "${CSTART}" --pgid "${LEADER}"
    [[ "${HRC}" == 0 ]] && ok "stopped with correct identity" || ng "helper exit ${HRC}"
    sleep 0.2; alive "${CHILD}" && ng "member still alive" || ok "member stopped"
    end_case

    begin helper_pid_reuse
    # 無関係のプロセス（別のセッションのリーダー）を、記録と異なる starttime で指定する
    OTHER="$(start_bg)"
    sleep 0.2
    OSTART="$(stat_start "${OTHER}")"
    helper --leader "${OTHER}" --start $((OSTART - 1)) --pgid "${OTHER}"
    [[ "${HRC}" == 3 ]] && ok "refused (exit 3)" || ng "helper exit ${HRC}"
    helper_has "PID が再利用された可能性"
    alive "${OTHER}" && ok "reused PID not signalled" || ng "reused PID was signalled"
    end_case

    begin helper_pgid_mismatch
    OTHER="$(start_bg)"
    sleep 0.2
    OSTART="$(stat_start "${OTHER}")"
    helper --leader "${OTHER}" --start "${OSTART}" --pgid 1
    [[ "${HRC}" == 3 ]] && ok "pgid != leader refused" || ng "helper exit ${HRC}"
    helper --leader "$$" --start "$(stat_start $$)" --pgid "$$"
    [[ "${HRC}" == 3 ]] && ok "caller group refused" || ng "helper exit ${HRC}"
    alive "${OTHER}" && ok "process not signalled" || ng "process was signalled"
    alive $$ && ok "test harness alive" || ng "harness"
    end_case

    # pidfd を使わない経路: フォールバックせず、シグナルを送らずに停止の失敗（終了コード 5）とする
    begin helper_no_pidfd
    make_group
    helper --leader "${LEADER}" --start "${LSTART}" --pgid "${LEADER}" --test-no-pidfd
    [[ "${HRC}" == 5 ]] && ok "no pidfd: failure (exit 5)" || ng "helper exit ${HRC}"
    helper_has "pidfd API（os.pidfd_open・signal.pidfd_send_signal）を使えません"
    helper_lacks "を送りました"
    group_alive
    cleanup_group
    end_case

    begin helper_pidfd_open_error
    make_group
    helper --leader "${LEADER}" --start "${LSTART}" --pgid "${LEADER}" --test-pidfd-open-error
    [[ "${HRC}" == 5 ]] && ok "pidfd_open error: failure (exit 5)" || ng "helper exit ${HRC}"
    helper_has "pidfd_open に失敗しました（PermissionError）"
    helper_lacks "を送りました"
    group_alive
    cleanup_group
    end_case

    begin helper_target_exited
    make_group
    helper_bg --leader "${LEADER}" --start "${LSTART}" --pgid "${LEADER}" --test-pause-before-signal "${CASE_DIR}/pause"
    if wait_file "${CASE_DIR}/pause"; then
        kill -KILL "${MEMBER}" "${LEADER}" 2>/dev/null
        sleep 0.3
        rm -f "${CASE_DIR}/pause"
    else
        ng "pause not reached"
    fi
    wait "${HBG}"; HRC=$?
    [[ "${HRC}" == 0 ]] && ok "already exited: exit 0" || ng "helper exit ${HRC}"
    helper_has "シグナルを送る前に終了しました"
    helper_lacks "を送りました"
    cleanup_group
    end_case

    begin helper_identity_changed
    make_group
    helper_bg --leader "${LEADER}" --start "${LSTART}" --pgid "${LEADER}" --test-pause-before-signal "${CASE_DIR}/pause"
    if wait_file "${CASE_DIR}/pause"; then
        kill -USR1 "${MEMBER}"          # メンバーが setsid して、PGID・セッション ID が変わる
        sleep 0.5
        rm -f "${CASE_DIR}/pause"
    else
        ng "pause not reached"
    fi
    wait "${HBG}"; HRC=$?
    [[ "${HRC}" == 5 ]] && ok "identity changed: failure (exit 5)" || ng "helper exit ${HRC}"
    helper_has "PGID・セッション ID が記録と一致しなくなりました"
    helper_lacks "を送りました: PID ${MEMBER}"
    alive "${MEMBER}" && ok "changed process not signalled" || ng "changed process was signalled"
    cleanup_group
    end_case

    begin helper_unreadable_identity
    make_group
    helper --leader "${LEADER}" --start "${LSTART}" --pgid "${LEADER}" --test-unreadable-pid "${MEMBER}"
    [[ "${HRC}" == 5 ]] && ok "unreadable member: failure (exit 5)" || ng "helper exit ${HRC}"
    helper_has "PID ${MEMBER} の識別情報を読み取れない"
    helper_lacks "を送りました: PID ${MEMBER}"
    alive "${MEMBER}" && ok "unreadable member not signalled" || ng "unreadable member was signalled"
    cleanup_group
    make_group
    helper --leader "${LEADER}" --start "${LSTART}" --pgid "${LEADER}" --test-unreadable-pid "${LEADER}"
    [[ "${HRC}" == 3 ]] && ok "unreadable leader: refused (exit 3)" || ng "helper exit ${HRC}"
    helper_lacks "を送りました"
    group_alive
    cleanup_group
    end_case

    begin helper_bad_args
    python3 -I "${HELPER}" stop --leader x >/dev/null 2>&1; HRC=$?
    [[ "${HRC}" == 2 ]] && ok "usage error exit 2" || ng "helper exit ${HRC}"
    end_case
fi

if want unity_run_secret; then
    begin unity_run_secret
    SECRET="SECRET-TOKEN-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
    printf '#!/bin/bash\nexport UNITY_AUTH_TOKEN=%s\nexec setpriv --reuid 0 --regid 65534 --clear-groups /home/hatch/bin/unity "$@"\n' "${SECRET}" >"${H}/bin/unity-run"
    chmod +x "${H}/bin/unity-run"
    cp "${H}/bin/unity-run" "${CASE_DIR}/unity-run.before"
    run
    check_rc 71
    check_state check.unity_run NG
    out_has "手動で確認してください"
    if grep -rqF -- "${SECRET}" "${CASE_DIR}/stdout.txt" "${CASE_DIR}/stderr.txt" "$(run_dir)" "${STATE}" 2>/dev/null; then
        ng "unity-run content leaked"
    else
        ok "unity-run content not in output/logs/state"
    fi
    cmp -s "${H}/bin/unity-run" "${CASE_DIR}/unity-run.before" && ok "unity-run not modified" || ng "unity-run modified"
    unity_invoked && ng "unity invoked" || ok "unity not invoked"
    end_case
fi

if want github; then
    begin github_fail
    export FAKE_SSH_MODE=fail
    run
    check_rc 0
    check_state check.github WARN
    out_has "Permission denied"
    summary_has "GitHub への接続確認に失敗しました"
    end_case

    begin github_hang
    export FAKE_SSH_MODE=hang CC_MUSE_RESTORE_TEST_GIT_TIMEOUT=2
    run
    check_rc 0
    check_state check.github WARN
    out_has "タイムアウト"
    end_case

    begin github_behind
    git -C "${REPO}" -c user.email=t@example.invalid commit -q --allow-empty -m local-only
    run
    check_rc 0
    check_state check.github WARN
    out_has "一致しません"
    end_case

    begin github_missing_sshcommand_and_known_hosts
    git -C "${REPO}" config --unset core.sshCommand
    : >"${H}/.ssh/known_hosts"
    chmod 644 "${H}/.ssh/id_ed25519"
    run
    check_rc 0
    check_state check.git_ssh_command WARN
    check_state check.ssh_known_hosts WARN
    check_state check.ssh_key WARN
    [[ -z "$(git -C "${REPO}" config --get core.sshCommand)" ]] && ok "core.sshCommand not written back" || ng "core.sshCommand written"
    [[ ! -s "${H}/.ssh/known_hosts" ]] && ok "known_hosts not modified" || ng "known_hosts modified"
    end_case
fi

if want dirty; then
    begin dirty_tree
    echo change >"${REPO}/untracked.txt"
    idx_before="$(stat -c %Y "${REPO}/.git/index" 2>/dev/null || echo none)"
    run
    check_rc 0
    check_state check.git_repository WARN
    out_has "未コミットの変更"
    [[ "$(stat -c %Y "${REPO}/.git/index" 2>/dev/null || echo none)" == "${idx_before}" ]] && ok "git index not rewritten" || ng "git index rewritten"
    end_case

    begin not_main
    git -C "${REPO}" checkout -q -b feature
    run
    check_rc 0
    check_state check.git_repository WARN
    end_case
fi

if want process; then
    begin process_unity_editor
    EDITOR_PID="$(start_bg)"
    add_proc "${EDITOR_PID}" Unity "${H}/tools/unity/6000.3.10f1/Editor/Unity" Unity -batchmode
    run
    check_rc 73
    unity_invoked && ng "unity invoked" || ok "unity not invoked"
    kill -0 "${EDITOR_PID}" 2>/dev/null && ok "running Editor not killed" || ng "Editor was killed"
    check_state license not_run
    end_case

    begin process_blender
    BL="$(start_bg)"
    add_proc "${BL}" blender "${H}/tools/blender/blender-4.5.17-linux-x64/blender" blender -b
    run
    check_rc 73
    kill -0 "${BL}" 2>/dev/null && ok "running Blender not killed" || ng "Blender was killed"
    end_case

    begin process_broker_unreadable_exe
    add_proc 5151 unity "" unity --internal-auth-broker-serve
    run
    check_rc 73
    out_has "VM 交換・再起動の前から残った認証ブローカーの可能性"
    end_case

    begin process_cli_login
    add_proc 5252 unity "${H}/tools/unity-cli/bin/unity" unity auth login
    run
    check_rc 73
    end_case

    begin process_unreadable_comm
    # root では権限で読み取り不可にできないため、comm をディレクトリにして読み取りを失敗させる
    mkdir -p "${ROOT}/proc/5353/comm"
    run
    check_rc 73
    end_case

    begin process_appears_before_probe
    export CC_MUSE_RESTORE_TEST_PAUSE_AT=after_process_check
    run_bg
    if wait_file "${ROOT}/pause.after_process_check"; then
        EDITOR_PID="$(start_bg)"
        add_proc "${EDITOR_PID}" Unity "${H}/tools/unity/6000.3.10f1/Editor/Unity" Unity -batchmode
        rm -f "${ROOT}/pause.after_process_check"
    else
        ng "pause not reached"
    fi
    wait "${BG}"; RC=$?
    check_rc 73
    check_state check.processes OK
    check_state check.processes_before_probe NG
    unity_invoked && ng "unity invoked" || ok "unity not invoked"
    kill -0 "${EDITOR_PID}" 2>/dev/null && ok "running Editor not killed" || ng "Editor was killed"
    end_case
fi

if want lock; then
    begin lock_contention
    mkdir -p "${STATE}"
    (exec 7>>"${STATE}/.restore.lock"; flock 7; exec sleep 30) &
    LOCKER=$!
    sleep 0.5
    run
    check_rc 70
    out_has "別の restore_environment.sh"
    [[ ! -e "${STATE}/environment-status.tsv" ]] && ok "state not written without lock" || ng "state written"
    unity_invoked && ng "unity invoked" || ok "unity not invoked"
    kill "${LOCKER}" 2>/dev/null; wait "${LOCKER}" 2>/dev/null
    end_case

    begin pipeline_running
    mkdir -p "${H}/workspace/logs/cc-muse/pipeline"
    (exec 7>>"${H}/workspace/logs/cc-muse/pipeline/.run_pipeline.lock"; flock 7; exec sleep 30) &
    LOCKER=$!
    sleep 0.5
    run
    check_rc 70
    out_has "run_pipeline.sh が実行中"
    unity_invoked && ng "unity invoked" || ok "unity not invoked"
    kill "${LOCKER}" 2>/dev/null; wait "${LOCKER}" 2>/dev/null
    end_case
fi

if want probe_dir; then
    begin probe_dir_without_marker
    mkdir -p "${PROBE}/Assets"
    echo "user data" >"${PROBE}/Assets/keep.txt"
    before="$(find "${PROBE}" -exec stat -c '%n %s %Y' {} \; | sort)"
    run
    check_rc 71
    out_has "目印"
    [[ "$(find "${PROBE}" -exec stat -c '%n %s %Y' {} \; | sort)" == "${before}" ]] && ok "existing dir unchanged" || ng "existing dir changed"
    unity_invoked && ng "unity invoked" || ok "unity not invoked"
    end_case

    begin probe_dir_symlink
    mkdir -p "${CASE_DIR}/elsewhere"
    echo keep >"${CASE_DIR}/elsewhere/file"
    mkdir -p "$(dirname "${PROBE}")"
    ln -s "${CASE_DIR}/elsewhere" "${PROBE}"
    run
    check_rc 71
    [[ "$(ls "${CASE_DIR}/elsewhere")" == file ]] && ok "symlink target unchanged" || ng "symlink target changed"
    unity_invoked && ng "unity invoked" || ok "unity not invoked"
    end_case

    begin probe_dir_wrong_version
    run
    sed -i 's/6000.3.10f1/2022.3.0f1/' "${PROBE}/ProjectSettings/ProjectVersion.txt"
    rm -f "${ROOT}/unity.args"
    run
    check_rc 71
    unity_invoked && ng "unity invoked" || ok "unity not invoked"
    end_case
fi

if want options; then
    begin check_only
    run --check-only
    check_rc 0
    check_state check_only 1
    out_has "--check-only"
    end_case

    begin skip_network
    run --skip-network
    check_rc 0
    check_state check.github SKIP
    [[ ! -e "${ROOT}/ssh.args" ]] && ok "no ssh connection" || ng "ssh connected"
    end_case

    begin skip_unity
    run --skip-unity --check-only
    check_rc 0
    check_state license unchecked
    unity_invoked && ng "unity invoked" || ok "unity not invoked"
    [[ ! -e "${PROBE}" ]] && ok "probe project not created" || ng "probe project created"
    end_case

    begin bad_args
    run --license-mode bogus
    check_rc 2
    run --license-mode
    check_rc 2
    run --license-mode=split=x
    check_rc 2
    run --nope
    check_rc 2
    [[ ! -e "${STATE}/environment-status.tsv" ]] && ok "no state written for bad args" || ng "state written for bad args"
    end_case

    begin license_mode_valid
    run --license-mode auto
    check_rc 0
    check_state license_mode auto:split
    check_state license_recovery not_needed
    run --license-mode=interactive --skip-network
    check_rc 0
    check_state license_mode interactive:interactive
    end_case

    begin help
    run --help
    check_rc 0
    out_has "--license-mode"
    out_has "--user-ready"
    out_has "--retry-activate"
    out_has "130/143"
    end_case
fi

if want signal; then
    for sig in INT TERM; do
        begin "signal_${sig}_during_probe"
        BROKER="$(start_bg)"
        add_proc "${BROKER}" unity "${H}/tools/unity-cli/bin/unity" unity --internal-auth-broker-serve
        export FAKE_UNITY_MODE=timeout
        run_bg
        if wait_file "${ROOT}/unity.started"; then
            grep -q restore_environment "/proc/${BG}/cmdline" 2>/dev/null && ok "signal target is the script" || ng "signal target"
            kill -s "${sig}" "${BG}"
        else
            ng "probe did not start"; kill -TERM "${BG}"
        fi
        wait "${BG}"; RC=$?
        [[ "${sig}" == INT ]] && check_rc 130 || check_rc 143
        check_state license interrupted
        summary_has "処理は完了していません"
        kill -0 "${BROKER}" 2>/dev/null && ok "pre-existing broker still running" || ng "broker was killed"
        end_case

        begin "signal_${sig}_during_probe_creation"
        export CC_MUSE_RESTORE_TEST_PAUSE_AT=probe_staged
        run_bg
        if wait_file "${ROOT}/pause.probe_staged"; then
            kill -s "${sig}" "${BG}"
        else
            ng "pause not reached"; kill -TERM "${BG}"
        fi
        wait "${BG}"; RC=$?
        [[ "${sig}" == INT ]] && check_rc 130 || check_rc 143
        [[ ! -e "${PROBE}" ]] && ok "probe project not left half-created" || ng "probe project exists"
        unity_invoked && ng "unity invoked" || ok "unity not invoked"
        end_case
    done
fi

if want abnormal; then
    begin abnormal_exit_during_creation
    export CC_MUSE_RESTORE_TEST_FAIL_AT=probe_staged
    run
    check_rc 70
    out_has "想定外の終了"
    [[ ! -e "${PROBE}" ]] && ok "probe project not created" || ng "probe project exists"
    summary_has "処理は完了していません"
    end_case
fi

if want env; then
    begin env_os_mismatch
    printf 'ID=debian\nVERSION_ID="12"\n' >"${ROOT}/etc/os-release"
    run
    check_rc 71
    unity_invoked && ng "unity invoked" || ok "unity not invoked"
    end_case

    begin env_unity_run_modified
    printf '#!/bin/bash\nexec /home/hatch/bin/unity "$@"\n' >"${H}/bin/unity-run"
    cp "${H}/bin/unity-run" "${CASE_DIR}/unity-run.before"
    run
    check_rc 71
    cmp -s "${H}/bin/unity-run" "${CASE_DIR}/unity-run.before" && ok "unity-run not modified" || ng "unity-run modified"
    end_case

    begin env_blender_version
    printf '#!/bin/bash\necho "Blender 4.2.0"\n' >"${H}/tools/blender/blender-4.5.17-linux-x64/blender"
    run
    check_rc 71
    end_case

    begin env_webgl_missing
    rm -rf "${H}/tools/unity/6000.3.10f1/Editor/Data/PlaybackEngines/WebGLSupport"
    run
    check_rc 71
    end_case

    begin env_boot_id_missing
    rm -f "${ROOT}/proc/sys/kernel/random/boot_id"
    run
    check_rc 71
    end_case

    begin env_warn_only
    printf 'MemAvailable:     400000 kB\n' >"${ROOT}/proc/meminfo"
    add_proc 6161 apt-get /usr/bin/apt-get apt-get update
    rm -rf "${H}/tools/unity-cli"
    run
    check_rc 0
    check_state check.memory WARN
    check_state check.apt_state WARN
    check_state check.unity_cli WARN
    end_case

    begin env_machine_id_unreadable
    rm -f "${ROOT}/etc/machine-id"
    run
    check_rc 0
    check_state check.machine_id WARN
    end_case
fi

if want machine_id; then
    begin machine_id_changed_but_valid
    run
    echo "fedcba9876543210fedcba9876543210" >"${ROOT}/etc/machine-id"
    MID_OLD="${MID}"; MID="fedcba9876543210fedcba9876543210"
    run
    check_rc 0
    check_state machine_id_change changed
    check_state license valid
    summary_has "machine-id が前回の記録から変化しています"
    MID="${MID_OLD}"
    end_case

    begin machine_id_changed_and_198
    run
    echo "fedcba9876543210fedcba9876543210" >"${ROOT}/etc/machine-id"
    export FAKE_UNITY_MODE=198
    run --license-mode none
    check_rc 74
    out_has "machine-id が前回の記録から変化しています"
    end_case
fi

if want test_root; then
    begin test_root_without_marker
    rm -f "${ROOT}/.cc-muse-restore-test-root"
    run
    check_rc 70
    unity_invoked && ng "unity invoked" || ok "unity not invoked"
    : >"${ROOT}/.cc-muse-restore-test-root"
    end_case
fi

echo
echo "PASS: ${PASS}  FAIL: ${FAIL}"
if (( FAIL > 0 )); then
    echo "失敗したケース: ${FAILED_CASES[*]}"
    exit 1
fi
exit 0
