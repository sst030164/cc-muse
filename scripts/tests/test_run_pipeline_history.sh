#!/usr/bin/env bash
# ok・ng は常に 0 を返すため A && ok || ng の形を使う
# shellcheck disable=SC2015,SC2016,SC2317,SC2012,SC2010
# run_pipeline.sh の実行履歴（pipeline-history.tsv）・実行中の状態（pipeline-current.state）・
# 未完了の実行の検知・ログの権限のテスト（Claude Code の作業コンテナ専用。Muse では実行しない）。
#
# テスト用のルート（CC_MUSE_PIPELINE_TEST_ROOT）の下に擬似の /home/hatch と boot_id を作り、
# Unity（unity-run）と Blender をスタブに置き換えて run_pipeline.sh を実際に実行する。
# シグナルは、このテストが起動したパイプラインにだけ送る（SIGINT・SIGTERM。SIGKILL は送らない）。
#
# 使い方: bash scripts/tests/test_run_pipeline_history.sh [ケース名,ケース名,...]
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

WORK="$(realpath -e -- "$(mktemp -d "${TMPDIR:-/tmp}/ccph.XXXXXX")")"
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
# スタブ（R/stub-unity-mode: license198 / pause（起動確認で停止）/ pause_scene（シーン生成で停止）/ scene_fail（シーン生成が 5））
# ----------------------------------------------------------------------------
STUB="${WORK}/stub"
mkdir -p "${STUB}"
cat >"${STUB}/unity-run" <<'EOF'
#!/bin/bash
R="${STUB_ROOT:?}"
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
mode="$(cat "${R}/stub-unity-mode" 2>/dev/null || true)"
echo "Fake Unity ${name}" >"${log}"
pause_here() { : >"${R}/unity.paused"; while [[ -e "${R}/unity.paused" ]]; do sleep 0.1; done; }
case "${name}" in
    startup_check)
        [[ "${mode}" == license198 ]] && exit 198
        [[ "${mode}" == pause ]] && pause_here
        exit 0 ;;
    SampleHouseBuilder.Run)
        [[ "${mode}" == pause_scene ]] && pause_here
        [[ "${mode}" == scene_fail ]] && exit 5
        exit 0 ;;
    WebGLBuilder.Run)
        n="$(basename "${out}")"
        mkdir -p "${out}/Build"
        echo "<script src=\"Build/${n}.loader.js\"></script>" >"${out}/index.html"
        for f in loader.js framework.js data wasm; do echo "x" >"${out}/Build/${n}.${f}"; done
        exit 0 ;;
esac
exit 1
EOF
cat >"${STUB}/blender" <<'EOF'
#!/bin/bash
od=""; prev=""
for a in "$@"; do [[ "${prev}" == --output-dir ]] && od="${a}"; prev="${a}"; done
for f in sample_house.blend sample_house.fbx sample_house.png; do echo "x" >"${od}/${f}"; done
exit 0
EOF
chmod +x "${STUB}/unity-run" "${STUB}/blender"

REPO="${WORK}/repo"
mkdir -p "${REPO}/scripts" "${REPO}/blender/scripts" "${REPO}/unity/ProjectSettings"
cp "${SRC_REPO}/scripts/run_blender_sample.sh" "${REPO}/scripts/"
cp "${SRC_REPO}/blender/scripts/create_sample_house.py" "${REPO}/blender/scripts/"
cp "${SRC_REPO}/unity/ProjectSettings/ProjectVersion.txt" "${REPO}/unity/ProjectSettings/"
( cd "${REPO}" && git init -q -b main && git config user.email t@example.invalid && git config user.name test \
    && git add -A && git commit -q -m init ) || { echo "テスト用リポジトリを作成できません" >&2; exit 2; }
REPO_SHA="$(git -C "${REPO}" rev-parse HEAD)"

BOOT_NOW="$(cat /proc/sys/kernel/random/boot_id)"
BOOT_OLD="00000000-1111-2222-3333-444444444444"
HEADER=$'#version\tevent\trun_id\trecorded_at\tboot_id\tgit_sha\tresult\texit_code\tstep\telapsed_sec\twebgl_peak_mib\twebgl_min_avail_mib\twebgl_max_swap_mib\tzip_sha256\tlog_dir\tdetail'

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
    STATE="${SD}/pipeline-current.state"
    LOGP="${H}/workspace/logs/cc-muse/pipeline"
}
case_end() {
    if (( CASE_FAILED == 0 )); then PASSED=$((PASSED + 1)); else FAILED=$((FAILED + 1)); FAILED_NAMES+=("${CASE}"); fi
}
selected() { [[ -z "${FILTER}" || ",${FILTER}," == *",$1,"* ]]; }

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
EXTRA_ENV=()

run_pipeline() {
    env_vars
    RC=0
    OUT="$(env "${ENV_VARS[@]}" bash "${PIPELINE}" --skip-fetch 2>&1)" || RC=$?
    printf '%s\n' "${OUT}" >>"${R}/all.out"
}

# SIGINT・SIGTERM を受け取れるように既定の動作に戻して、独立したセッションで起動する（PID は R/pl.pid）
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
}

out_has() { grep -qF -- "$1" <<<"${OUT}" && ok "出力: $1" || ng "出力に「$1」がありません"; }
rc_is() { [[ "${RC}" == "$1" ]] && ok "終了コード $1" || ng "終了コード ${RC}（期待 $1）"; }
mode_is() { local m; m="$(stat -c %a -- "$1" 2>/dev/null)"; [[ "${m}" == "$2" ]] && ok "権限 $2: ${1##*/}" || ng "権限 ${m:-なし}（期待 $2）: $1"; }

# 履歴の行（ヘッダーを除く）で、列の値を取り出す
#   hist_field <run_id> <event> <列番号>
hist_field() { awk -F'\t' -v id="$1" -v ev="$2" -v c="$3" 'NR > 1 && $3 == id && $2 == ev { print $c }' "${HIST}"; }
hist_count() { awk -F'\t' -v id="$1" -v ev="$2" 'NR > 1 && $3 == id && $2 == ev { n++ } END { print n + 0 }' "${HIST}" 2>/dev/null || echo 0; }
last_run_id() { awk -F'\t' 'NR > 1 && $2 == "start" { id = $3 } END { print id }' "${HIST}"; }
fingerprint() { local f; for f in "$@"; do if [[ -e "${f}" || -L "${f}" ]]; then stat -c '%a %s %i %Y %F' -- "${f}"; [[ -f "${f}" && ! -L "${f}" ]] && sha256sum <"${f}"; else echo "none ${f}"; fi; done; }

# 前回の実行の状態ファイル・履歴を作る
#   make_prev <run_id> <boot_id> <pid> <starttime> [phase]
make_prev() {
    mkdir -p "${SD}"; chmod 0700 "${SD}"
    [[ -e "${HIST}" ]] || { printf '%s\n' "${HEADER}" >"${HIST}"; chmod 0600 "${HIST}"; }
    printf '1\tstart\t%s\t2026-12-11T10:00:00+0900\t%s\t-\t-\t-\t1. 事前確認\t0\t-\t-\t-\t-\t/x/logs/%s\t-\n' "$1" "$2" "$1" >>"${HIST}"
    {
        printf 'format_version\t1\n'
        printf 'run_id\t%s\n' "$1"
        printf 'boot_id\t%s\n' "$2"
        printf 'git_sha\t%s\n' "${REPO_SHA}"
        printf 'pid\t%s\n' "$3"
        printf 'pid_starttime\t%s\n' "$4"
        printf 'started_at\t2026-12-11T10:00:00+0900\n'
        printf 'started_epoch\t1765414800\n'
        printf 'step\t5. Unity（WebGL ビルド）\n'
        printf 'updated_at\t2026-12-11T10:05:00+0900\n'
        printf 'log_dir\t/x/logs/%s\n' "$1"
        printf 'phase\t%s\n' "${5:-running}"
        printf 'exit_code\t-\n'
    } >"${STATE}"
    chmod 0600 "${STATE}"
}
PREV_ID="20261211_100000_4242"
UNUSED_PID=4194300   # 通常は使われない PID（pid_max の上限付近）
proc_start_of() { local s; s="$(cat "/proc/$1/stat")"; s="${s##*) }"; awk '{print $20}' <<<"${s}"; }

# 状態ファイルが残っていて停止（60）・何も変更しない、の共通確認
expect_stop_unchanged() {
    local before="$1" msg="$2" after
    rc_is 60
    out_has "${msg}"
    out_has "このスクリプトは履歴・状態ファイルを削除・上書きしません"
    after="$(fingerprint "${STATE}" "${HIST}")"
    [[ "${before}" == "${after}" ]] && ok "状態ファイル・履歴は変更されていない" || ng "状態ファイル・履歴が変更された"
    [[ ! -e "${R}/unity-calls" ]] && ok "Unity は起動していない" || ng "Unity が起動された"
}

# ============================================================================
# ケース
# ============================================================================

if selected success; then
    case_begin success
    run_pipeline
    rc_is 0
    id="$(last_run_id)"
    [[ -n "${id}" ]] && ok "start を記録: ${id}" || ng "start がない"
    [[ "$(head -n 1 "${HIST}")" == "${HEADER}" ]] && ok "見出し行（列定義・バージョン）" || ng "見出し行が違う"
    [[ "$(hist_count "${id}" start)" == 1 && "$(hist_count "${id}" end)" == 1 ]] && ok "start・end が各 1 件" || ng "start/end の件数"
    [[ "$(hist_field "${id}" end 1)" == 1 ]] && ok "形式バージョン 1" || ng "形式バージョン"
    [[ "$(hist_field "${id}" end 7)" == success && "$(hist_field "${id}" end 8)" == 0 ]] && ok "end: success・終了コード 0" || ng "end の結果: $(hist_field "${id}" end 7)/$(hist_field "${id}" end 8)"
    [[ "$(hist_field "${id}" end 5)" == "${BOOT_NOW}" && "$(hist_field "${id}" start 5)" == "${BOOT_NOW}" ]] && ok "boot_id" || ng "boot_id"
    [[ "$(hist_field "${id}" end 6)" == "${REPO_SHA}" ]] && ok "Git SHA" || ng "Git SHA: $(hist_field "${id}" end 6)"
    [[ "$(hist_field "${id}" end 9)" == "8. 結果サマリー" ]] && ok "最終ステップ（8. 結果サマリー）" || ng "最終ステップ: $(hist_field "${id}" end 9)"
    [[ "$(hist_field "${id}" end 10)" =~ ^[0-9]+$ ]] && ok "経過時間" || ng "経過時間"
    [[ "$(hist_field "${id}" end 11)" =~ ^[0-9]+$ && "$(hist_field "${id}" end 12)" =~ ^[0-9]+$ && "$(hist_field "${id}" end 13)" =~ ^[0-9]+$ ]] \
        && ok "WebGL のメモリ実測（ピーク・最小 MemAvailable・最大スワップ）" || ng "WebGL のメモリ実測がない"
    zsha="$(sha256sum <"${H}/workspace/output/cc-muse/unity/sample-house-webgl.zip" | awk '{print $1}')"
    [[ "$(hist_field "${id}" end 14)" == "${zsha}" ]] && ok "ZIP の SHA256" || ng "ZIP の SHA256: $(hist_field "${id}" end 14)"
    [[ "$(hist_field "${id}" end 15)" == "${LOGP}/${id}" ]] && ok "ログのパス" || ng "ログのパス: $(hist_field "${id}" end 15)"
    [[ "$(awk -F'\t' 'NR > 1 && NF != 16' "${HIST}" | wc -l)" == 0 ]] && ok "全行が 16 列" || ng "列数が違う行がある"
    [[ ! -e "${STATE}" ]] && ok "終了後に実行中の状態ファイルを片付けた" || ng "状態ファイルが残っている"
    mode_is "${HIST}" 600
    mode_is "${SD}" 700
    ls -A "${SD}" | grep -q '^\.pipeline-current\.state\.tmp' && ng "一時ファイルが残っている" || ok "一時ファイルなし"
    ! grep -qiE 'token|password|secret|https?://' "${HIST}" && ok "履歴に URL・認証情報らしき値なし" || ng "履歴に不要な値"
    # 2 回目も start・end を追記する
    run_pipeline
    rc_is 0
    [[ "$(awk -F'\t' 'NR > 1' "${HIST}" | wc -l)" == 4 ]] && ok "2 回目の start・end を追記（計 4 行）" || ng "履歴の行数: $(awk 'NR > 1' "${HIST}" | wc -l)"
    case_end
fi

if selected failure; then
    case_begin failure
    echo scene_fail >"${R}/stub-unity-mode"
    run_pipeline
    rc_is 5
    id="$(last_run_id)"
    [[ "$(hist_field "${id}" end 7)" == failure && "$(hist_field "${id}" end 8)" == 5 ]] && ok "end: failure・終了コード 5" || ng "end: $(hist_field "${id}" end 7)/$(hist_field "${id}" end 8)"
    [[ "$(hist_field "${id}" end 9)" == "4. Unity（シーン生成）" ]] && ok "最終ステップ: シーン生成" || ng "最終ステップ: $(hist_field "${id}" end 9)"
    [[ "$(hist_field "${id}" end 14)" == - ]] && ok "ZIP なし（-）" || ng "ZIP 列"
    [[ ! -e "${STATE}" ]] && ok "状態ファイルを片付けた" || ng "状態ファイルが残っている"
    # ライセンス無効（198）も end と終了コードを記録する
    echo license198 >"${R}/stub-unity-mode"
    run_pipeline
    rc_is 198
    id="$(last_run_id)"
    [[ "$(hist_field "${id}" end 8)" == 198 && "$(hist_field "${id}" end 9)" == "2b. Unity 起動確認・ライセンスエラー検知" ]] && ok "198 と最終ステップ" || ng "198 の記録"
    case_end
fi

signal_case() {
    local name="$1" sig="$2" code="$3"
    selected "${name}" || return 0
    case_begin "${name}"
    echo pause >"${R}/stub-unity-mode"
    run_pipeline_bg
    if wait_file "${R}/unity.paused"; then
        [[ -f "${STATE}" ]] && ok "実行中は状態ファイルがある" || ng "実行中に状態ファイルがない"
        kill "-${sig}" "$(cat "${R}/pl.pid")"
        wait_bg
        rc_is "${code}"
        id="$(last_run_id)"
        [[ "$(hist_field "${id}" end 7)" == interrupted && "$(hist_field "${id}" end 8)" == "${code}" ]] && ok "end: interrupted・終了コード ${code}" || ng "end: $(hist_field "${id}" end 7)/$(hist_field "${id}" end 8)"
        [[ "$(hist_field "${id}" end 16)" == "SIG${sig}" ]] && ok "シグナル名 SIG${sig}" || ng "detail: $(hist_field "${id}" end 16)"
        [[ "$(hist_field "${id}" end 9)" == "2b. Unity 起動確認・ライセンスエラー検知" ]] && ok "中断したステップ" || ng "ステップ: $(hist_field "${id}" end 9)"
        [[ ! -e "${STATE}" ]] && ok "状態ファイルを片付けた" || ng "状態ファイルが残っている"
    else
        ng "Unity の起動確認に到達しない"; wait_bg
    fi
    case_end
}
signal_case sigint INT 130
signal_case sigterm TERM 143

# 前回の boot_id が異なる → vm_swap_or_reboot を記録し、状態ファイルを片付けて実行する
if selected prev_boot_mismatch; then
    case_begin prev_boot_mismatch
    make_prev "${PREV_ID}" "${BOOT_OLD}" "${UNUSED_PID}" 12345
    echo license198 >"${R}/stub-unity-mode"
    run_pipeline
    rc_is 198
    out_has "VM 交換・再起動による中断の可能性"
    [[ "$(hist_count "${PREV_ID}" interrupted)" == 1 ]] && ok "interrupted を 1 件記録" || ng "interrupted の件数: $(hist_count "${PREV_ID}" interrupted)"
    [[ "$(hist_field "${PREV_ID}" interrupted 7)" == vm_swap_or_reboot ]] && ok "理由 vm_swap_or_reboot" || ng "理由: $(hist_field "${PREV_ID}" interrupted 7)"
    [[ "$(hist_field "${PREV_ID}" interrupted 5)" == "${BOOT_OLD}" ]] && ok "前回の boot_id を記録" || ng "boot_id"
    [[ "$(hist_field "${PREV_ID}" interrupted 9)" == "5. Unity（WebGL ビルド）" ]] && ok "前回の最終ステップ" || ng "ステップ"
    id="$(last_run_id)"
    [[ "$(hist_field "${PREV_ID}" interrupted 16)" == "detected_by=${id}" ]] && ok "検知した実行 ID" || ng "detail: $(hist_field "${PREV_ID}" interrupted 16)"
    [[ "$(hist_count "${id}" end)" == 1 ]] && ok "今回の実行も start・end を記録" || ng "今回の end がない"
    [[ ! -e "${STATE}" ]] && ok "状態ファイルを片付けた" || ng "状態ファイルが残っている"
    grep -qF "前回の実行（${PREV_ID}" "$(hist_field "${id}" end 15)/summary.txt" && ok "サマリーにも記録" || ng "サマリーに記録がない"
    case_end
fi

# 同じ boot_id で終了記録なし・PID が存在しない → abnormal_exit
if selected prev_same_boot; then
    case_begin prev_same_boot
    make_prev "${PREV_ID}" "${BOOT_NOW}" "${UNUSED_PID}" 12345
    echo license198 >"${R}/stub-unity-mode"
    run_pipeline
    rc_is 198
    out_has "前回実行の異常終了の可能性"
    out_has "ロックを取得できたことだけでは、前回の実行の終了を断定しません"
    out_has "PID ${UNUSED_PID} のプロセスは存在しません"
    [[ "$(hist_field "${PREV_ID}" interrupted 7)" == abnormal_exit ]] && ok "理由 abnormal_exit" || ng "理由: $(hist_field "${PREV_ID}" interrupted 7)"
    case_end
fi

# PID が別のプロセスに再利用されている（starttime が異なる）→ そのプロセスには何もせず abnormal_exit
if selected prev_pid_reused; then
    case_begin prev_pid_reused
    sleep 300 & sp=$!; BG_PIDS+=("${sp}")
    make_prev "${PREV_ID}" "${BOOT_NOW}" "${sp}" 1
    echo license198 >"${R}/stub-unity-mode"
    run_pipeline
    rc_is 198
    out_has "別のプロセス（starttime が異なる）に再利用されています"
    [[ "$(hist_field "${PREV_ID}" interrupted 7)" == abnormal_exit ]] && ok "理由 abnormal_exit" || ng "理由"
    kill -0 "${sp}" 2>/dev/null && ok "再利用された PID のプロセスにはシグナルを送っていない" || ng "再利用された PID のプロセスが終了した"
    kill "${sp}" 2>/dev/null; wait "${sp}" 2>/dev/null
    case_end
fi

# 同じ識別情報（PID・starttime）のプロセスが存在する → 終了していない可能性があるため停止
if selected prev_process_alive; then
    case_begin prev_process_alive
    sleep 300 & sp=$!; BG_PIDS+=("${sp}")
    make_prev "${PREV_ID}" "${BOOT_NOW}" "${sp}" "$(proc_start_of "${sp}")"
    before="$(fingerprint "${STATE}" "${HIST}")"
    run_pipeline
    expect_stop_unchanged "${before}" "前回の実行が終了していない可能性があります"
    kill -0 "${sp}" 2>/dev/null && ok "そのプロセスにはシグナルを送っていない" || ng "プロセスが終了した"
    kill "${sp}" 2>/dev/null; wait "${sp}" 2>/dev/null
    case_end
fi

# 状態ファイルの破損・形式・権限・シンボリックリンク → 停止（変更しない）
bad_state_case() {
    local name="$1" msg="$2"; shift 2
    selected "${name}" || return 0
    case_begin "${name}"
    make_prev "${PREV_ID}" "${BOOT_OLD}" "${UNUSED_PID}" 12345
    "$@"
    before="$(fingerprint "${STATE}" "${HIST}")"
    run_pipeline
    expect_stop_unchanged "${before}" "${msg}"
    [[ "$(hist_count "${PREV_ID}" interrupted)" == 0 ]] && ok "interrupted を記録していない" || ng "interrupted を記録した"
    case_end
}
st_garbage() { printf 'garbage-line\n' >>"${STATE}"; }
st_dupkey() { printf 'pid\t1\n' >>"${STATE}"; }
st_badid() { sed -i 's/^run_id\t.*/run_id\t..\/evil/' "${STATE}"; }
st_version() { sed -i 's/^format_version\t.*/format_version\t9/' "${STATE}"; }
st_badpid() { sed -i 's/^pid\t.*/pid\tabc/' "${STATE}"; }
st_badphase() { sed -i 's/^phase\t.*/phase\tweird/' "${STATE}"; }
st_empty() { : >"${STATE}"; }
st_0644() { chmod 0644 "${STATE}"; }
st_owner() { chown 65534 "${STATE}"; }
st_symlink() { mv "${STATE}" "${R}/target.state"; ln -s "${R}/target.state" "${STATE}"; }
st_dir() { rm -f "${STATE}"; mkdir "${STATE}"; }
bad_state_case state_corrupt_line "形式が不正な行があります" st_garbage
bad_state_case state_dup_key "キーが重複しています" st_dupkey
bad_state_case state_bad_run_id "run_id が不正です" st_badid
bad_state_case state_bad_version "形式・バージョンが想定と異なります" st_version
bad_state_case state_bad_pid "pid が不正です" st_badpid
bad_state_case state_bad_phase "phase が不正です" st_badphase
bad_state_case state_empty "形式・バージョンが想定と異なります" st_empty
bad_state_case state_perm_0644 "権限が 0600 ではありません（644）" st_0644
if [[ "$(id -u)" -eq 0 ]]; then
    bad_state_case state_other_owner "所有者が実行ユーザーではありません" st_owner
fi
bad_state_case state_symlink "通常のファイルではありません" st_symlink
bad_state_case state_directory "通常のファイルではありません" st_dir

# 履歴と状態ファイルの不一致 → 停止（変更しない）
mismatch_case() {
    local name="$1" msg="$2"; shift 2
    selected "${name}" || return 0
    case_begin "${name}"
    make_prev "${PREV_ID}" "${BOOT_OLD}" "${UNUSED_PID}" 12345
    "$@"
    before="$(fingerprint "${STATE}" "${HIST}")"
    run_pipeline
    expect_stop_unchanged "${before}" "${msg}"
    case_end
}
mm_no_start() { sed -i "/\tstart\t${PREV_ID}\t/d" "${HIST}"; }
mm_has_end() { printf '1\tend\t%s\t2026-12-11T10:09:00+0900\t%s\t-\tsuccess\t0\t7. ZIP 作成\t540\t-\t-\t-\t-\t/x\t-\n' "${PREV_ID}" "${BOOT_OLD}" >>"${HIST}"; }
mm_finished() { sed -i 's/^phase\t.*/phase\tfinished/; s/^exit_code\t.*/exit_code\t0/' "${STATE}"; }
mm_bad_header() { sed -i '1s/.*/#something-else/' "${HIST}"; }
mm_hist_0644() { chmod 0644 "${HIST}"; }
mismatch_case mismatch_no_start "start の記録が履歴に 0 件あり" mm_no_start
mismatch_case mismatch_has_end "履歴では終了（end）していますが" mm_has_end
mismatch_case mismatch_finished "履歴に end を記録できていません" mm_finished
mismatch_case history_bad_header "見出し行（形式・バージョン）が想定と異なります" mm_bad_header
mismatch_case history_perm_0644 "実行履歴を使用できません（権限が 0600 ではありません" mm_hist_0644

# ----------------------------------------------------------------------------
# 履歴レコードの検証（列数・形式・重複・矛盾）。不正な行があれば 60 で停止し、履歴・状態ファイルを変更しない
# ----------------------------------------------------------------------------
H1="20261209_080000_101"; H2="20261209_090000_102"; H3="20261209_100000_103"; H4="20261209_110000_104"; H5="20261209_120000_105"
ZSHA="$(printf 'z' | sha256sum | cut -c1-64)"
rec_start() { printf '1\tstart\t%s\t2026-12-09T08:00:00+0900\t%s\t-\t-\t-\t1. 事前確認\t0\t-\t-\t-\t-\t/x/logs/%s\t-\n' "$1" "$2" "$1"; }
#   rec_end <run_id> <boot> <result> <exit> <detail>
rec_end() { printf '1\tend\t%s\t2026-12-09T08:09:00+0900\t%s\t%s\t%s\t%s\t7. ZIP 作成\t540\t900\t150\t300\t%s\t/x/logs/%s\t%s\n' "$1" "$2" "${REPO_SHA}" "$3" "$4" "${ZSHA}" "$1" "$5"; }
#   rec_int <run_id> <boot> <reason> <detected_by>
rec_int() { printf '1\tinterrupted\t%s\t2026-12-09T09:30:00+0900\t%s\t%s\t%s\t-\t5. Unity（WebGL ビルド）\t-\t-\t-\t-\t-\t/x/logs/%s\tdetected_by=%s\n' "$1" "$2" "${REPO_SHA}" "$3" "$1" "$4"; }

# 正しい履歴（成功・失敗・シグナルでの中断・過去の interrupted 2 種・状態ファイルを手動で移した start のみの実行）
write_valid_history() {
    mkdir -p "${SD}"; chmod 0700 "${SD}"
    {
        printf '%s\n' "${HEADER}"
        rec_start "${H1}" "${BOOT_OLD}"; rec_end "${H1}" "${BOOT_OLD}" success 0 -
        rec_start "${H2}" "${BOOT_OLD}"; rec_end "${H2}" "${BOOT_OLD}" failure 5 -
        rec_start "${H3}" "${BOOT_OLD}"; rec_int "${H3}" "${BOOT_OLD}" vm_swap_or_reboot "${H4}"
        rec_start "${H4}" "${BOOT_NOW}"; rec_end "${H4}" "${BOOT_NOW}" interrupted 143 SIGTERM
        rec_start "${H5}" "${BOOT_NOW}"
    } >"${HIST}"
    chmod 0600 "${HIST}"
}

if selected history_valid; then
    case_begin history_valid
    write_valid_history
    cp -p "${HIST}" "${R}/hist-orig"
    run_pipeline
    rc_is 0
    out_lacks "実行履歴の内容が不正です"
    n="$(wc -l <"${R}/hist-orig")"
    head -n "${n}" "${HIST}" | cmp -s - "${R}/hist-orig" && ok "既存のレコードは変更されていない" || ng "既存のレコードが変更された"
    id="$(last_run_id)"
    [[ "$(hist_count "${id}" start)" == 1 && "$(hist_count "${id}" end)" == 1 ]] && ok "今回の start・end を追記" || ng "今回の記録がない"
    [[ "$(( $(wc -l <"${HIST}") - n ))" == 2 ]] && ok "追記は 2 行だけ" || ng "追記の行数: $(( $(wc -l <"${HIST}") - n ))"
    case_end
fi

# 過去に正しく記録された interrupted がある状態で、別の前回の実行の未完了を検知する → 許容して記録する
if selected history_past_interrupted_ok; then
    case_begin history_past_interrupted_ok
    write_valid_history
    make_prev "${PREV_ID}" "${BOOT_OLD}" "${UNUSED_PID}" 12345
    echo license198 >"${R}/stub-unity-mode"
    run_pipeline
    rc_is 198
    out_has "VM 交換・再起動による中断の可能性"
    [[ "$(hist_count "${H3}" interrupted)" == 1 ]] && ok "過去の interrupted は 1 件のまま" || ng "過去の interrupted: $(hist_count "${H3}" interrupted)"
    [[ "$(hist_count "${PREV_ID}" interrupted)" == 1 ]] && ok "今回検知した interrupted を記録" || ng "interrupted: $(hist_count "${PREV_ID}" interrupted)"
    [[ ! -e "${STATE}" ]] && ok "状態ファイルを片付けた" || ng "状態ファイルが残っている"
    case_end
fi

# 不正な履歴 → 60。履歴を変更しない（状態ファイルなしの場合）
#   bad_hist_case <name> <期待するメッセージ> <追記する行（printf の結果）>
bad_hist_case() {
    local name="$1" msg="$2" line="$3"
    selected "${name}" || return 0
    case_begin "${name}"
    write_valid_history
    printf '%s\n' "${line}" >>"${HIST}"
    before="$(fingerprint "${STATE}" "${HIST}")"
    run_pipeline
    expect_stop_unchanged "${before}" "${msg}"
    out_has "実行履歴の内容が不正です"
    case_end
}
G="20261209_130000_106"
good_start="$(rec_start "${G}" "${BOOT_NOW}")"
bad_hist_case history_too_few_columns "列数が 16 ではありません（15 列）" "${good_start%$'\t'-}"
bad_hist_case history_extra_columns "列数が 16 ではありません（17 列）" "${good_start}"$'\textra'
bad_hist_case history_bad_version "version が 1 ではありません（2）" "2${good_start#1}"
bad_hist_case history_bad_event "event が不正です（finish）" "${good_start/$'\t'start$'\t'/$'\t'finish$'\t'}"
bad_hist_case history_bad_run_id "run_id の形式が不正です" "${good_start/${G}/2026-12-09_1}"
bad_hist_case history_bad_boot_id "boot_id の形式が不正です" "${good_start/${BOOT_NOW}/not-a-boot-id}"
bad_hist_case history_missing_field "9 列目が空です（必須）" "${good_start/1. 事前確認/}"
bad_hist_case history_bad_exit_code "exit_code の形式が不正です（abc）" "$(rec_end "${H5}" "${BOOT_NOW}" failure abc -)"
bad_hist_case history_exit_code_range "exit_code の形式が不正です（256）" "$(rec_end "${H5}" "${BOOT_NOW}" failure 256 -)"
bad_hist_case history_success_nonzero "result success の exit_code が 0 ではありません" "$(rec_end "${H5}" "${BOOT_NOW}" success 1 -)"
bad_hist_case history_dup_start "同じ run_id の start が重複しています（${H1}）" "$(rec_start "${H1}" "${BOOT_OLD}")"
bad_hist_case history_dup_end "同じ run_id の end が重複しています（${H2}）" "$(rec_end "${H2}" "${BOOT_OLD}" failure 5 -)"
bad_hist_case history_dup_interrupted "同じ run_id の interrupted が重複しています（${H3}）" "$(rec_int "${H3}" "${BOOT_OLD}" abnormal_exit "${H5}")"
bad_hist_case history_end_then_interrupted "同じ run_id に end と interrupted の両方があります（${H1}）" "$(rec_int "${H1}" "${BOOT_OLD}" abnormal_exit "${H5}")"
bad_hist_case history_interrupted_then_end "同じ run_id に interrupted と end の両方があります（${H3}）" "$(rec_end "${H3}" "${BOOT_OLD}" failure 5 -)"
bad_hist_case history_end_without_start "start のない end があります（${G}）" "$(rec_end "${G}" "${BOOT_NOW}" success 0 -)"
bad_hist_case history_end_boot_mismatch "end の boot_id が start と異なります（${H5}）" "$(rec_end "${H5}" "${BOOT_OLD}" success 0 -)"
bad_hist_case history_interrupted_self "interrupted の detail（detected_by）が不正です" "$(rec_int "${H5}" "${BOOT_NOW}" abnormal_exit "${H5}")"
bad_hist_case history_signal_without_name "中断の end の detail がシグナル名ではありません" "$(rec_end "${H5}" "${BOOT_NOW}" interrupted 143 -)"
bad_hist_case history_empty_line "列数が 16 ではありません（0 列）" ""
bad_hist_case history_control_char "制御文字（タブ・改行以外）を含んでいます" "${good_start/1. 事前確認/$'1.\r'}"

# 最後の行が改行で終わっていない（書き込みが途中で終わった）→ 60、変更しない（追記で行が連結されない）
if selected history_no_trailing_newline; then
    case_begin history_no_trailing_newline
    write_valid_history
    printf '1\tstart\t%s' "${G}" >>"${HIST}"
    before="$(fingerprint "${STATE}" "${HIST}")"
    run_pipeline
    expect_stop_unchanged "${before}" "最後の行が改行で終わっていません"
    case_end
fi

# 前回の実行の状態ファイルは正しいが、無関係な run_id の壊れたレコードがある → 60。状態ファイル・履歴とも変更しない
mm_unrelated_broken() { printf '1\tend\t%s\t2026-12-09T08:09:00+0900\tbroken\n' "${H1}" >>"${HIST}"; }
mismatch_case history_unrelated_broken "列数が 16 ではありません（5 列）" mm_unrelated_broken

# 今回の実行 ID が既に履歴にある → 60（同じ run_id を重ねて記録しない）
if selected history_run_id_reused; then
    case_begin history_run_id_reused
    write_valid_history
    cp "${HIST}" "${R}/hist-base"
    # 実行 ID は <日時>_<PID>。日時を固定できないため、date のスタブで固定する
    mkdir -p "${R}/datebin"
    cat >"${R}/datebin/date" <<'SH'
#!/bin/bash
if [[ "${1:-}" == "+%Y%m%d_%H%M%S" ]]; then echo 20261209_140000; exit 0; fi
exec /bin/date "$@"
SH
    chmod +x "${R}/datebin/date"
    : >"${R}/run-ids"
    for pid_guess in $(seq "$(( $(cat /proc/sys/kernel/ns_last_pid) + 1 ))" "$(( $(cat /proc/sys/kernel/ns_last_pid) + 400 ))"); do
        rec_start "20261209_140000_${pid_guess}" "${BOOT_NOW}" >>"${R}/run-ids"
    done
    cat "${R}/run-ids" >>"${HIST}"
    before="$(fingerprint "${STATE}" "${HIST}")"
    EXTRA_ENV=(PATH="${R}/datebin:${PATH}")
    run_pipeline
    EXTRA_ENV=()
    if [[ "${RC}" == 60 ]]; then
        expect_stop_unchanged "${before}" "の記録が既に履歴にあります"
    else
        ng "実行 ID の重複を検知しなかった（終了コード ${RC}。PID の推測が外れた可能性）"
    fi
    case_end
fi

# 実行中に履歴が壊された → end を追記しない（終了コードは変えず、状態ファイルに finished を残す）
if selected history_corrupted_during_run; then
    case_begin history_corrupted_during_run
    echo pause >"${R}/stub-unity-mode"
    run_pipeline_bg
    if wait_file "${R}/unity.paused"; then
        printf '1\tbroken\n' >>"${HIST}"
        cp -p "${HIST}" "${R}/hist-corrupt"
        : >"${R}/stub-unity-mode"
        rm -f "${R}/unity.paused"
        wait_bg
        rc_is 0
        out_has "実行履歴に end を記録できませんでした"
        cmp -s "${HIST}" "${R}/hist-corrupt" && ok "壊れた履歴に追記・変更していない" || ng "履歴が変更された"
        [[ -f "${STATE}" ]] && grep -q $'^phase\tfinished$' "${STATE}" && ok "状態ファイルに finished を残した" || ng "状態ファイルに finished がない"
        before="$(fingerprint "${STATE}" "${HIST}")"
        rm -f "${R}/unity-calls"
        run_pipeline
        expect_stop_unchanged "${before}" "実行履歴の内容が不正です"
    else
        ng "Unity の起動確認に到達しない"; wait_bg
    fi
    case_end
fi

# interrupted が既に記録済み（前回の検知の後に状態ファイルを片付ける前に止まった）→ 重複させない
if selected no_duplicate_interrupted; then
    case_begin no_duplicate_interrupted
    make_prev "${PREV_ID}" "${BOOT_OLD}" "${UNUSED_PID}" 12345
    printf '1\tinterrupted\t%s\t2026-12-11T11:00:00+0900\t%s\t-\tvm_swap_or_reboot\t-\t5. Unity（WebGL ビルド）\t-\t-\t-\t-\t-\t/x\tdetected_by=20261211_110000_1\n' "${PREV_ID}" "${BOOT_OLD}" >>"${HIST}"
    echo license198 >"${R}/stub-unity-mode"
    run_pipeline
    rc_is 198
    out_has "既に履歴に記録されています（重複して記録しません）"
    [[ "$(hist_count "${PREV_ID}" interrupted)" == 1 ]] && ok "interrupted は 1 件のまま" || ng "interrupted が重複: $(hist_count "${PREV_ID}" interrupted)"
    [[ ! -e "${STATE}" ]] && ok "状態ファイルを片付けた" || ng "状態ファイルが残っている"
    # 同じ状態でもう一度実行しても増えない（状態ファイルはもうない）
    run_pipeline
    [[ "$(hist_count "${PREV_ID}" interrupted)" == 1 ]] && ok "再実行でも増えない" || ng "再実行で増えた"
    case_end
fi

# ロックの競合: 実行中のパイプラインの状態ファイル・履歴には触れない
if selected lock_contention; then
    case_begin lock_contention
    echo pause >"${R}/stub-unity-mode"
    run_pipeline_bg
    if wait_file "${R}/unity.paused"; then
        before="$(fingerprint "${STATE}" "${HIST}")"
        run_pipeline
        rc_is 60
        out_has "環境復旧（restore_environment.sh・restore_unity_license.sh）が実行中です"
        [[ "${before}" == "$(fingerprint "${STATE}" "${HIST}")" ]] && ok "実行中の状態ファイル・履歴は変更されていない" || ng "実行中の記録が変更された"
        grep -qF "前回の実行" <<<"${OUT}" && ng "ロックなしで状態ファイルを確認した" || ok "ロックを取得できないときは状態ファイルを確認しない"
        rm -f "${R}/unity.paused"
        wait_bg
        rc_is 0
        [[ "$(awk -F'\t' 'NR > 1' "${HIST}" | wc -l)" == 2 ]] && ok "履歴は 1 回分（start・end）だけ" || ng "履歴の行数: $(awk 'NR > 1' "${HIST}" | wc -l)"
    else
        ng "1 つ目のパイプラインが Unity に到達しない"; wait_bg
    fi
    case_end
fi

# 履歴の書き込み失敗: start は停止（状態ファイルを残さない）、end は終了コードを変えずに状態ファイルに残す
if selected history_write_fail; then
    case_begin history_write_fail
    EXTRA_ENV=(CC_MUSE_PIPELINE_TEST_FAIL_AT=history_start)
    run_pipeline
    EXTRA_ENV=()
    rc_is 60
    out_has "実行履歴に start を記録できません"
    [[ ! -e "${STATE}" ]] && ok "状態ファイルを残していない" || ng "状態ファイルが残っている"
    [[ ! -e "${R}/unity-calls" ]] && ok "Unity は起動していない" || ng "Unity が起動された"
    [[ "$(awk 'NR > 1' "${HIST}" | wc -l)" == 0 ]] && ok "履歴に記録なし" || ng "履歴に記録がある"
    EXTRA_ENV=(CC_MUSE_PIPELINE_TEST_FAIL_AT=history_end)
    run_pipeline
    EXTRA_ENV=()
    rc_is 0
    out_has "実行履歴に end を記録できませんでした"
    [[ -f "${STATE}" ]] && grep -q $'^phase\tfinished$' "${STATE}" && grep -q $'^exit_code\t0$' "${STATE}" \
        && ok "状態ファイルに終了（finished・終了コード 0）を残した" || ng "状態ファイルに終了が残っていない"
    run_pipeline
    rc_is 60
    out_has "履歴に end を記録できていません"
    case_end
fi

# 原子的な状態の更新: 各ステップで置き換え、更新に失敗しても前の内容が完全な形で残る（一時ファイルを残さない）
if selected atomic_state; then
    case_begin atomic_state
    echo pause_scene >"${R}/stub-unity-mode"
    EXTRA_ENV=("CC_MUSE_PIPELINE_TEST_FAIL_AT=state_write:4")
    run_pipeline_bg
    EXTRA_ENV=()
    if wait_file "${R}/unity.paused"; then
        pid="$(cat "${R}/pl.pid")"
        grep -q $'^step\t3. Blender（FBX 生成）$' "${STATE}" && ok "ステップ 4 の更新に失敗し、ステップ 3 の内容が残っている" || ng "状態: $(grep '^step' "${STATE}")"
        [[ "$(grep -c $'\t' "${STATE}")" == 13 ]] && ok "13 項目すべてある（途中まで書かれていない）" || ng "項目数: $(grep -c $'\t' "${STATE}")"
        grep -q "^pid	${pid}$" "${STATE}" && grep -q "^pid_starttime	$(proc_start_of "${pid}")$" "${STATE}" \
            && ok "実行主体の PID・starttime" || ng "PID・starttime が一致しない"
        grep -q "^git_sha	${REPO_SHA}$" "${STATE}" && ok "Git SHA" || ng "Git SHA"
        grep -q "^boot_id	${BOOT_NOW}$" "${STATE}" && ok "boot_id" || ng "boot_id"
        mode_is "${STATE}" 600
        ls -A "${SD}" | grep -q '^\.pipeline-current\.state\.tmp' && ng "一時ファイルが残っている" || ok "一時ファイルなし"
        rm -f "${R}/unity.paused"
        wait_bg
        rc_is 0
        grep -qF "実行中の状態ファイルを更新できませんでした" <<<"${OUT}" && ok "更新の失敗を警告" || ng "警告がない"
    else
        ng "シーン生成に到達しない"; wait_bg
    fi
    # 更新ごとに別のファイル（inode）に置き換わる
    echo pause >"${R}/stub-unity-mode"
    run_pipeline_bg
    if wait_file "${R}/unity.paused"; then
        i1="$(stat -c %i "${STATE}")"
        # 確認が終わるまでステップ 2b の状態ファイルへのハードリンクを保持し、inode の番号が解放・再利用されないようにする
        # （置き換えが 2 回続くと、解放された番号が次の一時ファイルに再利用されることがあり、置き換えていても同じ番号になる）
        ln -- "${STATE}" "${R}/state-2b.hold"
        grep -q $'^step\t2b. Unity 起動確認・ライセンスエラー検知$' "${STATE}" && ok "ステップ 2b に更新" || ng "ステップ: $(grep '^step' "${STATE}")"
        rm -f "${R}/unity.paused"
        echo pause_scene >"${R}/stub-unity-mode"
        if wait_file "${R}/unity.paused"; then
            [[ "$(stat -c %i "${STATE}")" != "${i1}" ]] && ok "rename による置き換え（inode が変わる）" || ng "inode が同じ"
            rm -f "${R}/unity.paused"
        fi
        rm -f -- "${R}/state-2b.hold"
        wait_bg
    else
        ng "起動確認に到達しない"; wait_bg
    fi
    case_end
fi

# 新規ログの権限: 親（新規作成）0700、実行ごとのディレクトリ 0700、pipeline.log・summary.txt・標準出力のログ 0600
if selected log_permissions; then
    case_begin log_permissions
    run_pipeline
    rc_is 0
    id="$(last_run_id)"
    mode_is "${LOGP}" 700
    mode_is "${LOGP}/${id}" 700
    mode_is "${LOGP}/${id}/pipeline.log" 600
    mode_is "${LOGP}/${id}/summary.txt" 600
    for f in unity_startup_check.stdout.log unity_scene.stdout.log unity_webgl.stdout.log blender.stdout.log zip.stdout.log; do
        mode_is "${LOGP}/${id}/${f}" 600
    done
    case_end
fi

# 既存のログ（親 2770・既存の実行ごとのディレクトリ・ファイル）は変更しない。新しい実行のディレクトリは 0700
if selected existing_logs_unchanged; then
    case_begin existing_logs_unchanged
    mkdir -p "${LOGP}/20261201_000000_1"
    chmod 2770 "${LOGP}"; chmod 2770 "${LOGP}/20261201_000000_1"
    echo old >"${LOGP}/20261201_000000_1/pipeline.log"; chmod 0644 "${LOGP}/20261201_000000_1/pipeline.log"
    before="$(fingerprint "${LOGP}/20261201_000000_1" "${LOGP}/20261201_000000_1/pipeline.log")"
    run_pipeline
    rc_is 0
    mode_is "${LOGP}" 2770
    [[ "${before}" == "$(fingerprint "${LOGP}/20261201_000000_1" "${LOGP}/20261201_000000_1/pipeline.log")" ]] \
        && ok "既存の実行ごとのディレクトリ・ファイルは変更されていない" || ng "既存のログが変更された"
    id="$(last_run_id)"
    mode_is "${LOGP}/${id}" 700
    case_end
fi

# ログの親ディレクトリが使えない（その他に権限・シンボリックリンク）→ 60。親の権限は変更しない
if selected log_parent_unsafe; then
    case_begin log_parent_unsafe
    # 既存の親ディレクトリに other の権限がある（例: 755）→ 変更せず警告して続ける。実行ごとのディレクトリは 0700
    mkdir -p "${LOGP}"; chmod 0755 "${LOGP}"
    run_pipeline
    rc_is 0
    out_has "ログの親ディレクトリにその他（other）の権限があります"
    mode_is "${LOGP}" 755
    d="$(ls -1 "${LOGP}" | grep -E '^[0-9]{8}_' | tail -n 1)"
    mode_is "${LOGP}/${d}" 700
    # 所有者が実行ユーザーでない → 60（変更しない）
    rm -rf "${LOGP}"; mkdir -p "${LOGP}"; chmod 0700 "${LOGP}"; chown 65534 "${LOGP}"
    : >"${R}/hist-before"; [[ -e "${HIST}" ]] && cp -p "${HIST}" "${R}/hist-before"
    run_pipeline
    rc_is 60
    out_has "ログの親ディレクトリの所有者が実行ユーザーでないため使用しません"
    [[ "$(stat -c %u "${LOGP}")" == 65534 ]] && ok "所有者を変更していない" || ng "所有者が変更された"
    cmp -s "${R}/hist-before" "${HIST}" 2>/dev/null || [[ ! -s "${R}/hist-before" && ! -e "${HIST}" ]] \
        && ok "履歴に記録していない" || ng "履歴に記録された"
    chown 0 "${LOGP}"
    rm -rf "${LOGP}"; mkdir -p "${R}/elsewhere"; ln -s "${R}/elsewhere" "${LOGP}"
    run_pipeline
    rc_is 60
    out_has "ログの親ディレクトリがシンボリックリンクのため使用しません"
    [[ -z "$(ls -A "${R}/elsewhere")" ]] && ok "リンク先には何も作成していない" || ng "リンク先に作成された"
    case_end
fi

# 状態の確認より前の停止（ロック競合・復旧セッションの進行中）では履歴を作らない
if selected no_record_before_lock; then
    case_begin no_record_before_lock
    mkdir -p "${SD}/license-restore"; chmod 0700 "${SD}" "${SD}/license-restore"
    printf 'session_id\t0123456789abcdef0123\nphase\tprepared\nboot_id\t%s\nreason\t\n' "${BOOT_NOW}" >"${SD}/license-restore/current.state"
    chmod 0600 "${SD}/license-restore/current.state"
    run_pipeline
    rc_is 60
    out_has "ライセンスの復旧セッション 0123456789abcdef0123 が進行中です"
    [[ ! -e "${HIST}" && ! -e "${STATE}" ]] && ok "履歴・状態ファイルを作成していない" || ng "履歴・状態ファイルが作成された"
    case_end
fi


# ----------------------------------------------------------------------------
# 履歴の読み取りの失敗と内容の不正の区別（診断）。読み取りに失敗した確認は通過させず、内容の不正とは別の理由として報告する。
# 再試行はしない。end を記録できない場合の動作（終了コードは変えず、状態ファイルに finished を残し、次回は 60）は従来どおり
# ----------------------------------------------------------------------------
# end の記録の前の確認で、実際の open・read の失敗を起こす（テスト用の失敗点で、読むパスを存在しないパス・ディレクトリ・/proc/self/mem に差し替える）
#   read_fail_end_case <名前> <失敗点> <理由の文言>
read_fail_end_case() {
    local name="$1" fault="$2" reason="$3" id
    selected "${name}" || return 0
    case_begin "${name}"
    EXTRA_ENV=("CC_MUSE_PIPELINE_TEST_FAIL_AT=${fault}:end")
    run_pipeline
    EXTRA_ENV=()
    rc_is 0
    out_has "実行履歴に end を記録できませんでした"
    out_has "end を記録できなかった理由: validate_history（読み取りの失敗）: ${reason}"
    out_lacks "見出し行（形式・バージョン）が想定と異なります"
    out_lacks "run_pipeline.sh: line"     # 開けない場合などのシェルのエラーが標準エラーに漏れない
    id="$(last_run_id)"
    [[ "$(hist_count "${id}" start)" == 1 && "$(hist_count "${id}" end)" == 0 ]] && ok "履歴は start だけ（end を追記していない）" || ng "履歴の記録: start $(hist_count "${id}" start)、end $(hist_count "${id}" end)"
    [[ -f "${STATE}" ]] && grep -q $'^phase\tfinished$' "${STATE}" && grep -q $'^exit_code\t0$' "${STATE}" \
        && ok "状態ファイルに終了（finished・終了コード 0）を残した" || ng "状態ファイルに終了が残っていない"
    run_pipeline
    rc_is 60
    out_has "履歴に end を記録できていません"
    case_end
}
read_fail_end_case history_read_fail_open history_open_fail "見出し行を読み取れません（開けません: No such file or directory）"
read_fail_end_case history_read_fail_eio history_read_eio "見出し行を読み取れません（読み取りエラー: Input/output error）"
read_fail_end_case history_read_fail_isdir history_read_isdir "見出し行を読み取れません（読み取りエラー: Is a directory）"
read_fail_end_case history_read_fail_tail history_tail_eio "最後の 1 バイトを読み取れません（tail: Input/output error）"
read_fail_end_case history_read_fail_tr history_tr_fail "制御文字の確認でファイルを読み取れません（tr: Is a directory）"
read_fail_end_case history_read_fail_awk history_awk_eio "レコードの確認でファイルを読み取れません（awk の終了コード 2: Input/output error）"

# 実行の開始時（既存の履歴の確認）に読み取りに失敗 → 60（「読み取れません」として報告し、「内容が不正」とは報告しない）。履歴は変更しない
#   read_fail_ensure_case <名前> <失敗点> <理由の文言>
read_fail_ensure_case() {
    local name="$1" fault="$2" reason="$3" before
    selected "${name}" || return 0
    case_begin "${name}"
    write_valid_history
    before="$(fingerprint "${STATE}" "${HIST}")"
    EXTRA_ENV=("CC_MUSE_PIPELINE_TEST_FAIL_AT=${fault}:ensure")
    run_pipeline
    EXTRA_ENV=()
    expect_stop_unchanged "${before}" "実行履歴を読み取れません（${reason}）"
    out_lacks "実行履歴の内容が不正です"
    out_lacks "run_pipeline.sh: line"
    case_end
}
read_fail_ensure_case history_ensure_read_eio history_read_eio "見出し行を読み取れません（読み取りエラー: Input/output error）"
read_fail_ensure_case history_ensure_awk_eio history_awk_eio "レコードの確認でファイルを読み取れません（awk の終了コード 2: Input/output error）"

# 実行中に履歴の内容が実際に変わった（見出し行の CR・BOM・バージョン、最後の改行の欠落）→ end を追記しない。
# 理由は内容の不正として、長さ・最初に異なる位置・CR・BOM を示す（読み取りの失敗とは報告しない）
#   content_end_case <名前> <変更する関数> <理由の文言>
content_end_case() {
    local name="$1" mutate="$2" reason="$3"
    selected "${name}" || return 0
    case_begin "${name}"
    echo pause >"${R}/stub-unity-mode"
    run_pipeline_bg
    if wait_file "${R}/unity.paused"; then
        "${mutate}"
        cp -p "${HIST}" "${R}/hist-mutated"
        : >"${R}/stub-unity-mode"
        rm -f "${R}/unity.paused"
        wait_bg
        rc_is 0
        out_has "実行履歴に end を記録できませんでした"
        out_has "end を記録できなかった理由: validate_history: ${reason}"
        out_lacks "読み取りの失敗"
        cmp -s "${HIST}" "${R}/hist-mutated" && ok "履歴に追記・変更していない" || ng "履歴が変更された"
        [[ -f "${STATE}" ]] && grep -q $'^phase\tfinished$' "${STATE}" && ok "状態ファイルに finished を残した" || ng "状態ファイルに finished がない"
    else
        ng "Unity の起動確認に到達しない"; wait_bg
    fi
    case_end
}
mut_crlf() { sed -i '1s/$/\r/' "${HIST}"; }
mut_bom() { sed -i '1s/^/\xef\xbb\xbf/' "${HIST}"; }
mut_version() { sed -i '1s/^#version/#version2/' "${HIST}"; }
mut_no_newline() { truncate -s -1 "${HIST}"; }
content_end_case history_end_header_crlf mut_crlf "見出し行（形式・バージョン）が想定と異なります（長さ 164 バイト、期待 163 バイト。最初に異なる位置: 164 バイト目。CR: あり、BOM: なし）"
content_end_case history_end_header_bom mut_bom "見出し行（形式・バージョン）が想定と異なります（長さ 166 バイト、期待 163 バイト。最初に異なる位置: 1 バイト目。CR: なし、BOM: あり）"
content_end_case history_end_header_version mut_version "見出し行（形式・バージョン）が想定と異なります（長さ 164 バイト、期待 163 バイト。最初に異なる位置: 9 バイト目。CR: なし、BOM: なし）"
content_end_case history_end_no_newline mut_no_newline "最後の行が改行で終わっていません"

# 実行の開始時: 見出し行だけで改行がない（EOF）・空の履歴 → 60（内容の不正）。履歴は変更しない
#   eof_ensure_case <名前> <履歴の内容（printf の書式）> <理由の文言>
eof_ensure_case() {
    local name="$1" content="$2" reason="$3" before
    selected "${name}" || return 0
    case_begin "${name}"
    mkdir -p "${SD}"; chmod 0700 "${SD}"
    # shellcheck disable=SC2059
    printf "${content}" >"${HIST}"; chmod 0600 "${HIST}"
    before="$(fingerprint "${STATE}" "${HIST}")"
    run_pipeline
    expect_stop_unchanged "${before}" "実行履歴の内容が不正です（${reason}）"
    out_lacks "読み取れません"
    case_end
}
eof_ensure_case history_header_eof "${HEADER//%/%%}" "見出し行が改行で終わっていません（ファイルの終わり。163 バイト）"
eof_ensure_case history_empty "" "履歴が空です（見出し行がありません）"

echo
echo "結果: ${PASSED} 件成功、${FAILED} 件失敗"
if (( FAILED > 0 )); then
    printf '  失敗: %s\n' "${FAILED_NAMES[@]}"
    exit 1
fi
exit 0
