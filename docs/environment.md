# Muse 実行環境情報

本ドキュメントは、本プロジェクトの実行環境である Muse（Linux 実行環境）の情報をまとめたものです。
開発時は本ドキュメントの内容を前提としてください。

> 記載内容は調査・検証時点の情報です。環境に変更があった場合は本ドキュメントを更新してください。

## OS・ハードウェア

| 項目 | 内容 |
| --- | --- |
| OS | Ubuntu 24.04.5 LTS |
| Architecture | x86_64 |
| CPU | AMD EPYC 9D25 / 4 vCPU |
| Memory | 約 7.8 GiB（available は通常 400〜800 MiB 程度） |
| Swap | 約 1 GiB |
| GPU | なし |
| OpenGL | Mesa によるソフトウェア描画が可能な見込み（未検証） |
| Vulkan | 利用不可 |
| GUI | なし |
| Xvfb | 利用可能 |

## ストレージ

| 項目 | 内容 |
| --- | --- |
| 永続化領域 | `/home/hatch/` |
| 永続化領域の容量 | 150 GB |
| システム領域 | 7.5 GB |

- `/home/hatch/` 以外の領域は、VM 交換・再デプロイ時に消失します。apt などで導入した OS パッケージも消失します。
- ツール本体・実行コマンド・生成物・キャッシュは永続化領域に配置してください。
- 永続化領域上のファイルのグループは `65534`（nogroup）になります（Unity 実行時の影響は「Unity」の「実行ラッパー」を参照）。

## ディレクトリ配置

| 用途 | パス |
| --- | --- |
| ツール本体 | `/home/hatch/tools/`（Blender: `blender/`、Unity: `unity/`、Unity CLI: `unity-cli/`） |
| 実行コマンド | `/home/hatch/bin/` |
| リポジトリ | `/home/hatch/workspace/repositories/cc-muse/` |
| 生成物 | `/home/hatch/workspace/output/cc-muse/` |
| ログ | `/home/hatch/workspace/logs/cc-muse/` |
| テスト用プロジェクト | `/home/hatch/workspace/tests/cc-muse/` |
| キャッシュ | `/home/hatch/cache/` |

### 実行コマンド一覧（`/home/hatch/bin/`）

| コマンド | 内容 |
| --- | --- |
| `blender` | Blender 4.5.17 LTS 本体へのシンボリックリンク |
| `unity` | Unity Editor 6000.3.10f1 本体（**直接実行しない**。`unity-run` を使用する） |
| `unity-run` | Muse 用の Unity Editor 実行ラッパー |
| `unity-cli` | Unity CLI 1.3.0（ライセンス認証に使用） |

## インストール済みツール

| ツール | バージョン |
| --- | --- |
| Git | 2.43.0 |
| Python | 3.12.3 |
| gcc | 13.3 |
| CMake | 3.28.3 |
| Node.js | 24.22.1 |
| Xvfb | － |
| Blender | 4.5.17 LTS（詳細は下記） |
| Unity Editor | 6000.3.10f1（Unity 6.3 LTS、詳細は下記） |
| Unity CLI | 1.3.0 |

未インストール: Git LFS、Unity Hub（Unity CLI で代替）

## Blender

| 項目 | 内容 |
| --- | --- |
| バージョン | 4.5.17 LTS |
| Build hash | `2f5ec98689b8` |
| 内蔵 Python | 3.11.15 |
| インストール先 | `/home/hatch/tools/blender/blender-4.5.17-linux-x64/` |
| 実行コマンド | `/home/hatch/bin/blender` |
| ダウンロード元 | https://mirrors.ocf.berkeley.edu/blender/release/Blender4.5/blender-4.5.17-linux-x64.tar.xz |
| チェックサム | 公式 SHA256 チェックサムと照合済み |
| 追加 OS ライブラリ | なし |

動作確認状況:

| 項目 | 状況 |
| --- | --- |
| ヘッドレス実行（`--background`） | 検証済み |
| bpy による 3D モデル生成 | 検証済み |
| Cycles CPU レンダリング | 検証済み |
| BLEND・FBX・PNG 出力 | 検証済み |
| VM 交換後の動作 | 検証済み（2026-12-09、VM 交換後に `scripts/run_pipeline.sh` から実行して FBX 生成に成功） |

- `bpy` を利用するスクリプトは、システムの `python3`（3.12.3）ではなく Blender 内蔵 Python（3.11.15）で実行されます。
  Python 3.12 以降でのみ使える構文・標準ライブラリは使用しないでください。
- GPU がないため、レンダリングは Cycles の CPU デバイスで行います。
- メモリに余裕がないため、解像度・サンプル数・スレッド数を抑えて実行してください。
- Unity 向けの FBX は Y-up、-Z forward で出力します（詳細は「Blender → Unity 連携」を参照）。

## Unity

| 項目 | 内容 |
| --- | --- |
| バージョン | 6000.3.10f1（Unity 6.3 LTS） |
| インストール先 | `/home/hatch/tools/unity/6000.3.10f1/` |
| Editor 本体 | `/home/hatch/bin/unity` |
| 実行ラッパー | `/home/hatch/bin/unity-run`（Muse では必ずこちらを使用） |
| Unity CLI | 1.3.0（`/home/hatch/bin/unity-cli`。実行ファイルは `/home/hatch/tools/unity-cli/bin/unity`） |
| 追加モジュール | WebGL Build Support |
| ライセンス | Unity Personal（認証済み） |

### 実行ラッパー（unity-run）

`unity-run` の中身は以下のとおりです。

```bash
exec setpriv --reuid 0 --regid 65534 --clear-groups /home/hatch/bin/unity "$@"
```

永続化領域上のファイルのグループが `65534`（nogroup）になるため、Editor を通常どおり起動すると
Package Manager の chown 処理が `EPERM` で失敗します。`unity-run` はグループ ID を `65534` に揃えて起動することで、この問題を解消しています。
Muse 上で Unity Editor を実行する場合は、`/home/hatch/bin/unity` を直接実行せず、必ず `unity-run` を使用してください。

### バッチ実行の基本形

```bash
/home/hatch/bin/unity-run -batchmode -nographics -quit \
  -projectPath <Unity プロジェクトのパス> \
  -logFile /home/hatch/workspace/logs/cc-muse/unity/<ログ名>.log \
  -executeMethod <名前空間.クラス名.メソッド名>
```

- `-projectPath` と `-logFile` は必ず明示します。
- 処理は Editor スクリプト（C#）を `-executeMethod` で呼び出して行います。

### 動作確認状況

| 項目 | 状況 |
| --- | --- |
| batchmode / nographics での実行 | 検証済み |
| Package Manager の動作（`unity-run` 経由） | 検証済み |
| FBX のインポート（Blender 連携） | 検証済み |
| C# によるモデル配置・カメラ・ライト設定 | 検証済み |
| シーンの保存・再読み込み | 検証済み |
| WebGL ビルド・ブラウザ表示 | 検証済み（テスト用プロジェクト） |
| 本リポジトリのプロジェクトでの WebGL ビルド | 検証済み（2026-12-09、`scripts/run_pipeline.sh` 経由。ブラウザ表示は未確認） |

## WebGL ビルド

### ビルド設定

以下の設定でビルドし、Windows PC の Chrome で表示できることを確認しています。

| 項目 | 設定 |
| --- | --- |
| BuildTarget | WebGL |
| ビルド API | `BuildPipeline.BuildPlayer` |
| threadsSupport | false |
| 圧縮 | Disabled |
| linkerTarget | Wasm |
| Development Build | 無効 |
| Profiler | 無効 |

### ビルド実績（サンプルの家）

| 項目 | 本リポジトリのプロジェクト（2026-12-09、`scripts/run_pipeline.sh`） | テスト用プロジェクト（以前のスモークテスト） |
| --- | --- | --- |
| 処理時間 | 287 秒（Unity の起動・終了を含む。BuildReport 上のビルド本体は 268.1 秒） | 約 422 秒 |
| ピークメモリ（子プロセス込み） | 1,465 MiB | 約 964 MiB |
| 最小 MemAvailable / 最大スワップ使用量 | 198 MiB / 497 MiB | 未計測 |
| 成果物サイズ | 12.52 MB（ZIP 4,011,909 bytes、17 ファイル） | 約 16 MB（ZIP 圧縮後 約 5.2 MB） |
| BuildReport | Succeeded（エラー 0 件、警告 0 件） | Succeeded |
| 終了コード | 0 | 0 |
| ブラウザ表示 | 未確認 | Windows PC の Chrome で確認済み |

ピークメモリが通常の available（400〜800 MiB 程度）を大きく上回り、MemAvailable が 200 MiB 程度まで下がってスワップも使用します。
ビルド中は Blender や他の Unity 処理を実行せず、メモリを監視してください（`scripts/run_pipeline.sh` はステップごとに計測します）。

パイプライン全体（Unity 起動確認、Blender、シーン生成、WebGL ビルド、ZIP 作成）の処理時間は 351 秒でした（README の「Muse での検証結果（STEP 7-5）」を参照）。

Muse でのメモリの統計の取得可否（STEP 10-3d の検証、2026-12-12）は次のとおりです（README の「メモリの診断（STEP 10-3d）」を参照）。

| 統計 | 取得可否 |
| --- | --- |
| PSI（`/proc/pressure/memory`） | 取得できる |
| cgroup v2 のメモリの統計 | 取得できない（メモリのコントローラーが無効） |
| `/proc/vmstat` の `oom_kill` | 取得できる |

この検証での WebGL ビルドの値は次のとおりです。
- ピーク RSS 1,468 MiB
- 最小 MemAvailable 239 MiB
- 最大スワップ 495 MiB
- PSI some avg10 の最大 3.35%

STEP 10-3e-1 の検証（2026-12-13、RUN_ID `20261213_103123_8246`）では、ZIP の公開に `renameat2(RENAME_EXCHANGE)`、バックアップに `linkat`（`/proc/self/fd`）を使う経路が正常に動作しました（README の「ZIP の永続化とバックアップ（STEP 10-3e-1）」を参照）。
`renameat2(RENAME_EXCHANGE)` は Blender の公開と同じく、出力先のファイルシステムで使えます。この検証での値は次のとおりです。

| 項目 | 値 |
| --- | --- |
| ピーク RSS | 1,101 MiB |
| 最小 MemAvailable | 415 MiB |
| 最大スワップ | 497 MiB |
| 全体の処理時間 | 317 秒 |
| WebGL ビルド | 266 秒 |

### 成果物の確認方法

Muse は外部から接続できず、ポート公開もできないため、成果物はユーザーの PC で確認します。

1. Muse 上で WebGL 成果物を ZIP 化し、ユーザーにダウンロードリンクを提供する。
2. ユーザーは Windows PC で ZIP を展開し、展開先のフォルダ（`index.html` がある場所）で HTTP サーバーを起動する。

   ```
   python -m http.server 8000 --bind 127.0.0.1
   ```

3. ブラウザ（Chrome）で http://localhost:8000/ を開く。

`index.html` をファイルとして直接開いても表示できないため、HTTP サーバー経由で開いてください。
この方式で実際の 3D コンテンツが表示されることを確認しています。

## Blender → Unity 連携

FBX 形式によるモデル連携を、サンプルの家で検証済みです。

| 項目 | 結果 |
| --- | --- |
| メッシュ | 7 個、名称が完全一致 |
| マテリアル | 5 種類、色が完全一致 |
| 座標系 | Blender の Z-up から Unity の Y-up への変換に成功 |
| スケール | 正常 |
| Unity 側の処理 | C# によるモデル配置、カメラ・ライト設定、シーン保存・再読み込みに成功 |
| 最終確認 | WebGL ビルドおよびブラウザ表示に成功 |

FBX は Y-up、-Z forward で出力します。

## Unity ライセンス運用

| 項目 | 内容 |
| --- | --- |
| 認証方式 | Unity CLI と一時キーリングによる正規認証 |
| ユーザー操作 | 認証時のみ、ユーザーによるブラウザ操作が必要 |
| 一時キーリング停止後 | Editor がライセンスを認識することを検証済み |
| VM 交換時 | machine-id が変わり、ライセンスが無効化される（実測済み） |
| ライセンス無効時 | Editor の終了コードが `198` になる |
| ライセンス判定 | `scripts/restore_environment.sh --check-only` で判定できる。Muse 実機で検証済み（2026-12-10、STEP 9-3b-1）: 無効時に Editor の 198 を検出して終了コード 74 で停止した。有効時の判定は未検証 |
| 再有効化の実績 | 2026-12-09、VM 交換後に一時キーリング方式で再有効化に成功。2026-12-11、`scripts/restore_unity_license.sh` の分割モードで再有効化に成功（下記） |
| ライセンス復旧セッションの準備・後片付け | `scripts/restore_unity_license.sh` の `prepare`・`status`・`cleanup`。Muse 実機で検証済み（2026-12-10、STEP 9-3b-2）: 専用 D-Bus・一時キーリングの隔離（I1〜I9）、別の実行セッション間での監視プロセスの継続、SIGTERM による停止、隔離ディレクトリの削除に成功し、既存のキーリングに影響はなかった |
| ライセンスの復旧（サインイン・有効化・確認） | `scripts/restore_unity_license.sh` の `login`・`login-wait`・`activate`・`verify`・`run`（STEP 9-3b-3）。Unity CLI は監視プロセスの直接の子として起動する。**Muse 実機で全フェーズ成功（2026-12-11、コミット `1975c96`）**: `prepare` 81 秒、`login` 2 秒、`login-wait` 0 秒、`activate` 8 秒、`cleanup` 2 秒、`verify` 10 秒（計測できた合計 111 秒。ブラウザでのサインイン時間を除く）。`verified` に到達し、残留プロセス・隔離ディレクトリなし、既存キーリングは変更なし。`run` による一括復旧は未検証 |
| 復旧の統一の入口 | `scripts/restore_environment.sh`（STEP 9-3b-4）。ライセンスが有効なら何もせず、無効なら `restore_unity_license.sh` を呼んで復旧する。端末で対話できない場合は、`scripts/restore_environment.sh`（77）→ `--user-ready`（78、URL を表示）→ サインイン後に再実行（0）の順に再実行で進める。VM 交換前の復旧セッションは再開しない。手順は README「ライセンス復旧の運用（統一の入口）」。**Muse 実機で分割実行に成功（2026-12-11、コミット `26daf27`）**: 第 1 段階 77（174 秒。不足パッケージの自動導入、ロックの引き継ぎ、I1〜I9 PASS）、第 2 段階 `--user-ready` で 78（URL の発行、サインイン後に `logged_in`）、第 3 段階 0（23 秒。activate → cleanup → verify、`verified`）。verify は 10 秒、ピークメモリ 552 MiB、最小 MemAvailable 435 MiB。残留プロセス・隔離ディレクトリなし、既存キーリングは変更なし。`run` を使う対話型の統合実行、実際の Ctrl-C、復旧中の VM 交換などは未検証 |
| パイプラインとの排他 | `scripts/run_pipeline.sh` は、復旧スクリプトの実行中（復旧のロック）と、同じ boot_id で復旧セッションが途中の間（`license-restore/current.state`）は開始せず、終了コード 60 で停止する（STEP 10-2）。復旧は `restore_environment.sh` で完了させてからパイプラインを実行する。**Muse 実機で検証済み（2026-12-11、コミット `5d905f6`）**: VM 交換前の `verified` の記録は通過（ライセンス無効で 198、案内を表示）、同じ boot_id の `prepared` で 60（Unity・Blender を起動せず、復旧セッションへの影響なし）、ライセンス復旧後に終了コード 0（2 回）、パイプラインの実行中の `restore_environment.sh --check-only` は 70 で即時停止しパイプラインへの影響なし。第 2-D 段階は 395 秒、WebGL ビルド 343 秒、ピークメモリ 1,605 MiB、最小 MemAvailable 372 MiB（第 2-C 段階の WebGL ビルドでは 117 MiB）、最大スワップ 481 MiB。Muse でのスタブテスト・`shellcheck`、実際の Ctrl+C、実行途中の VM 交換、異常系での成果物の入れ替え・復元、ハング時のタイムアウト（未実装）は未検証 |
| パイプラインの実行履歴 | `scripts/run_pipeline.sh` は `/home/hatch/workspace/state/cc-muse/pipeline-history.tsv`（start・end・interrupted）と、実行中の `pipeline-current.state` を記録する（STEP 10-3a）。VM 交換・SIGKILL で残った状態ファイルは次回の実行が検知し、boot_id の不一致なら「VM 交換・再起動による中断の可能性」、同じ boot なら「異常終了の可能性」として記録する。新しいログディレクトリは 0700（既存の 2770 の親ディレクトリ・既存のログは変更しない）。Muse では 2026-12-11〜12 に、198 の異常終了と正常終了の履歴の記録、ログの権限を確認した（コミット `00260b2`）。中断の検知、実際の SIGINT・SIGTERM、不正な履歴・状態ファイルと run_id の重複の拒否は、Claude Code 上のスタブでのみ確認しており、Muse では未検証 |
| パイプラインのタイムアウト | `scripts/run_pipeline.sh` は処理ごとに上限時間を設ける（STEP 10-3b）: Unity 起動確認 900 秒、Blender 600 秒、Unity シーン生成 900 秒、WebGL ビルド 3600 秒、ZIP 作成 300 秒（環境変数 `CC_MUSE_TIMEOUT_*_SEC` で変更可）。超えた場合は起動したプロセスグループだけを停止し（SIGTERM、15 秒後に SIGKILL）、終了コード 67。不正値の拒否（60）と既定値での正常系の実行（誤検知なし）は Muse で確認済み（2026-12-12）。強制タイムアウト（67）とプロセスの停止は Claude Code 上のスタブでのみ確認しており、Muse では未検証 |
| Blender 成果物の保護 | `scripts/run_pipeline.sh` は Blender の成果物（`/home/hatch/workspace/output/cc-muse/blender/sample-house/`）を実行ごとの一時領域（`.sample-house.staging.<実行 ID>`）に生成し、3 ファイルを検証してから出力先と原子的に入れ替える（STEP 10-3c。`renameat2(RENAME_EXCHANGE)`、出力先がない場合は `RENAME_NOREPLACE`。使えない場合は公開せずに 63 で停止し、既存の成果物を維持する）。以前の成果物は `.sample-house.generations/` に保持し、自動では削除しない（上限の管理は STEP 10-3e）。Claude Code 上のスタブでのみ確認しており、Muse では未検証 |
| verify（コールド状態での Editor 起動） | 専用の D-Bus・キーリング・認証ブローカーを削除した状態で、Unity Editor の終了コード 0、ライセンスエラーなし、判定 valid。10 秒、ピークメモリ 576 MiB、最小 MemAvailable 469 MiB（2026-12-11） |
| キーリング関連パッケージの自動導入 | `gnome-keyring`・`libsecret-1-0`・`libsecret-tools` が不足している場合、`prepare` が apt のロック・プロセスを確認し（30 秒間隔で連続解放を確認）、`apt-get update`・`apt-get install` を実行する。複数回の実機検証で成功し、`apt-get update` に約 9 分半かかったケースも正常に終了した。実際に apt の競合が起きた場合の再試行の経路は Muse で未検証 |
| プロセス情報の読み取り | `ptrace_scope=1`。別の実行セッションから、実行環境自身のプロセス（`hatch`・`hatch-execd` など）の `/proc/PID/cwd`・`fd` などを読み取れないことがある（正確な原因は未確認）。`restore_unity_license.sh cleanup` は開始前の記録と照合して扱う（README「後片付けの判定」） |
| 認証ブローカー | 認証後、Unity CLI の認証ブローカー（`/home/hatch/tools/unity-cli/bin/unity`、コマンドライン `unity --internal-auth-broker-serve`、RSS 約 23 MiB）が実行中のまま残ることがある。`license activate` の途中でも起動する。監視プロセス（root、CAP_SYS_PTRACE なし）からは `/proc/PID/exe`・cwd・root・environ が EACCES になり、stat・status・comm・cmdline は読め、pidfd は取得できる（2026-12-11 実測。dumpable でないことが原因と推測しているが未確認）。`restore_unity_license.sh` は所有関係・同一性・pidfd を確認して、監視プロセスが保持する pidfd で停止する |
| 検証用コードの取得 | Muse で検証用のコードを取得するときは、個別のファイルではなく、必要なディレクトリ単位（`scripts/` 全体など）で取得する。2026-12-11 以前に、`scripts/lib/owned_group.py` の展開漏れで `verify` が 90 になったことがある（実装の不具合ではない） |

- VM 交換後は、正規の手順で再認証してください。
- 終了コード `198` で終了した場合は、まずライセンスの無効化を疑ってください。
- ライセンスファイル（`.ulf` など）や認証情報は、絶対に Git 管理しないでください。
- machine-id の改変や、ライセンス認証を回避する行為は禁止です。
- `scripts/run_pipeline.sh` は、実行ファイルの実体パスとコマンドラインから認証ブローカーと確認できるプロセスと、Unity のインストール先にある Unity Licensing Client だけを許可し、Unity Editor とその関連プロセス、Blender、判別できないプロセスが実行中の場合は停止します（判定の詳細は README の「実行中のプロセスの確認」を参照）。認証ブローカーや Licensing Client を自動で終了することはありません。

## GitHub 接続

| 項目 | 内容 |
| --- | --- |
| Repository | `sst030164/cc-muse` |
| 接続方式 | SSH Deploy Key |
| Muse の権限 | Read-only |
| git clone / pull | 動作確認済み |

- SSH 通信時に承認が必要な場合があります。
- Git の global 設定が VM 交換後も永続化されるかは未検証です。
- Muse からは push できません（Read-only）。ソースコードの変更は Claude Code on the web で行います。

## ネットワーク

- 外部への通信は egress プロキシを経由します。ダウンロード先によって通信制限があります。
- VM への外部からの接続経路はありません。
- ポート公開・ポートフォワーディングはできません。
- クラウドブラウザから VM 内の localhost にはアクセスできません。

## 注意事項

- メモリの available は通常 400〜800 MiB 程度です（実測 389〜806 MiB）。実行前に空きメモリを確認してください（例: `free -h`）。
- Blender と Unity の高負荷処理は並列実行しないでください。
- Unity のビルド中はメモリを監視してください。
- 大規模なシーン・高解像度レンダリング・不要なパッケージや大規模なアセットの追加など、メモリやディスクを多く使う処理は避けてください。
