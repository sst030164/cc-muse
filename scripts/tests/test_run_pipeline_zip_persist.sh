#!/usr/bin/env bash
# ok・ng は常に 0 を返すため A && ok || ng の形を使う
# shellcheck disable=SC2015,SC2016,SC2317
# run_pipeline.sh の ZIP の永続化・バックアップ（STEP 10-3e-1）のテスト（Claude Code の作業コンテナ専用。Muse では実行しない）。
#
# テスト用のルート（CC_MUSE_PIPELINE_TEST_ROOT）の下に擬似の /home/hatch を作り、Unity（unity-run）と Blender をスタブに置き換えて
# run_pipeline.sh を実際に実行する。ZIP の作成・公開は本物の python3 で行い、テスト用の失敗点（CC_MUSE_PIPELINE_TEST_FAIL_AT）・
# 停止点（CC_MUSE_PIPELINE_TEST_PAUSE_AT）で、公開の確定前・確定後の失敗と強制終了を再現する。
# スタブ（メモリの診断のテストと共通の形）は、ケースが書いた計画（R/plan.<ステップ>）を実行し、R/exit.<ステップ> の終了コードで終わる。
# シグナルは、このテストが起動したパイプラインと、このテストが起動したスタブ（環境変数 STUB_ROOT で識別）にだけ送る。
#
# 使い方: bash scripts/tests/test_run_pipeline_zip_persist.sh [ケース名,ケース名,...]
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

WORK="$(realpath -e -- "$(mktemp -d "${TMPDIR:-/tmp}/cczip.XXXXXX")")"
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
    for f in loader.js framework.js data wasm; do echo "x $$ ${RANDOM}" >"${out}/Build/${n}.${f}"; done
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

# ----------------------------------------------------------------------------
# ZIP の確認用
# ----------------------------------------------------------------------------
UD() { echo "${H}/workspace/output/cc-muse/unity"; }
ZIPF() { echo "$(UD)/sample-house-webgl.zip"; }
PREVF() { echo "$(UD)/.sample-house-webgl.zip.previous"; }
fp() { if [[ -f "$1" && ! -L "$1" ]]; then echo "$(stat -c '%i' -- "$1") $(sha256sum <"$1" | awk '{print $1}')"; elif [[ -L "$1" ]]; then echo "link $(readlink -- "$1")"; else echo none; fi; }
sha_of() { sha256sum <"$1" | awk '{print $1}'; }
tmp_left() { find "$(UD)" -maxdepth 1 \( -name '.sample-house-webgl.zip.tmp*' -o -name '.sample-house-webgl.zip.previous.tmp*' \) -printf '%f ' 2>/dev/null; }
no_tmp_left() { local l; l="$(tmp_left)"; [[ -z "${l}" ]] && ok "一時ファイルは残っていない" || ng "一時ファイルが残っている: ${l}"; }
zip_ok() { python3 -I -c 'import sys, zipfile; z = zipfile.ZipFile(sys.argv[1]); sys.exit(1 if z.testzip() is not None or "sample-house-webgl/index.html" not in z.namelist() else 0)' "$1" 2>/dev/null; }
# 作成時に記録した一時 ZIP の SHA256（今回の実行の zip.stdout.log）
built_sha() { awk -F'\t' '$1 == "sha256" {print $2}' "$(last_log_dir)/zip.stdout.log" 2>/dev/null | tail -n 1; }
history_end_is() {  # history_end_is <result> <exit_code> <zip_sha256 または ->
    local id; id="$(last_run_id)"
    [[ "$(hist_field "${id}" end 7)" == "$1" && "$(hist_field "${id}" end 8)" == "$2" ]] && ok "履歴: end $1・$2" || ng "履歴: $(hist_field "${id}" end 7)/$(hist_field "${id}" end 8)（期待 $1/$2）"
    [[ "$(hist_field "${id}" end 14)" == "$3" ]] && ok "履歴の zip_sha256: $3" || ng "履歴の zip_sha256: $(hist_field "${id}" end 14)（期待 $3）"
}
# 成功した実行で ZIP を用意し、その指紋を記録する（OLD_ZIP・OLD_PREV）
prepare_zip() {
    run_pipeline
    [[ "${RC}" == 0 ]] || ng "準備の実行が失敗（${RC}）"
    OLD_ZIP="$(fp "$(ZIPF)")"; OLD_PREV="$(fp "$(PREVF)")"
}
zip_unchanged() {
    [[ "$(fp "$(ZIPF)")" == "${OLD_ZIP}" ]] && ok "既存の ZIP は変更されていない（inode・SHA256）" || ng "既存の ZIP が変更された"
}

# ----------------------------------------------------------------------------
# 正常系
# ----------------------------------------------------------------------------
# 初回（既存の ZIP がない）: 新規に公開する。バックアップはない。close の後に fsync し、SHA256 を一時 ZIP で計算して履歴に記録する
if selected first_publish; then
    case_begin first_publish
    run_pipeline
    rc_is 0
    out_has "zip: fsync OK"
    out_has "zip: integrity OK"
    out_has $'previous_none\t'
    out_has $'published\tnew'
    out_has "ZIP を公開しました（方式: new）"
    [[ -f "$(ZIPF)" ]] && zip_ok "$(ZIPF)" && ok "ZIP は正しい（CRC・index.html）" || ng "ZIP が不正"
    [[ ! -e "$(PREVF)" ]] && ok "バックアップはない（既存の ZIP がないため）" || ng "バックアップがある"
    [[ "$(stat -c %h "$(ZIPF)")" == 1 ]] && ok "ZIP のリンク数は 1（一時 ZIP の名前は残っていない）" || ng "ZIP のリンク数: $(stat -c %h "$(ZIPF)")"
    [[ "$(built_sha)" == "$(sha_of "$(ZIPF)")" ]] && ok "作成時の SHA256 と公開した ZIP が一致" || ng "SHA256 が一致しない"
    history_end_is success 0 "$(sha_of "$(ZIPF)")"
    no_tmp_left
    mode="$(stat -c %a "$(last_log_dir)/zip_publish.log")"
    [[ "${mode}" == 600 ]] && ok "zip_publish.log は 0600" || ng "zip_publish.log の権限: ${mode}"
    case_end
fi

# 2 回目（既存の ZIP がある）: 既存の ZIP を .previous に保持（同じ inode）し、新しい ZIP に置き換える
if selected replace_with_backup; then
    case_begin replace_with_backup
    prepare_zip
    run_pipeline
    rc_is 0
    out_has $'published\texchange'
    out_has "以前の ZIP のバックアップ: $(PREVF)"
    summary_has "ZIP: 以前の ZIP を $(PREVF) に保持しました（1 世代）"
    [[ "$(fp "$(PREVF)")" == "${OLD_ZIP}" ]] && ok "以前の ZIP をバックアップに保持（inode・SHA256 が同じ）" || ng "バックアップが以前の ZIP と異なる"
    [[ "$(fp "$(ZIPF)")" != "${OLD_ZIP}" ]] && zip_ok "$(ZIPF)" && ok "ZIP は新しいものに置き換わった" || ng "ZIP が置き換わっていない"
    [[ "$(stat -c %h "$(PREVF)")" == 1 && "$(stat -c %h "$(ZIPF)")" == 1 ]] && ok "リンク数は ZIP・バックアップともに 1" || ng "リンク数が想定外"
    history_end_is success 0 "$(sha_of "$(ZIPF)")"
    no_tmp_left
    # 3 回目: バックアップは 1 世代（直前の ZIP に置き換わる）
    MID="$(fp "$(ZIPF)")"
    run_pipeline
    rc_is 0
    [[ "$(fp "$(PREVF)")" == "${MID}" ]] && ok "バックアップは直前の ZIP（1 世代）" || ng "バックアップが直前の ZIP ではない"
    case_end
fi

# ----------------------------------------------------------------------------
# 公開の確定前の失敗: 既存の ZIP は変更しない。新しい ZIP は公開しない（66）
# ----------------------------------------------------------------------------
#   pre_case <名前> <失敗点> <出力に含まれるべき文言> <バックアップの期待（unchanged / zip）>
pre_case() {
    local name="$1" point="$2" msg="$3" prev_expect="$4"
    selected "${name}" || return 0
    case_begin "${name}"
    prepare_zip
    EXTRA_ENV=("CC_MUSE_PIPELINE_TEST_FAIL_AT=${point}")
    run_pipeline
    EXTRA_ENV=()
    rc_is 66
    out_has "${msg}"
    ! grep -q $'^published\t' "$(last_log_dir)/zip_publish.log" 2>/dev/null && ok "公開の確定の記録はない" || ng "公開の確定の記録がある"
    zip_unchanged
    case "${prev_expect}" in
        unchanged) [[ "$(fp "$(PREVF)")" == "${OLD_PREV}" ]] && ok "バックアップは変更されていない" || ng "バックアップが変更された" ;;
        zip) [[ "$(fp "$(PREVF)")" == "${OLD_ZIP}" ]] && ok "バックアップは既存の ZIP（同じ inode）" || ng "バックアップが既存の ZIP ではない" ;;
    esac
    [[ "$(stat -c %h "$(ZIPF)")" -le 2 ]] && ok "既存の ZIP のリンク数は想定内" || ng "既存の ZIP のリンク数が想定外"
    no_tmp_left
    history_end_is failure 66 -
    summary_has "公開の確定前"
    case_end
}
pre_case verify_fail zip_verify "ZIP の作成または検証に失敗しました（公開の確定前。既存の ZIP は変更していません" unchanged
pre_case fsync_fail zip_fsync "zip: テスト用の失敗点（zip_fsync）" unchanged
pre_case publish_verify_fail zip_publish_verify "一時 ZIP の SHA256 が検証したものと一致しません" unchanged
pre_case backup_fsync_fail zip_backup_fsync "既存の ZIP をバックアップ・永続化できないため、新しい ZIP を公開しません（既存の ZIP は変更していません）" unchanged
pre_case backup_link_fail zip_backup_link "既存の ZIP をバックアップ・永続化できないため、新しい ZIP を公開しません" unchanged
pre_case backup_rename_fail zip_backup_rename "既存の ZIP をバックアップ・永続化できないため、新しい ZIP を公開しません" unchanged
pre_case backup_dirsync_fail zip_backup_dirsync "既存の ZIP をバックアップ・永続化できないため、新しい ZIP を公開しません" zip
pre_case commit_fail zip_commit "ZIP を公開できません（既存の ZIP は変更していません）" zip

# 初回（既存の ZIP がない）で公開に失敗 → ZIP は作られない
if selected first_commit_fail; then
    case_begin first_commit_fail
    EXTRA_ENV=(CC_MUSE_PIPELINE_TEST_FAIL_AT=zip_commit)
    run_pipeline
    EXTRA_ENV=()
    rc_is 66
    [[ ! -e "$(ZIPF)" && ! -e "$(PREVF)" ]] && ok "ZIP・バックアップは作られていない" || ng "ZIP またはバックアップがある"
    no_tmp_left
    case_end
fi

# 出力先・バックアップ先がシンボリックリンク → ZIP を作る前に 66。リンク・リンク先は変更しない
if selected symlink_targets; then
    case_begin symlink_targets
    mkdir -p "$(UD)"
    echo keep >"${R}/target.zip"
    ln -s "${R}/target.zip" "$(ZIPF)"
    run_pipeline
    rc_is 66
    out_has "ZIP の出力先が通常のファイルではありません（シンボリックリンクなど。既存のものは変更していません）"
    [[ -L "$(ZIPF)" && "$(cat "${R}/target.zip")" == keep ]] && ok "リンク・リンク先は変更されていない" || ng "リンクまたはリンク先が変わった"
    out_lacks "zip: added"
    rm -f "$(ZIPF)"
    ln -s "${R}/target.zip" "$(PREVF)"
    run_pipeline
    rc_is 66
    out_has "ZIP のバックアップ先が通常のファイルではありません"
    [[ -L "$(PREVF)" && "$(cat "${R}/target.zip")" == keep ]] && ok "バックアップ先のリンクは変更されていない" || ng "バックアップ先のリンクが変わった"
    no_tmp_left
    case_end
fi

# 以前の実行で残った一時ファイル（旧形式・他の実行）→ 警告するだけで削除しない。今回の公開は正常
if selected leftovers_reported; then
    case_begin leftovers_reported
    mkdir -p "$(UD)"
    echo old >"$(UD)/.sample-house-webgl.zip.tmp"
    echo old2 >"$(UD)/.sample-house-webgl.zip.tmp.20200101_000000_1"
    echo old3 >"$(UD)/.sample-house-webgl.zip.previous.tmp.20200101_000000_1"
    run_pipeline
    rc_is 0
    out_has "以前の実行で残った ZIP の一時ファイルがあります（自動では削除しません。内容を確認して手動で削除してください）: $(UD)/.sample-house-webgl.zip.tmp"
    out_has "$(UD)/.sample-house-webgl.zip.tmp.20200101_000000_1"
    out_has "$(UD)/.sample-house-webgl.zip.previous.tmp.20200101_000000_1"
    [[ "$(cat "$(UD)/.sample-house-webgl.zip.tmp")" == old && "$(cat "$(UD)/.sample-house-webgl.zip.tmp.20200101_000000_1")" == old2 \
        && "$(cat "$(UD)/.sample-house-webgl.zip.previous.tmp.20200101_000000_1")" == old3 ]] && ok "残った一時ファイルは削除・変更していない" || ng "残った一時ファイルが変わった"
    case_end
fi

# ----------------------------------------------------------------------------
# 一時 ZIP の後片付け: 同一性（dev・inode・所有者・通常のファイル・リンク数）を確認できない場合は削除しない
# ----------------------------------------------------------------------------
#   tmp_case <名前> <失敗点> <出力に含まれるべき文言>
tmp_case() {
    local name="$1" point="$2" msg="$3" left
    selected "${name}" || return 0
    case_begin "${name}"
    prepare_zip
    EXTRA_ENV=("CC_MUSE_PIPELINE_TEST_FAIL_AT=${point}")
    run_pipeline
    EXTRA_ENV=()
    rc_is 66
    zip_unchanged
    out_has "${msg}"
    left="$(tmp_left)"
    [[ "${left}" == ".sample-house-webgl.zip.tmp.$(last_run_id) " ]] && ok "一時 ZIP のパスにあるものは削除していない" || ng "一時 ZIP のパス: ${left:-なし}"
    out_lacks "作成途中の一時 ZIP を削除しました"
    case_end
}
tmp_case tmp_identity_unknown zip_no_identity "一時 ZIP の識別情報（dev・inode）を確認できないため削除しません"
tmp_case tmp_replaced zip_replace_tmp "一時 ZIP が作成したもの（通常のファイル・dev・inode・所有者・リンク数）と一致しないため削除しません"
if (( EUID == 0 )); then
    tmp_case tmp_owner_changed zip_chown_tmp "一時 ZIP が作成したもの（通常のファイル・dev・inode・所有者・リンク数）と一致しないため削除しません"
fi
# 置き換えられた一時 ZIP の内容は変わらない（別のファイルを削除・変更しない）
if selected tmp_replaced_content; then
    case_begin tmp_replaced_content
    EXTRA_ENV=(CC_MUSE_PIPELINE_TEST_FAIL_AT=zip_replace_tmp)
    run_pipeline
    EXTRA_ENV=()
    rc_is 66
    [[ "$(cat "$(UD)/.sample-house-webgl.zip.tmp.$(last_run_id)")" == other ]] && ok "置き換えられたファイルの内容は変わらない" || ng "置き換えられたファイルが変わった"
    case_end
fi

# ----------------------------------------------------------------------------
# 公開・バックアップの途中での外部からの置き換え（競合）: 確認していないファイルを上書き・削除しない
# ----------------------------------------------------------------------------
# 停止点で外部のプロセスの代わりにテストがファイルを置き換え、再開する
#   race_run <停止点> <置き換えの処理（シェルの断片）>
race_run() {
    local point="$1" action="$2"
    EXTRA_ENV=("CC_MUSE_PIPELINE_TEST_PAUSE_AT=${point}")
    run_pipeline_bg
    EXTRA_ENV=()
    if wait_file "${R}/pause.${point}"; then
        eval "${action}"
        rm -f "${R}/pause.${point}"
        wait_bg
        return 0
    fi
    ng "停止点 ${point} に到達しない"; wait_bg
    return 1
}
# 公開の直前に出力先が置き換えられた → 入れ替え（RENAME_EXCHANGE）で置き換えたものは一時 ZIP のパスに残り、上書き・削除しない（確定後の異常として 66）
if selected race_final_before_commit; then
    case_begin race_final_before_commit
    prepare_zip
    if race_run zip_before_commit 'echo intruder >"${R}/x.zip"; mv -f "${R}/x.zip" "$(ZIPF)"'; then
        rc_is 66
        out_has "公開の直前に出力先が確認したものから置き換えられていました。置き換えていたものを削除せずに残しました"
        [[ "$(cat "$(UD)/.sample-house-webgl.zip.tmp.$(last_run_id)")" == intruder ]] && ok "置き換えていたファイルは上書き・削除されずに残っている" || ng "置き換えていたファイルが失われた"
        [[ "$(sha_of "$(ZIPF)")" == "$(built_sha)" ]] && ok "出力先は今回の ZIP（公開は確定）" || ng "出力先が今回の ZIP ではない"
        [[ "$(fp "$(PREVF)")" == "${OLD_ZIP}" ]] && ok "以前の ZIP はバックアップに保持" || ng "以前の ZIP がバックアップにない"
    fi
    case_end
fi
# バックアップの途中（既存の ZIP を開いて fsync した後、ハードリンクの前）に出力先が置き換えられた
#   (1) 以前の ZIP に別の名前が残っている → バックアップは開いたファイル（以前の ZIP）から作る。置き換えたものは公開時の入れ替えで一時 ZIP のパスに残る（66）
if selected race_final_during_backup; then
    case_begin race_final_during_backup
    prepare_zip
    if race_run zip_backup_after_open 'ln "$(ZIPF)" "${R}/old.keep"; echo intruder >"${R}/x.zip"; mv -f "${R}/x.zip" "$(ZIPF)"'; then
        rc_is 66
        [[ "$(fp "$(PREVF)")" == "${OLD_ZIP}" ]] && ok "バックアップは開いて fsync した以前の ZIP（置き換えたものではない）" || ng "バックアップが以前の ZIP ではない: $(fp "$(PREVF)")"
        [[ "$(cat "$(UD)/.sample-house-webgl.zip.tmp.$(last_run_id)")" == intruder ]] && ok "置き換えていたファイルは上書き・削除されずに残っている" || ng "置き換えていたファイルが失われた"
        [[ "$(sha_of "$(ZIPF)")" == "$(built_sha)" ]] && ok "出力先は今回の ZIP" || ng "出力先が今回の ZIP ではない"
    fi
    case_end
fi
#   (2) 以前の ZIP がほかに名前を持たない（外部の置き換えで既に失われた）→ バックアップできないため公開しない。置き換えたものは上書きしない
if selected race_final_during_backup_lost; then
    case_begin race_final_during_backup_lost
    prepare_zip
    if race_run zip_backup_after_open 'echo intruder >"${R}/x.zip"; mv -f "${R}/x.zip" "$(ZIPF)"'; then
        rc_is 66
        out_has "既存の ZIP をバックアップ・永続化できないため、新しい ZIP を公開しません"
        [[ "$(cat "$(ZIPF)")" == intruder ]] && ok "置き換えたファイルは上書きされていない（公開しない）" || ng "置き換えたファイルが上書きされた"
        [[ ! -e "$(PREVF)" ]] && ok "バックアップは作られていない" || ng "バックアップがある"
        no_tmp_left
    fi
    case_end
fi
# バックアップ先（.previous）が入れ替えの直前に置き換えられた → 置き換えたものは削除せずに残し、警告して公開は続ける
if selected race_previous_replaced; then
    case_begin race_previous_replaced
    prepare_zip
    run_pipeline   # 2 回目で .previous ができる
    OLD_ZIP="$(fp "$(ZIPF)")"
    if race_run zip_backup_before_rename 'echo other >"${R}/y.zip"; mv -f "${R}/y.zip" "$(PREVF)"'; then
        rc_is 0
        out_has "以前のバックアップが確認したものと異なるため削除せずに残しました（置き換えられた可能性）"
        [[ "$(cat "$(UD)/.sample-house-webgl.zip.previous.tmp.$(last_run_id)")" == other ]] && ok "置き換えられたバックアップは残っている" || ng "置き換えられたバックアップが失われた"
        [[ "$(fp "$(PREVF)")" == "${OLD_ZIP}" ]] && ok "バックアップは直前の ZIP" || ng "バックアップが直前の ZIP ではない"
    fi
    case_end
fi
# 初回（既存の ZIP がない）で、公開の直前に出力先が作られた → 公開しない（上書きしない）
if selected race_final_created; then
    case_begin race_final_created
    if race_run zip_before_commit 'mkdir -p "$(UD)"; echo intruder >"$(ZIPF)"'; then
        rc_is 66
        out_has "公開の直前に ZIP の出力先が作られたため公開しません（上書きしません）"
        [[ "$(cat "$(ZIPF)")" == intruder ]] && ok "作られたファイルは上書きされていない" || ng "作られたファイルが上書きされた"
    fi
    case_end
fi
# renameat2(RENAME_EXCHANGE) が使えない → 公開しない（上書きを伴う rename には切り替えない）
if selected no_exchange_refused; then
    case_begin no_exchange_refused
    prepare_zip
    EXTRA_ENV=(CC_MUSE_PIPELINE_TEST_FAIL_AT=zip_no_exchange)
    run_pipeline
    EXTRA_ENV=()
    rc_is 66
    out_has "renameat2(RENAME_EXCHANGE) が使えないため公開しません（既存の ZIP は変更していません）"
    zip_unchanged
    no_tmp_left
    case_end
fi

# ----------------------------------------------------------------------------
# 公開の確定後の失敗: 出力先は今回の ZIP に更新済み（66。履歴の zip_sha256 は今回の ZIP）
# ----------------------------------------------------------------------------
post_case() {
    local name="$1" point="$2" msg="$3"
    selected "${name}" || return 0
    case_begin "${name}"
    prepare_zip
    EXTRA_ENV=("CC_MUSE_PIPELINE_TEST_FAIL_AT=${point}")
    run_pipeline
    EXTRA_ENV=()
    rc_is 66
    out_has $'published\texchange'
    out_has "ZIP の公開は確定済み（出力先 $(ZIPF) は今回の ZIP に更新済み）ですが、後続の処理（fsync・公開後の照合など）に失敗、または異常を検出しました"
    out_has "${msg}"
    [[ "$(sha_of "$(ZIPF)")" == "$(built_sha)" ]] && ok "出力先は今回の ZIP" || ng "出力先が今回の ZIP ではない"
    [[ "$(fp "$(PREVF)")" == "${OLD_ZIP}" ]] && ok "以前の ZIP はバックアップに保持" || ng "以前の ZIP がバックアップにない"
    history_end_is failure 66 "$(built_sha)"
    summary_has "ZIP: 公開は確定済みです（出力先は今回の ZIP に更新済み。"
    no_tmp_left
    case_end
}
post_case after_commit_fail zip_after_commit "テスト用の失敗点（zip_after_commit）"
post_case post_verify_fail zip_post_verify "公開後の ZIP が検証したものと一致しません"

# ----------------------------------------------------------------------------
# 中断（SIGTERM・SIGKILL）
# ----------------------------------------------------------------------------
# 公開の処理中に SIGTERM: 公開の処理は短時間で終える（SIGTERM を無視）。終了後に 143 で中断し、確定済みであることを記録する
if selected sigterm_during_publish; then
    case_begin sigterm_during_publish
    prepare_zip
    EXTRA_ENV=(CC_MUSE_PIPELINE_TEST_PAUSE_AT=zip_before_commit)
    run_pipeline_bg
    EXTRA_ENV=()
    if wait_file "${R}/pause.zip_before_commit"; then
        kill -TERM "$(cat "${R}/pl.pid")"
        sleep 1
        rm -f "${R}/pause.zip_before_commit"
        wait_bg
        rc_is 143
        grep -q $'^published\texchange' "$(last_log_dir)/zip_publish.log" && ok "公開の処理は SIGTERM を無視して完了した" || ng "公開の確定の記録がない"
        [[ "$(sha_of "$(ZIPF)")" == "$(built_sha)" ]] && ok "公開は完了している（出力先は今回の ZIP）" || ng "出力先が今回の ZIP ではない"
        [[ "$(fp "$(PREVF)")" == "${OLD_ZIP}" ]] && ok "以前の ZIP はバックアップに保持" || ng "以前の ZIP がバックアップにない"
        summary_has "ZIP: 公開は確定済みです（出力先は今回の ZIP に更新済み）"
        history_end_is interrupted 143 "$(built_sha)"
        no_tmp_left
    else
        ng "停止点に到達しない"; wait_bg
    fi
    case_end
fi

# 強制終了（パイプラインと公開の処理のプロセスグループを SIGKILL）
#   crash_case <名前> <停止点>
crash_case() {
    local name="$1" point="$2" built
    selected "${name}" || return 0
    case_begin "${name}"
    prepare_zip
    EXTRA_ENV=("CC_MUSE_PIPELINE_TEST_PAUSE_AT=${point}")
    run_pipeline_bg
    EXTRA_ENV=()
    if wait_file "${R}/pause.${point}"; then
        kill -KILL -- "-$(cat "${R}/pl.pid")"
        wait_bg
        rm -f "${R}/pause.${point}"
        built="$(built_sha)"
        zip_ok "$(ZIPF)" && ok "ZIP は完全なもの（CRC・index.html）" || ng "ZIP が壊れている"
        case "${point}" in
            zip_before_commit)
                zip_unchanged
                [[ "$(fp "$(PREVF)")" == "${OLD_ZIP}" ]] && ok "バックアップは既存の ZIP（確定前）" || ng "バックアップが既存の ZIP ではない"
                [[ -n "$(tmp_left)" ]] && ok "一時 ZIP が残る（強制終了のため。次回は報告のみ）: $(tmp_left)" || ng "一時 ZIP が残っていない" ;;
            zip_after_commit)
                [[ "$(sha_of "$(ZIPF)")" == "${built}" ]] && ok "確定後: 出力先は今回の ZIP" || ng "出力先が今回の ZIP ではない"
                [[ "$(fp "$(PREVF)")" == "${OLD_ZIP}" ]] && ok "以前の ZIP はバックアップに保持" || ng "以前の ZIP がバックアップにない" ;;
        esac
        # 次回の実行: 未完了を検知して記録し、正常に公開する。残った一時ファイルは削除しない
        left="$(tmp_left)"
        run_pipeline
        rc_is 0
        out_has "前回実行の異常終了の可能性"
        zip_ok "$(ZIPF)" && [[ "$(sha_of "$(ZIPF)")" == "$(built_sha)" ]] && ok "次回の実行で新しい ZIP を公開" || ng "次回の公開が想定外"
        if [[ -n "${left}" ]]; then
            out_has "以前の実行で残った ZIP の一時ファイルがあります"
            [[ "$(tmp_left)" == "${left}" ]] && ok "残った一時ファイルは削除していない" || ng "残った一時ファイルが変わった: $(tmp_left)"
        fi
    else
        ng "停止点 ${point} に到達しない"; wait_bg
    fi
    case_end
}
crash_case crash_before_commit zip_before_commit
crash_case crash_after_commit zip_after_commit

echo
echo "結果: ${PASSED} 件成功、${FAILED} 件失敗"
if (( FAILED > 0 )); then
    printf '  失敗: %s\n' "${FAILED_NAMES[@]}"
    exit 1
fi
exit 0
