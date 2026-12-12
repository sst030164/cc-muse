#!/usr/bin/env bash
# ok・ng は常に 0 を返すため A && ok || ng の形を使う
# shellcheck disable=SC2015,SC2016,SC2317
# run_pipeline.sh のメモリの診断（STEP 10-3d）のテスト（Claude Code の作業コンテナ専用。Muse では実行しない）。
#
# テスト用のルート（CC_MUSE_PIPELINE_TEST_ROOT）の下に擬似の /home/hatch と、擬似の /proc/meminfo・/proc/pressure/memory・/proc/vmstat・
# /proc/self/cgroup・/sys/fs/cgroup を作り、Unity（unity-run）と Blender をスタブに置き換えて run_pipeline.sh を実際に実行する。
# スタブは、ケースが書いた計画（R/plan.<ステップ>。シェルの断片）を実行して擬似の統計を変え、R/exit.<ステップ> の終了コードで終わる。
# シグナルは、このテストが起動したパイプラインと、このテストが起動したスタブ（環境変数 STUB_ROOT で識別）にだけ送る。
#
# 使い方: bash scripts/tests/test_run_pipeline_memory.sh [ケース名,ケース名,...]
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_REPO="$(cd "${HERE}/../.." && pwd)"
PIPELINE="${SRC_REPO}/scripts/run_pipeline.sh"
FILTER="${1:-}"

if [[ -d /home/hatch/tools ]]; then
    echo "このテストは Claude Code の作業コンテナ専用です（/home/hatch/tools があるため中止）" >&2
    exit 2
fi
for t in git flock setsid python3 sha256sum env; do
    command -v "${t}" >/dev/null || { echo "missing: ${t}" >&2; exit 2; }
done
env --default-signal=INT true 2>/dev/null || { echo "env --default-signal が必要です" >&2; exit 2; }

WORK="$(realpath -e -- "$(mktemp -d "${TMPDIR:-/tmp}/ccmem.XXXXXX")")"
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
    if [[ -n "${CC_MUSE_TEST_KEEP:-}" ]]; then echo "作業ディレクトリを残します: ${WORK}"; else rm -rf -- "${WORK}"; fi
}
trap cleanup_all EXIT

# ----------------------------------------------------------------------------
# 擬似の統計を書く関数（テストとスタブの両方が使う。書き込みは一時ファイルから mv で置き換え、途中の内容を読ませない）
#   R はケースのルート（スタブでは STUB_ROOT）
# ----------------------------------------------------------------------------
STUB="${WORK}/stub"
mkdir -p "${STUB}"
cat >"${STUB}/fakemem.sh" <<'FAKEMEM'
fm_put() { mkdir -p "$(dirname "$1")"; printf '%s' "$2" >"$1.tmp.$$" && mv -f "$1.tmp.$$" "$1"; }
# fm_meminfo <MemAvailable（KiB）> [SwapTotal（KiB）] [SwapFree（KiB）]
fm_meminfo() {
    fm_put "${R}/proc/meminfo" "$(printf 'MemTotal:        8000000 kB\nMemFree:         1000000 kB\nMemAvailable:    %s kB\nSwapCached:            0 kB\nSwapTotal:       %s kB\nSwapFree:        %s kB\n' "$1" "${2:-2097152}" "${3:-2097152}")"
}
fm_meminfo_raw() { fm_put "${R}/proc/meminfo" "$1"; }
# fm_psi <some avg10> [full avg10]（例: 25.00）
fm_psi() {
    fm_put "${R}/proc/pressure/memory" "$(printf 'some avg10=%s avg60=1.00 avg300=0.50 total=12345\nfull avg10=%s avg60=0.50 avg300=0.20 total=6789\n' "$1" "${2:-0.00}")"
}
fm_psi_raw() { fm_put "${R}/proc/pressure/memory" "$1"; }
fm_vmstat() { fm_put "${R}/proc/vmstat" "$(printf 'nr_free_pages 12345\npgfault 999\noom_kill %s\nswap_ra 0\n' "$1")"; }
# fm_cgroup <memory.current（バイト）> <memory.peak> <memory.max（max または バイト）>（cgroup v2 の統一階層の行と、統計のファイルを作る）
fm_cgroup() {
    local d="${R}/sys/fs/cgroup/cc-muse-test.slice"
    fm_put "${R}/proc/self/cgroup" $'0::/cc-muse-test.slice\n'
    fm_put "${d}/memory.current" "$1"$'\n'
    fm_put "${d}/memory.peak" "$2"$'\n'
    fm_put "${d}/memory.max" "$3"$'\n'
    fm_put "${d}/memory.swap.current" $'0\n'
    [[ -e "${d}/memory.events" ]] || fm_cg_events 0 0 0 0
}
fm_cg_current() { fm_put "${R}/sys/fs/cgroup/cc-muse-test.slice/memory.current" "$1"$'\n'; }
# fm_cg_events <oom> <oom_kill> <max> <high>
fm_cg_events() { fm_put "${R}/sys/fs/cgroup/cc-muse-test.slice/memory.events" "$(printf 'low 0\nhigh %s\nmax %s\noom %s\noom_kill %s\noom_group_kill 0\n' "$4" "$3" "$1" "$2")"; }
fm_cg_raw() { fm_put "${R}/sys/fs/cgroup/cc-muse-test.slice/$1" "$2"; }
# fm_hang: SIGTERM で終了するまで待つ（PID は R/pid-<名前>、待ち始めを R/hanging-<名前> に記録）
fm_hang() { echo $$ >"${R}/pid-$1"; trap 'exit 143' TERM; : >"${R}/hanging-$1"; while :; do sleep 0.2; done; }
FAKEMEM

# スタブ: 計画（R/plan.<名前>）を実行し、R/exit.<名前> の終了コードで終わる
cat >"${STUB}/blender" <<'BLENDER'
#!/bin/bash
R="${STUB_ROOT:?}"
# shellcheck source=/dev/null
source "$(dirname "$0")/fakemem.sh"
od=""; prev=""
for a in "$@"; do [[ "${prev}" == --output-dir ]] && od="${a}"; prev="${a}"; done
# shellcheck source=/dev/null
[[ -f "${R}/plan.blender" ]] && source "${R}/plan.blender"
for f in sample_house.blend sample_house.fbx sample_house.png; do echo "x $$" >"${od}/${f}"; done
exit "$(cat "${R}/exit.blender" 2>/dev/null || echo 0)"
BLENDER
cat >"${STUB}/unity-run" <<'UNITY'
#!/bin/bash
R="${STUB_ROOT:?}"
# shellcheck source=/dev/null
source "$(dirname "$0")/fakemem.sh"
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
echo "Fake Unity ${name}" >"${log}"
# shellcheck source=/dev/null
[[ -f "${R}/plan.${name}" ]] && source "${R}/plan.${name}"
if [[ "${name}" == WebGLBuilder.Run ]]; then
    n="$(basename "${out}")"
    mkdir -p "${out}/Build"
    echo "<script src=\"Build/${n}.loader.js\"></script>" >"${out}/index.html"
    for f in loader.js framework.js data wasm; do echo "x" >"${out}/Build/${n}.${f}"; done
fi
exit "$(cat "${R}/exit.${name}" 2>/dev/null || echo 0)"
UNITY
chmod +x "${STUB}/blender" "${STUB}/unity-run"

REPO="${WORK}/repo"
mkdir -p "${REPO}/scripts" "${REPO}/blender/scripts" "${REPO}/unity/ProjectSettings"
cp "${SRC_REPO}/scripts/run_blender_sample.sh" "${REPO}/scripts/"
cp "${SRC_REPO}/blender/scripts/create_sample_house.py" "${REPO}/blender/scripts/"
cp "${SRC_REPO}/unity/ProjectSettings/ProjectVersion.txt" "${REPO}/unity/ProjectSettings/"
( cd "${REPO}" && git init -q -b main && git config user.email t@example.invalid && git config user.name test \
    && git add -A && git commit -q -m init ) || { echo "テスト用リポジトリを作成できません" >&2; exit 2; }

BOOT_NOW="$(cat /proc/sys/kernel/random/boot_id)"

# ----------------------------------------------------------------------------
# ケースの準備・実行
# ----------------------------------------------------------------------------
case_begin() {
    CASE="$1"; CASE_FAILED=0
    echo "== ${CASE}"
    R="${WORK}/case-${CASE}"
    H="${R}/home/hatch"
    mkdir -p "${R}/proc/sys/kernel/random" "${H}/workspace"
    touch "${R}/.cc-muse-pipeline-test-root"
    printf '%s\n' "${BOOT_NOW}" >"${R}/proc/sys/kernel/random/boot_id"
    SD="${H}/workspace/state/cc-muse"
    HIST="${SD}/pipeline-history.tsv"
    LOGP="${H}/workspace/logs/cc-muse/pipeline"
}
# 擬似の統計をすべて用意する（通常の値。MemAvailable 2097752 KiB = 2048 MiB + 600 KiB: 四捨五入 2049、切り捨て 2048）
NORMAL_AVAIL=2097752
fake_all() {
    # shellcheck source=/dev/null
    source "${STUB}/fakemem.sh"
    fm_meminfo "${NORMAL_AVAIL}"
    fm_psi 0.00 0.00
    fm_vmstat 7
    fm_cgroup 1073741824 1610612736 4294967296
}
wait_reaped() {
    local n=0
    while ps -eo stat=,comm= 2>/dev/null | awk '$1 ~ /^Z/ && ($2 == "blender" || $2 == "unity-run")' | grep -q . && (( n < 300 )); do
        sleep 0.1; n=$((n + 1))
    done
}
stub_pids() {
    local d e hit st
    for d in /proc/[0-9]*; do
        hit=0
        while IFS= read -r -d '' e; do
            [[ "${e}" == STUB_ROOT=* ]] || continue
            [[ "${e#STUB_ROOT=}" == "${R}" ]] && hit=1
            break
        done 2>/dev/null <"${d}/environ"
        (( hit == 1 )) || continue
        st="$(ps -o stat= -p "${d##*/}" 2>/dev/null | tr -d ' ')"
        [[ -n "${st}" && "${st}" != Z* ]] && echo "${d##*/}"
    done
}
case_end() {
    local n=0 left
    wait_reaped
    left="$(stub_pids)"
    while [[ -n "${left}" ]] && (( n < 30 )); do sleep 0.1; n=$((n + 1)); left="$(stub_pids)"; done
    [[ -z "${left}" ]] && ok "このケースのスタブは残っていない" || ng "このケースのスタブが残っている: $(tr '\n' ' ' <<<"${left}")"
    if (( CASE_FAILED == 0 )); then PASSED=$((PASSED + 1)); else FAILED=$((FAILED + 1)); FAILED_NAMES+=("${CASE}"); fi
}
selected() { [[ -z "${FILTER}" || ",${FILTER}," == *",$1,"* ]]; }

EXTRA_ENV=()
env_vars() {
    ENV_VARS=(CC_MUSE_PIPELINE_TEST_ROOT="${R}" STUB_ROOT="${R}"
        LOG_ROOT="${H}/workspace/logs/cc-muse"
        REPO_DIR="${REPO}" UNITY_RUN="${STUB}/unity-run" BLENDER_BIN="${STUB}/blender"
        UNITY_INSTALL_DIR="${H}/tools/unity/6000.3.10f1"
        BLENDER_INSTALL_DIR="${H}/tools/blender/blender-4.5.17-linux-x64"
        UNITY_CLI_BIN="${H}/tools/unity-cli/bin/unity"
        BLENDER_OUTPUT_DIR="${H}/workspace/output/cc-muse/blender/sample-house"
        WEBGL_OUTPUT_DIR="${H}/workspace/output/cc-muse/unity/sample-house-webgl"
        ZIP_PATH="${H}/workspace/output/cc-muse/unity/sample-house-webgl.zip"
        "${EXTRA_ENV[@]+"${EXTRA_ENV[@]}"}")
}
run_pipeline() {
    env_vars
    RC=0
    OUT="$(env "${ENV_VARS[@]}" bash "${PIPELINE}" --skip-fetch 2>&1)" || RC=$?
    printf '%s\n' "${OUT}" >>"${R}/all.out"
}
BGPID=""
run_pipeline_bg() {
    env_vars
    rm -f "${R}/bg.rc" "${R}/bg.out" "${R}/pl.pid"
    ( setsid -w env --default-signal=INT,TERM bash -c 'echo $$ >"$1"; shift; exec "$@"' _ "${R}/pl.pid" \
        env "${ENV_VARS[@]}" bash "${PIPELINE}" --skip-fetch >"${R}/bg.out" 2>&1; echo $? >"${R}/bg.rc" ) &
    BGPID=$!; BG_PIDS+=("${BGPID}")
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
    printf '%s\n' "${OUT}" >>"${R}/all.out"
}

out_has() { grep -qF -- "$1" <<<"${OUT}" && ok "出力: $1" || ng "出力に「$1」がありません"; }
out_lacks() { ! grep -qF -- "$1" <<<"${OUT}" && ok "出力に「$1」なし" || ng "出力に「$1」があります"; }
out_count() { grep -cF -- "$1" <<<"${OUT}" || true; }
rc_is() {
    if [[ "${RC}" == "$1" ]]; then ok "終了コード $1"; return 0; fi
    ng "終了コード ${RC}（期待 $1）"
    grep -E 'ERROR' <<<"${OUT}" | head -n 4 | sed 's/^/      /'
}
last_log_dir() { find "${LOGP}" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort | tail -n 1 | sed "s|^|${LOGP}/|"; }
summary_has() { grep -qF -- "$1" "$(last_log_dir)/summary.txt" 2>/dev/null && ok "summary: $1" || ng "summary に「$1」がありません"; }
last_run_id() { awk -F'\t' 'NR > 1 && $2 == "start" { id = $3 } END { print id }' "${HIST}" 2>/dev/null; }
hist_field() { awk -F'\t' -v id="$1" -v ev="$2" -v c="$3" 'NR > 1 && $3 == id && $2 == ev { print $c }' "${HIST}"; }
# 既存の計測（ステップの終了時のログ・サマリーの表・履歴のメモリの列）が出力されている
existing_metrics_ok() {
    out_has "ピークメモリ（子プロセス込み、1 秒間隔のサンプリング）"
    out_has "計測値（KiB）: ピークメモリ "
    summary_has "ステップ | 結果 | 終了コード | 処理時間 | ピークメモリ（子プロセス込み） | 最小 MemAvailable | 最大スワップ使用量"
    summary_has "（メモリは MiB = KiB / 1024 を四捨五入。実行履歴の MiB は切り捨てのため最大 1 MiB 小さい。"
}
samples_ok() {
    local f; f="$(last_log_dir)/memory-samples.tsv"
    if [[ -f "${f}" && "$(stat -c %a "${f}")" == 600 ]] && head -n 1 "${f}" | grep -q $'^epoch\tstep\telapsed_sec\trss_kib\tmem_available_kib' \
        && (( $(wc -l <"${f}") >= 2 )); then
        ok "memory-samples.tsv（0600、見出し行と毎秒の記録 $(( $(wc -l <"${f}") - 1 )) 行）"
    else
        ng "memory-samples.tsv がない、または内容・権限が想定と異なる"
    fi
}

# ----------------------------------------------------------------------------
# 既存の計測の維持・取得できない環境
# ----------------------------------------------------------------------------
# 擬似の統計なし（PSI・cgroup v2・/proc/vmstat を取得できない）→ 記録せずに続け、既存の計測は従来どおり
if selected sources_unavailable; then
    case_begin sources_unavailable
    echo 'sleep 2' >"${R}/plan.blender"
    run_pipeline
    rc_is 0
    out_has "PSI（メモリ）: 取得できません（${R}/proc/pressure/memory がありません"
    out_has "cgroup v2（メモリ）: 取得できません（${R}/proc/self/cgroup を読めません）"
    out_has "OOM killer の記録（${R}/proc/vmstat の oom_kill）: 取得できません"
    out_lacks "メモリ警告"
    out_lacks "メモリの診断:"
    existing_metrics_ok
    samples_ok
    id="$(last_run_id)"
    [[ "$(hist_field "${id}" end 7)" == success ]] && [[ "$(hist_field "${id}" end 12)" =~ ^[0-9]+$ ]] && ok "履歴: success、WebGL の最小 MemAvailable（MiB）は整数" || ng "履歴の memory 列"
    case_end
fi

# 擬似の統計あり（通常の値）→ PSI・cgroup・OOM の記録を取得し、警告なし。MiB の丸め（summary は四捨五入、履歴は切り捨て）
if selected sources_available; then
    case_begin sources_available
    fake_all
    echo 'sleep 2' >"${R}/plan.blender"
    run_pipeline
    rc_is 0
    out_has "PSI（メモリ）: ${R}/proc/pressure/memory を記録します（some avg10=0.00% avg60=1.00%、full avg10=0.00% avg60=0.50%）"
    out_has "cgroup v2（メモリ）: ${R}/sys/fs/cgroup/cc-muse-test.slice を記録します（memory.current 1024 MiB（1048576 KiB）、memory.peak 1536 MiB（1572864 KiB）、memory.max 4096 MiB（4194304 KiB）"
    out_has "OOM killer の記録（${R}/proc/vmstat の oom_kill）: 7"
    out_has "PSI（メモリ）: このステップの some avg10 の最大 0.00%"
    out_has "cgroup v2（メモリ）: このステップの memory.current の最大 1024 MiB（1048576 KiB）"
    out_lacks "メモリ警告"
    existing_metrics_ok
    samples_ok
    # 同じ KiB の値（2097752 KiB）: summary・ログは四捨五入で 2049 MiB、履歴は切り捨てで 2048 MiB、KiB の値はログに残る
    summary_has "| 2049 MiB |"
    out_has "最小 MemAvailable ${NORMAL_AVAIL}"
    id="$(last_run_id)"
    [[ "$(hist_field "${id}" end 12)" == 2048 ]] && ok "履歴の WebGL の最小 MemAvailable は切り捨てで 2048 MiB" || ng "履歴の WebGL の最小 MemAvailable: $(hist_field "${id}" end 12)"
    f="$(last_log_dir)/memory-samples.tsv"
    awk -F'\t' 'NR > 1 && $5 == 2097752 && $7 == "0.00" && $9 == 1048576 { n++ } END { exit !(n > 0) }' "${f}" \
        && ok "memory-samples.tsv に MemAvailable・PSI・cgroup の値" || ng "memory-samples.tsv の値"
    case_end
fi

# ----------------------------------------------------------------------------
# 警告の発生と重複の抑制
# ----------------------------------------------------------------------------
# MemAvailable が 4 秒間 256 MiB 未満 → 警告は 1 回（以降は抑制）、回復時に解消を 1 回記録。サマリーに回数
if selected low_avail_dedup; then
    case_begin low_avail_dedup
    fake_all
    printf 'fm_meminfo 102400\nsleep 4\nfm_meminfo %s\nsleep 2\n' "${NORMAL_AVAIL}" >"${R}/plan.blender"
    run_pipeline
    rc_is 0
    n="$(out_count "メモリ警告（MemAvailable が 256 MiB 未満）")"
    [[ "${n}" == 1 ]] && ok "警告は 1 回だけ（毎秒は出さない）" || ng "警告の回数: ${n}"
    out_has "メモリ警告（MemAvailable が 256 MiB 未満）: 3. Blender（FBX 生成） の開始から "
    out_has "MemAvailable 100 MiB（102400 KiB）、スワップ使用量 0 MiB（0 KiB）（ステップの開始から 0 MiB 増加）、監視対象の RSS "
    out_has "PSI some avg10=0.00% avg60=1.00%"
    out_has "cgroup memory.current 1024 MiB"
    out_has "（処理は継続します）"
    [[ "$(out_count "メモリ警告の解消（MemAvailable が 256 MiB 未満）")" == 1 ]] && ok "解消を 1 回記録" || ng "解消の記録: $(out_count "メモリ警告の解消（MemAvailable が 256 MiB 未満）")"
    grep -qE 'メモリ警告: 1 回（同じ警告の抑制 [1-9][0-9]* 回）' <<<"${OUT}" && ok "警告 1 回・抑制 1 回以上を記録" || ng "抑制の記録がない"
    summary_has "3. Blender（FBX 生成）: メモリ警告 1 回（最小 MemAvailable 100 MiB"
    case_end
fi

# 同じ警告の間隔（CC_MUSE_MEM_WARN_REPEAT_SEC=2）: 条件が 6 秒続く → 2 秒ごとに再通知（毎秒ではない）
if selected warn_repeat_interval; then
    case_begin warn_repeat_interval
    fake_all
    printf 'fm_meminfo 102400\nsleep 6\nfm_meminfo %s\nsleep 1\n' "${NORMAL_AVAIL}" >"${R}/plan.blender"
    EXTRA_ENV=(CC_MUSE_MEM_WARN_REPEAT_SEC=2)
    run_pipeline
    EXTRA_ENV=()
    rc_is 0
    n="$(out_count "メモリ警告（MemAvailable が 256 MiB 未満）")"
    (( n >= 2 && n <= 4 )) && ok "再通知は 2 秒ごと（${n} 回。毎秒なら 6 回以上）" || ng "警告の回数: ${n}"
    grep -qE 'メモリ警告: [0-9]+ 回（同じ警告の抑制 [1-9][0-9]* 回）' <<<"${OUT}" && ok "抑制を記録" || ng "抑制の記録がない"
    case_end
fi

# スワップ使用量の増加（ステップの開始から 300 MiB）→ 警告
if selected swap_growth_warn; then
    case_begin swap_growth_warn
    fake_all
    printf 'fm_meminfo %s 2097152 1789952\nsleep 3\n' "${NORMAL_AVAIL}" >"${R}/plan.blender"
    run_pipeline
    rc_is 0
    out_has "メモリ警告（スワップ使用量がステップの開始から 256 MiB 以上増加）"
    out_has "スワップ使用量 300 MiB（307200 KiB）（ステップの開始から 300 MiB 増加）"
    out_lacks "メモリ警告（MemAvailable"
    case_end
fi

# PSI some avg10 が 25% → 警告（PSI の値を含む）
if selected psi_warn; then
    case_begin psi_warn
    fake_all
    printf 'fm_psi 25.00 12.50\nsleep 3\nfm_psi 0.00 0.00\nsleep 1\n' >"${R}/plan.blender"
    run_pipeline
    rc_is 0
    out_has "メモリ警告（PSI some avg10 が 10% 以上）"
    out_has "PSI some avg10=25.00% avg60=1.00%、full avg10=12.50% avg60=0.50%"
    out_has "PSI（メモリ）: このステップの some avg10 の最大 25.00%、full avg10 の最大 12.50%"
    [[ "$(out_count "メモリ警告（PSI some avg10 が 10% 以上）")" == 1 ]] && ok "警告は 1 回だけ" || ng "警告の回数: $(out_count "メモリ警告（PSI some avg10 が 10% 以上）")"
    case_end
fi

# cgroup の memory.events の max・oom_kill の増加 → それぞれ警告
if selected cgroup_events_warn; then
    case_begin cgroup_events_warn
    fake_all
    printf 'fm_cg_current 3221225472\nfm_cg_events 0 0 5 2\nsleep 2\nfm_cg_events 1 1 5 2\nsleep 2\n' >"${R}/plan.blender"
    run_pipeline
    rc_is 0
    out_has "メモリ警告（cgroup のメモリの上限に到達（memory.events max が増加））"
    out_has "メモリ警告（cgroup の OOM killer の記録（memory.events oom_kill）が増加）"
    out_has "memory.events oom 1・oom_kill 1・max 5・high 2"
    out_has "cgroup v2（メモリ）: このステップの memory.current の最大 3072 MiB（3145728 KiB）"
    out_has "oom_kill の増加 1"
    case_end
fi

# 警告の条件の環境変数が不正 → 警告して既定値を使い、処理は続ける。0 はその警告を無効にする
if selected settings_invalid_and_disabled; then
    case_begin settings_invalid_and_disabled
    fake_all
    printf 'fm_meminfo 102400\nsleep 3\nfm_meminfo %s\n' "${NORMAL_AVAIL}" >"${R}/plan.blender"
    EXTRA_ENV=(CC_MUSE_MEM_LOW_AVAIL_MIB=0 CC_MUSE_MEM_PSI_SOME_AVG10_PCT=abc CC_MUSE_MEM_WARN_REPEAT_SEC=999999)
    run_pipeline
    EXTRA_ENV=()
    rc_is 0
    out_has "環境変数 CC_MUSE_MEM_PSI_SOME_AVG10_PCT の値が不正なため、既定値 10 を使います"
    out_has "環境変数 CC_MUSE_MEM_WARN_REPEAT_SEC の値が不正なため、既定値 60 を使います"
    out_has "メモリの警告の条件（診断のみ。0 は無効）: MemAvailable < 0 MiB、"
    out_lacks "メモリ警告（MemAvailable"
    case_end
fi

# ----------------------------------------------------------------------------
# 不正な統計値: その値を使わずに続け（パイプラインは失敗しない）、ステップごとに 1 回だけ警告する
# ----------------------------------------------------------------------------
if selected invalid_values; then
    case_begin invalid_values
    fake_all
    # shellcheck source=/dev/null
    source "${STUB}/fakemem.sh"
    fm_psi_raw $'some avg10=abc avg60=1.00 avg300=0.00 total=1\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n'
    fm_cg_raw memory.current $'garbage\n'
    fm_vmstat x
    printf 'fm_meminfo_raw "MemAvailable: x kB\nSwapTotal: 10 kB\nSwapFree: 20 kB\n"\nsleep 3\n' >"${R}/plan.blender"
    run_pipeline
    rc_is 0
    out_has "PSI（メモリ）: ${R}/proc/pressure/memory の some の値が不正です。不正な値は使わずに続けます"
    out_has "cgroup v2（メモリ）: 値が不正: memory.current。不正な値は使わずに続けます"
    out_has "OOM killer の記録（${R}/proc/vmstat の oom_kill）: 取得できません"
    out_has "メモリの診断: ${R}/proc/meminfo の MemAvailable を読めないか、値が不正です。この値は使わずに続けます"
    n="$(out_count "メモリの診断: PSI（メモリ）:")"
    (( n >= 1 && n <= 5 )) && ok "不正な PSI の警告はステップごとに 1 回まで（${n} 回）" || ng "不正な PSI の警告の回数: ${n}"
    n="$(out_count "メモリの診断: ${R}/proc/meminfo の MemAvailable")"
    [[ "${n}" == 1 ]] && ok "不正な MemAvailable の警告は Blender のステップで 1 回（${n} 回）" || ng "不正な MemAvailable の警告の回数: ${n}"
    out_has "MemAvailable: 取得できません"
    out_lacks "unbound variable"
    out_lacks "syntax error"
    existing_metrics_ok
    case_end
fi

# ----------------------------------------------------------------------------
# OOM の疑いの診断（終了コード 137 だけでは断定しない）
# ----------------------------------------------------------------------------
# Unity のシーン生成が 137 で終了し、/proc/vmstat と cgroup の oom_kill が増えた → OOM の疑い（断定ではない）
if selected oom_suspected_137; then
    case_begin oom_suspected_137
    fake_all
    printf 'fm_vmstat 8\nfm_cg_events 1 1 0 0\nsleep 2\n' >"${R}/plan.SampleHouseBuilder.Run"
    echo 137 >"${R}/exit.SampleHouseBuilder.Run"
    run_pipeline
    rc_is 137
    out_has "OOM の疑いがあります（断定ではありません）: 4. Unity（シーン生成） が終了コード 137 で終了、終了コード 137（SIGKILL による終了の可能性）、システム全体の OOM killer の記録（/proc/vmstat oom_kill）が 1 件増加（他のプロセスの可能性もあります）、cgroup の OOM killer の記録（memory.events oom_kill）が 1 件増加"
    out_has "。最小 MemAvailable 2049 MiB（2097752 KiB）、最大スワップ使用量 0 MiB（0 KiB）、ピークメモリ "
    summary_has "4. Unity（シーン生成）: OOM の疑い（断定ではありません。終了コード 137"
    case_end
fi

# 137 だが OOM killer の記録は増えていない → OOM とは断定しない（OOM 以外の SIGKILL の可能性）
if selected sigkill_not_oom; then
    case_begin sigkill_not_oom
    fake_all
    echo 'sleep 1' >"${R}/plan.SampleHouseBuilder.Run"
    echo 137 >"${R}/exit.SampleHouseBuilder.Run"
    run_pipeline
    rc_is 137
    out_has "終了コード 137（SIGKILL による終了の可能性）ですが、OOM killer の記録は増えていません（OOM 以外の SIGKILL の可能性があります。OOM とは断定しません）"
    out_lacks "OOM の疑いがあります"
    summary_has "4. Unity（シーン生成）: 終了コード 137。OOM killer の記録は増えていません（OOM とは断定しません）"
    case_end
fi

# 137 で、OOM killer の記録を読めない環境 → 判断できない
if selected sigkill_no_counters; then
    case_begin sigkill_no_counters
    echo 'sleep 1' >"${R}/plan.SampleHouseBuilder.Run"
    echo 137 >"${R}/exit.SampleHouseBuilder.Run"
    run_pipeline
    rc_is 137
    out_has "終了コード 137（SIGKILL による終了の可能性）です。OOM killer の記録を読めない環境のため、OOM かどうかは判断できません"
    out_lacks "OOM の疑いがあります"
    case_end
fi

# 137 以外の異常終了でも、oom_kill が増えていれば OOM の疑いを記録する（Blender は run_blender_sample.sh 経由のため 1 で終わる）
if selected oom_counter_other_exit; then
    case_begin oom_counter_other_exit
    fake_all
    printf 'fm_vmstat 9\nsleep 2\n' >"${R}/plan.blender"
    echo 1 >"${R}/exit.blender"
    run_pipeline
    rc_is 63
    out_has "OOM の疑いがあります（断定ではありません）: 3. Blender（FBX 生成） が終了コード 1 で終了、システム全体の OOM killer の記録（/proc/vmstat oom_kill）が 2 件増加（他のプロセスの可能性もあります）"
    out_lacks "終了コード 137（SIGKILL による終了の可能性）"
    case_end
fi

# 異常終了でも oom_kill が増えていなければ、OOM の診断を出さない
if selected failure_without_oom; then
    case_begin failure_without_oom
    fake_all
    echo 5 >"${R}/exit.SampleHouseBuilder.Run"
    run_pipeline
    rc_is 5
    out_lacks "OOM の疑い"
    out_lacks "OOM killer の記録は増えていません"
    case_end
fi

# ----------------------------------------------------------------------------
# 警告の発生 → 読み取りの失敗・不正な値（判定を保留し、解消としない）→ 正常な値で継続・解消
# ----------------------------------------------------------------------------
# 解消の記録が 1 回だけで、その時点の値が正常な値であること（$1: 理由 $2: 解消の行に含まれるべき文字列）
resolved_once_with() {
    local lines n
    lines="$(grep -F -- "メモリ警告の解消（$1）" <<<"${OUT}" || true)"
    n="$(grep -c . <<<"${lines}" || true)"
    [[ -z "${lines}" ]] && n=0
    [[ "${n}" == 1 ]] && ok "解消は 1 回だけ（$1）" || ng "解消の回数: ${n}（$1）"
    grep -qF -- "$2" <<<"${lines}" && ok "解消は正常な値で判定（$2）" || ng "解消の行に「$2」がない: ${lines}"
    ! grep -qF -- "取得できません" <<<"${lines}" && ok "読めない値で解消していない" || ng "読めない値で解消している: ${lines}"
}
# 解消が、値を再び読めるようになった後（ステップの開始から $2 秒以降）であること
resolved_after() {
    local sec
    sec="$(grep -F -- "メモリ警告の解消（$1）" <<<"${OUT}" | sed -n 's/.*の開始から \([0-9][0-9]*\) 秒.*/\1/p' | head -n 1)"
    [[ -n "${sec}" ]] && (( sec >= $2 )) && ok "解消は値を読めるようになった後（${sec} 秒 >= $2 秒）" || ng "解消が早い、またはない（${sec:-なし} 秒。期待 $2 秒以降）"
}
# 読めない間に解消が記録されていないこと（読めない値の警告の後、正常な値の前に解消がない）
no_resolve_while_unknown() {
    awk -v inv="$1" -v res="メモリ警告の解消（$2）" -v okv="$3" '
        index($0, inv) { seen_inv = 1 }
        index($0, res) && index($0, okv) { seen_ok = 1; next }
        seen_inv && !seen_ok && index($0, res) { bad = 1 }
        END { exit (bad || !seen_inv) }' <<<"${OUT}" \
        && ok "読めない間は判定を保留（解消としない）" || ng "読めない間に解消した、または読めない値の警告がない"
}

if selected hold_low_avail; then
    case_begin hold_low_avail
    fake_all
    # 低下（警告）→ MemAvailable が不正 3 秒 → 低下が続く → 正常な値（解消）
    printf 'fm_meminfo 102400\nsleep 2\nfm_meminfo_raw "MemAvailable: x kB\nSwapTotal: 2097152 kB\nSwapFree: 2097152 kB\n"\nsleep 3\nfm_meminfo 102400\nsleep 2\nfm_meminfo %s\nsleep 2\n' "${NORMAL_AVAIL}" >"${R}/plan.blender"
    run_pipeline
    rc_is 0
    [[ "$(out_count "メモリ警告（MemAvailable が 256 MiB 未満）")" == 1 ]] && ok "警告は 1 回だけ（保留の後も重複しない）" || ng "警告の回数: $(out_count "メモリ警告（MemAvailable が 256 MiB 未満）")"
    out_has "メモリの診断: ${R}/proc/meminfo の MemAvailable を読めないか、値が不正です。この値は使わずに続けます（この値による警告の判定は、正常な値を読めるまで保留します。"
    no_resolve_while_unknown "MemAvailable を読めないか" "MemAvailable が 256 MiB 未満" "MemAvailable 2049 MiB"
    resolved_once_with "MemAvailable が 256 MiB 未満" "MemAvailable 2049 MiB（${NORMAL_AVAIL} KiB）"
    case_end
fi

if selected hold_swap_growth; then
    case_begin hold_swap_growth
    fake_all
    # スワップの増加（警告）→ SwapFree が不正 3 秒 → 正常な値（増加なし。解消）
    printf 'fm_meminfo %s 2097152 1789952\nsleep 2\nfm_meminfo_raw "MemAvailable: %s kB\nSwapTotal: 2097152 kB\nSwapFree: x kB\n"\nsleep 3\nfm_meminfo %s\nsleep 2\n' "${NORMAL_AVAIL}" "${NORMAL_AVAIL}" "${NORMAL_AVAIL}" >"${R}/plan.blender"
    run_pipeline
    rc_is 0
    [[ "$(out_count "メモリ警告（スワップ使用量がステップの開始から 256 MiB 以上増加）")" == 1 ]] && ok "警告は 1 回だけ" || ng "警告の回数: $(out_count "メモリ警告（スワップ使用量がステップの開始から 256 MiB 以上増加）")"
    out_has "メモリの診断: ${R}/proc/meminfo の SwapTotal・SwapFree を読めないか、値が不正です"
    no_resolve_while_unknown "SwapTotal・SwapFree を読めないか" "スワップ使用量がステップの開始から 256 MiB 以上増加" "スワップ使用量 0 MiB"
    resolved_once_with "スワップ使用量がステップの開始から 256 MiB 以上増加" "スワップ使用量 0 MiB（0 KiB）"
    case_end
fi

if selected hold_psi; then
    case_begin hold_psi
    fake_all
    # PSI の上昇（警告）→ PSI が不正 3 秒 → PSI がない 2 秒 → 正常な値（解消）
    printf 'fm_psi 25.00 5.00\nsleep 2\nfm_psi_raw "some avg10=abc avg60=1.00 avg300=0.00 total=1\n"\nsleep 3\nrm -f "${R}/proc/pressure/memory"\nsleep 2\nfm_psi 0.00 0.00\nsleep 2\n' >"${R}/plan.blender"
    run_pipeline
    rc_is 0
    [[ "$(out_count "メモリ警告（PSI some avg10 が 10% 以上）")" == 1 ]] && ok "警告は 1 回だけ" || ng "警告の回数: $(out_count "メモリ警告（PSI some avg10 が 10% 以上）")"
    out_has "メモリの診断: PSI（メモリ）: ${R}/proc/pressure/memory の some の値が不正です"
    no_resolve_while_unknown "メモリの診断: PSI（メモリ）:" "PSI some avg10 が 10% 以上" "開始から"
    resolved_once_with "PSI some avg10 が 10% 以上" "MemAvailable 2049 MiB"
    resolved_after "PSI some avg10 が 10% 以上" 7
    # 解消は PSI を再び読めた後（memory-samples.tsv で、解消の前の不明な区間に PSI の値がないこと）
    f="$(last_log_dir)/memory-samples.tsv"
    awk -F'\t' 'NR > 1 && $2 == "3" && $7 == "-" { n++ } END { exit !(n >= 3) }' "${f}" && ok "memory-samples.tsv に PSI を読めない区間（-）" || ng "memory-samples.tsv の PSI の欠損"
    case_end
fi

# cgroup: memory.events max の増加（警告）→ memory.events・memory.current が実行中に消える（「読めません」と報告し、保留）→ 戻る（増加なし。解消）
if selected hold_cgroup_gone; then
    case_begin hold_cgroup_gone
    fake_all
    d='${R}/sys/fs/cgroup/cc-muse-test.slice'
    # memory.events の max は、増加の後に正常な値で増加がなければ解消する。消える直前まで増やし続け（0.3 秒ごと。サンプリングは 1 秒間隔）、
    # 最後の増加の直後にファイルを移すことで、警告の発生中に読めなくなる状態を確実に作る
    printf 'for i in 1 2 3 4 5 6 7; do fm_cg_events 0 0 "$i" 0; sleep 0.3; done\nfm_cg_events 0 0 8 0; mv %s/memory.events %s/ev.bak; mv %s/memory.current %s/cur.bak\nsleep 3\nmv %s/ev.bak %s/memory.events; mv %s/cur.bak %s/memory.current\nsleep 2\n' \
        "${d}" "${d}" "${d}" "${d}" "${d}" "${d}" "${d}" "${d}" >"${R}/plan.blender"
    run_pipeline
    rc_is 0
    [[ "$(out_count "メモリ警告（cgroup のメモリの上限に到達（memory.events max が増加））")" == 1 ]] && ok "警告は 1 回だけ" || ng "警告の回数"
    out_has "メモリの診断: cgroup v2（メモリ）: 読めません: memory.current memory.events（実行中に cgroup が削除・移動された可能性があります）"
    out_lacks "値が不正: memory.current"
    no_resolve_while_unknown "読めません: memory.current memory.events" "cgroup のメモリの上限に到達（memory.events max が増加）" "開始から"
    resolved_once_with "cgroup のメモリの上限に到達（memory.events max が増加）" "MemAvailable 2049 MiB"
    resolved_after "cgroup のメモリの上限に到達（memory.events max が増加）" 5
    case_end
fi

# ----------------------------------------------------------------------------
# 既存の動作への影響なし（タイムアウト・中断）
# ----------------------------------------------------------------------------
# タイムアウト（67）: 低メモリの警告は記録するが、OOM の診断はしない（このスクリプトが停止したため）。停止の動作は従来どおり
if selected timeout_unchanged; then
    case_begin timeout_unchanged
    fake_all
    echo 'fm_meminfo 102400; fm_hang blender' >"${R}/plan.blender"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_BLENDER_SEC=2)
    run_pipeline
    EXTRA_ENV=()
    rc_is 67
    out_has "タイムアウト: 3. Blender（FBX 生成） が上限 2 秒を超えました"
    out_has "停止処理の結果: STOP_RESULT=term、STOP_REMAINING=なし"
    out_has "メモリ警告（MemAvailable が 256 MiB 未満）"
    out_lacks "OOM の疑い"
    out_lacks "OOM killer の記録は増えていません"
    id="$(last_run_id)"
    [[ "$(hist_field "${id}" end 7)" == failure && "$(hist_field "${id}" end 8)" == 67 ]] && ok "履歴: failure・67" || ng "履歴: $(hist_field "${id}" end 7)・$(hist_field "${id}" end 8)"
    case_end
fi

# SIGTERM（Blender の実行中）: 143。OOM の診断はしない
if selected sigterm_unchanged; then
    case_begin sigterm_unchanged
    fake_all
    echo 'fm_hang blender' >"${R}/plan.blender"
    run_pipeline_bg
    if wait_file "${R}/hanging-blender"; then
        sleep 1.2
        kill -TERM "$(cat "${R}/pl.pid")"
        wait_bg
        rc_is 143
        out_lacks "OOM の疑い"
        id="$(last_run_id)"
        [[ "$(hist_field "${id}" end 7)" == interrupted ]] && ok "履歴: interrupted" || ng "履歴: $(hist_field "${id}" end 7)"
    else
        ng "Blender に到達しない"; wait_bg
    fi
    case_end
fi

echo
echo "結果: ${PASSED} 件成功、${FAILED} 件失敗"
if (( FAILED > 0 )); then
    printf '  失敗: %s\n' "${FAILED_NAMES[@]}"
    exit 1
fi
exit 0
