#!/usr/bin/env bash
# ログ・成果物の保持管理（STEP 10-3e-2・10-3e-3）。
#
# 使い方:
#   scripts/prune_outputs.sh --report     対象ごとの件数・使用容量・保護の理由・将来の削除候補・回収候補・ディスクの空き容量・判定不能を表示する
#   scripts/prune_outputs.sh --dry-run    1 件ごとの分類・パス・サイズ・日時・履歴上の結果・判定・理由を TSV 形式で表示する
#   scripts/prune_outputs.sh --apply      削除候補を削除し、回収候補を回収する（明示した場合だけ。自動では実行しない）
#   scripts/prune_outputs.sh -h|--help    使い方を表示する
#
#   --report・--dry-run は読み取り専用: ファイル・ディレクトリを作成・変更・削除・移動しない（結果は標準出力にだけ表示する）。
#   ただし、読み取りにより、マウントの設定（relatime など）によっては atime（最終アクセス時刻）が更新され得る。
#   ロックは取得しない（実行中のパイプライン・復旧を妨げないため）。実行中に変化した場合は、実行の時点の参考の結果になる
#   （複数のファイルを読む間の一貫性は保証しない）。
#   --apply は、復旧のロックとパイプラインのロックを取得し（取れなければ何もしない）、1 件ごとに直前の再判定・ごみ箱への移動・
#   移動後の照合・操作ジャーナル（状態ディレクトリの retention-journal.tsv）の記録をしてから削除・回収する。
#   1 回の削除は 50 件・2 GiB、回収は 10 件まで。前回の中断（SIGKILL・VM 交換など）は、次の --apply がジャーナルと照合して片付ける。
#   run_pipeline.sh からは呼ばない（自動実行はしない）。
#   対象のディレクトリは /home/hatch/workspace の下の固定のパスで、引数・環境変数では指定できない。
#   保持の条件・出力形式・安全性の範囲は README「ログ・成果物の保持管理」を参照。
#
# 終了コード:
#   0  判定・表示した（--report・--dry-run。判定不能があっても 0）、または --apply で計画を実行した（対象外になったものを含む）
#   2  引数が不正、テスト用のルートが不正、python3 がない
#   3  --apply: ロックを取得できない、または前提を満たさない（実行中の状態ファイル・ライセンスの復旧の進行中・ジャーナルの不正など）。何も変更していない
#   4  --apply: 操作の途中で異常を検出して以降を中止した（それまでの操作はジャーナルと出力に記録）
#   5  --apply: SIGINT・SIGTERM で中断した（実行中の 1 件を終えてから。残りは次回の --apply で再開・再判定する）
#   1  予期しないエラー
#   141 出力先が途中で閉じられた（head などにパイプした場合）
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RETENTION_PY="${SCRIPT_DIR}/lib/retention.py"
APPLY_PY="${SCRIPT_DIR}/lib/retention_apply.py"

usage() { sed -n '3,/^#   141 /p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

mode=""
while (( $# > 0 )); do
    case "$1" in
        --report|--dry-run|--apply)
            [[ -z "${mode}" ]] || { echo "[prune_outputs] ERROR: --report・--dry-run・--apply はどれか 1 つだけ指定してください" >&2; exit 2; }
            mode="${1#--}" ;;
        -h|--help) usage; exit 0 ;;
        *) echo "[prune_outputs] ERROR: 不明な引数です: $1（--report・--dry-run・--apply のどれかを指定してください）" >&2; exit 2 ;;
    esac
    shift
done
if [[ -z "${mode}" ]]; then
    echo "[prune_outputs] ERROR: --report・--dry-run・--apply のどれかを指定してください" >&2
    usage >&2
    exit 2
fi
command -v python3 >/dev/null 2>&1 || { echo "[prune_outputs] ERROR: python3 がありません" >&2; exit 2; }
for f in "${RETENTION_PY}" "${APPLY_PY}"; do
    [[ -f "${f}" && ! -L "${f}" ]] || { echo "[prune_outputs] ERROR: ${f} がありません" >&2; exit 2; }
done

# -I: 環境変数・ユーザーのサイトパッケージ・カレントディレクトリを読まない。-B: .pyc を書かない
rc=0
if [[ "${mode}" == apply ]]; then
    python3 -I -B "${APPLY_PY}" --apply || rc=$?
    case "${rc}" in
        0|2|3|4|5|141) exit "${rc}" ;;
        *) echo "[prune_outputs] ERROR: --apply の途中で予期しないエラーが発生しました（終了コード ${rc}。操作は retention-journal.tsv を確認してください）" >&2
           exit 1 ;;
    esac
fi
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
