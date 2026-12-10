#!/usr/bin/env bash
# ok・ng は常に 0 を返すため A && ok || ng の形を使う
# shellcheck disable=SC2015,SC2009
# restore_unity_license.sh（prepare・status・cleanup）と scripts/lib/license_supervisor.py のコンテナ用テスト。
# Claude Code の作業コンテナ専用（Muse では実行しない）。
#
# 前提: root で実行し、dbus-daemon・dbus-send・gnome-keyring-daemon・secret-tool・python3 が導入済みであること。
# 実際の dbus-daemon・gnome-keyring-daemon を、テスト用のルート（/tmp/ccrlt.*）の下の隔離ディレクトリで起動する。
# apt-get・dpkg-query はスタブ（実際の apt は実行しない）。プロセス一覧・ロック・boot_id は擬似の /proc を使う。
# 既存のキーリング・セッションバスは、このテストが作業ディレクトリ内に作る擬似のものを使う。
#
# 使い方: bash scripts/tests/test_restore_unity_license.sh [ケース名,ケース名,...]
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$(cd "${HERE}/.." && pwd)/restore_unity_license.sh"
LIB="$(cd "${HERE}/.." && pwd)/lib/license_supervisor.py"
FILTER="${1:-}"

if [[ -d /home/hatch/tools ]]; then
    echo "このテストは Claude Code の作業コンテナ専用です（/home/hatch/tools があるため中止）" >&2
    exit 2
fi
if [[ "$(id -u)" -ne 0 ]]; then
    echo "root で実行してください" >&2
    exit 2
fi
for t in dbus-daemon dbus-send gnome-keyring-daemon secret-tool python3 flock setsid setpriv; do
    command -v "${t}" >/dev/null || { echo "missing: ${t}" >&2; exit 2; }
done

WORK="$(mktemp -d /tmp/ccrlt.XXXXXX)"   # UNIX ソケットのパス長の上限に収めるため短いパスにする
PASSED=0; FAILED=0
FAILED_NAMES=()
CASE=""; CASE_FAILED=0; CASE_DIR=""; R=""; RUN_N=0; RC=0; OUT=""
EXTRA_ENV=()
CASE_PIDS=()
DECOYS=()

ok() { echo "  ok: $*"; }
ng() { echo "  NG: $*"; CASE_FAILED=1; }

# ----------------------------------------------------------------------------
# テスト用のルート
# ----------------------------------------------------------------------------
make_root() {
    R="${CASE_DIR}/r"
    mkdir -p "${R}"
    touch "${R}/.cc-muse-restore-test-root"
    mkdir -p "${R}/home/hatch/workspace" "${R}/proc/sys/kernel/random" "${R}/usr/bin" "${R}/tmp" \
        "${R}/var/lib/dpkg" "${R}/var/lib/apt/lists" "${R}/var/cache/apt/archives" "${R}/stub"
    cat /proc/sys/kernel/random/boot_id >"${R}/proc/sys/kernel/random/boot_id"
    : >"${R}/proc/locks"
    local f
    for f in var/lib/dpkg/lock-frontend var/lib/dpkg/lock var/lib/apt/lists/lock var/cache/apt/archives/lock; do
        : >"${R}/${f}"
    done
    for t in dbus-daemon dbus-send gnome-keyring-daemon secret-tool python3; do
        ln -s "$(command -v "${t}")" "${R}/usr/bin/${t}"
    done
    printf '%s\n' gnome-keyring libsecret-1-0 libsecret-tools >"${R}/stub/installed"
    cat >"${R}/usr/bin/dpkg-query" <<'EOF'
#!/bin/bash
R="$(cd "$(dirname "$0")/../.." && pwd)"
pkg="${!#}"
echo "$pkg" >>"$R/stub/dpkg-calls"
if grep -qx -- "$pkg" "$R/stub/installed" 2>/dev/null; then printf 'install ok installed'; exit 0; fi
printf 'unknown ok not-installed'; exit 1
EOF
    cat >"${R}/usr/bin/apt-get" <<'EOF'
#!/bin/bash
R="$(cd "$(dirname "$0")/../.." && pwd)"
echo "$*" >>"$R/stub/apt-calls"
action=ok
if [[ -s "$R/stub/apt-plan" ]]; then action="$(head -n 1 "$R/stub/apt-plan")"; sed -i '1d' "$R/stub/apt-plan"; fi
case "$action" in
    ok)
        if [[ " $* " == *" install "* ]]; then printf '%s\n' gnome-keyring libsecret-1-0 libsecret-tools >>"$R/stub/installed"; fi
        echo "stub: ok"; exit 0 ;;
    noinstall) echo "stub: ok but nothing installed"; exit 0 ;;
    lock) echo "E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 4242 (apt-get)" >&2; exit 100 ;;
    dpkg) echo "E: dpkg was interrupted, you must manually run 'dpkg --configure -a' to correct the problem." >&2; exit 100 ;;
    fail) echo "E: Unable to locate package something" >&2; exit 100 ;;
    hang) sleep 30 & sp=$!; trap 'echo term >>"$R/stub/apt-term"; kill $sp; exit 143' TERM; wait; exit 0 ;;
esac
EOF
    chmod +x "${R}/usr/bin/dpkg-query" "${R}/usr/bin/apt-get"
}

STATE_FILE_REL="home/hatch/workspace/state/cc-muse/license-restore/current.state"
state_file() { printf '%s' "${R}/${STATE_FILE_REL}"; }
state_val() { awk -F'\t' -v k="$1" '$1 == k { print $2; exit }' "$(state_file)" 2>/dev/null; }

begin() {
    CASE="$1"
    if [[ -n "${FILTER}" && ",${FILTER}," != *",${CASE},"* ]]; then
        return 1
    fi
    CASE_FAILED=0
    CASE_DIR="${WORK}/${CASE}"
    RUN_N=0
    EXTRA_ENV=(CC_MUSE_RESTORE_TEST_TERM_WAIT=2 CC_MUSE_RESTORE_TEST_APT_POLL=1 CC_MUSE_RESTORE_TEST_STOP_RESPONSE=5)
    CASE_PIDS=()
    mkdir -p "${CASE_DIR}"
    make_root
    echo "== ${CASE}"
    return 0
}

# テスト用のルートの下で起動したプロセス（コマンドラインにルートのパスを含むもの）と、テストが起動したプロセスを止める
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

run() {
    RUN_N=$((RUN_N + 1))
    OUT="${CASE_DIR}/out.${RUN_N}.${1:-noarg}"
    env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${SCRIPT}" "$@" >"${OUT}" 2>&1
    RC=$?
}

expect_rc() { [[ "${RC}" == "$1" ]] && ok "exit ${RC}" || { ng "exit expected $1, got ${RC}"; sed 's/^/      | /' "${OUT}" | tail -25; }; }
expect_out() { grep -qE -- "$1" "${OUT}" && ok "output: $1" || ng "output lacks: $1"; }
expect_phase() { local p; p="$(state_val phase)"; [[ "${p}" == "$1" ]] && ok "phase=${p}" || ng "phase expected $1, got ${p:-<none>}"; }

alive() { local s; s="$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)"; [[ -n "${s}" && "${s}" != Z ]]; }
expect_alive() { alive "$1" && ok "pid $1 alive ($2)" || ng "pid $1 not alive ($2)"; }
expect_dead() {
    local i
    for (( i = 0; i < 30; i++ )); do alive "$1" || break; sleep 0.1; done
    alive "$1" && ng "pid $1 still alive ($2)" || ok "pid $1 gone ($2)"
}

iso_dirs() { compgen -G "${R}/tmp/cc-muse-license.*" || true; }
expect_no_iso() { [[ -z "$(iso_dirs)" ]] && ok "no isolation directory" || ng "isolation directory remains: $(iso_dirs)"; }
expect_iso() { [[ -n "$(iso_dirs)" ]] && ok "isolation directory kept" || ng "isolation directory missing"; }

# 追跡記録から役割の PID を取り出す
tracked_pid() {
    local iso; iso="$(state_val iso_dir)"
    awk -F'\t' -v role="$1" '
        $1 ~ /^proc\.[0-9]+\.role$/ && $2 == role { split($1, a, "."); want = a[2] }
        { v[$1] = $2 }
        END { if (want != "") print v["proc." want ".pid"] }' "${iso}/supervisor/tracked" 2>/dev/null
}

# 生存している dbus-daemon・gnome-keyring-daemon（このケースのもの）
case_daemons() {
    local p cmd
    for p in /proc/[0-9]*; do
        p="${p#/proc/}"
        alive "${p}" || continue
        case "$(cat "/proc/${p}/comm" 2>/dev/null)" in
            dbus-daemon|gnome-keyring-d) ;;
            *) continue ;;
        esac
        cmd="$(tr '\0' ' ' <"/proc/${p}/cmdline" 2>/dev/null || true)"
        [[ "${cmd}" == *"${R}/tmp/"* ]] && echo "${p}"
    done
}
expect_no_daemons() {
    local i d
    for (( i = 0; i < 30; i++ )); do d="$(case_daemons)"; [[ -z "${d}" ]] && break; sleep 0.1; done
    [[ -z "${d}" ]] && ok "no session daemons left" || ng "session daemons left: ${d}"
}

wait_file() { local i; for (( i = 0; i < ${2:-100}; i++ )); do [[ -e "$1" ]] && return 0; sleep 0.1; done; return 1; }

# 擬似の apt・dpkg のロック保持（/proc/locks と /proc/PID/comm）
add_apt_holder() {
    local pid="$1" f="${R}/var/lib/dpkg/lock-frontend" dev major minor
    mkdir -p "${R}/proc/${pid}"
    echo apt-get >"${R}/proc/${pid}/comm"
    echo "${pid} (apt-get) S 1 ${pid} ${pid} 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 4242 0 0" >"${R}/proc/${pid}/stat"
    dev=$((16#$(stat -c '%D' "${f}")))
    major=$(( (dev >> 8) & 0xfff )); minor=$(( (dev & 0xff) | ((dev >> 12) & 0xfff00) ))
    printf '1: POSIX  ADVISORY  WRITE %s %02x:%02x:%s 0 EOF\n' "${pid}" "${major}" "${minor}" "$(stat -c '%i' "${f}")" >>"${R}/proc/locks"
}
release_apt_holder_after() {
    ( sleep "$2"; rm -rf "${R}/proc/$1"; : >"${R}/proc/locks"; [[ -n "${3:-}" ]] && printf '%s\n' gnome-keyring libsecret-1-0 libsecret-tools >>"${R}/stub/installed" ) &
    CASE_PIDS+=("$!")
}

lock_snapshot() { stat -c '%n %i %s %Y' "${R}"/var/lib/dpkg/lock* "${R}"/var/lib/apt/lists/lock "${R}"/var/cache/apt/archives/lock; }

prepare_ok() {
    run prepare
    if [[ "${RC}" != 0 ]]; then
        ng "prepare failed (${RC})"; sed 's/^/      | /' "${OUT}" | tail -30
        return 1
    fi
    return 0
}

# ============================================================================
# ケース
# ============================================================================
t_help_and_args() {
    begin help_and_args || return 0
    run --help; expect_rc 0; expect_out 'prepare'; expect_out 'cleanup'
    local s
    for s in login login-wait activate verify run; do
        run "${s}"; expect_rc 2; expect_out '未実装'
    done
    run bogus; expect_rc 2
    run prepare extra; expect_rc 2
    run; expect_rc 2
    [[ ! -e "$(state_file)" ]] && ok "no state written" || ng "state written"
    end_case
}

t_prepare_normal() {
    begin prepare_normal || return 0
    mkdir -p "${CASE_DIR}/home"
    EXTRA_ENV+=(HOME="${CASE_DIR}/home")
    prepare_ok || { end_case; return; }
    expect_phase prepared
    local c
    for c in I1 I2 I3 I4 I5 I6 I7 I8; do expect_out "check ${c} PASS"; done
    expect_out '必要なパッケージは導入済み.*apt を実行しません'
    [[ ! -e "${R}/stub/apt-calls" ]] && ok "apt-get not called" || ng "apt-get called"
    local iso sup dpid kpid
    iso="$(state_val iso_dir)"; sup="$(state_val supervisor_pid)"
    dpid="$(tracked_pid dbus-daemon)"; kpid="$(tracked_pid gnome-keyring-daemon)"
    [[ "$(stat -c '%a' "${iso}")" == 700 ]] && ok "iso mode 700" || ng "iso mode $(stat -c '%a' "${iso}")"
    [[ "$(stat -c '%a' "$(state_file)")" == 600 ]] && ok "state mode 600" || ng "state mode"
    [[ -S "${iso}/runtime/bus" && -S "${iso}/runtime/keyring/control" ]] && ok "sockets in isolation dir" || ng "sockets missing"
    compgen -G "${iso}/data/keyrings/*" >/dev/null && ok "keyring file in isolation dir" || ng "no keyring file in isolation dir"
    [[ ! -e "${CASE_DIR}/home/.local" ]] && ok "HOME untouched" || ng "HOME modified"
    expect_alive "${sup}" supervisor; expect_alive "${dpid}" dbus; expect_alive "${kpid}" keyring
    # 監視プロセスは呼び出しの後も動き続け、heartbeat を更新する
    local hb1 hb2
    hb1="$(awk -F'\t' '$1=="heartbeat_at"{print $2}' "${iso}/supervisor/heartbeat")"
    sleep 6
    hb2="$(awk -F'\t' '$1=="heartbeat_at"{print $2}' "${iso}/supervisor/heartbeat")"
    expect_alive "${sup}" "supervisor after 6s"
    (( hb2 > hb1 )) && ok "heartbeat updated (${hb1} -> ${hb2})" || ng "heartbeat not updated"
    # 監視プロセスは setsid で独立し、ロックのファイル記述子を引き継がない
    [[ "$(awk '{print $6}' "/proc/${sup}/stat")" == "${sup}" ]] && ok "supervisor is session leader" || ng "supervisor not session leader"
    find "/proc/${sup}/fd" -mindepth 1 -printf '%l\n' 2>/dev/null | grep -q 'restore.lock\|run_pipeline.lock' && ng "supervisor holds lock fd" || ok "supervisor holds no lock fd"
    # status（別の呼び出し・読み取りのみ）
    local before after
    before="$(find "${R}" -path "${iso}" -prune -o -printf '%p %s %T@ %m\n' | sort)"
    run status; expect_rc 0
    expect_out "復旧セッション : $(state_val session_id)"; expect_out '状態           : prepared'
    expect_out '監視プロセス   : 生存'; expect_out "PID ${dpid} dbus-daemon running"; expect_out "PID ${kpid} gnome-keyring-daemon running"
    expect_out 'heartbeat    : [0-9]+ 秒前'; expect_out '後片付けの要否 : yes'
    after="$(find "${R}" -path "${iso}" -prune -o -printf '%p %s %T@ %m\n' | sort)"
    [[ "${before}" == "${after}" ]] && ok "status changed nothing" || ng "status modified files"
    # cleanup（別の呼び出し）
    run cleanup; expect_rc 0; expect_phase aborted
    expect_out '停止を依頼しました'; expect_out '停止結果: complete'
    expect_dead "${sup}" supervisor; expect_dead "${dpid}" dbus; expect_dead "${kpid}" keyring
    expect_no_iso
    grep -q 'SIGKILL' "${OUT}" && ! grep -q 'SIGKILL は送' "${OUT}" && ng "SIGKILL mentioned" || ok "no SIGKILL"
    # 再実行は安全
    run cleanup; expect_rc 0; expect_out '対象はありません'; expect_phase aborted
    run status; expect_rc 0; expect_out '後片付けの要否 : no'
    # 終了済みのセッションの後の prepare は新しいセッションを作る（以前の記録は履歴へ）
    local old; old="$(state_val session_id)"
    prepare_ok && { [[ "$(state_val session_id)" != "${old}" ]] && ok "new session" || ng "session reused"; }
    compgen -G "${R}/home/hatch/workspace/state/cc-muse/license-restore/history/*${old}*" >/dev/null && ok "old record archived" || ng "old record not archived"
    run cleanup; expect_rc 0
    end_case
}

t_packages_missing() {
    begin packages_missing || return 0
    : >"${R}/stub/installed"
    prepare_ok || { end_case; return; }
    expect_out '不足しているパッケージ: gnome-keyring libsecret-1-0 libsecret-tools'
    expect_out '2 回連続で確認'
    grep -q '^-o DPkg::Lock::Timeout=120 update' "${R}/stub/apt-calls" && ok "apt-get update with lock timeout" || ng "update call: $(cat "${R}/stub/apt-calls")"
    grep -q '^-o DPkg::Lock::Timeout=120 install -y --no-install-recommends gnome-keyring libsecret-1-0 libsecret-tools$' "${R}/stub/apt-calls" && ok "apt-get install" || ng "install call"
    [[ "$(state_val apt)" == installed_by_apt* ]] && ok "apt recorded in state" || ng "apt state: $(state_val apt)"
    local log; log="$(state_val log_dir)/apt.log"
    [[ -f "${log}" && "$(stat -c '%a' "${log}")" == 600 ]] && ok "apt.log 0600" || ng "apt.log"
    run cleanup; expect_rc 0
    end_case
}

t_apt_lock_wait() {
    begin apt_lock_wait || return 0
    : >"${R}/stub/installed"
    local before; before="$(lock_snapshot)"
    add_apt_holder 4242
    release_apt_holder_after 4242 3
    prepare_ok || { end_case; return; }
    expect_out 'apt・dpkg を待っています.*PID 4242'
    expect_out '2 回連続で確認'
    [[ "$(grep -c 'update' "${R}/stub/apt-calls")" == 1 ]] && ok "apt ran once after release" || ng "apt calls: $(cat "${R}/stub/apt-calls" 2>/dev/null)"
    [[ "$(lock_snapshot)" == "${before}" ]] && ok "lock files unchanged" || ng "lock files changed"
    run cleanup; expect_rc 0
    end_case
}

t_apt_installed_while_waiting() {
    begin apt_installed_while_waiting || return 0
    : >"${R}/stub/installed"
    add_apt_holder 4243
    release_apt_holder_after 4243 2 installed
    prepare_ok || { end_case; return; }
    expect_out '待機中に必要なパッケージが導入済みになりました。apt を実行しません'
    [[ ! -e "${R}/stub/apt-calls" ]] && ok "apt-get not called" || ng "apt-get called"
    [[ "$(state_val apt)" == installed_while_waiting* ]] && ok "state apt=$(state_val apt)" || ng "state apt=$(state_val apt)"
    run cleanup; expect_rc 0
    end_case
}

t_apt_lock_timeout() {
    begin apt_lock_timeout || return 0
    : >"${R}/stub/installed"
    # プラットフォーム側を模した実プロセス（プロセス名 apt-get）。シグナルを受けないこと
    cp "$(command -v sleep)" "${CASE_DIR}/apt-get"
    "${CASE_DIR}/apt-get" 300 &
    local holder=$!
    CASE_PIDS+=("${holder}")
    add_apt_holder "${holder}"
    local before; before="$(lock_snapshot)"
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_APT_WAIT_MAX=3)
    run prepare; expect_rc 81
    expect_out "PID ${holder}"
    [[ ! -e "${R}/stub/apt-calls" ]] && ok "apt-get not called" || ng "apt-get called"
    expect_alive "${holder}" "platform apt (not signalled)"
    [[ "$(lock_snapshot)" == "${before}" ]] && ok "lock files unchanged" || ng "lock files changed"
    expect_phase aborted; [[ "$(state_val reason)" == apt_lock_timeout ]] && ok "reason apt_lock_timeout" || ng "reason $(state_val reason)"
    expect_no_iso
    end_case
}

t_apt_contention() {
    begin apt_contention || return 0
    : >"${R}/stub/installed"
    printf '%s\n' lock lock lock >"${R}/stub/apt-plan"
    run prepare; expect_rc 81
    [[ "$(grep -c update "${R}/stub/apt-calls")" == 3 ]] && ok "3 attempts (2 retries)" || ng "attempts: $(grep -c update "${R}/stub/apt-calls")"
    [[ "$(state_val reason)" == apt_lock_contention ]] && ok "reason apt_lock_contention" || ng "reason $(state_val reason)"
    expect_no_iso
    end_case
    begin apt_contention_then_ok || return 0
    : >"${R}/stub/installed"
    printf '%s\n' lock ok ok >"${R}/stub/apt-plan"
    prepare_ok && ok "prepare succeeded after contention"
    expect_out 'ロック競合を検出しました（1 回目）'
    run cleanup; expect_rc 0
    end_case
}

t_apt_failures() {
    local name action reason
    for name in dpkg_interrupted:dpkg:dpkg_interrupted apt_failed:fail:apt_failed missing_after_install:noinstall:packages_missing_after_install; do
        IFS=: read -r name action reason <<<"${name}"
        begin "apt_${name}" || continue
        : >"${R}/stub/installed"
        if [[ "${action}" == noinstall ]]; then printf '%s\n' ok noinstall >"${R}/stub/apt-plan"; else echo "${action}" >"${R}/stub/apt-plan"; fi
        run prepare; expect_rc 81
        [[ "$(state_val reason)" == "${reason}" ]] && ok "reason ${reason}" || ng "reason $(state_val reason)"
        if [[ "${action}" != noinstall ]]; then
            [[ "$(wc -l <"${R}/stub/apt-calls")" == 1 ]] && ok "no retry" || ng "calls: $(cat "${R}/stub/apt-calls")"
        fi
        grep -q 'configure' "${R}/stub/apt-calls" && ng "dpkg --configure run" || ok "no dpkg --configure"
        expect_no_iso
        end_case
    done
    begin apt_timeout || return 0
    : >"${R}/stub/installed"
    echo hang >"${R}/stub/apt-plan"
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_APT_TIMEOUT=2)
    run prepare; expect_rc 81
    [[ "$(state_val reason)" == apt_timeout ]] && ok "reason apt_timeout" || ng "reason $(state_val reason)"
    wait_file "${R}/stub/apt-term" 30 && ok "apt-get received SIGTERM" || ng "no SIGTERM to apt-get"
    end_case
}

t_double_start() {
    begin double_start || return 0
    # ロックを他のプロセスが保持
    ( mkdir -p "${R}/home/hatch/workspace/state/cc-muse"; exec 7>>"${R}/home/hatch/workspace/state/cc-muse/.restore.lock"; flock 7; exec sleep 30 ) &
    local holder=$!
    CASE_PIDS+=("${holder}")
    sleep 0.5
    run prepare; expect_rc 80; expect_out '実行中です'
    [[ -z "$(iso_dirs)" && ! -e "$(state_file)" ]] && ok "nothing created" || ng "created something"
    kill "${holder}" 2>/dev/null; wait "${holder}" 2>/dev/null
    # パイプラインの実行中
    ( mkdir -p "${R}/home/hatch/workspace/logs/cc-muse/pipeline"; exec 7>>"${R}/home/hatch/workspace/logs/cc-muse/pipeline/.run_pipeline.lock"; flock 7; exec sleep 30 ) &
    holder=$!
    CASE_PIDS+=("${holder}")
    sleep 0.5
    run prepare; expect_rc 80; expect_out 'run_pipeline.sh が実行中'
    kill "${holder}" 2>/dev/null; wait "${holder}" 2>/dev/null
    # prepared のセッションがある状態での prepare は再利用（冪等）
    prepare_ok || { end_case; return; }
    local sid sup
    sid="$(state_val session_id)"; sup="$(state_val supervisor_pid)"
    run prepare; expect_rc 0; expect_out '再利用します'
    [[ "$(state_val session_id)" == "${sid}" && "$(state_val supervisor_pid)" == "${sup}" ]] && ok "same session" || ng "session changed"
    [[ "$(iso_dirs | wc -l)" == 1 ]] && ok "single isolation dir" || ng "isolation dirs: $(iso_dirs)"
    # cleanup_pending・preparing の状態では prepare を拒否する
    local p
    for p in cleanup_pending preparing; do
        sed -i "s/^phase\t.*/phase\t${p}/" "$(state_file)"
        run prepare; expect_rc 80; expect_out '進行中です'
    done
    sed -i "s/^phase\t.*/phase\tprepared/" "$(state_file)"
    # 監視プロセスが消失した prepared のセッションは再利用せず、cleanup を案内する
    kill -KILL "${sup}"; sleep 0.3
    run prepare; expect_rc 80; expect_out 'cleanup を実行してから'
    run cleanup; expect_rc 0; expect_no_iso; expect_no_daemons
    end_case
}

t_process_check() {
    begin blender_running || return 0
    local bdir="${R}/home/hatch/tools/blender/blender-4.5.17-linux-x64"
    mkdir -p "${bdir}" "${R}/proc/77777"
    : >"${bdir}/blender"
    echo blender >"${R}/proc/77777/comm"
    ln -s "${bdir}/blender" "${R}/proc/77777/exe"
    printf 'blender\0' >"${R}/proc/77777/cmdline"
    run prepare; expect_rc 80; expect_out 'Blender'
    expect_no_iso
    end_case
}

t_start_failures() {
    begin missing_dbus || return 0
    rm -f "${R}/usr/bin/dbus-daemon"
    run prepare; expect_rc 82; expect_out 'dbus-daemon'
    expect_no_iso
    end_case

    local flag
    for flag in no-pidfd no-subreaper pidfd-open-error; do
        begin "supervisor_${flag}" || continue
        EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_SUP_FLAGS="${flag}")
        run prepare; expect_rc 82
        case "${flag}" in
            no-subreaper) expect_out 'subreaper_unavailable' ;;
            *) expect_out 'pidfd_unavailable' ;;
        esac
        expect_phase aborted; expect_no_iso; expect_no_daemons
        end_case
    done
}

t_isolation_failures() {
    # (1) --address を無視する dbus-daemon（既定の場所に作る）
    begin iso_dbus_address || return 0
    rm -f "${R}/usr/bin/dbus-daemon"
    cat >"${R}/usr/bin/dbus-daemon" <<EOF
#!/bin/bash
args=()
for a in "\$@"; do [[ "\$a" == --address=* ]] && a="--address=unix:path=${CASE_DIR}/other.sock"; args+=("\$a"); done
exec /usr/bin/dbus-daemon "\${args[@]}"
EOF
    chmod +x "${R}/usr/bin/dbus-daemon"
    run prepare; expect_rc 83; expect_out 'dbus_address_mismatch'
    expect_phase aborted; expect_no_iso
    local p left=""
    for p in /proc/[0-9]*; do tr '\0' ' ' <"${p}/cmdline" 2>/dev/null | grep -q "${CASE_DIR}/other.sock" && alive "${p#/proc/}" && left+=" ${p#/proc/}"; done
    [[ -z "${left}" ]] && ok "mis-addressed dbus-daemon stopped" || ng "left: ${left}"
    end_case

    # (2) キーリングファイルを既定の場所（既存のキーリングディレクトリ）にも作る
    begin iso_keyring_default_location || return 0
    mkdir -p "${CASE_DIR}/home/.local/share/keyrings"
    echo existing >"${CASE_DIR}/home/.local/share/keyrings/existing.keyring"
    rm -f "${R}/usr/bin/gnome-keyring-daemon"
    cat >"${R}/usr/bin/gnome-keyring-daemon" <<EOF
#!/bin/bash
touch "${CASE_DIR}/home/.local/share/keyrings/stub-default.keyring"
exec /usr/bin/gnome-keyring-daemon "\$@"
EOF
    chmod +x "${R}/usr/bin/gnome-keyring-daemon"
    EXTRA_ENV+=(HOME="${CASE_DIR}/home")
    run prepare; expect_rc 83; expect_out 'check I6 FAIL'
    expect_phase aborted; expect_no_iso; expect_no_daemons
    [[ -e "${CASE_DIR}/home/.local/share/keyrings/stub-default.keyring" && "$(cat "${CASE_DIR}/home/.local/share/keyrings/existing.keyring")" == existing ]] \
        && ok "existing keyring files not removed or modified" || ng "existing keyring files changed"
    end_case

    # (3) 既存のキーリングディレクトリのファイルが途中で変化する
    begin iso_existing_changed || return 0
    mkdir -p "${CASE_DIR}/home/.local/share/keyrings"
    echo existing >"${CASE_DIR}/home/.local/share/keyrings/login.keyring"
    EXTRA_ENV+=(HOME="${CASE_DIR}/home" CC_MUSE_RESTORE_TEST_PAUSE_AT=after_ready)
    env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${SCRIPT}" prepare >"${CASE_DIR}/out.bg" 2>&1 &
    local job=$!
    wait_file "${R}/pause.after_ready" 200 || ng "pause not reached"
    sleep 1.1; echo changed >>"${CASE_DIR}/home/.local/share/keyrings/login.keyring"
    rm -f "${R}/pause.after_ready"
    wait "${job}"; RC=$?; OUT="${CASE_DIR}/out.bg"
    expect_rc 83; expect_out 'check I6 FAIL.*login.keyring'
    expect_phase aborted; expect_no_iso; expect_no_daemons
    [[ "$(tail -n 1 "${CASE_DIR}/home/.local/share/keyrings/login.keyring")" == changed ]] && ok "changed file left as is" || ng "file reverted"
    end_case

    # (4) org.freedesktop.secrets の所有者が追跡しているキーリングデーモンではない（追跡記録を別プロセスに差し替えて再現）
    begin iso_secrets_owner || return 0
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_PAUSE_AT=after_ready)
    env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${SCRIPT}" prepare >"${CASE_DIR}/out.bg" 2>&1 &
    job=$!
    wait_file "${R}/pause.after_ready" 200 || ng "pause not reached"
    sleep 300 &
    local decoy=$!
    CASE_PIDS+=("${decoy}")
    local iso; iso="$(state_val iso_dir)"
    python3 -I - "${iso}/supervisor/tracked" "${decoy}" <<'EOF'
import os, sys
path, decoy = sys.argv[1], int(sys.argv[2])
lines = [l.rstrip("\n").split("\t", 1) for l in open(path)]
d = dict(lines)
n = [k.split(".")[1] for k, v in lines if k.endswith(".role") and v == "gnome-keyring-daemon"][0]
st = open("/proc/%d/stat" % decoy).read()
start = st[st.rfind(")") + 2:].split()[19]
d["proc.%s.pid" % n] = str(decoy)
d["proc.%s.starttime" % n] = start
d["proc.%s.exe" % n] = os.readlink("/proc/%d/exe" % decoy)
tmp = path + ".t"
with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
    f.write("".join("%s\t%s\n" % (k, d[k]) for k, _ in lines))
os.replace(tmp, path)
EOF
    rm -f "${R}/pause.after_ready"
    wait "${job}"; RC=$?; OUT="${CASE_DIR}/out.bg"
    expect_rc 83; expect_out 'check I3 FAIL'
    expect_phase aborted; expect_no_iso; expect_no_daemons
    expect_alive "${decoy}" "untracked process (not signalled)"
    end_case
}

t_interrupt() {
    local sig code
    for sig in INT:130 TERM:143; do
        IFS=: read -r sig code <<<"${sig}"
        begin "interrupt_${sig}" || continue
        EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_PAUSE_AT=after_ready)
        python3 -I -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
            env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${SCRIPT}" prepare >"${CASE_DIR}/out.bg" 2>&1 &
        local job=$!
        wait_file "${R}/pause.after_ready" 200 || ng "pause not reached"
        local sup; sup="$(state_val supervisor_pid)"
        kill "-${sig}" "${job}"
        wait "${job}"; RC=$?; OUT="${CASE_DIR}/out.bg"
        expect_rc "${code}"; expect_phase aborted
        expect_dead "${sup}" supervisor; expect_no_iso; expect_no_daemons
        end_case
    done
}

t_supervisor_killed() {
    begin supervisor_killed || return 0
    prepare_ok || { end_case; return; }
    local sup dpid kpid
    sup="$(state_val supervisor_pid)"; dpid="$(tracked_pid dbus-daemon)"; kpid="$(tracked_pid gnome-keyring-daemon)"
    kill -KILL "${sup}"; sleep 0.5
    run status; expect_rc 0; expect_out '監視プロセス   : 終了'; expect_out '後片付けの要否 : yes'
    run cleanup; expect_rc 0
    expect_out '追跡記録に基づいて'
    expect_dead "${dpid}" dbus; expect_dead "${kpid}" keyring; expect_no_iso; expect_phase aborted
    end_case
}

t_pid_reuse() {
    begin pid_reuse || return 0
    prepare_ok || { end_case; return; }
    local sup dpid iso
    sup="$(state_val supervisor_pid)"; dpid="$(tracked_pid dbus-daemon)"; iso="$(state_val iso_dir)"
    kill -KILL "${sup}"; sleep 0.5
    # D-Bus デーモンの記録の starttime を変える（PID が別のプロセスに再利用された状態を再現）
    python3 -I - "${iso}/supervisor/tracked" "${dpid}" <<'EOF'
import os, sys
path, pid = sys.argv[1], sys.argv[2]
lines = [l.rstrip("\n").split("\t", 1) for l in open(path)]
d = dict(lines)
n = [k.split(".")[1] for k, v in lines if k.endswith(".pid") and v == pid][0]
d["proc.%s.starttime" % n] = str(int(d["proc.%s.starttime" % n]) + 1)
tmp = path + ".t"
with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
    f.write("".join("%s\t%s\n" % (k, d[k]) for k, _ in lines))
os.replace(tmp, path)
EOF
    run cleanup; expect_rc 88; expect_phase cleanup_pending
    expect_alive "${dpid}" "process with reused PID (not signalled)"
    expect_out 'ソケットを使用しているプロセス'
    expect_iso
    # 直接の確認: 記録と異なるプロセスには送らない（stop-tracked）
    sleep 300 &
    local other=$!; CASE_PIDS+=("${other}")
    local bid; bid="$(cat "${R}/proc/sys/kernel/random/boot_id")"
    local fake="${CASE_DIR}/fakeiso"; mkdir -p "${fake}/supervisor"; chmod 700 "${fake}" "${fake}/supervisor"
    printf 'session_id\t%s\nboot_id\t%s\nsupervisor_pid\t1\nsupervisor_starttime\t1\nupdated_at\tx\ncount\t1\nproc.1.pid\t%s\nproc.1.role\tother\nproc.1.starttime\t1\nproc.1.boot_id\t%s\nproc.1.uid\t0\nproc.1.exe\t/usr/bin/sleep\nproc.1.ppid\t1\nproc.1.sid\t1\nproc.1.pgid\t1\nproc.1.identified\tyes\nproc.1.terminable\tyes\nproc.1.note\t\nproc.1.recorded_at\tx\nproc.1.state\trunning\nproc.1.result\t\n' \
        "$(state_val session_id)" "${bid}" "${other}" "${bid}" >"${fake}/supervisor/tracked"
    chmod 600 "${fake}/supervisor/tracked"
    python3 -I "${LIB}" stop-tracked --iso "${fake}" --session-id "$(state_val session_id)" --boot-id "${bid}" \
        --boot-id-file "${R}/proc/sys/kernel/random/boot_id" --term-wait 1 >"${CASE_DIR}/st.out" 2>&1
    grep -q "proc	${other}	other	exited" "${CASE_DIR}/st.out" && ok "reused PID judged as exited" || ng "$(cat "${CASE_DIR}/st.out")"
    expect_alive "${other}" "unrelated process with reused PID"
    # 片付けて再実行
    kill "${dpid}"; sleep 0.5
    run cleanup; expect_rc 0; expect_no_iso; expect_phase aborted
    end_case
}

t_helper_failures() {
    # pidfd を使えない（cleanup 側）: シグナルを送らずに cleanup_pending
    begin cleanup_no_pidfd || return 0
    prepare_ok || { end_case; return; }
    local sup dpid kpid
    sup="$(state_val supervisor_pid)"; dpid="$(tracked_pid dbus-daemon)"; kpid="$(tracked_pid gnome-keyring-daemon)"
    run_helper_flags() { EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_HELPER_FLAGS="$1"); run cleanup; unset 'EXTRA_ENV[${#EXTRA_ENV[@]}-1]'; }
    # 監視プロセスが応答しない状態で pidfd を使えない: SIGTERM を送らずに cleanup_pending
    kill -STOP "${sup}"
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_STOP_RESPONSE=2)
    run_helper_flags no-pidfd
    expect_rc 88; expect_phase cleanup_pending; expect_iso
    expect_out 'SIGUSR1）を送れませんでした'; expect_out 'SIGTERM を送りませんでした'
    expect_alive "${sup}" supervisor; expect_alive "${dpid}" dbus; expect_alive "${kpid}" keyring
    run status; expect_rc 0; expect_out '状態           : cleanup_pending'
    run prepare; expect_rc 80
    kill -CONT "${sup}"
    # 再開した監視プロセスは、残っている依頼ファイルを確認して自身で停止する
    expect_dead "${sup}" "supervisor (handled pending request)"
    run cleanup; expect_rc 0; expect_no_iso; expect_no_daemons
    end_case

    # pidfd を使えない（cleanup 側）が監視プロセスは応答する: 通知のシグナルは送らず、依頼ファイルで停止する
    begin cleanup_no_pidfd_request || return 0
    prepare_ok || { end_case; return; }
    sup="$(state_val supervisor_pid)"
    run_helper_flags no-pidfd
    expect_rc 0; expect_out 'SIGUSR1）を送れませんでした'; expect_out '停止結果: complete'
    expect_dead "${sup}" supervisor; expect_no_iso; expect_no_daemons
    end_case

    # pidfd を使えない（監視プロセス消失後の stop-tracked）
    begin stop_tracked_no_pidfd || return 0
    prepare_ok || { end_case; return; }
    sup="$(state_val supervisor_pid)"; dpid="$(tracked_pid dbus-daemon)"; kpid="$(tracked_pid gnome-keyring-daemon)"
    kill -KILL "${sup}"; sleep 0.5
    run_helper_flags no-pidfd
    expect_rc 88; expect_alive "${dpid}" dbus; expect_alive "${kpid}" keyring; expect_iso
    run_helper_flags pidfd-open-error
    expect_rc 88; expect_alive "${dpid}" dbus; expect_alive "${kpid}" keyring
    run cleanup; expect_rc 0; expect_no_iso; expect_no_daemons
    end_case

    # 識別情報を読めない
    begin identity_unreadable || return 0
    prepare_ok || { end_case; return; }
    sup="$(state_val supervisor_pid)"; dpid="$(tracked_pid dbus-daemon)"; kpid="$(tracked_pid gnome-keyring-daemon)"
    run_helper_flags "unreadable-pid=${sup}"
    expect_rc 88; expect_out '識別できない'; expect_alive "${sup}" "supervisor (not signalled)"; expect_alive "${dpid}" dbus
    kill -KILL "${sup}"; sleep 0.5
    run_helper_flags "unreadable-pid=${dpid}"
    expect_rc 88; expect_alive "${dpid}" "dbus (unidentified, not signalled)"
    expect_dead "${kpid}" "keyring (identified, stopped)"
    run cleanup; expect_rc 0; expect_no_iso; expect_no_daemons
    end_case
}

t_term_ignored() {
    begin term_ignored || return 0
    rm -f "${R}/usr/bin/dbus-daemon"
    cat >"${R}/usr/bin/dbus-daemon" <<EOF
#!/bin/bash
( setsid bash -c 'trap "" TERM; exec sleep 300' </dev/null >/dev/null 2>&1 & echo \$! >"${CASE_DIR}/stubborn.pid" )
exec /usr/bin/dbus-daemon "\$@"
EOF
    chmod +x "${R}/usr/bin/dbus-daemon"
    prepare_ok || { end_case; return; }
    local stubborn dpid
    stubborn="$(cat "${CASE_DIR}/stubborn.pid")"; dpid="$(tracked_pid dbus-daemon)"
    CASE_PIDS+=("${stubborn}")
    grep -q "role	other" "$(state_val iso_dir)/supervisor/tracked" && ok "double-forked setsid descendant tracked" || ng "descendant not tracked"
    run cleanup; expect_rc 88; expect_phase cleanup_pending; expect_iso
    expect_out 'SIGKILL は送っていません'
    expect_alive "${stubborn}" "TERM-ignoring process (no SIGKILL)"
    expect_dead "${dpid}" dbus
    grep -q "not_exited	${stubborn}:other" "$(state_val iso_dir)/supervisor/stop-result" && ok "reported in stop-result" || ng "stop-result"
    grep -q '^sigkill_sent	no' "$(state_val iso_dir)/supervisor/stop-result" && ok "sigkill_sent=no" || ng "sigkill_sent"
    run cleanup; expect_rc 88; expect_alive "${stubborn}" "still not killed on re-run"
    kill -KILL "${stubborn}"; sleep 0.3
    run cleanup; expect_rc 0; expect_no_iso; expect_phase aborted
    end_case
}

t_unresponsive_supervisor() {
    begin unresponsive_supervisor || return 0
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_STOP_RESPONSE=2)
    prepare_ok || { end_case; return; }
    local sup; sup="$(state_val supervisor_pid)"
    kill -STOP "${sup}"
    run cleanup; expect_rc 88; expect_out 'SIGTERM を送ります'; expect_out '応答しません'
    kill -CONT "${sup}"
    expect_dead "${sup}" "supervisor after SIGCONT (handles pending SIGTERM)"
    run cleanup; expect_rc 0; expect_no_iso; expect_no_daemons
    end_case
}

t_lifetime() {
    begin supervisor_lifetime || return 0
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_MAX_LIFETIME=3)
    prepare_ok || { end_case; return; }
    local sup; sup="$(state_val supervisor_pid)"
    sleep 5
    expect_dead "${sup}" "supervisor after lifetime"
    expect_no_daemons
    run status; expect_rc 0; expect_out '停止結果     : complete（理由 expired'
    run cleanup; expect_rc 0; expect_no_iso
    end_case
}

t_existing_bus_keyring() {
    begin existing_bus_keyring || return 0
    local ex="${CASE_DIR}/ex"
    mkdir -p "${ex}/runtime/keyring" "${ex}/data" "${ex}/home"
    chmod 700 "${ex}" "${ex}/runtime" "${ex}/runtime/keyring" "${ex}/data" "${ex}/home"
    dbus-daemon --session --fork --print-address=1 --print-pid=1 --address="unix:path=${ex}/runtime/bus" >"${ex}/dbus.out" 2>/dev/null
    local exdbus; exdbus="$(sed -n 2p "${ex}/dbus.out")"
    CASE_PIDS+=("${exdbus}")
    local bus="unix:path=${ex}/runtime/bus"
    printf 'existing-pass' | env -u DISPLAY XDG_RUNTIME_DIR="${ex}/runtime" XDG_DATA_HOME="${ex}/data" DBUS_SESSION_BUS_ADDRESS="${bus}" \
        gnome-keyring-daemon --unlock --components=secrets --control-directory="${ex}/runtime/keyring" >/dev/null 2>&1
    sleep 0.5
    local exkr; exkr="$(pgrep -f -- "--control-directory=${ex}/runtime/keyring" | head -n 1)"
    CASE_PIDS+=("${exkr}")
    printf 'existing-value' | DBUS_SESSION_BUS_ADDRESS="${bus}" secret-tool store --label=existing cc-muse-test existing >/dev/null 2>&1
    local snap0; snap0="$(stat -c '%n %s %Y %i' "${ex}/data/keyrings/"*)"
    [[ -n "${snap0}" ]] && ok "existing keyring prepared" || ng "existing keyring not created"
    EXTRA_ENV+=(HOME="${ex}/home" XDG_DATA_HOME="${ex}/data" XDG_RUNTIME_DIR="${ex}/runtime" DBUS_SESSION_BUS_ADDRESS="${bus}")
    prepare_ok || { end_case; return; }
    expect_out "check I7 PASS ${bus} before=${exkr} after=${exkr}"
    expect_out 'check I6 PASS dirs=[0-9]+ existing=[1-9]'
    expect_out "preexisting .*${exdbus}:dbus-daemon"
    run cleanup; expect_rc 0; expect_no_iso
    expect_out "開始前から存在したプロセス: ${exdbus} dbus-daemon alive"
    expect_out "開始前から存在したプロセス: ${exkr} gnome-keyring-d alive"
    expect_alive "${exdbus}" "existing dbus-daemon"; expect_alive "${exkr}" "existing keyring"
    [[ "$(stat -c '%n %s %Y %i' "${ex}/data/keyrings/"*)" == "${snap0}" ]] && ok "existing keyring files unchanged" || ng "existing keyring files changed"
    [[ "$(DBUS_SESSION_BUS_ADDRESS="${bus}" secret-tool lookup cc-muse-test existing 2>/dev/null)" == existing-value ]] && ok "existing item intact" || ng "existing item lost"
    end_case
}

t_state_files() {
    begin corrupted_state || return 0
    mkdir -p "$(dirname "$(state_file)")"
    printf 'garbage without tab\n' >"$(state_file)"; chmod 600 "$(state_file)"
    local sum; sum="$(sha256sum "$(state_file)")"
    run prepare; expect_rc 80; expect_out '状態ファイルが不正'
    run cleanup; expect_rc 80
    run status; expect_rc 80
    [[ "$(sha256sum "$(state_file)")" == "${sum}" ]] && ok "state file untouched" || ng "state file modified"
    printf 'session_id\t%s\nphase\tweird\nboot_id\t%s\n' "0123456789abcdef0123" "$(cat "${R}/proc/sys/kernel/random/boot_id")" >"$(state_file)"
    run cleanup; expect_rc 80; expect_out 'phase が不正'
    printf 'session_id\t%s\nphase\tprepared\nboot_id\t%s\n' "0123456789abcdef0123" "$(cat "${R}/proc/sys/kernel/random/boot_id")" >"$(state_file)"
    chmod 644 "$(state_file)"
    run prepare; expect_rc 80; expect_out '0600'
    chmod 600 "$(state_file)"
    printf 'session_id\t%s\nphase\tprepared\nboot_id\t%s\niso_dir\t/etc\n' "0123456789abcdef0123" "$(cat "${R}/proc/sys/kernel/random/boot_id")" >"$(state_file)"
    run cleanup; expect_rc 80; expect_out 'iso_dir が不正'
    [[ -d /etc ]] && ok "/etc untouched" || ng "/etc"
    printf 'session_id\t%s\nsession_id\t%s\n' "0123456789abcdef0123" "0123456789abcdef0123" >"$(state_file)"
    run cleanup; expect_rc 80; expect_out '重複'
    end_case
}

t_boot_mismatch() {
    begin boot_id_mismatch || return 0
    prepare_ok || { end_case; return; }
    local sup dpid real
    sup="$(state_val supervisor_pid)"; dpid="$(tracked_pid dbus-daemon)"
    real="$(cat "${R}/proc/sys/kernel/random/boot_id")"
    python3 -I -c 'import uuid; print(uuid.uuid4())' >"${R}/proc/sys/kernel/random/boot_id"
    run status; expect_rc 0; expect_out 'boot_id 不一致'
    run cleanup; expect_rc 0; expect_out '履歴に移します'
    [[ ! -e "$(state_file)" ]] && ok "current.state archived" || ng "current.state still present"
    compgen -G "${R}/home/hatch/workspace/state/cc-muse/license-restore/history/*" >/dev/null && ok "history written" || ng "no history"
    expect_alive "${sup}" "supervisor (no action on old record)"; expect_alive "${dpid}" "dbus (no action)"
    expect_iso
    # テストの後片付け（boot_id を戻して監視プロセスに SIGTERM。監視プロセスが自身で停止する）
    printf '%s\n' "${real}" >"${R}/proc/sys/kernel/random/boot_id"
    kill -TERM "${sup}"
    expect_dead "${sup}" supervisor; expect_dead "${dpid}" dbus
    end_case
}

t_secrets() {
    begin no_secret_leak || return 0
    local cap="${CASE_DIR}/cap"
    mkdir -p "${cap}"
    rm -f "${R}/usr/bin/gnome-keyring-daemon" "${R}/usr/bin/secret-tool"
    cat >"${R}/usr/bin/gnome-keyring-daemon" <<EOF
#!/bin/bash
pw="\$(cat)"
printf '%s' "\${pw}" >"${cap}/password"
printf '%s' "\${pw}" | /usr/bin/gnome-keyring-daemon "\$@"
EOF
    cat >"${R}/usr/bin/secret-tool" <<EOF
#!/bin/bash
if [[ "\$1" == store ]]; then
    v="\$(cat)"; printf '%s' "\${v}" >"${cap}/stored"
    printf '%s' "\${v}" | /usr/bin/secret-tool "\$@"
else
    exec /usr/bin/secret-tool "\$@"
fi
EOF
    chmod +x "${R}/usr/bin/gnome-keyring-daemon" "${R}/usr/bin/secret-tool"
    prepare_ok || { end_case; return; }
    local pw stored
    pw="$(cat "${cap}/password" 2>/dev/null)"; stored="$(cat "${cap}/stored" 2>/dev/null)"
    [[ ${#pw} -ge 40 && ${#stored} -ge 30 ]] && ok "captured secrets (test only)" || ng "secrets not captured"
    printf '%s\n%s\n' "${pw}" "${stored}" >"${cap}/patterns"
    check_leak() {
        # 秘密の値はパターンファイルで渡す（grep 自身のコマンドラインに値を置かない）
        local where="$1" hit=0 p
        grep -rqF -f "${cap}/patterns" "${R}" 2>/dev/null && hit=1
        for p in /proc/[0-9]*; do
            [[ "${p#/proc/}" == "${BASHPID}" ]] && continue
            if tr '\0' '\n' <"${p}/cmdline" 2>/dev/null | grep -qF -f "${cap}/patterns"; then hit=1; echo "    hit cmdline ${p}"; fi
            if tr '\0' '\n' <"${p}/environ" 2>/dev/null | grep -qF -f "${cap}/patterns"; then hit=1; echo "    hit environ ${p}"; fi
        done
        ps -eo args | grep -qF -f "${cap}/patterns" && hit=1
        (( hit == 0 )) && ok "no secret in files/args/environ (${where})" || ng "secret leaked (${where})"
    }
    check_leak "after prepare"
    grep -q '^secret_scan	ok' "$(state_val iso_dir)/supervisor/self" && ok "supervisor self-scan ok" || ng "supervisor self-scan"
    expect_out 'secret_scan=ok'
    run status; check_leak "after status"
    run cleanup; expect_rc 0
    check_leak "after cleanup"
    grep -rqn 'set -x' "${SCRIPT}" && ng "set -x used" || ok "no set -x"
    end_case
}

t_static() {
    begin static_checks || return 0
    bash -n "${SCRIPT}" && ok "bash -n" || ng "bash -n"
    python3 -I -m py_compile "${LIB}" && ok "py_compile" || ng "py_compile"
    grep -nE 'signal\.SIGKILL|os\.kill\(|os\.killpg|\.kill\(\)|\.send_signal\(|\.terminate\(\)' "${LIB}" && ng "non-pidfd or SIGKILL in supervisor" || ok "supervisor uses pidfd_send_signal only, no SIGKILL"
    grep -nE 'kill -(KILL|9)|pkill|killall' "${SCRIPT}" && ng "SIGKILL in script" || ok "no SIGKILL in script"
    grep -n 'owned_group' "${SCRIPT}" "${LIB}" && ng "uses probe stopper" || ok "probe stopper (owned_group.py) not used"
    grep -nE 'flock|fcntl\.(lockf|flock)' "${LIB}" && ng "lock probing in supervisor" || ok "no lock probing in supervisor"
    grep -n 'configure -a' "${SCRIPT}" | grep -v '自動では\|自動で実行しません' && ng "dpkg --configure invoked" || ok "dpkg --configure not invoked"
    grep -nE 'UNITY_CLI_BIN\}?"? |unity-cli"? (auth|license)|auth login|license activate' "${SCRIPT}" "${LIB}" | grep -v ':[0-9]*: *#' && ng "unity cli invoked" || ok "Unity CLI not invoked"
    end_case
}

# ----------------------------------------------------------------------------
# PR #12 レビュー対応: 追跡記録の欠落・破損・不一致、追跡不能な子孫、既存プロセスの保護
# ----------------------------------------------------------------------------
# KEY<TAB>VALUE のファイルの値を書き換える（所有者・0600 を保つ）。値が空なら行を削除する
edit_kv() {
    python3 -I - "$1" "$2" "${3-}" <<'EOF'
import os, sys
path, key, val = sys.argv[1], sys.argv[2], sys.argv[3]
lines = [l.rstrip("\n").split("\t", 1) for l in open(path) if l.strip()]
out, seen = [], False
for k, v in lines:
    if k == key:
        seen = True
        if val == "":
            continue
        v = val
    out.append((k, v))
if not seen and val != "":
    out.append((key, val))
tmp = path + ".t"
with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
    f.write("".join("%s\t%s\n" % kv for kv in out))
os.replace(tmp, path)
EOF
}

# 開始前から存在する（このケースと無関係な）プロセス。名前は D-Bus・キーリングのデーモンと同じにする
start_decoys() {
    local n
    DECOYS=()
    for n in dbus-daemon gnome-keyring-daemon; do
        mkdir -p "${CASE_DIR}/decoy"
        cp /usr/bin/sleep "${CASE_DIR}/decoy/${n}"
        "${CASE_DIR}/decoy/${n}" 600 &
        DECOYS+=("$!"); CASE_PIDS+=("$!")
    done
}
expect_decoys_alive() { local p; for p in "${DECOYS[@]}"; do expect_alive "${p}" "pre-existing process ($(cat "/proc/${p}/comm" 2>/dev/null))"; done; }

# 監視プロセスを強制終了し、追跡記録に手を加えた後の cleanup が 88 で、デーモン・既存プロセスにシグナルを送らないこと
tracked_tamper_case() {
    local name="$1" action="$2" expect="$3"
    begin "${name}" || return 0
    start_decoys
    prepare_ok || { end_case; return; }
    local sup dpid kpid iso tf
    sup="$(state_val supervisor_pid)"; dpid="$(tracked_pid dbus-daemon)"; kpid="$(tracked_pid gnome-keyring-daemon)"
    iso="$(state_val iso_dir)"; tf="${iso}/supervisor/tracked"
    kill -KILL "${sup}"; sleep 0.5
    case "${action}" in
        missing) rm -f "${tf}" ;;
        corrupt) printf 'garbage\n' >"${tf}"; chmod 600 "${tf}" ;;
        count) edit_kv "${tf}" count 1 ;;
        session) edit_kv "${tf}" session_id 0123456789abcdef0123 ;;
        boot) edit_kv "${tf}" boot_id "$(python3 -I -c 'import uuid; print(uuid.uuid4())')" ;;
        supervisor) edit_kv "${tf}" supervisor_pid 1 ;;
    esac
    run cleanup; expect_rc 88; expect_phase cleanup_pending; expect_iso
    expect_out "${expect}"
    expect_alive "${dpid}" "dbus not signalled"; expect_alive "${kpid}" "keyring not signalled"
    expect_decoys_alive
    # 再実行しても同じ判断になる（cleanup_pending からの再実行）
    run cleanup; expect_rc 88; expect_iso
    expect_alive "${dpid}" "dbus still not signalled"
    end_case
}

t_tracked_records() {
    tracked_tamper_case tracked_missing missing '追跡記録（supervisor/tracked）がありません'
    tracked_tamper_case tracked_corrupted corrupt '追跡記録（supervisor/tracked）が不正です'
    tracked_tamper_case tracked_count_mismatch count '追跡記録（supervisor/tracked）が不正です'
    tracked_tamper_case tracked_session_mismatch session '追跡記録（supervisor/tracked）が不正です'
    tracked_tamper_case tracked_boot_mismatch boot '追跡記録（supervisor/tracked）が不正です'
    tracked_tamper_case tracked_supervisor_mismatch supervisor '整合しません'

    # 監視プロセスが生存していれば、追跡記録が消えても停止時に監視プロセスが書き直す
    begin tracked_missing_supervisor_alive || return 0
    start_decoys
    prepare_ok || { end_case; return; }
    rm -f "$(state_val iso_dir)/supervisor/tracked"
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso; expect_no_daemons
    expect_decoys_alive
    end_case
}

# 監視プロセスを起動する前に中断した（隔離ディレクトリだけがある）
t_not_started() {
    begin not_started || return 0
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_PAUSE_AT=after_iso)
    env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${SCRIPT}" prepare >"${CASE_DIR}/out.bg" 2>&1 &
    local job=$!
    wait_file "${R}/pause.after_iso" 200 || ng "pause not reached"
    kill -KILL "${job}"; wait "${job}" 2>/dev/null; rm -f "${R}/pause.after_iso"
    sleep 0.5   # 停止点で待機中の sleep（ロックの記述子を引き継ぐ）の終了を待つ
    unset 'EXTRA_ENV[-1]'
    expect_phase preparing
    [[ "$(state_val supervisor_launched)" == no ]] && ok "supervisor_launched=no" || ng "supervisor_launched=$(state_val supervisor_launched)"
    expect_iso
    # 起動の記録だけがあり、識別情報がない場合は完了としない
    edit_kv "$(state_file)" supervisor_launched yes
    run cleanup; expect_rc 88; expect_phase cleanup_pending; expect_iso; expect_out 'PID・starttime'
    # 起動の記録がなくても（古い形式）安全側
    edit_kv "$(state_file)" supervisor_launched ""
    run cleanup; expect_rc 88; expect_iso
    # 未起動（記録が no）なら、隔離ディレクトリを参照するプロセスがないことを確認して削除する
    edit_kv "$(state_file)" supervisor_launched no
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso
    end_case

    # 監視プロセスを起動していないのに supervisor の記録がある（不整合）
    begin not_started_with_records || return 0
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_PAUSE_AT=after_iso)
    env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${SCRIPT}" prepare >"${CASE_DIR}/out.bg" 2>&1 &
    job=$!
    wait_file "${R}/pause.after_iso" 200 || ng "pause not reached"
    kill -KILL "${job}"; wait "${job}" 2>/dev/null; rm -f "${R}/pause.after_iso"
    sleep 0.5   # 停止点で待機中の sleep（ロックの記述子を引き継ぐ）の終了を待つ
    unset 'EXTRA_ENV[-1]'
    local iso; iso="$(state_val iso_dir)"
    printf 'x\ty\n' >"${iso}/supervisor/tracked"; chmod 600 "${iso}/supervisor/tracked"
    run cleanup; expect_rc 88; expect_iso; expect_out '起動記録が状態ファイルにない'
    rm -f "${iso}/supervisor/tracked"
    # 隔離ディレクトリを参照するプロセスがあれば完了としない
    ( cd "${iso}" && exec sleep 300 ) &
    local ref=$!; CASE_PIDS+=("${ref}")
    sleep 0.3
    run cleanup; expect_rc 88; expect_iso; expect_out '参照しているプロセス'
    expect_alive "${ref}" "process referring to the isolation directory (not signalled)"
    kill "${ref}"; sleep 0.3
    run cleanup; expect_rc 0; expect_no_iso
    end_case
}

# stop-tracked が失敗・停止結果と整合しない場合の cleanup の判断
t_stop_tracked_failures() {
    begin stop_result_inconsistent || return 0
    start_decoys
    prepare_ok || { end_case; return; }
    local sup dpid kpid iso sid bid
    sup="$(state_val supervisor_pid)"; dpid="$(tracked_pid dbus-daemon)"; kpid="$(tracked_pid gnome-keyring-daemon)"
    iso="$(state_val iso_dir)"; sid="$(state_val session_id)"; bid="$(state_val boot_id)"
    kill -KILL "${sup}"; sleep 0.5
    # 追跡記録にない PID を挙げた停止結果（記録の欠落を示す）
    printf 'session_id\t%s\nboot_id\t%s\nrequest_id\t\nreason\tx\nresult\tcomplete\ntracked_count\t2\nstopped\t%s:other\nnot_exited\t-\nunidentified\t-\nuntrackable\t-\nuntrackable_running\t-\nunfinished_commands\t-\nsigkill_sent\tno\nfinished_at\tx\n' \
        "${sid}" "${bid}" "${DECOYS[0]}" >"${iso}/supervisor/stop-result"
    chmod 600 "${iso}/supervisor/stop-result"
    run cleanup; expect_rc 88; expect_out 'stop-result.*not in tracked'; expect_iso
    expect_alive "${dpid}" "dbus not signalled"; expect_decoys_alive
    # 件数の不一致
    edit_kv "${iso}/supervisor/stop-result" stopped -
    edit_kv "${iso}/supervisor/stop-result" tracked_count 5
    run cleanup; expect_rc 88; expect_out 'tracked_count=5'; expect_alive "${dpid}" "dbus not signalled"
    # 停止結果を取り除けば、追跡記録に基づいて停止できる
    rm -f "${iso}/supervisor/stop-result"
    run cleanup; expect_rc 0; expect_no_iso; expect_phase aborted
    expect_dead "${dpid}" dbus; expect_dead "${kpid}" keyring; expect_decoys_alive
    end_case

    # stop-tracked が停止を完了できない（識別情報が記録と一致しない）: 88、そのプロセスにシグナルを送らない
    begin stop_tracked_incomplete || return 0
    start_decoys
    prepare_ok || { end_case; return; }
    sup="$(state_val supervisor_pid)"; dpid="$(tracked_pid dbus-daemon)"; kpid="$(tracked_pid gnome-keyring-daemon)"
    iso="$(state_val iso_dir)"
    local n; n="$(awk -F'\t' -v p="${dpid}" '$1 ~ /\.pid$/ && $2 == p { split($1, a, "."); print a[2] }' "${iso}/supervisor/tracked")"
    kill -KILL "${sup}"; sleep 0.5
    edit_kv "${iso}/supervisor/tracked" "proc.${n}.exe" /usr/bin/other-binary
    run cleanup; expect_rc 88; expect_phase cleanup_pending; expect_iso
    expect_out "終了を確認できないプロセス: ${dpid} dbus-daemon unidentified"
    expect_alive "${dpid}" "unidentified dbus not signalled"; expect_dead "${kpid}" "keyring (identified) stopped"
    expect_decoys_alive
    end_case
}

# 追跡不能な子孫: dbus-daemon の起動時に二重 fork・setsid で切り離されるプロセス（ccm-untrack）を作る
make_untrack_stub() {
    mkfifo "${R}/stub/ufifo"
    cat >"${R}/stub/ccm-untrack" <<EOF
#!/bin/bash
exec 3<>"${R}/stub/ufifo"
echo \$\$ >>"${R}/stub/untrack-pids"
while [[ ! -e "${R}/stub/untrack-stop" ]]; do read -r -t 0.2 -u 3 _ || true; done
EOF
    chmod +x "${R}/stub/ccm-untrack"
    rm -f "${R}/usr/bin/dbus-daemon"
    cat >"${R}/usr/bin/dbus-daemon" <<EOF
#!/bin/bash
( setsid "${R}/stub/ccm-untrack" </dev/null >/dev/null 2>&1 & )
exec /usr/bin/dbus-daemon "\$@"
EOF
    chmod +x "${R}/usr/bin/dbus-daemon"
}
untrack_pid() { head -n 1 "${R}/stub/untrack-pids" 2>/dev/null; }

untrackable_case() {
    local name="$1" flag="$2"
    begin "${name}" || return 0
    start_decoys
    make_untrack_stub
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_SUP_FLAGS="${flag}=ccm-untrack")
    run prepare; expect_rc 83; expect_out 'check I9 FAIL'; expect_phase cleanup_pending; expect_iso
    local u iso; u="$(untrack_pid)"; iso="$(state_val iso_dir)"
    [[ -n "${u}" ]] && ok "untrackable pid ${u}" || ng "untrackable process not started"
    grep -q "UNTRACKABLE descendant pid=${u}" "${R}"/home/hatch/workspace/logs/cc-muse/restore/*/supervisor.log \
        && ok "recorded as untrackable" || ng "not recorded as untrackable"
    awk -F'\t' -v p="${u}" '$1 ~ /\.pid$/ && $2 == p { found = 1 } END { exit !found }' "${iso}/supervisor/tracked" \
        && ok "pid kept in tracked" || ng "pid not in tracked"
    grep -q $'\tuntrackable$' "${iso}/supervisor/tracked" && grep -qE $'^proc\\.[0-9]+\\.identified\tno$' "${iso}/supervisor/tracked" \
        && ok "role untrackable, identified=no" || ng "tracked lacks untrackable entry"
    expect_alive "${u}" "untrackable process not signalled"
    expect_no_daemons; expect_decoys_alive
    # 残っている間は何度実行しても完了としない
    run cleanup; expect_rc 88; expect_out "終了を確認できないプロセス: ${u} untrackable"; expect_iso
    expect_alive "${u}" "still not signalled"
    # 自分で終了すれば、正常な終了として扱う
    touch "${R}/stub/untrack-stop"; expect_dead "${u}" "untrackable exited by itself"
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso; expect_decoys_alive
    end_case
}

t_untrackable() {
    untrackable_case untrackable_identity untrackable-comm
    untrackable_case untrackable_pidfd pidfd-fail-comm

    # 監視プロセスの異常終了後（stop-tracked）でも追跡不能の記録を確認する
    begin untrackable_after_supervisor_crash || return 0
    start_decoys
    make_untrack_stub
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_SUP_FLAGS=untrackable-comm=ccm-untrack CC_MUSE_RESTORE_TEST_PAUSE_AT=after_ready)
    env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${SCRIPT}" prepare >"${CASE_DIR}/out.bg" 2>&1 &
    local job=$! u iso i
    wait_file "${R}/pause.after_ready" 200 || ng "pause not reached"
    iso="$(state_val iso_dir)"
    for (( i = 0; i < 50; i++ )); do grep -q $'\tuntrackable$' "${iso}/supervisor/tracked" 2>/dev/null && break; sleep 0.1; done
    u="$(untrack_pid)"
    kill -KILL "$(state_val supervisor_pid)"; sleep 0.3
    rm -f "${R}/pause.after_ready"
    wait "${job}"; RC=$?; OUT="${CASE_DIR}/out.bg"
    expect_phase cleanup_pending; expect_iso
    expect_out '追跡記録に基づいて'
    expect_out "proc ${u} untrackable untrackable_running"
    expect_alive "${u}" "untrackable not signalled after supervisor crash"
    expect_no_daemons; expect_decoys_alive
    run cleanup; expect_rc 88; expect_iso
    touch "${R}/stub/untrack-stop"; expect_dead "${u}" "untrackable exited by itself"
    run cleanup; expect_rc 0; expect_no_iso; expect_phase aborted; expect_decoys_alive
    end_case

    # 直接の確認: 追跡記録の starttime を取得できなかった追跡不能プロセスは、その PID が存在する限り終了とみなさない
    begin untrackable_unknown_starttime || return 0
    sleep 300 &
    local other=$!; CASE_PIDS+=("${other}")
    local bid; bid="$(cat "${R}/proc/sys/kernel/random/boot_id")"
    local fake="${CASE_DIR}/fakeiso"; mkdir -p "${fake}/supervisor"; chmod 700 "${fake}" "${fake}/supervisor"
    printf 'session_id\t%s\nboot_id\t%s\nsupervisor_pid\t1\nsupervisor_starttime\t1\nupdated_at\tx\ncount\t1\nproc.1.pid\t%s\nproc.1.role\tuntrackable\nproc.1.starttime\t-1\nproc.1.boot_id\t%s\nproc.1.uid\t-1\nproc.1.exe\t\nproc.1.ppid\t-1\nproc.1.sid\t-1\nproc.1.pgid\t-1\nproc.1.identified\tno\nproc.1.terminable\tno\nproc.1.note\tidentity unreadable\nproc.1.recorded_at\tx\nproc.1.state\trunning\nproc.1.result\t\n' \
        0123456789abcdef0123 "${bid}" "${other}" "${bid}" >"${fake}/supervisor/tracked"
    chmod 600 "${fake}/supervisor/tracked"
    python3 -I "${LIB}" stop-tracked --iso "${fake}" --session-id 0123456789abcdef0123 --boot-id "${bid}" \
        --boot-id-file "${R}/proc/sys/kernel/random/boot_id" --expect-tracked --term-wait 1 >"${CASE_DIR}/st.out" 2>&1
    RC=$?
    [[ "${RC}" != 0 ]] && grep -q "proc	${other}	untrackable	untrackable_running" "${CASE_DIR}/st.out" && grep -q 'result	incomplete' "${CASE_DIR}/st.out" \
        && ok "unknown-starttime untrackable judged as possibly running" || ng "$(cat "${CASE_DIR}/st.out")"
    expect_alive "${other}" "not signalled"
    kill "${other}"; wait "${other}" 2>/dev/null
    python3 -I "${LIB}" stop-tracked --iso "${fake}" --session-id 0123456789abcdef0123 --boot-id "${bid}" \
        --boot-id-file "${R}/proc/sys/kernel/random/boot_id" --expect-tracked --check-only >"${CASE_DIR}/st2.out" 2>&1
    grep -q 'result	complete' "${CASE_DIR}/st2.out" && ok "complete after it exited" || ng "$(cat "${CASE_DIR}/st2.out")"
    end_case
}

# ----------------------------------------------------------------------------
# Muse 実機検証の対応: 読み取れないプロセスと隔離ディレクトリの参照の判定
#   読み取り制限は、非 dumpable のプロセス（prctl(PR_SET_DUMPABLE, 0)）と、CAP_SYS_PTRACE を外した読み手
#   （setpriv）で再現する。カーネルが /proc/PID/cwd・exe・root・fd の読み取りを拒否する（EACCES）。
#   Yama の ptrace_scope はこのコンテナにないため、ptrace_scope=1 そのものは再現していない
# ----------------------------------------------------------------------------
NOPTRACE=(setpriv --inh-caps=-sys_ptrace --bounding-set=-sys_ptrace)
run_np() {
    RUN_N=$((RUN_N + 1))
    OUT="${CASE_DIR}/out.${RUN_N}.np.${1:-noarg}"
    env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" "${NOPTRACE[@]}" bash "${SCRIPT}" "$@" >"${OUT}" 2>&1
    RC=$?
}

# 名前を変え、必要なら非 dumpable にして待機するプロセス。stop ファイルができたら自分で終了する。
#   chdir=FILE: FILE に書かれたパスへ移動する（隔離ディレクトリを実際に参照する）
write_proc_tool() {
    cat >"${WORK}/proc_tool.py" <<'EOF'
import ctypes, os, sys, time
name, stop = sys.argv[1], sys.argv[2]
opts = sys.argv[3:]
libc = ctypes.CDLL(None, use_errno=True)
libc.prctl(15, name.encode(), 0, 0, 0)          # PR_SET_NAME
if "nd" in opts:
    libc.prctl(4, 0, 0, 0, 0)                   # PR_SET_DUMPABLE 0
chdir_file = next((o[6:] for o in opts if o.startswith("chdir=")), None)
open(stop + ".ready", "w").close()
while not os.path.exists(stop):
    if chdir_file and os.path.exists(chdir_file):
        os.chdir(open(chdir_file).read().strip())
        open(stop + ".moved", "w").close()
        chdir_file = None
    time.sleep(0.1)
EOF
}
# start_proc 名前 [nd] [chdir=FILE]。PROC_PID と PROC_STOP を設定する。
#   読み手（CAP_SYS_PTRACE なし）より多くの権限を持つプロセスは読み取れないため、同じ権限で起動する
start_proc() {
    local name="$1"; shift
    PROC_STOP="${CASE_DIR}/stop.${name}.${RANDOM}"
    "${NOPTRACE[@]}" python3 -I "${WORK}/proc_tool.py" "${name}" "${PROC_STOP}" "$@" &
    PROC_PID=$!; CASE_PIDS+=("${PROC_PID}")
    wait_file "${PROC_STOP}.ready" 50 || ng "helper process ${name} not ready"
}
stop_proc() { touch "$1"; }

t_unreadable() {
    write_proc_tool

    # 開始前から存在する読み取り不能なプロセス（ランタイム相当）だけが残る: 全追跡プロセスの停止後、警告付きで完了
    begin unreadable_preexisting || return 0
    local hp hep
    start_proc hatch nd; hp="${PROC_PID}"
    start_proc hatch-execd nd; hep="${PROC_PID}"
    run_np prepare; expect_rc 0; expect_phase prepared
    expect_out "procs_unreadable .*${hp}:hatch"
    run_np cleanup; expect_rc 0; expect_phase aborted; expect_no_iso; expect_no_daemons
    expect_out "WARNING: .*PID ${hp}（hatch.*preexisting_unreadable"
    expect_out "WARNING: .*PID ${hep}（hatch-execd.*preexisting_unreadable"
    expect_alive "${hp}" "runtime-like process not signalled"; expect_alive "${hep}" "runtime-like process not signalled"
    end_case

    # 開始後に出現した読み取り不能なプロセス（名前はランタイムと同じでも除外しない）: 88。終了を確認できれば再実行で完了
    begin unreadable_new_process || return 0
    start_proc hatch nd; hp="${PROC_PID}"
    run_np prepare; expect_rc 0
    local np rp np_stop
    start_proc hatch nd; np="${PROC_PID}"; np_stop="${PROC_STOP}"
    start_proc hatch; rp="${PROC_PID}"     # 同名だが読み取れる無関係なプロセス
    run_np cleanup; expect_rc 88; expect_phase cleanup_pending; expect_iso; expect_no_daemons
    expect_out "確認できないプロセスがあります: PID ${np}（hatch.*new_unreadable"
    grep -q "PID ${rp}（" "${OUT}" && ng "readable unrelated process reported" || ok "readable same-name process not reported"
    expect_alive "${np}" "new unreadable process not signalled"; expect_alive "${rp}" "same-name process not signalled"
    expect_alive "${hp}" "pre-existing process not signalled"
    run_np status; expect_rc 0; expect_out "参照を確認できない: ${np}:new_unreadable"
    # cleanup_pending からの再実行: 残っている間は 88、自分で終了すれば完了
    run_np cleanup; expect_rc 88; expect_iso
    stop_proc "${np_stop}"; expect_dead "${np}" "exited by itself"
    run_np cleanup; expect_rc 0; expect_phase aborted; expect_no_iso
    expect_out "PID ${hp}（hatch.*preexisting_unreadable"
    expect_alive "${hp}" "pre-existing process not signalled"; expect_alive "${rp}" "same-name process not signalled"
    end_case

    # PID 再利用・属性の変化・開始前は読めた項目: 開始前の記録と照合して削除しない
    begin unreadable_baseline_mismatch || return 0
    start_proc hatch nd; hp="${PROC_PID}"
    run_np prepare; expect_rc 0
    local bl; bl="$(state_val iso_dir)/baseline.json"
    cp -p "${bl}" "${CASE_DIR}/baseline.orig"
    edit_baseline() {
        python3 -I - "${bl}" "${hp}" "$1" <<'EOF'
import json, os, sys
path, pid, what = sys.argv[1], int(sys.argv[2]), sys.argv[3]
d = json.load(open(path))
for p in d["procs"]:
    if p["pid"] == pid:
        if what == "starttime": p["starttime"] += 1
        if what == "comm": p["comm"] = "other"
        if what == "readable": p["unreadable"] = []
        if what == "drop": d["procs"].remove(p); break
tmp = path + ".t"
with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f: json.dump(d, f)
os.replace(tmp, path)
EOF
    }
    edit_baseline starttime
    run_np cleanup; expect_rc 88; expect_out "PID ${hp}（hatch.*pid_reused"; expect_iso; expect_no_daemons
    cp -p "${CASE_DIR}/baseline.orig" "${bl}"; edit_baseline comm
    run_np cleanup; expect_rc 88; expect_out "PID ${hp}（hatch.*changed"
    cp -p "${CASE_DIR}/baseline.orig" "${bl}"; edit_baseline readable
    run_np cleanup; expect_rc 88; expect_out "PID ${hp}（hatch.*became_unreadable"
    cp -p "${CASE_DIR}/baseline.orig" "${bl}"; edit_baseline drop
    run_np cleanup; expect_rc 88; expect_out "PID ${hp}（hatch.*new_unreadable"
    expect_alive "${hp}" "not signalled"
    cp -p "${CASE_DIR}/baseline.orig" "${bl}"
    run_np cleanup; expect_rc 0; expect_no_iso; expect_out "PID ${hp}（hatch.*preexisting_unreadable"
    end_case

    # 旧形式の baseline（procs がない）: 読み取れないプロセスがあれば 88（手動確認を案内）
    begin legacy_baseline || return 0
    start_proc hatch nd; hp="${PROC_PID}"
    run_np prepare; expect_rc 0
    bl="$(state_val iso_dir)/baseline.json"
    python3 -I - "${bl}" <<'EOF'
import json, os, sys
path = sys.argv[1]
d = json.load(open(path)); d.pop("procs"); d.pop("procs_format")
tmp = path + ".t"
with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f: json.dump(d, f)
os.replace(tmp, path)
EOF
    run_np cleanup; expect_rc 88; expect_phase cleanup_pending; expect_iso; expect_no_daemons
    expect_out "PID ${hp}（hatch.*legacy_baseline"; expect_out '旧形式のセッション'
    expect_alive "${hp}" "not signalled"
    run_np status; expect_rc 0; expect_out '開始前の記録: legacy'
    run_np cleanup; expect_rc 88; expect_iso
    end_case

    # 開始前から存在し、実際に隔離ディレクトリを参照するプロセス（読み取れる）: 削除しない
    begin preexisting_real_ref || return 0
    start_proc ccm-user chdir="${CASE_DIR}/cdpath"; rp="${PROC_PID}"
    prepare_ok || { end_case; return; }
    state_val iso_dir >"${CASE_DIR}/cdpath"
    wait_file "${PROC_STOP}.moved" 50 || ng "did not chdir"
    run cleanup; expect_rc 88; expect_iso; expect_no_daemons
    expect_out "参照しているプロセスがあります: PID ${rp}（ccm-user.*cwd"
    expect_alive "${rp}" "referencing process not signalled"
    stop_proc "${PROC_STOP}"; expect_dead "${rp}" "exited by itself"
    run cleanup; expect_rc 0; expect_no_iso
    end_case

    # cleanup の呼び出し元（読み取れない祖先）: 警告として扱う
    begin invoker_unreadable || return 0
    run_np prepare; expect_rc 0
    RUN_N=$((RUN_N + 1)); OUT="${CASE_DIR}/out.${RUN_N}.invoker"
    env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" "${NOPTRACE[@]}" python3 -I -c '
import ctypes, subprocess, sys
ctypes.CDLL(None).prctl(15, b"ccm-invoker", 0, 0, 0); ctypes.CDLL(None).prctl(4, 0, 0, 0, 0)
sys.exit(subprocess.call(["bash", sys.argv[1], "cleanup"]))' "${SCRIPT}" >"${OUT}" 2>&1
    RC=$?
    expect_rc 0; expect_no_iso; expect_out "WARNING: .*（ccm-invoker.*invoker_unreadable"
    end_case

    # 直接の確認（classify_iso_refs）: 追跡対象・監視プロセスの読み取り不能、走査中の終了
    begin unreadable_classify_direct || return 0
    local tp ep
    start_proc ccm-tracked nd; tp="${PROC_PID}"
    start_proc ccm-exiting nd; ep="${PROC_PID}"
    "${NOPTRACE[@]}" python3 -I - "${LIB}" "${tp}" "${ep}" "${PROC_STOP}" >"${CASE_DIR}/direct.out" 2>&1 <<'EOF'
import importlib.util, os, sys, time
spec = importlib.util.spec_from_file_location("ls", sys.argv[1]); L = importlib.util.module_from_spec(spec); spec.loader.exec_module(L)
tp, ep, stop = int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
boot = open("/proc/sys/kernel/random/boot_id").read().strip()
tst = L.read_stat(tp)["starttime"]
procs = L.baseline_procs()
base = {"boot_id": boot, "procs_format": L.BASELINE_PROCS_FORMAT, "procs": procs}
iso = "/nonexistent-iso"
# 追跡対象（PID・starttime が追跡記録と一致）の読み取り不能
r = L.classify_iso_refs(iso, boot, base, [{"pid": tp, "starttime": tst}], 0, 0)
print("tracked", [x[3] for x in r["unverified"] if x[0] == tp])
# 監視プロセスとして記録されたものの読み取り不能
r = L.classify_iso_refs(iso, boot, base, [], tp, tst)
print("supervisor", [x[3] for x in r["unverified"] if x[0] == tp])
# 走査中の終了: 参照の確認の直後に終了したものは、再確認で除く
orig = L.probe_refs
def probe(pid, iso_):
    res = orig(pid, iso_)
    if pid == ep:
        open(stop, "w").close()
        for _ in range(100):
            try:
                st = L.read_stat(ep)
            except L.Unreadable:
                st = None
            if st is None or st["state"] in ("Z", "X"):
                break
            time.sleep(0.05)
    return res
L.probe_refs = probe
r = L.classify_iso_refs(iso, boot, {"boot_id": boot, "procs_format": 1, "procs": []}, [], 0, 0)
print("exited", r["exited"] >= 1, ep in [x[0] for x in r["unverified"] + r["warn"] + r["ref"]])
EOF
    grep -q "^tracked \['tracked_unreadable'\]" "${CASE_DIR}/direct.out" && ok "tracked process unreadable -> unverified" || ng "$(cat "${CASE_DIR}/direct.out")"
    grep -q "^supervisor \['supervisor_unreadable'\]" "${CASE_DIR}/direct.out" && ok "supervisor unreadable -> unverified" || ng "supervisor"
    grep -q "^exited True False" "${CASE_DIR}/direct.out" && ok "exited during scan -> not reported" || ng "exited"
    expect_alive "${tp}" "not signalled"
    end_case
}

t_help_and_args
t_static
t_prepare_normal
t_packages_missing
t_apt_lock_wait
t_apt_installed_while_waiting
t_apt_lock_timeout
t_apt_contention
t_apt_failures
t_double_start
t_process_check
t_start_failures
t_isolation_failures
t_interrupt
t_supervisor_killed
t_pid_reuse
t_helper_failures
t_term_ignored
t_unresponsive_supervisor
t_lifetime
t_existing_bus_keyring
t_state_files
t_boot_mismatch
t_secrets
t_tracked_records
t_not_started
t_stop_tracked_failures
t_untrackable
t_unreadable

echo
echo "passed: ${PASSED}, failed: ${FAILED}"
(( FAILED == 0 )) || { printf 'failed: %s\n' "${FAILED_NAMES[@]}"; echo "work dir: ${WORK}"; exit 1; }
rm -rf "${WORK}"
exit 0
