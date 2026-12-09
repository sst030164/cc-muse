# cc-muse

Blender と Unity を組み合わせた開発プロジェクトです。

## プロジェクトの目的

Blender（Python / bpy）で 3D モデルを生成・加工し、FBX 形式で Unity（C#）へ連携して WebGL としてビルドするパイプラインを、
GUI に依存しないヘッドレス・バッチ実行で構築することを目的とします。

## 各環境の役割

| 環境 | 役割 |
| --- | --- |
| Claude Code on the web | ソースコードの開発（作業用ブランチでの実装・Pull Request 作成） |
| GitHub | ソースコードの管理・レビュー（`sst030164/cc-muse`） |
| Muse | Linux 実行環境。GitHub からソースを取得（Read-only）し、Blender / Unity をバッチ実行 |
| ユーザーの PC（Windows） | WebGL 成果物の表示確認（Chrome） |

## ディレクトリ構成

```
.
├── blender/
│   ├── scripts/        # Blender 用 Python（bpy）スクリプト
│   │   └── create_sample_house.py  # 動作確認用サンプル（ローポリの家）
│   └── models/         # Blender モデル関連ファイル
├── unity/              # Unity プロジェクト（リポジトリには未作成）
├── scripts/            # 環境構築・実行用の Bash スクリプト
│   └── run_blender_sample.sh       # サンプルの実行スクリプト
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
   - Blender: `/home/hatch/bin/blender --background ...` で 3D モデルを生成し、FBX を出力する。
   - Unity: `/home/hatch/bin/unity-run -batchmode -nographics -quit -projectPath ... -logFile ... -executeMethod ...` で
     FBX の取り込み・シーン構築・WebGL ビルドを行う（Unity Editor は必ず `unity-run` 経由で実行する）。
   - 生成物は `/home/hatch/workspace/output/cc-muse/`、ログは `/home/hatch/workspace/logs/cc-muse/` に出力する。
   - Blender と Unity の高負荷処理は並列実行しない。
6. WebGL 成果物を Muse 上で ZIP 化してダウンロードし、Windows PC で展開して確認する。

   ```
   python -m http.server 8000 --bind 127.0.0.1
   ```

   展開先のフォルダで上記を実行し、Chrome で http://localhost:8000/ を開く。
   Muse は外部から接続できないため、Muse 上でサーバーを起動して確認することはできません。
7. 実行結果を確認し、必要に応じて 1. に戻る。

## Blender サンプル（動作確認用）

Blender のヘッドレス実行と、Claude Code → GitHub → Muse の開発・実行フローを確認するためのサンプルです。
Blender Python API（bpy）だけでシンプルなローポリの家（本体・三角屋根・ドア・窓・地面）を生成し、
マテリアル（色）・カメラ・ライトを設定して、3 種類のファイルを出力します。
外部の 3D モデル・テクスチャ・追加 Python パッケージには依存しません。

### 実行方法（Muse）

```bash
cd /home/hatch/workspace/repositories/cc-muse && git pull
```

```bash
/home/hatch/workspace/repositories/cc-muse/scripts/run_blender_sample.sh
```

スクリプトはどのカレントディレクトリからでも実行できます。実行内容は以下のとおりです。

1. Blender 実行ファイル（`/home/hatch/bin/blender`）の存在を確認
2. 実行前のメモリ状況（`free -h`、MemAvailable）を表示。600 MiB 未満の場合は警告
3. 出力先・ログディレクトリを作成
4. Blender をバックグラウンドモード（`--background --factory-startup`）で実行し、ログを保存
5. 3 種類の出力ファイルの存在・ファイルサイズ・今回の実行で更新されたことを確認

成功時は終了コード 0、Blender・Python のエラーや出力ファイルの不備がある場合は 1 を返します。

| オプション | 環境変数 | デフォルト |
| --- | --- | --- |
| `--output-dir DIR` | `OUTPUT_DIR` | `/home/hatch/workspace/output/cc-muse/blender/sample-house/` |
| `--log-dir DIR` | `LOG_DIR` | `/home/hatch/workspace/logs/cc-muse/blender/` |
| `--blender PATH` | `BLENDER_BIN` | `/home/hatch/bin/blender` |

ログは `sample_house_<日時>_<PID>.log` という名前で保存されます。

Blender を直接実行する場合は以下のとおりです（`--` 以降がスクリプトの引数です）。

```bash
/home/hatch/bin/blender --background --factory-startup --python-exit-code 1 --python /home/hatch/workspace/repositories/cc-muse/blender/scripts/create_sample_house.py -- --output-dir /home/hatch/workspace/output/cc-muse/blender/sample-house
```

### 出力ファイル

| ファイル | 内容 |
| --- | --- |
| `sample_house.blend` | Blender シーン一式（家・地面・マテリアル・カメラ・ライト・レンダリング設定） |
| `sample_house.fbx` | Unity 取り込み用。家と地面のメッシュ・マテリアルのみ（カメラ・ライトは含まない） |
| `sample_house.png` | レンダリング画像（256×256） |

FBX は Unity へのインポートを想定して以下の設定で書き出します。

- 単位: 1 Blender Unit = 1 m（Unity の 1 unit = 1 m）
- 座標軸: Up = Y、Forward = -Z（Unity の Y-up に合わせる）
- スケール: Apply Scalings = FBX Units Scale（Unity でスケール 1 になる）
- Apply Transform（軸変換をメッシュに適用）を有効にし、Unity 側でルートに -90° の回転が付かないようにする
- 各パーツは個別のメッシュオブジェクト（`Ground`、`House_Body`、`House_Roof`、`House_Door`、`House_Window_*`）

### レンダリング設定

Muse のメモリ制約を考慮し、以下の軽量な設定にしています。GUI・GPU・Vulkan は使用しません。

| 項目 | 設定 |
| --- | --- |
| エンジン | Cycles |
| デバイス | CPU |
| 解像度 | 256×256 |
| サンプル数 | 4 |
| スレッド数 | 2 |
| デノイズ | 無効 |

生成物とログはリポジトリ外（`/home/hatch/workspace/` 配下）に出力され、Git 管理しません。

## 実行環境

Muse の OS・ハードウェア・ストレージ・ディレクトリ配置、Blender・Unity の詳細、WebGL ビルド設定、
Unity ライセンス運用などは [docs/environment.md](docs/environment.md) を参照してください。

| 項目 | 内容 |
| --- | --- |
| Blender | 4.5.17 LTS（`/home/hatch/bin/blender`、内蔵 Python 3.11.15、CPU レンダリング） |
| Unity | 6000.3.10f1 / Unity 6.3 LTS（`/home/hatch/bin/unity-run` 経由で実行、WebGL Build Support 導入済み） |
| Unity CLI | 1.3.0（`/home/hatch/bin/unity-cli`、ライセンス認証に使用） |

## 現在の環境構築状況

| 項目 | 状況 |
| --- | --- |
| リポジトリ初期構成 | 完了 |
| Muse からの git clone / pull | 動作確認済み |
| Blender | 4.5.17 LTS 導入済み（ヘッドレス実行、bpy によるモデル生成、BLEND・FBX・PNG 出力を検証済み。VM 交換後の動作は未検証） |
| Blender サンプル（家） | Muse で実行確認済み |
| Unity | 6000.3.10f1 導入済み（batchmode 実行、Package Manager、WebGL ビルドを検証済み） |
| Unity ライセンス | Unity Personal 認証済み（VM 交換時は再認証が必要） |
| Blender → Unity 連携（FBX） | 検証済み（メッシュ 7 個・マテリアル 5 種類が一致、座標系・スケール正常） |
| WebGL ビルド・表示 | 検証済み（Windows PC の Chrome で表示を確認） |
| Unity プロジェクト | Muse のテスト用プロジェクト（`/home/hatch/workspace/tests/cc-muse/`）で検証済み。リポジトリには未作成 |
| Git LFS | 未設定 |
