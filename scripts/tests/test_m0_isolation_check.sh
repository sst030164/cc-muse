#!/usr/bin/env bash
# ok・ng は常に 0 を返すため A && ok || ng の形を使う。ps の出力は意図して grep する
# shellcheck disable=SC2015,SC2009
# m0_isolation_check.py のコンテナ用テスト（Claude Code の作業コンテナ専用。Muse では実行しない）。
#
# 前提: root で実行し、dbus-daemon・dbus-send・gnome-keyring-daemon・secret-tool が導入済みであること
#       （テスト環境でだけ apt-get install -y --no-install-recommends dbus gnome-keyring libsecret-tools）。
# 既存の環境には触れない: 既存キーリング・既存セッションバスは、このテストが作業ディレクトリ内に作る擬似のものを使う。
#
# 使い方: bash scripts/tests/test_m0_isolation_check.sh [作業ディレクトリ]
set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
M0="$HERE/m0_isolation_check.py"
WORK=${1:-$(mktemp -d)}
mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd)

if [[ -d /home/hatch/tools ]]; then
  echo "このテストは Claude Code の作業コンテナ専用です（/home/hatch/tools があるため中止）" >&2
  exit 2
fi
if [[ $(id -u) -ne 0 ]]; then
  echo "root で実行してください" >&2
  exit 2
fi
for t in dbus-daemon dbus-send gnome-keyring-daemon secret-tool; do
  command -v "$t" >/dev/null || { echo "missing: $t" >&2; exit 2; }
done

PASSED=0
FAILED=0
FAILED_NAMES=()
ok() { echo "  ok: $*"; }
ng() { echo "  NG: $*"; CASE_FAILED=1; }

begin() {
  CASE=$1
  CASE_FAILED=0
  CASE_DIR="$WORK/$CASE"
  rm -rf "$CASE_DIR"
  mkdir -p "$CASE_DIR"
  LOGROOT="$CASE_DIR/logs"
  echo "== $CASE"
  # 実行前の /tmp/cc-muse-m0.* と、dbus-daemon・gnome-keyring-daemon の PID を記録
  compgen -G "/tmp/cc-muse-m0.*" >"$CASE_DIR/tmp_before.txt" || true
  live_daemons >"$CASE_DIR/daemons_before.txt"
}

end_case() {
  if [[ $CASE_FAILED -eq 0 ]]; then
    PASSED=$((PASSED + 1)); echo "  => PASS"
  else
    FAILED=$((FAILED + 1)); FAILED_NAMES+=("$CASE"); echo "  => FAIL"
  fi
}

# 生存している（ゾンビでない）dbus-daemon・gnome-keyring-daemon の PID
live_daemons() { ps -eo pid=,stat=,comm= | awk '$2 !~ /^Z/ && ($3 == "dbus-daemon" || $3 == "gnome-keyring-d") {print $1}' | sort; }

result_dir() { find "$LOGROOT" -mindepth 1 -maxdepth 1 -type d | sort | tail -n 1; }

check_status() { # check_status ID EXPECTED
  local got
  got=$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["checks"].get(sys.argv[2],{}).get("status","ABSENT"))' \
    "$(result_dir)/result.json" "$1" 2>/dev/null)
  if [[ $got == "$2" ]]; then ok "$1=$got"; else ng "$1 expected $2, got $got"; fi
}

check_rc() { if [[ $1 -eq $2 ]]; then ok "exit $1"; else ng "exit expected $2, got $1"; fi; }

check_no_residue() {
  local now
  now=$(compgen -G "/tmp/cc-muse-m0.*" || true)
  if [[ $now == "$(cat "$CASE_DIR/tmp_before.txt")" ]]; then ok "no new /tmp/cc-muse-m0.*"; else ng "residual tmp dir: $now"; fi
  live_daemons >"$CASE_DIR/daemons_after.txt"
  local extra
  extra=$(comm -13 "$CASE_DIR/daemons_before.txt" "$CASE_DIR/daemons_after.txt")
  if [[ -z $extra ]]; then ok "no new dbus-daemon/gnome-keyring-daemon"; else ng "residual daemons: $extra"; fi
  if grep -q 'SIGKILL\|signal 9' "$(result_dir)/m0.log" 2>/dev/null && ! grep -q '"sigkill_sent": false' "$(result_dir)/result.json"; then
    ng "SIGKILL mentioned"
  fi
}

check_no_secret_in_ps() { # 44 文字の base64（32 バイト）・32 文字（24 バイト）がコマンドライン・環境変数に無いこと
  local hits=0 d
  for d in /proc/[0-9]*; do
    if tr '\0' '\n' <"$d/cmdline" 2>/dev/null | grep -Eq '^[A-Za-z0-9+/]{43}=$|^[A-Za-z0-9+/]{32}$'; then hits=$((hits + 1)); fi
  done
  if [[ $hits -eq 0 ]]; then ok "no base64 secret-like argv"; else ng "secret-like argv found ($hits)"; fi
  # 検証プログラムと、それが起動したプロセス（引数に隔離ディレクトリのパスを含む）の引数を確認する
  if ps -eo args | grep -E 'm0_isolation_check|cc-muse-m0\.' | grep -v grep | grep -E '(^| )([A-Za-z0-9+/]{43}=|[A-Za-z0-9+/]{32})( |$)' >/dev/null; then ng "ps -eo args shows secret-like value"; else ok "ps -eo args clean"; fi
}

wait_pause() { # wait_pause PHASE -> pause file path
  local f
  for _ in $(seq 1 300); do
    f=$(compgen -G "$LOGROOT/*/pause.$1" | head -n 1 || true)
    if [[ -n $f ]]; then echo "$f"; return 0; fi
    sleep 0.1
  done
  return 1
}

run_m0() { timeout 180 python3 -I "$M0" --log-root "$LOGROOT" "$@" >"$CASE_DIR/stdout.txt" 2>"$CASE_DIR/stderr.txt"; }

# 擬似の既存環境: HOME 配下のキーリング、既存のセッションバスとそのキーリングデーモン
setup_existing_env() {
  FAKE_HOME="$WORK/fake-home"
  rm -rf "$FAKE_HOME"
  mkdir -p "$FAKE_HOME/.local/share/keyrings" "$WORK/fake-xdg-data/keyrings" "$WORK/fake-runtime"
  chmod 700 "$WORK/fake-runtime"
  printf 'dummy' >"$FAKE_HOME/.local/share/keyrings/login.keyring"
  printf 'dummy2' >"$FAKE_HOME/.local/share/keyrings/other.keyring"
  touch -d '2020-01-01' "$FAKE_HOME/.local/share/keyrings/"*
  EXIST_BUS_SOCK="$WORK/fake-runtime/bus"
  rm -f "$EXIST_BUS_SOCK"
  dbus-daemon --session --fork --print-pid=1 --address="unix:path=$EXIST_BUS_SOCK" </dev/null >"$WORK/existing_bus.pid" 2>/dev/null
  sleep 0.5
  EXIST_BUS_PID=$(head -n 1 "$WORK/existing_bus.pid")
  EXIST_BUS="unix:path=$EXIST_BUS_SOCK"
  printf 'existing-pass' | env DBUS_SESSION_BUS_ADDRESS="$EXIST_BUS" XDG_RUNTIME_DIR="$WORK/fake-runtime" \
    XDG_DATA_HOME="$WORK/fake-xdg-data" gnome-keyring-daemon --unlock --components=secrets >/dev/null 2>&1
  sleep 1
  EXIST_KR_PID=$(dbus-send --bus="$EXIST_BUS" --print-reply --dest=org.freedesktop.DBus /org/freedesktop/DBus \
    org.freedesktop.DBus.GetConnectionUnixProcessID string:org.freedesktop.secrets 2>/dev/null | awk '/uint32/{print $2}')
  ls -l --time-style=+%s.%N "$FAKE_HOME/.local/share/keyrings" "$WORK/fake-xdg-data/keyrings" >"$WORK/existing_before.txt"
  echo "existing bus pid=$EXIST_BUS_PID keyring pid=$EXIST_KR_PID"
}

teardown_existing_env() {
  [[ -n ${EXIST_KR_PID:-} ]] && kill -TERM "$EXIST_KR_PID" 2>/dev/null
  [[ -n ${EXIST_BUS_PID:-} ]] && kill -TERM "$EXIST_BUS_PID" 2>/dev/null
  sleep 0.5
}

existing_env_intact() {
  if kill -0 "$EXIST_BUS_PID" 2>/dev/null && kill -0 "$EXIST_KR_PID" 2>/dev/null; then ok "existing bus/keyring alive"; else ng "existing bus/keyring died"; fi
  local owner
  owner=$(dbus-send --bus="$EXIST_BUS" --print-reply --dest=org.freedesktop.DBus /org/freedesktop/DBus \
    org.freedesktop.DBus.GetConnectionUnixProcessID string:org.freedesktop.secrets 2>/dev/null | awk '/uint32/{print $2}')
  if [[ $owner == "$EXIST_KR_PID" ]]; then ok "existing secrets owner unchanged ($owner)"; else ng "existing owner changed: $owner"; fi
  ls -l --time-style=+%s.%N "$FAKE_HOME/.local/share/keyrings" "$WORK/fake-xdg-data/keyrings" >"$WORK/existing_after.txt"
  if diff -q "$WORK/existing_before.txt" "$WORK/existing_after.txt" >/dev/null; then ok "existing keyring files unchanged"; else ng "existing keyring files changed"; fi
}

with_existing() { env HOME="$FAKE_HOME" DBUS_SESSION_BUS_ADDRESS="$EXIST_BUS" XDG_DATA_HOME="$WORK/fake-xdg-data" "$@"; }
# バックグラウンド実行用（関数を & で起動すると $! がサブシェルになるため、単純コマンドで起動する）
existing_env_cmd() { EXIST_ENV=(env HOME="$FAKE_HOME" DBUS_SESSION_BUS_ADDRESS="$EXIST_BUS" XDG_DATA_HOME="$WORK/fake-xdg-data"); }

# ---------------------------------------------------------------------------
echo "work dir: $WORK"
setup_existing_env
existing_env_cmd

# 1. 正常系（擬似の既存キーリング・既存セッションバスあり）
begin normal
with_existing timeout 180 python3 -I "$M0" --log-root "$LOGROOT" >"$CASE_DIR/stdout.txt" 2>"$CASE_DIR/stderr.txt"
rc=$?
check_rc $rc 0
for c in P0 C1 C2 C3 D0 I1 I2 I3 I4 I5 I6 I7 I8 T1 T2 T3 R1 N1 S1; do check_status $c PASS; done
grep -q 'M0 PASS (exit 0)' "$CASE_DIR/stdout.txt" && ok "summary verdict" || ng "summary verdict"
if python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); b=d["checks"]["I7"]["detail"]["buses"]; v=list(b.values())[0]; sys.exit(0 if v["before"]["pid"]==int(sys.argv[2]) else 1)' \
   "$(result_dir)/result.json" "$EXIST_KR_PID"; then ok "I7 saw existing owner"; else ng "I7 did not see existing owner"; fi
if python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); n=[p["pid"] for p in d["checks"]["N1"]["detail"]["preexisting"]]; sys.exit(0 if all(int(x) in n for x in sys.argv[2:]) else 1)' \
   "$(result_dir)/result.json" "$EXIST_BUS_PID" "$EXIST_KR_PID"; then ok "N1 recorded preexisting daemons"; else ng "N1 missing preexisting daemons"; fi
for f in "$(result_dir)"/*; do
  m=$(stat -c %a "$f"); [[ $m == 600 ]] || ng "mode $m: $f"
done
[[ $(stat -c %a "$(result_dir)") == 700 ]] && ok "log dir 0700" || ng "log dir mode"
existing_env_intact
check_no_residue
end_case

# 2. 中断: 各フェーズで SIGINT・SIGTERM
for phase in after_dbus after_keyring after_store before_cleanup; do
  for sig in INT TERM; do
    begin "interrupt_${phase}_${sig}"
    # timeout を挟まず、$! が m0 本体の PID になるようにする（env は exec する）
    "${EXIST_ENV[@]}" python3 -I "$M0" --log-root "$LOGROOT" --test-pause-at "$phase" \
      >"$CASE_DIR/stdout.txt" 2>"$CASE_DIR/stderr.txt" &
    pid=$!
    if pf=$(wait_pause "$phase"); then
      if grep -q m0_isolation_check "/proc/$pid/cmdline" 2>/dev/null; then ok "signal target is m0 itself (pid $pid)"; else ng "signal target is not m0"; fi
      if [[ $phase == after_keyring ]]; then check_no_secret_in_ps; fi
      kill -s "$sig" "$pid"
      if [[ $phase == before_cleanup ]]; then sleep 0.5; rm -f "$pf"; fi
    else
      ng "pause file not found"
      kill -TERM "$pid"
    fi
    wait "$pid"; rc=$?
    # before_cleanup では、後片付け中のシグナルは記録だけされ、後片付けは最後まで行われる
    [[ $sig == INT ]] && exp=130 || exp=143
    check_rc "$rc" "$exp"
    check_status T2 PASS
    check_status T3 PASS
    check_status R1 PASS
    check_status I6 PASS
    check_status I7 PASS
    check_status N1 PASS
    grep -q 'M0 FAIL' "$CASE_DIR/stdout.txt" && ok "verdict FAIL on interrupt" || ng "verdict"
    existing_env_intact
    check_no_residue
    end_case
  done
done

# 3. --address を無視する dbus-daemon（I1 で停止し、フォールバックしない。キーリングは起動しない）
begin dbus_ignores_address
mkdir -p "$CASE_DIR/bin"
cat >"$CASE_DIR/bin/dbus-daemon" <<'EOF'
#!/bin/bash
args=()
for a in "$@"; do [[ $a == --address=* ]] || args+=("$a"); done
exec /usr/bin/dbus-daemon "${args[@]}"
EOF
chmod 755 "$CASE_DIR/bin/dbus-daemon"
with_existing timeout 180 python3 -I "$M0" --log-root "$LOGROOT" --test-bin-dir "$CASE_DIR/bin" \
  >"$CASE_DIR/stdout.txt" 2>"$CASE_DIR/stderr.txt"
rc=$?
check_rc $rc 1
check_status I1 FAIL
check_status I3 NOT_RUN
check_status T2 PASS
check_status R1 PASS
if grep -q 'gnome-keyring-daemon launcher' "$(result_dir)/m0.log"; then ng "keyring started after I1 failure"; else ok "keyring not started (no fallback)"; fi
existing_env_intact
check_no_residue
end_case

# 4. 既存キーリングのファイルを途中で変更（I6 で検出し、何も削除・復元しない）
begin existing_keyring_modified
"${EXIST_ENV[@]}" python3 -I "$M0" --log-root "$LOGROOT" --test-pause-at after_store \
  >"$CASE_DIR/stdout.txt" 2>"$CASE_DIR/stderr.txt" &
pid=$!
if pf=$(wait_pause after_store); then
  printf 'modified' >>"$FAKE_HOME/.local/share/keyrings/other.keyring"
  rm -f "$pf"
else
  ng "pause file not found"
fi
wait "$pid"; rc=$?
check_rc $rc 1
check_status I6 FAIL
check_status R1 PASS
if [[ -f $FAKE_HOME/.local/share/keyrings/other.keyring && $(cat "$FAKE_HOME/.local/share/keyrings/other.keyring") == dummy2modified ]]; then
  ok "changed file kept as is"; else ng "changed file was touched"; fi
[[ -f $FAKE_HOME/.local/share/keyrings/login.keyring ]] && ok "other files kept" || ng "file deleted"
grep -q 'other.keyring' "$(result_dir)/result.json" && ok "change reported" || ng "change not reported"
check_no_residue
end_case
# 既存の擬似環境を元に戻す（テスト用のファイル）
printf 'dummy2' >"$FAKE_HOME/.local/share/keyrings/other.keyring"
touch -d '2020-01-01' "$FAKE_HOME/.local/share/keyrings/"*
ls -l --time-style=+%s.%N "$FAKE_HOME/.local/share/keyrings" "$WORK/fake-xdg-data/keyrings" >"$WORK/existing_before.txt"

# 5. SIGTERM で終了しないキーリングデーモンのスタブ（SIGKILL を送らずに exit 4、隔離ディレクトリを残す）
begin term_ignored
mkdir -p "$CASE_DIR/bin"
cat >"$CASE_DIR/bin/gnome-keyring-daemon" <<'EOF'
#!/bin/bash
if [[ ${1:-} == --version ]]; then echo "gnome-keyring-daemon stub"; exit 0; fi
cat >/dev/null
( trap '' TERM; exec sleep 40 ) </dev/null >/dev/null 2>&1 &
echo "GNOME_KEYRING_CONTROL=$XDG_RUNTIME_DIR/keyring"
exit 0
EOF
chmod 755 "$CASE_DIR/bin/gnome-keyring-daemon"
with_existing timeout 180 python3 -I "$M0" --log-root "$LOGROOT" --test-bin-dir "$CASE_DIR/bin" \
  >"$CASE_DIR/stdout.txt" 2>"$CASE_DIR/stderr.txt"
rc=$?
check_rc $rc 4
check_status T2 FAIL
check_status R1 FAIL
if python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); t=d["checks"]["T2"]["detail"]; sys.exit(0 if t["sigkill_sent"] is False and t["not_exited_after_15s"] else 1)' "$(result_dir)/result.json"; then
  ok "not exited reported, no SIGKILL"; else ng "T2 detail"; fi
left=$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["info"]["tmp_dir"])' "$(result_dir)/result.json")
[[ -d $left ]] && ok "tmp dir kept while process remains" || ng "tmp dir removed"
# テスト後始末（テストが作ったものだけ）
spid=$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(" ".join(str(x["pid"]) for x in d["checks"]["T2"]["detail"]["not_exited_after_15s"]))' "$(result_dir)/result.json")
for p in $spid; do [[ $(cat /proc/"$p"/comm 2>/dev/null) == sleep ]] && kill -KILL "$p"; done
sleep 0.3
[[ $left == /tmp/cc-muse-m0.* && -d $left ]] && rm -rf "$left"
check_no_residue
end_case

# 5b. パッケージ確認（--version）で子孫を残すスタブ: subreaper を最初に設定するため、後片付けで捕捉・停止されること
begin version_check_forks
mkdir -p "$CASE_DIR/bin"
cat >"$CASE_DIR/bin/gnome-keyring-daemon" <<'EOF2'
#!/bin/bash
if [[ ${1:-} == --version ]]; then
  ( exec sleep 30 ) </dev/null >/dev/null 2>&1 &
  echo "gnome-keyring-daemon stub"
  exit 0
fi
exec /usr/bin/gnome-keyring-daemon "$@"
EOF2
chmod 755 "$CASE_DIR/bin/gnome-keyring-daemon"
with_existing timeout 180 python3 -I "$M0" --log-root "$LOGROOT" --test-bin-dir "$CASE_DIR/bin" \
  >"$CASE_DIR/stdout.txt" 2>"$CASE_DIR/stderr.txt"
check_rc $? 0
check_status T2 PASS
check_status R1 PASS
if grep -q 'role=other-descendant' "$(result_dir)/m0.log"; then ok "forked child of version check was tracked"; else ng "forked child not tracked"; fi
if pgrep -f '^sleep 30$' >/dev/null; then ng "sleep from version check escaped"; else ok "no escaped process"; fi
check_no_residue
end_case

# 5c. コマンドの不足（このテストのマウント名前空間の中だけで secret-tool を隠す）: P0 FAIL、exit 3、何も起動しない
begin missing_tool
# shellcheck disable=SC2016  # $1・$2 は bash -c の位置引数
unshare -m env HOME="$FAKE_HOME" DBUS_SESSION_BUS_ADDRESS="$EXIST_BUS" XDG_DATA_HOME="$WORK/fake-xdg-data" \
  bash -c 'mount --bind /dev/null /usr/bin/secret-tool && exec timeout 120 python3 -I "$1" --log-root "$2"' _ "$M0" "$LOGROOT" \
  >"$CASE_DIR/stdout.txt" 2>"$CASE_DIR/stderr.txt"
check_rc $? 3
check_status P0 FAIL
check_status C1 NOT_RUN
check_status R1 PASS
grep -q 'apt-get install -y --no-install-recommends' "$(result_dir)/m0.log" && ok "install hint shown" || ng "install hint"
[[ -x /usr/bin/secret-tool ]] && ok "real secret-tool untouched" || ng "secret-tool masked outside namespace"
check_no_residue
end_case

# ---------------------------------------------------------------------------
# PR #10 レビュー対応の追加ケース
# ---------------------------------------------------------------------------

# スタブを作る: mkstub 名前 < 内容
mkstub() { mkdir -p "$CASE_DIR/bin"; cat >"$CASE_DIR/bin/$1"; chmod 755 "$CASE_DIR/bin/$1"; }

# テストのスタブが残したプロセスだけを止め、残した隔離ディレクトリを消す（テスト用の後始末）
cleanup_stub_leftovers() {
  local rj pids p left
  rj="$(result_dir)/result.json"
  pids=$(python3 -I -c 'import json,sys
d=json.load(open(sys.argv[1])); c=d["checks"]
s={x["pid"] for x in c.get("T2",{}).get("detail",{}).get("not_exited_after_15s",[])}
s|={x["pid"] for x in c.get("T3",{}).get("detail",{}).get("unconfirmed",[])}
print(" ".join(map(str,sorted(s))))' "$rj")
  for p in $pids; do
    if tr '\0' ' ' <"/proc/$p/cmdline" 2>/dev/null | grep -qE "sleep 300|$CASE_DIR/bin/"; then kill -KILL "$p"; fi
  done
  sleep 0.3
  left=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["info"].get("tmp_dir",""))' "$rj")
  if [[ $left == /tmp/cc-muse-m0.* && -d $left ]]; then rm -rf "$left"; fi
}

check_detail() { # check_detail "python 式（d が result.json）" 説明
  if python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if eval(sys.argv[2]) else 1)' \
     "$(result_dir)/result.json" "$1"; then ok "$2"; else ng "$2"; fi
}

check_no_value_in_logs() { # 捕捉した値がログディレクトリのどのファイルにも無いこと
  local f v
  for f in "$CASE_DIR"/cap/*; do
    [[ -s $f ]] || { ng "capture $(basename "$f") empty"; continue; }
    v=$(cat "$f")
    if grep -rqF -- "$v" "$LOGROOT"; then ng "$(basename "$f") found in logs"; else ok "$(basename "$f") not in any log/result file"; fi
    if grep -qF -- "$v" "$CASE_DIR/stdout.txt" "$CASE_DIR/stderr.txt"; then ng "$(basename "$f") on stdout/stderr"; else ok "$(basename "$f") not on stdout/stderr"; fi
  done
}

run_m0_stub() { # run_m0_stub [追加オプション...]
  with_existing timeout 300 python3 -I "$M0" --log-root "$LOGROOT" --test-bin-dir "$CASE_DIR/bin" "$@" \
    >"$CASE_DIR/stdout.txt" 2>"$CASE_DIR/stderr.txt"
}

# 秘密を標準エラーに出すラッパー（値はテストが検査のために捕捉する）
make_leaky_wrappers() {
  mkdir -p "$CASE_DIR/cap"
  export M0_TEST_CAP="$CASE_DIR/cap"
  mkstub gnome-keyring-daemon <<'EOF'
#!/bin/bash
if [[ ${1:-} == --version ]]; then exec /usr/bin/gnome-keyring-daemon --version; fi
pw=$(cat)
printf '%s' "$pw" >"$M0_TEST_CAP/password"
printf 'stub: unlocking with password=%s\n' "$pw" >&2
printf '%s' "$pw" | /usr/bin/gnome-keyring-daemon "$@"
EOF
  mkstub secret-tool <<'EOF'
#!/bin/bash
if [[ ${1:-} == store ]]; then
  v=$(cat); printf '%s' "$v" >"$M0_TEST_CAP/test_value"
  printf 'stub: storing value %s\n' "$v" >&2
  printf '%s' "$v" | /usr/bin/secret-tool "$@"; exit $?
fi
out=$(/usr/bin/secret-tool "$@"); rc=$?
[[ -n $out ]] && printf 'stub: lookup returned %s\n' "$out" >&2
printf '%s' "$out"; exit $rc
EOF
}

# A. run_cmd のタイムアウト後も子プロセスが残る（子は SIGTERM で終了する）
begin cmd_timeout_child_remains
mkstub secret-tool <<'EOF'
#!/bin/bash
if [[ ${1:-} == lookup ]]; then sleep 300 & exec sleep 300; fi
exec /usr/bin/secret-tool "$@"
EOF
run_m0_stub --test-short-timeouts
check_rc $? 1
check_status I8 FAIL
check_status T2 PASS
check_status T3 PASS
check_status R1 PASS
check_detail 'any(x["name"]=="secret-tool" and x["timed_out"] and x["exit"] for x in d["checks"]["T3"]["detail"]["timed_out_commands"])' "timed-out command recorded and its exit confirmed"
check_detail 'len(d["checks"]["T2"]["detail"]["signalled"])>=3' "leftover child of timed-out command signalled in cleanup"
grep -q 'timeout: secret-tool (secret-tool lookup)' "$(result_dir)/m0.log" && ok "timeout logged" || ng "timeout not logged"
existing_env_intact
check_no_residue
end_case

# B. run_cmd のタイムアウト後、SIGTERM を無視する子が残る（SIGKILL を送らず exit 4、隔離ディレクトリを残す）
begin cmd_timeout_term_ignored
mkstub secret-tool <<'EOF'
#!/bin/bash
if [[ ${1:-} == lookup ]]; then trap '' TERM; sleep 300; exit 0; fi
exec /usr/bin/secret-tool "$@"
EOF
run_m0_stub --test-short-timeouts
check_rc $? 4
check_status T2 FAIL
check_status T3 FAIL
check_status R1 FAIL
check_detail 'd["checks"]["T2"]["detail"]["sigkill_sent"] is False' "no SIGKILL"
check_detail 'any(x["name"]=="secret-tool" and x["timed_out"] and x["term_sent"] and x["exit"] is None for x in d["checks"]["T3"]["detail"]["unconfirmed"])' "unexited command recorded as unconfirmed"
check_detail '"processes remain" in d["checks"]["R1"]["detail"]["remove"].get("kept_because","")' "tmp dir kept"
grep -q 'did not exit after SIGTERM' "$(result_dir)/m0.log" && ok "not-exited logged" || ng "not-exited not logged"
cleanup_stub_leftovers
existing_env_intact
check_no_residue
end_case

# C. launch_forking の起動元が終了しない（SIGTERM で停止される）
begin launcher_hangs
mkstub dbus-daemon <<'EOF'
#!/bin/bash
if [[ ${1:-} == --version ]]; then exec /usr/bin/dbus-daemon --version; fi
exec sleep 300
EOF
run_m0_stub --test-short-timeouts
check_rc $? 1
check_status I1 FAIL
check_status T2 PASS
check_status T3 PASS
check_status R1 PASS
check_detail 'd["checks"]["I1"]["detail"].get("launcher_timed_out") is True' "launcher timeout reported in I1"
check_detail 'any(x["kind"]=="launcher" and x["exit"] for x in d["checks"]["T3"]["detail"]["timed_out_commands"])' "launcher exit confirmed after SIGTERM"
if grep -q 'gnome-keyring-daemon launcher' "$(result_dir)/m0.log"; then ng "keyring started"; else ok "keyring not started"; fi
existing_env_intact
check_no_residue
end_case

# C2. 起動元が SIGTERM を無視して終了しない（記録し、exit 4）
begin launcher_hangs_term_ignored
mkstub dbus-daemon <<'EOF'
#!/bin/bash
if [[ ${1:-} == --version ]]; then exec /usr/bin/dbus-daemon --version; fi
trap '' TERM
sleep 300
EOF
run_m0_stub --test-short-timeouts
check_rc $? 4
check_status T3 FAIL
check_detail 'any(x["kind"]=="launcher" and x["exit"] is None and x["term_sent"] for x in d["checks"]["T3"]["detail"]["unconfirmed"])' "launcher recorded as not exited"
check_detail 'd["checks"]["T2"]["detail"]["sigkill_sent"] is False' "no SIGKILL"
cleanup_stub_leftovers
existing_env_intact
check_no_residue
end_case

# D. デーモンの起動失敗後に子孫が残る（キーリング: setsid した子を残して exit 1）
begin keyring_start_fails_leaves_child
mkstub gnome-keyring-daemon <<'EOF'
#!/bin/bash
if [[ ${1:-} == --version ]]; then exec /usr/bin/gnome-keyring-daemon --version; fi
cat >/dev/null
setsid sleep 300 </dev/null >/dev/null 2>&1 &
echo "stub: fatal startup error" >&2
exit 1
EOF
run_m0_stub
check_rc $? 1
check_status T1 FAIL
check_status T2 PASS
check_status T3 PASS
check_status R1 PASS
check_detail 'd["checks"]["T1"]["detail"]["reason"]=="gnome-keyring-daemon launcher failed" and any(x["comm"]=="sleep" for x in d["checks"]["T1"]["detail"]["other_descendants"])' "leftover child recorded at launch failure"
check_detail '"stub: fatal" not in json.dumps(d)' "stderr text not stored"
check_detail 'd["checks"]["T1"]["detail"]["stderr"]["bytes"]>0' "stderr size recorded"
existing_env_intact
check_no_residue
end_case

# D2. デーモンの起動失敗後に子孫が残る（D-Bus: 二重 fork した子を残して exit 1）
begin dbus_start_fails_leaves_child
mkstub dbus-daemon <<'EOF'
#!/bin/bash
if [[ ${1:-} == --version ]]; then exec /usr/bin/dbus-daemon --version; fi
( setsid sleep 300 </dev/null >/dev/null 2>&1 & )
echo "stub: Failed to start message bus: stub" >&2
exit 1
EOF
run_m0_stub
check_rc $? 1
check_status I1 FAIL
check_status T2 PASS
check_status T3 PASS
check_status R1 PASS
check_detail 'any(x["comm"]=="sleep" for x in d["checks"]["I1"]["detail"]["other_descendants"])' "double-forked leftover recorded"
check_detail '"dbus_failed_to_start" in d["checks"]["I1"]["detail"]["stderr"]["known"]' "known message classified by ID only"
existing_env_intact
check_no_residue
end_case

# E. 標準エラーにパスワード・テスト用の値を出すラッパー（保存されないこと）
begin stderr_contains_secret
make_leaky_wrappers
run_m0_stub
check_rc $? 0
check_status S1 PASS
check_status I8 PASS
check_no_value_in_logs
check_detail 'd["info"]["keyring"]["stderr"]["bytes"]>0' "stderr size recorded without content"
existing_env_intact
check_no_residue
end_case

# F. 例外メッセージに秘密を含める（記録されないこと）
begin exception_contains_secret
make_leaky_wrappers
run_m0_stub --test-inject-exception
check_rc $? 1
check_status X FAIL
check_status T2 PASS
check_status T3 PASS
check_status R1 PASS
check_detail 'd["checks"]["X"]["detail"]["error"]["type"]=="RuntimeError" and "at" in d["checks"]["X"]["detail"]["error"]' "exception type and location recorded"
check_no_value_in_logs
existing_env_intact
check_no_residue
end_case

# G. 秘密を含むログ出力を書き込み前に止める（S1 FAIL）
begin log_secret_blocked
make_leaky_wrappers
run_m0_stub --test-log-secret
check_rc $? 1
check_status S1 FAIL
check_detail 'd["checks"]["S1"]["detail"]["blocked_before_write"]>=1' "blocked count recorded"
grep -q 'BLOCKED: message withheld' "$(result_dir)/m0.log" && ok "blocked marker in log" || ng "no blocked marker"
check_no_value_in_logs
existing_env_intact
check_no_residue
end_case
unset M0_TEST_CAP

# 6. ロック中の多重起動（exit 3）
begin lock_busy
mkdir -p "$LOGROOT"
exec 9>"$LOGROOT/.m0.lock"
flock -n 9
timeout 60 python3 -I "$M0" --log-root "$LOGROOT" >"$CASE_DIR/stdout.txt" 2>"$CASE_DIR/stderr.txt"
rc=$?
exec 9>&-
check_rc $rc 3
grep -q '別の M0 が実行中' "$CASE_DIR/stderr.txt" && ok "lock message" || ng "lock message"
[[ -z $(compgen -G "/tmp/cc-muse-m0.*") ]] && ok "nothing started" || ng "tmp created"
end_case

# 7. 引数の誤り（exit 2）
begin bad_args
timeout 30 python3 -I "$M0" --log-root "$LOGROOT" --no-such-option >"$CASE_DIR/stdout.txt" 2>"$CASE_DIR/stderr.txt"
check_rc $? 2
end_case

# 8. --test-bin-dir を使った実行は Muse の M0 結果として無効と表示されること
begin test_mode_marked
mkdir -p "$CASE_DIR/bin"
with_existing timeout 180 python3 -I "$M0" --log-root "$LOGROOT" --test-bin-dir "$CASE_DIR/bin" \
  >"$CASE_DIR/stdout.txt" 2>"$CASE_DIR/stderr.txt"
check_rc $? 0
grep -q 'TEST MODE' "$CASE_DIR/stdout.txt" && ok "test mode marked" || ng "test mode not marked"
check_no_residue
end_case

teardown_existing_env
echo
echo "passed: $PASSED, failed: $FAILED ${FAILED_NAMES[*]:-}"
[[ $FAILED -eq 0 ]]
