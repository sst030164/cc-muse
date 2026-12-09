# cc-muse

Blender と Unity を組み合わせた開発プロジェクトです。

## プロジェクトの目的

Blender（Python / bpy）で 3D モデルを生成・加工し、FBX 形式で Unity（C#）へ連携するパイプラインを、
GUI に依存しないヘッドレス・バッチ実行で構築することを目的とします。

## 各環境の役割

| 環境 | 役割 |
| --- | --- |
| Claude Code on the web | ソースコードの開発（作業用ブランチでの実装・Pull Request 作成） |
| GitHub | ソースコードの管理・レビュー（`sst030164/cc-muse`） |
| Muse | Linux 実行環境。GitHub からソースを取得（Read-only）し、Blender / Unity を実行 |

## ディレクトリ構成

```
.
├── blender/
│   ├── scripts/        # Blender 用 Python（bpy）スクリプト
│   └── models/         # Blender モデル関連ファイル
├── unity/              # Unity プロジェクト（未生成）
├── scripts/            # 環境構築・実行用の Bash スクリプト
├── docs/
│   └── environment.md  # Muse 実行環境情報
├── .gitattributes
├── .gitignore
├── CLAUDE.md           # 開発ルール
└── README.md
```

## 開発から実行までの流れ

1. Claude Code on the web で作業用ブランチを作成し、ソースコードを開発する。
2. 変更を Commit・Push し、main への Pull Request を作成する。
3. レビュー後、main へマージする。
4. Muse でリポジトリを取得・更新する。

   ```bash
   cd /home/hatch/workspace/repositories/cc-muse && git pull
   ```

5. Muse 上で Blender / Unity をヘッドレス・バッチ実行する。
   生成物は `/home/hatch/workspace/output/cc-muse/`、ログは `/home/hatch/workspace/logs/cc-muse/` に出力する。
6. 実行結果を確認し、必要に応じて 1. に戻る。

## 実行環境

Muse の OS・ハードウェア・ストレージ・ディレクトリ配置方針などの詳細は
[docs/environment.md](docs/environment.md) を参照してください。

## 現在の環境構築状況

| 項目 | 状況 |
| --- | --- |
| リポジトリ初期構成 | 完了 |
| Muse からの git clone / pull | 動作確認済み |
| Blender | 未インストール（バージョン未決定） |
| Unity / Unity Hub | 未インストール（バージョン未決定、ライセンス認証未検証） |
| Unity プロジェクト | 未生成 |
| Git LFS | 未設定 |
