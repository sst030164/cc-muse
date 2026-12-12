#!/usr/bin/env bash
# ok・ng は常に 0 を返すため A && ok || ng の形を使う
# shellcheck disable=SC2015,SC2016,SC2317
# run_pipeline.sh の Blender 成果物の保護（STEP 10-3c）のテスト（Claude Code の作業コンテナ専用。Muse では実行しない）。
#
# テスト用のルート（CC_MUSE_PIPELINE_TEST_ROOT）の下に擬似の /home/hatch を作り、Unity（unity-run）と Blender をスタブに置き換えて
# run_pipeline.sh を実際に実行する。Muse の実際の成果物は使わない（既存の成果物はテストが作った擬似のもの）。
# シグナルは、このテストが起動したパイプラインと、このテストが起動したスタブ（環境変数 STUB_ROOT で識別）にだけ送る。
#
# 使い方: bash scripts/tests/test_run_pipeline_blender_publish.sh [ケース名,ケース名,...]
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

WORK="$(realpath -e -- "$(mktemp -d "${TMPDIR:-/tmp}/ccbp.XXXXXX")")"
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
#   Blender: R/blender-mode で動作を決める（既定は ok）。出力先は run_blender_sample.sh が渡す --output-dir
#     ok           : 3 ファイルを生成する（内容は実行ごとに異なる）
#     fail         : 何も生成せず終了コード 1
#     missing_png  : sample_house.png を生成しない
#     empty_fbx    : sample_house.fbx を 0 バイトにする
#     old_png      : sample_house.png の更新時刻を 1 時間前にする
#     symlink_fbx  : sample_house.fbx を R/outside.fbx へのシンボリックリンクにする
#     hardlink_fbx : sample_house.fbx を R/outside.fbx へのハードリンクにする
#     dir_png      : sample_house.png をディレクトリにする
#     extra        : 3 ファイルに加えて extra.txt を生成する
#     hang         : sample_house.fbx の途中まで書いてから停止する（SIGTERM で終了。PID は R/pid-blender、停止の開始は R/hanging-blender）
#   Unity: SampleHouseBuilder.Run に渡された -sampleHouseFbx のパスと SHA256 を R/unity-fbx に記録する
# ----------------------------------------------------------------------------
STUB="${WORK}/stub"
mkdir -p "${STUB}"
cat >"${STUB}/blender" <<'BLENDER'
#!/bin/bash
R="${STUB_ROOT:?}"
echo blender >>"${R}/blender-calls"
od=""; prev=""
for a in "$@"; do [[ "${prev}" == --output-dir ]] && od="${a}"; prev="${a}"; done
mode="$(cat "${R}/blender-mode" 2>/dev/null || echo ok)"
tag="gen-$(date +%s%N)-$$"
write_all() { local f; for f in sample_house.blend sample_house.fbx sample_house.png; do printf '%s %s\n' "${f}" "${tag}" >"${od}/${f}"; done; }
case "${mode}" in
    ok) write_all ;;
    fail) exit 1 ;;
    missing_png) write_all; rm -f "${od}/sample_house.png" ;;
    empty_fbx) write_all; : >"${od}/sample_house.fbx" ;;
    old_png) write_all; touch -d '-1 hour' "${od}/sample_house.png" ;;
    symlink_fbx) write_all; rm -f "${od}/sample_house.fbx"; ln -s "${R}/outside.fbx" "${od}/sample_house.fbx" ;;
    hardlink_fbx) write_all; rm -f "${od}/sample_house.fbx"; touch "${R}/outside.fbx"; ln "${R}/outside.fbx" "${od}/sample_house.fbx" ;;
    dir_png) write_all; rm -f "${od}/sample_house.png"; mkdir "${od}/sample_house.png" ;;
    extra) write_all; echo extra >"${od}/extra.txt" ;;
    hang)
        printf 'partial %s\n' "${tag}" >"${od}/sample_house.fbx"
        echo $$ >"${R}/pid-blender"
        trap 'exit 143' TERM
        : >"${R}/hanging-blender"
        while :; do sleep 0.2; done ;;
esac
exit 0
BLENDER
cat >"${STUB}/unity-run" <<'UNITY'
#!/bin/bash
R="${STUB_ROOT:?}"
log=""; method=""; out=""; fbx=""; prev=""
for a in "$@"; do
    case "${prev}" in
        -logFile) log="${a}" ;;
        -executeMethod) method="${a}" ;;
        -webglOutput) out="${a}" ;;
        -sampleHouseFbx) fbx="${a}" ;;
    esac
    prev="${a}"
done
name="${method:-startup_check}"
echo "${name}" >>"${R}/unity-calls"
echo "Fake Unity ${name}" >"${log}"
case "${name}" in
    startup_check) exit 0 ;;
    SampleHouseBuilder.Run)
        printf '%s\t%s\n' "${fbx}" "$(sha256sum <"${fbx}" | awk '{print $1}')" >"${R}/unity-fbx"
        exit 0 ;;
    WebGLBuilder.Run)
        n="$(basename "${out}")"
        mkdir -p "${out}/Build"
        echo "<script src=\"Build/${n}.loader.js\"></script>" >"${out}/index.html"
        for f in loader.js framework.js data wasm; do echo "x" >"${out}/Build/${n}.${f}"; done
        exit 0 ;;
esac
exit 1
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
    STATE="${SD}/pipeline-current.state"
    LOGP="${H}/workspace/logs/cc-muse/pipeline"
    BP="${H}/workspace/output/cc-muse/blender"
    OUTD="${BP}/sample-house"
    GENS="${BP}/.sample-house.generations"
    printf 'outside file (must not change)\n' >"${R}/outside.fbx"
}
# 停止されたスタブのプロセスが回収されるまで待つ（次のケースの事前確認が、ゾンビを実行中の Blender として検出しないように）
wait_reaped() {
    local n=0
    while ps -eo stat=,comm= 2>/dev/null | awk '$1 ~ /^Z/ && ($2 == "blender" || $2 == "unity-run")' | grep -q . && (( n < 300 )); do
        sleep 0.1; n=$((n + 1))
    done
}
# このケースのスタブ（環境変数 STUB_ROOT が R と一致する、終了していないプロセス）の PID（列挙だけで、シグナルは送らない）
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
check_no_leftovers() {
    local n=0 left
    left="$(stub_pids)"
    while [[ -n "${left}" ]] && (( n < 30 )); do sleep 0.1; n=$((n + 1)); left="$(stub_pids)"; done
    [[ -z "${left}" ]] && ok "このケースのスタブは残っていない" || ng "このケースのスタブが残っている: $(tr '\n' ' ' <<<"${left}")"
}
case_end() {
    wait_reaped
    check_no_leftovers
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
        BLENDER_OUTPUT_DIR="${OUTD}"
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
# SIGINT・SIGTERM を受け取れるように既定の動作に戻して、独立したセッションで起動する（PID は R/pl.pid。プロセスグループのリーダー）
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
rc_is() {
    if [[ "${RC}" == "$1" ]]; then ok "終了コード $1"; return 0; fi
    ng "終了コード ${RC}（期待 $1）"
    grep -E 'ERROR' <<<"${OUT}" | head -n 4 | sed 's/^/      /'
}
hist_field() { awk -F'\t' -v id="$1" -v ev="$2" -v c="$3" 'NR > 1 && $3 == id && $2 == ev { print $c }' "${HIST}"; }
last_run_id() { awk -F'\t' 'NR > 1 && $2 == "start" { id = $3 } END { print id }' "${HIST}" 2>/dev/null; }
locks_free() {
    flock -n "${SD}/.restore.lock" true 2>/dev/null && flock -n "${LOGP}/.run_pipeline.lock" true 2>/dev/null \
        && ok "両方のロックを解放" || ng "ロックが残っている"
}
proc_gone() { local st; st="$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')"; [[ -z "${st}" || "${st}" == Z* ]]; }

# ディレクトリの指紋（名前・種類・権限・サイズ・SHA256。ディレクトリ自身の権限を含む）
fp_dir() {
    local d="$1" e
    [[ -e "${d}" || -L "${d}" ]] || { echo "none"; return 0; }
    stat -c 'self %F %a' -- "${d}"
    for e in "${d}"/* "${d}"/.[!.]*; do
        [[ -e "${e}" || -L "${e}" ]] || continue
        printf '%s %s ' "${e##*/}" "$(stat -c '%F %a %s' -- "${e}")"
        if [[ -f "${e}" && ! -L "${e}" ]]; then sha256sum <"${e}" | awk '{print $1}'; else echo -; fi
    done
}
# 既存の正常な成果物（目印のない、以前からの通常のディレクトリ）を用意する。権限 0750、ほかのファイルも置く
seed_legacy() {
    local f
    mkdir -p "${OUTD}"
    for f in sample_house.blend sample_house.fbx sample_house.png; do printf 'legacy %s\n' "${f}" >"${OUTD}/${f}"; done
    printf 'user note\n' >"${OUTD}/notes.txt"
    chmod 0750 "${OUTD}"
    touch -d '-2 days' "${OUTD}"/*
    LEGACY_FP="$(fp_dir "${OUTD}")"
}
unchanged() {
    [[ "$(fp_dir "${OUTD}")" == "${LEGACY_FP}" ]] && ok "既存の成果物は変更されていない" || ng "既存の成果物が変更された"
}
no_staging() {
    local left
    left="$(compgen -G "${BP}/.sample-house.staging.*" || true)"
    [[ -z "${left}" ]] && ok "一時領域は残っていない" || ng "一時領域が残っている: ${left}"
}
staging_dirs() { compgen -G "${BP}/.sample-house.staging.*" || true; }
marker_val() { awk -F'\t' -v k="$2" '$1 == k { print $2 }' "$1/.cc-muse-blender-generation" 2>/dev/null; }
# 出力先が指定した実行 ID の正しい世代であること（目印の実行 ID・各ファイルの SHA256 が目印と一致・3 ファイルと目印だけ）
published_by() {
    local id="$1" f ok_all=1
    [[ -d "${OUTD}" && ! -L "${OUTD}" ]] || { ng "出力先が通常のディレクトリではない"; return; }
    [[ "$(marker_val "${OUTD}" run_id)" == "${id}" ]] || ok_all=0
    for f in sample_house.blend sample_house.fbx sample_house.png; do
        [[ -f "${OUTD}/${f}" && ! -L "${OUTD}/${f}" ]] || ok_all=0
        [[ "$(sha256sum <"${OUTD}/${f}" | awk '{print $1}')" == "$(marker_val "${OUTD}" "sha256.${f}")" ]] || ok_all=0
    done
    [[ "$(dir_entries "${OUTD}")" == ".cc-muse-blender-generation sample_house.blend sample_house.fbx sample_house.png " ]] || ok_all=0
    (( ok_all == 1 )) && ok "出力先は実行 ${id} の世代（3 ファイル・SHA256 が目印と一致）" || ng "出力先が実行 ${id} の正しい世代ではない: $(dir_entries "${OUTD}")"
}
# ディレクトリの直下の名前（隠しファイルを含む）を、名前順に空白区切りで出力する
dir_entries() { find "$1" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | LC_ALL=C sort | tr '\n' ' '; }
# Unity が受け取った FBX が、公開した出力先の FBX（目印の SHA256）であること
unity_got_published_fbx() {
    local p s
    IFS=$'\t' read -r p s <"${R}/unity-fbx" 2>/dev/null || { ng "Unity がシーン生成で FBX を受け取っていない"; return; }
    [[ "${p}" == "${OUTD}/sample_house.fbx" ]] && ok "Unity に渡した FBX のパスは従来どおり: ${p}" || ng "Unity に渡した FBX のパス: ${p}"
    [[ "${s}" == "$(marker_val "${OUTD}" sha256.sample_house.fbx)" ]] && ok "Unity が受け取った FBX は今回検証・公開したもの" || ng "Unity が受け取った FBX の SHA256 が一致しない"
}
unity_scene_not_called() { ! grep -q '^SampleHouseBuilder.Run$' "${R}/unity-calls" 2>/dev/null && ok "Unity のシーン生成は実行していない" || ng "Unity のシーン生成が実行された"; }
history_end() {  # history_end <result> <exit_code>
    local id; id="$(last_run_id)"
    [[ "$(hist_field "${id}" end 7)" == "$1" && "$(hist_field "${id}" end 8)" == "$2" ]] && ok "履歴: end $1・$2" || ng "履歴: $(hist_field "${id}" end 7)/$(hist_field "${id}" end 8)（期待 $1/$2）"
    [[ ! -e "${STATE}" ]] && ok "pipeline-current.state を片付けた" || ng "状態ファイルが残っている"
}
# このテストが起動したスタブのプロセスグループ（run_blender_sample.sh・Blender のスタブ・tee など）を停止する（パイプラインを SIGKILL した後の後片付け）。
# PID ファイルの PID とグループのリーダーの両方が、環境変数 STUB_ROOT=R を持つ場合だけ送る。停止後、スタブが残っていないこと・ゾンビの回収まで待つ
kill_own_stub_group() {
    local p pg n=0
    p="$(cat "$1" 2>/dev/null)"
    [[ -n "${p}" ]] || return 0
    pg="$(ps -o pgid= -p "${p}" 2>/dev/null | tr -d ' ')"
    if [[ "${pg}" =~ ^[0-9]+$ ]] && (( pg > 1 )) \
        && grep -qzx "STUB_ROOT=${R}" "/proc/${p}/environ" 2>/dev/null && grep -qzx "STUB_ROOT=${R}" "/proc/${pg}/environ" 2>/dev/null; then
        kill -KILL -- "-${pg}" 2>/dev/null
    fi
    while [[ -n "$(stub_pids)" ]] && (( n < 100 )); do sleep 0.1; n=$((n + 1)); done
    wait_reaped
    true
}

# ----------------------------------------------------------------------------
# 正常系
# ----------------------------------------------------------------------------
# 初回（出力先がない）: 3 ファイルを生成して公開する。Unity は公開した FBX を従来のパスで受け取る
if selected first_publish; then
    case_begin first_publish
    run_pipeline
    rc_is 0
    id="$(last_run_id)"
    published_by "${id}"
    out_has "Blender の成果物を公開しました（方式: new）"
    unity_got_published_fbx
    no_staging
    history_end success 0
    locks_free
    case_end
fi

# 既存の通常のディレクトリ（目印なし）からの移行: 原子的に入れ替え、既存の成果物はそのまま以前の世代として保持する。
# 出力先のパス・権限は変わらない
if selected replace_legacy; then
    case_begin replace_legacy
    seed_legacy
    run_pipeline
    rc_is 0
    id="$(last_run_id)"
    published_by "${id}"
    out_has "Blender の成果物を公開しました（方式: exchange）"
    [[ "$(stat -c %a "${OUTD}")" == 750 ]] && ok "出力先の権限 0750 を引き継いだ" || ng "出力先の権限: $(stat -c %a "${OUTD}")"
    prev="$(compgen -G "${GENS}/legacy-*" | head -n 1)"
    [[ -n "${prev}" && "$(fp_dir "${prev}")" == "${LEGACY_FP}" ]] && ok "既存の成果物（ほかのファイルを含む）を以前の世代としてそのまま保持: ${prev##*/}" || ng "既存の成果物が保持されていない: ${prev:-なし}"
    unity_got_published_fbx
    no_staging
    history_end success 0
    # 2 回目: 1 回目の世代が実行 ID の名前で保持される
    run_pipeline
    rc_is 0
    [[ -d "${GENS}/${id}" ]] && [[ "$(marker_val "${GENS}/${id}" run_id)" == "${id}" ]] && ok "1 回目の世代を実行 ID の名前で保持" || ng "1 回目の世代が保持されていない"
    [[ -n "$(compgen -G "${GENS}/legacy-*")" ]] && ok "既存の成果物は引き続き保持" || ng "既存の成果物が消えた"
    published_by "$(last_run_id)"
    case_end
fi

# 以前の世代の整理: 削除の条件をすべて満たす世代（3 ファイルと目印がちょうど揃い、所有者が実行ユーザー、ハードリンクでなく、
# SHA256 が目印の記載と一致）を新しいものから 3 つ残す。目印のないもの・改変・不完全な世代は、古くても削除しない
if selected prune_generations; then
    case_begin prune_generations
    mk_gen() {  # mk_gen <ディレクトリ> <実行 ID>: 削除の条件をすべて満たす世代（目印に SHA256 を記載）
        local f; mkdir -p "$1"
        for f in sample_house.blend sample_house.fbx sample_house.png; do echo "$2 ${f}" >"$1/${f}"; done
        { printf 'format_version\t1\nrun_id\t%s\n' "$2"
          for f in sample_house.blend sample_house.fbx sample_house.png; do printf 'sha256.%s\t%s\n' "${f}" "$(sha256sum <"$1/${f}" | awk '{print $1}')"; done
        } >"$1/.cc-muse-blender-generation"
    }
    mk_gen "${OUTD}" 20990101_000000_5
    for g in 20200101_000000_1 20200102_000000_2 20200103_000000_3 20200104_000000_4 20200105_000000_9; do mk_gen "${GENS}/${g}" "${g}"; done
    echo user >"${GENS}/20200105_000000_9/extra.txt"                                   # 想定外のファイル
    mkdir -p "${GENS}/legacy-20200101_000000"; echo legacy >"${GENS}/legacy-20200101_000000/sample_house.fbx"   # 目印なし
    # 改変・不完全な世代（いずれも有効な世代より古い。削除の対象と判定されれば整理されてしまう）
    bad=(20190101_000000_11 20190102_000000_12 20190103_000000_13 20190104_000000_14 20190106_000000_16)
    for g in "${bad[@]}"; do mk_gen "${GENS}/${g}" "${g}"; done
    rm -f "${GENS}/20190101_000000_11/sample_house.png"                                  # 3 ファイルが揃っていない
    echo modified >>"${GENS}/20190102_000000_12/sample_house.fbx"                         # SHA256 が目印と一致しない
    rm -f "${GENS}/20190103_000000_13/sample_house.fbx"; echo hl >"${R}/hl.fbx"            # ハードリンク
    ln "${R}/hl.fbx" "${GENS}/20190103_000000_13/sample_house.fbx"
    sed -i '/^sha256\./d' "${GENS}/20190104_000000_14/.cc-muse-blender-generation"       # 目印に SHA256 がない
    sed -i '/^format_version/d' "${GENS}/20190106_000000_16/.cc-muse-blender-generation"  # 目印の形式が不明
    if (( EUID == 0 )); then                                                               # 所有者が実行ユーザーではない
        bad+=(20190105_000000_15); mk_gen "${GENS}/20190105_000000_15" 20190105_000000_15
        chown 12345 "${GENS}/20190105_000000_15/sample_house.blend"
    fi
    keep_fp=""
    for g in 20200105_000000_9 legacy-20200101_000000 20200104_000000_4 "${bad[@]}"; do keep_fp+="$(fp_dir "${GENS}/${g}")"; done
    run_pipeline
    rc_is 0
    for g in 20990101_000000_5 20200104_000000_4 20200103_000000_3 20200105_000000_9 legacy-20200101_000000 "${bad[@]}"; do
        [[ -d "${GENS}/${g}" ]] && ok "保持: ${g}" || ng "削除された: ${g}"
    done
    for g in 20200102_000000_2 20200101_000000_1; do
        [[ ! -e "${GENS}/${g}" ]] && ok "整理: ${g}" || ng "整理されていない: ${g}"
    done
    now_fp=""
    for g in 20200105_000000_9 legacy-20200101_000000 20200104_000000_4 "${bad[@]}"; do now_fp+="$(fp_dir "${GENS}/${g}")"; done
    [[ "${now_fp}" == "${keep_fp}" ]] && ok "保持した世代（改変・不完全なものを含む）の内容は変更されていない" || ng "保持した世代の内容が変わった"
    [[ "$(cat "${R}/hl.fbx")" == hl ]] && ok "ハードリンクの相手のファイルは変更されていない" || ng "ハードリンクの相手が変わった"
    [[ "$(cat "${LOGP}"/*/blender_publish.log | grep -c '^pruned')" == 2 ]] && ok "整理したのは 2 世代だけ" || ng "整理した世代の数が想定と異なる"
    out_has "古い世代を整理しました（保持数 3）"
    case_end
fi

# ----------------------------------------------------------------------------
# 失敗・タイムアウト・中断: 既存の成果物を保持する
# ----------------------------------------------------------------------------
# 共通の確認（既存の成果物は変更なし、一時領域は削除、以前の世代の置き場に移していない、Unity のシーン生成をしていない）
expect_preserved() {
    unchanged
    no_staging
    [[ -z "$(compgen -G "${GENS}/*" || true)" ]] && ok "以前の世代の置き場に何も移していない" || ng "以前の世代の置き場に移された"
    unity_scene_not_called
    out_has "既存の成果物は変更していません"
}
#   fail_case <名前> <Blender の動作> <期待する終了コード> <出力の文言> [追加の環境変数]
fail_case() {
    local name="$1" mode="$2" code="$3" msg="$4" extra="${5:-}"
    selected "${name}" || return 0
    case_begin "${name}"
    seed_legacy
    echo "${mode}" >"${R}/blender-mode"
    EXTRA_ENV=(); [[ -n "${extra}" ]] && EXTRA_ENV=("${extra}")
    run_pipeline
    EXTRA_ENV=()
    rc_is "${code}"
    out_has "${msg}"
    expect_preserved
    history_end failure "${code}"
    locks_free
    [[ "$(cat "${R}/outside.fbx")" == "outside file (must not change)" ]] && ok "リンク先のファイルは変更されていない" || ng "リンク先のファイルが変わった"
    case_end
}
fail_case blender_fail fail 63 "Blender の処理が失敗しました"
fail_case missing_file missing_png 63 "Blender の処理が失敗しました"
fail_case empty_file empty_fbx 63 "Blender の処理が失敗しました"
fail_case old_file old_png 63 "Blender の処理が失敗しました"
fail_case non_regular_file dir_png 63 "Blender の処理が失敗しました"
fail_case symlink_file symlink_fbx 64 "sample_house.fbx がシンボリックリンクです（成果物として受け付けません）"
fail_case hardlink_file hardlink_fbx 64 "sample_house.fbx がハードリンクされています"
fail_case extra_entry extra 63 "Blender の一時領域に想定外のものがあります: extra.txt"
fail_case staging_create_fault ok 63 "Blender の一時領域を作成できません" CC_MUSE_PIPELINE_TEST_FAIL_AT=blender_staging_create
fail_case verify_fault ok 63 "テスト用の失敗点（sample_house.png の検証）" "CC_MUSE_PIPELINE_TEST_FAIL_AT=blender_verify:sample_house.png"
fail_case publish_verify_fault ok 63 "Blender の成果物を公開できませんでした（テスト用の失敗点（blender_publish_verify））" CC_MUSE_PIPELINE_TEST_FAIL_AT=blender_publish_verify
fail_case publish_before_fault ok 63 "Blender の成果物を公開できませんでした（テスト用の失敗点（blender_publish_before））" CC_MUSE_PIPELINE_TEST_FAIL_AT=blender_publish_before
fail_case no_exchange_refused ok 63 "renameat2(RENAME_EXCHANGE) が使えないため公開しません（既存の成果物は維持します" CC_MUSE_PIPELINE_TEST_FAIL_AT=blender_no_exchange
fail_case blender_timeout hang 67 "タイムアウト: 3. Blender（FBX 生成） が上限 2 秒を超えました" CC_MUSE_TIMEOUT_BLENDER_SEC=2

# 一時領域の作成の失敗では Blender を起動しない
if selected staging_create_fault; then
    [[ ! -e "${WORK}/case-staging_create_fault/blender-calls" ]] && echo "  ok: （staging_create_fault）Blender は起動していない" \
        || { echo "  NG: （staging_create_fault）Blender が起動された"; FAILED=$((FAILED + 1)); FAILED_NAMES+=("staging_create_fault_no_blender"); }
fi

# SIGTERM（Blender の実行中）: 143、既存の成果物を保持し、一時領域を削除する
if selected sigterm_during_blender; then
    case_begin sigterm_during_blender
    seed_legacy
    echo hang >"${R}/blender-mode"
    run_pipeline_bg
    if wait_file "${R}/hanging-blender"; then
        kill -TERM "$(cat "${R}/pl.pid")"
        wait_bg
        rc_is 143
        unchanged
        no_staging
        unity_scene_not_called
        id="$(last_run_id)"
        [[ "$(hist_field "${id}" end 7)" == interrupted ]] && ok "履歴: interrupted" || ng "履歴: $(hist_field "${id}" end 7)"
        locks_free
    else
        ng "Blender に到達しない"; wait_bg
    fi
    case_end
fi

# SIGTERM（Blender の起動直後。リーダーの識別情報だけを記録し、プロセスグループを確定する前）:
# 停止時にグループを確定し、グループごと停止する（リーダーだけを停止して Blender が残ることがない）
if selected sigterm_before_pgid_confirmed; then
    case_begin sigterm_before_pgid_confirmed
    seed_legacy
    echo hang >"${R}/blender-mode"
    EXTRA_ENV=("CC_MUSE_PIPELINE_TEST_FAIL_AT=pgid_pending_once:3" "CC_MUSE_PIPELINE_TEST_PAUSE_AT=pgid_pending:3")
    run_pipeline_bg
    EXTRA_ENV=()
    if wait_file "${R}/pause.pgid_pending:3" && wait_file "${R}/hanging-blender"; then
        kill -TERM "$(cat "${R}/pl.pid")"
        wait_bg
        rc_is 143
        out_has "のプロセスを停止します"
        out_lacks "直接停止します"
        out_lacks "停止の診断:"
        bpid="$(cat "${R}/pid-blender" 2>/dev/null)"
        [[ -n "${bpid}" ]] && proc_gone "${bpid}" && ok "Blender（スタブ）は停止した" || ng "Blender（スタブ）が残っている"
        unchanged
        no_staging
        locks_free
    else
        ng "グループの確定前の停止点に到達しない"; wait_bg
    fi
    case_end
fi

# SIGKILL（Blender の実行中。終了処理が動かない）: 既存の成果物を保持する。一時領域は残る（次回は警告するだけで削除しない）。
# 次回の実行は正常に公開し、残った一時領域と既存の成果物を削除しない
if selected sigkill_during_blender; then
    case_begin sigkill_during_blender
    seed_legacy
    echo hang >"${R}/blender-mode"
    run_pipeline_bg
    if wait_file "${R}/hanging-blender"; then
        kill -KILL "$(cat "${R}/pl.pid")"
        wait_bg
        kill_own_stub_group "${R}/pid-blender"   # パイプラインが停止できなかった（SIGKILL で終了処理が動かない）、このテストのスタブ
        unchanged
        left="$(staging_dirs)"
        [[ -n "${left}" ]] && ok "一時領域は残っている（終了処理が動かないため）" || ng "一時領域がない"
        left_fp="$(fp_dir "${left}")"
        wait_reaped
        rm -f "${R}/blender-mode"
        run_pipeline
        rc_is 0
        out_has "以前の実行で残った Blender の一時領域があります（自動では削除しません"
        [[ -d "${left}" && "$(fp_dir "${left}")" == "${left_fp}" ]] && ok "残った一時領域は削除・変更していない" || ng "残った一時領域が変わった"
        published_by "$(last_run_id)"
        prev="$(compgen -G "${GENS}/legacy-*" | head -n 1)"
        [[ -n "${prev}" && "$(fp_dir "${prev}")" == "${LEGACY_FP}" ]] && ok "既存の成果物を以前の世代として保持" || ng "既存の成果物が保持されていない"
        out_has "前回の実行"
    else
        ng "Blender に到達しない"; wait_bg
    fi
    case_end
fi

# 公開の途中での強制終了（SIGKILL。公開処理を含むプロセスグループごと）
#   crash_case <名前> <停止点> <追加の環境変数>
crash_case() {
    local name="$1" point="$2" extra="${3:-}" crashed_id left
    selected "${name}" || return 0
    case_begin "${name}"
    seed_legacy
    EXTRA_ENV=("CC_MUSE_PIPELINE_TEST_PAUSE_AT=${point}"); [[ -n "${extra}" ]] && EXTRA_ENV+=("${extra}")
    run_pipeline_bg
    EXTRA_ENV=()
    if wait_file "${R}/pause.${point}"; then
        kill -KILL -- "-$(cat "${R}/pl.pid")"
        wait_bg
        rm -f "${R}/pause.${point}"
        crashed_id="$(last_run_id)"
        left="$(staging_dirs)"
        case "${point}" in
            blender_before_rename)
                unchanged
                [[ -n "${left}" && "$(marker_val "${left}" run_id)" == "${crashed_id}" ]] && ok "入れ替え前: 出力先は変更なし、新しい世代は一時領域に残る" || ng "一時領域: ${left:-なし}" ;;
            blender_after_exchange)
                published_by "${crashed_id}"
                [[ -n "${left}" && "$(fp_dir "${left}")" == "${LEGACY_FP}" ]] && ok "入れ替え後: 既存の成果物は一時領域のパスにそのまま残る（失われない）" || ng "既存の成果物が見つからない: ${left:-なし}" ;;
        esac
        left_fp="$(fp_dir "${left}")"
        # 次回の実行: 正常に公開する。残った一時領域は削除しない
        run_pipeline
        rc_is 0
        published_by "$(last_run_id)"
        out_has "以前の実行で残った Blender の一時領域があります（自動では削除しません"
        [[ -d "${left}" && "$(fp_dir "${left}")" == "${left_fp}" ]] && ok "残った一時領域は削除・変更していない" || ng "残った一時領域が変わった"
        unity_got_published_fbx
    else
        ng "停止点 ${point} に到達しない"; wait_bg
    fi
    case_end
}
crash_case crash_before_rename blender_before_rename
crash_case crash_after_exchange blender_after_exchange
# 初回（出力先がない）で renameat2(RENAME_NOREPLACE) が使えない → 公開しない（存在の確認と rename の 2 段階には頼らない）
if selected no_noreplace_refused; then
    case_begin no_noreplace_refused
    EXTRA_ENV=(CC_MUSE_PIPELINE_TEST_FAIL_AT=blender_no_new)
    run_pipeline
    EXTRA_ENV=()
    rc_is 63
    out_has "renameat2(RENAME_NOREPLACE) が使えないため公開しません"
    out_has "既存の成果物は変更していません"
    [[ ! -e "${OUTD}" ]] && ok "出力先は作成していない" || ng "出力先が作成された"
    no_staging
    unity_scene_not_called
    history_end failure 63
    case_end
fi

# ----------------------------------------------------------------------------
# 公開の確定（renameat2 の成功）の後の失敗: 「既存の成果物は変更していない」と報告せず、公開済みとして報告する。
# 一時領域のパス（入れ替え後は以前の成果物が入っている）を削除しない
# ----------------------------------------------------------------------------
#   post_commit_case <名前> <失敗点> <既存の成果物を用意するか（1/0）>
post_commit_case() {
    local name="$1" point="$2" seed="$3" id left prev
    selected "${name}" || return 0
    case_begin "${name}"
    (( seed == 1 )) && seed_legacy
    EXTRA_ENV=("CC_MUSE_PIPELINE_TEST_FAIL_AT=${point}")
    run_pipeline
    EXTRA_ENV=()
    rc_is 63
    out_has "Blender の成果物の公開は確定済み（出力先 ${OUTD} は今回の世代に更新済み）ですが、後続の処理に失敗しました"
    out_lacks "既存の成果物は変更していません"
    out_lacks "Blender の一時領域を削除しました"
    id="$(last_run_id)"
    published_by "${id}"
    unity_scene_not_called
    history_end failure 63
    if (( seed == 1 )); then
        left="$(staging_dirs)"
        prev="$(compgen -G "${GENS}/legacy-*" | head -n 1 || true)"
        if [[ "${point}" == blender_after_commit ]]; then
            # 以前の成果物を移す前に失敗: 一時領域のパスにそのまま残り、削除されない
            [[ -n "${left}" && "$(fp_dir "${left}")" == "${LEGACY_FP}" ]] && ok "既存の成果物は一時領域のパスにそのまま残る（削除しない）" || ng "既存の成果物が見つからない: ${left:-なし}"
        else
            # 以前の成果物を移した後に失敗: 以前の世代の置き場に残る
            [[ -n "${prev}" && "$(fp_dir "${prev}")" == "${LEGACY_FP}" ]] && ok "既存の成果物は以前の世代の置き場に残る" || ng "既存の成果物が見つからない"
            [[ -z "${left}" ]] && ok "一時領域のパスは残っていない（移動済み）" || ng "一時領域のパスが残っている: ${left}"
        fi
    else
        no_staging
    fi
    case_end
}
post_commit_case post_commit_fault_exchange blender_after_commit 1
post_commit_case post_commit_fault_new blender_after_commit 0
post_commit_case post_commit_verify_fault blender_post_verify 1

# 以前の成果物を以前の世代の置き場へ移せない（確定後）: 公開は有効（出力先は検証済み）。警告し、以前の成果物は一時領域のパスに残して削除しない
if selected previous_move_fault; then
    case_begin previous_move_fault
    seed_legacy
    EXTRA_ENV=(CC_MUSE_PIPELINE_TEST_FAIL_AT=blender_previous_move)
    run_pipeline
    EXTRA_ENV=()
    rc_is 0
    out_has "以前の成果物を以前の世代の置き場に移せず、一時領域のパスに残しました（自動では削除しません）"
    published_by "$(last_run_id)"
    left="$(staging_dirs)"
    [[ -n "${left}" && "$(fp_dir "${left}")" == "${LEGACY_FP}" ]] && ok "既存の成果物は一時領域のパスにそのまま残る（削除しない）" || ng "既存の成果物が見つからない: ${left:-なし}"
    unity_got_published_fbx
    history_end success 0
    case_end
fi

# SIGTERM（Blender の起動直後・グループの確定前）で、停止対象の同一性を確認できない → シグナルを送らない（停止を拒否する）
#   stop_refused_case <名前> <同一性の失敗点>
stop_refused_case() {
    local name="$1" point="$2" bpid
    selected "${name}" || return 0
    case_begin "${name}"
    seed_legacy
    echo hang >"${R}/blender-mode"
    EXTRA_ENV=("CC_MUSE_PIPELINE_TEST_FAIL_AT=pgid_pending_once:3,${point}" "CC_MUSE_PIPELINE_TEST_PAUSE_AT=pgid_pending:3")
    run_pipeline_bg
    EXTRA_ENV=()
    if wait_file "${R}/pause.pgid_pending:3" && wait_file "${R}/hanging-blender"; then
        kill -TERM "$(cat "${R}/pl.pid")"
        wait_bg
        rc_is 143
        out_has "シグナルを送りません"
        out_has "停止の診断:"
        out_lacks "のプロセスを停止します"
        out_lacks "直接停止します"
        bpid="$(cat "${R}/pid-blender" 2>/dev/null)"
        [[ -n "${bpid}" ]] && ! proc_gone "${bpid}" && ok "Blender（スタブ）にシグナルを送っていない（動作中のまま）" || ng "Blender（スタブ）が停止された"
        unchanged
        kill_own_stub_group "${R}/pid-blender"   # このテストのスタブを後片付けする（パイプラインは停止を拒否した）
    else
        ng "グループの確定前の停止点に到達しない"; wait_bg
    fi
    case_end
}
stop_refused_case stop_refused_unreadable stop_identity_unreadable
stop_refused_case stop_refused_reused leader_reused_before_stop

# ----------------------------------------------------------------------------
# Unity が参照する FBX・シンボリックリンク
# ----------------------------------------------------------------------------
# 公開後に出力先の FBX が置き換えられた → Unity に渡さず 64
if selected unity_rejects_tampered_fbx; then
    case_begin unity_rejects_tampered_fbx
    EXTRA_ENV=(CC_MUSE_PIPELINE_TEST_PAUSE_AT=after_blender_publish)
    run_pipeline_bg
    EXTRA_ENV=()
    if wait_file "${R}/pause.after_blender_publish"; then
        echo tampered >"${OUTD}/sample_house.fbx"
        rm -f "${R}/pause.after_blender_publish"
        wait_bg
        rc_is 64
        out_has "FBX が今回検証・公開したものと一致しません"
        unity_scene_not_called
    else
        ng "公開の後に到達しない"; wait_bg
    fi
    case_end
fi

# 公開後に出力先の FBX がシンボリックリンクに置き換えられた → 64
if selected unity_rejects_symlink_fbx; then
    case_begin unity_rejects_symlink_fbx
    EXTRA_ENV=(CC_MUSE_PIPELINE_TEST_PAUSE_AT=after_blender_publish)
    run_pipeline_bg
    EXTRA_ENV=()
    if wait_file "${R}/pause.after_blender_publish"; then
        cp "${OUTD}/sample_house.fbx" "${R}/copy.fbx"
        rm -f "${OUTD}/sample_house.fbx"; ln -s "${R}/copy.fbx" "${OUTD}/sample_house.fbx"
        rm -f "${R}/pause.after_blender_publish"
        wait_bg
        rc_is 64
        out_has "FBX が通常のファイルではありません（シンボリックリンクなど）"
        unity_scene_not_called
    else
        ng "公開の後に到達しない"; wait_bg
    fi
    case_end
fi

# 出力先・以前の世代の置き場がシンボリックリンク → 事前確認で 60（ロックの取得・履歴の記録の前。リンク先は変更しない）
#   symlink_dir_case <名前> <リンクにするパス> <出力の文言>
symlink_dir_case() {
    local name="$1" which="$2" msg="$3" target link
    selected "${name}" || return 0
    case_begin "${name}"
    target="${R}/elsewhere"; mkdir -p "${target}" "${BP}"
    echo keep >"${target}/sample_house.fbx"
    if [[ "${which}" == output ]]; then link="${OUTD}"; else link="${GENS}"; seed_legacy; fi
    ln -s "${target}" "${link}"
    before="$(fp_dir "${target}")"
    run_pipeline
    rc_is 60
    out_has "${msg}"
    [[ "$(fp_dir "${target}")" == "${before}" ]] && ok "リンク先は変更されていない" || ng "リンク先が変更された"
    [[ -L "${link}" ]] && ok "シンボリックリンクはそのまま" || ng "シンボリックリンクが変わった"
    [[ ! -e "${R}/blender-calls" ]] && ok "Blender は起動していない" || ng "Blender が起動された"
    [[ ! -e "${HIST}" ]] && ok "履歴は作成していない（ロックの取得前に停止）" || ng "履歴が作成された"
    case_end
}
symlink_dir_case output_symlink output "Blender の出力先がシンボリックリンクです"
symlink_dir_case generations_symlink generations "Blender の以前の世代の置き場が通常のディレクトリではありません"

echo
echo "結果: ${PASSED} 件成功、${FAILED} 件失敗"
if (( FAILED > 0 )); then
    printf '  失敗: %s\n' "${FAILED_NAMES[@]}"
    exit 1
fi
exit 0
