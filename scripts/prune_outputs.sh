#!/usr/bin/env bash
# ログ・成果物の保持管理（STEP 10-3e-2）。判定と報告だけを行う読み取り専用のコマンド。
#
# 使い方:
#   scripts/prune_outputs.sh --report     対象ごとの件数・使用容量・保護の理由・将来の削除候補・ディスクの空き容量・判定不能を表示する
#   scripts/prune_outputs.sh --dry-run    1 件ごとの分類・パス・サイズ・日時・履歴上の結果・判定・理由を TSV 形式で表示する
#   scripts/prune_outputs.sh -h|--help    使い方を表示する
#
#   どちらも、ファイル・ディレクトリを作成・変更・削除・移動しない（結果は標準出力にだけ表示する。ログファイルも作らない）。
#   ただし、読み取りにより、マウントの設定（relatime など）によっては atime（最終アクセス時刻）が更新され得る。
#   削除・移動・回収（apply）の機能はない（STEP 10-3e-3 で安全性を再設計する。--apply は受け付けない）。
#   ロックは取得しない（実行中のパイプライン・復旧を妨げないため）。実行中に変化した場合は、実行の時点の参考の結果になる
#   （複数のファイルを読む間の一貫性は保証しない）。
#   対象のディレクトリは /home/hatch/workspace の下の固定のパスで、引数・環境変数では指定できない。
#   保持の条件・出力形式・判定不能時の動作は README「ログ・成果物の保持管理（STEP 10-3e-2）」を参照。
#
# 終了コード:
#   0  判定・表示した（判定不能の対象があっても 0。判定不能は保護側として扱い、出力に理由を表示する）
#   2  引数が不正（--apply を含む）、テスト用のルートが不正、python3 がない
#   1  予期しないエラー（判定の途中の例外など。何も変更していない）
#   141 出力先が途中で閉じられた（head などにパイプした場合）
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RETENTION_PY="${SCRIPT_DIR}/lib/retention.py"

usage() { sed -n '3,/^#   141 /p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

mode=""
while (( $# > 0 )); do
    case "$1" in
        --report) [[ -z "${mode}" ]] || { echo "[prune_outputs] ERROR: --report と --dry-run はどちらか 1 つだけ指定してください" >&2; exit 2; }; mode=report ;;
        --dry-run) [[ -z "${mode}" ]] || { echo "[prune_outputs] ERROR: --report と --dry-run はどちらか 1 つだけ指定してください" >&2; exit 2; }; mode=dry-run ;;
        --apply)
            echo "[prune_outputs] ERROR: --apply は実装していません（この版は判定と報告だけを行い、削除・移動はしません）" >&2
            exit 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "[prune_outputs] ERROR: 不明な引数です: $1（--report または --dry-run を指定してください）" >&2; exit 2 ;;
    esac
    shift
done
if [[ -z "${mode}" ]]; then
    echo "[prune_outputs] ERROR: --report または --dry-run を指定してください" >&2
    usage >&2
    exit 2
fi
command -v python3 >/dev/null 2>&1 || { echo "[prune_outputs] ERROR: python3 がありません" >&2; exit 2; }
[[ -f "${RETENTION_PY}" && ! -L "${RETENTION_PY}" ]] || { echo "[prune_outputs] ERROR: ${RETENTION_PY} がありません" >&2; exit 2; }

# -I: 環境変数・ユーザーのサイトパッケージ・カレントディレクトリを読まない。-B: .pyc を書かない（何も作成しない）
rc=0
python3 -I -B "${RETENTION_PY}" --mode "${mode}" || rc=$?
if (( rc == 2 )); then
    exit 2
elif (( rc == 141 )); then
    exit 141   # 出力先が途中で閉じられた（head など）。何も変更していない
elif (( rc != 0 )); then
    echo "[prune_outputs] ERROR: 判定の途中で予期しないエラーが発生しました（終了コード ${rc}。何も変更していません）" >&2
    exit 1
fi
exit 0
