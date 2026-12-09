# CLAUDE.md

本リポジトリで作業する際の開発ルールです。

## 環境

- 開発環境は Claude Code on the web、実行環境は Muse とする。
- 開発時には [docs/environment.md](docs/environment.md) を参照すること。
- Linux 上で動作することを前提とする。
- GPU や Vulkan を必要とする処理を前提としない。
- GUI 操作を前提とせず、ヘッドレス・バッチ実行に対応する。
- Muse はメモリに余裕がない（available は通常 400〜800 MiB 程度）ため、メモリ使用量を抑えた処理・設定とする。
- Blender と Unity の高負荷処理は並列実行しない。Unity のビルド中はメモリを監視する。
- Muse へは外部から接続できず、ポート公開もできない。Muse 上でサーバーを起動して確認する手順を前提としない。

## 言語・ツール

- シェルスクリプトは Bash を利用する。
- Python の実行コマンドは `python3` とする。ただし bpy を利用する処理は Blender 内蔵 Python で実行する。
- Blender から Unity へのモデル連携は原則 FBX 形式とする。

## Blender

- バージョンは 4.5.17 LTS（内蔵 Python 3.11.15）とする。実行コマンドは `/home/hatch/bin/blender`。
- 開発には Python および bpy を利用する。
- bpy を利用するスクリプトは Python 3.11 で動作する構文・標準ライブラリのみを使用する。
- レンダリングは Cycles の CPU デバイスで行う。
- Unity 向けの FBX は Y-up、-Z forward で出力する。

## Unity

- バージョンは 6000.3.10f1（Unity 6.3 LTS）とする。
- 開発には C# を利用する。
- Muse 上で Unity Editor を実行する場合は、必ず `/home/hatch/bin/unity-run` を使用する（`/home/hatch/bin/unity` を直接実行しない）。
- Unity Editor の GUI 操作を前提とせず、Editor スクリプトと `-executeMethod` による自動処理を基本とする。
- `-batchmode`、`-nographics`、`-quit` を使用し、`-projectPath` と `-logFile` を明示する。
- 不要なパッケージや大規模なアセットを追加しない。
- WebGL ビルドは `BuildPipeline.BuildPlayer` を使用し、docs/environment.md の「WebGL ビルド」の設定（threadsSupport 無効、圧縮 Disabled、Wasm、Development Build・Profiler 無効）を基本とする。
- WebGL 成果物は Muse 上で ZIP 化し、ユーザーの PC でローカル HTTP サーバーを起動して確認する手順とする。

## Unity ライセンス

- 認証は Unity CLI による正規の手順で行う。認証時のみユーザーのブラウザ操作が必要となる。
- VM 交換後はライセンスが無効になる（終了コード `198`）。その場合は正規の手順で再認証する。
- machine-id の改変やライセンス認証の回避を行わない、提案しない。

## 環境構築

- インストール先は永続化領域（`/home/hatch/`）とする。OS パッケージは VM 交換時に消失するため依存しない。
- 環境構築・実行手順は再現可能な形で管理する。

## Git 管理

- 認証情報、秘密鍵、Unity のライセンスファイルをリポジトリに格納しない。
- キャッシュ、ログ、ビルド成果物を Git 管理しない（Unity の `Library`、`Temp`、`Logs` を含む）。
- Unity の `.meta` ファイルは Git 管理対象とする。
- 開発は作業用ブランチで行い、レビュー後に main へマージする。

## 実行確認・報告

- Muse での実行確認が必要な場合は、実行コマンドと確認方法を提示する。
- 実行していないテストを成功と報告しない。
