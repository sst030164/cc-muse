#!/usr/bin/env bash
# ok・ng は常に 0 を返すため A && ok || ng の形を使う（SC2015）。後で eval する断片を単一引用符で渡す（SC2016）。
# eval する断片からだけ呼ぶ関数を到達不能と誤検知する（SC2317）
# shellcheck disable=SC2015,SC2016,SC2317
# scripts/prune_outputs.sh（保持管理の report・dry-run。STEP 10-3e-2）のテスト（Claude Code の作業コンテナ専用。Muse では実行しない）。
#
# テスト用のルート（CC_MUSE_PIPELINE_TEST_ROOT）の下に擬似の /home/hatch（ログ・履歴・状態ファイル・Blender の旧世代・ZIP）を作り、
# 判定の基準時刻を CC_MUSE_RETENTION_TEST_NOW で固定して判定を確認する。各ケースで、実行の前後にテスト用のルートの全体
# （種類・サイズ・権限・所有者・mtime・ctime・inode・リンク数・内容の SHA256）が変わらないこと（読み取り専用）も確認する。
#
# 使い方: bash scripts/tests/test_prune_outputs.sh [ケース名,ケース名,...]
set -u
export TZ=UTC LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_REPO="$(cd "${HERE}/../.." && pwd)"
PRUNE="${SRC_REPO}/scripts/prune_outputs.sh"
FILTER="${1:-}"

if [[ -d /home/hatch/tools ]]; then
    echo "このテストは Claude Code の作業コンテナ専用です（/home/hatch/tools があるため中止）" >&2
    exit 2
fi
command -v python3 >/dev/null || { echo "missing: python3" >&2; exit 2; }

WORK="$(realpath -e -- "$(mktemp -d "${TMPDIR:-/tmp}/ccprune.XXXXXX")")"
trap 'rm -rf -- "${WORK}"' EXIT
PASSED=0; FAILED=0
FAILED_NAMES=()
CASE=""; CASE_FAILED=0; R=""; H=""; RC=0; OUT=""; ERR=""
NOW=1800000000          # 2027-01-15T08:00:00Z
DAY=86400
BOOT="0f0e0d0c-0b0a-4908-8706-050403020100"
EXTRA_ENV=()

ok() { echo "  ok: $*"; }
ng() { echo "  NG: $*"; CASE_FAILED=1; }
selected() { [[ -z "${FILTER}" || ",${FILTER}," == *",$1,"* ]]; }

LP() { echo "${H}/workspace/logs/cc-muse/pipeline"; }
SD() { echo "${H}/workspace/state/cc-muse"; }
HIST() { echo "$(SD)/pipeline-history.tsv"; }
BP() { echo "${H}/workspace/output/cc-muse/blender"; }
GENS() { echo "$(BP)/.sample-house.generations"; }
UD() { echo "${H}/workspace/output/cc-muse/unity"; }

case_begin() {
    CASE="$1"; CASE_FAILED=0
    echo "== ${CASE}"
    R="${WORK}/case-${CASE}"
    H="${R}/home/hatch"
    mkdir -p "${R}" "$(LP)" "$(SD)" "$(BP)" "$(UD)"
    chmod 700 "$(SD)" "$(LP)"
    touch "${R}/.cc-muse-pipeline-test-root"
    : >"$(LP)/.run_pipeline.lock"
    EXTRA_ENV=()
}
case_end() {
    if (( CASE_FAILED == 0 )); then PASSED=$((PASSED + 1)); else FAILED=$((FAILED + 1)); FAILED_NAMES+=("${CASE}"); fi
}

# ----------------------------------------------------------------------------
# 擬似のデータ
# ----------------------------------------------------------------------------
# 実行 ID（基準時刻から age 秒前。UTC）
rid_at() { echo "$(date -u -d "@$(( NOW - $1 ))" +%Y%m%d_%H%M%S)_${2:-1000}"; }
iso_at() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%S+0000; }
# ログディレクトリ（中身と mtime を作成時刻にそろえる）。LAST_RID に実行 ID を返す
mk_log() {
    local age="$1" pid="${2:-1000}" d t
    LAST_RID="$(rid_at "${age}" "${pid}")"
    d="$(LP)/${LAST_RID}"; t=$(( NOW - age ))
    mkdir -p "${d}/blender"
    echo "log ${LAST_RID}" >"${d}/pipeline.log"
    echo "summary" >"${d}/summary.txt"
    echo "b" >"${d}/blender/blender.log"
    chmod 700 "${d}"
    find "${d}" -depth -exec touch -h -d "@${t}" {} +
}
hist_init() { printf '%s\n' $'#version\tevent\trun_id\trecorded_at\tboot_id\tgit_sha\tresult\texit_code\tstep\telapsed_sec\twebgl_peak_mib\twebgl_min_avail_mib\twebgl_max_swap_mib\tzip_sha256\tlog_dir\tdetail' >"$(HIST)"; chmod 600 "$(HIST)"; }
hist_start() { printf '1\tstart\t%s\t%s\t%s\t-\t-\t-\t1. 事前確認\t0\t-\t-\t-\t-\t%s\t-\n' "$1" "$(iso_at "${NOW}")" "${BOOT}" "$(LP)/$1" >>"$(HIST)"; }
# hist_end <rid> <success|failure|interrupted>
hist_end() {
    local code=0 detail=-
    case "$2" in failure) code=63 ;; interrupted) code=143; detail=SIGTERM ;; esac
    printf '1\tend\t%s\t%s\t%s\t-\t%s\t%s\t7. ZIP 作成\t10\t-\t-\t-\t-\t%s\t%s\n' "$1" "$(iso_at "${NOW}")" "${BOOT}" "$2" "${code}" "$(LP)/$1" "${detail}" >>"$(HIST)"
}
# log_dir を指定して start を記録する（参照先の矛盾・不正の確認用）: hist_start_ld <rid> <log_dir>
hist_start_ld() { printf '1\tstart\t%s\t%s\t%s\t-\t-\t-\t1. 事前確認\t0\t-\t-\t-\t-\t%s\t-\n' "$1" "$(iso_at "${NOW}")" "${BOOT}" "$2" >>"$(HIST)"; }
state_ld() {   # 実行中の状態ファイル: state_ld <rid> <log_dir>
    printf 'format_version\t1\nrun_id\t%s\nboot_id\t%s\ngit_sha\t-\npid\t1\npid_starttime\t1\nstarted_at\t-\nstarted_epoch\t1\nstep\t3. Blender\nupdated_at\t-\nlog_dir\t%s\nphase\trunning\nexit_code\t-\n' \
        "$1" "${BOOT}" "$2" >"$(SD)/pipeline-current.state"
    chmod 600 "$(SD)/pipeline-current.state"
}
hist_vmswap() { printf '1\tinterrupted\t%s\t%s\t%s\t-\tvm_swap_or_reboot\t-\t-\t-\t-\t-\t-\t-\t%s\tdetected_by=20990101_000000_1\n' "$1" "$(iso_at "${NOW}")" "${BOOT}" "$(LP)/$1" >>"$(HIST)"; }
# ログと履歴をまとめて作る: run <age> <success|failure|interrupted|vmswap|start_only|unrecorded> [pid]
run() {
    mk_log "$1" "${3:-1000}"
    case "$2" in
        unrecorded) ;;
        start_only) hist_start "${LAST_RID}" ;;
        vmswap) hist_start "${LAST_RID}"; hist_vmswap "${LAST_RID}" ;;
        *) hist_start "${LAST_RID}"; hist_end "${LAST_RID}" "$2" ;;
    esac
}
# Blender の旧世代（目印・SHA256 付きの正常な世代）: mk_gen <age_sec> [名前]。LAST_GEN にパスを返す
mk_gen() {
    local age="$1" t name d f
    t=$(( NOW - age ))
    name="${2:-$(rid_at "${age}" 2000)}"
    d="$(GENS)/${name}"
    mkdir -p "${d}"
    for f in sample_house.blend sample_house.fbx sample_house.png; do echo "${name} ${f}" >"${d}/${f}"; done
    {
        printf 'format_version\t1\nrun_id\t%s\ncreated_at\t%s\n' "${name%%.*}" "$(iso_at "${t}")"
        for f in sample_house.blend sample_house.fbx sample_house.png; do printf 'sha256.%s\t%s\n' "${f}" "$(sha256sum <"${d}/${f}" | awk '{print $1}')"; done
    } >"${d}/.cc-muse-blender-generation"
    find "${d}" -depth -exec touch -h -d "@${t}" {} +
    LAST_GEN="${d}"
}
mk_published() {
    mkdir -p "$(BP)/sample-house" "$(UD)/sample-house-webgl/Build"
    echo pub >"$(BP)/sample-house/sample_house.fbx"
    echo idx >"$(UD)/sample-house-webgl/index.html"
    echo zip >"$(UD)/sample-house-webgl.zip"
    echo prev >"$(UD)/.sample-house-webgl.zip.previous"
}

# ----------------------------------------------------------------------------
# 実行と確認
# ----------------------------------------------------------------------------
# テスト用のルートの全体の状態（atime 以外）。読み取り専用であることの確認に使う
snapshot() {
    ( cd "${R}" && find . -printf '%p|%y|%s|%m|%U|%G|%T@|%C@|%i|%n|%l\n' | sort
      find . -type f -print0 | sort -z | xargs -0 -r sha256sum )
}
run_prune() {   # run_prune <--report|--dry-run>
    local before after
    before="$(snapshot)"
    RC=0
    OUT="$(env CC_MUSE_PIPELINE_TEST_ROOT="${R}" CC_MUSE_RETENTION_TEST_NOW="${NOW}" "${EXTRA_ENV[@]+"${EXTRA_ENV[@]}"}" \
        bash "${PRUNE}" "$1" 2>"${R}.err")" || RC=$?
    ERR="$(cat "${R}.err")"; rm -f "${R}.err"
    after="$(snapshot)"
    if [[ "${before}" == "${after}" ]]; then
        ok "$1: テスト用のルートの全体が変わっていない（作成・変更・削除なし）"
    else
        ng "$1: ファイルが変わった: $(diff <(echo "${before}") <(echo "${after}") | head -n 4 | tr '\n' ' ')"
    fi
    [[ "${RC}" == 0 ]] && ok "$1: 終了コード 0" || ng "$1: 終了コード ${RC}（${ERR}）"
}
dry() { run_prune --dry-run; }
# dry-run の行の列: 1 category 2 path ... 10 decision 11 reason_codes
row() { awk -F'\t' -v p="$1" '$2 == p' <<<"${OUT}"; }
decision_is() {   # decision_is <path> <decision> [含むべき reason_code] [説明]
    local r d c
    r="$(row "$1")"
    d="$(cut -f10 <<<"${r}")"; c="$(cut -f11 <<<"${r}")"
    if [[ "${d}" == "$2" && ( -z "${3:-}" || ",${c}," == *",$3,"* ) ]]; then
        ok "${4:-$(basename "$1")}: $2${3:+（$3）}"
    else
        ng "${4:-$(basename "$1")}: ${d:-行なし}（${c}）、期待 $2${3:+（$3）}"
    fi
}
count_decision() { awk -F'\t' -v c="$1" -v d="$2" '$1 == c && $10 == d { n++ } END { print n + 0 }' <<<"${OUT}"; }
out_has() { grep -qF -- "$1" <<<"${OUT}" && ok "出力: $1" || ng "出力に「$1」がありません"; }

# ----------------------------------------------------------------------------
# パイプラインのログ
# ----------------------------------------------------------------------------
if selected log_newest20; then
    case_begin log_newest20
    hist_init
    for i in $(seq 25 -1 1); do run $(( (100 + i) * DAY )) success; done   # 履歴は古い順に追記される
    dry
    [[ "$(count_decision log protect)" == 20 && "$(count_decision log candidate)" == 5 ]] && ok "最新 20 件を保護し、古い 5 件が候補" \
        || ng "保護 $(count_decision log protect)・候補 $(count_decision log candidate)"
    newest="$(LP)/$(rid_at $(( 101 * DAY )))"; oldest="$(LP)/$(rid_at $(( 125 * DAY )))"; r20="$(LP)/$(rid_at $(( 120 * DAY )))"; r21="$(LP)/$(rid_at $(( 121 * DAY )))"
    decision_is "${newest}" protect newest "最新"
    decision_is "${r20}" protect newest "20 件目"
    decision_is "${r21}" candidate expired "21 件目"
    decision_is "${oldest}" candidate expired "最古"
    [[ "$(row "${r21}" | cut -f9)" == success ]] && ok "履歴上の結果: success" || ng "履歴上の結果: $(row "${r21}" | cut -f9)"
    case_end
fi

if selected log_age_boundaries; then
    case_begin log_age_boundaries
    hist_init
    run $(( 30 * DAY - 1 )) success 11; s29="$(LP)/${LAST_RID}"
    run $(( 30 * DAY )) success 12; s30="$(LP)/${LAST_RID}"
    run $(( 90 * DAY - 1 )) failure 13; f89="$(LP)/${LAST_RID}"
    run $(( 90 * DAY )) failure 14; f90="$(LP)/${LAST_RID}"
    run $(( 90 * DAY - 1 )) interrupted 15; i89="$(LP)/${LAST_RID}"
    run $(( 90 * DAY )) interrupted 16; i90="$(LP)/${LAST_RID}"
    run $(( 90 * DAY )) vmswap 17; v90="$(LP)/${LAST_RID}"
    run $(( 30 * DAY - 1 )) unrecorded 18; u29="$(LP)/${LAST_RID}"
    run $(( 30 * DAY )) unrecorded 19; u30="$(LP)/${LAST_RID}"
    run $(( 23 * 3600 )) unrecorded 20; recent="$(LP)/${LAST_RID}"
    # 新しいログ 20 件（最新の success・failure・interrupted を含む。上のログを最新 20 件・最新の結果から外す）
    for i in $(seq 1 17); do run $(( 2 * DAY + i )) success $(( 100 + i )); done
    run $(( 2 * DAY + 50 )) failure 200; run $(( 2 * DAY + 51 )) interrupted 201; run $(( 2 * DAY + 52 )) vmswap 202
    dry
    decision_is "${s29}" protect retention "success 30 日 - 1 秒"
    decision_is "${s30}" candidate expired "success 30 日"
    decision_is "${f89}" protect retention "failure 90 日 - 1 秒"
    decision_is "${f90}" candidate expired "failure 90 日"
    decision_is "${i89}" protect retention "interrupted（end）90 日 - 1 秒"
    decision_is "${i90}" candidate expired "interrupted（end）90 日"
    decision_is "${v90}" candidate expired "interrupted（vm_swap_or_reboot）90 日"
    decision_is "${u29}" protect retention "履歴にないログ 30 日 - 1 秒"
    decision_is "${u30}" candidate expired "履歴にないログ 30 日"
    decision_is "${recent}" protect newest "24 時間未満（最新 20 件にも該当）"
    [[ ",$(row "${recent}" | cut -f11)," == *",recent,"* ]] && ok "24 時間未満の理由（recent）" || ng "recent がない"
    [[ "$(row "${u30}" | cut -f9)" == unrecorded && "$(row "${v90}" | cut -f9)" == interrupted ]] && ok "履歴上の結果（unrecorded・interrupted）" || ng "履歴上の結果"
    case_end
fi

# 24 時間未満・未来日時（最新 20 件の外でも保護）
if selected log_recent_future; then
    case_begin log_recent_future
    hist_init
    for i in $(seq 1 20); do run $(( -2 * 3600 - i )) success $(( 100 + i )); done   # 未来の日時 20 件（最新 20 件を占める）
    run $(( 23 * 3600 )) success 50; recent="$(LP)/${LAST_RID}"
    run $(( 200 * DAY )) success 51; old="$(LP)/${LAST_RID}"
    run $(( 200 * DAY )) success 52; touched="$(LP)/${LAST_RID}"
    touch -d "@$(( NOW - 3600 ))" "${touched}/pipeline.log"          # 中身が最近更新された
    run $(( 200 * DAY )) success 53; latest_s="$(LP)/${LAST_RID}"      # 履歴の最後の success
    dry
    decision_is "$(LP)/$(rid_at $(( -2 * 3600 - 1 )) 101)" protect future "未来日時"
    decision_is "${recent}" protect recent "24 時間未満（最新 20 件の外）"
    decision_is "${touched}" protect recent "中身の更新から 24 時間未満"
    decision_is "${old}" candidate expired "200 日前の success"
    decision_is "${latest_s}" protect latest_result "最新の success（最新 20 件の外・200 日前）"
    case_end
fi

if selected log_latest_results; then
    case_begin log_latest_results
    hist_init
    run $(( 300 * DAY )) failure 1; lf="$(LP)/${LAST_RID}"
    run $(( 300 * DAY )) interrupted 2; li="$(LP)/${LAST_RID}"
    run $(( 300 * DAY )) failure 3; old_f="$(LP)/${LAST_RID}"
    run $(( 300 * DAY )) start_only 4; so="$(LP)/${LAST_RID}"
    for i in $(seq 1 20); do run $(( 200 * DAY + i )) success $(( 100 + i )); done
    run $(( 250 * DAY )) failure 5; lf2="$(LP)/${LAST_RID}"   # 履歴上で最後の failure
    run $(( 250 * DAY )) vmswap 6; lv="$(LP)/${LAST_RID}"     # 履歴上で最後の interrupted
    dry
    decision_is "${lf2}" protect latest_result "最新の failure（最新 20 件の外・250 日前）"
    decision_is "${lv}" protect latest_result "最新の interrupted（vm_swap_or_reboot）"
    decision_is "${lf}" candidate expired "最新ではない failure 300 日"
    decision_is "${li}" candidate expired "最新ではない interrupted 300 日"
    decision_is "${old_f}" candidate expired "古い failure"
    decision_is "${so}" protect start_only "start だけの履歴（300 日前）"
    [[ "$(row "${so}" | cut -f9)" == start_only ]] && ok "履歴上の結果: start_only" || ng "履歴上の結果: $(row "${so}" | cut -f9)"
    case_end
fi

# 実行中の状態ファイル・checked・state-backups・.cc-muse-keep
if selected log_state_keep; then
    case_begin log_state_keep
    hist_init
    run $(( 200 * DAY )) start_only 1; st_ref="$(LP)/${LAST_RID}"; st_rid="${LAST_RID}"
    run $(( 200 * DAY )) success 2; kept="$(LP)/${LAST_RID}"; touch -d "@$(( NOW - 200 * DAY ))" "${kept}/.cc-muse-keep"
    run $(( 200 * DAY )) success 3; plain="$(LP)/${LAST_RID}"
    for i in $(seq 1 20); do run $(( 2 * DAY + i )) success $(( 100 + i )); done
    printf 'format_version\t1\nrun_id\t%s\nboot_id\t%s\ngit_sha\t-\npid\t1\npid_starttime\t1\nstarted_at\t-\nstarted_epoch\t1\nstep\t3. Blender\nupdated_at\t-\nlog_dir\t%s\nphase\trunning\nexit_code\t-\n' \
        "${st_rid}" "${BOOT}" "${st_ref}" >"$(SD)/pipeline-current.state"
    chmod 600 "$(SD)/pipeline-current.state"
    echo old >"$(SD)/pipeline-current.state.checked-20260101_000000"
    mkdir -p "$(SD)/state-backups/x" "$(SD)/license-restore"; echo b >"$(SD)/state-backups/x/a"
    dry
    decision_is "${st_ref}" protect current_state "状態ファイルから参照されているログ"
    decision_is "${kept}" protect keep_mark ".cc-muse-keep のあるログ"
    # 実行中の状態ファイルがある間は、apply はログを削除しない（dry-run も apply の計画に合わせて protect・apply_check）
    decision_is "${plain}" protect apply_check "比較用（状態ファイルがあるため apply の対象外）"
    decision_is "$(SD)/pipeline-current.state.checked-20260101_000000" protect checked_state "checked の状態ファイル"
    decision_is "$(SD)/state-backups" protect state_backups "state-backups"
    decision_is "$(SD)/pipeline-history.tsv" protect history "実行履歴"
    decision_is "$(SD)/pipeline-current.state" protect current_state_file "実行中の状態ファイル"
    decision_is "$(SD)/license-restore" protect license_restore "ライセンスの復旧の状態"
    decision_is "$(LP)/.run_pipeline.lock" protect lock "ロック"
    case_end
fi

# シンボリックリンク・特殊ファイル・所有者不一致・別のファイルシステム・想定外の名前と構成
if selected log_structure; then
    case_begin log_structure
    hist_init
    for i in $(seq 1 20); do run $(( 2 * DAY + i )) success $(( 100 + i )); done
    mkdir -p "${R}/elsewhere"; echo x >"${R}/elsewhere/f"
    ln -s "${R}/elsewhere" "$(LP)/$(rid_at $(( 200 * DAY )) 1)"
    mkfifo "$(LP)/$(rid_at $(( 200 * DAY )) 2)"
    echo f >"$(LP)/$(rid_at $(( 200 * DAY )) 3)"
    run $(( 200 * DAY )) success 4; inner_link="$(LP)/${LAST_RID}"; ln -s /etc/passwd "${inner_link}/link"
    run $(( 200 * DAY )) success 5; inner_fifo="$(LP)/${LAST_RID}"; mkfifo "${inner_fifo}/fifo"
    run $(( 200 * DAY )) success 6; foreign="$(LP)/${LAST_RID}"
    run $(( 200 * DAY )) success 7; deep="$(LP)/${LAST_RID}"; mkdir -p "${deep}/a/b/c/d"
    run $(( 200 * DAY )) success 8; plain="$(LP)/${LAST_RID}"
    mkdir "$(LP)/notes"
    if (( EUID == 0 )); then run $(( 200 * DAY )) success 9; owned="$(LP)/${LAST_RID}"; chown 12345 "${owned}"
        run $(( 200 * DAY )) success 10; owned_in="$(LP)/${LAST_RID}"; chown 12345 "${owned_in}/summary.txt"; fi
    EXTRA_ENV=("CC_MUSE_RETENTION_TEST_FOREIGN_DEV=home/hatch/workspace/logs/cc-muse/pipeline/$(basename "${foreign}")")
    dry
    decision_is "$(LP)/$(rid_at $(( 200 * DAY )) 1)" protect symlink "シンボリックリンク"
    [[ "$(row "$(LP)/$(rid_at $(( 200 * DAY )) 1)" | cut -f4)" == 0 ]] && ok "シンボリックリンクの先を辿らない（サイズ 0）" || ng "リンク先を辿った"
    decision_is "$(LP)/$(rid_at $(( 200 * DAY )) 2)" protect special "特殊ファイル（FIFO）"
    decision_is "$(LP)/$(rid_at $(( 200 * DAY )) 3)" protect not_dir "通常のファイル"
    decision_is "${inner_link}" protect symlink_inside "中にシンボリックリンク"
    decision_is "${inner_fifo}" protect special_inside "中に特殊ファイル"
    decision_is "${foreign}" protect foreign_fs "別のファイルシステム"
    decision_is "${deep}" protect too_deep "想定より深い構成"
    decision_is "$(LP)/notes" protect unexpected_name "想定外の名前"
    decision_is "${plain}" candidate expired "比較用（保護なし）"
    if (( EUID == 0 )); then
        decision_is "${owned}" protect owner "所有者不一致（ログディレクトリ）"
        decision_is "${owned_in}" protect owner_inside "所有者不一致（中のファイル）"
    fi
    case_end
fi

# 履歴を読めない・形式が不正 → すべてのログを判定不能（候補にしない）
#   hist_case <名前> <履歴を壊す処理>
hist_case() {
    local name="$1" action="$2" note="${3:-実行履歴}"
    selected "${name}" || return 0
    case_begin "${name}"
    hist_init
    for i in $(seq 1 25); do run $(( (100 + i) * DAY )) success $(( 100 + i )); done
    eval "${action}"
    dry
    [[ "$(count_decision log candidate)" == 0 && "$(count_decision log undetermined)" -ge 25 ]] && ok "すべてのログが判定不能（候補 0 件）" \
        || ng "候補 $(count_decision log candidate)・判定不能 $(count_decision log undetermined)"
    decision_is "$(LP)/$(rid_at $(( 101 * DAY )) 101)" undetermined context_error "参照され得る古いログ（R1）"
    out_has $'# note\t'"${note}"
    run_prune --report
    grep -qE '^  判定不能（保護側として扱う）: 2[56] 件$' <<<"${OUT}" && ok "report: すべてのログが判定不能" || ng "report の判定不能の件数"
    out_has "将来の削除候補: 0 件"
    case_end
}
hist_case history_missing 'rm -f "$(HIST)"'
hist_case history_bad_header 'sed -i "1s/^#version/#ver/" "$(HIST)"'
hist_case history_bad_record 'printf "1\tend\t20990101_000000_1\tx\n" >>"$(HIST)"'
hist_case history_no_newline 'printf "1\tstart" >>"$(HIST)"'
hist_case history_not_file 'rm -f "$(HIST)"; mkdir "$(HIST)"'
hist_case history_symlink 'mv "$(HIST)" "${R}/h.tsv"; ln -s "${R}/h.tsv" "$(HIST)"'
if (( EUID == 0 )); then hist_case history_owner 'chown 12345 "$(HIST)"'; fi
# 不正な状態ファイル → すべてのログを判定不能
hist_case state_invalid 'printf "garbage\n" >"$(SD)/pipeline-current.state"; chmod 600 "$(SD)/pipeline-current.state"' 実行中の状態ファイル
# 履歴の log_dir の参照先が run_id と対応しない・不正 → すべてのログを判定不能（別の実行のログを誤って候補にしない）
#   既存の 25 件のうち最も古いログ（R1）を、新しい実行の記録が参照する
R1='$(LP)/$(rid_at $(( 101 * DAY )) 101)'
hist_case history_logdir_other_run "mk_log \$(( 2 * DAY )) 900; hist_start_ld \"\${LAST_RID}\" \"${R1}\"; hist_end \"\${LAST_RID}\" success"
hist_case history_logdir_outside 'mk_log $(( 2 * DAY )) 900; hist_start_ld "${LAST_RID}" "${R}/elsewhere/${LAST_RID}"'
hist_case history_logdir_dotdot 'mk_log $(( 2 * DAY )) 900; hist_start_ld "${LAST_RID}" "$(LP)/../pipeline/${LAST_RID}"'
hist_case history_logdir_trailing_slash 'mk_log $(( 2 * DAY )) 900; hist_start_ld "${LAST_RID}" "$(LP)/${LAST_RID}/"'
hist_case history_logdir_relative 'mk_log $(( 2 * DAY )) 900; hist_start_ld "${LAST_RID}" "pipeline/${LAST_RID}"'
hist_case history_logdir_symlink_parent 'ln -s "$(LP)" "${R}/plink"; mk_log $(( 2 * DAY )) 900; hist_start_ld "${LAST_RID}" "${R}/plink/${LAST_RID}"'
hist_case history_logdir_inconsistent 'mk_log $(( 2 * DAY )) 900; hist_start "${LAST_RID}"; printf "1\tend\t%s\t%s\t%s\t-\tsuccess\t0\t7. ZIP 作成\t10\t-\t-\t-\t-\t%s\t-\n" "${LAST_RID}" "$(iso_at "${NOW}")" "${BOOT}" "'"${R1}"'" >>"$(HIST)"'
# 状態ファイルの log_dir の参照先が run_id と対応しない・不正 → すべてのログを判定不能
hist_case state_logdir_other_run "state_ld 20990101_000000_1 \"${R1}\"" 実行中の状態ファイル
hist_case state_logdir_dotdot 'state_ld 20990101_000000_1 "$(LP)/../pipeline/20990101_000000_1"' 実行中の状態ファイル
hist_case state_logdir_symlink_parent 'ln -s "$(LP)" "${R}/plink"; state_ld 20990101_000000_1 "${R}/plink/20990101_000000_1"' 実行中の状態ファイル
hist_case state_bad_version 'printf "format_version\t9\nrun_id\t20260101_000000_1\nlog_dir\t/x\n" >"$(SD)/pipeline-current.state"; chmod 600 "$(SD)/pipeline-current.state"' 実行中の状態ファイル

# ----------------------------------------------------------------------------
# Blender の旧世代
# ----------------------------------------------------------------------------
if selected gen_retention; then
    case_begin gen_retention
    mk_published
    for a in 1 2 3 4 5; do mk_gen $(( a * DAY )); done
    g1="$(GENS)/$(rid_at $(( 1 * DAY )) 2000)"; g2="$(GENS)/$(rid_at $(( 2 * DAY )) 2000)"; g5="$(GENS)/$(rid_at $(( 5 * DAY )) 2000)"
    mk_gen $(( 14 * DAY - 1 )); g6="${LAST_GEN}"
    mk_gen $(( 14 * DAY )); g7="${LAST_GEN}"
    mk_gen $(( 100 * DAY )); g8="${LAST_GEN}"
    mk_gen $(( 100 * DAY )) "$(rid_at $(( 100 * DAY )) 2000).2"; g9="${LAST_GEN}"
    dry
    decision_is "${g1}" protect recent_generation "直前の世代（1 世代目）"
    decision_is "${g2}" protect recent_generation "直前の世代（2 世代目）"
    decision_is "${g5}" protect newest "5 世代目"
    decision_is "${g6}" protect retention "6 世代目・14 日 - 1 秒"
    decision_is "${g7}" candidate expired "7 世代目・14 日"
    decision_is "${g8}" candidate expired "100 日"
    decision_is "${g9}" candidate expired "名前の .2（同じ実行 ID の 2 つ目）"
    [[ "$(row "${g7}" | cut -f7)" == marker.created_at ]] && ok "判定の日時は目印の created_at" || ng "判定の日時の出どころ: $(row "${g7}" | cut -f7)"
    decision_is "$(BP)/sample-house" protect published_blender "公開中の Blender（対象外）"
    [[ -z "$(awk -F'\t' -v p="$(BP)/sample-house" '$1 == "blender_generation" && $2 == p' <<<"${OUT}")" ]] && ok "公開中の世代は旧世代の判定の対象外" || ng "公開中の世代が旧世代として判定された"
    case_end
fi

if selected gen_invalid; then
    case_begin gen_invalid
    for a in 1 2 3 4 5; do mk_gen $(( a * DAY )); done
    mk_gen $(( 200 * DAY )); valid_old="${LAST_GEN}"
    mk_gen $(( 300 * DAY )) "legacy-20250101_000000"; legacy="${LAST_GEN}"
    mk_gen $(( 300 * DAY )); nomarker="${LAST_GEN}"; rm "${nomarker}/.cc-muse-blender-generation"
    mk_gen $(( 301 * DAY )); incomplete="${LAST_GEN}"; sed -i '/^sha256.sample_house.png/d' "${incomplete}/.cc-muse-blender-generation"
    mk_gen $(( 302 * DAY )); mismatch="${LAST_GEN}"; echo changed >"${mismatch}/sample_house.fbx"
    mk_gen $(( 303 * DAY )); extra="${LAST_GEN}"; echo x >"${extra}/notes.txt"
    mk_gen $(( 304 * DAY )); badrid="${LAST_GEN}"; sed -i 's/^run_id\t.*/run_id\t20000101_000000_1/' "${badrid}/.cc-muse-blender-generation"
    mk_gen $(( 305 * DAY )); missing="${LAST_GEN}"; rm "${missing}/sample_house.png"
    mk_gen $(( 306 * DAY )); innerlink="${LAST_GEN}"; rm "${innerlink}/sample_house.png"; ln -s /etc/passwd "${innerlink}/sample_house.png"
    mkdir -p "${R}/g"; ln -s "${R}/g" "$(GENS)/$(rid_at $(( 307 * DAY )) 2000)"
    mkdir "$(GENS)/random"
    mk_gen $(( 308 * DAY )); kept="${LAST_GEN}"; : >"${kept}/.cc-muse-keep"
    if (( EUID == 0 )); then mk_gen $(( 309 * DAY )); owned="${LAST_GEN}"; chown -R 12345 "${owned}"; fi
    dry
    decision_is "${valid_old}" candidate expired "正常な古い世代（6 世代目）"
    decision_is "${legacy}" protect legacy "legacy 世代"
    decision_is "${nomarker}" protect marker_invalid "目印なし"
    decision_is "${incomplete}" protect marker_incomplete "目印が不完全（SHA256 の欠け）"
    decision_is "${mismatch}" protect sha256_mismatch "SHA256 不一致"
    decision_is "${extra}" protect unexpected_file "想定外のファイル"
    decision_is "${badrid}" protect marker_run_id "目印の run_id の不一致"
    decision_is "${missing}" protect missing_file "ファイルの欠け"
    decision_is "${innerlink}" protect symlink_inside "中にシンボリックリンク"
    decision_is "$(GENS)/$(rid_at $(( 307 * DAY )) 2000)" protect symlink "世代がシンボリックリンク"
    decision_is "$(GENS)/random" protect unexpected_name "想定外の名前"
    decision_is "${kept}" protect keep_mark ".cc-muse-keep"
    if (( EUID == 0 )); then decision_is "${owned}" protect owner "所有者不一致"; fi
    case_end
fi

# ----------------------------------------------------------------------------
# 残留一時ファイル（報告のみ）
# ----------------------------------------------------------------------------
if selected leftovers; then
    case_begin leftovers
    mk_published
    mkdir -p "$(BP)/.sample-house.staging.20260101_000000_1"
    printf 'format_version\t1\nrun_id\t20260101_000000_1\n' >"$(BP)/.sample-house.staging.20260101_000000_1/.cc-muse-blender-generation"
    echo x >"$(BP)/.sample-house.staging.20260101_000000_1/sample_house.fbx"
    mk_gen $(( 40 * DAY )); mv "${LAST_GEN}" "$(BP)/.sample-house.staging.20260102_000000_2"   # 入れ替え後の以前の世代（目印が完全）
    echo old >"$(UD)/.sample-house-webgl.zip.tmp"
    echo t >"$(UD)/.sample-house-webgl.zip.tmp.20260101_000000_1"
    ln "$(UD)/sample-house-webgl.zip" "$(UD)/.sample-house-webgl.zip.previous.tmp.20260101_000000_1"
    mkdir -p "$(UD)/.sample-house-webgl.staging" "$(UD)/.sample-house-webgl.previous"
    dry
    decision_is "$(BP)/.sample-house.staging.20260101_000000_1" report_only leftover "Blender の staging（未公開）"
    decision_is "$(BP)/.sample-house.staging.20260102_000000_2" report_only leftover "Blender の staging（以前の世代）"
    out_has "SHA256 の記録: なし・不完全"
    out_has "SHA256 の記録: あり（3 ファイル）"
    out_has "内容: .cc-muse-blender-generation, sample_house.fbx"
    # 一時 ZIP は 7 日以上経過（ctime は基準時刻の約 1 か月前）→ apply の削除候補
    decision_is "$(UD)/.sample-house-webgl.zip.tmp" candidate expired "一時 ZIP（旧形式の固定名。7 日以上）"
    decision_is "$(UD)/.sample-house-webgl.zip.tmp.20260101_000000_1" candidate expired "一時 ZIP（7 日以上）"
    decision_is "$(UD)/.sample-house-webgl.zip.previous.tmp.20260101_000000_1" report_only same_as_zip "バックアップの一時ファイル（公開中の ZIP と同じ）"
    [[ "$(row "$(UD)/.sample-house-webgl.zip.previous.tmp.20260101_000000_1" | cut -f1)" == zip_previous_tmp ]] && ok "分類 zip_previous_tmp" || ng "分類"
    [[ "$(count_decision blender_staging candidate)$(count_decision blender_staging adopt_candidate)$(count_decision zip_previous_tmp candidate)" == 000 ]] \
        && ok "staging（公開中の目印がなく識別できない）とハードリンクのバックアップ用一時 ZIP は候補にしない" || ng "staging・バックアップ用一時 ZIP が候補になった"
    decision_is "$(UD)/sample-house-webgl.zip" protect published_zip "現在の ZIP"
    decision_is "$(UD)/.sample-house-webgl.zip.previous" protect zip_previous "ZIP のバックアップ"
    decision_is "$(UD)/.sample-house-webgl.staging" protect webgl_builder "WebGLBuilder の staging"
    decision_is "$(UD)/.sample-house-webgl.previous" protect webgl_builder "WebGLBuilder の previous"
    run_prune --report
    out_has "報告のみ（自動では回収・削除しません）: 2 件"
    out_has "$(BP)/.sample-house.staging.20260101_000000_1（dir"
    case_end
fi

# ----------------------------------------------------------------------------
# report の内容・出力の安定性・引数
# ----------------------------------------------------------------------------
if selected report_and_stable; then
    case_begin report_and_stable
    mk_published
    hist_init
    for i in $(seq 25 -1 1); do run $(( (100 + i) * DAY )) success $(( 100 + i )); done
    for a in 1 2 3 4 5 6; do mk_gen $(( a * 20 * DAY )); done
    echo t >"$(UD)/.sample-house-webgl.zip.tmp.20260101_000000_1"
    run_prune --report
    out_has "ディスクの空き容量: "
    out_has "== パイプラインのログ"
    out_has "  件数: 25（中の項目数 100）"
    out_has "  将来の削除候補: 5 件"
    out_has "    - newest: 20 件"
    out_has "== Blender の旧世代"
    out_has "  将来の削除候補: 1 件"
    out_has "== 残留一時 ZIP"
    out_has "== 常時保護"
    r1="$(grep -v '^ディスクの空き容量' <<<"${OUT}")"
    run_prune --report
    [[ "$(grep -v '^ディスクの空き容量' <<<"${OUT}")" == "${r1}" ]] && ok "report の結果は同じ入力で同じ（空き容量の行を除く）" || ng "report の結果が変わった"
    dry
    d1="${OUT}"
    head -n 1 <<<"${OUT}" | grep -q '^# cc-muse retention dry-run v1' && ok "dry-run の 1 行目は形式・バージョン" || ng "dry-run の 1 行目"
    grep -qx $'category\tpath\ttype\tsize_bytes\tentries\tbasis_time\tbasis_source\tage_days\thistory_result\tdecision\treason_codes\treason' <<<"${OUT}" && ok "dry-run の見出し行" || ng "dry-run の見出し行がない"
    [[ "$(grep -v '^#' <<<"${OUT}" | awk -F'\t' 'NF != 12' | wc -l)" == 0 ]] && ok "すべての行が 12 列" || ng "12 列でない行がある"
    dry
    [[ "${OUT}" == "${d1}" ]] && ok "dry-run の結果は同じ入力で同じ" || ng "dry-run の結果が変わった"
    case_end
fi

if selected escaping; then
    case_begin escaping
    hist_init
    mkdir "$(LP)/bad"$'\t'"name" "$(LP)/new"$'\n'"line"
    dry
    grep -qF 'bad\tname' <<<"${OUT}" && ok "タブをエスケープ（\\t）" || ng "タブのエスケープ"
    grep -qF 'new\nline' <<<"${OUT}" && ok "改行をエスケープ（\\n）" || ng "改行のエスケープ"
    [[ "$(grep -v '^#' <<<"${OUT}" | awk -F'\t' 'NF != 12' | wc -l)" == 0 ]] && ok "すべての行が 12 列" || ng "12 列でない行がある"
    case_end
fi

if selected arguments; then
    case_begin arguments
    for a in "--apply --report" "" "--report --dry-run" "--delete"; do
        RC=0
        # shellcheck disable=SC2086
        env CC_MUSE_PIPELINE_TEST_ROOT="${R}" bash "${PRUNE}" ${a} >/dev/null 2>"${R}.err" || RC=$?
        [[ "${RC}" == 2 ]] && ok "引数「${a:-なし}」: 終了コード 2" || ng "引数「${a:-なし}」: 終了コード ${RC}"
    done
    RC=0; env CC_MUSE_PIPELINE_TEST_ROOT="${WORK}" bash "${PRUNE}" --report >/dev/null 2>&1 || RC=$?
    [[ "${RC}" == 2 ]] && ok "目印のないテスト用のルート: 終了コード 2" || ng "テスト用のルートの検証: ${RC}"
    RC=0; bash "${PRUNE}" --help >/dev/null 2>&1 || RC=$?
    [[ "${RC}" == 0 ]] && ok "--help" || ng "--help: ${RC}"
    rm -f "${R}.err"
    case_end
fi

echo
echo "結果: ${PASSED} 件成功、${FAILED} 件失敗"
if (( FAILED > 0 )); then
    printf '  失敗: %s\n' "${FAILED_NAMES[@]}"
    exit 1
fi
exit 0
