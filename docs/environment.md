# Muse 実行環境情報

本ドキュメントは、本プロジェクトの実行環境である Muse（Linux 実行環境）の情報をまとめたものです。
開発時は本ドキュメントの内容を前提としてください。

> 記載内容は調査時点の情報です。環境に変更があった場合は本ドキュメントを更新してください。

## OS・ハードウェア

| 項目 | 内容 |
| --- | --- |
| OS | Ubuntu 24.04.5 LTS |
| Architecture | x86_64 |
| CPU | AMD EPYC 9D25 / 4 vCPU |
| Memory | 約 7.8 GiB |
| Swap | 1 GiB |
| GPU | なし |
| OpenGL | Mesa によるソフトウェア描画が可能な見込み（未検証） |
| Vulkan | 現状利用不可 |
| GUI | なし |
| Xvfb | 利用可能 |

## ストレージ

| 項目 | 内容 |
| --- | --- |
| 永続化領域 | `/home/hatch/` |
| 永続化領域の容量 | 150 GB |
| システム領域 | 7.5 GB |

- ホーム（`/home/hatch/`）以外の領域は、VM 交換・再デプロイ時に消失します。
- インストール先・生成物・キャッシュなどは永続化領域に配置してください。

## ディレクトリ配置方針

| 用途 | パス |
| --- | --- |
| Blender 本体 | `/home/hatch/tools/blender/` |
| Unity 本体 | `/home/hatch/tools/unity/` |
| 追加コマンド | `/home/hatch/bin/` |
| リポジトリ | `/home/hatch/workspace/repositories/cc-muse/` |
| 生成物 | `/home/hatch/workspace/output/cc-muse/` |
| ログ | `/home/hatch/workspace/logs/cc-muse/` |
| キャッシュ | `/home/hatch/cache/` |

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

## Blender

| 項目 | 内容 |
| --- | --- |
| バージョン | 4.5.17 LTS |
| Build hash | `2f5ec98689b8` |
| 内蔵 Python | 3.11.15 |
| インストール先 | `/home/hatch/tools/blender/blender-4.5.17-linux-x64/` |
| 実行コマンド | `/home/hatch/bin/blender`（本体へのシンボリックリンク） |
| ダウンロード元 | https://mirrors.ocf.berkeley.edu/blender/release/Blender4.5/blender-4.5.17-linux-x64.tar.xz |
| チェックサム | 公式 SHA256 チェックサムと照合済み |
| 追加 OS ライブラリ | なし |
| 配置 | 本体・シンボリックリンクとも永続化領域（`/home/hatch/`）に配置済み |

動作確認状況:

| 項目 | 状況 |
| --- | --- |
| ヘッドレス起動（`--background`） | 動作確認済み |
| bpy（Blender 内蔵 Python） | 動作確認済み |
| Cycles CPU レンダリング | 動作確認済み |
| PNG 出力 | 動作確認済み |
| VM 交換後の動作 | 未検証 |

- `bpy` を利用するスクリプトは、システムの `python3`（3.12.3）ではなく Blender 内蔵 Python（3.11.15）で実行されます。
  Python 3.12 以降でのみ使える構文・標準ライブラリは使用しないでください。
- GPU・Vulkan は利用できないため、レンダリングは Cycles の CPU デバイスで行います。
- メモリに余裕がないため（下記「注意事項」参照）、解像度・サンプル数・スレッド数を抑えて実行してください。

## 未インストール

- Git LFS
- Unity
- Unity Hub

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

- 外部通信は egress プロキシ経由です。
- ダウンロード先によって通信制限があります。

## 注意事項

- メモリの available が 389〜806 MiB だった実績があるため、実行前に空きメモリを確認してください（例: `free -h`）。
  大規模なシーン・高解像度レンダリング・大量のサンプル数など、メモリを多く使う処理には注意が必要です。
- Blender と Unity の同時実行は原則避けてください。
- Blender のバージョンは 4.5.17 LTS に確定しました。Unity のバージョンは今後の構築時に決定します。
- Unity のライセンス認証および実行可否は未検証です。
