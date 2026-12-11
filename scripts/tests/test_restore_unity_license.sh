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
    make_unity_stubs
}

# Unity CLI・unity-run のスタブ（実際の Unity アカウント・ライセンスには接続しない）。
#   R/stub/mode.<コマンド>（auth-login・license-activate・license-status）の先頭行で動作を決める（呼び出しごとに 1 行消費）
#   R/stub/approve があれば、auth login はユーザーのサインインが完了したものとして終了する
TEST_URL_SECRET="TESTSECRETcodechallenge0123456789abcdefABCDEF"
TEST_TOKEN_SECRET="TESTTOKENeyJhbGciOiJIUzI1NiJ9xyzxyzxyz0123456789"
make_unity_stubs() {
    mkdir -p "${R}/home/hatch/bin"
    {
        printf '#!/bin/bash\n'
        printf 'URL="https://login.example.invalid/authorize?client_id=cc&code_challenge=%s&state=st4te"\n' "${TEST_URL_SECRET}"
        printf 'TOKEN="%s"\n' "${TEST_TOKEN_SECRET}"
        cat <<'STUB'
R="$(cd "$(dirname "$0")/../../.." && pwd)"
S="$R/stub"
# 待機に sleep を使わない（待機のたびに子プロセスを作ると、監視プロセスの追跡記録が増え続けるため）
exec {SNZ}<> <(:)
snooze() { read -r -t "$1" -u "${SNZ}" _ || true; }
spawn_broker() {
    # broker-nondumpable があれば、dumpable でない（PR_SET_DUMPABLE=0）ブローカーを起動する（nd_broker.py）
    if [[ -e "$S/broker-nondumpable" ]]; then
        ( setsid python3 -I "$(dirname "$0")/nd_broker.py" --internal-auth-broker-serve "$S" </dev/null >/dev/null 2>&1 & )
    else
        ( setsid "$0" --internal-auth-broker-serve </dev/null >/dev/null 2>&1 & )
    fi
}
if [[ "${1:-}" == --internal-auth-broker-serve ]]; then
    echo "$$" >>"$S/broker-pids"
    broker_term() {
        echo "broker-term $$" >>"$S/cli-term"
        # 終了の直前に代わりのブローカーを 1 回だけ起動する（ブローカーの再生成）
        if [[ -e "$S/broker-respawn-once" ]]; then rm -f "$S/broker-respawn-once"; spawn_broker; echo "broker-respawn $$" >>"$S/cli-term"; fi
        exit 0
    }
    if [[ -e "$S/broker-ignore-term" ]]; then trap '' TERM; else trap broker_term TERM; fi
    [[ -e "$S/broker-pipe" ]] && echo "broker started"
    while :; do snooze 0.2; [[ -e "$S/broker-pipe" ]] && echo "broker heartbeat $RANDOM"; done
fi
if [[ "${1:-}" == --helper ]]; then
    echo "$$" >>"$S/helper-pids"
    trap 'exit 0' TERM
    while :; do snooze 0.2; done
fi
key="${1:-}-${2:-}"
printf '%s\n' "$*" >>"$S/cli-calls"
{ echo "call $*"; echo "HOME=${HOME:-}"; echo "DBUS=${DBUS_SESSION_BUS_ADDRESS:-}"; echo "XDG_DATA_HOME=${XDG_DATA_HOME:-}"; echo "XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-}"; echo "ppid=$PPID"; } >>"$S/cli-env"
echo "$key $$" >>"$S/cli-pids"
mode=ok
if [[ -s "$S/mode.$key" ]]; then mode="$(head -n 1 "$S/mode.$key")"; sed -i '1d' "$S/mode.$key"; fi
on_term() {
    echo "term $key $$" >>"$S/cli-term"
    # CLI の終了処理の中でブローカーを起動する（CLI の停止後にブローカーが再生成される場合）
    if [[ -e "$S/cli-spawn-broker-on-term" ]]; then spawn_broker; echo "cli-respawn $$" >>"$S/cli-term"; fi
    exit 143
}
trap on_term TERM
forever() { while :; do snooze 0.1; done; }
wait_approve() { while [[ ! -e "$S/approve" ]]; do snooze 0.1; done; }
case "$key" in
auth-login)
    case "$mode" in
        ignore-term) trap '' TERM; echo "Open: $URL"; forever ;;
        nourl-fail) echo "Error: network unreachable"; exit 2 ;;
        nourl-hang) echo "Starting sign-in"; forever ;;
        nourl-ignore-term) trap '' TERM; echo "Starting sign-in"; forever ;;
        hang) echo "Visit $URL"; forever ;;
        hang-broker) echo "Visit $URL"; spawn_broker; forever ;;
        hang-broker-ignore-term) echo "Visit $URL"; spawn_broker; trap '' TERM; forever ;;   # 無視の設定をブローカーに引き継がない
    esac
    echo "Opening the browser for sign-in"
    echo "If the browser does not open, visit: $URL"
    echo "debug access_token=$TOKEN"
    # ログイン中に子孫を起動する（二重 fork + setsid。監視プロセスが引き取って追跡する）
    ( setsid "$0" --helper </dev/null >/dev/null 2>&1 & )
    wait_approve
    case "$mode" in
        fail) echo "Error: authentication failed"; exit 3 ;;
        ok-broker) spawn_broker ;;
        ok-broker-pipe) touch "$S/broker-pipe"; ( setsid "$0" --internal-auth-broker-serve </dev/null 2>/dev/null & ) ;;
    esac
    echo "Logged in successfully as tester@example.invalid"
    echo "Login succeeded"
    exit 0 ;;
license-activate)
    case "$mode" in
        ok-broker) spawn_broker; snooze 0.5 ;;   # 有効化の途中で認証ブローカーを起動する（Muse の実測と同じ）
        fail) echo "Error: Maximum number of activations reached for this license"; exit 1 ;;
        hang) echo "Activating license"; forever ;;
    esac
    echo "License activated successfully"
    exit 0 ;;
license-status)
    case "$mode" in
        mismatch) echo "No valid license found"; exit 0 ;;
        notassigned) echo "License: Unity Personal"; echo "Status: Not Assigned"; exit 0 ;;
        fail) echo "Error: could not reach licensing server"; exit 1 ;;
        hang) forever ;;
    esac
    echo "License: Unity Personal"
    echo "Status: Assigned"
    exit 0 ;;
*) echo "unexpected command"; exit 64 ;;
esac
STUB
    } >"${R}/home/hatch/bin/unity-cli"
    cat >"${R}/home/hatch/bin/unity-run" <<'STUB'
#!/bin/bash
R="$(cd "$(dirname "$0")/../../.." && pwd)"
S="$R/stub"
{ echo "args $*"; echo "DBUS=${DBUS_SESSION_BUS_ADDRESS:-}"; echo "KEYRING=${GNOME_KEYRING_CONTROL:-}"; } >>"$S/unity-calls"
log=""; prev=""
for a in "$@"; do [[ "$prev" == -logFile ]] && log="$a"; prev="$a"; done
mode=valid; [[ -s "$S/unity-mode" ]] && mode="$(cat "$S/unity-mode")"
case "$mode" in
    valid) echo "Unity Editor batch mode; exiting" >"$log"; exit 0 ;;
    invalid) echo "No valid Unity Editor license found" >"$log"; exit 198 ;;
    undeterminable) echo "Crash in something" >"$log"; exit 1 ;;
esac
STUB
    chmod +x "${R}/home/hatch/bin/unity-cli" "${R}/home/hatch/bin/unity-run"
    # dumpable でない認証ブローカーのスタブ（Muse の実測: exe・cwd・root・environ が EACCES、stat・status・comm・
    # cmdline は読める）。python3 -I nd_broker.py --internal-auth-broker-serve STUBDIR
    #   既定: PR_SET_DUMPABLE=0 にしてから fork し、子（生まれた時点から dumpable でない。fork は dumpable を引き継ぐ）が
    #         ブローカーとして動く。親は直ちに終了する（二重 fork。子は監視プロセスが subreaper として引き取る）
    #   STUBDIR/broker-nd-late があれば fork せず、1 秒後に PR_SET_DUMPABLE=0 にする（記録の後に読めなくなる）
    #   STUBDIR/broker-ignore-term があれば SIGTERM を無視する。broker-respawn-once があれば終了の直前に代わりを起動する
    cat >"${R}/home/hatch/bin/nd_broker.py" <<'STUB'
import ctypes, os, signal, subprocess, sys, time
flag, S = sys.argv[1], sys.argv[2]
late = os.path.exists(os.path.join(S, "broker-nd-late"))
libc = ctypes.CDLL(None, use_errno=True)
def nondumpable():
    if libc.prctl(4, 0, 0, 0, 0) != 0:          # PR_SET_DUMPABLE
        sys.exit(70)
def note(name, text):
    with open(os.path.join(S, name), "a") as fp:
        fp.write(text + "\n")
if not late:
    nondumpable()
    if os.fork() != 0:
        os._exit(0)
me = os.getpid()
note("broker-pids", str(me)); note("nd-broker-pids", str(me))
def on_term(_s, _f):
    note("cli-term", "broker-term %d" % me)
    if os.path.exists(os.path.join(S, "broker-respawn-once")):
        os.unlink(os.path.join(S, "broker-respawn-once"))
        subprocess.Popen([sys.executable, "-I", os.path.abspath(__file__), flag, S], start_new_session=True,
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        note("cli-term", "broker-respawn %d" % me)
    os._exit(0)
signal.signal(signal.SIGTERM, signal.SIG_IGN if os.path.exists(os.path.join(S, "broker-ignore-term")) else on_term)
if late:
    time.sleep(1.0)
    nondumpable()
    note("nd-late-done", str(me))
while True:
    time.sleep(0.2)
STUB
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

# 追跡記録に ROLE の記録として PID があるか（同じ役割の記録が複数ある場合も見る。ブローカーのスタブの
# プロセス置換 <(:) のように、引数を引き継いだ短命な子も broker として記録され得るため）
tracked_has() {
    local iso; iso="$(state_val iso_dir)"
    awk -F'\t' -v role="$1" -v pid="$2" '
        { v[$1] = $2 }
        END { for (k in v) if (k ~ /^proc\.[0-9]+\.role$/ && v[k] == role) { split(k, a, "."); if (v["proc." a[2] ".pid"] == pid) found = 1 }
              exit !found }' "${iso}/supervisor/tracked" 2>/dev/null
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
    run --help; expect_rc 0; expect_out 'prepare'; expect_out 'cleanup'; expect_out 'login --user-ready'
    local s
    for s in login-wait activate verify; do
        run "${s}" extra; expect_rc 2
    done
    run login --bogus; expect_rc 2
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
    # Unity CLI はスクリプトから直接起動しない（監視プロセスの直接の子としてだけ起動する）
    #   （監視プロセスへの引数 --unity-cli と、存在確認の -x は除く）
    grep -nE '"\$\{UNITY_CLI(_BIN)?\}"? ' "${SCRIPT}" | grep -v ':[0-9]*: *#' \
        | grep -vE -- '(--unity-cli|-x) "\$\{UNITY_CLI\}"' && ng "unity cli invoked by script" || ok "Unity CLI not invoked by the script"
    grep -nE 'logout|license return|"return"' "${SCRIPT}" "${LIB}" | grep -v ':[0-9]*: *#' | grep -v 'auth logout・license return を実行しない' && ng "logout/return used" || ok "no auth logout / license return"
    grep -qE 'subprocess\.Popen\(\[cli\]' "${LIB}" && ok "Unity CLI started by supervisor" || ng "Unity CLI start not found in supervisor"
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

# ============================================================================
# STEP 9-3b-3: login・login-wait・activate・cleanup・verify・run（Unity CLI のスタブ）
# ============================================================================
iso_now() { state_val iso_dir; }
sup_log_file() { printf '%s/supervisor.log' "$(state_val log_dir)"; }
cli_pid_of() { awk -v k="$1" '$1 == k { p = $2 } END { print p }' "${R}/stub/cli-pids" 2>/dev/null; }
cli_calls() { grep -c -- "$1" "${R}/stub/cli-calls" 2>/dev/null || true; }
result_val() { awk -F'\t' -v k="$2" '$1 == k { print $2; exit }' "$(iso_now)/supervisor/$1" 2>/dev/null; }
wait_cli() { local i; for (( i = 0; i < ${2:-100}; i++ )); do [[ -n "$(cli_pid_of "$1")" ]] && return 0; sleep 0.1; done; return 1; }
fast_env() {
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_FAST_POLL=1 CC_MUSE_RESTORE_TEST_JOB_RESPONSE=10 "$@")
}
# サインイン済み（logged_in）まで進める
login_ok() {
    touch "${R}/stub/approve"
    run login --user-ready
    [[ "${RC}" == 0 ]] || { ng "login failed (${RC})"; sed 's/^/      | /' "${OUT}" | tail -20; return 1; }
    return 0
}
# activated まで進める
activate_ok() {
    run activate
    [[ "${RC}" == 0 ]] || { ng "activate failed (${RC})"; sed 's/^/      | /' "${OUT}" | tail -20; return 1; }
    return 0
}
# URL・トークン（テスト用の値）がファイル・プロセスの引数・環境変数に現れないこと（端末への出力だけは除く）
check_no_secret() {
    local where="$1" hit=0 p pat="${CASE_DIR}/secret.pat"
    printf '%s\n%s\n' "${TEST_URL_SECRET}" "${TEST_TOKEN_SECRET}" >"${pat}"
    if grep -rlF -f "${pat}" "${R}" 2>/dev/null | grep -v "/stub/\|/home/hatch/bin/unity-cli$"; then hit=1; fi
    for p in /proc/[0-9]*; do
        [[ "${p#/proc/}" == "${BASHPID}" ]] && continue
        { tr '\0' '\n' <"${p}/cmdline"; } 2>/dev/null | grep -qF -f "${pat}" && { hit=1; echo "    hit cmdline ${p}"; }
        { tr '\0' '\n' <"${p}/environ"; } 2>/dev/null | grep -qF -f "${pat}" && { hit=1; echo "    hit environ ${p}"; }
    done
    (( hit == 0 )) && ok "no URL/token in files, args, environ (${where})" || ng "URL/token leaked (${where})"
}

t_login_preconditions() {
    begin login_preconditions || return 0
    run login --user-ready; expect_rc 80; expect_out 'prepare を実行してください'
    run login-wait; expect_rc 80
    run activate; expect_rc 80
    run verify; expect_rc 80
    prepare_ok || { end_case; return; }
    run login; expect_rc 84; expect_out '--user-ready が必要'
    expect_phase prepared
    [[ ! -e "${R}/stub/cli-calls" ]] && ok "Unity CLI not started without --user-ready" || ng "CLI started"
    run login-wait; expect_rc 80; expect_out '完了待ちではありません'
    run activate; expect_rc 80; expect_out 'サインインの完了が必要'
    run verify; expect_rc 80
    [[ "$(state_val login_attempts)" == 0 ]] && ok "attempts unchanged" || ng "attempts changed"
    # 監視プロセスが Unity CLI の実行に対応していない（以前の版で prepare したセッション）
    local self; self="$(iso_now)/supervisor/self"
    kill -STOP "$(state_val supervisor_pid)"
    edit_kv "${self}" jobs ""
    run login --user-ready; expect_rc 80; expect_out 'Unity CLI の実行に対応していません'
    kill -CONT "$(state_val supervisor_pid)"
    run cleanup; expect_rc 0; expect_phase aborted
    end_case
}

t_login_detach_wait() {
    begin login_detach_wait || return 0
    fast_env
    mkdir -p "${CASE_DIR}/home"
    EXTRA_ENV+=(HOME="${CASE_DIR}/home" DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent/existing-bus XDG_DATA_HOME=/nonexistent/xdg)
    prepare_ok || { end_case; return; }
    local sup iso; sup="$(state_val supervisor_pid)"; iso="$(iso_now)"
    run login --user-ready --detach; expect_rc 0
    expect_out "https://login.example.invalid/authorize"
    expect_phase login_started
    [[ "$(state_val login_attempts)" == 1 ]] && ok "attempt 1 recorded" || ng "attempts=$(state_val login_attempts)"
    [[ ! -e "${iso}/login/url" ]] && ok "URL file removed after display" || ng "URL file remains"
    local cli; cli="$(cli_pid_of auth-login)"
    expect_alive "${cli}" "Unity CLI keeps running after --detach"
    expect_alive "${sup}" "supervisor keeps running after --detach"
    [[ "$(awk '{print $4}' "/proc/${cli}/stat")" == "${sup}" ]] && ok "CLI is a direct child of the supervisor" || ng "CLI parent $(awk '{print $4}' "/proc/${cli}/stat")"
    grep -q "^DBUS=unix:path=${iso}/runtime/bus$" "${R}/stub/cli-env" && ok "CLI uses the private bus" || ng "CLI bus: $(grep ^DBUS "${R}/stub/cli-env")"
    grep -q "^HOME=${CASE_DIR}/home$" "${R}/stub/cli-env" && ok "CLI HOME unchanged" || ng "CLI HOME changed"
    grep -q '^XDG_DATA_HOME=$' "${R}/stub/cli-env" && grep -q '^XDG_RUNTIME_DIR=$' "${R}/stub/cli-env" && ok "CLI gets no XDG_* of the session" || ng "XDG passed to CLI"
    [[ "$(tracked_pid unity-cli)" == "${cli}" ]] && ok "tracked unity-cli pid matches" || ng "tracked unity-cli pid $(tracked_pid unity-cli) != ${cli}"
    # CLI の実行中も、子孫の追跡（二重 fork + setsid した子孫）と結果ファイルの heartbeat が続く
    local hp; wait_file "${R}/stub/helper-pids" 50; hp="$(head -n 1 "${R}/stub/helper-pids")"
    sleep 0.6
    grep -qE "^proc\.[0-9]+\.pid	${hp}$" "${iso}/supervisor/tracked" && ok "descendant (double fork + setsid) tracked during CLI run" || ng "helper ${hp} not tracked"
    [[ "$(awk '{print $4}' "/proc/${hp}/stat")" == "${sup}" ]] && ok "orphaned descendant re-parented to supervisor" || ng "helper parent $(awk '{print $4}' "/proc/${hp}/stat")"
    local h1 h2; h1="$(result_val login-result heartbeat_at)"; sleep 6; h2="$(result_val login-result heartbeat_at)"
    (( h2 > h1 )) && ok "login-result heartbeat updated during CLI run" || ng "login-result heartbeat not updated (${h1} ${h2})"
    [[ "$(result_val login-result state)" == running && "$(result_val login-result url_issued)" == yes ]] && ok "result running, url issued" || ng "result state $(result_val login-result state)"
    [[ "$(stat -c '%a' "${iso}/supervisor/login-result")" == 600 ]] && ok "result file mode 600" || ng "result mode"
    check_no_secret "after login --detach"
    # 別のセッション（setsid）から login-wait。ユーザーのサインインが完了したことを模擬する
    ( sleep 1; touch "${R}/stub/approve" ) &
    CASE_PIDS+=("$!")
    RUN_N=$((RUN_N + 1)); OUT="${CASE_DIR}/out.${RUN_N}.login-wait-setsid"
    setsid -w env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${SCRIPT}" login-wait >"${OUT}" 2>&1; RC=$?
    expect_rc 0; expect_phase logged_in; expect_out 'サインインに成功しました'
    expect_out 'Unity CLI: Login succeeded'
    grep -q 'tester@example' "${OUT}" && ng "e-mail address logged" || ok "e-mail line not logged"
    [[ ! -e "${iso}/login/messages" ]] && ok "messages removed after judgement" || ng "messages remain"
    expect_dead "${cli}" "CLI exited"
    # 確定後の再実行は同じ判定（冪等）
    run login-wait; expect_rc 0; expect_out 'サインインは完了しています'
    run login --user-ready; expect_rc 0; expect_out 'サインイン済み'
    [[ "$(cli_calls 'auth login')" == 1 ]] && ok "auth login called once" || ng "auth login calls $(cli_calls 'auth login')"
    check_no_secret "after login-wait"
    run status; expect_rc 0; expect_out 'サインイン試行 : 1/3'; expect_out 'Unity CLI（login）: exited 1 0'
    run cleanup; expect_rc 0; expect_phase aborted
    expect_dead "${hp}" "descendant stopped by cleanup"
    expect_dead "${sup}" supervisor; expect_no_iso; expect_no_daemons
    check_no_secret "after cleanup"
    end_case
}

t_login_nodetach() {
    begin login_nodetach || return 0
    fast_env
    prepare_ok || { end_case; return; }
    touch "${R}/stub/approve"
    run login --user-ready; expect_rc 0; expect_phase logged_in
    expect_out 'https://login.example.invalid/'; expect_out 'サインインに成功しました'
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso
    end_case
}

t_login_fail() {
    begin login_fail || return 0
    fast_env
    prepare_ok || { end_case; return; }
    echo fail >"${R}/stub/mode.auth-login"
    run login --user-ready --detach; expect_rc 0
    touch "${R}/stub/approve"
    run login-wait; expect_rc 84; expect_phase prepared; expect_out '終了コード 3'
    expect_out 'Unity CLI: Error: authentication failed'
    local st1; st1="$(cat "$(state_file)")"
    run login-wait; expect_rc 84; expect_out '失敗と判定済み'
    [[ "$(cat "$(state_file)")" == "${st1}" ]] && ok "re-run of login-wait does not change state" || ng "state changed"
    [[ "$(cli_calls 'auth login')" == 1 ]] && ok "no automatic retry" || ng "auth login calls $(cli_calls 'auth login')"
    run cleanup; expect_rc 0; expect_phase aborted
    end_case
}

t_login_no_url() {
    begin login_no_url || return 0
    fast_env CC_MUSE_RESTORE_TEST_URL_TIMEOUT=2
    prepare_ok || { end_case; return; }
    printf '%s\n' nourl-fail nourl-hang >"${R}/stub/mode.auth-login"
    run login --user-ready --detach; expect_rc 84; expect_phase prepared; expect_out 'URL を出力せずに終了'
    expect_out 'Unity CLI: Error: network unreachable'
    run login --user-ready --detach; expect_rc 84; expect_phase prepared; expect_out '2 秒以内に URL を出力しませんでした'
    local cli; cli="$(cli_pid_of auth-login)"
    expect_dead "${cli}" "CLI stopped after URL timeout"
    grep -q "term auth-login ${cli}" "${R}/stub/cli-term" && ok "SIGTERM sent to CLI on URL timeout" || ng "no SIGTERM on URL timeout"
    [[ "$(state_val login_attempts)" == 2 ]] && ok "attempts=2" || ng "attempts=$(state_val login_attempts)"
    grep -q 'reason	url_timeout' "$(iso_now)/supervisor/login-result" && ok "result reason url_timeout" || ng "result reason $(result_val login-result reason)"
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso
    end_case
}

t_login_timeout_limit() {
    begin login_timeout_limit || return 0
    fast_env CC_MUSE_RESTORE_TEST_LOGIN_TIMEOUT=3 CC_MUSE_RESTORE_TEST_LOGIN_GRACE=5
    prepare_ok || { end_case; return; }
    echo hang >"${R}/stub/mode.auth-login"
    run login --user-ready --detach; expect_rc 0
    local cli; cli="$(cli_pid_of auth-login)"
    run login-wait; expect_rc 84; expect_phase prepared; expect_out 'timed_out'
    grep -q "term auth-login ${cli}" "${R}/stub/cli-term" && ok "supervisor sent SIGTERM at the deadline" || ng "no SIGTERM at deadline"
    expect_dead "${cli}" "CLI stopped at deadline"
    [[ "$(result_val login-result reason)" == login_timeout ]] && ok "reason login_timeout" || ng "reason $(result_val login-result reason)"
    # 試行回数の上限（3 回）
    edit_kv "$(state_file)" login_attempts 3
    run login --user-ready; expect_rc 84; expect_out '上限（3 回）'
    [[ "$(cli_calls 'auth login')" == 1 ]] && ok "CLI not started beyond the limit" || ng "auth login calls $(cli_calls 'auth login')"
    run cleanup; expect_rc 0; expect_phase aborted
    end_case
}

t_login_term_ignored() {
    begin login_term_ignored || return 0
    fast_env CC_MUSE_RESTORE_TEST_LOGIN_TIMEOUT=2 CC_MUSE_RESTORE_TEST_LOGIN_GRACE=8
    prepare_ok || { end_case; return; }
    echo ignore-term >"${R}/stub/mode.auth-login"
    run login --user-ready --detach; expect_rc 0
    local cli2; cli2="$(cli_pid_of auth-login)"
    # SIGTERM を送っただけ（CLI が終了していない）では prepared に戻さない: 結果不明（89）、login_started のまま
    run login-wait; expect_rc 89; expect_phase login_started; expect_out 'SIGTERM の後も終了していません'
    expect_out '結果不明として扱います'
    [[ "$(state_val reason)" == login_timed_out_cli_not_exited ]] && ok "reason recorded" || ng "reason $(state_val reason)"
    expect_alive "${cli2}" "CLI ignoring SIGTERM is not killed (no SIGKILL)"
    # 結果不明の間は追加の login を受け付けない（CLI も起動しない）
    local calls; calls="$(cli_calls "auth login")"
    run login --user-ready --detach; expect_rc 80; expect_out '追加の login は受け付けません'
    [[ "$(cli_calls "auth login")" == "${calls}" ]] && ok "no additional CLI started" || ng "additional CLI started"
    run login-wait; expect_rc 89; expect_phase login_started
    # （テストの外部操作で）CLI が終了すると、監視プロセスが終了を記録し、login-wait の再実行で試行の完了を確認できる
    kill -KILL "${cli2}"
    local i; for (( i = 0; i < 80; i++ )); do [[ "$(result_val login-result cli_exited)" == yes ]] && break; sleep 0.1; done
    [[ "$(result_val login-result cli_exited)" == yes ]] && ok "supervisor recorded CLI exit later" || ng "cli_exited not updated"
    run login-wait; expect_rc 84; expect_phase prepared
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso; expect_no_daemons
    end_case
}

# 結果不明（SIGTERM で終了しない CLI）のまま cleanup: CLI を止められなければ 88、SIGKILL は送らない
t_login_unknown_cleanup() {
    begin login_unknown_cleanup || return 0
    fast_env CC_MUSE_RESTORE_TEST_LOGIN_TIMEOUT=2 CC_MUSE_RESTORE_TEST_LOGIN_GRACE=8
    prepare_ok || { end_case; return; }
    echo ignore-term >"${R}/stub/mode.auth-login"
    run login --user-ready --detach; expect_rc 0
    local cli2; cli2="$(cli_pid_of auth-login)"
    run login-wait; expect_rc 89; expect_phase login_started
    run cleanup; expect_rc 88; expect_phase cleanup_pending; expect_iso
    expect_alive "${cli2}" "CLI still alive after cleanup (no SIGKILL)"
    run login --user-ready --detach; expect_rc 80
    kill -KILL "${cli2}"; sleep 0.3
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso; expect_no_daemons
    end_case
}

t_login_wait_interrupt() {
    begin login_wait_interrupt || return 0
    fast_env
    prepare_ok || { end_case; return; }
    run login --user-ready --detach; expect_rc 0
    local cli sup; cli="$(cli_pid_of auth-login)"; sup="$(state_val supervisor_pid)"
    python3 -I -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
        env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${SCRIPT}" login-wait >"${CASE_DIR}/out.bg" 2>&1 &
    local job=$!
    sleep 1.5
    kill -INT "${job}"; wait "${job}"; RC=$?; OUT="${CASE_DIR}/out.bg"
    expect_rc 130; expect_phase login_started
    expect_alive "${cli}" "CLI keeps running after login-wait interrupt"
    expect_alive "${sup}" "supervisor keeps running after login-wait interrupt"
    [[ ! -e "${R}/stub/cli-term" ]] && ok "no signal sent to CLI" || ng "CLI signalled"
    touch "${R}/stub/approve"
    run login-wait; expect_rc 0; expect_phase logged_in
    run cleanup; expect_rc 0
    end_case
}

t_login_interrupt_before_url() {
    begin login_interrupt_before_url || return 0
    fast_env CC_MUSE_RESTORE_TEST_URL_TIMEOUT=60
    prepare_ok || { end_case; return; }
    echo nourl-hang >"${R}/stub/mode.auth-login"
    python3 -I -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
        env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${SCRIPT}" login --user-ready >"${CASE_DIR}/out.bg2" 2>&1 &
    local job2=$!
    wait_cli auth-login 100 || ng "CLI not started"
    local cli2; cli2="$(cli_pid_of auth-login)"
    kill -INT "${job2}"; wait "${job2}"; RC=$?; OUT="${CASE_DIR}/out.bg2"
    expect_rc 130; expect_phase prepared
    [[ "$(state_val reason)" == login_interrupted ]] && ok "reason login_interrupted" || ng "reason $(state_val reason)"
    expect_dead "${cli2}" "CLI stopped on interrupt before URL"
    grep -q "term auth-login ${cli2}" "${R}/stub/cli-term" && ok "CLI received SIGTERM via supervisor" || ng "no SIGTERM"
    expect_alive "$(state_val supervisor_pid)" "supervisor alive"
    run cleanup; expect_rc 0; expect_phase aborted
    end_case
}

t_login_result_files() {
    begin login_result_files || return 0
    fast_env
    prepare_ok || { end_case; return; }
    run login --user-ready --detach; expect_rc 0
    local sup iso f; sup="$(state_val supervisor_pid)"; iso="$(iso_now)"; f="${iso}/supervisor/login-result"
    cp -p "${f}" "${CASE_DIR}/result.orig"
    kill -STOP "${sup}"    # 監視プロセスが結果ファイルを書き直さないようにする（生存はしている）
    rm -f "${f}"
    run login-wait; expect_rc 89; expect_phase login_started; expect_out '結果ファイルがありません'
    printf 'garbage\n' >"${f}"; chmod 600 "${f}"
    run login-wait; expect_rc 89; expect_out '形式が不正'
    cp -p "${CASE_DIR}/result.orig" "${f}"; chmod 644 "${f}"
    run login-wait; expect_rc 89; expect_out '所有者・権限'
    cp -p "${CASE_DIR}/result.orig" "${f}"; edit_kv "${f}" session_id 0123456789abcdef0123
    run login-wait; expect_rc 89; expect_out 'セッション ID・boot_id が一致しません'
    cp -p "${CASE_DIR}/result.orig" "${f}"; edit_kv "${f}" boot_id 00000000-0000-0000-0000-000000000000
    run login-wait; expect_rc 89; expect_out 'セッション ID・boot_id が一致しません'
    # 以前の試行の結果（成功）を誤用しない
    cp -p "${CASE_DIR}/result.orig" "${f}"; edit_kv "${f}" attempt 0; edit_kv "${f}" state exited; edit_kv "${f}" exit_code 0
    run login-wait; expect_rc 89; expect_out '以前の試行の結果は使いません'; expect_phase login_started
    cp -p "${CASE_DIR}/result.orig" "${f}"; edit_kv "${f}" request_id 0000000000000000; edit_kv "${f}" state exited; edit_kv "${f}" exit_code 0
    run login-wait; expect_rc 89; expect_phase login_started
    cp -p "${CASE_DIR}/result.orig" "${f}"; edit_kv "${f}" supervisor_pid 1
    run login-wait; expect_rc 89; expect_out '監視プロセスが記録と一致しません'
    cp -p "${CASE_DIR}/result.orig" "${f}"
    kill -CONT "${sup}"
    touch "${R}/stub/approve"
    run login-wait; expect_rc 0; expect_phase logged_in
    run cleanup; expect_rc 0
    end_case
}

t_login_heartbeat_stale() {
    begin login_heartbeat_stale || return 0
    fast_env
    prepare_ok || { end_case; return; }
    run login --user-ready --detach; expect_rc 0
    local sup2 iso2; sup2="$(state_val supervisor_pid)"; iso2="$(iso_now)"
    kill -STOP "${sup2}"
    edit_kv "${iso2}/supervisor/heartbeat" heartbeat_at $(( $(date +%s) - 100 ))
    edit_kv "${iso2}/supervisor/login-result" heartbeat_at $(( $(date +%s) - 100 ))
    run login-wait; expect_rc 89; expect_phase login_started; expect_out 'heartbeat'
    kill -CONT "${sup2}"
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_daemons
    end_case
}

t_login_supervisor_killed() {
    begin login_supervisor_killed || return 0
    fast_env
    prepare_ok || { end_case; return; }
    run login --user-ready --detach; expect_rc 0
    local sup cli; sup="$(state_val supervisor_pid)"; cli="$(cli_pid_of auth-login)"
    kill -KILL "${sup}"; sleep 0.5
    run login-wait; expect_rc 89; expect_phase cleanup_pending; expect_out '消失'
    expect_alive "${cli}" "CLI left running (not signalled by login-wait)"
    run status; expect_rc 0; expect_out '後片付けの要否 : yes'
    run cleanup; expect_rc 0; expect_phase aborted
    expect_out '追跡記録に基づいて'
    expect_dead "${cli}" "CLI stopped by cleanup from the tracked record"
    expect_no_iso; expect_no_daemons
    end_case
}

t_cleanup_during_cli() {
    begin cleanup_during_cli || return 0
    fast_env
    prepare_ok || { end_case; return; }
    echo ok-broker >"${R}/stub/mode.auth-login"
    run login --user-ready --detach; expect_rc 0
    local sup cli iso; sup="$(state_val supervisor_pid)"; cli="$(cli_pid_of auth-login)"; iso="$(iso_now)"
    touch "${R}/stub/approve"
    wait_file "${R}/stub/broker-pids" 50 || ng "broker not started"
    local br; br="$(head -n 1 "${R}/stub/broker-pids")"
    sleep 0.6
    tracked_has broker "${br}" && ok "broker (double fork + setsid) tracked as broker" || ng "broker not tracked ($(tracked_pid broker) vs ${br})"
    [[ "$(awk '{print $6}' "/proc/${br}/stat")" == "${br}" ]] && ok "broker has its own session (setsid)" || ng "broker sid"
    [[ "$(awk '{print $4}' "/proc/${br}/stat")" == "${sup}" ]] && ok "broker re-parented to supervisor" || ng "broker parent"
    run login-wait; expect_rc 0; expect_phase logged_in
    expect_alive "${br}" "broker kept after login (stopped only by cleanup)"
    # CLI の実行中（activate がハング）に cleanup
    echo hang >"${R}/stub/mode.license-activate"
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_ACTIVATE_TIMEOUT=60)
    env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" setsid bash "${SCRIPT}" activate >"${CASE_DIR}/out.act" 2>&1 &
    local act=$!; CASE_PIDS+=("${act}")
    wait_cli license-activate 100 || ng "activate CLI not started"
    local acli; acli="$(cli_pid_of license-activate)"
    # activate の実行中はロックを保持しているため、cleanup はロック待ちにせず 80 で拒否される
    run cleanup; expect_rc 80
    kill -TERM "${act}" 2>/dev/null; wait "${act}" 2>/dev/null
    expect_dead "${acli}" "activate CLI stopped when activate was interrupted"
    run cleanup; expect_rc 0; expect_phase aborted
    expect_dead "${br}" broker; expect_dead "${sup}" supervisor; expect_no_iso; expect_no_daemons
    grep -q "broker-term ${br}" "${R}/stub/cli-term" && ok "broker received SIGTERM" || ng "broker not signalled"
    local slog; slog="$(sup_log_file)"
    awk '/stop: start/{ on = 1 } on && /SIGTERM -> /{ for (i = 1; i <= NF; i++) if ($i ~ /^role=/) print $i }' "${slog}" | tr '\n' ' ' >"${CASE_DIR}/stop-order"
    grep -qE '^role=broker .*role=dbus-daemon' "${CASE_DIR}/stop-order" && ok "stop order: broker first, D-Bus last ($(cat "${CASE_DIR}/stop-order"))" || ng "stop order $(cat "${CASE_DIR}/stop-order")"
    grep -q 'SIGKILL\b.*sent\|kill -9' "${slog}" && ng "SIGKILL in log" || ok "no SIGKILL"
    end_case
}

t_cleanup_during_login_cli() {
    begin cleanup_during_login_cli || return 0
    fast_env
    prepare_ok || { end_case; return; }
    run login --user-ready --detach; expect_rc 0
    local sup2 cli2; sup2="$(state_val supervisor_pid)"; cli2="$(cli_pid_of auth-login)"
    run cleanup; expect_rc 0; expect_phase aborted
    expect_dead "${cli2}" "running auth login stopped by cleanup"
    grep -q "term auth-login ${cli2}" "${R}/stub/cli-term" && ok "CLI received SIGTERM" || ng "CLI not signalled"
    expect_dead "${sup2}" supervisor; expect_no_iso; expect_no_daemons
    end_case
}

t_cleanup_broker_term_ignored() {
    begin cleanup_broker_term_ignored || return 0
    fast_env
    prepare_ok || { end_case; return; }
    echo ok-broker >"${R}/stub/mode.auth-login"
    touch "${R}/stub/broker-ignore-term"
    login_ok || { end_case; return; }
    wait_file "${R}/stub/broker-pids" 50
    local br3; br3="$(head -n 1 "${R}/stub/broker-pids")"
    sleep 0.5
    run cleanup; expect_rc 88; expect_phase cleanup_pending; expect_iso
    expect_alive "${br3}" "broker ignoring SIGTERM is not killed"
    kill -KILL "${br3}"; sleep 0.3
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso
    end_case
}

# 出力パイプを保持したまま出力を続けるブローカーがいても、監視プロセスは止まらない（読み捨てる）
t_broker_holds_pipe() {
    begin broker_holds_pipe || return 0
    fast_env
    prepare_ok || { end_case; return; }
    echo ok-broker-pipe >"${R}/stub/mode.auth-login"
    login_ok || { end_case; return; }
    wait_file "${R}/stub/broker-pids" 50
    local br sup hb1 hb2; br="$(head -n 1 "${R}/stub/broker-pids")"; sup="$(state_val supervisor_pid)"
    hb1="$(awk -F'\t' '$1=="heartbeat_at"{print $2}' "$(iso_now)/supervisor/heartbeat")"
    sleep 6
    hb2="$(awk -F'\t' '$1=="heartbeat_at"{print $2}' "$(iso_now)/supervisor/heartbeat")"
    expect_alive "${br}" "broker writing to the pipe keeps running"
    (( hb2 > hb1 )) && ok "supervisor heartbeat continues while draining" || ng "heartbeat stalled"
    activate_ok || { end_case; return; }
    run cleanup; expect_rc 0; expect_phase cleaned; expect_dead "${br}" broker
    end_case
}

t_activate_normal() {
    begin activate_normal || return 0
    fast_env
    prepare_ok || { end_case; return; }
    login_ok || { end_case; return; }
    run activate; expect_rc 0; expect_phase activated
    expect_out 'Unity Personal=yes、Assigned=yes'
    grep -q '^license activate --personal --accept-eula$' "${R}/stub/cli-calls" && ok "activate arguments" || ng "activate args"
    grep -q '^license status$' "${R}/stub/cli-calls" && ok "status called" || ng "status not called"
    local ppid; ppid="$(grep '^ppid=' "${R}/stub/cli-env" | sort -u)"
    [[ "$(wc -l <<<"${ppid}")" == 1 && "${ppid}" == "ppid=$(state_val supervisor_pid)" ]] && ok "all CLI runs are direct children of the supervisor" || ng "CLI parents: ${ppid}"
    run activate; expect_rc 0; expect_out '有効化済み'
    [[ "$(cli_calls 'license activate')" == 1 ]] && ok "activate not repeated when activated" || ng "activate calls $(cli_calls 'license activate')"
    run cleanup; expect_rc 0; expect_phase cleaned; expect_no_iso; expect_no_daemons
    run cleanup; expect_rc 0; expect_out '完了しています'
    grep -qE 'logout|return' "${R}/stub/cli-calls" && ng "logout/return called" || ok "no auth logout / license return"
    end_case
}

t_activate_failures() {
    begin activate_failures || return 0
    fast_env CC_MUSE_RESTORE_TEST_ACTIVATE_TIMEOUT=2 CC_MUSE_RESTORE_TEST_STATUS_TIMEOUT=2
    prepare_ok || { end_case; return; }
    login_ok || { end_case; return; }
    printf '%s\n' fail hang ok ok >"${R}/stub/mode.license-activate"
    # 失敗（有効化上限の可能性）: 85、自動では再試行しない
    run activate; expect_rc 85; expect_phase logged_in; expect_out '上限'; expect_out 'Unity CLI: Error: Maximum number of activations'
    [[ "$(state_val activate_state)" == failed ]] && ok "activate_state failed" || ng "activate_state $(state_val activate_state)"
    [[ "$(cli_calls 'license activate')" == 1 && "$(cli_calls 'license status')" == 0 ]] && ok "no automatic retry" || ng "calls"
    # タイムアウト: 成否不明（unknown）、SIGTERM
    run activate; expect_rc 85; expect_phase logged_in; expect_out '成否不明'
    [[ "$(state_val activate_state)" == unknown ]] && ok "activate_state unknown" || ng "activate_state $(state_val activate_state)"
    local acli; acli="$(cli_pid_of license-activate)"
    grep -q "term license-activate ${acli}" "${R}/stub/cli-term" && ok "activate timeout -> SIGTERM" || ng "no SIGTERM"
    # 成否不明の後: status を先に確認し、判定できなければ activate を再実行しない
    printf '%s\n' fail ok >"${R}/stub/mode.license-status"
    run activate; expect_rc 86; expect_out '先に license status を確認'
    [[ "$(cli_calls 'license activate')" == 2 ]] && ok "activate not re-run while outcome unknown" || ng "activate calls $(cli_calls 'license activate')"
    run activate; expect_rc 0; expect_phase activated; expect_out 'license activate は再実行しません'
    [[ "$(cli_calls 'license activate')" == 2 ]] && ok "activate not re-run (status confirmed)" || ng "activate calls"
    run cleanup; expect_rc 0; expect_phase cleaned
    end_case
}

t_activate_status_mismatch() {
    begin activate_status_mismatch || return 0
    fast_env CC_MUSE_RESTORE_TEST_STATUS_TIMEOUT=2
    prepare_ok || { end_case; return; }
    login_ok || { end_case; return; }
    printf '%s\n' notassigned mismatch hang >"${R}/stub/mode.license-status"
    run activate; expect_rc 86; expect_phase logged_in; expect_out 'Assigned=no'
    [[ "$(state_val activate_state)" == unknown ]] && ok "activate_state unknown after status mismatch" || ng "activate_state"
    run activate; expect_rc 86; expect_out 'Personal=no'
    run activate; expect_rc 86; expect_out '判定できません'
    local scli; scli="$(cli_pid_of license-status)"
    grep -q "term license-status ${scli}" "${R}/stub/cli-term" && ok "status timeout -> SIGTERM" || ng "no SIGTERM on status timeout"
    [[ "$(cli_calls 'license activate')" == 1 ]] && ok "activate run once" || ng "activate calls $(cli_calls 'license activate')"
    run cleanup; expect_rc 0; expect_phase aborted
    end_case
}

t_activate_interrupt() {
    begin activate_interrupt || return 0
    fast_env CC_MUSE_RESTORE_TEST_ACTIVATE_TIMEOUT=60
    prepare_ok || { end_case; return; }
    login_ok || { end_case; return; }
    echo hang >"${R}/stub/mode.license-activate"
    python3 -I -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
        env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${SCRIPT}" activate >"${CASE_DIR}/out.bg" 2>&1 &
    local job=$!
    wait_cli license-activate 100 || ng "activate CLI not started"
    local acli2; acli2="$(cli_pid_of license-activate)"
    kill -INT "${job}"; wait "${job}"; RC=$?; OUT="${CASE_DIR}/out.bg"
    expect_rc 130; expect_phase logged_in
    [[ "$(state_val activate_state)" == unknown ]] && ok "activate_state unknown after interrupt" || ng "activate_state $(state_val activate_state)"
    expect_dead "${acli2}" "activate CLI stopped on interrupt"
    run activate; expect_rc 0; expect_out '先に license status を確認'
    [[ "$(cli_calls 'license activate')" == 1 ]] && ok "activate not re-run after interrupt" || ng "activate calls"
    run cleanup; expect_rc 0; expect_phase cleaned
    end_case
}

t_verify_cases() {
    begin verify_cases || return 0
    fast_env
    EXTRA_ENV+=(DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent/existing-bus GNOME_KEYRING_CONTROL=/nonexistent/keyring)
    prepare_ok || { end_case; return; }
    login_ok || { end_case; return; }
    activate_ok || { end_case; return; }
    run verify; expect_rc 80; expect_out 'cleanup が完了'
    run cleanup; expect_rc 0; expect_phase cleaned
    echo invalid >"${R}/stub/unity-mode"
    run verify; expect_rc 87; expect_phase cleaned
    echo undeterminable >"${R}/stub/unity-mode"
    run verify; expect_rc 90; expect_phase cleaned
    echo valid >"${R}/stub/unity-mode"
    run verify; expect_rc 0; expect_phase verified
    grep -q '^DBUS=$' "${R}/stub/unity-calls" && ! grep -q '^DBUS=.' "${R}/stub/unity-calls" && ok "Editor started without D-Bus address" || ng "Editor got a D-Bus address"
    ! grep -q '^KEYRING=.' "${R}/stub/unity-calls" && ok "Editor started without keyring control" || ng "Editor got keyring control"
    grep -q -- '-batchmode -nographics -quit -projectPath .*/workspace/tests/cc-muse/license-probe' "${R}/stub/unity-calls" && ok "minimal probe project used" || ng "probe args"
    run verify; expect_rc 0; expect_phase verified
    end_case
}

t_verify_license_file_only() {
    begin verify_license_file_only || return 0
    fast_env
    prepare_ok || { end_case; return; }
    login_ok || { end_case; return; }
    activate_ok || { end_case; return; }
    run cleanup; expect_rc 0
    # ライセンスファイルがあっても、Editor が 198 なら無効
    mkdir -p "${R}/home/hatch/.local/share/unity3d/Unity"; echo dummy >"${R}/home/hatch/.local/share/unity3d/Unity/Unity_lic.ulf"
    echo invalid >"${R}/stub/unity-mode"
    run verify; expect_rc 87
    [[ -f "${R}/home/hatch/.local/share/unity3d/Unity/Unity_lic.ulf" ]] && ok "license file untouched" || ng "license file removed"
    end_case
}

t_run_not_tty() {
    begin run_not_tty || return 0
    run run </dev/null; expect_rc 80; expect_out '分割モード'; expect_out 'login --user-ready --detach'
    [[ ! -e "$(state_file)" ]] && ok "no state written" || ng "state written"
    end_case
}

t_run_normal() {
    begin run_normal || return 0
    fast_env CC_MUSE_RESTORE_TEST_ASSUME_TTY=1
    touch "${R}/stub/approve"
    RUN_N=$((RUN_N + 1)); OUT="${CASE_DIR}/out.${RUN_N}.run"
    echo yes | env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${SCRIPT}" run >"${OUT}" 2>&1; RC=$?
    expect_rc 0; expect_phase verified; expect_out 'すべてのフェーズが完了'
    [[ "$(cli_calls 'auth login')" == 1 && "$(cli_calls 'license activate')" == 1 && "$(cli_calls 'license status')" == 1 ]] && ok "CLI sequence" || ng "CLI calls: $(tr '\n' ';' <"${R}/stub/cli-calls")"
    expect_no_iso; expect_no_daemons
    check_no_secret "after run"
    end_case
}

t_run_user_not_ready() {
    begin run_user_not_ready || return 0
    fast_env CC_MUSE_RESTORE_TEST_ASSUME_TTY=1
    RUN_N=$((RUN_N + 1)); OUT="${CASE_DIR}/out.${RUN_N}.run"
    echo no | env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${SCRIPT}" run >"${OUT}" 2>&1; RC=$?
    expect_rc 84; expect_phase aborted; expect_no_iso; expect_no_daemons
    [[ ! -e "${R}/stub/cli-calls" ]] && ok "URL not issued" || ng "CLI started"
    end_case
}

t_run_failure() {
    begin run_failure || return 0
    fast_env CC_MUSE_RESTORE_TEST_ASSUME_TTY=1
    touch "${R}/stub/approve"
    echo fail >"${R}/stub/mode.license-activate"
    RUN_N=$((RUN_N + 1)); OUT="${CASE_DIR}/out.${RUN_N}.run"
    echo yes | env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${SCRIPT}" run >"${OUT}" 2>&1; RC=$?
    expect_rc 85; expect_phase aborted; expect_out '後片付けを行います'; expect_no_iso; expect_no_daemons
    end_case
}

t_run_interrupt() {
    begin run_interrupt || return 0
    fast_env CC_MUSE_RESTORE_TEST_ASSUME_TTY=1
    RUN_N=$((RUN_N + 1)); OUT="${CASE_DIR}/out.${RUN_N}.run"
    ( echo yes; sleep 20 ) | python3 -I -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
        env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${SCRIPT}" run >"${OUT}" 2>&1 &
    local job=$!
    # login_started は依頼の前に記録されるため、URL の表示（login_url_at の記録）を待ってから中断する
    local i; for (( i = 0; i < 200; i++ )); do [[ -n "$(state_val login_url_at 2>/dev/null)" ]] && break; sleep 0.1; done
    local cli; cli="$(cli_pid_of auth-login)"
    [[ -n "${cli}" ]] && ok "CLI started before the interrupt" || ng "CLI not started"
    kill -INT "${job}"; wait "${job}"; RC=$?
    expect_rc 130; expect_phase aborted; expect_no_iso; expect_no_daemons
    expect_dead "${cli}" "CLI stopped by run cleanup"
    end_case
}

t_job_lock_contention() {
    begin job_lock_contention || return 0
    fast_env
    prepare_ok || { end_case; return; }
    local lock="${R}/home/hatch/workspace/state/cc-muse/.restore.lock"
    # ロックを持つプロセス自体を kill できるよう、子を作らずにロックを取って sleep へ exec する
    ( exec 9>"${lock}"; flock 9; exec sleep 5 ) &
    local holder=$!; CASE_PIDS+=("${holder}"); sleep 0.3
    run login --user-ready; expect_rc 80; expect_out '実行中です'
    run activate; expect_rc 80
    run login-wait; expect_rc 80
    kill "${holder}" 2>/dev/null; wait "${holder}" 2>/dev/null
    [[ ! -e "${R}/stub/cli-calls" ]] && ok "CLI not started under lock contention" || ng "CLI started"
    run cleanup; expect_rc 0
    end_case
}

t_job_existing_processes() {
    begin job_existing_processes || return 0
    fast_env
    start_decoys
    # 開始前から存在する認証ブローカー（同じ引数）。追跡外のため報告だけ行い、シグナルを送らない
    bash "${R}/home/hatch/bin/unity-cli" --internal-auth-broker-serve </dev/null >/dev/null 2>&1 &
    local pre=$!; CASE_PIDS+=("${pre}"); DECOYS+=("${pre}")
    prepare_ok || { end_case; return; }
    echo ok-broker >"${R}/stub/mode.auth-login"
    login_ok || { end_case; return; }
    activate_ok || { end_case; return; }
    run status; expect_rc 0; expect_out "追跡外の認証ブローカー: PID ${pre}"
    run cleanup; expect_rc 0; expect_phase cleaned
    expect_out "追跡外の認証ブローカー: PID ${pre}"
    expect_decoys_alive
    grep -q "broker-term ${pre}" "${R}/stub/cli-term" 2>/dev/null && ng "pre-existing broker signalled" || ok "pre-existing broker not signalled"
    end_case
}

# --- PR #13 レビュー対応: 追跡記録の上限・ログイン結果不明・停止順 ------------------------------

tracked_count() { awk -F'\t' '$1 == "count" { print $2; exit }' "$(iso_now)/supervisor/tracked" 2>/dev/null; }
self_val() { awk -F'\t' -v k="$1" '$1 == k { print $2; exit }' "$(iso_now)/supervisor/self" 2>/dev/null; }

# 追跡記録の件数が上限に達している: 新しい Unity CLI の起動を拒否し、記録は削除せず、cleanup はできる
t_tracked_limit_refuse() {
    begin tracked_limit_refuse || return 0
    fast_env CC_MUSE_RESTORE_TEST_SUP_FLAGS="tracked-limit=1"
    prepare_ok || { end_case; return; }
    local n0; n0="$(tracked_count)"
    run login --user-ready --detach; expect_rc 80; expect_out '追跡記録の件数が上限'; expect_phase prepared
    [[ "$(state_val reason)" == login_refused:tracked_limit ]] && ok "state reason tracked_limit" || ng "reason $(state_val reason)"
    [[ ! -e "${R}/stub/cli-calls" ]] && ok "Unity CLI not started at the limit" || ng "CLI started"
    grep -q 'reached\|tracked_limit' "$(sup_log_file)" && ok "limit logged by supervisor" || ng "limit not logged"
    [[ "$(self_val tracked_limit)" == job_limit_reached:* || "$(self_val tracked_limit)" == hard_limit_reached:* ]] \
        && ok "limit recorded in supervisor/self ($(self_val tracked_limit))" || ng "supervisor/self tracked_limit=$(self_val tracked_limit)"
    (( $(tracked_count) >= n0 )) && ok "tracked records not removed ($(tracked_count) >= ${n0})" || ng "tracked records decreased"
    run status; expect_rc 0; expect_out '追跡記録の上限'
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso; expect_no_daemons
    end_case
}

# 実行中に上限（停止する件数）に達した: 実行中の CLI を停止し、終了を確認してから prepared。以後の login は拒否。cleanup はできる
t_tracked_limit_hard() {
    begin tracked_limit_hard || return 0
    fast_env CC_MUSE_RESTORE_TEST_SUP_FLAGS="tracked-hard-limit=1"
    prepare_ok || { end_case; return; }
    echo hang >"${R}/stub/mode.auth-login"
    run login --user-ready --detach
    case "${RC}" in
        0) run login-wait; expect_rc 84 ;;
        84|80) ok "login stopped at the limit (${RC})" ;;
        *) ng "login rc ${RC}" ;;
    esac
    expect_phase prepared
    if [[ -n "$(cli_pid_of auth-login)" ]]; then
        expect_dead "$(cli_pid_of auth-login)" "CLI stopped at the hard limit"
        [[ "$(result_val login-result reason)" == tracked_limit* ]] && ok "result reason tracked_limit" || ng "result reason $(result_val login-result reason)"
        [[ "$(result_val login-result cli_exited)" == yes ]] && ok "CLI exit confirmed before prepared" || ng "cli_exited $(result_val login-result cli_exited)"
    fi
    run login --user-ready --detach; expect_rc 80; expect_out '追跡記録の件数が上限'
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso; expect_no_daemons
    end_case
}

# 追跡記録が安全に読める大きさ・件数を超える場合は不正として扱い（一部だけを読まない）、cleanup は 88。シグナルは送らない
t_tracked_oversize() {
    begin tracked_oversize || return 0
    prepare_ok || { end_case; return; }
    local sup dpid kpid iso; sup="$(state_val supervisor_pid)"; dpid="$(tracked_pid dbus-daemon)"; kpid="$(tracked_pid gnome-keyring-daemon)"; iso="$(iso_now)"
    kill -KILL "${sup}"; sleep 0.5
    cp -p "${iso}/supervisor/tracked" "${CASE_DIR}/tracked.orig"
    # 大きさの上限（4 MiB）を超える
    { cat "${CASE_DIR}/tracked.orig"; python3 -I -c 'import sys; sys.stdout.write("x" * (5 << 20) + "\n")' | sed 's/^/updated_at_pad\t/'; } >"${iso}/supervisor/tracked.new"
    chmod 600 "${iso}/supervisor/tracked.new"; mv "${iso}/supervisor/tracked.new" "${iso}/supervisor/tracked"
    run cleanup; expect_rc 88; expect_phase cleanup_pending; expect_iso
    expect_out 'too large'
    expect_alive "${dpid}" "no signal sent with an unreadable tracked record (dbus)"
    # 件数の上限（5000）を超える
    sed 's/^count\t.*/count\t6000/' "${CASE_DIR}/tracked.orig" >"${iso}/supervisor/tracked"; chmod 600 "${iso}/supervisor/tracked"
    run cleanup; expect_rc 88; expect_out 'count exceeds'
    expect_alive "${dpid}" "no signal sent (count over limit)"
    # 元の記録に戻せば、記録に基づいて停止できる
    cp -p "${CASE_DIR}/tracked.orig" "${iso}/supervisor/tracked"
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso
    expect_dead "${dpid}" dbus; expect_dead "${kpid}" keyring
    end_case
}

# URL の発行がタイムアウトし、CLI が SIGTERM の後も残る: prepared に戻さず結果不明（89）、追加の login を拒否
t_login_url_timeout_cli_alive() {
    begin login_url_timeout_cli_alive || return 0
    fast_env CC_MUSE_RESTORE_TEST_URL_TIMEOUT=2 CC_MUSE_RESTORE_TEST_TERM_WAIT=2
    prepare_ok || { end_case; return; }
    echo nourl-ignore-term >"${R}/stub/mode.auth-login"
    run login --user-ready --detach; expect_rc 89; expect_phase login_started
    expect_out '結果不明として扱います'
    [[ "$(state_val reason)" == login_url_timeout_unknown ]] && ok "reason login_url_timeout_unknown" || ng "reason $(state_val reason)"
    local cli; cli="$(cli_pid_of auth-login)"
    expect_alive "${cli}" "CLI still running (no SIGKILL)"
    grep -q "term auth-login ${cli}" "${R}/stub/cli-term" || ok "CLI ignored SIGTERM (no term record)"
    run login --user-ready --detach; expect_rc 80; expect_out '追加の login は受け付けません'
    [[ "$(cli_calls 'auth login')" == 1 ]] && ok "no automatic / additional login" || ng "auth login calls $(cli_calls 'auth login')"
    kill -KILL "${cli}"
    local i; for (( i = 0; i < 80; i++ )); do [[ "$(result_val login-result cli_exited)" == yes ]] && break; sleep 0.1; done
    run login-wait; expect_rc 84; expect_phase prepared
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso; expect_no_daemons
    end_case
}

# login-wait の期限を過ぎても CLI が終了しない（監視プロセスの SIGTERM を無視）: 停止依頼だけでは prepared にしない
t_login_wait_expiry_cli_alive() {
    begin login_wait_expiry_cli_alive || return 0
    fast_env CC_MUSE_RESTORE_TEST_LOGIN_TIMEOUT=2 CC_MUSE_RESTORE_TEST_LOGIN_GRACE=1 CC_MUSE_RESTORE_TEST_TERM_WAIT=3
    prepare_ok || { end_case; return; }
    echo ignore-term >"${R}/stub/mode.auth-login"
    run login --user-ready --detach; expect_rc 0
    local cli; cli="$(cli_pid_of auth-login)"
    run login-wait; expect_rc 89; expect_phase login_started
    case "$(state_val reason)" in
        login_result_unknown|login_timed_out_cli_not_exited) ok "reason $(state_val reason)" ;;
        *) ng "reason $(state_val reason)" ;;
    esac
    expect_alive "${cli}" "CLI alive after the deadline (no SIGKILL)"
    run login --user-ready; expect_rc 80
    run cleanup; expect_rc 88; expect_phase cleanup_pending
    kill -KILL "${cli}"; sleep 0.3
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso
    end_case
}

# URL の表示前に Ctrl+C し、CLI が SIGTERM の後も生存: 結果不明として login_started を保持（prepared に戻さない）
t_login_interrupt_cli_alive() {
    begin login_interrupt_cli_alive || return 0
    fast_env CC_MUSE_RESTORE_TEST_URL_TIMEOUT=60 CC_MUSE_RESTORE_TEST_TERM_WAIT=2
    prepare_ok || { end_case; return; }
    echo nourl-ignore-term >"${R}/stub/mode.auth-login"
    python3 -I -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
        env "${EXTRA_ENV[@]}" CC_MUSE_RESTORE_TEST_ROOT="${R}" bash "${SCRIPT}" login --user-ready >"${CASE_DIR}/out.bg" 2>&1 &
    local job=$!
    wait_cli auth-login 100 || ng "CLI not started"
    local cli; cli="$(cli_pid_of auth-login)"
    sleep 0.3
    kill -INT "${job}"; wait "${job}"; RC=$?; OUT="${CASE_DIR}/out.bg"
    expect_rc 130; expect_phase login_started
    [[ "$(state_val reason)" == login_interrupted_unknown ]] && ok "reason login_interrupted_unknown" || ng "reason $(state_val reason)"
    expect_alive "${cli}" "CLI alive right after Ctrl+C"
    expect_alive "$(state_val supervisor_pid)" "supervisor alive"
    run login --user-ready --detach; expect_rc 80
    kill -KILL "${cli}"; sleep 0.3
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso
    end_case
}

# 停止の順序: 実行中の Unity CLI → 認証ブローカー（二重 fork + setsid）→ … → D-Bus
t_stop_order_cli_broker() {
    begin stop_order_cli_broker || return 0
    fast_env
    prepare_ok || { end_case; return; }
    echo hang-broker >"${R}/stub/mode.auth-login"
    run login --user-ready --detach; expect_rc 0
    wait_file "${R}/stub/broker-pids" 50 || ng "broker not started"
    local cli br sup; cli="$(cli_pid_of auth-login)"; br="$(head -n 1 "${R}/stub/broker-pids")"; sup="$(state_val supervisor_pid)"
    sleep 0.6
    [[ "$(awk '{print $6}' "/proc/${br}/stat")" == "${br}" ]] && ok "broker has its own session (setsid)" || ng "broker sid"
    tracked_has broker "${br}" && ok "broker tracked" || ng "broker not tracked"
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso; expect_no_daemons
    expect_dead "${cli}" cli; expect_dead "${br}" broker
    awk '/stop: start/{ on = 1 } on && /SIGTERM -> /{ for (i = 1; i <= NF; i++) if ($i ~ /^role=/) print $i }' "$(sup_log_file)" | tr '\n' ' ' >"${CASE_DIR}/stop-order"
    grep -qE '^role=unity-cli role=broker .*role=dbus-daemon $' "${CASE_DIR}/stop-order" \
        && ok "stop order: unity-cli, broker, ..., dbus ($(cat "${CASE_DIR}/stop-order"))" || ng "stop order $(cat "${CASE_DIR}/stop-order")"
    grep -n '' "${R}/stub/cli-term" | grep -E "term auth-login|broker-term" | cut -d: -f2- | awk '{print $1}' | tr '\n' ' ' >"${CASE_DIR}/term-order"
    grep -qE '^term broker-term' "${CASE_DIR}/term-order" && ok "CLI got SIGTERM before the broker" || ng "term order $(cat "${CASE_DIR}/term-order")"
    end_case
}

# CLI の停止後（終了処理の中）にブローカーが再生成される・ブローカーが自分の代わりを起動する: 走査し直して停止する
t_stop_broker_respawn() {
    begin stop_broker_respawn || return 0
    fast_env
    prepare_ok || { end_case; return; }
    echo hang-broker >"${R}/stub/mode.auth-login"
    touch "${R}/stub/cli-spawn-broker-on-term" "${R}/stub/broker-respawn-once"
    run login --user-ready --detach; expect_rc 0
    wait_file "${R}/stub/broker-pids" 50 || ng "broker not started"
    sleep 0.6
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso; expect_no_daemons
    local n b; n="$(wc -l <"${R}/stub/broker-pids")"
    (( n >= 3 )) && ok "brokers started incl. respawns (${n})" || ng "brokers ${n}"
    while read -r b; do expect_dead "${b}" "broker ${b}"; done <"${R}/stub/broker-pids"
    grep -q '^cli-respawn ' "${R}/stub/cli-term" && ok "CLI spawned a broker while stopping" || ng "no cli respawn"
    grep -q '^broker-respawn ' "${R}/stub/cli-term" && ok "broker respawned itself" || ng "no broker respawn"
    local nb; nb="$(grep -c 'SIGTERM -> .*role=broker' "$(sup_log_file)")"
    (( nb >= 3 )) && ok "all brokers signalled by the supervisor (${nb})" || ng "broker SIGTERMs ${nb}"
    grep -q 'SIGKILL\b.*sent\|kill -9' "$(sup_log_file)" && ng "SIGKILL in log" || ok "no SIGKILL"
    end_case
}

# CLI が SIGTERM を無視しても、ブローカー以降は停止する（CLI は報告だけ。88）
t_stop_cli_ignores_term() {
    begin stop_cli_ignores_term || return 0
    fast_env CC_MUSE_RESTORE_TEST_TERM_WAIT=2
    prepare_ok || { end_case; return; }
    echo hang-broker-ignore-term >"${R}/stub/mode.auth-login"
    run login --user-ready --detach; expect_rc 0
    wait_file "${R}/stub/broker-pids" 50 || ng "broker not started"
    local cli br; cli="$(cli_pid_of auth-login)"; br="$(head -n 1 "${R}/stub/broker-pids")"
    sleep 0.6
    run cleanup; expect_rc 88; expect_phase cleanup_pending; expect_iso
    expect_alive "${cli}" "CLI ignoring SIGTERM is not killed"
    expect_dead "${br}" "broker stopped although the CLI did not exit"
    kill -KILL "${cli}"; sleep 0.3
    run cleanup; expect_rc 0; expect_phase aborted; expect_no_iso; expect_no_daemons
    end_case
}

# 監視プロセスの子孫の走査で、PID が再利用された新しい子孫を見落とさないこと（Supervisor.scan の単体確認）
t_scan_pid_reuse() {
    begin scan_pid_reuse || return 0
    python3 -I - "${LIB}" >"${CASE_DIR}/scan.out" 2>&1 <<'PYEOF'
import importlib.util, os, subprocess, sys, time
spec = importlib.util.spec_from_file_location("ls", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
class A: pass
a = A(); a.iso = "/nonexistent"; a.session_id = "0" * 20; a.boot_id_file = "/proc/sys/kernel/random/boot_id"
a.tools_dir = "/usr/bin"; a.term_wait = 1.0; a.max_lifetime = 60.0; a.log_dir = ""
s = m.Supervisor(a); s.boot_id = m.read_boot_id(a.boot_id_file); s.my_start = m.read_stat(os.getpid())["starttime"]
s.log = lambda msg: None
p = subprocess.Popen(["sleep", "30"])
st = m.read_stat(p.pid)
# (1) 同じ PID の記録が終了済み → 新しい記録を作る
s.add_entry({"pid": p.pid, "starttime": st["starttime"] - 5, "boot_id": s.boot_id, "uid": 0, "exe": "/x", "ppid": 1,
             "sid": 1, "pgid": 1, "comm": "old", "role": "other", "identified": True, "note": "", "state": "exited",
             "recorded_at": "x", "pidfd": None})
s.scan()
ents = [s.tracked[k] for k in s.order if s.tracked[k]["pid"] == p.pid]
print("case1", len(ents), [e["state"] for e in ents], ents[-1]["starttime"] == st["starttime"])
# (2) 同じ PID の記録が running だが starttime が異なる → 古い記録を終了済みにし、新しく記録する
q = subprocess.Popen(["sleep", "30"]); st2 = m.read_stat(q.pid)
s.add_entry({"pid": q.pid, "starttime": st2["starttime"] - 7, "boot_id": s.boot_id, "uid": 0, "exe": "/x", "ppid": 1,
             "sid": 1, "pgid": 1, "comm": "old", "role": "other", "identified": True, "note": "", "state": "running",
             "recorded_at": "x", "pidfd": None})
s.scan()
ents = [s.tracked[k] for k in s.order if s.tracked[k]["pid"] == q.pid]
print("case2", len(ents), [e["state"] for e in ents], ents[-1]["starttime"] == st2["starttime"])
# 追跡記録に両方が残り、load_tracked で読める
pairs = m.tracked_pairs(s.session_id, s.boot_id, {"pid": os.getpid(), "starttime": s.my_start}, [s.tracked[k] for k in s.order])
print("pairs_count", dict(pairs)["count"])
for x in (p, q):
    x.terminate(); x.wait()
PYEOF
    grep -q "case1 2 \['exited', 'running'\] True" "${CASE_DIR}/scan.out" && ok "exited record + reused PID -> new record" || ng "$(cat "${CASE_DIR}/scan.out")"
    grep -q "case2 2 \['exited', 'running'\] True" "${CASE_DIR}/scan.out" && ok "running record with different starttime -> old exited, new recorded" || ng "$(cat "${CASE_DIR}/scan.out")"
    grep -q "pairs_count 4" "${CASE_DIR}/scan.out" && ok "both records kept in tracked" || ng "pairs: $(cat "${CASE_DIR}/scan.out")"
    # CLI の出力の絞り込み（URL・メールアドレス・トークンを記録しない）
    python3 -I - "${LIB}" >"${CASE_DIR}/filter.out" 2>&1 <<'PYEOF'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("ls", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
for line in ["Login succeeded", "Visit https://x.invalid/a?b=c", "Logged in as a@b.c", "token: abcdefghijklmnopqrstuvwxyz0123",
             "random text", "Error: license activation failed", "\x1b[32mLicense activated\x1b[0m"]:
    print(repr(m.filter_cli_line(line)))
PYEOF
    [[ "$(cat "${CASE_DIR}/filter.out")" == $'\'Login succeeded\'\nNone\nNone\nNone\nNone\n\'Error: license activation failed\'\n\'License activated\'' ]] \
        && ok "CLI output allowlist" || ng "filter: $(cat "${CASE_DIR}/filter.out")"
    end_case
}

# ============================================================================
# Muse の実測への対応: exe を読めない（dumpable でない）子孫の所有関係・pidfd による追跡と停止
#   実際の EACCES: 監視プロセス・CLI を CAP_SYS_PTRACE なし（setpriv。run_np）で動かし、子孫が PR_SET_DUMPABLE=0 にする。
#   模擬（テスト用の指定・関数の差し替え）は、ケースのコメントにそう記す。
# ============================================================================
nd_np() { "${NOPTRACE[@]}" "$@"; }
nd_pids() { cat "${R}/stub/nd-broker-pids" 2>/dev/null; }
# 追跡記録の分類（inspect の procinfo 行に相当する値）を pid について返す
tracked_class() {
    awk -F'\t' -v pid="$1" '
        { v[$1] = $2 }
        $1 ~ /^proc\.[0-9]+\.pid$/ && $2 == pid { split($1, a, "."); want = a[2] }
        END { if (want != "") printf "role=%s owner=%s ident=%s exe=%s pidfd=%s stop=%s terminable=%s state=%s", v["proc." want ".role"],
              v["proc." want ".owner"], v["proc." want ".ident"], v["proc." want ".exe_state"], v["proc." want ".pidfd"],
              v["proc." want ".stop"], v["proc." want ".terminable"], v["proc." want ".state"] }' "$(iso_now)/supervisor/tracked" 2>/dev/null
}
expect_real_eacces() {
    local r; r="$(nd_np python3 -I -c 'import os, sys
try:
    os.readlink("/proc/%s/exe" % sys.argv[1]); print("readable")
except OSError as e:
    print(e.errno)' "$1")"
    [[ "${r}" == 13 ]] && ok "exe of pid $1 is EACCES without CAP_SYS_PTRACE (real)" || ng "exe of pid $1: ${r}"
}

# Supervisor の単体の確認（CAP_SYS_PTRACE なしで実行。子は実際に PR_SET_DUMPABLE=0）
t_nondumpable_unit() {
    begin nondumpable_unit || return 0
    mkdir -p "${CASE_DIR}/w"
    nd_np python3 -I - "${LIB}" "${CASE_DIR}/w" >"${CASE_DIR}/unit.out" 2>&1 <<'PYEOF'
import importlib.util, os, sys, time, subprocess, errno, signal
spec = importlib.util.spec_from_file_location("ls", sys.argv[1]); L = importlib.util.module_from_spec(spec); spec.loader.exec_module(L)
work = sys.argv[2]
class A: pass
a = A(); a.iso = "/nonexistent"; a.session_id = "0" * 20; a.boot_id_file = "/proc/sys/kernel/random/boot_id"
a.tools_dir = "/usr/bin"; a.term_wait = 2.0; a.max_lifetime = 60.0; a.log_dir = ""
s = L.Supervisor(a); s.boot_id = L.read_boot_id(a.boot_id_file); s.my_start = L.read_stat(os.getpid())["starttime"]
logs = []; s.log = logs.append
print("subreaper", L.set_subreaper()[0])
# 子のプログラム: 名前を付け、PR_SET_DUMPABLE=0 にしてから動く（実際の EACCES を作る。CAP_SYS_PTRACE なしで実行する）
ND = r'''
import ctypes, os, signal, sys, time
name, mode, pidfile = sys.argv[1], sys.argv[2], sys.argv[3]
libc = ctypes.CDLL(None)
libc.prctl(15, name.encode(), 0, 0, 0)
libc.prctl(4, 0, 0, 0, 0)
if mode == "ignore":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
if mode in ("dfork", "chain"):
    if os.fork() != 0:
        if mode == "dfork":
            os._exit(0)
        while True:
            time.sleep(0.2)
    if mode == "dfork":
        os.setsid()
with open(pidfile + ".t", "w") as fp:
    fp.write(str(os.getpid()))
os.rename(pidfile + ".t", pidfile)
while True:
    time.sleep(0.2)
'''
n = [0]
def spawn(name, mode="plain"):
    n[0] += 1
    pf = os.path.join(work, "pid.%d" % n[0])
    p = subprocess.Popen([sys.executable, "-I", "-c", ND, name, mode, pf])
    for _ in range(100):
        if os.path.exists(pf):
            break
        time.sleep(0.05)
    return p, int(open(pf).read())
def ent(pid):
    k = s.cur.get(pid)
    return (k, s.tracked[k]) if k is not None else (None, None)
def cls(e):
    c = L.entry_class(e)
    return "owner=%s ident=%s exe=%s pidfd=%s stop=%s" % (c["owner"], c["ident"], c["exe_state"], c["pidfd"], c["stop"])
def alive(pid):
    try:
        st = L.read_stat(pid)
    except L.Unreadable:
        return True
    return st is not None and st["state"] not in ("Z", "X")
def errno_of(path):
    try:
        os.readlink(path) if path.endswith(("exe", "cwd", "root")) else open(path, "rb").read(1)
        return "readable"
    except OSError as e:
        return errno.errorcode.get(e.errno, str(e.errno))

# (1) 直接の子（PR_SET_DUMPABLE=0）: 実際の EACCES、pidfd の取得、SIGTERM による停止と終了の確認
p, pid = spawn("ccm-nd-child")
print("real", "exe=%s cwd=%s root=%s stat=%s status=%s cmdline=%s" % tuple(
    errno_of("/proc/%d/%s" % (pid, x)) for x in ("exe", "cwd", "root", "stat", "status", "cmdline")))
s.spawned.add(pid)
print("rec1", s.record_pid(pid, spawned=True))
k, e = ent(pid)
print("cls1", cls(e), "role=%s" % e["role"])
pairs = dict(L.tracked_pairs(s.session_id, s.boot_id, {"pid": os.getpid(), "starttime": s.my_start}, [e]))
print("pairs1 terminable=%s stop=%s" % (pairs["proc.1.terminable"], pairs["proc.1.stop"]))
print("readonly1", L.proc_state_readonly(dict(e, exe_state="unreadable"), s.boot_id))
print("term1", s.term_one(k))
s.wait_exit([k])
print("exit1", e["state"], os.waitstatus_to_exitcode(e.get("exit_status", 0)) if "exit_status" in e else "?", alive(pid))
print("log1", any("SIGTERM -> pid=%d" % pid in x and "exe unreadable" in x for x in logs))

# (2) 二重 fork + setsid（親は終了）: subreaper として引き取った子（adopted）
p, gpid = spawn("ccm-nd-dfork", "dfork")
p.wait()
for _ in range(50):
    if L.read_stat(gpid)["ppid"] == os.getpid():
        break
    time.sleep(0.05)
st = L.read_stat(gpid)
print("dfork ppid_is_me=%s own_session=%s" % (st["ppid"] == os.getpid(), st["sid"] == gpid))
s.record_pid(gpid)
k, e = ent(gpid)
print("cls2", cls(e))
print("term2", s.term_one(k)); s.wait_exit([k]); print("exit2", e["state"], alive(gpid))

# (3) 親が生存している孫（子孫の走査で見つかるもの）: descendant
p, cpid = spawn("ccm-nd-chain", "chain")
s.scan()
k, e = ent(cpid)
print("cls3", cls(e) if e else "not recorded")
kp, ep = ent(p.pid)
print("cls3p", cls(ep) if ep else "not recorded")
print("term3", s.term_one(k)); s.wait_exit([k]); print("exit3", e["state"], alive(cpid))
print("term3p", s.term_one(kp)); s.wait_exit([kp]); print("exit3p", ep["state"])

# (4) 監視プロセスの開始前から存在する（starttime が前）: 追跡不能。シグナルを送らない
p, qpid = spawn("ccm-nd-pre")
saved = s.my_start
s.my_start = L.read_stat(qpid)["starttime"] + 1
s.record_pid(qpid)
s.my_start = saved
k, e = ent(qpid)
print("cls4", cls(e), "role=%s note=%s" % (e["role"], e["note"]))
print("term4", s.term_one(k), alive(qpid))
p.kill(); p.wait()

# (5) 所有関係を確認できない（親をたどっても監視プロセスに到達しない）
x = subprocess.Popen(["sleep", "30"]); time.sleep(0.05)
p, tpid = spawn("ccm-nd-other")
saved_me, saved_start = s.me, s.my_start
s.me, s.my_start = x.pid, L.read_stat(x.pid)["starttime"]
s.record_pid(tpid)
s.me, s.my_start = saved_me, saved_start
k, e = ent(tpid)
print("cls5", cls(e), "role=%s note=%s" % (e["role"], e["note"]))
print("term5", s.term_one(k), alive(tpid))
p.kill(); p.wait(); x.kill(); x.wait()

# (6) pidfd の取得の前後で PID が再利用された（starttime が変わった）: 記録しない（そのプロセスは終了している）
p, rpid = spawn("ccm-nd-reuse")
orig_identity = L.identity
calls = {"n": 0}
def reused(pid_, boot):
    r = orig_identity(pid_, boot)
    calls["n"] += 1
    if r is not None and pid_ == rpid and calls["n"] >= 2:
        r = dict(r, starttime=r["starttime"] + 1)
    return r
L.identity = reused
print("rec6", s.record_pid(rpid), ent(rpid)[1] is None)
L.identity = orig_identity
# (6b) pidfd の取得後に親が変わった（監視プロセスにつながらない親）: 追跡不能
calls["n"] = 0
def reparented(pid_, boot):
    r = orig_identity(pid_, boot)
    calls["n"] += 1
    if r is not None and pid_ == rpid and calls["n"] >= 2:
        r = dict(r, ppid=1)
    return r
L.identity = reparented
s.record_pid(rpid)
L.identity = orig_identity
k, e = ent(rpid)
print("cls6b", cls(e), "note=%s" % e["note"])
print("term6b", s.term_one(k), alive(rpid))
p.kill(); p.wait()
# (6c) 祖先の starttime が子より新しい（祖先の PID が再利用された）: 追跡不能
p, cpid = spawn("ccm-nd-chain2", "chain")
orig_stat = L.read_stat
def newer_parent(pid_):
    r = orig_stat(pid_)
    if r is not None and pid_ == p.pid:
        r = dict(r, starttime=r["starttime"] + 100000)
    return r
L.read_stat = newer_parent
s.record_pid(cpid)
L.read_stat = orig_stat
k, e = ent(cpid)
print("cls6c", cls(e), "note=%s" % e["note"])
print("term6c", s.term_one(k), alive(cpid))
p.kill(); p.wait()
os.kill(cpid, signal.SIGKILL)

# (7) pidfd を取得できない（テスト用の指定。pidfd_open の失敗を模擬）
p, fpid = spawn("ccm-nd-pf")
L.Opts.pidfd_fail_comms = {"ccm-nd-pf"}
s.record_pid(fpid)
L.Opts.pidfd_fail_comms = set()
k, e = ent(fpid)
print("cls7", cls(e), "note=%s" % e["note"])
print("term7", s.term_one(k), alive(fpid))
p.kill(); p.wait()
p, fpid = spawn("ccm-nd-pf2")
L.Opts.pidfd_open_error = True
s.record_pid(fpid)
L.Opts.pidfd_open_error = False
k, e = ent(fpid)
print("cls7b", cls(e), "note=%s" % e["note"])
p.kill(); p.wait()

# (8) exe 以外の必須項目（stat・status）を読めない（テスト用の指定で模擬）
p, upid = spawn("ccm-nd-unread")
L.Opts.unreadable_pids = {upid}
s.record_pid(upid)
L.Opts.unreadable_pids = set()
k, e = ent(upid)
print("cls8", cls(e), "note=%s" % e["note"])
print("term8", s.term_one(k), alive(upid))
p.kill(); p.wait()

# (9) uid・euid が監視プロセスと異なる（模擬）: exe を読めないものは追跡不能
p, wpid = spawn("ccm-nd-uid")
orig_getuid = L.os.getuid
L.os.getuid = lambda: 4242
s.record_pid(wpid)
L.os.getuid = orig_getuid
k, e = ent(wpid)
print("cls9", cls(e), "note=%s" % e["note"])
p.kill(); p.wait()

# (10) 停止の直前の再確認: 所有関係・同一性を確認できなければ送らない。確認できれば同じ pidfd で送る
p, vpid = spawn("ccm-nd-verify")
s.record_pid(vpid)
k, e = ent(vpid)
fd0 = e["pidfd"]
orig_owner = L.owner_of
L.owner_of = lambda *a_, **k_: (None, "test: not a descendant")
print("term10a", s.term_one(k), e.get("result"), alive(vpid))
L.owner_of = orig_owner
e["starttime"] += 1
print("term10b", s.term_one(k), e.get("result"), alive(vpid))
e["starttime"] -= 1
print("term10c", s.term_one(k), e["pidfd"] == fd0)
s.wait_exit([k]); print("exit10", e["state"], alive(vpid))

# (11) SIGTERM に応答しない: 送るのは SIGTERM だけ。終了しなければ running のまま（SIGKILL は送らない）
p, ipid = spawn("ccm-nd-ignore", "ignore")
s.record_pid(ipid)
k, e = ent(ipid)
print("term11", s.term_one(k)); s.wait_exit([k]); print("exit11", e["state"], alive(ipid))
p.kill(); p.wait()

# (12) 記録後に exe を読めなくなる（refresh_exec）: exe_state unreadable、停止の許可は supervisor_only
LATE = r'''
import ctypes, os, sys, time
pf = sys.argv[1]
with open(pf + ".t", "w") as fp: fp.write(str(os.getpid()))
os.rename(pf + ".t", pf)
while not os.path.exists(pf + ".go"): time.sleep(0.05)
ctypes.CDLL(None).prctl(4, 0, 0, 0, 0)
open(pf + ".done", "w").close()
while True: time.sleep(0.2)
'''
pf = os.path.join(work, "late")
p = subprocess.Popen([sys.executable, "-I", "-c", LATE, pf])
while not os.path.exists(pf): time.sleep(0.05)
lpid = int(open(pf).read())
s.record_pid(lpid)
k, e = ent(lpid)
print("cls12a", cls(e))
open(pf + ".go", "w").close()
while not os.path.exists(pf + ".done"): time.sleep(0.05)
print("refresh12", s.refresh_exec())
print("cls12b", cls(e), "exe_kept=%s" % bool(e.get("exe")))
print("term12", s.term_one(k)); s.wait_exit([k]); print("exit12", e["state"])

# (13) 追跡記録の互換性: 新形式・旧形式（分類のキーがない）・分類の一部欠落・不正な値・矛盾する terminable
d = os.path.join(work, "trk"); os.mkdir(d, 0o700)
path = os.path.join(d, "tracked")
ents = [s.tracked[kk] for kk in s.order]
base = L.tracked_pairs(s.session_id, s.boot_id, {"pid": os.getpid(), "starttime": s.my_start}, ents)
def load(pairs):
    L.write_kv(path, pairs)
    try:
        return L.load_tracked(path, s.session_id, s.boot_id)[1]
    except L.InvalidFile as ex:
        return "invalid: %s" % ex
out = load(base)
print("load_new", len(out), sorted(set(x["stop"] for x in out)), all(not x["terminable"] for x in out if x["exe_state"] == "unreadable"))
legacy = [(kk, v) for kk, v in base if not any(kk.endswith("." + c) for c in L.CLASS_KEYS)]
out = load(legacy)
print("load_legacy", len(out), sorted(set(x["owner"] for x in out)), [x["terminable"] for x in out] == [dict(base)["proc.%d.terminable" % (i + 1)] == "yes" for i in range(len(out))])
partial = [(kk, v) for kk, v in base if kk != "proc.1.stop"]
print("load_partial", load(partial))
bad = [(kk, ("bogus" if kk == "proc.1.owner" else v)) for kk, v in base]
print("load_badvalue", load(bad))
forced = [(kk, ("yes" if kk == "proc.1.terminable" else v)) for kk, v in base]
out = load(forced)
print("load_forced", dict(base)["proc.1.stop"], out[0]["terminable"])
print("sigkill_in_log", any("SIGKILL" in x and "not sent" not in x for x in logs))
PYEOF
    local u="${CASE_DIR}/unit.out"
    chk() { grep -qE -- "$1" "${u}" && ok "$2" || { ng "$2 (expected: $1)"; sed 's/^/      | /' "${u}" | tail -60; }; }
    chk '^real exe=EACCES cwd=EACCES root=EACCES stat=readable status=readable cmdline=readable$' "real EACCES on exe/cwd/root; stat/status/cmdline readable"
    chk '^cls1 owner=child ident=ok exe=unreadable pidfd=held stop=supervisor_only role=other$' "direct child: owner=child, pidfd held, supervisor-only stop"
    chk '^pairs1 terminable=no stop=supervisor_only$' "exe-unreadable record is not terminable by stop-tracked"
    chk '^readonly1 running$' "read-only state by pid/starttime/uid/boot_id"
    chk '^term1 signalled$' "SIGTERM via the held pidfd"
    chk '^exit1 exited -15 False$' "exit confirmed (terminated by SIGTERM)"
    chk '^log1 True$' "log distinguishes exe-unreadable stop"
    chk '^dfork ppid_is_me=True own_session=True$' "double fork + setsid: adopted by the subreaper"
    chk '^cls2 owner=adopted ident=ok exe=unreadable pidfd=held stop=supervisor_only$' "adopted orphan tracked"
    chk '^exit2 exited False$' "adopted orphan stopped"
    chk '^cls3 owner=descendant ' "grandchild with a live parent: owner=descendant"
    chk '^exit3 exited False$' "grandchild stopped"
    chk '^cls4 owner=unconfirmed .*stop=none role=untrackable note=starts before supervisor$' "pre-existing (older) process: untrackable"
    chk '^term4 unidentified True$' "pre-existing process not signalled"
    chk '^cls5 owner=unconfirmed .*stop=none role=untrackable note=ownership not confirmed' "ownership unconfirmable: untrackable"
    chk '^term5 unidentified True$' "unowned process not signalled"
    chk '^rec6 False True$' "pid reused between reads (simulated): not recorded as the old process"
    chk '^cls6b .*stop=none note=ownership not confirmed \(parent chain does not reach supervisor\)$' "parent changed after pidfd (simulated): untrackable"
    chk '^term6b unidentified True$' "reparented process not signalled"
    chk '^cls6c .*stop=none note=ownership not confirmed \(ancestor newer than child \(pid reuse\)\)$' "ancestor pid reuse (simulated): untrackable"
    chk '^cls7 .*pidfd=none stop=none note=pidfd not obtained' "pidfd failure (simulated): untrackable"
    chk '^term7 unidentified True$' "no pidfd: not signalled"
    chk '^cls7b .*stop=none note=pidfd not obtained \(pidfd_open: EPERM\)$' "pidfd_open error (simulated): untrackable"
    chk '^cls8 owner=unconfirmed ident=unreadable .*note=identity unreadable' "stat/status unreadable (simulated): untrackable"
    chk '^cls9 .*stop=none note=exe unreadable and uid/euid differ from supervisor$' "uid differs (simulated): untrackable"
    chk '^term10a unidentified .*ownership not confirmed.* True$' "ownership re-check fails at stop: not signalled"
    chk '^term10b unidentified unidentified \(reused\) True$' "identity re-check fails at stop: not signalled"
    chk '^term10c signalled True$' "re-check ok: SIGTERM via the same pidfd"
    chk '^exit10 exited False$' "stopped after re-check"
    chk '^exit11 running True$' "SIGTERM ignored: left running (no SIGKILL)"
    chk '^cls12a owner=adopted ident=ok exe=ok pidfd=held stop=supervisor_and_tracked$' "readable at first"
    chk '^cls12b owner=adopted ident=ok exe=unreadable pidfd=held stop=supervisor_only exe_kept=True$' "became unreadable after recording: supervisor-only"
    chk '^exit12 exited$' "stopped after becoming unreadable"
    chk '^load_new [0-9]+ .* True$' "new tracked format loads; exe-unreadable entries not terminable"
    chk "^load_legacy [0-9]+ \['legacy'\] True$" "legacy tracked (no classification keys) loads unchanged"
    chk '^load_partial invalid: entry 1 classification incomplete$' "partial classification rejected"
    chk '^load_badvalue invalid: entry 1 owner$' "invalid classification value rejected"
    chk '^load_forced supervisor_only False$' "terminable=yes with stop=supervisor_only is not honoured"
    chk '^sigkill_in_log False$' "no SIGKILL"
    end_case
}

# Muse と同じ流れ: activate の途中で dumpable でないブローカーが起動 → cleanup で監視プロセスが停止して 0
t_nondumpable_activate() {
    begin nondumpable_activate || return 0
    fast_env
    run_np prepare; expect_rc 0
    touch "${R}/stub/approve" "${R}/stub/broker-nondumpable"
    run_np login --user-ready; expect_rc 0
    echo ok-broker >"${R}/stub/mode.license-activate"
    run_np activate; expect_rc 0; expect_phase activated
    wait_file "${R}/stub/nd-broker-pids" 50 || ng "nd broker not started"
    local br; br="$(nd_pids | head -n 1)"
    sleep 0.6
    expect_alive "${br}" "broker left running after activate"
    expect_real_eacces "${br}"
    local c; c="$(tracked_class "${br}")"
    [[ "${c}" == "role=broker owner=adopted ident=ok exe=unreadable pidfd=held stop=supervisor_only terminable=no state=running" ]] \
        && ok "broker tracked: ${c}" || ng "broker class: ${c:-<not tracked>}"
    grep -q "tracked pid=${br} role=broker exe=unreadable owner=adopted .*stop=supervisor_only (exe unreadable; ownership, identity and pidfd verified)" "$(sup_log_file)" \
        && ok "log: exe unreadable but ownership+pidfd verified" || ng "log line missing"
    grep -q "UNTRACKABLE descendant pid=${br} " "$(sup_log_file)" && ng "broker logged as untrackable" || ok "broker not logged as untrackable"
    run_np status; expect_rc 0
    expect_out "PID ${br} broker running"
    expect_out "所有=adopted 同一性=ok exe=読み取り不能 pidfd=保持 停止=監視プロセスのみ"
    run_np cleanup; expect_rc 0; expect_phase cleaned; expect_no_iso; expect_no_daemons
    expect_dead "${br}" "non-dumpable broker stopped"
    grep -q "broker-term ${br}" "${R}/stub/cli-term" && ok "broker received SIGTERM (handler ran)" || ng "broker-term missing"
    grep -q "SIGTERM -> pid=${br} role=broker (exe unreadable; identity and ownership re-verified; held pidfd)" "$(sup_log_file)" \
        && ok "stopped via the held pidfd after re-verification" || ng "SIGTERM log"
    grep -q 'SIGKILL\b.*sent\|kill -9' "$(sup_log_file)" && ng "SIGKILL in log" || ok "no SIGKILL"
    end_case

    # 記録の後に dumpable でなくなるブローカー（login 中）: 停止の順序 CLI → ブローカー を保って 0
    begin nondumpable_late_login || return 0
    fast_env
    run_np prepare; expect_rc 0
    touch "${R}/stub/broker-nondumpable" "${R}/stub/broker-nd-late"
    echo hang-broker >"${R}/stub/mode.auth-login"
    run_np login --user-ready --detach; expect_rc 0
    wait_file "${R}/stub/nd-late-done" 50 || ng "broker did not become non-dumpable"
    br="$(nd_pids | head -n 1)"
    sleep 0.6
    expect_real_eacces "${br}"
    c="$(tracked_class "${br}")"
    [[ "${c}" == "role=broker "*"exe=unreadable pidfd=held stop=supervisor_only terminable=no state=running" ]] \
        && ok "broker tracked: ${c}" || ng "broker class: ${c:-<not tracked>}"
    grep -q "tracked pid=${br} exe became unreadable" "$(sup_log_file)" && ok "log: became unreadable after recording" || ng "log missing"
    run_np cleanup; expect_rc 0; expect_phase aborted; expect_no_iso; expect_no_daemons
    expect_dead "${br}" "broker stopped"
    awk '/stop: start/{ on = 1 } on && /SIGTERM -> /{ for (i = 1; i <= NF; i++) if ($i ~ /^role=/) print $i }' "$(sup_log_file)" | tr '\n' ' ' >"${CASE_DIR}/stop-order"
    grep -qE '^role=unity-cli role=broker .*role=dbus-daemon $' "${CASE_DIR}/stop-order" \
        && ok "stop order: unity-cli, broker, ..., dbus ($(cat "${CASE_DIR}/stop-order"))" || ng "stop order $(cat "${CASE_DIR}/stop-order")"
    end_case

    # SIGTERM を無視する dumpable でないブローカー: SIGTERM だけを送り、残れば 88（cleanup_pending）。終了すれば再実行で 0
    begin nondumpable_ignore_term || return 0
    fast_env
    run_np prepare; expect_rc 0
    touch "${R}/stub/broker-nondumpable" "${R}/stub/broker-ignore-term"
    echo hang-broker >"${R}/stub/mode.auth-login"
    run_np login --user-ready --detach; expect_rc 0
    wait_file "${R}/stub/nd-broker-pids" 50 || ng "nd broker not started"
    br="$(nd_pids | head -n 1)"
    sleep 0.6
    run_np cleanup; expect_rc 88; expect_phase cleanup_pending; expect_iso
    expect_alive "${br}" "TERM-ignoring broker not killed (no SIGKILL)"
    grep -q "SIGTERM -> pid=${br} role=broker (exe unreadable" "$(sup_log_file)" && ok "SIGTERM sent once via pidfd" || ng "no SIGTERM log"
    grep -q "pid=${br} (broker) did not exit within .*SIGKILL is not sent" "$(sup_log_file)" && ok "reported as not exited" || ng "not_exited log"
    run_np cleanup; expect_rc 88; expect_phase cleanup_pending; expect_alive "${br}" "still not killed on re-run"
    kill -KILL "${br}"; expect_dead "${br}" "killed by the test harness"
    run_np cleanup; expect_rc 0; expect_phase aborted; expect_no_iso
    end_case

    # ブローカーの再生成（CLI の終了処理・ブローカー自身）: すべて dumpable でなくても走査し直して停止する
    begin nondumpable_respawn || return 0
    fast_env
    run_np prepare; expect_rc 0
    touch "${R}/stub/broker-nondumpable" "${R}/stub/cli-spawn-broker-on-term" "${R}/stub/broker-respawn-once"
    echo hang-broker >"${R}/stub/mode.auth-login"
    run_np login --user-ready --detach; expect_rc 0
    wait_file "${R}/stub/nd-broker-pids" 50 || ng "nd broker not started"
    sleep 0.6
    run_np cleanup; expect_rc 0; expect_phase aborted; expect_no_iso; expect_no_daemons
    local n b; n="$(nd_pids | wc -l)"
    (( n >= 3 )) && ok "non-dumpable brokers incl. respawns (${n})" || ng "brokers ${n}"
    while read -r b; do expect_dead "${b}" "broker ${b}"; done < <(nd_pids)
    local nb; nb="$(grep -c 'SIGTERM -> .*role=broker (exe unreadable' "$(sup_log_file)")"
    (( nb >= 3 )) && ok "all non-dumpable brokers stopped by the supervisor (${nb})" || ng "broker SIGTERMs ${nb}"
    end_case

    # 監視プロセスの消失後: exe を読めないブローカーへ自動ではシグナルを送らない（88）。終了すれば 0
    begin nondumpable_supervisor_lost || return 0
    fast_env
    run_np prepare; expect_rc 0
    touch "${R}/stub/broker-nondumpable"
    echo hang-broker >"${R}/stub/mode.auth-login"
    run_np login --user-ready --detach; expect_rc 0
    wait_file "${R}/stub/nd-broker-pids" 50 || ng "nd broker not started"
    br="$(nd_pids | head -n 1)"
    local cli sup; cli="$(cli_pid_of auth-login)"; sup="$(state_val supervisor_pid)"
    sleep 0.6
    kill -KILL "${sup}"; sleep 0.5
    run_np cleanup; expect_rc 88; expect_phase cleanup_pending; expect_iso
    expect_out '追跡記録に基づいて'
    expect_out "終了を確認できないプロセス: ${br} broker exe_unreadable_no_signal"
    expect_out "exe を読めないプロセス"
    expect_alive "${br}" "exe-unreadable broker not signalled after supervisor loss"
    expect_dead "${cli}" "CLI (exe readable) stopped from the tracked record"
    grep -q "broker-term ${br}" "${R}/stub/cli-term" && ng "broker signalled" || ok "broker received no signal"
    run_np status; expect_rc 0; expect_out "停止=監視プロセスのみ"; expect_out '後片付けの要否 : yes'
    kill -TERM "${br}"; expect_dead "${br}" "exited (terminated by the test harness)"
    run_np cleanup; expect_rc 0; expect_phase aborted; expect_no_iso; expect_no_daemons
    end_case

    # 同じ名前・引数の追跡外のプロセス（開始前から存在する／開始後に別系統で起動）には送らない
    begin nondumpable_untracked_same_cmdline || return 0
    fast_env
    mkdir -p "${R}/stub/decoy"
    nd_np python3 -I "${R}/home/hatch/bin/nd_broker.py" --internal-auth-broker-serve "${R}/stub/decoy" </dev/null >/dev/null 2>&1 &
    wait_file "${R}/stub/decoy/nd-broker-pids" 50 || ng "decoy not started"
    local pre; pre="$(head -n 1 "${R}/stub/decoy/nd-broker-pids")"; CASE_PIDS+=("${pre}")
    run_np prepare; expect_rc 0
    touch "${R}/stub/approve" "${R}/stub/broker-nondumpable"
    run_np login --user-ready; expect_rc 0
    echo ok-broker >"${R}/stub/mode.license-activate"
    run_np activate; expect_rc 0
    br="$(nd_pids | head -n 1)"
    # 開始後に、監視プロセスの子孫ではない系統で同じ名前・引数のプロセスを起動する
    nd_np python3 -I "${R}/home/hatch/bin/nd_broker.py" --internal-auth-broker-serve "${R}/stub/decoy" </dev/null >/dev/null 2>&1 &
    for (( i = 0; i < 50; i++ )); do [[ "$(wc -l <"${R}/stub/decoy/nd-broker-pids")" -ge 2 ]] && break; sleep 0.1; done
    local post; post="$(sed -n 2p "${R}/stub/decoy/nd-broker-pids")"; CASE_PIDS+=("${post}")
    [[ "$(cat "/proc/${post}/comm")" == "$(cat "/proc/${br}/comm")" ]] && ok "same comm ($(cat "/proc/${br}/comm"))" || ng "comm differs"
    [[ -z "$(tracked_class "${pre}")" && -z "$(tracked_class "${post}")" ]] && ok "same-cmdline processes not tracked" || ng "decoy tracked"
    run_np cleanup
    expect_dead "${br}" "tracked broker stopped"
    expect_alive "${pre}" "pre-existing same-cmdline process not signalled"
    expect_alive "${post}" "untracked same-cmdline process not signalled"
    [[ ! -e "${R}/stub/decoy/cli-term" ]] && ok "no SIGTERM to untracked processes" || ng "decoy signalled: $(cat "${R}/stub/decoy/cli-term")"
    # 開始後に出現した読み取れない追跡外のプロセスは、隔離ディレクトリを参照しないことを確認できないため 88（従来どおり）
    expect_rc 88; expect_out "確認できないプロセスがあります: PID ${post}"
    kill -TERM "${post}"; expect_dead "${post}" "decoy exited"
    run_np cleanup; expect_rc 0; expect_no_iso
    expect_alive "${pre}" "pre-existing process still not signalled"
    end_case

    # 追跡記録の件数の上限: dumpable でないブローカーの記録も件数に数え、上限に達しても記録を続け、cleanup で停止できる
    begin nondumpable_tracked_limit || return 0
    fast_env
    # 準備直後の件数を一度測り、上限をその件数 + 1（Unity CLI の記録で上限に達する）にして準備し直す
    run_np prepare; expect_rc 0
    local n0; n0="$(tracked_count)"
    run_np cleanup; expect_rc 0
    EXTRA_ENV+=(CC_MUSE_RESTORE_TEST_SUP_FLAGS="tracked-limit=$((n0 + 1))")
    run_np prepare; expect_rc 0
    [[ "$(tracked_count)" == "${n0}" ]] && ok "baseline count ${n0}" || ng "count after prepare $(tracked_count) != ${n0}"
    touch "${R}/stub/broker-nondumpable"
    echo hang-broker >"${R}/stub/mode.auth-login"
    run_np login --user-ready --detach; expect_rc 0
    wait_file "${R}/stub/nd-broker-pids" 50 || ng "nd broker not started"
    br="$(nd_pids | head -n 1)"
    sleep 0.8
    (( $(tracked_count) > n0 + 1 )) && ok "records continue past the job limit ($(tracked_count) > $((n0 + 1)))" || ng "count $(tracked_count)"
    [[ "$(tracked_class "${br}")" == *"stop=supervisor_only"* ]] && ok "broker tracked at the limit" || ng "broker class $(tracked_class "${br}")"
    [[ "$(self_val tracked_limit)" == job_limit_reached:* ]] && ok "limit recorded ($(self_val tracked_limit))" || ng "tracked_limit=$(self_val tracked_limit)"
    run_np cleanup; expect_rc 0; expect_phase aborted; expect_no_iso; expect_no_daemons
    expect_dead "${br}" "broker stopped at the limit"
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
t_scan_pid_reuse
t_login_preconditions
t_login_detach_wait
t_login_nodetach
t_login_fail
t_login_no_url
t_login_timeout_limit
t_login_term_ignored
t_login_unknown_cleanup
t_login_wait_interrupt
t_login_interrupt_before_url
t_login_result_files
t_login_heartbeat_stale
t_login_supervisor_killed
t_cleanup_during_cli
t_cleanup_during_login_cli
t_cleanup_broker_term_ignored
t_broker_holds_pipe
t_activate_normal
t_activate_failures
t_activate_status_mismatch
t_activate_interrupt
t_verify_cases
t_verify_license_file_only
t_run_not_tty
t_run_normal
t_run_user_not_ready
t_run_failure
t_run_interrupt
t_job_lock_contention
t_job_existing_processes
t_tracked_limit_refuse
t_tracked_limit_hard
t_tracked_oversize
t_login_url_timeout_cli_alive
t_login_wait_expiry_cli_alive
t_login_interrupt_cli_alive
t_stop_order_cli_broker
t_stop_broker_respawn
t_stop_cli_ignores_term
t_nondumpable_unit
t_nondumpable_activate

echo
echo "passed: ${PASSED}, failed: ${FAILED}"
(( FAILED == 0 )) || { printf 'failed: %s\n' "${FAILED_NAMES[@]}"; echo "work dir: ${WORK}"; exit 1; }
rm -rf "${WORK}"
exit 0
