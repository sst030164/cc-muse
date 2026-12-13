#!/usr/bin/env bash
# ok・ng は常に 0 を返すため A && ok || ng の形を使う
# shellcheck disable=SC2015,SC2016,SC2317,SC2012,SC2010
# run_pipeline.sh の処理ごとのタイムアウト（STEP 10-3b、終了コード 67）のテスト（Claude Code の作業コンテナ専用。Muse では実行しない）。
#
# テスト用のルート（CC_MUSE_PIPELINE_TEST_ROOT）の下に擬似の /home/hatch を作り、Unity（unity-run）・Blender・
# ZIP 作成の python3 をスタブに置き換えて run_pipeline.sh を実際に実行する。タイムアウトは環境変数で数秒に短縮する。
# シグナルは、このテストが起動したパイプラインと、このテストが起動したプロセスにだけ送る。
#
# 使い方: bash scripts/tests/test_run_pipeline_timeout.sh [ケース名,ケース名,...]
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

WORK="$(realpath -e -- "$(mktemp -d "${TMPDIR:-/tmp}/ccpt.XXXXXX")")"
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
#   R/hang-<処理>（処理: startup_check / SampleHouseBuilder.Run / WebGLBuilder.Run / blender / zip）があれば、その処理で停止する:
#     term    : 終了しない（SIGTERM で終了する）
#     ignore  : SIGTERM を無視して終了しない（SIGKILL まで進む）
#     license : 終了しない。SIGTERM を受けるとログにライセンスエラーを書いて 198 で終了する
#     sleep:N : N 秒後に正常に処理を続ける
#     escape  : 別のセッションに sleep を残してから（R/escaped.pid）、SIGTERM で終了する
#     leader_exits : 同じグループに子プロセス（R/child.pid）を残し、2.5 秒後にリーダーだけが正常に終了する
#     leader_dies_child_ignores : 同じグループに SIGTERM を無視する子プロセス（R/child.pid）を残し、リーダーは SIGTERM で終了する
#     history_mode    : 履歴の権限を 0644 にしてから停止する（SIGTERM で終了する。end の記録の失敗を再現する）
#     history_partial : 履歴に改行で終わらない行を追記してから停止する（SIGTERM で終了する。end の記録の失敗を再現する）
#   停止した処理の PID を R/pid-<処理> に、停止し始めたことを R/hanging-<処理> に書く
# ----------------------------------------------------------------------------
STUB="${WORK}/stub"
mkdir -p "${STUB}/pybin"
cat >"${STUB}/hang.sh" <<'HANG'
# 停止の動作（source して使う）。$1: 処理名 $2: ログファイル（license 用）
hang_if_requested() {
    local what="$1" log="${2:-/dev/null}" mode
    mode="$(cat "${STUB_ROOT}/hang-${what}" 2>/dev/null || true)"
    [[ -n "${mode}" ]] || return 0
    echo $$ >"${STUB_ROOT}/pid-${what}"
    case "${mode}" in
        sleep:*) sleep "${mode#sleep:}"; return 0 ;;
        term) trap 'exit 143' TERM ;;
        ignore) trap '' TERM ;;
        license) HANG_LOG="${log}"; trap 'echo "No valid Unity Editor license found" >>"${HANG_LOG}"; exit 198' TERM ;;
        escape)
            setsid sleep 300 </dev/null >/dev/null 2>&1 &
            echo $! >"${STUB_ROOT}/escaped.pid"
            trap 'exit 143' TERM ;;
        leader_exits)
            # 同じグループに子プロセスを残してリーダーだけが正常に終了する
            ( trap 'exit 143' TERM; while :; do sleep 0.2; done ) </dev/null >/dev/null 2>&1 &
            echo $! >"${STUB_ROOT}/child.pid"
            sleep 2.5
            return 0 ;;
        leader_dies_child_ignores)
            # リーダーは SIGTERM で終了し、同じグループの子プロセスは SIGTERM を無視する
            ( trap '' TERM; while :; do sleep 0.2; done ) </dev/null >/dev/null 2>&1 &
            echo $! >"${STUB_ROOT}/child.pid"
            trap 'exit 143' TERM ;;
        history_mode)
            # 実行中に履歴の権限を 0644 にしてから、SIGTERM で終了する（end の記録の前の確認 private_file_ok で失敗させる）
            chmod 644 "${STUB_ROOT}/home/hatch/workspace/state/cc-muse/pipeline-history.tsv"
            trap 'exit 143' TERM ;;
        history_partial)
            # 実行中に履歴へ改行で終わらない行を書いてから、SIGTERM で終了する（validate_history で失敗させる）
            printf 'partial' >>"${STUB_ROOT}/home/hatch/workspace/state/cc-muse/pipeline-history.tsv"
            trap 'exit 143' TERM ;;
    esac
    : >"${STUB_ROOT}/hanging-${what}"
    while :; do sleep 0.2; done
}
HANG
cat >"${STUB}/unity-run" <<'UNITY'
#!/bin/bash
R="${STUB_ROOT:?}"
# shellcheck source=/dev/null
source "$(dirname "$0")/hang.sh"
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
hang_if_requested "${name}" "${log}"
case "${name}" in
    startup_check|SampleHouseBuilder.Run) exit 0 ;;
    WebGLBuilder.Run)
        n="$(basename "${out}")"
        mkdir -p "${out}/Build"
        echo "<script src=\"Build/${n}.loader.js\"></script>" >"${out}/index.html"
        for f in loader.js framework.js data wasm; do echo "x" >"${out}/Build/${n}.${f}"; done
        exit 0 ;;
esac
exit 1
UNITY
cat >"${STUB}/blender" <<'BLENDER'
#!/bin/bash
# shellcheck source=/dev/null
source "$(dirname "$0")/hang.sh"
echo blender >>"${STUB_ROOT}/blender-calls"
hang_if_requested blender
od=""; prev=""
for a in "$@"; do [[ "${prev}" == --output-dir ]] && od="${a}"; prev="${a}"; done
for f in sample_house.blend sample_house.fbx sample_house.png; do echo "x" >"${od}/${f}"; done
exit 0
BLENDER
# ZIP 作成（python3 -I -c <zipfile を使うコード>）だけを止める。それ以外は本物の python3 を実行する
REAL_PY="$(command -v python3)"
{
    echo '#!/bin/bash'
    echo 'if [[ -n "${STUB_ROOT:-}" && -e "${STUB_ROOT}/hang-zip" && "$*" == *zipfile* ]]; then'
    printf '    source %q\n' "${STUB}/hang.sh"
    echo '    hang_if_requested zip'
    echo 'fi'
    printf 'exec %q "$@"\n' "${REAL_PY}"
} >"${STUB}/pybin/python3"
chmod +x "${STUB}/unity-run" "${STUB}/blender" "${STUB}/pybin/python3"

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
}
# 停止されたスタブのプロセスが回収されるまで待つ（作業コンテナの PID 1 はゾンビの回収が遅いことがあり、
# 残ったゾンビを次のケースの事前確認が実行中の Blender・Unity として検出するため）
wait_reaped() {
    local n=0
    while ps -eo stat=,comm= 2>/dev/null | awk '$1 ~ /^Z/ && ($2 == "blender" || $2 == "unity-run" || $2 == "python3")' | grep -q . && (( n < 300 )); do
        sleep 0.1; n=$((n + 1))
    done
}
# このテストのスタブ（環境変数 STUB_ROOT が一致する、終了していないプロセス）を "PID PPID PGID 状態 コマンド名" で列挙する。
# 環境変数で識別するため、無関係のプロセスは含まない（列挙だけで、シグナルは送らない）
#   $1: exact（STUB_ROOT が $2 と一致）/ prefix（STUB_ROOT が $2 で始まる）
stub_processes() {
    local mode="$1" want="$2" d p st e hit
    for d in /proc/[0-9]*; do
        p="${d##*/}"
        hit=0
        while IFS= read -r -d '' e; do
            [[ "${e}" == STUB_ROOT=* ]] || continue
            e="${e#STUB_ROOT=}"
            if [[ "${mode}" == exact && "${e}" == "${want}" ]] || [[ "${mode}" == prefix && "${e}" == "${want}"* ]]; then hit=1; fi
            break
        done 2>/dev/null <"${d}/environ"
        (( hit == 1 )) || continue
        st="$(ps -o stat= -p "${p}" 2>/dev/null | tr -d ' ')"
        [[ -n "${st}" && "${st}" != Z* ]] || continue
        ps -o pid=,ppid=,pgid=,stat=,comm= -p "${p}" 2>/dev/null
    done
}
# 複数行の文字列を、各行を字下げして表示する
indent_lines() { local l; while IFS= read -r l; do printf '      %s\n' "${l}"; done <<<"$1"; }
# ケースの終了時に、このケースのスタブが残っていないことを確認する（停止の後片付けの sleep 0.2 などが終わるまで最大 3 秒待つ）
check_no_leftovers() {
    local n=0 left
    left="$(stub_processes exact "${R}")"
    while [[ -n "${left}" ]] && (( n < 30 )); do sleep 0.1; n=$((n + 1)); left="$(stub_processes exact "${R}")"; done
    if [[ -z "${left}" ]]; then ok "このケースのスタブは残っていない"; else ng "このケースのスタブが残っている:"; indent_lines "${left}"; fi
}
# 失敗したケースの調査用に、ログ・履歴・状態ファイル・プロセスの一覧を保存する（WORK は終了時に削除するため別の場所）
KEEP_ROOT=""
save_failure_logs() {
    local dest
    if [[ -z "${KEEP_ROOT}" ]]; then
        KEEP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/ccpt-failed.XXXXXX")" || return 0
    fi
    dest="${KEEP_ROOT}/${CASE}"
    mkdir -p "${dest}"
    cp -a "${R}/all.out" "${R}/bg.out" "${dest}/" 2>/dev/null
    cp -a "${R}"/pid-* "${R}"/hang-* "${R}"/hanging-* "${R}"/child.pid "${R}"/escaped.pid "${dest}/" 2>/dev/null
    [[ -d "${LOGP}" ]] && cp -a "${LOGP}" "${dest}/logs" 2>/dev/null
    [[ -d "${SD}" ]] && cp -a "${SD}" "${dest}/state" 2>/dev/null
    {
        echo "# このケースのスタブ（PID PPID PGID 状態 コマンド名）"
        stub_processes exact "${R}"
        echo "# 全プロセス"
        ps -eo pid,ppid,pgid,sid,stat,etimes,comm 2>/dev/null
    } >"${dest}/processes.txt"
    echo "  失敗したケースのログを保存しました: ${dest}"
}
case_end() {
    wait_reaped
    check_no_leftovers
    if (( CASE_FAILED == 0 )); then PASSED=$((PASSED + 1)); else FAILED=$((FAILED + 1)); FAILED_NAMES+=("${CASE}"); save_failure_logs; fi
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
        PATH="${STUB}/pybin:${PATH}"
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
out_lacks() { ! grep -qF -- "$1" <<<"${OUT}" && ok "出力に「$1」なし" || ng "出力に「$1」があります"; }
rc_is() {
    if [[ "${RC}" == "$1" ]]; then ok "終了コード $1"; return 0; fi
    ng "終了コード ${RC}（期待 $1）"
    grep -E 'ERROR' <<<"${OUT}" | head -n 4 | sed 's/^/      /'   # 想定外の終了の原因を表示する
}
mode_is() { local m; m="$(stat -c %a -- "$1" 2>/dev/null)"; [[ "${m}" == "$2" ]] && ok "権限 $2: ${1##*/}" || ng "権限 ${m:-なし}（期待 $2）: $1"; }

# 履歴の行（ヘッダーを除く）で、列の値を取り出す
#   hist_field <run_id> <event> <列番号>
hist_field() { awk -F'\t' -v id="$1" -v ev="$2" -v c="$3" 'NR > 1 && $3 == id && $2 == ev { print $c }' "${HIST}"; }
hist_count() { awk -F'\t' -v id="$1" -v ev="$2" 'NR > 1 && $3 == id && $2 == ev { n++ } END { print n + 0 }' "${HIST}" 2>/dev/null || echo 0; }
last_run_id() { awk -F'\t' 'NR > 1 && $2 == "start" { id = $3 } END { print id }' "${HIST}"; }
fingerprint() { local f; for f in "$@"; do if [[ -e "${f}" || -L "${f}" ]]; then stat -c '%a %s %i %Y %F' -- "${f}"; [[ -f "${f}" && ! -L "${f}" ]] && sha256sum <"${f}"; else echo "none ${f}"; fi; done; }

restore_lock() { echo "${H}/workspace/state/cc-muse/.restore.lock"; }
pipeline_lock() { echo "${LOGP}/.run_pipeline.lock"; }
locks_free() {
    flock -n "$(restore_lock)" true 2>/dev/null && flock -n "$(pipeline_lock)" true 2>/dev/null \
        && ok "両方のロックを解放" || ng "ロックが残っている"
}
# 終了した（存在しない、またはゾンビ）か
proc_gone() { local st; st="$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')"; [[ -z "${st}" || "${st}" == Z* ]]; }
pid_gone() { local p; p="$(cat "$1" 2>/dev/null)"; [[ -n "${p}" ]] && proc_gone "${p}" && ok "$2 は終了した" || ng "$2 が残っている（PID ${p:-不明}、$(ps -o stat=,args= -p "${p:-0}" 2>/dev/null)）"; }
summary_has() { local f; f="$(ls -1d "${LOGP}"/2*/ 2>/dev/null | tail -n 1)summary.txt"; grep -qF -- "$1" "${f}" 2>/dev/null && ok "summary.txt: $1" || ng "summary.txt に「$1」がありません"; }
# 前回の成功で作った成果物（WebGL・ZIP）を用意する
prepare_artifacts() {
    run_pipeline
    [[ "${RC}" == 0 ]] || { ng "準備の実行が失敗（${RC}）"; grep -E 'ERROR' <<<"${OUT}" | head -n 5 | sed 's/^/      /'; }
    OLD_ZIP_SHA="$(sha256sum <"${H}/workspace/output/cc-muse/unity/sample-house-webgl.zip")"
    OLD_WEBGL="$(cd "${H}/workspace/output/cc-muse/unity/sample-house-webgl" && find . -type f -exec sha256sum {} + | sort)"
    rm -f "${R}/unity-calls" "${R}/blender-calls"
}
artifacts_unchanged() {
    [[ "$(sha256sum <"${H}/workspace/output/cc-muse/unity/sample-house-webgl.zip")" == "${OLD_ZIP_SHA}" ]] && ok "既存の ZIP は変更されていない" || ng "既存の ZIP が変更された"
    [[ "$(cd "${H}/workspace/output/cc-muse/unity/sample-house-webgl" && find . -type f -exec sha256sum {} + | sort)" == "${OLD_WEBGL}" ]] && ok "既存の WebGL 成果物は変更されていない" || ng "既存の WebGL 成果物が変更された"
    ! compgen -G "${H}/workspace/output/cc-muse/unity/.sample-house-webgl.zip.tmp*" >/dev/null && ok "一時 ZIP は残っていない" || ng "一時 ZIP が残っている"
}
# タイムアウトの共通確認
#   expect_timeout <ステップ> <上限秒> <停止の結果の文言>
expect_timeout() {
    local step="$1" limit="$2" stopmsg="$3" id elapsed
    rc_is 67
    out_has "タイムアウト: ${step} が上限 ${limit} 秒を超えました"
    out_has "${stopmsg}"
    summary_has "${step} | タイムアウト | 67"
    summary_has "タイムアウト: ${step}（上限 ${limit} 秒、経過"
    summary_has "停止処理: ${stopmsg}"
    summary_has "失敗（終了コード 67）"
    id="$(last_run_id)"
    [[ "$(hist_field "${id}" end 7)" == failure && "$(hist_field "${id}" end 8)" == 67 ]] && ok "履歴: failure・67" || ng "履歴: $(hist_field "${id}" end 7)/$(hist_field "${id}" end 8)"
    [[ "$(hist_field "${id}" end 9)" == "${step}" ]] && ok "履歴: ステップ ${step}" || ng "履歴のステップ: $(hist_field "${id}" end 9)"
    [[ "$(hist_field "${id}" end 16)" == - ]] && ok "履歴: シグナルによる中断ではない" || ng "履歴の detail: $(hist_field "${id}" end 16)"
    out_has "実行履歴に記録しました（end、failure、終了コード 67）"
    out_lacks "実行履歴に end を記録できませんでした"
    elapsed="$(grep -oE "タイムアウト: ${step}（上限 ${limit} 秒、経過 [0-9]+ 秒" <<<"${OUT}" | head -n 1 | grep -oE '経過 [0-9]+' | grep -oE '[0-9]+')"
    [[ -n "${elapsed}" ]] && (( elapsed >= limit && elapsed <= limit + 3 )) && ok "経過時間 ${elapsed} 秒（上限 ${limit} 秒）" || ng "経過時間: ${elapsed:-不明}"
    [[ ! -e "${STATE}" ]] && ok "pipeline-current.state を片付けた" || ng "状態ファイルが残っている"
    locks_free
}

# 正常終了（既定のタイムアウト）: 終了コード 0、既定値をログに表示する
if selected success_defaults; then
    case_begin success_defaults
    run_pipeline
    rc_is 0
    out_has "タイムアウト（秒）: Unity 起動確認 900、Blender 600、Unity シーン生成 900、WebGL ビルド 3600、ZIP 作成 300"
    out_lacks "タイムアウト: "
    id="$(last_run_id)"
    [[ "$(hist_field "${id}" end 7)" == success && "$(hist_field "${id}" end 8)" == 0 ]] && ok "履歴: success・0" || ng "履歴"
    [[ ! -e "${STATE}" ]] && ok "状態ファイルを片付けた" || ng "状態ファイルが残っている"
    locks_free
    case_end
fi

# 環境変数で上書きした値（短くしても処理が間に合えば 0）
if selected success_overrides; then
    case_begin success_overrides
    EXTRA_ENV=(CC_MUSE_TIMEOUT_UNITY_STARTUP_SEC=30 CC_MUSE_TIMEOUT_BLENDER_SEC=31 CC_MUSE_TIMEOUT_UNITY_SCENE_SEC=32 CC_MUSE_TIMEOUT_WEBGL_SEC=33 CC_MUSE_TIMEOUT_ZIP_SEC=34)
    run_pipeline
    EXTRA_ENV=()
    rc_is 0
    out_has "タイムアウト（秒）: Unity 起動確認 30、Blender 31、Unity シーン生成 32、WebGL ビルド 33、ZIP 作成 34"
    case_end
fi

# 各処理のタイムアウト（SIGTERM で子が終了する）
#   timeout_case <名前> <ステップ> <環境変数> <スタブの処理名>
timeout_case() {
    local name="$1" step="$2" var="$3" what="$4"
    selected "${name}" || return 0
    case_begin "${name}"
    prepare_artifacts
    echo term >"${R}/hang-${what}"
    EXTRA_ENV=("${var}=2")
    run_pipeline
    EXTRA_ENV=()
    expect_timeout "${step}" 2 "SIGTERM で停止した（SIGKILL は送っていない）"
    out_has "停止処理の結果: STOP_RESULT=term、STOP_REMAINING=なし"
    out_lacks "停止の診断:"
    # 経路の確認: プロセスグループの停止で終了し、リーダーの直接停止は行っていない。SIGKILL を送らない
    out_has "のプロセスを停止します"
    out_lacks "直接停止します"
    out_lacks "SIGKILL を送ります"
    pid_gone "${R}/pid-${what}" "停止した処理"
    artifacts_unchanged
    case_end
}
timeout_case timeout_unity_startup "2b. Unity 起動確認・ライセンスエラー検知" CC_MUSE_TIMEOUT_UNITY_STARTUP_SEC startup_check
timeout_case timeout_blender "3. Blender（FBX 生成）" CC_MUSE_TIMEOUT_BLENDER_SEC blender
timeout_case timeout_unity_scene "4. Unity（シーン生成）" CC_MUSE_TIMEOUT_UNITY_SCENE_SEC SampleHouseBuilder.Run
timeout_case timeout_webgl "5. Unity（WebGL ビルド）" CC_MUSE_TIMEOUT_WEBGL_SEC WebGLBuilder.Run
timeout_case timeout_zip "7. ZIP 作成" CC_MUSE_TIMEOUT_ZIP_SEC zip

# タイムアウト後の処理が実行されていない（Blender のタイムアウトで Unity のシーン生成に進まない）
if selected timeout_stops_pipeline; then
    case_begin timeout_stops_pipeline
    echo term >"${R}/hang-blender"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_BLENDER_SEC=2)
    run_pipeline
    EXTRA_ENV=()
    rc_is 67
    ! grep -q SampleHouseBuilder.Run "${R}/unity-calls" 2>/dev/null && ok "シーン生成に進んでいない" || ng "シーン生成が実行された"
    case_end
fi

# SIGTERM を無視する → KILL_GRACE_SEC（15 秒）後に SIGKILL
if selected timeout_sigkill; then
    case_begin timeout_sigkill
    echo ignore >"${R}/hang-startup_check"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_UNITY_STARTUP_SEC=2)
    t0="$(date +%s)"
    run_pipeline
    t1="$(date +%s)"
    EXTRA_ENV=()
    expect_timeout "2b. Unity 起動確認・ライセンスエラー検知" 2 "SIGTERM から 15 秒以内に停止しなかったため SIGKILL で停止した"
    out_has "SIGTERM から 15 秒以内に停止しなかったため SIGKILL を送ります"
    (( t1 - t0 >= 17 )) && ok "SIGTERM から 15 秒待った（全体 $(( t1 - t0 )) 秒）" || ng "待ち時間が短い（$(( t1 - t0 )) 秒）"
    pid_gone "${R}/pid-startup_check" "SIGTERM を無視した処理"
    case_end
fi

# グループ外のプロセスに干渉しない（テストが起動した無関係のプロセス、子が別のセッションに残したプロセス）
if selected timeout_no_outside; then
    case_begin timeout_no_outside
    setsid sleep 300 </dev/null >/dev/null 2>&1 &
    other=$!; BG_PIDS+=("${other}")
    echo escape >"${R}/hang-SampleHouseBuilder.Run"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_UNITY_SCENE_SEC=2)
    run_pipeline
    EXTRA_ENV=()
    expect_timeout "4. Unity（シーン生成）" 2 "SIGTERM で停止した"
    kill -0 "${other}" 2>/dev/null && ok "無関係のプロセスは動いたまま" || ng "無関係のプロセスが停止された"
    esc="$(cat "${R}/escaped.pid" 2>/dev/null)"
    [[ -n "${esc}" ]] && kill -0 "${esc}" 2>/dev/null && ok "別のセッションのプロセスは対象にしない" || ng "別のセッションのプロセスが停止された"
    kill "${other}" "${esc}" 2>/dev/null || true
    case_end
fi

# ライセンスエラーよりタイムアウトを優先する（停止時に 198 とライセンスエラーのログを出しても 67）
if selected timeout_over_license; then
    case_begin timeout_over_license
    echo license >"${R}/hang-startup_check"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_UNITY_STARTUP_SEC=2)
    run_pipeline
    EXTRA_ENV=()
    expect_timeout "2b. Unity 起動確認・ライセンスエラー検知" 2 "SIGTERM で停止した"
    grep -q "No valid Unity Editor license" "${LOGP}"/2*/unity_startup_check.log && ok "スタブはライセンスエラーを書いた" || ng "スタブのログがない"
    out_lacks "Unity のライセンスが無効です"
    case_end
fi

# 境界値: 上限より前に終わる → 0。上限を超える → 67
if selected timeout_boundary; then
    case_begin timeout_boundary
    echo sleep:1 >"${R}/hang-blender"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_BLENDER_SEC=3)
    run_pipeline
    rc_is 0
    out_lacks "タイムアウト: "
    echo sleep:5 >"${R}/hang-blender"
    run_pipeline
    EXTRA_ENV=()
    expect_timeout "3. Blender（FBX 生成）" 3 "SIGTERM で停止した"
    wait_reaped
    # 上限 1 秒（最小値）
    echo term >"${R}/hang-blender"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_BLENDER_SEC=1)
    run_pipeline
    EXTRA_ENV=()
    expect_timeout "3. Blender（FBX 生成）" 1 "SIGTERM で停止した"
    case_end
fi

# 不正な環境変数 → 60（ロックの取得・履歴の記録より前に停止し、Unity を起動しない）
if selected invalid_env; then
    case_begin invalid_env
    for spec in CC_MUSE_TIMEOUT_UNITY_STARTUP_SEC=0 CC_MUSE_TIMEOUT_BLENDER_SEC=-5 CC_MUSE_TIMEOUT_UNITY_SCENE_SEC=abc \
                CC_MUSE_TIMEOUT_WEBGL_SEC=1.5 CC_MUSE_TIMEOUT_ZIP_SEC= CC_MUSE_TIMEOUT_WEBGL_SEC=010 \
                CC_MUSE_TIMEOUT_WEBGL_SEC=604801 "CC_MUSE_TIMEOUT_ZIP_SEC= 30" CC_MUSE_TIMEOUT_ZIP_SEC=99999999999999999999; do
        EXTRA_ENV=("${spec}")
        run_pipeline
        EXTRA_ENV=()
        [[ "${RC}" == 60 ]] && ok "${spec} → 60" || ng "${spec} → ${RC}（期待 60）"
        grep -qF "環境変数 ${spec%%=*} の値が不正です" <<<"${OUT}" && ok "  メッセージ" || ng "  メッセージがない: ${spec}"
    done
    [[ ! -e "${R}/unity-calls" ]] && ok "Unity は起動していない" || ng "Unity が起動された"
    [[ ! -e "${HIST}" ]] && ok "履歴を作成していない" || ng "履歴が作成された"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_WEBGL_SEC=604800)
    run_pipeline
    EXTRA_ENV=()
    rc_is 0
    case_end
fi

# SIGINT・SIGTERM はタイムアウトと区別する（130・143、履歴は interrupted）
#   signal_case <名前> <シグナル> <終了コード>
signal_case() {
    local name="$1" sig="$2" code="$3" id
    selected "${name}" || return 0
    case_begin "${name}"
    echo term >"${R}/hang-WebGLBuilder.Run"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_WEBGL_SEC=600)
    run_pipeline_bg
    EXTRA_ENV=()
    if wait_file "${R}/hanging-WebGLBuilder.Run"; then
        kill "-${sig}" "$(cat "${R}/pl.pid")"
        wait_bg
        rc_is "${code}"
        out_lacks "タイムアウト: "
        id="$(last_run_id)"
        [[ "$(hist_field "${id}" end 7)" == interrupted && "$(hist_field "${id}" end 16)" == "SIG${sig}" ]] && ok "履歴: interrupted・SIG${sig}" || ng "履歴: $(hist_field "${id}" end 7)/$(hist_field "${id}" end 16)"
        pid_gone "${R}/pid-WebGLBuilder.Run" "WebGL ビルド"
        [[ ! -e "${STATE}" ]] && ok "状態ファイルを片付けた" || ng "状態ファイルが残っている"
        locks_free
    else
        ng "WebGL ビルドに到達しない"; wait_bg
    fi
    case_end
}
signal_case signal_int INT 130
signal_case signal_term TERM 143

# ----------------------------------------------------------------------------
# 停止対象の同一性（PID・PGID の再利用は、テスト用の失敗点 CC_MUSE_PIPELINE_TEST_FAIL_AT で模擬する）
# ----------------------------------------------------------------------------
# テストが起動したスタブ（同一性を確認できず停止されなかったもの）を後片付けする
kill_own_stub() { local p; p="$(cat "$1" 2>/dev/null)"; [[ -n "${p}" ]] && kill -KILL "${p}" 2>/dev/null; sleep 0.3; true; }
still_alive() { local p; p="$(cat "$1" 2>/dev/null)"; [[ -n "${p}" ]] && ! proc_gone "${p}" && ok "$2 は停止されていない（シグナルを送っていない）" || ng "$2 が停止された"; }

# グループを確定できない（リーダーを直接停止する経路）: SIGTERM で終了したリーダーに SIGKILL を送らない
if selected leader_direct_term_no_kill; then
    case_begin leader_direct_term_no_kill
    echo term >"${R}/hang-startup_check"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_UNITY_STARTUP_SEC=2 CC_MUSE_PIPELINE_TEST_FAIL_AT=pgid_unconfirmed)
    run_pipeline
    EXTRA_ENV=()
    expect_timeout "2b. Unity 起動確認・ライセンスエラー検知" 2 "SIGTERM で停止した（SIGKILL は送っていない）"
    # 経路の確認: グループの確定をしていない（グループ停止を行わず）、リーダーを直接停止した
    out_has "子プロセス（PID"
    out_has "のプロセスグループを確認できません"
    out_lacks "のプロセスを停止します"
    out_has "リーダー（PID"
    out_has "が残っているため、直接停止します"
    # SIGTERM で終了したリーダーに SIGKILL を送らない
    out_lacks "SIGKILL を送ります"
    out_lacks "SIGTERM で終了しないため SIGKILL を送ります"
    pid_gone "${R}/pid-startup_check" "リーダー"
    case_end
fi

# グループリーダーが先に正常終了し、同じグループに子プロセスが残る → 記録済みのメンバーで同一性を確認して停止し、続行（0）
if selected leader_exits_first; then
    case_begin leader_exits_first
    echo leader_exits >"${R}/hang-blender"
    run_pipeline
    rc_is 0
    out_has "コマンドの終了後もプロセスが残っています"
    out_has "のプロセスを停止します"
    pid_gone "${R}/child.pid" "残った子プロセス"
    case_end
fi

# タイムアウトでリーダーは SIGTERM で終了、子プロセスは SIGTERM を無視 → 記録済みの子で同一性を確認して SIGKILL
if selected leader_dies_child_killed; then
    case_begin leader_dies_child_killed
    echo leader_dies_child_ignores >"${R}/hang-SampleHouseBuilder.Run"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_UNITY_SCENE_SEC=3)
    run_pipeline
    EXTRA_ENV=()
    expect_timeout "4. Unity（シーン生成）" 3 "SIGTERM から 15 秒以内に停止しなかったため SIGKILL で停止した"
    pid_gone "${R}/pid-SampleHouseBuilder.Run" "リーダー"
    pid_gone "${R}/child.pid" "SIGTERM を無視した子プロセス"
    case_end
fi

# 同一性を確認できない場合の共通確認（シグナルを送らず、67・停止未完了を報告し、状態ファイル・ロックは整理する）
#   expect_refused <ステップ> <上限>
expect_refused() {
    expect_timeout "$1" "$2" "$3"
    out_has "停止未完了: 停止できなかったプロセスが残っています"
    summary_has "停止未完了: 停止できなかったプロセスが残っています"
}

# 停止の直前に PID が再利用された（リーダー・グループとも記録と一致しない）→ シグナルを送らない
if selected pid_reused_before_stop; then
    case_begin pid_reused_before_stop
    echo term >"${R}/hang-startup_check"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_UNITY_STARTUP_SEC=2 CC_MUSE_PIPELINE_TEST_FAIL_AT=leader_reused_before_stop)
    run_pipeline
    EXTRA_ENV=()
    expect_refused "2b. Unity 起動確認・ライセンスエラー検知" 2 "停止対象が起動したプロセス（グループ）と同一であることを確認できないため、シグナルを送らなかった"
    out_has "起動したグループと同一であることを確認できないため、シグナルを送りません"
    out_lacks "のプロセスを停止します"
    still_alive "${R}/pid-startup_check" "スタブ"
    kill_own_stub "${R}/pid-startup_check"
    case_end
fi

# SIGTERM の後に PID が再利用された（SIGTERM を無視して残ったプロセスが記録と一致しない）→ SIGKILL を送らない
if selected pid_reused_after_term; then
    case_begin pid_reused_after_term
    echo ignore >"${R}/hang-startup_check"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_UNITY_STARTUP_SEC=2 CC_MUSE_PIPELINE_TEST_FAIL_AT=leader_reused_after_term)
    run_pipeline
    EXTRA_ENV=()
    expect_refused "2b. Unity 起動確認・ライセンスエラー検知" 2 "SIGTERM の後、停止対象の同一性を確認できなくなったため、SIGKILL を送らなかった"
    out_has "のプロセスを停止します"
    out_has "SIGKILL を送りません"
    out_lacks "SIGKILL を送ります"
    still_alive "${R}/pid-startup_check" "SIGTERM を無視したスタブ"
    kill_own_stub "${R}/pid-startup_check"
    case_end
fi

# PGID の再利用の疑い（リーダーの終了後に残ったメンバーが記録と一致しない）→ 停止せず、残留を記録して続行
if selected pgid_reuse_suspected; then
    case_begin pgid_reuse_suspected
    echo leader_exits >"${R}/hang-blender"
    EXTRA_ENV=(CC_MUSE_PIPELINE_TEST_FAIL_AT=pgid_reuse)
    run_pipeline
    EXTRA_ENV=()
    out_has "コマンドの終了後もプロセスが残っています"
    out_has "起動したグループと同一であることを確認できないため、シグナルを送りません"
    summary_has "コマンドの終了後に残ったプロセスを停止できませんでした"
    still_alive "${R}/child.pid" "残った子プロセス"
    kill_own_stub "${R}/child.pid"
    case_end
fi

# 停止対象の識別情報（/proc/PID/stat）を読めない → シグナルを送らない
if selected identity_unreadable; then
    case_begin identity_unreadable
    echo term >"${R}/hang-WebGLBuilder.Run"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_WEBGL_SEC=2 CC_MUSE_PIPELINE_TEST_FAIL_AT=stop_identity_unreadable)
    run_pipeline
    EXTRA_ENV=()
    expect_refused "5. Unity（WebGL ビルド）" 2 "停止対象が起動したプロセス（グループ）と同一であることを確認できないため、シグナルを送らなかった"
    out_lacks "のプロセスを停止します"
    still_alive "${R}/pid-WebGLBuilder.Run" "スタブ"
    kill_own_stub "${R}/pid-WebGLBuilder.Run"
    case_end
fi

# タイムアウトの後の実行は通常どおり（前回は終了を記録済みのため、未完了の検知をしない）
if selected after_timeout_rerun; then
    case_begin after_timeout_rerun
    echo term >"${R}/hang-zip"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_ZIP_SEC=2)
    run_pipeline
    EXTRA_ENV=()
    rc_is 67
    wait_reaped
    rm -f "${R}/hang-zip"
    run_pipeline
    rc_is 0
    out_lacks "前回の実行の状態ファイルが残っています"
    out_lacks "実行履歴の内容が不正です"
    [[ "$(awk -F'\t' 'NR > 1 && $2 == "end"' "${HIST}" | wc -l)" == 2 ]] && ok "end が 2 件" || ng "end の件数"
    case_end
fi

# ----------------------------------------------------------------------------
# ZIP 作成のタイムアウトの重点確認（停止・同一性・end の記録・残留プロセス）
# ----------------------------------------------------------------------------
# ZIP: SIGTERM を無視する → SIGKILL で停止し、end を記録する
if selected zip_sigkill; then
    case_begin zip_sigkill
    echo ignore >"${R}/hang-zip"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_ZIP_SEC=2)
    run_pipeline
    EXTRA_ENV=()
    expect_timeout "7. ZIP 作成" 2 "SIGTERM から 15 秒以内に停止しなかったため SIGKILL で停止した"
    out_has "停止処理の結果: STOP_RESULT=kill、STOP_REMAINING=なし"
    pid_gone "${R}/pid-zip" "SIGTERM を無視した ZIP 作成"
    summary_has "ZIP: タイムアウトは公開の確定前です（既存の ZIP・バックアップは変更していません）"
    ! compgen -G "${H}/workspace/output/cc-muse/unity/.sample-house-webgl.zip.tmp*" >/dev/null && ok "一時 ZIP は残っていない" || ng "一時 ZIP が残っている"
    case_end
fi

# ZIP: 停止対象の同一性を確認できない → シグナルを送らず、停止未完了と残留を記録し、end は通常どおり記録する
if selected zip_identity_refused; then
    case_begin zip_identity_refused
    echo term >"${R}/hang-zip"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_ZIP_SEC=2 CC_MUSE_PIPELINE_TEST_FAIL_AT=leader_reused_before_stop)
    run_pipeline
    EXTRA_ENV=()
    expect_refused "7. ZIP 作成" 2 "停止対象が起動したプロセス（グループ）と同一であることを確認できないため、シグナルを送らなかった"
    out_lacks "のプロセスを停止します"
    out_has "停止処理の結果: STOP_RESULT=refused、STOP_REMAINING="
    out_has "停止の診断: 段階 before_term"
    out_has "停止の診断: メンバー PID $(cat "${R}/pid-zip" 2>/dev/null)"
    still_alive "${R}/pid-zip" "ZIP 作成のスタブ"
    kill_own_stub "${R}/pid-zip"
    case_end
fi

# ZIP のタイムアウトで end を記録できない場合: 終了コード 67 は変えず、状態ファイルに終了（finished・67）を残し、
# 理由をログに出す。次回の実行は 60 で停止して確認を求める
#   zip_end_fail_case <名前> <スタブの動作> <追加の環境変数> <理由の文言>
zip_end_fail_case() {
    local name="$1" mode="$2" extra="$3" reason="$4" id
    selected "${name}" || return 0
    case_begin "${name}"
    echo "${mode}" >"${R}/hang-zip"
    EXTRA_ENV=(CC_MUSE_TIMEOUT_ZIP_SEC=2)
    [[ -n "${extra}" ]] && EXTRA_ENV+=("${extra}")
    run_pipeline
    EXTRA_ENV=()
    rc_is 67
    out_has "タイムアウト: 7. ZIP 作成 が上限 2 秒を超えました"
    out_has "停止処理の結果: STOP_RESULT=term、STOP_REMAINING=なし"
    out_has "実行履歴に end を記録できませんでした"
    out_has "end を記録できなかった理由: ${reason}"
    out_has "実行中の状態ファイルに終了（phase finished、終了コード 67）を残しました"
    summary_has "実行履歴に end を記録できませんでした"
    id="$(last_run_id)"
    [[ "$(hist_count "${id}" end)" == 0 ]] && ok "履歴に end がない" || ng "履歴に end がある"
    [[ -f "${STATE}" ]] && grep -q $'^phase\tfinished$' "${STATE}" && grep -q $'^exit_code\t67$' "${STATE}" \
        && grep -q $'^step\t7. ZIP 作成$' "${STATE}" && grep -q "^run_id	${id}$" "${STATE}" \
        && ok "状態ファイルを保持（finished・67・7. ZIP 作成）" || ng "状態ファイル: $(tr '\t\n' '= ' <"${STATE}" 2>/dev/null)"
    mode_is "${STATE}" 600
    pid_gone "${R}/pid-zip" "ZIP 作成"
    locks_free
    # 次回の実行は、履歴と状態ファイルの不一致として 60 で停止する（自動では削除・上書きしない）
    rm -f "${R}/hang-zip"
    run_pipeline
    rc_is 60
    [[ -f "${STATE}" ]] && ok "状態ファイルは削除されていない" || ng "状態ファイルが削除された"
    case_end
}
zip_end_fail_case zip_end_fail_fault term CC_MUSE_PIPELINE_TEST_FAIL_AT=history_end "test_fault: テスト用の失敗点（history_end）"
zip_end_fail_case zip_end_fail_mode history_mode "" "private_file_ok: 権限が 0600 ではありません（644）"
zip_end_fail_case zip_end_fail_partial history_partial "" "validate_history: 最後の行が改行で終わっていません"

# テスト全体で、このテストのスタブが残っていない
echo "== no_leftovers_at_end"
LEFT_ALL="$(stub_processes prefix "${WORK}/")"
if [[ -z "${LEFT_ALL}" ]]; then
    echo "  ok: テストのスタブは残っていない"
else
    echo "  NG: テストのスタブが残っている（シグナルは送っていません。ps で確認してください）:"
    indent_lines "${LEFT_ALL}"
    FAILED=$((FAILED + 1)); FAILED_NAMES+=("no_leftovers_at_end")
fi

echo
echo "結果: ${PASSED} 件成功、${FAILED} 件失敗"
if (( FAILED > 0 )); then
    printf '  失敗: %s\n' "${FAILED_NAMES[@]}"
    exit 1
fi
exit 0
