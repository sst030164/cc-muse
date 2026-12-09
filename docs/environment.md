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

## 未インストール

- Git LFS
- Blender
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

- メモリの available が約 544 MiB だった実績があるため、実行前に空きメモリを確認してください（例: `free -h`）。
- Blender と Unity の同時実行は原則避けてください。
- Blender と Unity のバージョンは今後の構築時に決定します。
- Unity のライセンス認証および実行可否は未検証です。
