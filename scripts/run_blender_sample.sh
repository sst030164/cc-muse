#!/usr/bin/env bash
# Blender 動作確認用サンプル（ローポリの家）をヘッドレス実行する。
#
# 使い方:
#   scripts/run_blender_sample.sh [--output-dir DIR] [--log-dir DIR] [--blender PATH]
#
# 環境変数でも指定可能（引数が優先）:
#   BLENDER_BIN  Blender 実行ファイル（デフォルト: /home/hatch/bin/blender）
#   OUTPUT_DIR   出力先（デフォルト: /home/hatch/workspace/output/cc-muse/blender/sample-house）
#   LOG_DIR      ログ出力先（デフォルト: /home/hatch/workspace/logs/cc-muse/blender）
#
# 終了コード: 0 = 成功 / 1 = 実行・検証エラー / 2 = 引数エラー

set -euo pipefail

# 任意のカレントディレクトリから実行できるよう、スクリプト位置からリポジトリを特定する
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PY_SCRIPT="${REPO_ROOT}/blender/scripts/create_sample_house.py"

BLENDER_BIN="${BLENDER_BIN:-/home/hatch/bin/blender}"
OUTPUT_DIR="${OUTPUT_DIR:-/home/hatch/workspace/output/cc-muse/blender/sample-house}"
LOG_DIR="${LOG_DIR:-/home/hatch/workspace/logs/cc-muse/blender}"
BLENDER_THREADS=2
# これを下回る場合は警告を出す（実行は継続）
MEM_WARN_MIB=600
OUTPUT_FILES=(sample_house.blend sample_house.fbx sample_house.png)

log() { printf '[run_blender_sample] %s\n' "$*"; }
err() { printf '[run_blender_sample] ERROR: %s\n' "$*" >&2; }

usage() {
    sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --output-dir) [[ $# -ge 2 ]] || { err "$1 に値がありません"; exit 2; }; OUTPUT_DIR="$2"; shift 2 ;;
        --log-dir)    [[ $# -ge 2 ]] || { err "$1 に値がありません"; exit 2; }; LOG_DIR="$2"; shift 2 ;;
        --blender)    [[ $# -ge 2 ]] || { err "$1 に値がありません"; exit 2; }; BLENDER_BIN="$2"; shift 2 ;;
        -h|--help)    usage; exit 0 ;;
        *)            err "不明な引数: $1"; usage >&2; exit 2 ;;
    esac
done

# ---- 事前確認 -------------------------------------------------------------
if [[ ! -e "${BLENDER_BIN}" ]]; then
    err "Blender 実行ファイルが見つかりません: ${BLENDER_BIN}"
    exit 1
fi
if [[ ! -x "${BLENDER_BIN}" ]]; then
    err "Blender 実行ファイルに実行権限がありません: ${BLENDER_BIN}"
    exit 1
fi
if [[ ! -f "${PY_SCRIPT}" ]]; then
    err "Python スクリプトが見つかりません: ${PY_SCRIPT}"
    exit 1
fi

log "Blender      : ${BLENDER_BIN} -> $(readlink -f "${BLENDER_BIN}")"
log "Python script: ${PY_SCRIPT}"

# ---- メモリ状況 -----------------------------------------------------------
log "実行前のメモリ状況:"
if command -v free >/dev/null 2>&1; then
    free -h
fi
mem_avail_kib="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null || true)"
if [[ -n "${mem_avail_kib}" ]]; then
    mem_avail_mib=$((mem_avail_kib / 1024))
    log "MemAvailable: ${mem_avail_mib} MiB"
    if (( mem_avail_mib < MEM_WARN_MIB )); then
        log "WARNING: 空きメモリが ${MEM_WARN_MIB} MiB 未満です。他のプロセス（Unity 等）を停止してから実行することを推奨します。"
    fi
fi

# ---- ディレクトリ作成 -----------------------------------------------------
for dir in "${OUTPUT_DIR}" "${LOG_DIR}"; do
    if ! mkdir -p "${dir}"; then
        err "ディレクトリを作成できません: ${dir}"
        exit 1
    fi
done
OUTPUT_DIR="$(cd "${OUTPUT_DIR}" && pwd)"
LOG_DIR="$(cd "${LOG_DIR}" && pwd)"
LOG_FILE="${LOG_DIR}/sample_house_$(date +%Y%m%d_%H%M%S)_$$.log"

log "出力先: ${OUTPUT_DIR}"
log "ログ  : ${LOG_FILE}"

# 今回の実行で生成されたファイルかを判定するための開始時刻
start_epoch="$(date +%s)"

# ---- Blender 実行 ---------------------------------------------------------
# --background         : GUI なし
# --factory-startup    : ユーザー設定・アドオンを読み込まない（再現性のため）
# --python-exit-code 1 : Python スクリプトでエラーが発生した場合に終了コード 1 を返す
log "Blender をバックグラウンドモードで実行します..."
set +e
"${BLENDER_BIN}" \
    --background \
    --factory-startup \
    --threads "${BLENDER_THREADS}" \
    --python-exit-code 1 \
    --python "${PY_SCRIPT}" \
    -- \
    --output-dir "${OUTPUT_DIR}" \
    2>&1 | tee "${LOG_FILE}"
blender_status="${PIPESTATUS[0]}"
set -e

failed=0
if [[ "${blender_status}" -ne 0 ]]; then
    err "Blender が異常終了しました（終了コード: ${blender_status}）"
    failed=1
fi
# --python-exit-code が効かないケースに備え、ログ上の Python エラーも確認する
if grep -qE '^Traceback \(most recent call last\)|^Error: Python' "${LOG_FILE}"; then
    err "ログに Python のエラーが出力されています"
    failed=1
fi

# ---- 出力ファイル確認 -----------------------------------------------------
log "出力ファイルの確認:"
for name in "${OUTPUT_FILES[@]}"; do
    path="${OUTPUT_DIR}/${name}"
    if [[ ! -f "${path}" ]]; then
        err "  ${name}: 見つかりません"
        failed=1
        continue
    fi
    size="$(stat -c %s "${path}")"
    mtime="$(stat -c %Y "${path}")"
    if (( size == 0 )); then
        err "  ${name}: ファイルサイズが 0 です"
        failed=1
    elif (( mtime < start_epoch )); then
        err "  ${name}: 今回の実行で更新されていません（古いファイルです）"
        failed=1
    else
        printf '  %-20s %10s bytes\n' "${name}" "${size}"
    fi
done

if (( failed != 0 )); then
    err "サンプル生成に失敗しました。ログを確認してください: ${LOG_FILE}"
    exit 1
fi

log "サンプル生成に成功しました。"
