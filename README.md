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
├── unity/              # Unity プロジェクト（詳細は「Unity プロジェクト」を参照）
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

## Unity プロジェクト

`unity/` が Unity プロジェクトのルートです（Unity 6000.3.10f1 / Unity 6.3 LTS、Built-in Render Pipeline）。
GUI 操作を前提とせず、Editor スクリプトを `-executeMethod` で呼び出して処理します。

### ディレクトリ構成

```
unity/
├── Assets/
│   ├── Editor/
│   │   └── SampleHouseBuilder.cs    # FBX 取り込み・サンプルシーン生成（Editor スクリプト）
│   ├── Models/                      # FBX の配置先（FBX は実行時にコピーされる。Git 管理外）
│   └── Scenes/                      # シーンの保存先（SampleHouse.unity は実行時に生成される。Git 管理外）
├── Packages/
│   └── manifest.json                # パッケージ設定（必要最小限の組み込みモジュールのみ）
└── ProjectSettings/
    └── ProjectVersion.txt           # Unity バージョン（6000.3.10f1）
```

`Assets/` 配下のフォルダとソースには、GUID を固定した `.meta` ファイルを同梱しています。

Unity Editor による自動生成が必要なファイル（リポジトリには含めていません）:

| ファイル | 内容 |
| --- | --- |
| `ProjectSettings/*.asset` | プロジェクト設定一式。初回起動時に既定値で生成される（Built-in Render Pipeline、テキスト形式シリアライズ、`.meta` 表示が既定） |
| `ProjectSettings/ProjectVersion.txt` の `m_EditorVersionWithRevision` 行 | リビジョン付きのバージョン。初回起動時に追記される |
| `Packages/packages-lock.json` | パッケージの解決結果 |
| `Library/`、`Temp/`、`Logs/`、`UserSettings/` | キャッシュ・一時ファイル（Git 管理外） |

`ProjectSettings/*.asset` と `Packages/packages-lock.json` は Git 管理対象とする予定です。
Muse は GitHub に対して Read-only のため、Muse で生成された内容を Claude Code 側でコミットします。

### SampleHouseBuilder.cs の役割

Blender で生成した `sample_house.fbx` を取り込み、サンプルシーンを自動生成します。
呼び出し名は `SampleHouseBuilder.Run`（`-executeMethod` で指定）です。

1. コマンドライン引数（または環境変数）から FBX の入力パスを受け取り、存在を確認する
2. FBX を `Assets/Models/sample_house.fbx` に上書きコピーし、AssetDatabase でインポートする
   （インポート設定はスクリプト内の `SampleHouseModelPostprocessor` で毎回適用: スケール 1、軸変換なし、メッシュ・マテリアルのみ）
3. メッシュ数・メッシュ名・頂点数・三角形数・Bounds、マテリアル数・マテリアル名・色をログに出力する
4. 空の新規シーンを作成し、モデル（`SampleHouse`）を原点に配置する
5. モデルの Bounds から、入口（Door）側の斜め上にカメラ（`Main Camera`）を自動配置する
6. Directional Light（`Directional Light`）を配置する
7. `Assets/Scenes/SampleHouse.unity` として保存する
8. 保存したシーンを再読み込みし、オブジェクトの重複、FBX への参照、メッシュ・マテリアルの参照切れ、
   メッシュ名・マテリアル数の一致、シーン内の GUID 参照の解決を検証する

ログはすべて `[SampleHouseBuilder]` で始まり、エラーは `[SampleHouseBuilder] ERROR:` で始まります。

繰り返し実行しても、シーンは毎回空のシーンから作り直して上書き保存するため、モデル・カメラ・ライトは重複しません。

### FBX 入力パスの指定方法

| 方法 | 指定例 |
| --- | --- |
| コマンドライン引数（優先） | `-sampleHouseFbx /home/hatch/workspace/output/cc-muse/blender/sample-house/sample_house.fbx` |
| 環境変数 | `SAMPLE_HOUSE_FBX=/home/hatch/workspace/output/cc-muse/blender/sample-house/sample_house.fbx` |

絶対パスで指定してください（`~` は展開されません）。

### Muse でのバッチ実行コマンド例

Unity Editor は必ず `/home/hatch/bin/unity-run` 経由で実行します。Blender と同時に実行しないでください。

```bash
free -h
```

```bash
mkdir -p /home/hatch/workspace/logs/cc-muse/unity
```

```bash
/home/hatch/bin/unity-run -batchmode -nographics -quit \
  -projectPath /home/hatch/workspace/repositories/cc-muse/unity \
  -logFile /home/hatch/workspace/logs/cc-muse/unity/sample_house_builder.log \
  -executeMethod SampleHouseBuilder.Run \
  -sampleHouseFbx /home/hatch/workspace/output/cc-muse/blender/sample-house/sample_house.fbx; echo "exit code: $?"
```

```bash
grep '\[SampleHouseBuilder\]' /home/hatch/workspace/logs/cc-muse/unity/sample_house_builder.log
```

終了コード:

| コード | 意味 |
| --- | --- |
| 0 | 成功 |
| 1 | 想定外のエラー（スクリプトのコンパイルエラーなどで Unity 自体がエラー終了した場合も 1 になることがある） |
| 2 | FBX の入力パスが未指定、または拡張子が `.fbx` ではない |
| 3 | FBX ファイルが存在しない |
| 4 | FBX のインポートに失敗した |
| 5 | FBX にメッシュが存在しない |
| 6 | シーンの保存に失敗した |
| 7 | 保存したシーンの再読み込み・参照の検証に失敗した |
| 198 | Unity のライセンスが無効（VM 交換後など。docs/environment.md を参照） |

### 生成されるシーン

`unity/Assets/Scenes/SampleHouse.unity`

| ルートオブジェクト | 内容 |
| --- | --- |
| `SampleHouse` | `Assets/Models/sample_house.fbx` のインスタンス（原点、スケール 1） |
| `Main Camera` | Bounds 全体が収まる距離に自動配置（縦画角 40°、16:9 想定） |
| `Directional Light` | 回転 (50, -30, 0)、ソフトシャドウ |

### Git 管理対象と対象外

| Git 管理対象 | Git 管理対象外 |
| --- | --- |
| C# ソースコード（`Assets/Editor/*.cs`） | `Library/`、`Temp/`、`Logs/`、`obj/`、`UserSettings/` |
| ソース資産・フォルダの `.meta`（`Editor.meta`、`Models.meta`、`Scenes.meta`、`SampleHouseBuilder.cs.meta`） | ビルド成果物（`Build/`、`Builds/`） |
| プロジェクト設定（`ProjectSettings/`） | 実行時にコピーされる FBX（`Assets/Models/*.fbx`）とその `.meta` |
| パッケージ設定（`Packages/manifest.json`、`packages-lock.json`） | 実行時に生成されるシーン（`Assets/Scenes/SampleHouse.unity`）とその `.meta` |
| | Unity のライセンスファイル（`*.ulf`、`*.alf`）、認証情報 |

生成資産の `.meta` を Git 管理しないため、`.meta` が失われると FBX の GUID が変わります。
ただしシーンは毎回その時点の FBX を参照して作り直し、インポート設定もコードで毎回適用するため、参照切れや設定の喪失は起きません。

### 検証状況

Claude Code 側で実施した検証:

| 項目 | 結果 |
| --- | --- |
| C# の構文チェック（.NET SDK 8 / C# 9 でコンパイルし、構文エラーがないことを確認） | 構文エラーなし。Unity の参照アセンブリがないため、Unity API の型・メソッドの解決は未確認 |
| `.gitignore` の判定（`git check-ignore`） | 生成 FBX・生成シーンとその `.meta`、`Library` 等、`*.ulf` が除外され、ソースとフォルダの `.meta` が除外されないことを確認 |

Unity Editor での実行は行っていないため、コンパイルと動作は未確認です。

Muse 側で実施が必要な検証:

1. Unity Editor でプロジェクトが開けること（初回のプロジェクト初期化）と、`SampleHouseBuilder.cs` がコンパイルできること
2. 上記コマンドが終了コード 0 で終了し、ログにメッシュ 7 個・マテリアル 5 種類・Bounds・カメラ位置が出力されること
3. 2 回目の実行も終了コード 0 で、再読み込み検証でオブジェクトの重複がないこと
4. FBX のパスを未指定・存在しないパスにした場合に、それぞれ終了コード 2・3 になること
5. 実行後の `git status` で、生成 FBX・生成シーン・`Library/` などが表示されないこと
6. Unity が生成した `ProjectSettings/*.asset`、`Packages/packages-lock.json`、`ProjectVersion.txt` の差分を確認すること
   （Git 管理に追加するため、内容を Claude Code 側に共有する。共有後、Muse の作業ツリーの変更は `git stash` などで退避してから `git pull` する）
7. ピークメモリと処理時間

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
| Unity プロジェクト（リポジトリ） | `unity/` に雛形と `SampleHouseBuilder.cs` を作成済み（Unity Editor でのコンパイル・実行は未検証） |
| Unity テスト用プロジェクト（Muse） | `/home/hatch/workspace/tests/cc-muse/` で FBX 連携・WebGL ビルドを検証済み |
| Git LFS | 未設定 |
