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
│   ├── run_blender_sample.sh       # サンプルの実行スクリプト
│   ├── run_pipeline.sh             # Blender → Unity → WebGL → ZIP の一括実行
│   ├── restore_environment.sh      # VM 交換後の環境確認・Unity ライセンス判定
│   ├── restore_unity_license.sh    # Unity ライセンス復旧（準備・サインイン・有効化・後片付け・確認）
│   ├── lib/                        # 共通処理（license_supervisor.py: 復旧セッションの監視プロセス）
│   └── tests/                      # スタブテスト・M0 事前検証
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
│   │   ├── SampleHouseBuilder.cs    # FBX 取り込み・サンプルシーン生成（Editor スクリプト）
│   │   └── WebGLBuilder.cs          # サンプルシーンの WebGL ビルド（Editor スクリプト）
│   ├── Models/                      # FBX の配置先（FBX は実行時にコピーされる。Git 管理外）
│   └── Scenes/                      # シーンの保存先（SampleHouse.unity は実行時に生成される。Git 管理外）
├── Packages/
│   ├── manifest.json                # パッケージ設定（必要最小限の組み込みモジュールのみ）
│   └── packages-lock.json           # パッケージの解決結果（Unity が生成）
└── ProjectSettings/
    ├── ProjectVersion.txt           # Unity バージョン（6000.3.10f1、リビジョン e35f0c77bd8e）
    ├── ProjectSettings.asset など    # プロジェクト設定一式（Unity が生成）
    └── SceneTemplateSettings.json   # シーンテンプレート設定（Unity が生成）
```

`Assets/` 配下のフォルダとソースには、GUID を固定した `.meta` ファイルを同梱しています。

Unity Editor が生成したファイルの扱い:

| ファイル | 扱い |
| --- | --- |
| `ProjectSettings/*.asset`（19 ファイル）、`ProjectSettings/SceneTemplateSettings.json` | Git 管理済み。Muse の検証用コピーで Unity Editor 6000.3.10f1 が生成したもの（Built-in Render Pipeline、テキスト形式シリアライズ、Visible Meta Files）。`ProjectSettings.asset` の `productName` は `cc-muse` に変更済み |
| `ProjectSettings/ProjectVersion.txt` の `m_EditorVersionWithRevision` 行 | Git 管理済み（`6000.3.10f1 (e35f0c77bd8e)`） |
| `Packages/packages-lock.json` | Git 管理済み（組み込みモジュール 3 つのみ） |
| `Library/`、`Temp/`、`Logs/`、`obj/`、`UserSettings/` | Git 管理対象外（キャッシュ・一時ファイル・ユーザー設定） |

Unity が設定ファイルを新たに生成・更新した場合は、Muse の検証用コピーで差分を確認し、Claude Code 側でコミットします（「Muse で生成された設定ファイルを Git に反映する手順」を参照）。

### SampleHouseBuilder.cs の役割

Blender で生成した `sample_house.fbx` を取り込み、サンプルシーンを自動生成します。
呼び出し名は `SampleHouseBuilder.Run`（`-executeMethod` で指定）です。

1. コマンドライン引数（または環境変数）から FBX の入力パスを受け取り、存在を確認する
2. FBX を `Assets/Models/sample_house.fbx` に上書きコピーし、AssetDatabase でインポートする
   （インポート設定はスクリプト内の `SampleHouseModelPostprocessor` で毎回適用: スケール 1、軸変換なし、
   マテリアルは Unity 既定の Material Description 方式で FBX 内に埋め込み、カメラ・ライト・アニメーション・コライダーは取り込まない）。
   上書きコピー前後の FBX の GUID をログに出力し、再実行時に GUID が維持されたかを確認できる
3. メッシュ数・メッシュ名・頂点数・三角形数・Bounds、マテリアル数・マテリアル名・色をログに出力する
4. 空の新規シーンを作成し、モデル（`SampleHouse`）を原点に配置する
5. モデルの Bounds から、入口（Door）側の斜め上にカメラ（`Main Camera`）を自動配置する
6. Directional Light（`Directional Light`）を配置する
7. `Assets/Scenes/SampleHouse.unity` として保存する
8. 保存したシーンを再読み込みし、Unity の標準 API で以下を検証する（シーンファイルの YAML は解析しない）
   - ルートオブジェクトがモデル・カメラ・ライトの 3 つだけで、重複がないこと
   - モデルが `Assets/Models/sample_house.fbx` の Prefab インスタンスとして接続されていること（Missing Prefab でないこと）
   - FBX の GUID がインポート時から変わっていないこと
   - すべての MeshFilter がメッシュを持ち、そのメッシュが FBX 内のアセットであること。メッシュ名がインポート時と一致すること
   - Renderer のマテリアルスロットに空きがなく、シェーダーが有効で、マテリアル数がインポート時と一致すること
   - Missing Script のコンポーネントがないこと
   - シーンの依存アセット（`AssetDatabase.GetDependencies`）に FBX が含まれていること

ログはすべて `[SampleHouseBuilder]` で始まり、エラーは `[SampleHouseBuilder] ERROR:` で始まります。

繰り返し実行しても、シーンは毎回空のシーンから作り直して上書き保存するため、モデル・カメラ・ライトは重複しません。

### FBX 入力パスの指定方法

| 方法 | 指定例 |
| --- | --- |
| コマンドライン引数（優先） | `-sampleHouseFbx /home/hatch/workspace/output/cc-muse/blender/sample-house/sample_house.fbx` |
| 環境変数 | `SAMPLE_HOUSE_FBX=/home/hatch/workspace/output/cc-muse/blender/sample-house/sample_house.fbx` |

絶対パスで指定してください（`~` は展開されません）。

### Muse での実行方法（検証用コピー）

Muse では、GitHub から取得したリポジトリ内の `unity/` を直接 Unity で開きません。
検証用コピー（`/home/hatch/workspace/tests/cc-muse/unity-repo-test/`）を作って実行します。

- Git 管理中の作業ツリーを、Unity が生成するキャッシュ（`Library/` など）や設定ファイルの書き換えで汚さないため
- Unity が新たに生成・更新した `ProjectSettings` や `packages-lock.json` を、リポジトリの内容と比較して確認できるようにするため
- 同じプロジェクトで 2 回実行し、再実行時に重複が起きないことを確認するため

Unity Editor は必ず `/home/hatch/bin/unity-run` 経由で実行します。Blender と同時に実行しないでください。
以下のコマンドは、同じシェルで上から順に実行してください。

#### 1. 変数の設定とリポジトリの更新

```bash
REPO=/home/hatch/workspace/repositories/cc-muse; TEST=/home/hatch/workspace/tests/cc-muse/unity-repo-test; LOG_DIR=/home/hatch/workspace/logs/cc-muse/unity; FBX=/home/hatch/workspace/output/cc-muse/blender/sample-house/sample_house.fbx
```

```bash
git -C "$REPO" pull && git -C "$REPO" status --short
```

`git status --short` が何も表示しない（作業ツリーがクリーンである）ことを確認します。

#### 2. 検証用コピーの作成

既存の検証用コピーがあれば削除し、`unity/` の Git 管理対象ファイルだけを取り出します。
`git archive` はコミット済みのファイルだけを出力するため、`Library/`、`Temp/`、`Logs/` などのキャッシュや、
生成された FBX・シーンはコピーされません。

```bash
rm -rf /home/hatch/workspace/tests/cc-muse/unity-repo-test
```

```bash
mkdir -p "$TEST" "$LOG_DIR" && git -C "$REPO" archive --format=tar HEAD:unity | tar -x -C "$TEST" && ls -A "$TEST"
```

`Assets`、`Packages`、`ProjectSettings` だけが表示されることを確認します。

#### 3. 1 回目の実行

```bash
free -h
```

```bash
/home/hatch/bin/unity-run -batchmode -nographics -quit \
  -projectPath "$TEST" \
  -logFile "$LOG_DIR/sample_house_builder_run1.log" \
  -executeMethod SampleHouseBuilder.Run \
  -sampleHouseFbx "$FBX"; echo "exit code: $?"
```

```bash
grep '\[SampleHouseBuilder\]' "$LOG_DIR/sample_house_builder_run1.log"
```

#### 4. 2 回目の実行（同じ検証用コピーで再実行）

```bash
/home/hatch/bin/unity-run -batchmode -nographics -quit \
  -projectPath "$TEST" \
  -logFile "$LOG_DIR/sample_house_builder_run2.log" \
  -executeMethod SampleHouseBuilder.Run \
  -sampleHouseFbx "$FBX"; echo "exit code: $?"
```

```bash
grep '\[SampleHouseBuilder\]' "$LOG_DIR/sample_house_builder_run2.log"
```

ログに `FBX の GUID: 前回から維持されています` と `再読み込み検証 OK` が出力されることを確認します。

#### 5. 異常系の確認

FBX のパスを指定しない場合（終了コード 2）:

```bash
/home/hatch/bin/unity-run -batchmode -nographics -quit -projectPath "$TEST" -logFile "$LOG_DIR/sample_house_builder_noarg.log" -executeMethod SampleHouseBuilder.Run; echo "exit code: $?"
```

存在しないパスを指定した場合（終了コード 3）:

```bash
/home/hatch/bin/unity-run -batchmode -nographics -quit -projectPath "$TEST" -logFile "$LOG_DIR/sample_house_builder_notfound.log" -executeMethod SampleHouseBuilder.Run -sampleHouseFbx /home/hatch/workspace/output/cc-muse/not_exist.fbx; echo "exit code: $?"
```

#### 6. Unity が生成したファイルの確認

リポジトリにないファイル（`>` の行）を一覧表示します。キャッシュ類は除外しています。

```bash
diff <(git -C "$REPO" ls-tree -r --name-only HEAD:unity | sort) <(cd "$TEST" && find . -type f -not -path './Library/*' -not -path './Temp/*' -not -path './Logs/*' -not -path './UserSettings/*' | sed 's#^\./##' | sort)
```

リポジトリにあるファイルのうち、Unity が書き換えたものを確認します。

```bash
for f in ProjectSettings/ProjectVersion.txt Packages/manifest.json; do echo "== $f"; diff <(git -C "$REPO" show "HEAD:unity/$f") "$TEST/$f"; done
```

最後に、リポジトリの作業ツリーが汚れていないことを確認します（何も表示されなければ OK）。

```bash
git -C "$REPO" status --short
```

#### 終了コード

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

`Assets/Scenes/SampleHouse.unity`（検証用コピー内に生成されます）

| ルートオブジェクト | 内容 |
| --- | --- |
| `SampleHouse` | `Assets/Models/sample_house.fbx` のインスタンス（原点、スケール 1） |
| `Main Camera` | Bounds 全体が収まる距離に自動配置（縦画角 40°、16:9 想定） |
| `Directional Light` | 回転 (50, -30, 0)、ソフトシャドウ |

### WebGL ビルド（WebGLBuilder.cs）

> `WebGLBuilder.cs` は 2026-12-09 に Muse の Unity 6000.3.10f1 でコンパイルし、`scripts/run_pipeline.sh` 経由の WebGL ビルドに成功しています（「WebGL ビルドの検証状況」を参照）。

#### 役割

`SampleHouseBuilder.Run` が生成したシーン `Assets/Scenes/SampleHouse.unity` を、`BuildPipeline.BuildPlayer` で WebGL としてビルドします。
呼び出し名は `WebGLBuilder.Run`（`-executeMethod` で指定）です。

1. 出力先を決める（`-webglOutput <絶対パス>`、省略時は既定の出力先）
2. シーンが存在し、Unity で開けることを確認する（シーンは Git 管理していないため、実行時に確認する）
3. WebGL Build Support が利用できることを確認し、必要ならビルドターゲットを WebGL に切り替える
4. WebGL 設定を API（`PlayerSettings.WebGL`）で適用し、出力先と同じ親ディレクトリの一時ディレクトリにビルドする。
   ビルド後、WebGL 設定は元の値に戻す（`ProjectSettings` を書き換えたままにしない）
5. BuildReport の result・処理時間・エラー件数・警告件数・サイズと、エラーメッセージをログに出力する
6. 必要な成果物（`index.html`、`Build/*.loader.js`・`*.framework.js`・`*.data`・`*.wasm`）が揃っていることを確認する
7. 既存の成果物を退避してから新しい成果物を配置し、配置に成功したら退避したものを削除する
8. 一時ディレクトリを削除する（成功・失敗にかかわらず）

ログはすべて `[WebGLBuilder]` で始まり、エラーは `[WebGLBuilder] ERROR:` で始まります。

#### 事前条件

- Unity Editor 6000.3.10f1 に WebGL Build Support が導入されていること（導入済み。docs/environment.md を参照）
- Unity のライセンスが有効であること（VM 交換後は再認証が必要。無効な場合は終了コード 198）
- 同じプロジェクト（検証用コピー）で、先に `SampleHouseBuilder.Run` を実行してシーンを生成していること
- Blender や他の Unity 処理と並列実行しないこと。ビルド中はメモリを監視すること
  （本リポジトリのプロジェクトでのビルド実績: 287 秒、ピークメモリ 1,465 MiB（子プロセス込み）、最小 MemAvailable 198 MiB。
  過去のテスト用プロジェクトでは約 422 秒・約 964 MiB）

#### 実行順序

1. Blender で `sample_house.fbx` を生成する（`scripts/run_blender_sample.sh`）
2. `SampleHouseBuilder.Run` でシーンを生成する（「Muse での実行方法（検証用コピー）」の手順 1〜3）
3. 同じ検証用コピーで `WebGLBuilder.Run` を実行する

#### バッチ実行コマンド例（Muse）

```bash
TEST=/home/hatch/workspace/tests/cc-muse/unity-repo-test; LOG_DIR=/home/hatch/workspace/logs/cc-muse/unity
```

```bash
free -h
```

```bash
/home/hatch/bin/unity-run -batchmode -nographics -quit \
  -projectPath "$TEST" \
  -buildTarget WebGL \
  -logFile "$LOG_DIR/webgl_build.log" \
  -executeMethod WebGLBuilder.Run \
  -webglOutput /home/hatch/workspace/output/cc-muse/unity/sample-house-webgl; echo "exit code: $?"
```

```bash
grep '\[WebGLBuilder\]' "$LOG_DIR/webgl_build.log"
```

`-buildTarget WebGL` を付けると、起動時に WebGL へ切り替えます。付けない場合は、スクリプト内で `EditorUserBuildSettings.SwitchActiveBuildTarget` により切り替えます。
`-webglOutput` を省略すると、既定の出力先に出力します。

#### WebGL ビルドの設定

過去に Muse のテスト用プロジェクトで成功した設定を基本とします。

| 項目 | 設定 | 設定方法 |
| --- | --- | --- |
| Unity | 6000.3.10f1 | `ProjectSettings/ProjectVersion.txt` |
| BuildTarget | WebGL | `BuildPlayerOptions.target` / `targetGroup` |
| シーン | `Assets/Scenes/SampleHouse.unity` のみ | `BuildPlayerOptions.scenes` |
| threadsSupport | false | `PlayerSettings.WebGL.threadsSupport` |
| 圧縮 | Disabled | `PlayerSettings.WebGL.compressionFormat` |
| decompressionFallback | false | `PlayerSettings.WebGL.decompressionFallback` |
| linkerTarget | Wasm | `PlayerSettings.WebGL.linkerTarget` |
| Development Build | 無効 | `BuildOptions.None`（`Development` を指定しない） |
| Profiler | 無効 | `BuildOptions.None`（`ConnectWithProfiler` を指定しない） |
| Render Pipeline | Built-in | `ProjectSettings/GraphicsSettings.asset`（変更しない） |

リポジトリの `ProjectSettings.asset` の圧縮設定は Unity の既定値（Gzip）のままです。ビルド時だけ API で Disabled に変更し、ビルド後に元に戻します。

#### 成果物の出力先

| 項目 | パス |
| --- | --- |
| 既定の出力先 | `/home/hatch/workspace/output/cc-muse/unity/sample-house-webgl/` |
| 一時ディレクトリ（ビルド中のみ） | `/home/hatch/workspace/output/cc-muse/unity/.sample-house-webgl.staging/` |
| 退避ディレクトリ（入れ替え中のみ） | `/home/hatch/workspace/output/cc-muse/unity/.sample-house-webgl.previous/` |

- 出力先は `-webglOutput` で変更できます（絶対パスのみ。Unity プロジェクトの内部、ルートディレクトリ、`.` で始まるフォルダ名は指定できません）。
- 成果物のファイル名は出力先のフォルダ名から決まります（例: `Build/sample-house-webgl.loader.js`）。
- 一時ディレクトリと退避ディレクトリは名前が固定で、毎回作り直し・削除されるため、残骸は増えません。

失敗時・再実行時の後処理:

| 状況 | 動作 | 終了コード |
| --- | --- | --- |
| ビルド失敗（BuildReport が Succeeded 以外） | 一時ディレクトリを削除。既存の成果物は変更しない | 24 |
| `BuildPipeline.BuildPlayer` が例外を送出 | 同上 | 24 |
| 成果物の検証失敗 | 同上 | 25 |
| 新しい成果物の配置失敗 | 退避した以前の成果物を出力先に戻し、一時ディレクトリを削除 | 26 |
| 配置後、退避した以前の成果物の削除だけ失敗 | 警告のみ。新しい成果物は保持し、退避ディレクトリは次回の実行開始時に削除 | 0 |
| 前回の一時ディレクトリが残っている | 実行開始時に削除してからビルド | － |
| 前回の退避ディレクトリが残っていて、出力先もある | 実行開始時に退避ディレクトリを削除してからビルド | － |
| 前回の退避ディレクトリだけが残っている（入れ替え途中で中断） | 実行開始時に退避ディレクトリを出力先に戻してからビルド | － |
| 前回の一時・退避ディレクトリを削除できない、またはその位置にファイルやシンボリックリンクがある | ビルドせずに終了。既存の成果物は変更しない（内容を確認して手動で削除する） | 26 |

- WebGL 設定は、ビルドの成功・失敗・例外にかかわらず元の値に戻します。
- 後片付け（一時ディレクトリの削除、WebGL 設定の復元）に失敗した場合は警告をログに出し、元のエラーと終了コードを優先します。
- 削除するのは、出力先と同じ親ディレクトリにある `.<出力先名>.staging` と `.<出力先名>.previous` だけです。
  出力先そのものや、それ以外のディレクトリは削除しません。シンボリックリンクも削除しません。

成果物の確認は、これまでどおり ZIP 化して Windows PC のローカル HTTP サーバーで行います（docs/environment.md の「成果物の確認方法」を参照）。

#### 終了コード

SampleHouseBuilder の終了コード（2〜7）と区別するため、20 番台を使います。

| コード | 意味 |
| --- | --- |
| 0 | 成功 |
| 1 | 想定外のエラー（スクリプトのコンパイルエラーなどで Unity 自体がエラー終了した場合も 1 になることがある） |
| 2 | 引数が不正（`-webglOutput` の値がない、相対パス、プロジェクト内やルートを指している など） |
| 20 | シーン `Assets/Scenes/SampleHouse.unity` が存在しない（先に `SampleHouseBuilder.Run` を実行する） |
| 21 | シーンを Unity で読み込めない |
| 22 | WebGL Build Support が利用できない |
| 23 | ビルドターゲットを WebGL に切り替えられない |
| 24 | ビルドが失敗した（BuildReport の result が Succeeded 以外） |
| 25 | 必要な成果物が存在しない、または空 |
| 26 | 出力先の準備（前回の残骸の処理）、または成果物の配置（既存成果物との入れ替え）に失敗した |
| 198 | Unity のライセンスが無効（VM 交換後など。docs/environment.md を参照） |

#### WebGL ビルドの検証状況

Claude Code 側で実施した検証（Unity Editor では未実行）:

| 項目 | 結果 |
| --- | --- |
| 使用している Unity API のシグネチャを手書きのスタブで再現したうえでのコンパイル（.NET SDK 8 / C# 9） | `SampleHouseBuilder.cs` と合わせてエラー・警告なし。実際の Unity 6000.3.10f1 の API との一致は未確認 |
| ビルド後処理（.NET 上で単体実行。`BuildPipeline.BuildPlayer` をスタブで置き換え、権限のないユーザーで実行してファイル操作の失敗を再現） | 成功（初回・入れ替え）、`BuildPlayer` の例外、ビルド失敗、成果物の検証失敗、配置失敗、退避ディレクトリの削除失敗、前回の一時・退避ディレクトリの残存、管理対象外のパスやシンボリックリンクを削除しないこと、の 10 シナリオ・47 項目すべて期待どおり。WebGL 設定が成功・失敗・例外のいずれでも元に戻ることも確認 |

Muse で実施した検証（2026-12-09、`scripts/run_pipeline.sh` による一気通貫実行。詳細は「Muse での検証結果（STEP 7-5）」を参照）:

| 項目 | 結果 |
| --- | --- |
| Unity 6000.3.10f1 での `WebGLBuilder.cs` のコンパイル | 成功 |
| `SampleHouseBuilder.Run` の後の `WebGLBuilder.Run` | 終了コード 0、BuildReport: Succeeded、エラー 0 件、警告 0 件 |
| ビルド本体の処理時間（BuildReport） | 268.1 秒（Unity の起動・終了を含むステップ全体では 287 秒） |
| ピークメモリ（子プロセス込み） | 1,465 MiB（最小 MemAvailable 198 MiB、最大スワップ使用量 497 MiB） |
| 成果物サイズ | 12.52 MB |
| 必要な成果物（`index.html` と `Build/` の 4 ファイル） | 揃っていることを確認 |
| WebGL 設定（`PlayerSettings.WebGL`）の復元 | ビルド後に元の値へ戻っていることを確認 |
| 一時ディレクトリ・退避ディレクトリ | 残存なし |

未検証の項目:

- 同じ出力先での 2 回目の実行（既存の成果物の入れ替え）を、Muse 上で今回の版のスクリプトから行うこと
- シーンがない状態で実行した場合に終了コード 20 になること（異常系）
- 今回のビルドで生成した成果物を Windows PC の Chrome で表示すること（以前のテスト用プロジェクトの成果物では表示を確認済み）

### Muse で生成された設定ファイルを Git に反映する手順

Muse は GitHub に対して Read-only のため、Muse で生成されたファイルは Claude Code 側でコミットします。

反映の対象:

| 対象 | 対象外 |
| --- | --- |
| `ProjectSettings/*.asset` | `Library/`、`Temp/`、`Logs/`、`UserSettings/` |
| `ProjectSettings/ProjectVersion.txt`（リビジョン行が追記された場合） | `Assets/Models/*.fbx`、`Assets/Scenes/SampleHouse.unity` とその `.meta` |
| `Packages/packages-lock.json` | ライセンスファイル・認証情報 |
| `Packages/manifest.json`（Unity が書き換えた場合） | |

1. Muse: 上記「6. Unity が生成したファイルの確認」の結果を記録し、対象のファイルを 1 つのアーカイブにまとめる。

   ```bash
   mkdir -p /home/hatch/workspace/output/cc-muse/unity && cd "$TEST" && tar -czf /home/hatch/workspace/output/cc-muse/unity/unity-generated-settings.tar.gz ProjectSettings Packages && tar -tzf /home/hatch/workspace/output/cc-muse/unity/unity-generated-settings.tar.gz
   ```

2. Muse: アーカイブ内に認証情報などが含まれていないことを確認し、ダウンロードリンクをユーザーに提供する。
3. ユーザー: アーカイブを Claude Code のセッションに渡す（ファイルのアップロード、またはファイル内容の貼り付け）。
4. Claude Code: main から作業ブランチを作成し、`unity/ProjectSettings/` と `unity/Packages/` に反映して、差分を確認のうえ Pull Request を作成する。
5. レビュー・マージ後、Muse: `git pull` し、検証用コピーを作り直して再実行する。
   「6. Unity が生成したファイルの確認」で、新たに生成されるファイルがほぼなくなることを確認する。

### Git 管理対象と対象外

| Git 管理対象 | Git 管理対象外 |
| --- | --- |
| C# ソースコード（`Assets/Editor/*.cs`） | `Library/`、`Temp/`、`Logs/`、`obj/`、`UserSettings/` |
| ソース資産・フォルダの `.meta`（`Editor.meta`、`Models.meta`、`Scenes.meta`、`SampleHouseBuilder.cs.meta`、`WebGLBuilder.cs.meta`） | ビルド成果物（`Build/`、`Builds/`） |
| プロジェクト設定（`ProjectSettings/`） | 実行時にコピーされる FBX（`Assets/Models/*.fbx`）とその `.meta` |
| パッケージ設定（`Packages/manifest.json`、`packages-lock.json`） | 実行時に生成されるシーン（`Assets/Scenes/SampleHouse.unity`）とその `.meta` |
| | Unity のライセンスファイル（`*.ulf`、`*.alf`）、認証情報 |

生成資産の `.meta` を Git 管理しないため、`.meta` が失われると FBX の GUID が変わります。
ただしシーンは毎回その時点の FBX を参照して作り直し、インポート設定もコードで毎回適用するため、参照切れや設定の喪失は起きません。

### 検証状況

Claude Code 側で実施した検証:

| 項目 | 結果 |
| --- | --- |
| C# の構文チェック（.NET SDK 8 / C# 9） | 構文エラーなし |
| 使用している Unity API のシグネチャを最小限のスタブで再現したうえでのコンパイル | エラー・警告なし（スタブは Unity のドキュメントに基づく手書きのため、実際の Unity 6000.3.10f1 の API との一致は未確認） |
| `.gitignore` の判定（`git check-ignore`） | 生成 FBX・生成シーンとその `.meta`、`Library` 等、`*.ulf` が除外され、ソースとフォルダの `.meta` が除外されないことを確認 |

Muse 側で実施した検証（2026-12-09、検証用コピー `/home/hatch/workspace/tests/cc-muse/unity-repo-test/`、Unity Editor 6000.3.10f1）:

正常系:

| 実行 | 終了コード | 処理時間 | ピークメモリ（子プロセス込み） | 備考 |
| --- | --- | --- | --- | --- |
| 1 回目 | 0 | 34 秒 | 383 MiB | Unity プロジェクトの初期化成功、C# コンパイルエラーなし |
| 2 回目（同じコピーで再実行） | 0 | 19 秒 | 266 MiB | FBX の GUID 維持、オブジェクトの重複なし |

共通結果:

- FBX インポート成功。メッシュ 7 個、マテリアル 5 種類（色は Blender の設定と一致）
- モデル全体の Bounds: center (0, 1.95, 0)、size (12, 3.9, 12)
- カメラと Directional Light の配置成功
- `Assets/Scenes/SampleHouse.unity` の保存と再読み込みに成功し、Prefab・メッシュ・マテリアルの参照切れなし

異常系:

| ケース | 終了コード | 処理時間 | ピークメモリ |
| --- | --- | --- | --- |
| FBX の入力パス未指定（環境変数も未設定） | 2 | 20 秒 | 238 MiB |
| 存在しない FBX ファイルを指定 | 3 | 12 秒 | 278 MiB |

- 異常系の実行前後で、生成済みの FBX、シーン、それぞれの `.meta` のチェックサムが一致（既存の生成資産に影響なし）
- 検証を通して、リポジトリの作業ツリーはクリーンなまま

Unity 設定ファイルの Git 管理:

- 上記の検証で Unity Editor 6000.3.10f1 が実際に生成した `ProjectSettings/*.asset`（19 ファイル）および `ProjectSettings/SceneTemplateSettings.json`（1 ファイル）と `Packages/packages-lock.json` を、本リポジトリの `unity/` に反映した（`ProjectVersion.txt` には `m_EditorVersionWithRevision: 6000.3.10f1 (e35f0c77bd8e)` の行が追記された。`Packages/manifest.json` は生成前後で変更なし）
- 生成資産（FBX、シーンとその `.meta`）やキャッシュ類は引き続き Git 管理対象外（「Git 管理対象と対象外」を参照）
- STEP 7-5 の WebGL ビルド（初回のビルドターゲット切り替え）で Unity が `ProjectSettings/ProjectSettings.asset` に書き込んだ既定値を反映した。変更したのは次の 6 項目のみ（WebGL 設定は `WebGLBuilder` によって元の値に戻ることを確認済みのため、差分には含まれない）

  | 項目 | 変更前 | 変更後 |
  | --- | --- | --- |
  | `targetPixelDensity` | `0` | `30` |
  | `buildNumber` | `{}`（空のマッピング） | `Standalone`・`VisionOS`・`iPhone`・`tvOS` に各 `0` |
  | `iOSTargetOSVersionString` | 空 | `15.0` |
  | `tvOSTargetOSVersionString` | 空 | `15.0` |
  | `VisionOSTargetOSVersionString` | 空 | `1.0` |
  | `macOSTargetOSVersion` | 空 | `12.0` |

本リポジトリの Unity プロジェクト（`unity/`）による WebGL ビルドは、2026-12-09 に Muse で成功している（「WebGL ビルドの検証状況」を参照）。

## 一括実行パイプライン（scripts/run_pipeline.sh）

### 目的

Muse 上で、Blender による FBX 生成から Unity の WebGL ビルド、ZIP 化までを 1 コマンドで逐次実行する。各ステップの終了コード・処理時間・メモリ使用量を記録し、失敗時はどのステップで止まったかとログの場所を示して停止する。

> **検証状況:** 2026-12-09 に Muse で正常系の一気通貫実行に成功した（「Muse での検証結果（STEP 7-5）」を参照）。2026-12-11 に、環境復旧との排他（STEP 10-2、コミット `5d905f6`）を含む版で、正常系の一気通貫実行（終了コード 0、2 回）、ライセンス無効時の 198 と案内、復旧セッションの進行中の 60、実行中の復旧スクリプトの停止（70）を Muse で確認した（「環境復旧との関係」の「Muse での検証結果（STEP 10-2）」を参照）。2026-12-11〜12 に、実行履歴の記録（STEP 10-3a、コミット `00260b2`）を含む版で、198 の異常終了と正常系（終了コード 0）の履歴の記録、新しいログの権限を Muse で確認した（「Muse での検証結果（STEP 10-3a）」を参照）。2026-12-12 に、処理ごとのタイムアウト（STEP 10-3b、コミット `72f9fc3`）を含む版で、タイムアウトの不正値の拒否（60）と、既定のタイムアウトでの正常系の一気通貫実行（終了コード 0、タイムアウトの誤検知なし）を Muse で確認した（「Muse での検証結果（STEP 10-3b）」を参照。強制タイムアウト（67）は Muse で未検証）。Blender 成果物の保護（STEP 10-3c）は開発コンテナのスタブによるテストでのみ確認しており、Muse では未検証。事前確認のプロセス判定のうち、Unity CLI 認証ブローカー・Unity Licensing Client が実行中の状態での許可は、Muse での記録がない。実際の Ctrl+C による中断、VM 交換による実行途中の中断、異常系での成果物の入れ替え・復元は Muse では未検証。

### 前提条件

- Muse 上で実行する（Blender `/home/hatch/bin/blender`、Unity は必ず `/home/hatch/bin/unity-run` 経由）
- Unity のライセンスが有効であること（無効な場合は後述の手順で再認証してから実行する）
- 環境復旧（`restore_environment.sh`・`restore_unity_license.sh`）が実行中でなく、ライセンスの復旧セッションが途中でないこと（「環境復旧との関係」を参照）
- リポジトリ `/home/hatch/workspace/repositories/cc-muse/` が `main` ブランチで、作業ツリーがクリーンであり、`origin/main` と一致していること（既定では自動で `git pull` しない）
- 他の Blender・Unity Editor・run_pipeline.sh が実行中でないこと（Unity CLI の認証ブローカーと Unity Licensing Client は実行中でもよい。「実行中のプロセスの確認」を参照）
- 検証用コピーのパス `/home/hatch/workspace/tests/cc-muse/unity-repo-test` が、存在しないか、空のディレクトリか、本リポジトリの Unity プロジェクトの検証用コピーであること（「検証用コピーの扱い」を参照）
- 必要なコマンド: `git` `tar` `python3` `sha256sum` `setsid` `flock` `ps` `awk` `grep` `sed` `stat` `timeout` `free`（いずれも Ubuntu 標準。新たなパッケージは不要）

### 実行コマンド

```bash
cd /home/hatch/workspace/repositories/cc-muse
scripts/run_pipeline.sh
```

オプション:

| オプション | 内容 |
| --- | --- |
| `--pull` | 実行前に `git pull --ff-only origin main` を行う |
| `--skip-fetch` | `git fetch` による最新 main の確認を省略する（ネットワークや SSH 承認ができない場合。サマリーに未確認である旨が記録される） |
| `-h`, `--help` | 使い方を表示する |

パスは環境変数（`REPO_DIR` `BLENDER_BIN` `UNITY_RUN` `BLENDER_OUTPUT_DIR` `WEBGL_OUTPUT_DIR` `ZIP_PATH` `LOG_ROOT`）で上書きできる。検証用コピーのパスは `/home/hatch/workspace/tests/cc-muse/unity-repo-test` 固定で変更できない。環境変数 `TEST_PROJECT` に別のパスを指定した場合は、何も削除せずに終了コード 62 で停止する。

### 環境復旧との関係（STEP 10-2）

環境の確認・復旧とパイプラインの実行は別のコマンドとする（B 方式。パイプラインは環境を変更しない）。推奨運用:

1. `scripts/restore_environment.sh --check-only` で環境を確認し、必要なら `scripts/restore_environment.sh --license-mode split` で復旧する（下記「環境確認・ライセンス判定」）
2. 復旧の完了（終了コード 0）後に `scripts/run_pipeline.sh` を実行する

**復旧の途中はパイプラインを実行できない。** 事前確認で、復旧スクリプトと同じロックを同じ順序（復旧のロック → パイプラインのロック）で取得し、
パイプラインの終了まで保持する。両方を取得した後に、復旧セッションの状態ファイル（`/home/hatch/workspace/state/cc-muse/license-restore/current.state`）を読み取りだけで確認する。

| 状況 | 結果 |
| --- | --- |
| `restore_environment.sh`・`restore_unity_license.sh` が実行中 | 60。終了を待ち、`--check-only` で確認してから再実行する |
| 分割実行（`split`）の途中（同じ boot_id で `prepared`・`login_started`・`logged_in`・`activated`・`cleanup_pending` など、または verify が未完了・判定不能の `cleaned`） | 60。新しい復旧を始めるのではなく、`scripts/restore_environment.sh --license-mode split` を再実行して**既存の復旧を続きから再開・完了**させてから、パイプラインを実行する |
| 復旧が完了・中止済み（`verified`・`aborted`）、記録なし、VM 交換前（boot_id が異なる）の記録 | 実行する（以前の記録・プロセスには何もしない） |
| 状態ファイルを検証できない（形式・権限・所有者の不正など） | 60（安全側。状態ファイルは削除しない）。`--check-only` で確認する |
| `run_pipeline.sh` の実行中に復旧スクリプトを起動した | 復旧スクリプトが停止する（70・80） |

判定の詳細は設計書 [12.1](docs/environment-recovery-design.md) を参照。

#### Muse での検証結果（STEP 10-2、2026-12-11）

検証対象コミット `5d905f6a199921ab386e09d5b6f722adfff4375d`（PR #15）を Muse の実機で検証し、全段階で合格した。

**Muse 実機で検証済み:**

| 段階 | 状況 | 結果 |
| --- | --- | --- |
| 第 2-A 段階 | VM 交換前（boot_id が異なる）の `verified` の記録があり、ライセンスが無効 | 記録を通過し、Unity の起動確認で終了コード 198。環境復旧の案内（`--check-only`・`--license-mode split`）を正常に表示。両方のロックの取得・解放に成功 |
| 第 2-B 段階 | 同じ boot_id で復旧セッションが `prepared` | 進行中のセッションを検出し、終了コード 60。Unity・Blender・WebGL の処理を開始せずに停止。復旧セッション（状態ファイル・プロセス）への影響なし |
| 第 2-C 段階 | Unity ライセンスを復旧（`verified`）した後 | 終了コード 0。Blender → Unity → WebGL → ZIP の生成に成功し、ZIP の整合性確認に成功。WebGL ビルド中の最小 MemAvailable は 117 MiB |
| 第 2-D 段階 | Unity ライセンスを復旧した後、パイプラインの実行中（Unity の起動確認中）に `restore_environment.sh --check-only` を実行 | パイプラインは実行中、復旧のロックとパイプラインのロックを保持していた。復旧側は終了コード 70 で即時停止し、パイプラインへの影響なし。パイプラインは終了コード 0（395 秒） |

第 2-D 段階（パイプラインの正常系）の計測値:

| 項目 | 値 |
| --- | --- |
| パイプライン全体 | 終了コード 0、395 秒 |
| WebGL ビルド | 343 秒 |
| ピークメモリ（子プロセス込み） | 1,605 MiB |
| 最小 MemAvailable | 372 MiB |
| 最大スワップ使用量 | 481 MiB |
| ZIP | 4,011,909 bytes、17 ファイル、`testzip` 正常 |
| ZIP の SHA256 | `6f553edd4986dbbebbe4342e865933ca22883eade87ffaa7919bc854b850c7dc` |

WebGL ビルド中の最小 MemAvailable は、第 2-C 段階で 117 MiB、第 2-D 段階で 372 MiB だった（STEP 7-5 では 198 MiB）。ビルド中は他の処理を実行しないこと。

**未検証（Muse）:**

- Muse でのスタブテスト（`test_run_pipeline_restore_lock.sh` の 43 ケース。Claude Code の作業コンテナでのみ成功）
- Muse での `shellcheck`（Muse に未導入）
- 実際の Ctrl+C による中断
- VM 交換によるパイプライン実行途中の中断
- 異常系での成果物の入れ替え・復元
- 長時間ハングした場合のタイムアウト（STEP 10-3b で実装。不正値の拒否と、既定値での正常系の実行（誤検知なし）は 2026-12-12 に Muse で確認した。強制タイムアウトによる終了コード 67・プロセスの停止は、開発コンテナのスタブでのみ確認しており Muse で未検証）
- Blender 成果物の保護（STEP 10-3c）: 実際の Blender での一時領域への生成・検証・公開、既存の成果物からの移行、Muse のファイルシステムでの `renameat2(RENAME_EXCHANGE)` の可否、失敗・中断時の既存の成果物の保持（開発コンテナのスタブでのみ確認）

### 処理順序

Blender と Unity は必ず逐次実行し、並列実行しない。いずれかのステップが失敗した時点で停止し、後続のステップは実行しない。

| # | ステップ | 内容 |
| --- | --- | --- |
| 1 | 事前確認 | 必要コマンド・Blender・unity-run の存在、多重起動・環境復旧の実行中（ロック）、復旧セッションの進行中、実行中の Blender・Unity Editor の有無（Unity CLI 認証ブローカー・Unity Licensing Client は許可）、メモリ・スワップ、リポジトリの状態（main・クリーン・`origin/main` と一致）、検証用コピーのパスと既存の検証用コピーを確認し、コミット SHA を記録（削除は行わない） |
| 2 | 検証用コピーの作成 | `git archive <SHA>:unity` を一時ディレクトリに取り出してから、固定パスの既存コピーを削除して置き換える（「検証用コピーの扱い」を参照） |
| 2b | Unity 起動確認・ライセンスエラー検知 | 検証用コピーで Unity を起動・終了し、終了コード `198` またはログのライセンスエラーを検知したら停止する（「Unity 起動確認・ライセンスエラー検知」を参照） |
| 3 | Blender | `scripts/run_blender_sample.sh` で `sample_house.blend`・`.fbx`・`.png` を実行ごとの一時領域に生成し、3 ファイルを検証してから出力先と原子的に入れ替えて公開する（失敗・タイムアウト・中断時は既存の成果物を変更しない。「Blender 成果物の保護（STEP 10-3c）」を参照） |
| 4 | Unity（シーン生成） | 出力先の FBX が今回検証・公開したもの（目印の実行 ID・SHA256 が一致）であることを確認してから、`SampleHouseBuilder.Run` で FBX をインポートし `SampleHouse.unity` を生成 |
| 5 | Unity（WebGL ビルド） | `-buildTarget WebGL` を指定して `WebGLBuilder.Run` を実行 |
| 6 | WebGL 成果物の検証 | `index.html` と `Build/` の 4 ファイルの存在・サイズ、`index.html` が今回更新され loader を参照していること、圧縮済みファイル（`.gz` `.br` `.unityweb`）がないことを確認 |
| 7 | ZIP 作成 | 成果物フォルダごと ZIP 化し、整合性・サイズ・SHA256 を記録 |
| 8 | 結果サマリー | ステップごとの結果・終了コード・処理時間・メモリを表示し、`summary.txt` に保存 |

Unity は各ステップで次の形式で実行する（`-executeMethod` 以降はステップにより異なる）。

```bash
/home/hatch/bin/unity-run -batchmode -nographics -quit \
  -projectPath /home/hatch/workspace/tests/cc-muse/unity-repo-test \
  -logFile <ログディレクトリ>/unity_<名前>.log \
  [-buildTarget WebGL] -executeMethod <クラス>.Run ...
```

各ステップの前にメモリとスワップの状況をログに出力する（MemAvailable が 600 MiB 未満の場合は警告するが、処理は継続する）。Blender・Unity の実行中は 1 秒間隔で、子プロセスを含むメモリ使用量（RSS の合計）、最小 MemAvailable、最大スワップ使用量を計測する。計測に失敗しても本体の処理は止めない。
Blender・Unity の実行中は、メモリ不足の兆候（MemAvailable の低下・スワップの増加・PSI・cgroup の OOM の記録）を警告として記録し、異常終了時は OOM の疑いを診断する（「メモリの診断（STEP 10-3d）」を参照）。

### 出力先

| 種類 | パス |
| --- | --- |
| 検証用コピー | `/home/hatch/workspace/tests/cc-muse/unity-repo-test/` |
| Blender 出力 | `/home/hatch/workspace/output/cc-muse/blender/sample-house/`（`sample_house.blend` / `.fbx` / `.png` と目印 `.cc-muse-blender-generation`。通常のディレクトリ） |
| Blender の以前の世代 | `/home/hatch/workspace/output/cc-muse/blender/.sample-house.generations/<実行 ID または legacy-日時>/`（「Blender 成果物の保護（STEP 10-3c）」を参照） |
| Blender の一時領域 | `/home/hatch/workspace/output/cc-muse/blender/.sample-house.staging.<実行 ID>/`（実行中だけ。公開すると出力先になる） |
| WebGL 成果物 | `/home/hatch/workspace/output/cc-muse/unity/sample-house-webgl/` |
| ZIP | `/home/hatch/workspace/output/cc-muse/unity/sample-house-webgl.zip` |
| ZIP のバックアップ（1 世代） | `/home/hatch/workspace/output/cc-muse/unity/.sample-house-webgl.zip.previous`（直前の ZIP。「ZIP の永続化とバックアップ（STEP 10-3e-1）」を参照） |
| ログ | `/home/hatch/workspace/logs/cc-muse/pipeline/<日時>_<PID>/`（新規作成は 0700。「実行履歴と中断の検知」を参照） |
| 実行履歴・実行中の状態 | `/home/hatch/workspace/state/cc-muse/pipeline-history.tsv`・`pipeline-current.state`（0600） |

ログディレクトリの内容:

| ファイル | 内容 |
| --- | --- |
| `pipeline.log` | パイプライン全体のログ |
| `summary.txt` | 結果サマリー |
| `blender.stdout.log`、`blender/` | Blender の出力とログ |
| `blender_publish.log` | Blender の成果物の公開処理の結果（公開方式、以前の世代の移動先、FBX の SHA256） |
| `unity_startup_check.log`、`unity_scene.log`、`unity_webgl.log` | Unity の `-logFile`（それぞれ `.stdout.log` に標準出力） |
| `zip.stdout.log` | ZIP 作成・fsync・検証の出力（一時 ZIP の inode・サイズ・SHA256） |
| `zip_publish.log` | ZIP のバックアップ・公開の結果（バックアップ先、公開方式、エラー） |
| `unity_settings_diff.txt` | 検証用コピーで Unity が変更・追加した設定ファイルの一覧（Git に反映すべき差分の確認用。差分があっても失敗にはしない） |

ZIP の内容:

- 展開すると `sample-house-webgl/index.html`、`sample-house-webgl/Build/...` となるようにフォルダ構造を保持する
- シンボリックリンク、ライセンスファイル（`*.ulf` `*.alf`）、認証情報（`.env*` `*.pem` `*.key` `id_rsa*` `id_ed25519*` `credentials*` `secrets*`）、ログ（`*.log`）は含めない
- 実行ごとの一時ファイルに作成し、fsync・整合性（CRC）・`index.html` の存在を確認してから置き換えるため、失敗時に既存の ZIP は壊れない（「ZIP の永続化とバックアップ（STEP 10-3e-1）」を参照）
- ZIP を Muse の外へ公開する処理や外部トンネルの作成は行わない。ZIP は手動でユーザーの PC に転送し、ローカル HTTP サーバーで確認する

### ZIP の永続化とバックアップ（STEP 10-3e-1）

WebGL ZIP を、電源断・強制終了（SIGKILL）・VM 交換の後も「以前の完全な ZIP」か「今回の完全な ZIP」のどちらかが残るように公開する。
直前の ZIP を 1 世代だけバックアップとして保持する。ZIP の内容・ファイル名・終了コード（失敗は 66、タイムアウトは 67）・履歴の形式は変更していない。

#### 手順

| 段階 | 処理 | 実行の形 |
| --- | --- | --- |
| 1. 作成 | 一時 ZIP `.sample-house-webgl.zip.tmp.<実行 ID>` を新規作成（`O_EXCL`・`O_NOFOLLOW`）して書き込み、**正常に close した後**に開き直して（inode を照合）`fsync` する。読み直して CRC・`index.html` を確認し、SHA256 を計算する | タイムアウトの監視下（`CC_MUSE_TIMEOUT_ZIP_SEC`） |
| 2. 再確認 | 一時 ZIP が作成したもの（通常のファイル・dev・inode・リンク数 1・所有者）で、SHA256 が段階 1 と一致すること | 監視の外の短い処理（SIGINT・SIGTERM を無視） |
| 3. バックアップ | 既存の ZIP がある場合: 既存の ZIP を開いて同一性（dev・inode・所有者・通常のファイル）を確認し、**そのファイル記述子で** `fsync` し、**同じファイル記述子から** ハードリンク `.sample-house-webgl.zip.previous.tmp.<実行 ID>` を作る（`linkat` で `/proc/self/fd/N` を指定。パスを辿り直さない）。既存の `.previous` とは `renameat2(RENAME_EXCHANGE)` で入れ替え（ない場合は `RENAME_NOREPLACE`）、親ディレクトリを `fsync` する。**いずれかに失敗したら新しい ZIP を公開せずに停止する**（66） | 同上 |
| 4. 公開（確定点） | 既存の ZIP がある場合は `renameat2(RENAME_EXCHANGE)` で一時 ZIP と入れ替える（上書きしない）。ない場合は link（既にあれば失敗する）。`RENAME_EXCHANGE` が使えない場合は公開しない（66。上書きを伴う rename には切り替えない） | 同上 |
| 5. 確定後 | 入れ替えで一時 ZIP のパスに出てきたものが段階 3 でバックアップしたもの（dev・inode・所有者）なら名前を削除する（データはバックアップに残る）。異なる場合は削除せずに残して 66。親ディレクトリの `fsync`、公開した ZIP の dev・inode・SHA256 の照合 | 同上 |

- 履歴の `zip_sha256` は、段階 1 で一時 ZIP から計算し、段階 5 で公開した ZIP と照合した値（公開が確定した場合だけ記録する）
- バックアップはハードリンクのため、追加の容量は使わない（置き換えた後は以前の ZIP の唯一の名前になる）。バックアップは 1 世代で、次の公開で直前の ZIP に置き換わる
- ZIP の出力先・バックアップ先がシンボリックリンクなど通常のファイルでない場合は、ZIP を作る前に 66 で停止する（何も変更しない）

#### 外部からの置き換え（競合）に対する保証の範囲

パイプラインは復旧・パイプラインのロックを保持して実行するため、通常は ZIP のディレクトリを変更するのはこのパイプラインだけである。
ロックに従わない外部のプロセス・手動の操作が同時に変更した場合について、次を保証する。

- **上書きしない**: 公開・バックアップでは、上書きを伴う rename を使わない（`RENAME_EXCHANGE`・`RENAME_NOREPLACE`・link のみ）。
  確認の後に出力先・バックアップ先が置き換えられても、置き換えたファイルは入れ替えによって一時的な名前に移るだけで、内容は失われない
- **確認していないものを削除しない**: 名前を削除するのは、今回の一時的な名前（`.tmp.<実行 ID>`・`.previous.tmp.<実行 ID>`）で、直前に同一性（dev・inode・所有者・通常のファイル）を確認したものだけ。
  一時 ZIP の名前（確定後）は、バックアップと同じファイルでリンク数が 2 以上（データがバックアップに残る）の場合だけ削除する。
  入れ替えで出てきた古いバックアップは、最初に確認した `.previous` と同じファイルの場合だけ削除する（1 世代を超えた分の破棄）
- **バックアップは確認したファイルから作る**: バックアップのハードリンクは、開いて同一性を確認し `fsync` したファイル記述子から作る。
  その間に出力先のパスが置き換えられても、バックアップは以前の ZIP になる。以前の ZIP がほかに名前を持たずに既に失われていた場合は、バックアップできないため公開しない（置き換えたファイルは上書きしない）

保証できない範囲（限界）:

- 「同一性の確認」と「名前の削除（unlink）」は 1 つの操作にできない（Linux に「inode が一致する場合だけ削除する」操作はない）。
  確認から削除までのごく短い間に、外部のプロセスが **今回の一時的な名前** を置き換えた場合は、置き換えたものを削除し得る（公開中の ZIP・バックアップの名前には影響しない）
- dev・inode は、ファイルの削除後に別のファイルで再利用され得る。一時 ZIP が外部で削除され、同じ inode 番号の別のファイルが同じ名前で作られた場合は区別できない
- 外部のプロセスが `.previous` を置き換えた場合、置き換えたものは `.previous.tmp.<実行 ID>` に残す（削除しない。警告して公開は続ける）
- ロックに従わない変更そのものは防げない（排他はロックによる）。上記は、そのような変更があっても既存のファイルを上書き・削除しないための対策である

#### 公開の確定前・確定後の障害時の挙動

| 障害の時点 | 既存の ZIP | バックアップ | 終了コード・記録 | 一時ファイル |
| --- | --- | --- | --- | --- |
| 段階 1 の失敗（書き込み・fsync・検証） | 変更なし | 変更なし | 66。サマリーに「公開の確定前」 | 同一性（dev・inode・所有者・通常のファイル・リンク数 1）を確認できた場合だけ削除する。識別情報が不明・不一致なら削除せずに警告 |
| 段階 1 のタイムアウト | 変更なし | 変更なし | 67（従来どおり）。サマリーに「タイムアウトは公開の確定前」 | 削除する |
| 段階 2・3 の失敗（バックアップ・永続化） | 変更なし | 変更なし（親ディレクトリの fsync の失敗だけは、既存の ZIP と同じものに更新済み） | 66。「新しい ZIP を公開しません」 | 削除する（バックアップの一時ファイルは、既存の ZIP と同じファイルでリンク数 2 以上の場合だけ） |
| 段階 4 の失敗（`RENAME_EXCHANGE` が使えない場合を含む） | 変更なし | 既存の ZIP と同じもの | 66。「公開の確定前」 | 削除する |
| 段階 3・4 の前に出力先が外部で置き換えられた | 置き換えたものは一時 ZIP のパスに残る（削除しない） | 以前の ZIP | 66。「確定済み」「置き換えていたものを削除せずに残しました」 | 置き換えたものが残る |
| 段階 5 の失敗 | **今回の ZIP に更新済み** | 以前の ZIP | 66。「公開は確定済み」。履歴の `zip_sha256` は今回の ZIP | なし |
| 段階 2〜5 の途中の SIGINT・SIGTERM | 処理を最後まで行う | 同上 | 130・143。サマリーに確定の有無 | 確定前なら削除する |
| 段階 4 の前の SIGKILL・VM 交換 | 変更なし | 既存の ZIP と同じもの（段階 3 の後の場合） | 次回の実行が「異常終了の可能性」として記録 | 残る（次回は報告のみで削除しない） |
| 段階 4 の後の SIGKILL・VM 交換 | 今回の ZIP（データは段階 1 で fsync 済み） | 以前の ZIP | 同上 | なし |
| 段階 4・5 の間の電源断 | 以前の ZIP か今回の ZIP のどちらか（どちらも完全） | 以前の ZIP | 同上 | 以前の ZIP の場合は一時 ZIP が残る |

段階 2〜5 は、パイプラインに SIGKILL が送られてもプロセスとしては最後まで実行される場合がある（パイプラインと同じプロセスグループのため、グループごとの SIGKILL では停止する）。

#### 残った一時ファイルの扱い

以前の実行で残った `.sample-house-webgl.zip.tmp`（STEP 10-3e-1 より前の固定名）、`.sample-house-webgl.zip.tmp.<実行 ID>`、
`.sample-house-webgl.zip.previous.tmp.<実行 ID>` は、**自動では削除しない**（警告してサマリーに記録する）。内容を確認して手動で削除する。
STEP 10-3e-1 より前は固定名の一時 ZIP を次の実行が削除していたが、同一性を確認できないため削除しないように変更した。残っている一時ファイルは `scripts/prune_outputs.sh --report` で一覧・容量・経過日数を確認できる。7 日以上経過し、同一性の条件を満たすものは、明示的な `scripts/prune_outputs.sh --apply` で削除できる（「ログ・成果物の保持管理（scripts/prune_outputs.sh）」を参照）。

#### 検証

**開発コンテナ・GitHub Actions**（スタブ。Muse 実機ではない）: `scripts/tests/test_run_pipeline_zip_persist.sh`（28 ケース）で、次を確認した。
- 初回の公開、バックアップ付きの置き換え
- 確定前・確定後の各失敗点
- 一時 ZIP の識別情報が不明・不一致の場合に削除しないこと
- 外部からの置き換え（競合）で上書き・削除しないこと
- `RENAME_EXCHANGE` が使えない場合
- SIGTERM、確定前・確定後の SIGKILL

#### Muse での検証結果（STEP 10-3e-1、PR #21 のコミット `8b73727`）

**正常系は合格**。VM 交換が 2 回あったためライセンスが失効しており、Unity ライセンスを復旧（Unity Personal / Assigned、verified、復旧の終了コード 0）してから、`scripts/run_pipeline.sh --skip-fetch` を既定の設定で 1 回実行した。

| 項目 | 結果 |
| --- | --- |
| パイプライン | RUN_ID `20261213_103123_8246`、終了コード 0、全体 317 秒、WebGL ビルド 266 秒 |
| メモリ（WebGL） | ピーク RSS 1,101 MiB、最小 MemAvailable 415 MiB、最大スワップ 497 MiB、PSI some・full の最大は約 0.08%。メモリ警告なし。`memory-samples.tsv` は 0600 |
| 実行前の ZIP | 4,011,901 バイト、SHA256 `b2e4aa5294403b75eccfd9c11ccd62e5f183ad167c61e2c19ac0e1fe158622cf` |
| バックアップ `.sample-house-webgl.zip.previous` | 実行前の ZIP と同じファイル（dev 96・inode 151626）、同じ SHA256。testzip 正常、17 ファイル。**以前の ZIP の実体が保全されていることを確認** |
| 公開した ZIP | 4,011,908 バイト、dev 96・inode 154117、SHA256 `cfdb2be7b2eb87cf3329a23812682ac07a1f639e68270937f82f1a1923410dce`。testzip 正常、17 ファイル、`index.html` あり |
| `zip_publish.log` | `published exchange` と SHA256 を記録。この SHA256 は履歴の `zip_sha256` と一致 |
| `pipeline.log` | `zip: fsync OK`、`ZIP を公開しました（方式: exchange）`、公開後の SHA256、以前の ZIP のバックアップの行を確認 |
| 一時ファイル | 一時 ZIP・バックアップの一時ファイルの残りなし |
| 履歴・状態 | 履歴は全 12 行で、今回の `start`・`end` が各 1 件（`success`・0）。`pipeline-current.state` なし |
| Blender・後片付け | 新しい世代を公開し、過去の世代と legacy を保持。両方のロックを解放、残留プロセスなし、Git はクリーン |

**直接観測したものと推定したものの区別**:

| 処理 | Muse での確認方法 |
| --- | --- |
| ZIP の fsync | ログの `zip: fsync OK` で直接確認 |
| 親ディレクトリの fsync（バックアップの後・公開の後） | 成功を示す専用のログ行はない。失敗すれば 66 で終了するコード経路のため、正常終了（終了コード 0）から成功したと推定できる範囲にとどまる |
| 公開後の照合 | 公開後の SHA256 の照合は、終了コード 0 と記録された SHA256 から確認 |

**Muse 実機で未確認の項目**（スタブでのみ確認）:
- 電源断・VM 交換・SIGKILL による中断
- 確定前・確定後の失敗（バックアップ・永続化・公開・照合の失敗）
- タイムアウト・SIGTERM
- 一時 ZIP の識別情報が不明・不一致の場合の扱い
- 外部からの置き換え（競合）
- 既存の ZIP がない場合の初回の公開（link）
- `.previous` が既にある状態での入れ替え（`RENAME_EXCHANGE`）。STEP 10-3e-1 より前の版は `.previous` を作らないため、今回は `.previous` がない状態からの `RENAME_NOREPLACE` の経路を通ったと推定される（ログに経路の記録はない）

いずれも実機では試験していない。

### メモリの診断（STEP 10-3d）

Blender・Unity の実行中のメモリの状況を、**診断のためだけに**記録する。メモリ不足を理由にパイプラインを停止することはない（自動停止なし。SIGTERM・SIGKILL による停止の条件、タイムアウト 67、履歴・状態ファイルの形式は STEP 10-3c から変更なし）。

#### 計測項目

| 項目 | 取得元 | 記録先 |
| --- | --- | --- |
| ピークメモリ（監視対象のプロセスと子孫の RSS の合計） | `ps`（従来どおり） | ログ・`summary.txt`・履歴（WebGL） |
| 最小 MemAvailable・最大スワップ使用量（SwapTotal − SwapFree） | `/proc/meminfo`（従来どおり。読み方だけ、プロセスを起動しない方式に変更） | ログ・`summary.txt`・履歴（WebGL） |
| PSI（メモリ）の some・full の avg10・avg60 | `/proc/pressure/memory`（読める場合だけ） | ログ・`memory-samples.tsv` |
| cgroup v2 の `memory.current`・`memory.peak`・`memory.max`・`memory.swap.current`・`memory.events`（oom・oom_kill・max・high） | `/proc/self/cgroup` の `0::` の行が示す `/sys/fs/cgroup/<パス>`（`memory.current` がある場合だけ。各ファイルはあるものだけ） | ログ・`memory-samples.tsv`（memory.current） |
| システム全体の OOM killer の記録 | `/proc/vmstat` の `oom_kill`（ある場合だけ） | OOM の診断 |

計測は既存の 1 秒間隔のサンプリングに相乗りし、追加分はシェルの組み込みの読み取りだけで行う（1 秒ごとのプロセスの起動は増やさない）。

#### 警告の条件

各ステップ（Blender・Unity の起動確認・シーン生成・WebGL ビルド）の実行中に、次の条件で `WARNING: メモリ警告（理由）` を出す（処理は継続する）。

| 種類 | 条件（既定値） | 変更する環境変数（0 で無効） |
| --- | --- | --- |
| MemAvailable の低下 | MemAvailable < 256 MiB | `CC_MUSE_MEM_LOW_AVAIL_MIB` |
| スワップの増加 | スワップ使用量がステップの開始から 256 MiB 以上増加 | `CC_MUSE_MEM_SWAP_GROWTH_MIB` |
| PSI | some avg10 ≥ 10% | `CC_MUSE_MEM_PSI_SOME_AVG10_PCT` |
| cgroup の上限 | `memory.events` の `max` が増加 | （無効にする設定なし） |
| cgroup の OOM killer | `memory.events` の `oom_kill` が増加 | （無効にする設定なし） |

- 重複の抑制: 同じ種類の警告は、条件が成り立った最初の 1 回だけ出し、条件が続く間は `CC_MUSE_MEM_WARN_REPEAT_SEC`（既定 60 秒。0 は再通知しない）に 1 回まで再通知する。毎秒は出さない。条件が解消したら「メモリ警告の解消（理由）」を 1 回記録する。抑制した回数はステップの終了時に記録する
- 解消の判定: 「解消」は、**正常な値を読めて**条件が成り立たない場合だけ記録する。値を読めない・不正な間は判定を保留し、発生中の警告を解消とせず、新しい警告も出さない（値が不明なことと、実際に閾値を下回ったことを区別する）。cgroup の `max`・`oom_kill` は、警告の後に正常に読めた値が前回から増えていなければ解消とする
- 警告の内容: ステップの開始からの経過秒、MemAvailable、スワップ使用量（とステップの開始からの増加）、監視対象の RSS、PSI、cgroup の統計（取得できない項目は「取得できません」）
- 環境変数が整数でない・範囲外の場合は警告して既定値を使う（処理は継続する）
- 事前確認の「MemAvailable が 600 MiB 未満」の警告（各ステップの前）は従来どおり

#### ログの見方

- `pipeline.log`
  - 事前確認: `メモリの警告の条件（診断のみ。0 は無効）: …`、`PSI（メモリ）: … を記録します` / `取得できません（理由）`、`cgroup v2（メモリ）: …`、`OOM killer の記録（…/proc/vmstat の oom_kill）: …`
  - 実行中: `WARNING: メモリ警告（理由）: <ステップ> の開始から N 秒。…（処理は継続します）`、`メモリ警告の解消（理由）`
  - ステップの終了時: 従来の「終了コード …、ピークメモリ …」の行に続けて、`計測値（KiB）: ピークメモリ …、最小 MemAvailable …、最大スワップ使用量 …`（丸める前の正確な値）、PSI の最大値、cgroup の要約、`メモリ警告: N 回（同じ警告の抑制 M 回）`、OOM の診断
- `summary.txt`: 警告があったステップは `<ステップ>: メモリ警告 N 回（…）`、OOM の診断は `<ステップ>: OOM の疑い（断定ではありません。…）` などを備考に記録する
- `memory-samples.tsv`（ログディレクトリ、0600）: 1 秒ごとの記録。列は `epoch`・`step`・`elapsed_sec`・`rss_kib`・`mem_available_kib`・`swap_used_kib`・`psi_some_avg10_pct`・`psi_full_avg10_pct`・`cgroup_current_kib`（取得できない値は `-`）。1 行は 100 バイト程度で、WebGL ビルド 300 秒でも 30 KiB 程度

#### OOM の疑いの診断

ステップが異常終了した場合（タイムアウト 67 はこのスクリプトが停止したため対象外。SIGINT・SIGTERM による中断も対象外）に、終了コードと OOM killer の記録の増加から診断する。**終了コード 137 だけでは OOM と断定しない**。

| 状況 | 記録 |
| --- | --- |
| `/proc/vmstat` または cgroup の `oom_kill` がステップの開始から増加 | `WARNING: OOM の疑いがあります（断定ではありません）: …`（137 の場合は「SIGKILL による終了の可能性」を併記。`/proc/vmstat` はシステム全体の記録のため、他のプロセスの可能性も併記）と、最小 MemAvailable・最大スワップ・ピークメモリ・PSI の最大 |
| 137 で、OOM killer の記録を読めたが増えていない | 「OOM killer の記録は増えていません（OOM 以外の SIGKILL の可能性があります。OOM とは断定しません）」 |
| 137 で、OOM killer の記録を読めない | 「OOM killer の記録を読めない環境のため、OOM かどうかは判断できません」 |
| 上記以外（137 以外で記録の増加なし） | 診断は出さない |

終了コード（パイプラインの終了コード・履歴の `exit_code`）は診断によって変わらない。

#### 取得できない環境での扱い

PSI・cgroup v2・`/proc/vmstat` は、ない・読めない場合は事前確認で「取得できません（理由）。記録せずに続けます」と 1 回記録し、以降は読まない（パイプラインは失敗しない）。
cgroup v1 だけの環境（`0::` の行がない）、パスに `..` を含む、`memory.current` がない場合も同様。
実行中に値が不正になった場合（数値でない・形式が異なる）・読めなくなった場合は、その値を使わずに続け、ステップごとに 1 回だけ `メモリの診断: …。この値は使わずに続けます（この値による警告の判定は、正常な値を読めるまで保留します。…）` と警告する。
cgroup のファイルが実行中に読めなくなった場合（`memory.current`、または事前確認の時点であった `memory.peak`・`memory.max`・`memory.swap.current`・`memory.events`）は、値が不正な場合と分けて `読めません: <ファイル>（実行中に cgroup が削除・移動された可能性があります）` と報告する。
`/proc/meminfo` の MemAvailable・SwapTotal・SwapFree が読めない・不正な場合も同様（従来の計測では、その値を最小・最大の更新に使わない）。ステップの開始時にスワップを読めなかった場合は、最初に読めた値をスワップの増加の基準にする。

#### MiB の単位と丸め

- 内部の計測値はすべて KiB。MiB は 1 MiB = 1024 KiB
- ログ・`summary.txt` の MiB は四捨五入（`(KiB + 512) / 1024` の整数演算）。STEP 10-3c までは awk の `%.0f` を使っており、ちょうど 0.5 MiB の端数が偶数側に丸められることがあった（例: 2560 KiB が 2 MiB）。STEP 10-3d で常に切り上げ側（3 MiB）に統一した
- 履歴（`pipeline-history.tsv`）の MiB は従来どおり切り捨て（形式・換算は変更なし）
- このため、同じ値でも端数が 0.5 MiB 以上の場合は、履歴の MiB が `summary.txt` より 1 MiB 小さくなる（STEP 10-3a・10-3b の検証で観察した 1 MiB の差はこの仕様による）。正確な値は `pipeline.log` の `計測値（KiB）` で確認する

#### 検証

**開発コンテナ・GitHub Actions**（スタブと擬似の `/proc`・`/sys/fs/cgroup`。Muse 実機ではない）:
`scripts/tests/test_run_pipeline_memory.sh`（20 ケース）で次を確認した。
- 取得元がある場合とない場合
- 警告の発生、重複の抑制、再通知の間隔、解消。値を読めない間の保留を含む
- スワップ・PSI・cgroup v2 の警告
- 不正な値
- OOM の疑いの診断
- タイムアウト 67・SIGTERM 143 の動作に影響がないこと

開発コンテナは cgroup v1 のため、cgroup v2 の統計は擬似のファイルでのみ確認している。

#### Muse での検証結果（STEP 10-3d、PR #20 のコミット `240c77a`）

**主要な正常系は合格**。Unity のライセンスを復旧してから、`scripts/run_pipeline.sh --skip-fetch` を既定の設定で 1 回実行した。

| 項目 | 結果 |
| --- | --- |
| ライセンスの復旧 | Unity Personal（Assigned）。cleanup・verify に成功し、復旧の終了コード 0 |
| パイプライン | 終了コード 0、全体 324 秒、WebGL ビルド 277 秒（BuildReport Succeeded、エラー・警告 0） |
| メモリ（WebGL） | ピーク RSS 1,468 MiB、最小 MemAvailable 239 MiB、最大スワップ使用量 495 MiB。`計測値（KiB）` もログに記録 |
| `memory-samples.tsv` | 0600、9 列、276 サンプル（約 1 秒間隔）。cgroup の列は取得できないことを示す `-` |
| PSI | 取得できた。some avg10 の最大 3.35%、full avg10 の最大 3.17% |
| MemAvailable の警告 | WebGL ビルド中に「MemAvailable が 256 MiB 未満」の警告が 3 回出て、それぞれ数秒で解消。処理は継続した。同じ警告の抑制は 0 回 |
| cgroup v2 | メモリのコントローラーが無効のため「取得できません」と記録し、処理を継続 |
| OOM killer の記録 | `/proc/vmstat` の `oom_kill` は 0 |
| Blender | 新しい世代を公開。以前の世代と `legacy-*` は保持 |
| ZIP | 4,011,901 バイト、17 ファイル、testzip 正常、SHA256 `b2e4aa5294403b75eccfd9c11ccd62e5f183ad167c61e2c19ac0e1fe158622cf` |
| 履歴 | `start`・`end` が各 1 件、`success`・終了コード 0。過去の履歴は保持（全 10 行） |
| 最終確認 | `pipeline-current.state` は削除済み。両方のロックを解放、残留プロセスなし、Git はクリーン |

**Muse 実機で未確認の項目**:
- PSI の警告（some avg10 が 10% 以上）。最大 3.35% のため発生していない
- 条件が続く間の 60 秒ごとの再通知。警告はいずれも数秒で解消し、抑制は 0 回だった
- スワップの増加の警告
- cgroup v2 の統計と警告。Muse ではメモリのコントローラーが無効
- OOM の疑いの診断。異常終了は試験していない
- 値を読めない場合の保留
- タイムアウト・中断時の動作

これらはスタブでのみ確認している。

既定の閾値（MemAvailable 256 MiB）では、通常の WebGL ビルドでも警告が出る（最小 239 MiB）。警告は診断のみで処理には影響しないため、閾値は変更していない。

### Blender 成果物の保護（STEP 10-3c）

Blender の生成が失敗・タイムアウト・中断しても、既存の正常な成果物（`sample_house.blend`・`.fbx`・`.png`）を保護する。
3 ファイルは常に同じ生成回のものとして公開し、Unity には、その生成回で検証済みの FBX だけを渡す。

> **検証状況:** 開発コンテナのスタブによるテスト（`scripts/tests/test_run_pipeline_blender_publish.sh`）でのみ確認しており、**Muse 実機では未検証**
> （実際の Blender での生成・公開、Muse のファイルシステムでの `renameat2(RENAME_EXCHANGE)` の可否、既存の成果物からの移行を含む）。

**公開の手順**（`run_pipeline.sh` のステップ 3）:

1. 出力先と同じ親ディレクトリに、実行ごとの一時領域 `.sample-house.staging.<実行 ID>/`（0700）を作り、目印 `.cc-muse-blender-generation`（実行 ID）を書く。
   一時領域が出力先と同じファイルシステムにない場合（出力先がマウントポイントなど）は公開しない。Blender（`run_blender_sample.sh --output-dir`）は一時領域に出力する
2. 3 ファイルを検証する: 存在する、通常のファイル（シンボリックリンク・ディレクトリ・FIFO などは不可）、サイズが 0 でない、更新時刻が今回の Blender の開始以降、
   所有者が実行ユーザー、リンク数が 1（ハードリンクは不可）。一時領域に 3 ファイルと目印以外のものがあれば失敗とする。
   FBX の問題は 64、それ以外は 63（`run_blender_sample.sh` 自体が検出した場合は従来どおり 63）。**検証がすべて成功するまで、既存の成果物は変更しない**
3. 公開処理（`python3 -I`、標準ライブラリのみ）が、3 ファイルを再検証して SHA256 を目印に書き、3 ファイル・目印・一時領域を `fsync` する。
   一時領域の権限・グループを既存の出力先に合わせてから、出力先ディレクトリと一時領域を `renameat2(RENAME_EXCHANGE)` で**原子的に入れ替える**。
   出力先 `sample-house/` は通常のディレクトリのままで、パスは変わらない。入れ替わった以前の成果物は `.sample-house.generations/` へ移して保持し、親ディレクトリを `fsync` する。
   出力先がまだない場合は、一時領域を出力先へ `renameat2(RENAME_NOREPLACE)` で移す（既存のものを上書きしない）。
   **どちらも使えない場合（`EINVAL`・`ENOSYS`・`EOPNOTSUPP`）は公開せずに失敗し（63）、既存の成果物を維持する**（存在を確認してから `rename` する方法や、
   2 回の `rename` で入れ替える方法は、確認と `rename` の間の置き換えや、出力先が存在しない時間が生じるため使わない）。公開中は SIGINT・SIGTERM を無視する（処理は短時間）
4. 公開後に、出力先の目印の実行 ID と 3 ファイルの SHA256 が検証したものと一致することを確認する
5. Unity のシーン生成の直前に、出力先の目印の実行 ID と FBX の SHA256 が今回のものと一致すること、FBX が通常のファイルであることを再確認する（一致しなければ 64 で、Unity は実行しない）。
   Unity に渡すパス（`-sampleHouseFbx .../sample-house/sample_house.fbx`）は従来どおり

**失敗・タイムアウト・中断時**:

- Blender の異常終了（63）、検証の失敗（63・64）、タイムアウト（67）、SIGINT・SIGTERM（130・143）では、既存の成果物は変更しない。
  終了時の後片付けで、今回の一時領域だけを削除する（パスが今回の実行 ID のもので、通常のディレクトリで、目印の実行 ID が今回のものである場合だけ）
- 入れ替えた後に中断した場合、一時領域のパスには以前の成果物が入っている（目印が今回のものではない）ため、削除しない
- 公開処理の失敗は、公開の確定点（下記）の前か後かで区別して報告する
- SIGKILL・VM 交換・再起動（終了処理が動かない）: 入れ替えは 1 回のシステムコールで、途中の状態はない。出力先は、以前の成果物か、検証済みの新しい成果物のどちらかになる。
  一時領域は残り、次回の実行が事前確認で警告する（**自動では削除しない**。強制終了で残った新しい成果物か、入れ替え後の以前の成果物の可能性があるため、内容を確認して手動で削除する）。
  ファイルと目印は入れ替えの前に `fsync` するため、電源断などの後に、公開した出力先に中身のないファイルが残ることは想定していない（`rename` の原子性は可視性についてで、
  耐久性は `fsync` に依存する。入れ替え直後の親ディレクトリの `fsync` の前に電源断が起きた場合、再起動後は以前の成果物に戻っている可能性がある）

**公開の確定点と、確定前後の失敗**: 公開の確定点は `renameat2`（`RENAME_EXCHANGE`・`RENAME_NOREPLACE`）の成功で、その直後に公開処理が確定を記録する（`blender_publish.log` の `published`）。

| 時点 | 出力先 | 報告 | 一時領域のパス |
| --- | --- | --- | --- |
| 確定前の失敗（検証・目印の書き込み・権限の設定・`renameat2` の失敗・非対応、予期しない例外） | 変更していない | 「既存の成果物は変更していません」（63） | 今回の新しい成果物（目印が今回の実行 ID）。後片付けで削除する |
| 確定後の失敗（親ディレクトリの `fsync`、公開後の確認の不一致、予期しない例外） | 今回の世代に更新済み | 「公開は確定済み（出力先は今回の世代に更新済み）ですが、後続の処理に失敗しました」（63。Unity は実行しない） | 入れ替えの場合は以前の成果物。**削除しない** |
| 確定後に以前の成果物を `.sample-house.generations/` へ移せない | 今回の世代（検証済み） | 警告して続行（以前の成果物は一時領域のパスに残す） | 以前の成果物。**削除しない** |

確定したかどうかは、公開処理の記録に加えて、出力先の目印の実行 ID が今回のものかでも判定する（確定の直後に公開処理だけが強制終了された場合も、
「変更していない」と誤って報告せず、以前の成果物を削除しない）。確定を判定した時点で、一時領域のパスを削除の対象から外す。

**既存のディレクトリからの移行**: 特別な移行作業は不要。最初の実行で、既存の通常のディレクトリ（目印なし）と一時領域を原子的に入れ替え、
既存の成果物は `.sample-house.generations/legacy-<日時>/` に**そのまま**（ほかのファイルを含め、内容・権限を変えずに）保持する。出力先の権限・グループは引き継ぐ。
出力先がシンボリックリンク、またはディレクトリでない場合は、事前確認（ロックの取得前）で 60 で停止し、何も変更しない。

**以前の世代の保持**: 入れ替わった以前の成果物は `.sample-house.generations/<実行 ID または legacy-日時>/` に移し、**自動では削除しない**
（STEP 10-3c では、目印のない既存の成果物 `legacy-*` を含め、すべての世代を保持する）。公開のたびに 1 世代（3 ファイルと目印）ずつ増えるため、
不要になった世代は内容を確認して手動で削除する。保持数の上限の管理（自動の整理）は、ログ・成果物の保持の管理として STEP 10-3e で設計する
（検証と削除の間の変更で完全な世代を失わない方法を含めて検討する）。
`.sample-house.generations/` がシンボリックリンクなら事前確認で 60。

**互換性**:

- 出力先のパス・ファイル名、Unity に渡す FBX のパス、`run_blender_sample.sh` の使い方は変わらない（手動で `run_blender_sample.sh` を実行した場合は従来どおり出力先に直接書き込む）
- 出力先に目印 `.cc-muse-blender-generation`（実行 ID・作成日時・各ファイルの SHA256）が増える。出力先に置いていたほかのファイルは、新しい世代には引き継がれない（以前の世代に残る）
- 出力先を参照中の処理への影響: 入れ替えはディレクトリ単位で原子的なため、パスで参照する処理は以前の世代か新しい世代のどちらか一方を見る。
  開いていたファイルは以前の世代の置き場に移るだけで、削除されない。ただし、1 ファイルずつパスで開く処理は、入れ替えの前後で別の世代のファイルを開く可能性がある
  （パイプラインはロックで多重実行を防いでおり、Unity のシーン生成は公開の後に実行する）

**方式の比較**（採用: 通常のディレクトリのまま入れ替える方式）:

| 観点 | 採用: 一時領域と出力先ディレクトリの入れ替え（`RENAME_EXCHANGE`） | 不採用: 世代別ディレクトリ + シンボリックリンクの原子的な切り替え | 不採用: 3 ファイルを個別に `mv` |
| --- | --- | --- | --- |
| 既存の通常のディレクトリからの移行 | 移行不要（入れ替えるだけ） | 通常のディレクトリをシンボリックリンクに原子的に置き換えられず、移行中にパスが存在しない時間がある | 移行不要 |
| Unity が使う FBX のパス | 変わらない | 変わらない（リンク経由） | 変わらない |
| 公開途中の失敗・SIGKILL | 以前か新しいかのどちらか | 以前か新しいかのどちらか | 世代が混在する |
| シンボリックリンクの安全性 | 成果物のパスにリンクを使わない | 出力先がリンクになり、リンクを拒否する既存の確認や利用者の手順と衝突する | リンクを使わない |
| 対応していない環境 | 公開せずに失敗し、既存の成果物を維持する（63） | `rename` だけで実現できる | — |

**残るリスク**: Muse のファイルシステムが `RENAME_EXCHANGE`・`RENAME_NOREPLACE` に対応しない場合は、Blender の成果物を公開できない（毎回 63 で停止し、既存の成果物を維持する）。
その場合は設計上の課題として扱い、別の公開方式を検討する。検証から Unity の取り込みまでの間に、
パイプライン以外が出力先の FBX を置き換えると検出できない可能性がある（直前に SHA256 を照合するが、照合と Unity の読み取りの間は保証しない）。
以前の世代を自動では削除しないため、`.sample-house.generations/` は公開のたびに増える（手動で削除する。上限の管理は STEP 10-3e）。

### タイムアウト（STEP 10-3b）

Blender・Unity・ZIP 作成の処理ごとに上限時間を設け、ハングしても無期限に待ち続けないようにする。上限を超えた場合だけ終了コード **67** で停止する。
正常時の処理内容・終了コードは変わらない。

| 処理（ステップ） | 環境変数 | 既定値（秒） |
| --- | --- | --- |
| 2b. Unity 起動確認・ライセンスエラー検知 | `CC_MUSE_TIMEOUT_UNITY_STARTUP_SEC` | 900 |
| 3. Blender（FBX 生成） | `CC_MUSE_TIMEOUT_BLENDER_SEC` | 600 |
| 4. Unity（シーン生成） | `CC_MUSE_TIMEOUT_UNITY_SCENE_SEC` | 900 |
| 5. Unity（WebGL ビルド） | `CC_MUSE_TIMEOUT_WEBGL_SEC` | 3600 |
| 7. ZIP 作成 | `CC_MUSE_TIMEOUT_ZIP_SEC` | 300 |

- 値は 1〜604800（7 日）の整数（先頭の 0、符号、小数、空白、空文字は不可）。不正な値は事前確認で **60** で停止する（ロックの取得・履歴の記録の前。Unity・Blender は起動しない）。使用する値は事前確認でログに表示する。
- 例: `CC_MUSE_TIMEOUT_WEBGL_SEC=5400 bash scripts/run_pipeline.sh`
- 判定: `run_monitored` の監視ループ（1 秒間隔）で、処理の開始からの経過時間が上限に達してもコマンドが終了していなければタイムアウトとする（検知は最大で約 1 秒遅れる）。
  上限より前に終了した場合は通常どおり。タイムアウトは、コマンドの終了コード・Unity のライセンスエラーの検知（198）より優先する。
- 停止: 既存の `stop_child`・`stop_group` で、パイプラインが起動したプロセスグループだけを停止する（SIGTERM を送り、15 秒後も残れば SIGKILL）。
  グループ外のプロセス（別のセッションに移ったものを含む）は対象にしない。シグナルを送る前に、停止対象が起動したものと同一であることを確認する（下記）。
- 停止対象の同一性（PID・PGID の数値の一致だけでは停止しない）:
  - 起動時に、子プロセス（リーダー）の親がパイプライン自身であること、PGID・SID が自身の PID であること（`setsid` 済み）を確認し、`/proc/PID/stat` の starttime を記録する。
    監視中（1 秒ごと）は、リーダーが同じプロセスとして動いている間に、同じグループのメンバーの PID と starttime を記録する。
  - リーダーに直接シグナルを送るのは、bash がまだ回収していない子プロセス（`jobs -r`。回収前の PID は再利用されない）で、starttime・親が記録と一致する場合だけ。
  - グループに送るのは、グループのメンバーのうち少なくとも 1 つが、リーダーまたは記録済みのメンバー（PID・starttime が一致、所有者が同じ）である場合だけ
    （Linux では、メンバーが残っている間は PGID の番号は再利用されない）。SIGKILL の前にも再確認する。
  - SIGTERM の後に終了を確認できた場合は SIGKILL を送らない。リーダーが先に終了しても、記録済みのメンバーが残っていればグループを停止できる。
  - 確認できない場合（PID・PGID の再利用の疑い、識別情報を読めない、記録後に起動して記録済みのメンバーが残っていないなど）はシグナルを送らず、
    残っているプロセスをログ・`summary.txt` に「停止未完了」として記録する（タイムアウトの場合も終了コードは 67）。
  - 残るリスク: 同一性の確認からシグナルの送信までのごく短い間に、グループのメンバーがすべて終了し、同じ番号が別のプロセスグループに再利用されると、
    そのグループにシグナルが届く可能性は理論上残る（PID の一巡が必要で、現実的には起こりにくい）。pidfd によるグループへの送信は Linux 6.9 以降が必要なため採用していない。
- 記録: ログと `summary.txt` に、タイムアウトしたステップ（結果「タイムアウト」・終了コード 67）、上限秒数、実際の経過時間、停止処理の結果
  （「SIGTERM で停止した」「…SIGKILL で停止した」「停止できなかったプロセスがある（PID コマンド）」など）を記録する。停止できなかったプロセスがあれば、`ps` での確認を案内する。
- 実行履歴（`pipeline-history.tsv`）には通常の終了として `end`（`result=failure`、`exit_code=67`、`step` にタイムアウトしたステップ、`detail` は `-`）を記録し、
  `pipeline-current.state` を削除する。SIGINT・SIGTERM による中断（130・143、`result=interrupted`）や、VM 交換・SIGKILL による突然の終了（`end` がなく、次回の実行が `interrupted` を記録）とは区別できる。
- 成果物: タイムアウトしても既存の成果物の配置・置き換えの方式は変わらない。ZIP 作成のタイムアウトでは作成途中の一時 ZIP を削除し、既存の ZIP は変更しない。
  WebGL ビルドのタイムアウトでは、既存の成果物は `WebGLBuilder` の方式（一時ディレクトリにビルドし、成功時のみ入れ替える）で保護される。
- メモリ不足による自動停止は行わない（メモリは従来どおり計測・警告のみ）。
- 診断（調査用のログ。判定・シグナルの送信には影響しない）: タイムアウトの停止後に `停止処理の結果: STOP_RESULT=…、STOP_REMAINING=…` を記録する。
  停止を拒否した場合は、記録した識別情報（リーダーの PID・starttime・PGID）と、対象の現在の PID・親・PGID・SID・状態・starttime・UID を `停止の診断:` として記録する
  （コマンドライン引数は出力しない）。履歴に記録できなかった場合は、失敗した確認（`private_file_ok`・`validate_history`・追記）と理由を記録する（履歴の内容は出力しない）。
  終了済みで bash がまだ回収していないリーダー（starttime・親が一致するゾンビ）や、確認の間に回収されたリーダーは、残留として扱わない（シグナルは送らない）。

> **検証状況:** **STEP 10-3b の主要な正常系の Muse 実機検証は合格した**（2026-12-12、コミット `72f9fc3`。不正値の拒否と、既定のタイムアウトでの正常系の一気通貫実行。下記「Muse での検証結果（STEP 10-3b）」を参照）。
> **強制タイムアウトの Muse 実機検証は未実施**: Unity・Blender・ZIP 作成を実際にタイムアウトさせた場合の終了コード 67 とプロセスの停止、実際の Unity の SIGTERM・SIGKILL に対する挙動
> （SIGTERM で終了するまでの時間、SIGKILL が必要になるか、子プロセスの残留）、PID・PGID の再利用が実際に起きた場合の停止の拒否は、開発コンテナのスタブによるテストでのみ確認している。

#### Muse での検証結果（STEP 10-3b、コミット `72f9fc3`）

以下は Muse 実機での確認結果（2026-12-12、検証コミット `72f9fc3123c436847caea905acce4f763d54b535`）。開発コンテナのスタブによるテスト・GitHub Actions による確認（下記）とは区別して記載する。

**第 1 段階: 不正値の拒否**

| 項目 | 結果 |
| --- | --- |
| 事前の確認 | `scripts/` の全 18 ファイルの SHA256 が検証コミットと一致、main はクリーン、`bash -n` 成功、5 種類のタイムアウトの既定値・環境変数を確認 |
| 実行 | `CC_MUSE_TIMEOUT_ZIP_SEC=0` を指定して 1 回実行 |
| 結果 | 終了コード 60。事前確認で停止（実行時間 0 秒） |
| 副作用がないこと | Blender・Unity は起動せず、WebGL ビルドも実行していない。実行履歴は変更なし、`pipeline-current.state` は作成されていない。既存の ZIP の SHA256 は一致（変更なし） |
| 後片付け | 両方のロックを解放、関連プロセスの残留なし |

**第 2 段階: 正常系の回帰（既定のタイムアウト）**

事前に Unity ライセンスを復旧した（終了コード 0、Unity Personal・Assigned、`license_recovery=completed`、所要 22 秒）。

| 項目 | 結果 |
| --- | --- |
| パイプライン | 終了コード 0、全体 322 秒（run_id `20261212_123117_12239`、ログ `~/workspace/logs/cc-muse/pipeline/20261212_123117_12239/`） |
| 各ステップ | Unity 起動確認 26 秒、Blender 5 秒、Unity シーン生成 10 秒、WebGL ビルド 278 秒、ZIP 作成 1 秒 |
| タイムアウト | 既定値（環境変数の指定なし）を使用。タイムアウト（67）の誤検知なし、タイムアウトによるプロセスの停止なし |
| WebGL ビルド | `summary.txt`: ピークメモリ 1,457 MiB、最小 MemAvailable 173 MiB、最大スワップ使用量 536 MiB |
| ZIP | 4,011,914 バイト、17 ファイル、testzip 正常、SHA256 `d600eb0a9970472cc3a9faa17d1f225bbf3acb4d7171aeb4c6f9950837501901` |
| 履歴 | `start`・`end` が各 1 件、全レコード 16 列、`result=success`・`exit_code=0`、ZIP の SHA256 を記録、WebGL のピークメモリ 1,457 MiB・最小 MemAvailable 172 MiB・最大スワップ 535 MiB。STEP 10-3a の過去 2 組の記録も保持 |
| 状態ファイル | `pipeline-current.state` は正常に削除 |
| 最終確認 | 両方のロックを解放、関連プロセスの残留なし、Git はクリーン、boot_id は実行の前後で同じ |

既定値は、今回の実測（WebGL ビルド 278 秒、Unity 起動確認 26 秒、Blender 5 秒）に対しても十分な余裕がある。WebGL ビルド中の最小 MemAvailable は 173 MiB だった。

**メモリ値の差（1 MiB）について**: 最小 MemAvailable と最大スワップは、`summary.txt`（173・536 MiB）と履歴（172・535 MiB）で 1 MiB 異なり、ピークメモリは一致した（1,457 MiB）。
STEP 10-3a の検証結果と同じく、`summary.txt` は四捨五入（`fmt_mib`）、履歴は切り捨て（`kib_to_mib`）で同じ KiB の値から換算しており、端数が 0.5 MiB 以上の場合だけ 1 MiB 異なる。
今回の差はこの丸め方の違いと整合する（元の KiB の値は記録していないため、断定はしていない）。STEP 10-3d から、元の KiB の値を `pipeline.log` の `計測値（KiB）` に記録する（「メモリの診断（STEP 10-3d）」の「MiB の単位と丸め」）。

**開発コンテナ・GitHub Actions での確認**（Muse 実機ではない）:

- 開発コンテナのスタブによるテスト: `test_run_pipeline_timeout.sh`（28 ケース。各処理のタイムアウト・67、SIGTERM・SIGKILL による停止、同一性を確認できない場合の停止の拒否、
  end を記録できない場合の状態ファイルの保持、残留プロセスなし）、`test_run_pipeline_history.sh`（59）、`test_run_pipeline_restore_lock.sh`（43）、`test_restore_environment.sh`（910）がすべて成功
- GitHub Actions（run 48920880840、ワークフロー `container-tests`、`ubuntu-24.04`）: `test_restore_unity_license.sh` 108/108、`test_restore_integration.sh` 23/23、
  `test_m0_isolation_check.sh` 26/26、ShellCheck（`run_pipeline.sh`・`test_run_pipeline_timeout.sh`・`test_run_pipeline_restore_lock.sh`）指摘なし、ジョブ全体 success

**既知の制約**: 開発コンテナの ZIP 作成のタイムアウトのスタブテストで、end の記録の失敗とプロセスの残留が間欠的に 2 回発生した。根本原因は特定できていない
（以降の再現試験では発生していない）。履歴の記録の失敗理由・停止の拒否の診断をログに出すようにしたため、再発時はそのログで調査する。

**Muse 実機で未検証**（開発コンテナのスタブによるテストでのみ確認）:

- Unity・Blender・ZIP 作成の強制タイムアウト（実際に上限を超えさせた場合）
- 終了コード 67 とプロセスの停止（SIGTERM・SIGKILL）、`summary.txt`・履歴への記録
- 実際の Unity の SIGTERM・SIGKILL に対する挙動（終了までの時間、SIGKILL が必要になるか、子プロセスの残留）
- PID・PGID の再利用が実際に起きた場合の停止の拒否（開発コンテナでは、テスト用の失敗点で模擬した）

### 実行履歴と中断の検知（STEP 10-3a）

実行の開始・終了を実行履歴に記録し、実行中は状態ファイルを置く。VM 交換や SIGKILL などで終了処理が動かなかった実行は、
状態ファイルが残ることで次回の実行が検知する。記録するのは、復旧のロックとパイプラインのロックを取得し、
復旧セッションの確認を通過した後だけ（ロックの競合・復旧の進行中で止まった実行は記録しない）。

> **検証状況:** 2026-12-11〜12 に Muse で、異常終了（198）と正常終了（0）の履歴の記録、新しいログの権限を確認した（主要な実機検証は合格。下記「Muse での検証結果（STEP 10-3a）」を参照）。
> 中断の検知（VM 交換・同じ boot での異常終了）、実際の SIGINT・SIGTERM、不正な履歴・状態ファイルと run_id の重複の拒否は、開発コンテナのスタブでのみ確認しており、Muse では未検証。

| ファイル | 内容 | 権限 |
| --- | --- | --- |
| `/home/hatch/workspace/state/cc-muse/pipeline-history.tsv` | 実行履歴（追記のみ。自動では削除しない） | 0600（ディレクトリ 0700） |
| `/home/hatch/workspace/state/cc-muse/pipeline-current.state` | 実行中の状態（キー<TAB>値）。各ステップの開始時に一時ファイルへ書いてから置き換える。終了の記録後に削除する | 0600 |

実行履歴（TSV、1 行目は列名の見出し行。形式のバージョンは 1）:

| # | 列 | 内容 |
| --- | --- | --- |
| 1 | `version` | 形式のバージョン（`1`） |
| 2 | `event` | `start` / `end` / `interrupted` |
| 3 | `run_id` | 実行 ID（`<日時>_<PID>`。ログディレクトリ名と同じ） |
| 4 | `recorded_at` | 記録した時刻（ISO 8601、タイムゾーン付き） |
| 5 | `boot_id` | 実行した起動の boot_id（`interrupted` では前回の実行の boot_id） |
| 6 | `git_sha` | 使用したコミット（`start` では未確定のため `-`） |
| 7 | `result` | `end`: `success` / `failure` / `interrupted`（SIGINT・SIGTERM）。`interrupted`: `vm_swap_or_reboot` / `abnormal_exit` |
| 8 | `exit_code` | `end` の終了コード（既存の終了コードそのまま） |
| 9 | `step` | 最終ステップ（`end`）、開始時のステップ（`start`）、前回の実行の最後に記録されたステップ（`interrupted`） |
| 10 | `elapsed_sec` | 経過時間（秒） |
| 11〜13 | `webgl_peak_mib`・`webgl_min_avail_mib`・`webgl_max_swap_mib` | WebGL ビルドのピークメモリ（子プロセス込み）・最小 MemAvailable・最大スワップ使用量（MiB。WebGL ビルドまで進まなければ `-`） |
| 14 | `zip_sha256` | 作成した ZIP の SHA256（ZIP を作成しなければ `-`） |
| 15 | `log_dir` | ログディレクトリ |
| 16 | `detail` | `end`: 中断のシグナル名（`SIGINT` / `SIGTERM`）。`interrupted`: 検知した実行（`detected_by=<run_id>`） |

イベントの種類:

| event | 記録する時点 |
| --- | --- |
| `start` | 事前確認でロックを取得し、前回の実行を確認した後 |
| `end` | 終了処理（`on_exit`）。正常終了・失敗・SIGINT（130）・SIGTERM（143）のいずれも記録する |
| `interrupted` | 次回の実行が、前回の実行の状態ファイルが残っていることを検知したとき（同じ `run_id` には 1 件だけ） |

**履歴の検証**: 履歴を読み取る・追記する前に、ファイル全体を検証する。不正な点があれば 60 で停止し、行番号と理由を表示する
（自動では修復・削除・上書きしない。追記の直前に不正になっていた場合、`end` は追記せず「end を記録できなかった」扱いにする）。

| 対象 | 正しい条件 |
| --- | --- |
| ファイル全体 | 1 行目が見出し行と一致、最後が改行で終わる、タブ・改行以外の制御文字がない |
| 列 | 各行がちょうど 16 列で、空の列がない（値がない列は `-`） |
| `version`・`event` | `1`。`start` / `end` / `interrupted` のいずれか |
| `run_id`・`recorded_at`・`boot_id` | `<8 桁>_<6 桁>_<数字>`・`YYYY-MM-DDThh:mm:ss±hhmm`・UUID（小文字の 16 進数） |
| `git_sha`・`zip_sha256`・メモリの 3 列 | `-` または 40 桁の 16 進数・`-` または 64 桁の 16 進数・`-` または整数 |
| `log_dir` | `-` ではない |
| `start` | `result`・`exit_code`・`detail` が `-`、`elapsed_sec` が整数 |
| `end` | `result` が `success`（`exit_code` 0）/ `failure`（0 以外）/ `interrupted`（0 以外、`detail` が `SIGINT` か `SIGTERM`）。`exit_code` は 0〜255、`elapsed_sec` は整数。`interrupted` 以外の `detail` は `-` |
| `interrupted` | `result` が `vm_swap_or_reboot` / `abnormal_exit`、`exit_code`・`elapsed_sec` が `-`、`detail` が `detected_by=<別の run_id>` |
| 同じ `run_id` の組み合わせ | `start`・`end`・`interrupted` はそれぞれ 1 件まで。`end`・`interrupted` は `start` より後の行で、`start` と同じ `boot_id`。`end` と `interrupted` の両方はない。今回の実行 ID の記録がまだない |

**読み取りの失敗と内容の不正の区別**: 検証の理由は、履歴を読み取れなかった場合（読み取りの失敗）と、読み取れたが内容が条件を満たさない場合（内容の不正）を区別して表示する。
読み取りに失敗した確認は通過させない。自動の再試行はせず、検証の条件・履歴の形式は変えない。

| 区別 | 理由の例 |
| --- | --- |
| 読み取りの失敗 | `見出し行を読み取れません（開けません: <理由>）`、`見出し行を読み取れません（読み取りエラー: Input/output error）`、`見出し行を読み取れません（シグナルで中断されました…）`、`最後の 1 バイトを読み取れません（tail: <理由>）`、`制御文字の確認でファイルを読み取れません（tr: <理由>）`、`レコードの確認でファイルを読み取れません（awk の終了コード N: <理由>）` |
| 内容の不正 | `見出し行（形式・バージョン）が想定と異なります（長さ N バイト、期待 163 バイト。最初に異なる位置: K バイト目。CR: あり/なし、BOM: あり/なし）`、`見出し行が改行で終わっていません（ファイルの終わり。N バイト）`、`履歴が空です（見出し行がありません）`、`最後の行が改行で終わっていません…`、行番号付きのレコードの不正 |

- 実行の開始時: 読み取りの失敗は「実行履歴を読み取れません（理由）」、内容の不正は「実行履歴の内容が不正です（理由）」として 60 で停止する
- `end` などの追記の前: 「end を記録できなかった理由」に、読み取りの失敗は `validate_history（読み取りの失敗）: 理由`、内容の不正は `validate_history: 理由` と表示する。
  どちらの場合も `end` は追記せず、終了コードは変えず、状態ファイルに `finished` を残す（次回は 60）
- 見出し行が異なる場合も、行の内容そのものは表示しない（長さ・位置・CR・BOM の有無だけ）
- 理由の文言（`<理由>`）は、判定とは別に、ファイルを読み直して得る（診断用。読み直しに成功しても、確認は失敗のまま）
- 以前の版（STEP 10-3b まで）は、開けない・読み取りエラー・空・改行のない見出し行のいずれも「見出し行（形式・バージョン）が想定と異なります」と表示していた。
  その版で開けなかった場合だけ、端末の出力に `run_pipeline.sh: line <行番号>: <履歴のパス>: <理由>` が残る（パイプラインのログには残らない）

`start` だけで `end`・`interrupted` のない実行は、状態ファイルを手動で別名に移した場合に残るため許容する（前回の実行の状態ファイルがある場合は、その実行についてだけ「`start` が 1 件、`end` が 0 件」を確認する）。
無関係な `run_id` の行が壊れている場合も停止する。履歴は 1 実行あたり 2 行（数百バイト）のため、毎回全体を検証する。

状態ファイルのキー:

| キー | 内容 |
| --- | --- |
| `format_version` | 形式のバージョン（`1`） |
| `run_id`・`boot_id`・`git_sha` | 実行 ID・実行した起動の boot_id・使用するコミット（確定前は `-`） |
| `pid`・`pid_starttime` | 実行主体（`run_pipeline.sh`）の PID と、`/proc/PID/stat` の starttime（PID の再利用の判別に使う） |
| `started_at`・`started_epoch` | 開始時刻 |
| `step`・`updated_at` | 現在のステップ・更新時刻（各ステップの開始時に更新） |
| `log_dir` | ログディレクトリ |
| `phase`・`exit_code` | 通常は `running`・`-`。`end` を履歴に書けなかった場合だけ `finished` と終了コード |

記録しないもの: 認証情報、サインイン URL、ライセンスの内容、コマンドライン引数。

**前回の実行が完了していない場合**（状態ファイルが残っている）。次回の事前確認で、状態ファイルの形式・権限、履歴の `start`・`end`・`interrupted`、
現在の boot_id、前回の PID・starttime を確認する。

| 状況 | 動作 |
| --- | --- |
| boot_id が現在と異なる | 「VM 交換・再起動による中断の可能性」として `interrupted`（`vm_swap_or_reboot`）を記録し、状態ファイルを片付けて実行を続ける |
| 同じ boot_id で、前回の PID のプロセスがない、または別のプロセスに再利用されている（starttime が異なる） | 「前回実行の異常終了の可能性」として `interrupted`（`abnormal_exit`）を記録し、続ける。再利用されたプロセスには何もしない |
| 同じ boot_id で、同じ PID・starttime のプロセスが存在する | 前回の実行が終了していない可能性があるため 60 で停止（シグナルは送らない） |
| 既に `interrupted` を記録済み | 重複して記録せず、状態ファイルを片付けて続ける |
| 状態ファイルが壊れている・形式が不明・シンボリックリンク・権限や所有者が不正、履歴と整合しない（`start` がない、`end` がある、`end` を書けなかった記録がある）、履歴の見出し行・レコード・権限が不正（「履歴の検証」を参照）、現在の boot_id を読めない | 60 で停止し、手動での確認を案内する（自動では削除・上書きしない） |

ロックを取得できたことや boot_id が同じことだけでは、前回の実行が終了したと断定しない（記録は「可能性」として残す）。

**60 で停止した場合の確認方法**（Muse）:

```bash
cat /home/hatch/workspace/state/cc-muse/pipeline-current.state
tail -n 5 /home/hatch/workspace/state/cc-muse/pipeline-history.tsv
ps -o pid,lstart,args -p <状態ファイルの pid>
```

前回の実行が動いていないことを確認したうえで、状態ファイルを別名に移してから再実行する（記録として残す。削除はしない）。

```bash
mv /home/hatch/workspace/state/cc-muse/pipeline-current.state /home/hatch/workspace/state/cc-muse/pipeline-current.state.checked-$(date +%Y%m%d_%H%M%S)
```

履歴の見出し行・レコード・権限が不正な場合も、表示された行番号と理由をもとに内容を確認し、別名に移すか（新しい履歴は次回の実行が作る）、権限を 0600 に戻す（スクリプトは変更しない）。

**ログの権限**: 新しく作るログディレクトリ（実行ごと）は 0700、`pipeline.log`・`summary.txt`・各 `*.stdout.log` は 0600。
Unity の `-logFile`・Blender のログは 0700 のディレクトリの中に置くことで保護する。親ディレクトリ（`logs/cc-muse/pipeline`）は、
新規作成する場合だけ 0700 にする。既存の親ディレクトリ（Muse では 2770）と既存のログは変更しない。親ディレクトリが
シンボリックリンク、所有者が実行ユーザーでない場合は 60 で停止する。既存の親ディレクトリにその他（other）の権限がある場合（例: 755）は、変更せず警告して続ける。

#### Muse での検証結果（STEP 10-3a、コミット `00260b2`）

**STEP 10-3a の主要な Muse 実機検証は合格した**（異常終了（198）と正常終了（0）の履歴記録、ログの権限）。以下は Muse 実機での確認結果。
開発コンテナのスタブによるテスト（`test_run_pipeline_history.sh` の 59 ケース、すべて成功）とは区別して記載する。

**第 1 段階: 異常終了の履歴記録（2026-12-11）**

| 項目 | 結果 |
| --- | --- |
| ライセンスの判定 | 無効（74） |
| パイプライン | 終了コード 198、実行時間 4 秒（run_id `20261211_234006_3322`） |
| 履歴 | `start`・`end` が各 1 件、`end` は `result=failure`・`exit_code=198`、全レコード 16 列 |
| 状態ファイル | `pipeline-current.state` は削除済み |
| 後片付け | 両方のロックを解放、関連プロセスの残留なし、Git はクリーン、WebGL の ZIP は変更なし |
| ログの権限 | 既存の親ディレクトリ 2770（変更なし）、新しい実行ごとのディレクトリ 0700、`pipeline.log`・`summary.txt` 0600。`unity_startup_check.log`（Unity の `-logFile`）は 0660 だが、0700 のディレクトリの中にある。既存のログの権限・内容は変更なし |

**第 2 段階: 正常終了の履歴記録（2026-12-12）**

事前に Unity ライセンスを復旧した（終了コード 0、Unity Personal・Assigned、`verified`、`license_recovery=completed`）。

| 項目 | 結果 |
| --- | --- |
| パイプライン | 終了コード 0、実行時間 318 秒、全ステップ成功（run_id `20261212_002638_9498`） |
| WebGL ビルド | 267 秒。`summary.txt`: ピークメモリ 1,642 MiB、最小 MemAvailable 333 MiB、最大スワップ使用量 591 MiB |
| ZIP | 4,011,903 バイト、17 ファイル、testzip 正常、SHA256 `8ff64afb3e5ba602dc23a681414e44b844af289d1268ec1ca0d8cb4e484ffac4` |
| 履歴 | `start`・`end` が各 1 件、`result=success`・`exit_code=0`、WebGL のピークメモリ 1,641 MiB・最小 MemAvailable 332 MiB・最大スワップ 590 MiB、ZIP の SHA256 を記録。第 1 段階の `failure`・198 の記録も保持 |
| 最終確認 | 履歴は全レコード 16 列・ファイル 0600、`pipeline-current.state` は削除済み、新しいログディレクトリ 0700（`~/workspace/logs/cc-muse/pipeline/20261212_002638_9498/`）、`pipeline.log`・`summary.txt` 0600、両方のロックを解放、関連プロセスの残留なし、Git はクリーン、boot_id は実行の前後で同じ |

**メモリ値の差（1 MiB）について**: 第 2 段階では、`summary.txt` の WebGL ビルドの値（ピーク 1,642 MiB・最小 MemAvailable 333 MiB・最大スワップ 591 MiB）と、
履歴の値（1,641・332・590 MiB）がそれぞれ 1 MiB 異なる。上記は実測値をそのまま記録したもの。実装を読むと、両者は同じ測定値（KiB、WebGL ビルドの監視結果
`LAST_PEAK_KIB` などを `WEBGL_*_KIB` に複写したもの）から換算しており、換算の方法だけが異なる:
`summary.txt` は `fmt_mib`（awk の `printf "%.0f"`、四捨五入）、履歴は `kib_to_mib`（Bash の整数除算 `/ 1024`、切り捨て）。
KiB の値の端数が 0.5 MiB（512 KiB）以上であれば、表示は 1 MiB 異なる。3 つの値がすべて履歴の方が 1 MiB 小さいことはこの説明と矛盾しないが、
元の KiB の値は記録していないため、原因として断定はしていない（実装は変更していない）。

**Muse 実機で未検証**（開発コンテナのスタブによるテストでのみ確認）:

- VM 交換後の未完了の実行の検知（boot_id の不一致による `vm_swap_or_reboot`）
- 同じ boot での異常終了の検知（`abnormal_exit`。PID の再利用の判別を含む）
- 実際の SIGINT・SIGTERM による中断時の履歴の記録（`end` の `result=interrupted`）
- 不正な履歴・状態ファイルの拒否（60 で停止し、変更しないこと）
- run_id の重複の拒否

### 実行中のプロセスの確認

事前確認で全プロセスを調べ、Blender・Unity と並列に実行しないよう判定する。判定の基準は、プロセス名ではなく実行ファイルの実体パス（`/proc/PID/exe`）とし、docs/environment.md に記載したインストール先を使う。

| 設定（環境変数で変更可能） | 既定値 |
| --- | --- |
| `UNITY_INSTALL_DIR` | `/home/hatch/tools/unity/6000.3.10f1` |
| `BLENDER_INSTALL_DIR` | `/home/hatch/tools/blender/blender-4.5.17-linux-x64` |
| `UNITY_CLI_BIN` | `/home/hatch/tools/unity-cli/bin/unity` |

実行ファイルのパスを取得できる場合:

| 判定 | 条件 | 扱い |
| --- | --- | --- |
| Unity CLI 認証ブローカー | 実行ファイルの実体パスが `UNITY_CLI_BIN` の実体パスと一致し、かつコマンドラインが `unity --internal-auth-broker-serve` のみ（argv[0] のファイル名が `unity`、引数が `--internal-auth-broker-serve` の 1 つだけ） | 許可 |
| Unity CLI（上記以外） | 実行ファイルが `UNITY_CLI_BIN` と一致するが、コマンドラインが上記と異なる（ログイン処理など） | 停止 |
| Unity Licensing Client | `UNITY_INSTALL_DIR` 配下の `Unity.Licensing.Client` | 許可（常駐していても Editor の実行を妨げないため） |
| Unity Editor | `UNITY_INSTALL_DIR` 配下の `Unity`、またはインストール先の外にある実行ファイル名が `Unity` のもの | 停止 |
| Unity Editor 関連プロセス | `UNITY_INSTALL_DIR` 配下の上記以外の実行ファイル（シェーダーコンパイラ、WebGL ビルドのツールチェーンなど）、またはインストール先の外にある `UnityShaderCompiler` | 停止 |
| Blender | `BLENDER_INSTALL_DIR` 配下の実行ファイル（本体、内蔵 Python）、またはインストール先の外にある実行ファイル名が `blender` のもの | 停止 |
| 判別できない | インストール先の外にある `unity`・`Unity.Licensing.Client`、実行ファイルが削除・置換された（` (deleted)`）Unity・Blender の実行ファイル | 停止 |
| 対象外 | 上記以外（`unity-settings-daemon`、`unityhub`、`blender-thumbnailer` など名前が似ているだけのものを含む） | 判定しない |

実行ファイルのパスを取得できない場合（他のユーザーのプロセスで権限がない場合など）:

| 判定 | 条件 | 扱い |
| --- | --- | --- |
| Unity Licensing Client | コマンドラインの argv[0] が `UNITY_INSTALL_DIR` 配下の `Unity.Licensing.Client` で、プロセス名も `Unity.Licensing` | 許可 |
| 判別できない | argv[0] が Unity・Blender のインストール先や Unity CLI を指す、またはプロセス名が `Unity`・`unity`・`blender`・`Unity.Licensing`・`UnityShaderComp` のいずれか | 停止（認証ブローカーと同じコマンドラインでも、実行ファイルを確認できないため許可しない） |
| 対象外 | 上記以外（カーネルスレッドなど） | 判定しない |

`/proc/PID/comm` を読み取れない場合:

- PID のディレクトリや `comm` が存在しない場合は、判定中にプロセスが終了したものとして無視する
- 存在するが読み取る権限がない場合は、判別できないプロセスとして停止する

補足:

- Unity Editor は `unity-run`（`setpriv --reuid 0`）経由で root 権限で動くため、パイプラインを一般ユーザーで実行すると Editor やその子プロセスの実行ファイルのパスを取得できない。その場合も「判別できない」として停止する。また、`/home/hatch/bin/unity` 経由で起動した Editor のプロセス名は `unity`（小文字）になる
- 認証ブローカーを許可するのは、パイプラインと同じユーザー（または root でパイプラインを実行した場合）で動いていて実行ファイルを確認できる場合だけである
- プロセス名・実行ファイル名による判定は、Unity Editor・Blender 本体の実行ファイル名（`Unity`、`blender`）と、Unity の Linux 版 Editor に含まれる `UnityShaderCompiler`・`Unity.Licensing.Client`、Unity CLI の `unity` に限っている。Editor の子プロセスは、名前ではなくインストール先の配下にあることで判定する
- 判定に使うコマンドライン引数は、認証情報が含まれる可能性があるためログに出力しない（ログには PID、判定結果、実行ファイルのパス、プロセス名のみを出力する）
- 認証ブローカーと Licensing Client は許可するだけで、パイプラインが終了させることはない
- Licensing Client と UnityShaderCompiler の実際のプロセス名・配置は Muse ではまだ確認していない。異なっていた場合は「判別できない」として停止する（安全側）ため、ログに出力された実行ファイルのパスを確認する

### 検証用コピーの扱い

パイプラインが削除するディレクトリは、検証用コピーの固定パス `/home/hatch/workspace/tests/cc-muse/unity-repo-test` だけである（ほかに、パイプライン自身が作成した一時ディレクトリ `.unity-repo-test.staging.*` と一時 ZIP を、失敗・中断時に削除する）。それ以外のディレクトリは削除しない。

削除の前に次をすべて確認し、1 つでも満たさない場合は何も削除せずに終了コード 62 で停止する。

- 指定されたパス（`TEST_PROJECT`）が固定パスと文字列として一致する（末尾の `/` のみ許容）。相対パス、`..` を含むパス、別のディレクトリは受け付けない
- `/home/hatch`、`/home/hatch/workspace`、`/home/hatch/workspace/tests`、`/home/hatch/workspace/tests/cc-muse` と固定パス自体がシンボリックリンクでなく、実体パスが一致する
- 固定パスがファイルではない
- 既存のディレクトリが空であるか、次の条件をすべて満たす検証用の Unity プロジェクトである
  - `ProjectSettings/ProjectVersion.txt` がある
  - Git リポジトリ（`.git`）ではない
  - パイプラインが作成した目印ファイル `.cc-muse-test-copy` がある、または本リポジトリの Unity プロジェクトのコピー（`Assets/Editor/SampleHouseBuilder.cs` がある）である。後者は、パイプライン導入前に手順どおり手動で作成した検証用コピーからの移行用で、条件を満たせばそのまま作り直す

確認は事前確認（ステップ 1）と削除の直前の 2 回行う。作成手順は次のとおり。

1. `git archive` の内容を同じ親ディレクトリの一時ディレクトリ（`.unity-repo-test.staging.XXXXXX`）に取り出し、`ProjectVersion.txt` があることを確認する。取り出しに失敗した場合は一時ディレクトリを削除して停止する（既存の検証用コピーは変更しない）
2. 一時ディレクトリに目印ファイル `.cc-muse-test-copy`（コミット SHA と実行 ID）を書き込む
3. 上記の確認を再度行ってから既存のコピーを削除し、一時ディレクトリを固定パスへ移動する

検証用コピーは毎回作り直すため、Unity の `Library` も毎回作り直される（プロジェクトの初期化に時間がかかる）。SIGKILL などで後片付けができずに一時ディレクトリが残った場合は、次回の事前確認で警告する（自動では削除しない）。

### Unity 起動確認・ライセンスエラー検知

ステップ 2b では、検証用コピーで Unity を起動して終了するだけの処理を行う。目的は、Blender やシーン生成を実行する前に Unity が起動できることを確認し、ライセンスエラーを早い段階で検知することである（プロジェクトの初期化も兼ねる）。

- 終了コード `198`、または Unity のログにライセンスエラーを示すメッセージがある場合は、終了コード `198` で停止する（後述の「ライセンスが無効な場合」を参照）
- 同じ検知は、シーン生成・WebGL ビルドの各 Unity 実行でも行う
- 終了コード `0` は、その時点で Unity が起動できたことを示すだけで、ライセンスが後続のステップや将来にわたって有効であることは保証しない
- Unity の起動が 1 回増えるため、その処理時間とピークメモリをサマリーの表と注記に記録する
- 再認証や自動再試行は行わない

### 失敗時の挙動

- 失敗したステップ名、終了コード、ログディレクトリを表示して停止し、後続のステップは実行しない
- 停止時にも、それまでの結果を含むサマリーを出力する
- Unity が返した終了コード（`SampleHouseBuilder` の 1〜7、`WebGLBuilder` の 1・2・20〜26）はそのままパイプラインの終了コードになる
- Blender の処理・検証・公開が失敗しても、既存の Blender の成果物は残る（実行ごとの一時領域に生成し、3 ファイルの検証後にだけ入れ替えるため。「Blender 成果物の保護（STEP 10-3c）」を参照）
- WebGL ビルドが失敗しても、既存の正常な WebGL 成果物は残る（`WebGLBuilder` が一時ディレクトリにビルドし、成功時のみ入れ替えるため）。ZIP も成功時のみ置き換える
- SIGINT（Ctrl+C）・SIGTERM を受けた場合の後処理は「中断時の後処理」を参照

### 中断時の後処理

Blender、Unity、ZIP 作成（python3）は、それぞれ `setsid` で独立したプロセスグループとして起動する。SIGINT・SIGTERM を受けた場合は次の順に後処理を行い、終了コード 130 / 143 で終了する。

1. 実行中のプロセスグループに SIGTERM を送り、15 秒以内にグループ内のプロセスがすべて終了しなければ SIGKILL を送る
   - 停止の判定はグループのリーダー（unity-run など）ではなく、グループに属するプロセスの有無で行う。リーダーが先に終了しても、同じグループに残った子プロセスを停止する
   - シグナルは、起動時にリーダーの PID とプロセスグループ ID が一致することを確認したグループにだけ送る。パイプライン自身のプロセスグループ、PID 1 以下、不正な値には送らない
   - 起動の直後（リーダーの識別情報だけを記録し、`setsid` によるグループの確定を待っている間）に中断した場合も、停止の時点でグループを確定できれば（親・starttime・PGID・SID が一致）
     グループごと停止する（STEP 10-3c で修正。以前はリーダーだけを停止し、Blender などの子プロセスが残ることがあった）。
     このとき同一性を確認できない場合（識別情報を読めない、starttime などが一致しない）は、従来どおりシグナルを送らない（変更は停止時の再確認の条件 1 か所だけ）
2. 作成途中の一時 ZIP（`.sample-house-webgl.zip.tmp.<実行 ID>`。作成時の inode と一致するものだけ）、作成途中の検証用コピー（`.unity-repo-test.staging.*`）、今回の Blender の一時領域（`.sample-house.staging.<実行 ID>`。公開前のもの）を削除する
3. それまでの結果と「中断」の行を含むサマリーを出力する

また、各コマンドが正常に終了した後も同じグループにプロセスが残っていれば停止してから次のステップへ進む（Blender・Unity を並行させないため）。

既存の成果物への影響:

- Blender の成果物は一時領域に生成し、3 ファイルの検証後に出力先と原子的に入れ替えるため、中断しても既存の成果物は変更されない（「Blender 成果物の保護（STEP 10-3c）」を参照）
- ZIP は一時ファイルに作成して検証した後に置き換えるため、作成中の中断では既存の ZIP は変更されない。バックアップ・公開の処理（短時間）は SIGINT・SIGTERM を無視して最後まで行い、その後に中断する（公開の確定の有無をサマリーに記録する）
- WebGL 成果物は `WebGLBuilder` が一時ディレクトリ（`.sample-house-webgl.staging`）にビルドし、成功時のみ入れ替えるため、ビルド中の中断では既存の成果物は変更されない。入れ替えの最中に中断して成果物が退避ディレクトリ（`.sample-house-webgl.previous`）に残った場合は、次回の `WebGLBuilder` 実行時に出力先へ戻される。中断時にこれらのディレクトリが残っていればサマリーに表示する

パイプライン独自の終了コード:

| 終了コード | 意味 |
| --- | --- |
| 0 | 成功 |
| 1〜26 | Unity（`SampleHouseBuilder` / `WebGLBuilder`）の終了コード |
| 2 | 引数が不正 |
| 60 | 事前確認の失敗（コマンド・ファイルがない、別のパイプライン・Blender・Unity Editor とその関連プロセス・判別できないプロセスが実行中、環境復旧の実行中・復旧セッションの進行中、復旧の状態ファイル・ロックファイルを検証できない） |
| 61 | リポジトリの状態が不正（main でない、未コミットの変更がある、`origin/main` と一致しない、fetch/pull の失敗） |
| 62 | 検証用コピーの作成に失敗（固定パス以外の指定、シンボリックリンクなどの危険なパス、検証用コピーと確認できない既存ディレクトリ、`git archive` の失敗を含む） |
| 63 | Blender の処理が失敗（`run_blender_sample.sh` の失敗、FBX 以外の成果物の検証の失敗、一時領域の作成・成果物の公開の失敗を含む。既存の成果物は変更しない） |
| 64 | FBX の検証に失敗（存在しない、0 バイト、今回生成されていない、シンボリックリンク・ハードリンク、Unity に渡す前の SHA256 の不一致） |
| 65 | WebGL 成果物の検証に失敗 |
| 66 | ZIP の作成・検証に失敗 |
| 67 | 処理がタイムアウトした（Unity 起動確認・Blender・Unity シーン生成・WebGL ビルド・ZIP 作成。「タイムアウト（STEP 10-3b）」を参照） |
| 130 / 143 | SIGINT / SIGTERM による中断 |
| 198 | Unity のライセンスが無効 |

### ライセンスが無効な場合

Unity の終了コードが `198` の場合、またはログにライセンス無効を示すメッセージがある場合は、ライセンス無効として終了コード `198` で停止する。

- VM 交換などで machine-id が変わると、ライセンスが無効になる
- Unity CLI による正規の手順で再認証してから（ブラウザでのユーザー操作が必要）、パイプラインを再実行する。
  停止時に、`scripts/restore_environment.sh --check-only`（確認）と `scripts/restore_environment.sh --license-mode split`（復旧）を案内する
- このスクリプトは再認証を行わず、自動で再試行もしない。machine-id の変更やライセンス認証の回避は行わない
- 再認証の後に Unity CLI の認証ブローカー（`unity --internal-auth-broker-serve`）が残っていても、パイプラインは実行できる（「実行中のプロセスの確認」を参照）

### テスト（開発環境）

```bash
bash scripts/tests/test_run_pipeline_restore_lock.sh   # 環境復旧との排他・案内（Claude Code の作業コンテナ専用）
bash scripts/tests/test_run_pipeline_history.sh        # 実行履歴・中断の検知・ログの権限（同上）
bash scripts/tests/test_run_pipeline_timeout.sh        # 処理ごとのタイムアウト（同上。SIGKILL まで進むケースで約 20 秒かかる）
bash scripts/tests/test_run_pipeline_blender_publish.sh  # Blender 成果物の保護（同上）
```

`test_run_pipeline_blender_publish.sh` は、初回・既存のディレクトリからの移行・2 回目の公開、以前の世代を自動で削除しないこと（有効な世代・目印のない既存の成果物・ファイルの不足・SHA256 の不一致・
ハードリンク・SHA256 の記載のない目印・形式の不明な目印の世代を、公開を 2 回繰り返しても削除・変更しない）、Blender の異常終了・ファイルの欠損・空・古い・ディレクトリ・シンボリックリンク・ハードリンク・想定外のファイル、
一時領域の作成・検証・公開の失敗（テスト用の失敗点）、`RENAME_EXCHANGE`・`RENAME_NOREPLACE` が使えない場合（公開せずに既存の成果物を維持）、
公開の確定後の失敗（`fsync`・公開後の確認の不一致。公開済みとして報告し、以前の成果物を削除しない）、以前の成果物の移動の失敗、タイムアウト（67）、
SIGTERM（Blender の実行中、グループの確定前。確定前に同一性を確認できない場合はシグナルを送らない）、SIGKILL（Blender の実行中、入れ替えの前・後）と次回の実行、
公開後の FBX の置き換え・シンボリックリンク化（Unity に渡さず 64）、出力先・以前の世代の置き場のシンボリックリンク（60）を、擬似の成果物で確認する（Muse の実際の成果物は使わない）。
各ケースで、既存の成果物の内容・権限、一時領域の後片付け、Unity が受け取った FBX のパスと SHA256、履歴・状態ファイル・ロック、スタブの残留がないことを確認する。

`gnome-keyring-daemon` が必要な `test_restore_unity_license.sh`・`test_restore_integration.sh`・`test_m0_isolation_check.sh` と ShellCheck は、
GitHub Actions のワークフロー `.github/workflows/container-tests.yml`（使い捨ての `ubuntu-24.04` runner。シークレットを使わず、権限は `contents: read` のみ）でも実行する。
`scripts/` を変更する PR で自動的に実行され、終了コードと結果行（成功件数・失敗件数）が期待値と一致しない場合は失敗になる。

`test_run_pipeline_history.sh` は、start・end（正常・失敗・198）、SIGINT・SIGTERM（テストが起動したパイプラインにだけ送る）、前回の boot_id の不一致、
同じ boot での終了記録なし、PID の再利用、同じ識別情報のプロセスの存在、状態ファイルの破損・形式・権限・所有者・シンボリックリンク、
履歴との不一致、`interrupted` の重複防止、ロックの競合、履歴の書き込み失敗、状態の原子的な更新、新規ログの権限、既存ログの非変更、
履歴レコードの検証（列数の不足・超過、version・event・run_id・boot_id・exit_code の不正、必須の列の欠落、start・end・interrupted の重複、
end と interrupted の併存、過去の正しい interrupted の許容、無関係な run_id の壊れた行、実行中に壊された履歴、不正時に履歴・状態ファイルを変更しないこと）を確認する。

Unity（`unity-run`）と Blender をスタブに置き換え、テスト用の一時ディレクトリに偽の `/home/hatch` と boot_id を作って `run_pipeline.sh` を実際に実行する。
ロックの取得順序と保持、競合（復旧のロック・パイプラインのロック・同時起動・実行中の `restore_environment.sh`）、子プロセスへの fd 8・9 の非継承、
SIGTERM での解放、復旧セッションの各状態・boot_id の不一致・状態ファイルの破損や権限の異常、198 と環境に関する 60 の案内、Git の不一致（案内なし）、通常の一気通貫実行（回帰）を確認する。
スクリプトは、目印ファイルを置いたテスト用のルートを環境変数 `CC_MUSE_PIPELINE_TEST_ROOT` で指定した場合だけ、`/home/hatch`（検証用コピー・復旧の状態ディレクトリ）と
boot_id の読み取り先を置き換える（実環境では指定しない。`/home/hatch/tools` がある環境ではテストの実行を拒否する）。

### Muse での検証結果（STEP 7-5）

2026-12-09 に、Muse で main（`b6f5d2df3a421d649140b9bfbc756b63f0c41359`）の `scripts/run_pipeline.sh` を実行し、一気通貫で成功した。

全体:

| 項目 | 結果 |
| --- | --- |
| 終了コード | 0 |
| 処理時間 | 351 秒 |
| 最新 main の確認 | 通常の `git fetch` で実施（`--skip-fetch` は不使用） |
| 実行後の `git status` | クリーン |

ステップごとの計測値（ピークメモリは子プロセス込み、1 秒間隔のサンプリング）:

| ステップ | 処理時間 | ピークメモリ | 最小 MemAvailable | 最大スワップ使用量 |
| --- | --- | --- | --- | --- |
| 2b. Unity 起動確認・ライセンスエラー検知 | 34 秒 | 722 MiB | 331 MiB | 440 MiB |
| 3. Blender（FBX 生成） | 5 秒 | 270 MiB | 802 MiB | 442 MiB |
| 4. Unity（シーン生成） | 17 秒 | 665 MiB | 766 MiB | 453 MiB |
| 5. Unity（WebGL ビルド） | 287 秒 | 1,465 MiB | 198 MiB | 497 MiB |
| 7. ZIP 作成 | 2 秒 | 17 MiB | 1,413 MiB | 479 MiB |

WebGL ビルドでは MemAvailable が 198 MiB まで下がり、スワップも使用している。ビルド中は他の処理を実行しないこと。

成果物:

| 項目 | 結果 |
| --- | --- |
| BuildReport | Succeeded（ビルド本体 268.1 秒、エラー 0 件、警告 0 件） |
| WebGL 成果物 | 12.52 MB |
| ZIP | 4,011,909 bytes、17 ファイル、完全性チェック成功 |
| ZIP の SHA256 | `9417f5aae8d6c8bca758cfcc0cdac4908bc20988ead22b84a55ff216e76c1601` |

その他の確認結果:

- `SampleHouseBuilder.Run`、`WebGLBuilder.Run` ともに成功し、Unity 6000.3.10f1 での実コンパイルにも成功した
- WebGL 設定（`PlayerSettings.WebGL`）はビルド後に元の値へ戻っていた
- 一時ディレクトリ・退避ディレクトリ・一時 ZIP は残っておらず、Blender・Unity Editor の不要なプロセスも残っていなかった
- VM 交換によりライセンスの再有効化が必要だった。Unity CLI と一時キーリングによる正規の手順で再有効化に成功した
- 事前確認で、Unity CLI の認証ブローカー（`unity --internal-auth-broker-serve`、RSS 約 23 MiB）が Unity Editor として誤検知され、終了コード 60 で停止した。このときは不要になった認証ブローカーを終了してから実行して成功した。この誤検知は、事前確認で認証ブローカーを判別して許可するよう修正した（「実行中のプロセスの確認」を参照）
- Unity が初回のビルドで `ProjectSettings.asset` に書き込んだ既定値（6 項目）は、本リポジトリに反映した（「検証状況」を参照）

未検証の事項:

- プロセス判定を修正した版のスクリプトによる Muse での再実行（認証ブローカー・Licensing Client が実行中の状態、パイプラインを一般ユーザーで実行した場合の判定を含む）。
  STEP 10-2 の検証（2026-12-11）で、修正版を含むスクリプトによる正常系の実行には成功した。認証ブローカー・Licensing Client が実行中の状態での判定と、一般ユーザーでの実行は未検証のまま
- 異常系の Muse での実行（未コミットの変更がある状態、WebGL ビルド中・ZIP 作成中の Ctrl+C、Blender・Unity の失敗、ライセンス無効など）
- 既存の検証用コピー・成果物がある状態での 2 回目の実行（STEP 10-2 の検証では第 2-C 段階・第 2-D 段階で続けて終了コード 0 となったが、成果物の入れ替えそのものを確認した記録はない）
- 今回生成した WebGL 成果物（ZIP）の Windows PC での表示確認

## ログ・成果物の保持管理（scripts/prune_outputs.sh）

パイプラインのログ・Blender の旧世代・残った一時ファイルについて、保持すべきものと削除候補・回収候補を判定して表示し（`--report`・`--dry-run`。STEP 10-3e-2）、
明示的に `--apply` を指定した場合だけ、削除候補を削除し、回収候補を回収する（STEP 10-3e-3）。
**`--apply` は自動では実行しない**（`run_pipeline.sh` などからは呼ばない。既定で無効）。`--report`・`--dry-run` は従来どおり読み取り専用。

### 使い方

```bash
cd /home/hatch/workspace/repositories/cc-muse
scripts/prune_outputs.sh --report     # 対象ごとの件数・使用容量・保護の理由・将来の削除候補・ディスクの空き容量・判定不能
scripts/prune_outputs.sh --dry-run    # 1 件ごとの判定（TSV）
scripts/prune_outputs.sh --dry-run | awk -F'\t' '$10 == "candidate" || $10 == "adopt_candidate"'   # --apply の対象だけ
scripts/prune_outputs.sh --apply      # 削除・回収を実行する（明示した場合だけ。「--apply（STEP 10-3e-3）」を参照）
```

`--report`・`--dry-run`（読み取り専用）:

- 結果は標準出力にだけ表示する。ログファイル・ジャーナルも作らない
- ファイル・ディレクトリの作成・書き込み・削除・rename・unlink をしない。`python3 -I -B`（`.pyc` も書かない）で実行し、シンボリックリンクは辿らない
- **atime（最終アクセス時刻）は更新され得る**: ディレクトリの一覧・ファイルの読み取り（Blender の旧世代の SHA256 の計算を含む）により、マウントの設定（`relatime` など）によっては atime が更新される。
  ファイルの内容・名前・mtime・ctime は変更しないが、「ファイルシステムを一切変更しない」ことは保証しない（`O_NOATIME` は使っていない）
- ロックは取得しない（実行中のパイプライン・復旧を妨げないため）。そのため、**パイプラインの実行中は、複数のファイル（履歴・状態ファイル・ログディレクトリ）を読む間の一貫性を保証しない**（スナップショットではない）。
  正確な結果が必要な場合は、パイプライン・復旧を実行していないときに使う
- 対象のディレクトリは `/home/hatch/workspace` の下の固定のパスで、引数・環境変数では指定できない。パイプラインを `LOG_ROOT`・`BLENDER_OUTPUT_DIR`・`ZIP_PATH` などの環境変数で既定以外のパスにして実行した場合、その成果物はこのコマンドの対象外になる
- 終了コード: 0 = 判定・表示した（判定不能があっても 0）、2 = 引数が不正、1 = 予期しないエラー（何も変更していない）、141 = 出力先が途中で閉じられた（`head` へのパイプなど）
- `run_pipeline.sh` からは呼び出さない（単独のコマンド）
- `decision` の `candidate`・`adopt_candidate` は、`--apply` が削除・回収の計画に含めるものと一致する（`--apply` と同じ判定のモジュールで計算する。`--apply` は実行の直前にもう一度判定する）

### 対象と保持の条件（暫定値。Muse の容量の実測後に確定する）

| 対象 | パス |
| --- | --- |
| パイプラインのログ | `/home/hatch/workspace/logs/cc-muse/pipeline/<実行 ID>/` |
| Blender の旧世代 | `/home/hatch/workspace/output/cc-muse/blender/.sample-house.generations/<実行 ID または legacy-日時>/` |
| 残留 staging（Blender） | `/home/hatch/workspace/output/cc-muse/blender/.sample-house.staging.*` |
| 残留一時 ZIP | `/home/hatch/workspace/output/cc-muse/unity/.sample-house-webgl.zip.tmp`、`.sample-house-webgl.zip.tmp.*`、`.sample-house-webgl.zip.previous.tmp.*` |

**パイプラインのログ**: 次のどれかに当てはまれば保護する。

- 新しい順に 20 件以内。順序は実行 ID の日時順で、同じ日時なら PID の大きい順
- 作成から 24 時間未満。実行 ID の日時と中の最新の更新時刻で判定する
- 日時が未来（5 分以上先）
- 最新の success、最新の failure、最新の interrupted（それぞれ履歴の順で最後のもの）
- 履歴に start だけがある（end・interrupted がない）
- `pipeline-current.state` から参照されている
- `.cc-muse-keep` がある
- 構成が想定外のもの:
  - シンボリックリンク、特殊ファイル、通常のファイル
  - 別のファイルシステム、所有者が実行ユーザーでない
  - 名前が実行 ID の形式でない
  - 中にシンボリックリンク・特殊ファイル・別のファイルシステム・他の所有者のものがある、または 4 階層より深い

どれにも当てはまらない場合だけ、次の条件で将来の削除候補にする。

| 履歴上の結果 | 候補になる経過日数（実行 ID の日時から） |
| --- | --- |
| success | 30 日以上 |
| failure・interrupted（end の interrupted、interrupted の記録の vm_swap_or_reboot・abnormal_exit） | 90 日以上 |
| 履歴にない（`unrecorded`。ロックの取得前に終了した実行など） | 30 日以上 |

**Blender の旧世代**:

- 公開中の `sample-house/` は対象外
- legacy 世代（`legacy-*`）は常に保護する
- 次の世代は保護する（有効な管理世代として数えない）:
  - 目印（`.cc-muse-blender-generation`）がない、または不完全（format_version・run_id・created_at・3 ファイルの SHA256 のどれかが欠ける）
  - 目印の run_id が名前と一致しない
  - SHA256 が目印と一致しない
  - ファイルが欠けている、または想定外のファイルがある（3 ファイルと目印以外）
  - シンボリックリンク、所有者が実行ユーザーでない、別のファイルシステム
  - 名前が想定の形式でない
  - `.cc-muse-keep` がある
- 有効な管理世代を目印の `created_at` の新しい順に並べ、次の条件で判定する:

| 条件 | 判定 |
| --- | --- |
| 1・2 世代目（直前の 2 世代） | 保護 |
| 3〜5 世代目（最新 5 世代） | 保護 |
| 作成から 14 日未満 | 保護 |
| 作成日時が未来 | 保護 |
| 上記以外（6 世代目以降で、14 日以上経過） | 将来の削除候補 |

**ログ・旧世代の追加の確認**（`--apply` の判定。dry-run にも反映する）: 上の条件で候補になっても、次のどれかに当てはまれば保護する（理由 `apply_check`）。
- `pipeline-current.state` がある
- 判定不能のログがある（ログの場合。1 件でもあれば、すべてのログを削除しない）
- fd 基準の再検証で、種類・所有者・ファイルシステム・中身の構成・目印・SHA256 が一致しない
- 旧世代の場合: 候補を除くと、有効な管理世代が 5 世代未満になる

**残留一時 ZIP**（`.sample-house-webgl.zip.tmp`、`.sample-house-webgl.zip.tmp.<実行 ID>`、`.sample-house-webgl.zip.previous.tmp.<実行 ID>`）は、次の条件をすべて満たすものだけを削除候補（`candidate`）にし、それ以外は報告のみ（`report_only`）とする。
- 経過が 7 日以上（`max(mtime, ctime)` から。ctime により、mtime を古く書き換えたものは候補にならない）。未来の日時ではない
- 通常のファイルで、所有者が実行ユーザー、ZIP のディレクトリと同じファイルシステム、リンク数が 1
- 現在の ZIP・`.sample-house-webgl.zip.previous` と同じファイル（dev・inode）ではない
- `pipeline-current.state` がない

**残留 staging（Blender）**: 公開後に残った旧世代（`renameat2(RENAME_EXCHANGE)` の後、generations への移動の前に止まったもの）と識別できたものだけを回収候補（`adopt_candidate`）にし、`--apply` で `.sample-house.generations/<目印の run_id>` へ移動する（削除はしない）。識別の条件はすべて満たす必要がある。
- `pipeline-current.state` がない
- 通常のディレクトリで、所有者が実行ユーザー、同じファイルシステム、`.cc-muse-keep` がない
- 中身がちょうど 3 ファイルと目印で、すべて通常のファイル、リンク数 1
- 目印が完全（format_version 1・run_id・created_at・3 ファイルの SHA256）で、SHA256 が一致する
- 目印の run_id が staging の名前の実行 ID と**異なる**（同じなら、公開前に止まった未公開の成果物として触れない）
- 公開中の `sample-house` の目印の run_id が staging の名前の実行 ID と**同じ**（その実行が入れ替えを完了したことを示す）で、staging の created_at が公開中のものより古い
- 移動先（`.sample-house.generations/<目印の run_id>`）に何もない（上書き・別名への変更はしない）。generations が通常のディレクトリとして存在する
- 作成・更新から 1 時間以上

未公開・不完全・識別できない staging は、移動も削除もしない（報告のみ。理由のコード `staging_unpublished`・`staging_incomplete`・`staging_unidentified`）。

**常時保護**（判定の対象にせず、存在すれば報告だけする）:
- 状態ディレクトリの全体: `pipeline-history.tsv`、`pipeline-current.state`、`pipeline-current.state.checked-*`、`state-backups`、`license-restore`、そのほかの復旧の状態
- `logs/cc-muse/restore`（復旧のログ）、`.run_pipeline.lock`
- 公開中の Blender の成果物、公開中の WebGL の成果物、現在の ZIP、`.sample-house-webgl.zip.previous`
- WebGLBuilder の管理下の `.sample-house-webgl.staging`・`.sample-house-webgl.previous`

### 判定不能の場合（保護側に倒す）

次の場合は、**すべてのログを判定不能**（`undetermined`）とし、削除候補にしない。理由は report・dry-run の注記と各行に表示する。

- 実行履歴がない・読めない（通常のファイルでない、シンボリックリンク、所有者が異なる、読み取りエラー）
- 実行履歴の形式が不正。`run_pipeline.sh` の履歴の検証と同じ規則で判定する（見出し行、改行での終わり、制御文字、列数、各列の形式、start・end・interrupted の整合）
- `pipeline-current.state` があるのに解釈できない（行・キーの形式、重複、format_version、run_id、log_dir）

- 履歴・状態ファイルの `log_dir`（ログディレクトリの参照）が、実行 ID と対応しない。次の条件をすべて満たさない場合は矛盾として扱う:
  - 絶対パスで、空の要素・`.`・`..` を含まず、`/` で終わらない
  - 固定のログの親（`/home/hatch/workspace/logs/cc-muse/pipeline`）の直接の子である。文字列で比べ、シンボリックリンクを経由したパスは別のパスとして扱う
  - 名前が、その記録の run_id と一致する
  - 同じ run_id の記録（start・end・interrupted）で同じである

  別の実行のログを参照している、親の外を参照している、などの場合に、参照されている実際のディレクトリを誤って「履歴にない古いログ」として候補にしないためである。
  パイプラインを `LOG_ROOT` で既定以外のパスにして実行した記録がある場合も矛盾となり、すべてのログが判定不能になる。

ログ・旧世代の置き場が通常のディレクトリでない場合や、中を読めない場合も判定不能とし、中を調べない。

### `.cc-muse-keep` の扱い

調査中などで残しておきたいログディレクトリ（または Blender の旧世代）には、空のファイル `.cc-muse-keep` を置く。

```bash
touch /home/hatch/workspace/logs/cc-muse/pipeline/<実行 ID>/.cc-muse-keep
```

置かれている間は、ほかの条件に関係なく保護する（理由 `keep_mark`）。保護をやめるときは、そのファイルを手動で削除する。このコマンドが `.cc-muse-keep` を作成・削除することはない。

### 出力形式

**--report**: 人が読むための形式。次の内容を表示する。
- 判定の基準時刻と、`/home/hatch` のディスクの空き容量
- 注記（取得元がない・判定不能の理由）
- 対象ごとの件数（中の項目数）、使用容量、将来の削除候補（件数・容量・一覧）、保護の件数と理由ごとの件数、判定不能とその理由、報告のみの一覧

**--dry-run**: 機械処理のための TSV。

- 先頭の `#` で始まる行は注記: `# cc-muse retention dry-run v1`、`# now`、`# note`
- その次の行が見出し行で、以降は 1 件ごとに 1 行
- 列は次の 12 列:

| 列 | 内容 |
| --- | --- |
| `category` | `log`・`blender_generation`・`blender_staging`・`zip_tmp`・`zip_previous_tmp`・`fixed`（常時保護） |
| `path` | 絶対パス |
| `type` | `dir`・`file`・`symlink`・`special` |
| `size_bytes`・`entries` | 中の通常のファイルの合計サイズと項目数（シンボリックリンクは辿らない） |
| `basis_time`・`basis_source` | 判定に使った日時（ISO 8601）と、その出どころ（`run_id`・`marker.created_at`・`mtime`） |
| `age_days` | 基準時刻からの経過日数（小数 2 桁。未来は負） |
| `history_result` | 履歴上の結果（`success`・`failure`・`interrupted`・`start_only`・`unrecorded`・`unknown`。ログ以外は `-`） |
| `decision` | `protect`（保護）・`candidate`（削除候補。`--apply` で削除）・`adopt_candidate`（回収候補。`--apply` で generations へ移動）・`undetermined`（判定不能。保護側）・`report_only`（報告のみ） |
| `reason_codes` | 理由のコード（カンマ区切り。例: `newest`・`recent`・`future`・`latest_result`・`start_only`・`current_state`・`keep_mark`・`symlink`・`owner`・`legacy`・`sha256_mismatch`・`expired`・`retention`・`context_error`） |
| `reason` | 理由の説明（日本語。` / ` 区切り） |

値の中のバックスラッシュ・タブ・改行・制御文字は、`\\`・`\t`・`\n`・`\xNN` にエスケープする。
行の順序は、分類・パスの順で一定。同じ入力・同じ基準時刻なら同じ結果になる（パイプラインの実行中など、入力が読み取りの途中で変わる場合を除く）。

### --apply（STEP 10-3e-3）

明示的に実行した場合だけ、削除候補を削除し、回収候補を回収する。**自動では実行しない**。実行の前に `--dry-run` で対象を確認すること。

1. **ロック**: 復旧のロック（`state/cc-muse/.restore.lock`）→ パイプラインのロック（`logs/cc-muse/pipeline/.run_pipeline.lock`）の順に、待たずに取得する（`run_pipeline.sh` と同じ）。取れなければ何もしない（終了コード 3）。ログの親がない場合も何もしない
2. **前提（フェイルセーフ）**: 次の場合は何もしない（終了コード 3）
   - `pipeline-current.state` がある
   - ライセンスの復旧が進行中・状態ファイルが不正（`run_pipeline.sh` と同じ考え方で、verified・aborted・同じ boot_id でないセッションは通す）
   - ジャーナルが不正
   - 判定のモジュールを読み込めない
3. **中断からの復旧**: ジャーナル（`state/cc-muse/retention-journal.tsv`）と各ごみ箱を照合して、前回の途中の操作を片付ける。
   **ジャーナルの文字列は削除の権限として信用しない**。読み込み時に全行を検証し、1 行でも不正なら復旧・削除・回収をすべて行わない（終了コード 3）。検証する内容:
   - event・分類・op_id・時刻・dev・inode・中身の一覧の SHA256 の形式
   - source が分類の固定の親の直下の、決まった形の名前であること（ログは実行 ID、旧世代は実行 ID・`.N`（legacy は不可）、一時 ZIP は 3 つの形、staging は `.sample-house.staging.<実行 ID>`）
   - target が、削除ならその分類の固定の親の `.cc-muse-trash/` の直下の `<op_id>.<seq>.<source の名前>`、回収なら generations の直下の実行 ID であること。`..`・空の要素・末尾の `/` は不可
   - 同じ target の記録の順序（planned → trashed → deleted など）と、分類・source・dev・inode が一致すること

   | 前回の状態 | 片付け方 |
   | --- | --- |
   | `trashed` で、ごみ箱に同じ dev・inode・所有者のものがあり、中身の一覧の記録を読める（SHA256 がジャーナルと一致） | **記録と一致する項目だけ**削除を再開する。記録にない・変更された項目があれば、それを残して止める（`quarantined`） |
   | `planned` だけで、移動後の照合の前に止まった | 中身が記録と完全に一致し、元の場所が空いていれば元に戻す。それ以外はごみ箱に残して止める |
   | 記録と一致しない（dev・inode・所有者）、保護対象と同じ inode、中身の一覧の記録がない・改ざんされている、ジャーナルにないごみ箱の項目、前回 `quarantined` にしたものが残っている | 触れずに止める（新しい削除・回収をしない。終了コード 4。手動で確認する） |

4. **計画**: 各分類の判定（`--dry-run` と同じ）。削除を先に、回収を最後に行う（回収した世代は、同じ実行の削除の計画に含まれない）
5. **1 件ごとの実行**:
   1. 直前の再判定: 担当モジュールが、判定の全体（履歴・状態ファイル・目印・SHA256・中身の構成・経過日数・保護の条件）をやり直す
   2. 中身の一覧（dev・inode・種類・サイズ・所有者・mtime）を取り直して、計画の時点と比べる
   3. 中身の一覧（最上位と、ディレクトリなら全項目の種類・サイズ・dev・inode・所有者・mtime）を `state/cc-muse/retention-manifests/<op_id>.<seq>.tsv` に書き（fsync）、その SHA256 とともにジャーナルに `planned` を記録する（fsync）
   4. `renameat2(RENAME_NOREPLACE)` で移動する。削除の場合は同じ親の `.cc-muse-trash/`（0700）へ、回収の場合は generations へ
   5. ディレクトリを fsync する
   6. 移動後に同一性（dev・inode・所有者・種類）と中身の一覧を照合する。一致しなければ元の場所に戻し（`restored`）、戻せなければ移動先に残す（`quarantined`。以降を中止）
   7. ジャーナルに記録する（`trashed`・`adopted`）
   8. （削除の場合）ごみ箱の中を fd 基準で、**中身の一覧の記録と一致する項目だけ**削除する。照合は種類・dev・inode・所有者で、ファイルはサイズ・mtime・リンク数 1 も比べる。
      シンボリックリンクは辿らずにリンク自体を削除する。記録にない項目、変更された項目、一覧の取得の後に追加された項目は削除せず、それを含むディレクトリも残して止める（`quarantined`。終了コード 4）。完了したら `deleted` を記録する
6. **上限**: 1 回の削除は 50 件・2 GiB、回収は 10 件まで。超える分は実行しない（次回に再判定）
7. **中断**: SIGINT・SIGTERM は、実行中の 1 件の移動・記録を終えてから止まる（終了コード 5）。ごみ箱の中の削除の途中なら、次回に再開する。SIGKILL・VM 交換は 3 の手順で片付ける
8. **予期しないエラー**: その時点で以降の操作をすべてやめる（終了コード 4）

出力は TSV。列は `event`・`category`・`path`・`target`・`size_bytes`・`result`・`detail`。`result` は次のどれかで、最後に `# summary` を出す。
- `deleted`、`adopted`
- `skipped`（直前の再判定で対象外、上限、中断）
- `restored`、`quarantined`、`error`、`interrupted`
- 中断からの復旧の行（`event` が `recovered`）

**絶対に削除・移動しないもの**:
- 状態ディレクトリの全体（`pipeline-history.tsv`・`pipeline-current.state`・`checked`・`state-backups`・`license-restore`・ジャーナル）と、復旧のログ
- 公開中の Blender・WebGL の成果物、現在の ZIP、`.sample-house-webgl.zip.previous`、WebGLBuilder の `staging`・`previous`
- legacy 世代、`.cc-muse-keep` のあるもの、未公開・識別できない staging

これらは判定の対象の名前・場所に含まれない、または判定で必ず除外される。

#### 安全性を保証できる範囲と残るリスク

保証できる範囲:
- ロックに従うプロセス（パイプライン・環境復旧・別の保持管理）とは同時に動かない
- 削除・回収の対象は、操作の直前に判定をやり直して条件を満たしたものだけ
- 移動したものが再判定したもの（dev・inode・所有者・種類・中身の一覧）と一致しない場合は、削除せずに元に戻す。差し替え・シンボリックリンク・中身の追加は統合テストで確認している
- 移動は `RENAME_NOREPLACE` のため、既存のものを上書きしない。シンボリックリンクは辿らない
- 途中で止まっても、ジャーナルとごみ箱の照合により、片付けるか元に戻す。一致しないものには触れない

**残るリスク**（ロックや inode の確認だけで競合を完全には防げない）:
- **ロックに従わない操作**: 手動の操作など、ロックに従わないプロセスが同時に変更すると、直前の再判定から移動までのごく短い間に中身を変えられる可能性がある。
  移動後の照合で検出して元に戻す。ごみ箱の中の削除は記録と一致する項目だけを対象にするため、追加・置き換えられた項目は削除しない。
  ただし、照合から unlink までの間（1 項目ごとのごく短い間）に同じ名前で置き換えられた場合は区別できない（Linux に「inode が一致する場合だけ削除する」操作はない）
- **inode の再利用**: 削除されたファイルの inode 番号が別のファイルで再利用されると、ジャーナルの照合は区別できない（再利用されたものが同じ名前でごみ箱にある場合に限る）
- **ディスクへの反映**: 電源断の直前のジャーナル・ディレクトリの記録は、fsync の後でもストレージの仕組みによっては失われ得る。その場合、次回の照合で「記録と一致しない」として触れずに残す（保護側）
- **VM 交換**: VM 交換・再起動の後は、ファイルシステムの dev 番号が変わり得る。その場合、中断したごみ箱の項目は記録と一致しないため触れずに止まり、手動で確認する必要がある（保護側）
- **ジャーナル自体の改ざん**: ジャーナルと中身の一覧の記録は状態ディレクトリ（0700・root）にあり、形式・パス・順序を検証する。ただし、実行ユーザーの権限で整合のとれた記録を書き換えることは防げない。その場合でも、削除できるのは固定の親のごみ箱の直下の項目だけで、保護対象と同じ inode のものは削除しない
- **パス固定の前提**: `run_pipeline.sh` を環境変数で既定以外のパスにして実行した成果物は対象外。そのような履歴がある場合、ログは判定不能となり削除しない
- **保持の値は暫定**: 保持の値（20 件・30 日・90 日・5 世代・14 日・7 日）は暫定値。Muse の容量の実測後に確定する

### 検証

開発コンテナ・GitHub Actions のスタブのみ（**Muse 実機では未実行**。Muse の既存の成果物を使った削除のテストはしない）。

| テスト | 件数 | 内容 |
| --- | --- | --- |
| `scripts/tests/test_prune_outputs.sh` | 31 | report・dry-run の判定と読み取り専用であること |
| `scripts/tests/test_retention_logs.py` | 20 | ログの削除の判定（担当 A） |
| `scripts/tests/test_retention_generations.py` | 51 | Blender の旧世代の削除の判定（担当 B） |
| `scripts/tests/test_retention_ziptmp.py` | 32 | 残留一時 ZIP の削除の判定（担当 C） |
| `scripts/tests/test_retention_staging.py` | 111 | staging の回収の判定（担当 D） |
| `scripts/tests/test_prune_apply.py` | 33 | `--apply` の統合テスト（下記） |

`test_prune_apply.py` で確認している内容:
- 正常系と保護対象の保全、dry-run との一致、冪等性
- 前提による拒否、ロックの競合、二重実行
- 移動の直前の差し替え・中身の追加・シンボリックリンク、直前の再判定での除外
- 削除途中の失敗と復旧、SIGTERM、移動の前後・記録の後・回収の後の SIGKILL と復旧
- 上限、ジャーナルにないごみ箱の項目、履歴が不正な場合
- ジャーナルの改ざん・不正（PR #23 のレビューで追加）で、何も削除・移動・変更しないこと。対象にした記録は次のとおり
  - target が現在の ZIP・実行履歴・legacy 世代・親の外・`..` を指す
  - 分類と source が一致しない、想定外の event、planned のない trashed、数値でない inode、op_id の不一致、中身の一覧の SHA256 がない
  - 形式は正しいが、ごみ箱の中の名前が現在の ZIP のハードリンクを指す
- 中断後・削除中にごみ箱へ追加・置き換えられたファイルを削除しないこと（PR #23 のレビューで追加）
  - SIGKILL の後の追加・置き換え、削除の途中の追加、移動の直後の追加
  - 中身の一覧の記録が改ざん・削除された場合に触れずに止まること

判定・テストの各モジュールは、4 つの担当（ログ・旧世代・一時 ZIP・staging）が別々の作業ツリーで並列に開発し、統合した。

## 環境確認・ライセンス判定（scripts/restore_environment.sh）

VM 交換後や、パイプラインが終了コード 198 で止まったときに、Muse の実行環境と Unity のライセンスの状態を確認する。
詳細設計は [docs/environment-recovery-design.md](docs/environment-recovery-design.md) の 5・9〜11 章。

**このスクリプトが環境復旧の統一の入口である**（STEP 9-3b-4）。ライセンスが有効なら復旧を行わずに終了し、無効なら下記「Unity ライセンス復旧」の
`scripts/restore_unity_license.sh` の各サブコマンド（Unity CLI による正規の手順。ブラウザでのサインインが必要）を呼んで復旧する。
復旧の途中でユーザーの操作が必要になった時点で終了し、同じコマンドの再実行で続きから再開する（別のシェル・別の実行セッションからでよい）。
完全な無人実行は目的としない。machine-id の変更やライセンス認証の回避は行わない。
**統合（STEP 9-3b-4）の分割実行は Muse 実機で検証済みである**（2026-12-11。77 → 78 → 0、`verified` に到達。下記「Muse での検証結果（STEP 9-3b-4）」）。`run` を使う対話型の統合実行などは未検証。

### 実行コマンド

```bash
cd /home/hatch/workspace/repositories/cc-muse
scripts/restore_environment.sh                 # 確認し、無効なら復旧を始める（または進行中の復旧を再開する）
scripts/restore_environment.sh --check-only    # 確認だけ（従来どおり。復旧・再開はしない）
```

| オプション | 内容 |
| --- | --- |
| `--check-only` | 確認だけを行う（パッケージの導入、D-Bus・キーリングの作成、認証、プロセスの終了、設定の変更、復旧・再開をしない）。ライセンスが無効なら 74 |
| `--skip-network` | GitHub への接続確認（`git ls-remote`）を省略する。SSH・Git の設定ファイルの確認は行う |
| `--skip-unity` | Unity Editor によるライセンス確認を省略する（ライセンスは「未確認」と記録し、終了コードは 0。復旧・再開もしない） |
| `--license-mode M` | ライセンスが無効な場合の動作。`auto`（既定）: 標準入力・標準出力が端末なら `interactive`、そうでなければ `split`。`interactive`: `restore_unity_license.sh run`（対話モード）で復旧する。`split`: 段階的に復旧し、ユーザーの操作が必要な時点で終了する。`none`: 復旧しない（無効なら 74。従来の動作） |
| `--user-ready` | ブラウザで Unity ID にサインインできる状態であることを示す。`split` ではこの指定があるときだけサインイン URL を発行する |
| `--retry-activate` | 前回の `license activate` が失敗した復旧セッションで activate を再実行する（指定しなければ自動では再試行しない） |
| `-h`, `--help` | 使い方を表示する |

`--recreate-probe`（設計書 5.4）は未実装。

### ライセンス復旧の運用（統一の入口）

Muse のように端末で対話できない場合（`split`）は、次のように再実行を繰り返す。各回の終了コードで次の操作が分かる。

```bash
scripts/restore_environment.sh                # 無効なら復旧セッションを準備して 77（ユーザーの準備待ち）
# ブラウザで Unity ID にサインインできる状態にしてから:
scripts/restore_environment.sh --user-ready   # サインイン URL を端末に表示して 78（サインイン待ち）
# 表示された URL をブラウザで開いてサインインした後に（約 5 分以内。別のシェルからでよい）:
scripts/restore_environment.sh                # サインインの完了を判定 → 有効化 → 後片付け → verify → 0
```

| 終了コード | 状態 | 次の操作 |
| --- | --- | --- |
| 0 | ライセンス有効（復旧不要、または復旧完了） | なし |
| 77 | 復旧セッションを準備した（ユーザーの準備待ち） | ブラウザでサインインできる状態にしてから `--user-ready` を付けて再実行 |
| 78 | サインイン URL を表示した（サインイン待ち） | URL でサインインした後に再実行（サインインの完了を待って判定する） |
| 76 | 復旧の失敗 | 表示された次の手順に従う（下表） |
| 79 | 後片付けが必要・未完了 | 表示された PID・ディレクトリを確認し、再実行（後片付けを再試行する） |
| 72 | 隔離環境の起動・検証の失敗 | `restore_unity_license.sh` のログで原因を確認する（既存のキーリング・D-Bus へのフォールバックはしない） |
| 75 | ライセンスを判定できない（復旧後の verify を含む） | Unity のログ・メモリを確認して再実行（verify から再開する） |

**失敗時の復旧**（76 の場合。スクリプトが状況に応じて表示する）

| 状況 | 対応 |
| --- | --- |
| サインインの失敗・タイムアウト | 準備ができたら `--user-ready` を付けて再実行（試行は 3 回まで）。中止する場合は `scripts/restore_unity_license.sh cleanup` |
| `license activate` の失敗（有効化上限の可能性） | Unity ID のアカウントページで不要になった有効化を確認してから `--retry-activate` を付けて再実行。**再実行しても自動では activate しない**。このスクリプトはライセンスの返却を行わない |
| activate の成否不明・license status の不一致 | そのまま再実行（license status で確認し直す。activate は再実行しない） |
| verify でライセンス無効 | 再実行すると確認し直し、新しい復旧セッションを準備する（サインインが再び必要） |
| 監視プロセスの消失・状態の不整合 | `scripts/restore_unity_license.sh status` で確認し、`scripts/restore_unity_license.sh cleanup` の後に再実行 |

- 状態の確認（読み取りのみ）: `scripts/restore_unity_license.sh status`
- 進行中の復旧セッションは `/home/hatch/workspace/state/cc-muse/license-restore/current.state` に記録され、再実行はその状態（phase）から再開する。
  再開する場合は、実行中のプロセスの確認と最初のライセンス確認を省略し、各フェーズの確認は `restore_unity_license.sh` が行う
- **VM 交換（boot_id の変化）の後は、以前の復旧セッションを再開しない**。記録された PID・監視プロセス・隔離ディレクトリには何もせず、ライセンスを確認し直して、
  無効なら新しい復旧セッションを準備する（以前の記録は `license-restore/history/` に移る）
- 中断（Ctrl-C）した場合も、再実行で続きから再開する
- ロックは `restore_environment.sh` が取得し、`restore_unity_license.sh` に引き継ぐ（内部用の引数 `--lock-held-by-parent`）。実行中に別の
  `restore_environment.sh`・`restore_unity_license.sh` を起動すると、待たずに 70・80 で終了する
- 各サブコマンドを `scripts/restore_unity_license.sh` で直接実行することもできる（下記「Unity ライセンス復旧」）。その状態から `restore_environment.sh` で再開してもよい
- サインイン URL は端末にだけ表示され、ログ・状態ファイルには記録されない

### 処理内容

| # | 処理 | 内容 |
| --- | --- | --- |
| 1 | 前提確認 | 必要コマンド、ログ・状態ディレクトリ（0700）、多重起動の防止（`/home/hatch/workspace/state/cc-muse/.restore.lock`）、`run_pipeline.sh` のロックの取得（実行中なら停止） |
| 2 | 実行環境 | OS（Ubuntu 24.04）、x86_64、machine-id（履歴と比較。**ライセンスの判定には使わない**）、boot_id、実行ユーザー、`/home/hatch`、ディスク、Blender 4.5.17（`--version`）、Unity Editor・WebGL Build Support、Unity CLI 1.3.0、`unity-run` の内容（期待値との一致だけを確認。不一致でも内容は出力せず、変更もしない）、メモリ、キーリング関連パッケージ、apt のロック（読み取りのみ） |
| 3 | Git・SSH・GitHub | リポジトリ（main・クリーン）、`~/.ssh/config`・秘密鍵のモード（内容は読まない）・known_hosts、Git の global 設定の読み込み元（値は `user.*` 以外表示しない）、`core.sshCommand` の有無、`git ls-remote`（読み取りのみ、60 秒） |
| 4 | 復旧セッションの確認 | `license-restore/current.state` を読む（読み取りのみ）。同じ boot_id で進行中なら、5・6 を行わずに続きから再開する（7） |
| 5 | 実行中のプロセス | `run_pipeline.sh` と同じ規則（「実行中のプロセスの確認」）。Blender・Unity Editor・判別できないプロセスがあれば停止（終了させない）。認証ブローカー・Licensing Client は許可 |
| 6 | ライセンス確認 | 固定パス `/home/hatch/workspace/tests/cc-muse/license-probe` の最小プロジェクトで、`unity-run -batchmode -nographics -quit -projectPath … -logFile …` を起動（最大 600 秒）。起動の直前にプロセスを再確認する。有効なら復旧しない |
| 7 | ライセンス復旧 | 無効なら（`--check-only`・`none` を除く）`restore_unity_license.sh` の `prepare` → `login --user-ready --detach`（URL の表示）→ `login-wait` → `activate` → `cleanup` → `verify`（`interactive` では `run`）。上記「ライセンス復旧の運用」 |
| 8 | 記録 | `summary.txt`、状態ファイル `environment-status.tsv`（復旧の結果 `license_recovery`、復旧セッションの状態、子の終了コードを含む）、machine-id の履歴 `machine-id-history.tsv`（追記のみ。recovery 列に復旧の結果） |

- 環境・Git の確認で `WARN` の項目があっても処理は続ける。GitHub に接続できない場合も `WARN` とし、ライセンス確認は続ける
- 環境確認で `NG` があれば、ライセンス確認を行わずに 71 で停止する。プロセスが実行中なら 73 で停止する
- ライセンス確認用プロジェクトは、存在しなければ一時ディレクトリに作ってから固定パスに置く（目印 `.cc-muse-license-probe`）。
  既存のディレクトリは、目印があり Editor のバージョンが一致する場合だけ再利用し、それ以外（目印なし・シンボリックリンク・別バージョン）は変更せずに 71 で停止する
- 既存の検証用コピー（`unity-repo-test`）・WebGL 成果物・Git・SSH の設定は変更しない。書き込むのはログ・状態ディレクトリとライセンス確認用プロジェクトだけ
- GitHub への接続では、既知のホスト鍵の追加・更新や対話が起きないよう `ssh -F /home/hatch/.ssh/config -o BatchMode=yes -o StrictHostKeyChecking=yes -o UpdateHostKeys=no` を使う（設定ファイルは変更しない）

### ライセンスの判定

| 判定 | 条件 | 終了コード |
| --- | --- | --- |
| 有効 | Unity の終了コードが 0、ログがあり、ライセンスエラーの記録がない | 0 |
| 無効 | 終了コード 198、またはログにライセンスエラー（`run_pipeline.sh` と同じパターン） | 復旧へ（`--check-only`・`none` は 74） |
| 判定不能 | タイムアウト（600 秒）、198 以外の失敗、ログが作成されない、**起動したプロセスを停止・確認できなかった**（終了コードにかかわらず） | 75 |

machine-id の変化だけでは無効と判定しない（変化はサマリーに表示する）。

### 起動したプロセスの停止

タイムアウト・中断時と、終了後にプロセスが残った場合は、このスクリプトが起動したプロセスグループだけを停止する（`scripts/lib/owned_group.py`）。
既存の Unity・Blender・認証ブローカーなど、別のセッションにあるプロセスにはシグナルを送らない。

- 起動直後に PID・starttime（`/proc/PID/stat`）を記録し、`setsid` により PGID = セッション ID = PID になったことを確認する
- 停止の対象は、PGID とセッション ID が記録した PID と一致し、starttime が起動時以降で、ゾンビでないプロセスだけ。グループ単位（`kill -- -PGID`）では送らず、1 件ずつ送る
- **pidfd は必須とする**（Muse では M0 で `pidfd_open`・`pidfd_send_signal` が使えることを確認済み）。シグナルは pidfd でだけ送り、`os.kill`・`kill` へのフォールバックは行わない。
  pidfd を開いた後と、SIGTERM・SIGKILL それぞれの送信の直前に、セッション ID・PGID・starttime が引き続き一致することを確認する
- pidfd API がない、`pidfd_open` が権限エラーなどで失敗した、識別情報（`/proc/PID/stat`）を読み取れない、送信の前に PGID・セッション ID が変わった、の場合はそのプロセスにシグナルを送らず、
  **停止の失敗**とする。既に終了していた場合（存在しない、ゾンビ、pidfd が終了を示す、starttime が異なる）は失敗ではなく「終了済み」として区別する
- SIGTERM の後に終了を確認し（最大 15 秒、新たに現れたメンバーにも SIGTERM）、残った場合に限って SIGKILL を送る（終了の確認は最大 5 秒）
- 次の場合はシグナルを一切送らず、停止の失敗として報告する（サマリー・状態ファイルの `process_stop_failures`）: 起動したプロセスの PID が記録した starttime・PGID・セッション ID と一致しない（PID の再利用）、
  PGID が起動したプロセスの PID と一致しない、グループに条件を満たさないプロセスがある、starttime を記録できなかった。SIGKILL の後も残った場合も失敗とする
- ライセンス確認で停止に失敗した場合は判定不能（75）とする。Blender・Unity CLI・`git ls-remote` で失敗した場合は環境確認の NG（71）とし、ライセンス確認を行わない。残ったプロセスは手動で確認する

### 終了コード

| コード | 意味 |
| --- | --- |
| 0 | 環境に問題がなく、ライセンスが有効（`--skip-unity` の場合はライセンス未確認） |
| 2 | 引数が不正 |
| 70 | 前提確認の失敗（ロック取得不可、`run_pipeline.sh` 実行中、ログ・状態ディレクトリを作れない、想定外のエラー） |
| 71 | 環境確認の失敗（OS・ツール・バージョン・ディスク・永続領域・`unity-run` の内容・ライセンス確認用プロジェクト） |
| 72 | ライセンス復旧の隔離環境（専用 D-Bus・一時キーリング・監視プロセス）の起動・検証の失敗 |
| 73 | Blender・Unity Editor・判別できない Unity 関連プロセスが実行中 |
| 74 | ライセンス無効で、復旧を行わなかった（`--check-only`・`--license-mode none`） |
| 75 | ライセンス判定不能（復旧後の verify で判定できない場合を含む） |
| 76 | ライセンス復旧の失敗（次の手順を表示する） |
| 77 | ライセンス復旧: ユーザーの準備待ち |
| 78 | ライセンス復旧: ブラウザでのサインイン待ち |
| 79 | ライセンス復旧: 後片付けが必要・未完了 |
| 130 / 143 | SIGINT / SIGTERM による中断（起動した Unity のプロセスグループと作成途中のものを片付けてから終了。復旧の途中なら再実行で再開できる） |

### 出力先

| 種類 | パス |
| --- | --- |
| ログ | `/home/hatch/workspace/logs/cc-muse/restore/<YYYYmmdd_HHMMSS>_<PID>/`（`restore.log`、`summary.txt`、`unity_license_probe.log`、`blender_version.log`） |
| 状態 | `/home/hatch/workspace/state/cc-muse/environment-status.tsv`（最新の結果）、`machine-id-history.tsv`（追記のみ） |
| ライセンス確認用プロジェクト | `/home/hatch/workspace/tests/cc-muse/license-probe` |

ログには秘密鍵の内容・Git の設定値（`user.*` 以外）・リモートの URL・コマンドライン引数（プロセス判定時）を出力しない。machine-id はログには SHA-256 の先頭 12 文字だけを出力し、
全体は状態ファイル（0600）にだけ記録する。ディレクトリは 0700、ファイルは 0600。

### テスト（開発環境）

```bash
scripts/tests/test_restore_environment.sh
scripts/tests/test_restore_integration.sh    # 統合（root、dbus-daemon・gnome-keyring-daemon が必要）
```

`test_restore_integration.sh` は、実際の `dbus-daemon`・`gnome-keyring-daemon` と apt・Unity CLI・Unity Editor のスタブで、
有効時のスキップ、復旧の開始・再開・完了、各フェーズの異常、VM 交換、ロックの競合・引き継ぎ、監視プロセスの消失、後片付けの失敗、中断を確認する。

テスト用の一時ディレクトリに偽の `/home/hatch`・`/proc`・`/etc` を作り、`setpriv`（`unity-run` が呼ぶ）・`ssh`・`ssh-keygen` をスタブに置き換えて実行する。
停止処理（`owned_group.py`）は実際のプロセスで、PID の再利用・グループ内の想定外のプロセス・PGID を確認できない場合にシグナルを送らないことも確認する。
実際の Unity・GitHub・`/home/hatch` には触れない（`/home/hatch/tools` がある環境では実行を拒否する）。スクリプトは、目印ファイルを置いたテスト用のルートを
環境変数 `CC_MUSE_RESTORE_TEST_ROOT` で指定した場合だけ読み取り先を置き換える（実環境では指定しない）。

### Muse での検証結果（STEP 9-3b-1、2026-12-10）

対象コミット `b807be5` を Muse の実機で検証した。検証時点の環境は、VM 交換直後で machine-id が変化し、ライセンスが無効な状態だった。

| 段階 | コマンド | 終了コード | 処理時間 | 結果 |
| --- | --- | --- | --- | --- |
| A | `--check-only --skip-network --skip-unity` | 0 | 3 秒 | OK 20 件、WARN 3 件（`keyring_tools`: VM 交換でキーリング関連パッケージが消失中、`apt_state`: プラットフォーム側の apt が実行中、`git_ssh_command`: ランタイムによる `core.sshCommand` の除去を検知し、書き戻さなかった）、SKIP 2 件（`github`・`license`）、NG なし。ライセンスは「未確認」と記録された |
| B | `--check-only --skip-unity` | 0 | 3 秒 | GitHub への SSH 接続・`git ls-remote` が成功。ローカル main と origin/main の差分を WARN として検知した（pull は実行していない） |
| C | `--check-only` | 74 | 6 秒 | Unity Editor の実際の終了コード 198 を検出し、ライセンス無効を正しく判定した。Editor の起動 3 秒、ピークメモリ（子プロセス込み）308 MiB、最小 MemAvailable 1,009 MiB。`process_stop_failures` は 0 件で、残留プロセスはなかった。Editor 終了後に残った Licensing Client は停止対象として識別したが、シグナル送信前に自己終了した |

- ログ: `/home/hatch/workspace/logs/cc-muse/restore/20261210_133753_2179/`（段階 A）、`20261210_133759_2789/`（段階 B）、`20261210_133805_3444/`（段階 C）。ログディレクトリは 0700、ファイルは 0600
- 状態履歴には 3 回分が `unchecked`・`unchecked`・`invalid` として記録された。machine-id の記録形式は、ログ（`summary.txt`・`restore.log`）では SHA-256 の先頭 12 文字、状態ファイル（`environment-status.tsv`・`machine-id-history.tsv`、0600）では生値である（設計書 10.5・10.6）
- 既存環境への影響はなかった: 既存の Unity 検証用プロジェクトと WebGL 成果物のチェックサムは実行前後で一致し、Git 作業ツリーはクリーンのまま、Git・SSH 設定の変更・パッケージ導入・ライセンス再認証はいずれも行われなかった

**未検証事項**: ライセンス有効時の実機判定（終了コード 0）、判定不能時（75）の実機動作、実際の Unity プロセスへの SIGTERM・SIGKILL による停止、root 以外のユーザーでの動作。
`restore_unity_license.sh` との統合（STEP 9-3b-4）は下記で検証した。

### Muse での検証結果（STEP 9-3b-4、2026-12-11）

対象コミット `26daf27`（`26daf270215a26a1f51ff8c957248f67bc4d040e`）。**STEP 9-3b-4 の主要な実機検証は完了した。**
詳細は設計書 [5.9](docs/environment-recovery-design.md) を参照。machine-id・boot_id の実値、サインイン URL、トークン、キーリングの内容は記載しない。

| 段階 | コマンド | 終了コード | 時間 | 主な結果 |
| --- | --- | --- | --- | --- |
| 1 | `scripts/restore_environment.sh --license-mode split` | 77 | 174 秒 | 以前のセッションの記録をプロセスに操作せず履歴に移した。ライセンス無効と判定（74）して復旧へ。不足パッケージを自動導入。親が restore・pipeline ロックを取得して子に引き継ぎ（デッドロックなし）。`prepare` 0、I1〜I9 PASS、`prepared`、監視プロセスは継続。`license_recovery=awaiting_user_ready` |
| 2 | `scripts/restore_environment.sh --license-mode split --user-ready` | 78 | — | `prepared` から再開（親のライセンス確認・プロセス確認を省略）。ロックを引き継ぎ、Unity CLI が URL を発行。`login_started`、`awaiting_signin`。ブラウザでのサインイン後、`login-wait` 0、`logged_in`（試行 2/3 で成功） |
| 3 | `scripts/restore_environment.sh --license-mode split` | 0 | 23 秒 | `logged_in` から再開し `activate`（0、Unity Personal / Assigned）→ `cleanup`（0、stop-result complete、SIGKILL 不使用、隔離ディレクトリ削除）→ `verify`（0、Editor 0、valid、10 秒、ピークメモリ 552 MiB、最小 MemAvailable 435 MiB）。`license_recovery=completed`、`license_recovery_phase=verified` |

- 第 1 段階の後に VM 交換が発生したため、別の boot で第 1 段階を再実施してから第 2 段階へ進んだ（復旧処理の途中での VM 交換の検証とはみなさない）
- 実際の認証ブローカー（`role=broker`、`owner=descendant`、`exe=unreadable`、`pidfd=held`、`stop=supervisor_only`）を、保持していた pidfd の SIGTERM で正常に停止した
- 最終確認: 監視プロセス・D-Bus・キーリング・ブローカー・Editor・Licensing Client・隔離ディレクトリの残留なし、既存のキーリングは変更なし、Unity のライセンスファイルは保持、
  Git 作業ツリーはクリーン、既存の WebGL ZIP の SHA256 は一致、ログへの秘密情報の混入なし、`ptrace_scope=1` のまま

**確認の範囲**: 実機で確認したのは分割実行の正常系（77 → 78 → 0）、ロックの取得と引き継ぎ、別の実行からの再開、以前の記録の履歴化、パッケージの自動導入、実際のブローカーの停止である。
異常系（72・76・79・75）、`--retry-activate`、ロック競合時の即時終了、監視プロセスの消失、後片付けの失敗、中断と再開、`interactive` は開発環境のスタブテスト（`test_restore_integration.sh`）でだけ確認している。

**残る未検証事項**:

- `run` サブコマンドを使った対話型の統合実行（`interactive`）
- 実際の Ctrl-C による中断
- 実際に apt の競合が起きた場合の再試行の経路
- 復旧処理の実行中の VM 交換
- 既存の D-Bus・キーリングが存在する環境での非干渉
- ライセンス有効化の上限に達した場合の挙動
- ライセンスの長期利用・更新時の挙動
- 異常系の終了コード（72・76・79・75）と `--retry-activate` の実機での経路（開発環境のテストのみ）

## Unity ライセンス復旧（scripts/restore_unity_license.sh）

VM 交換後の Unity ライセンス再認証（設計書 [environment-recovery-design.md](docs/environment-recovery-design.md) の 6〜8 章）を行う。
STEP 9-3b-2 で復旧セッションの準備（`prepare`）・状態確認（`status`）・後片付け（`cleanup`）を、
STEP 9-3b-3 で Unity CLI によるサインイン（`login`・`login-wait`）、ライセンスの有効化（`activate`）、コールド状態での確認（`verify`）、対話モード（`run`）を実装した。
**Unity CLI はすべてセッション監視プロセスの直接の子として起動する**（スクリプトから直接起動しない）。ライセンスの返却・`auth logout` は行わない。
通常は統一の入口 `scripts/restore_environment.sh` から呼ばれる（STEP 9-3b-4。上記「ライセンス復旧の運用」）。各サブコマンドを直接実行することもできる。

**STEP 9-3b-3 の Muse 実機検証は完了している**（2026-12-11、コミット `1975c96`。分割モードの `prepare`〜`verify` が全フェーズ 0 で `verified` に到達。下記「Muse 最終実機検証」を参照）。`run` による一括復旧は Muse で未検証。
STEP 9-3b-4（`restore_environment.sh` との統合）は実装済みで、分割実行を Muse 実機で検証した（2026-12-11、`26daf27`。上記「Muse での検証結果（STEP 9-3b-4）」）。

**STEP 9-3b-2 の実装と主要な Muse 実機検証は完了している**（2026-12-10、コミット `121810e`。prepare・別の実行セッションからの status・cleanup がすべて終了コード 0。下記「Muse 実機検証」を参照）。

### 実行コマンド（Muse、root）

```bash
scripts/restore_unity_license.sh prepare
```

```bash
scripts/restore_unity_license.sh status
```

```bash
scripts/restore_unity_license.sh cleanup
```

ライセンスの復旧（分割モード。各コマンドは別の実行セッションから実行してよい）:

```bash
scripts/restore_unity_license.sh prepare
```

```bash
scripts/restore_unity_license.sh login --user-ready --detach
```

表示された URL をユーザーの PC のブラウザで開いてサインインする（330 秒以内）。

```bash
scripts/restore_unity_license.sh login-wait
```

```bash
scripts/restore_unity_license.sh activate
```

```bash
scripts/restore_unity_license.sh cleanup
```

```bash
scripts/restore_unity_license.sh verify
```

対話モード（標準入力・標準出力が端末の場合だけ。端末でなければ分割モードの手順を表示して 80）:

```bash
scripts/restore_unity_license.sh run
```

### 処理内容

| サブコマンド | 内容 |
| --- | --- |
| `prepare` | 前提確認（root、ロック `/home/hatch/workspace/state/cc-muse/.restore.lock`、`run_pipeline.sh` のロック、Blender・Unity Editor の実行中の確認）→ 既存の復旧セッションの確認 → 開始前の記録（既存のキーリングディレクトリの一覧・既存セッションバスの `org.freedesktop.secrets` の所有者・関連プロセス）→ パッケージ確認（`gnome-keyring`・`libsecret-1-0`・`libsecret-tools`。不足時のみ apt）→ 隔離ディレクトリ `/tmp/cc-muse-license.XXXXXXXX`（0700）の作成 → セッション監視プロセスの起動 → 監視プロセスによる専用 D-Bus・一時キーリングの起動 → 隔離の検証（I1〜I9。I9 は追跡不能な子孫が残っていないこと）→ 状態 `prepared` |
| `status` | 復旧セッションの有無、セッション ID、状態、監視プロセスの生存と識別情報の一致、heartbeat、D-Bus・キーリングなど追跡プロセスの状態、隔離ディレクトリの状態、後片付けの要否を表示する。**読み取りのみ**（ロック・ログ・状態ファイルを作成・変更しない）。秘密情報は表示しない |
| `cleanup` | 監視プロセスに停止を依頼し（識別情報を再確認して pidfd で SIGUSR1。応答がなければ SIGTERM）、監視プロセスが起動時から追跡したプロセスだけを SIGTERM で停止させる（順序: 実行中の Unity CLI → 認証ブローカー → その他の追跡プロセス → キーリング → D-Bus。SIGKILL は送らない）。監視プロセスが消失している場合は、追跡記録に基づき識別情報を再確認してスクリプト側で SIGTERM を送る（exe を読めないプロセスには送らない。下記「exe を読めない子孫の追跡と停止」）。終了と回収を確認できたら隔離ディレクトリだけを削除する。追跡外の認証ブローカーは報告だけ行う。既存のライセンスファイルは削除せず、ログアウト・返却もしない。`activated` からは `cleaned`、それより前からは `aborted`、未完了は `cleanup_pending`（88）。再実行しても安全 |
| `login --user-ready [--detach]` | 状態 `prepared`、試行回数 3 回未満、監視プロセスの生存・識別情報・heartbeat、隔離の再確認（I1〜I3・I5〜I7）を確認し、監視プロセスに `unity-cli auth login` の起動を依頼する（専用の `DBUS_SESSION_BUS_ADDRESS` だけを渡す。`HOME` は変えない）。依頼の前に状態を `login_started` にし（試行の完了を確認するまで追加の login を受け付けない）、URL（最大 30 秒）を**端末にだけ**表示する（期限 = URL 発行 + 330 秒）。URL が出ない場合は CLI の停止を依頼し、終了を確認できた場合だけ `prepared`（84）、確認できなければ結果不明（89、`login_started` のまま）。`--detach` はここで 0 で終了し、なしの場合は続けて `login-wait` と同じ判定を行う。`--user-ready` がなければ 84 |
| `login-wait` | 監視プロセスが原子的に書く結果ファイル（`supervisor/login-result`）を、セッション ID・boot_id・試行番号・依頼 ID・監視プロセスの PID と starttime・所有者・0600 を確認してから読み、成功なら `logged_in`、失敗・タイムアウト・中止は Unity CLI の終了（`cli_exited=yes`）を確認できた場合だけ `prepared`（84）、結果不明は 89（監視プロセスの消失は `cleanup_pending`）。Unity CLI に対して `wait` しない。Ctrl+C で待機だけを中止でき、CLI と監視プロセスは動き続ける。結果確定後の再実行は同じ判定を返す |
| `activate` | 状態 `logged_in` と監視プロセス・隔離を再確認し、監視プロセスに `license activate --personal --accept-eula`（120 秒）と `license status`（60 秒）を依頼する。`Unity Personal` と `Assigned` を確認できれば `activated`。activate の失敗（有効化上限の可能性を含む）は 85、status の不一致・判定不能は 86。成否が不明な場合（タイムアウト・中断）は、次の `activate` で `license activate` を再実行せず先に `license status` を確認する。自動での再試行・返却はしない |
| `verify` | 状態 `cleaned`（隔離ディレクトリと復旧セッションのプロセスが残っていないこと）を確認し、`DBUS_*`・`GNOME_KEYRING_*` を外した状態で、`restore_environment.sh` と同じ最小プロジェクトとライセンス判定（`scripts/lib/license_probe.sh`）で Unity Editor を起動する。有効なら `verified`、無効（198）は 87、判定不能は 90。ライセンスファイルの有無だけでは判定しない |
| `run` | `prepare` → 準備完了の確認（`yes` の入力、30 分）→ `login` → 完了の判定 → `activate` → `cleanup` → `verify` を 1 回のロックで行う。途中で失敗・中断した場合も `cleanup` を行う |

- **監視プロセス**（`scripts/lib/license_supervisor.py`、`python3 -I`、標準ライブラリのみ）: `prepare` の終了後も動き続け、`cleanup` まで（上限 3 時間）子孫を追跡する。
  subreaper（`PR_SET_CHILD_SUBREAPER`）と pidfd が必須で、使えない場合は何も起動せずに 82 で停止する。二重 fork・`setsid` した子孫も引き取って追跡し、
  PID・starttime・boot_id・uid・実行ファイルを記録する。開始前から存在したプロセスは追跡しない。シグナルは送信直前に識別情報を再確認してから pidfd で送り、
  **SIGTERM だけを使う**（15 秒で終了しなければ SIGKILL は送らずに報告する）。heartbeat を 5 秒ごとに記録する
- **隔離**: D-Bus・キーリングのデーモンにだけ `XDG_RUNTIME_DIR`・`XDG_DATA_HOME` を隔離ディレクトリ内に指定し、D-Bus のソケット・キーリングファイル・制御ソケットを隔離ディレクトリ内に置く。
  `HOME`、既存の D-Bus・キーリング、Unity の設定・ライセンスファイルは変更しない。隔離が成立しなければ 83 で停止し、既存のキーリングへのフォールバックはしない
- **パスワード**: 監視プロセスが `os.urandom` から生成してメモリ上にだけ保持し、`gnome-keyring-daemon --unlock` の標準入力で渡す。引数・環境変数・ログ・状態ファイルには書かない
- **apt**（設計書 7.2.1）: パッケージが導入済みなら apt を実行しない。不足している場合は、ロックを取得せずに `/proc/locks` とプロセス名で apt・dpkg の実行中を確認し、
  30 秒間隔・最大 30 分待ち、2 回連続で解放を確認してからパッケージを再確認する。まだ不足している場合だけ `apt-get update`・`install` を実行する（各 900 秒、`DPkg::Lock::Timeout=120`、
  タイムアウト時は SIGTERM のみ）。ロック競合は 2 回まで再試行する。プラットフォーム側の apt・dpkg にはシグナルを送らず、ロックファイルを変更せず、`dpkg --configure -a` を自動で実行しない
- **状態**: `/home/hatch/workspace/state/cc-muse/license-restore/current.state`（0600、キー<TAB>値）。boot_id が異なる記録は VM 交換・再起動前のものとして `history/` に移し、プロセスには何もしない
- **ログ**: `/home/hatch/workspace/logs/cc-muse/restore/<YYYYmmdd_HHMMSS>_<PID>/`（`restore.log`・`apt.log`・`supervisor.log`。ディレクトリ 0700、ファイル 0600）

### 終了コード

| コード | 意味 |
| --- | --- |
| 0 | 成功（`prepare`: 状態 `prepared`、既存の `prepared` セッションを再利用した場合を含む。`cleanup`: 後片付けの完了または対象なし） |
| 2 | 引数が不正、または未実装のサブコマンド |
| 80 | 前提・順序の不正（root でない、ロック、パイプライン・Blender・Unity が実行中、状態ファイルの不整合、復旧セッションが進行中・`cleanup_pending`、再利用できない既存セッション） |
| 81 | パッケージ導入の失敗（`apt_lock_timeout`・`apt_lock_contention`・`apt_failed`・`apt_timeout`・`dpkg_interrupted`・`packages_missing_after_install`） |
| 82 | D-Bus・キーリング・監視プロセスの起動失敗（`dbus-daemon`・`python3` がない、subreaper・pidfd が使えない） |
| 83 | 隔離の検証の失敗（I1〜I9。login・activate の直前の再確認を含む。失敗時は後片付けする） |
| 84 | `--user-ready` の指定なし・準備未完了、URL が出力されない、サインインの失敗・タイムアウト・中止（いずれも Unity CLI の終了を確認した場合）、試行回数（3 回）超過 |
| 85 | `license activate` の失敗・タイムアウト（有効化上限の可能性を含む。Unity ID のアカウントページで不要な有効化を解除してから再実行する可能性を案内する） |
| 86 | `license status` が Unity Personal / Assigned でない、または判定できない |
| 87 | コールド状態の Unity Editor 起動でライセンス無効（198） |
| 88 | 後片付けの未完了（識別できない・SIGTERM で終了しないプロセス、監視プロセスの消失後に残った exe を読めないプロセス、終了を確認できない追跡不能なプロセス、追跡記録の欠落・破損・不一致、追跡記録と停止結果の不整合、隔離ディレクトリを参照するプロセス、参照していないことを確認できない読み取り不能なプロセス。下記「後片付けの判定」を参照）。隔離ディレクトリを残し、状態を `cleanup_pending` とする。確認後に `cleanup` を再実行する（追跡不能なプロセスは終了を確認できれば再実行で完了する。監視プロセスの起動後に追跡記録が失われた場合は、自動では完了しないため、残っているプロセスと隔離ディレクトリを手動で確認する） |
| 89 | ログインの結果不明（監視プロセスの消失、依頼への応答なし、結果ファイルの欠落・破損・不一致、heartbeat の途絶、SIGTERM の後も Unity CLI が終了しない・停止を依頼した後に終了を確認できない）。監視プロセスの消失は `cleanup_pending`、それ以外は `login_started` のまま保持し、追加の `login` を 80 で拒否する（自動では再試行しない）。`login-wait` の再実行で判定し直すか、`cleanup` を実行する |
| 90 | コールド状態の Unity Editor 起動でライセンスを判定できない（タイムアウトなど） |
| 130 / 143 | SIGINT / SIGTERM による中断（prepare の途中なら、起動したものを停止して隔離ディレクトリを削除する。URL 表示前の login と activate は実行中の Unity CLI の停止を監視プロセスに依頼する。login-wait は待機をやめるだけ） |

### テスト（開発環境）

```bash
scripts/tests/test_restore_unity_license.sh
```

テスト用のルート（`/tmp/ccrlt.*`）の下で、実際の `dbus-daemon`・`gnome-keyring-daemon`・`secret-tool` を起動して確認する。`apt-get`・`dpkg-query` はスタブで、
プロセス一覧・ロック・boot_id は擬似の `/proc` を使う（実際の apt は実行しない）。既存のセッションバス・キーリングは、テストが作業ディレクトリ内に作る擬似のものを使う。
`/home/hatch/tools` がある環境（Muse）では実行を拒否する。
Unity CLI（`/home/hatch/bin/unity-cli`）と `unity-run` はテスト用のルートに置くスタブで、実際の Unity アカウント・ライセンスは使わない。

### Muse 最終実機検証（STEP 9-3b-3、2026-12-11、コミット `1975c96`）: 全フェーズ成功、`verified` に到達

**STEP 9-3b-3（Unity ライセンス復旧の各サブコマンド）の Muse 実機検証は完了した。次の作業は STEP 9-3b-4（`restore_environment.sh` との統合）である。**

検証対象の 6 ファイルは、すべてコミット `1975c96` と SHA256 が一致することを確認した。

- `scripts/restore_unity_license.sh`
- `scripts/lib/license_supervisor.py`
- `scripts/lib/license_probe.sh`
- `scripts/lib/common.sh`
- `scripts/lib/process_check.sh`
- `scripts/lib/owned_group.py`

| フェーズ | 終了コード | 処理時間 |
| --- | ---: | ---: |
| 事前確認・旧セッションの履歴化 | 0 | 未計測 |
| `restore_environment.sh --check-only` | 74（ライセンス無効） | 8 秒 |
| `prepare` | 0 | 81 秒 |
| `status` | 0 | 未計測 |
| `login --user-ready --detach` | 0 | 2 秒 |
| `login-wait` | 0 | 0 秒 |
| `activate` | 0 | 8 秒 |
| `status` | 0 | 未計測 |
| `cleanup` | 0 | 2 秒 |
| `verify` | 0 | 10 秒 |
| `status` | 0 | 未計測 |
| `cleanup` の再実行 | 0 | 未計測 |

- 計測できた処理時間の合計は 111 秒である。ブラウザでのサインインにかかった時間と、未計測のフェーズは含まない。
- 状態は `prepared` → `login_started` → `logged_in` → `activated` → `cleaned` → `verified` と遷移した。
- `prepare` の開始から最終確認まで、VM 交換は発生しなかった。

#### パッケージの自動導入（複数回の実機検証で成功）

不足パッケージ（`gnome-keyring`・`libsecret-1-0`・`libsecret-tools`）の導入は、次の流れで複数回成功している。

- 不足パッケージの検出
- apt のロックとプロセスの確認
- 30 秒間隔での連続解放の確認
- `apt-get update`、`apt-get install`
- 導入後の隔離環境の構築

過去の実測では `apt-get update` に約 9 分半かかったケースもあり、正常に終了した。
ただし、スクリプトの内部で実際に apt の競合が起きた場合の再試行の経路は、**Muse では未検証**である（コンテナのスタブでのみ確認）。

#### 認証ブローカー（exe を読めない子孫への対応）の実測

実際の Unity CLI が起動した認証ブローカーを、次の分類で追跡できた。

- `role=broker`、`owner=descendant`、`ident=ok`
- `exe_state=unreadable`、`pidfd=held`
- `stop=supervisor_only`、`terminable=no`

`owner=descendant` は、記録の時点で親（Unity CLI）が生存していたことを示す。

`cleanup` では `SIGTERM -> pid=... role=broker (exe unreadable; identity and ownership re-verified; held pidfd)` に相当するログが出た。
保持した pidfd からの SIGTERM で、ブローカーは正常に終了した。

| 項目 | 修正前（`577b789`） | 修正後（`1975c96`） |
| --- | --- | --- |
| 分類 | exe unreadable により untrackable | 所有関係・同一性を確認済み |
| pidfd | 保持しない | 保持する |
| 停止 | シグナルを送らない | 監視プロセスが同じ pidfd で再確認してから SIGTERM |
| cleanup | 88。ブローカーが残留 | 0。残留なし |

- `ptrace_scope=1` のまま成功した。OS のセキュリティ設定（ptrace_scope・capability）は変更していない。
- ブローカーの exe を読めない原因が dumpable フラグであるという点は、引き続き**推測**である（未確認）。

#### verify の実測

| 項目 | 結果 |
| --- | --- |
| Unity Editor の終了コード | 0 |
| ライセンスエラー | なし |
| `owned_group.py` による残留プロセスの処理 | 正常終了 |
| ライセンスの判定 | valid |
| `verify` の終了コード・状態 | 0、`verified` |
| 処理時間 | 10 秒 |
| ピークメモリ | 576 MiB |
| 最小 MemAvailable | 469 MiB |

専用の D-Bus・キーリング・認証ブローカーを削除したコールド状態で、Unity Editor がライセンスを認識した。

以前の `verify` が終了コード 90 になったのは、検証用ディレクトリに `owned_group.py` を展開し忘れていたためである。
実装の不具合ではなく、検証環境の依存ファイルの不足だった。
**今後、検証用のコードを Muse に取得するときは、個別のファイルではなく、必要なディレクトリ単位（`scripts/` 全体など）で取得することを推奨する**（展開漏れを防ぐため）。

#### 最終確認

| 項目 | 結果 |
| --- | --- |
| 復旧関連プロセス・認証ブローカーの残留 | なし |
| 隔離ディレクトリの残留・`cleanup_pending` | なし |
| `cleanup` の再実行 | 0 |
| 既存キーリングの変更 | なし（0 件） |
| Unity ライセンスファイル | 保持 |
| Git 作業ツリー | クリーン |
| 既存の WebGL ZIP | SHA256 一致 |
| ログへの秘密情報の混入 | なし |
| `ptrace_scope` | 変更なし |

#### 残る未検証事項・制約（今回の成功をもって合格とはしない）

- `run` サブコマンドによる一括復旧の Muse 実機検証
- `restore_environment.sh` との統合の対話型（`run`）での実行と異常系の実機での経路（分割実行の正常系は STEP 9-3b-4 で検証済み）
- 実際に apt の競合が起きた場合の再試行の経路
- 既存のキーリング・D-Bus が存在する環境での非干渉
- ライセンス有効化の上限に達した場合の実機での挙動
- ライセンスの更新・長期利用時の挙動
- 復旧処理の途中で VM 交換が起きた場合の制約
- 監視プロセスの消失後は、exe を読めないプロセスを自動では停止できない（制約）
- 所有関係の走査が原子的でないことによる制約（同じ clock tick 内の PID の再利用は区別できず、確認できなければ追跡不能として扱う）

### Muse 実機検証（PR #13、コミット `577b789`）: 認証・有効化は成功、cleanup が 88

| 手順 | 結果 |
| --- | --- |
| prepare | 0。I1〜I9 すべて PASS |
| login --user-ready --detach | 0 |
| login-wait（別の実行セッション） | 0。Unity CLI の認証に成功。認証情報は専用キーリングに保存され、既存のキーリングへの影響なし |
| activate | 0（7 秒）。`license activate` 0、`license status` 0（Unity Personal・Assigned）。ライセンスファイルが更新された。この間に認証ブローカーが起動した |
| cleanup | **88**（17 秒）。監視プロセス・D-Bus・キーリングは停止したが、認証ブローカーだけが残り `cleanup_pending` になった。verify は未実行 |

認証ブローカー: PID 7756（親 7751 = `license activate` の Unity CLI）、uid 0、comm `unity`、コマンドラインに `--internal-auth-broker-serve` を含む。
監視プロセス（PID 6434）の子孫として検出されたが、`/proc/PID/exe` の読み取りが EACCES で失敗した。このため追跡記録では `role=untrackable`・`identified=no`・`terminable=no`（note `exe unreadable`）とされ、
pidfd の取得に進まなかった（シグナルを送らない扱い）。cleanup の後の確認では、stat・status・comm・cmdline は読めて、exe・cwd・root・environ は EACCES（errno 13）、
`os.pidfd_open` と pidfd による生存確認は成功した。ptrace_scope=1、CAP_SYS_PTRACE なし、NoNewPrivs=1、Seccomp=2。

**原因（確認できた事実と推測）**:
- 事実: Muse で、監視プロセスの子孫（同じ uid 0）の exe・cwd・root・environ が EACCES になり、stat・status・comm・cmdline は読めた。pidfd は取得できた
- 事実（開発環境で再現。開発環境のカーネルには Yama がない）: 読み手に CAP_SYS_PTRACE がなく、対象が `PR_SET_DUMPABLE=0`（dumpable でない）の場合、祖先（subreaper）からでも exe・cwd・root が EACCES になり、
  stat・status・cmdline は読め、`pidfd_open` と `pidfd_send_signal`（SIGTERM）は成功する
- Linux の実装上（ソースの読み取りによる。Muse では未確認）: `/proc` の読み取りは PTRACE_MODE_READ の確認を受け、dumpable でない対象には CAP_SYS_PTRACE が必要。Yama の ptrace_scope=1 は attach だけを制限するため、この判定には関与しない
- 推測（未確認）: Unity CLI のブローカーが自ら dumpable でなくなる（`prctl(PR_SET_DUMPABLE, 0)` 相当。認証情報を扱うプロセスの保護として一般的）ため。
  開発環境の再現では environ は読めたが、Muse では environ も EACCES だった点が異なる（カーネルの版・設定の違いの可能性。未確認）

### exe を読めない子孫の追跡と停止（Muse の実測への対応）

所有関係・同一性の確認と、実行ファイル（exe）による識別を分けた。**exe を読めないことは pidfd の取得を妨げないが、停止の条件を緩める理由にもしない。**

| 分類（追跡記録の `proc.N.*`。inspect の `procinfo` 行） | 値 |
| --- | --- |
| 所有（`owner`） | `child`（監視プロセスが起動した Unity CLI）・`adopted`（親が監視プロセス。subreaper として引き取った子を含む）・`descendant`（親をたどって監視プロセスに到達）・`unconfirmed` |
| 同一性（`ident`） | `ok`（PID・starttime・uid・boot_id・ppid・sid・pgid を読めて、pidfd の取得の前後で一致）・`partial`・`unreadable` |
| exe（`exe_state`） | `ok`・`unreadable`（EACCES・EPERM）・`gone`・`invalid`・`error`・`unknown` |
| pidfd（`pidfd`） | `held`（監視プロセスが記録時から保持）・`released`（終了・停止の後に閉じた）・`none`（取得できない） |
| 役割（`role`） | `unity-cli`・`broker`（引数 `--internal-auth-broker-serve`。役割と停止の順序だけに使う）・`other`・`gnome-keyring-daemon`・`dbus-daemon`・`untrackable` |
| 停止の許可（`stop`） | `supervisor_and_tracked`（exe を読める。監視プロセスの消失後も追跡記録の再確認で停止できる＝`terminable=yes`）・`supervisor_only`（exe を読めない。監視プロセスだけが保持している pidfd で停止できる。`terminable=no`）・`none`（停止しない） |

**exe を読めないプロセスを監視プロセスが停止する条件**（すべて満たす場合だけ。満たさなければ従来どおり追跡不能として記録し、シグナルを送らない）:
1. 監視プロセスの開始後に作られた（starttime が監視プロセス以上）、uid・euid が監視プロセスと同じ、exe が EACCES・EPERM で読めない（他の失敗は対象外）
2. pidfd を取得でき、取得後に読み直した PID・starttime・uid・boot_id が取得前と一致する
3. 取得後に読んだ親子関係で所有を確認できる（直接の子・subreaper として引き取った子・監視プロセスまで親をたどれる子孫。たどる各祖先は監視プロセスの開始後に作られ、子より前に作られていること）
4. 2〜3 の確認の後も pidfd が終了していない（読んだ `/proc` が pidfd のプロセスのものであることの保証）
5. 停止の直前に、記録時から保持している**同じ pidfd** で、PID・starttime・uid・boot_id と所有関係を再確認し、その pidfd で SIGTERM を送る（SIGKILL・`os.kill` は使わない）

**監視プロセスが消失した後**（`stop-tracked`）は、exe を読めないプロセスへ自動ではシグナルを送らない（結果 `exe_unreadable_no_signal`、88）。旧形式の追跡記録（分類のキーがないもの）は
従来どおり `terminable` だけで判断し、後から停止を許可しない。名前・コマンドライン・SID・PGID の一致だけで停止を許可することはない。

**修正前に作られたセッション（旧形式の記録）**: ブローカーは `untrackable` のままで、修正後の cleanup でも自動では停止しない（遡って許可しない）。
完了させるには、利用者がブローカーを確認して終了させ、`cleanup` を再実行する（スクリプトは自動で行わない）。
`577b789` の検証で残ったセッションは、2026-12-11 の最終検証の事前確認で履歴化した（終了コード 0）。

**検証（開発環境、コンテナ）**: `scripts/tests/test_restore_unity_license.sh` 108 ケース（既存 100 + 追加 8）PASS。追加ケースは監視プロセス・Unity CLI を CAP_SYS_PTRACE なし（`setpriv`）で動かし、
スタブのブローカーが実際に `PR_SET_DUMPABLE=0` にするため、**exe の EACCES は実際のもの**である（模擬ではない）。PID の再利用・親の変化・pidfd の取得失敗・stat の読み取り不能・uid の不一致は
関数の差し替え・テスト用の指定による**模擬**である。`test_restore_environment.sh` 880 PASS、`test_m0_isolation_check.sh` 26 PASS、`bash -n`・`shellcheck`・`py_compile` 問題なし。

**Muse での再確認（2026-12-11、実施済み）**: 上記「Muse 最終実機検証」のとおり成功した。
ブローカーは `owner=descendant`・`exe_state=unreadable`・`pidfd=held`・`stop=supervisor_only` として追跡された。
`cleanup` は 0（保持した pidfd からの SIGTERM で終了）、`verify` は 0 だった。

**残る制約**:
- 監視プロセスが消失した後は、exe を読めないプロセスを自動では停止できない（手動での確認と `kill -TERM` が必要）
- 所有の確認の祖先のたどりは原子的でなく、starttime の比較（クロック tick 単位）と pidfd の生存確認で競合を除いている。同じ tick 内の PID 再利用は理論上区別できない（安全側には、確認できなければ追跡不能になる）
- exe を読めないプロセスが exec した場合、実行ファイルの変化は検出できない（同じ pidfd・starttime のプロセスとして扱う）
- Muse で environ まで読めない理由、ブローカーが dumpable でなくなる仕組みは未確認

### Muse 実機検証（2026-12-10）と後片付けの判定

実行環境: Muse（Ubuntu 24.04）、root、Python 3.12.3、subreaper・pidfd 利用可能、ptrace_scope=1、必要なパッケージは導入済み（apt による追加の導入なし）。

#### 2 回目（コミット `121810e`、新形式の baseline）: 成功

| 項目 | 結果 |
| --- | --- |
| prepare | 0（1 秒）。I1〜I9 すべて PASS |
| status（別の実行セッション） | 0 |
| cleanup（別の実行セッション） | 0（2 秒） |
| status（後片付けの確認） | 0 |
| cleanup の再実行 | 0（対象なし） |
| 監視プロセスの別の実行セッション間での継続稼働 | 成功 |
| D-Bus・キーリングの子孫の追跡 | 成功 |
| 全追跡プロセスの SIGTERM による停止 | 成功（SIGKILL の送信なし） |
| 隔離ディレクトリの削除・残留プロセス | 削除に成功、残留プロセスなし、`cleanup_pending` の発生なし |
| 既存のキーリング・既存環境への影響 | なし |

読み取れないプロセスの分類（いずれも根拠付きの WARNING として処理され、削除の判定を妨げなかった。`iso_unverified` は該当なし）:

| プロセス | 分類 |
| --- | --- |
| `hatch` | `preexisting_unreadable`（開始前の記録と一致） |
| `hatch-execd` | `invoker_unreadable`（cleanup の呼び出し元の祖先） |
| cleanup 自身の bash | `invoker_unreadable` |

ログ: `/home/hatch/workspace/logs/cc-muse/restore/20261210_170129_11186/`（prepare）、`/home/hatch/workspace/logs/cc-muse/restore/20261210_170135_11667/`（cleanup）

#### 1 回目（コミット `c258b92`）: cleanup が 88

| 項目 | 結果 |
| --- | --- |
| status（事前） | 0 |
| prepare | 0（1 秒）。I1〜I9 すべて PASS。監視プロセスによる二重 fork 後の D-Bus・キーリングの追跡に成功 |
| 別の実行セッションからの status | 0。監視プロセスの生存・heartbeat・追跡情報を確認 |
| 別の実行セッションからの cleanup | **88**（1 秒）。全追跡プロセスの SIGTERM による停止、stop-result と tracked の整合、SIGKILL なし、ソケット保持者なしまでは成功。既存環境への影響なし |

**cleanup が 88 になった原因**: 隔離ディレクトリを参照するプロセスの確認（`iso_refs`）で、読み取れないプロセス（PID 590 `hatch`、843 `hatch-execd`、7743 一時プロセス）を「参照していないと確認できない」として扱ったため。
Muse では実行環境（ランタイム）自身のプロセスの `/proc/PID/cwd`・`fd` などを、別の実行セッションから読み取れない場合がある。
Muse の ptrace_scope は 1 である。ただし Yama の ptrace_scope=1 は、Linux の実装上 `/proc` の読み取り（PTRACE_MODE_READ）を制限しない。開発環境では、次の場合に同じ読み取り拒否（EACCES）を再現した。

- 対象が非 dumpable のプロセスである
- 対象が読み手より多くの capability を持ち、読み手に CAP_SYS_PTRACE がない

Muse での正確な原因は未確認である。

**修正後の判定**（`121810e`。`license_supervisor.py` の `classify_iso_refs`。シグナルは送らない）: 全プロセスについて次のように分類する。プロセス名・固定 PID による除外は行わない。

| 分類 | 扱い |
| --- | --- |
| 実際に参照している（cmdline・environ にパスを含む、cwd・exe・root・開いているファイルが配下） | 削除しない（88） |
| 追跡対象・監視プロセスで読み取れない（`tracked_unreadable`・`supervisor_unreadable`） | 削除しない（88） |
| 開始後に出現した読み取り不能なプロセス（`new_unreadable`）、PID の再利用（`pid_reused`）、uid・comm の変化（`changed`）、開始前は読めた項目が読めない（`became_unreadable`）、開始前の記録がない（`legacy_baseline`） | 削除しない（88） |
| 開始前から存在した読み取り不能なプロセス（`preexisting_unreadable`）。次の条件をすべて満たす場合だけ: prepare の開始前の記録（`baseline.json` の `procs`）と PID・starttime・boot_id・uid・comm が一致し、読み取れない項目が開始前と同じ（またはその一部）で、監視プロセスより前に開始し、追跡対象でなく、読み取れた範囲に参照がない | 警告（WARNING）としてログに残し、削除を妨げない |
| この cleanup を実行している呼び出し元の祖先で読み取れないもの（`invoker_unreadable`）。祖先に監視プロセスを含まず、追跡対象でなく、読み取れた範囲に参照がない場合だけ | 警告として扱う |
| 走査中に終了したもの（再確認で消滅・starttime の変化を確認） | 対象外 |
| カーネルスレッド（`/proc/PID/stat` のフラグ PF_KTHREAD。利用者空間を持たない） | 対象外 |

警告として扱うのは、ほかの確認がすべて成立している場合に限る。ほかの確認とは、追跡プロセスがすべて終了していること、tracked と stop-result が整合していること、ソケット保持者がいないこと、隔離ディレクトリ内に bind されたままの UNIX ソケットがないこと、隔離ディレクトリの所有者・権限・目印が正しいことである。
開始前から存在するプロセスが prepare の後に読み取れない形で隔離ディレクトリを参照した場合は、検出できない。これが残る制約である。
隔離ディレクトリは root 所有・0700 で prepare の後に作られるため、開始前のプロセスがそのパスを使うには、prepare の後に root の権限でパスを知る必要がある。

#### 旧形式のセッションの手動確認

c258b92 以前の prepare で作ったセッション（`baseline.json` に `procs` がない）は、読み取れないプロセスが開始前から存在したことを確認できない。このため修正後も cleanup は 88（`legacy_baseline`）のままで、自動では完了しない（互換のために判定を緩めることはしない）。
2026-12-10 の Muse 検証で残ったセッション（`/tmp/cc-muse-license.qvX5QEqF`）がこれに当たる。対応は次のいずれか（どちらも利用者が判断して行う。スクリプトは自動で行わない）。

1. Muse の再起動・VM 交換を待つ。boot_id が変わるため、次の prepare・cleanup は状態ファイルを履歴に移すだけでプロセスには何もしない（`/tmp` の扱いは Muse の仕様による）。
2. 手動で確認して片付ける。
   - `sudo scripts/restore_unity_license.sh status` で、次を確認する。
     - 監視プロセスが「終了」である
     - 追跡プロセスがすべて `exited` である
     - 「隔離ディレクトリの参照」が `-` で、「参照を確認できない」には `legacy_baseline` だけが並んでいる
     - bind されたままのソケットが 0 である
   - 並んだ各 PID を `ps -o pid,lstart,user,comm -p PID` で確認し、開始時刻が `current.state` の `created_at` より前であることと、そのプロセスが実行環境のものであることを確かめる。
   - 隔離ディレクトリの中身を確認する（`ls -la`、`find /tmp/cc-muse-license.qvX5QEqF -type s`）。
   - 問題がなければ、隔離ディレクトリを手動で削除し、`/home/hatch/workspace/state/cc-muse/license-restore/current.state` を同じディレクトリの `history/` へ移す。
     状態ファイルを移さずに cleanup を実行すると、隔離ディレクトリがないため 88 のままになる（追跡記録の欠落と区別できないため）。

**実施結果（2026-12-10）**: 1 回目の検証で残った旧形式のセッション（`/tmp/cc-muse-license.qvX5QEqF`）は、利用者の承認のもとで手動で整理した。
旧形式の baseline に対する自動判定は緩めていない。

- 監視プロセスと全追跡プロセスの終了、tracked と stop-result の整合を確認した
- ソケット保持者・bind されたままのソケット・検出できる実際の参照者がないことを確認した
- 読み取れない実行環境のプロセスの開始時刻を確認した
- 隔離ディレクトリの所有者・権限・目印・実体パスを確認した
- 復旧用とパイプライン用の両方のロックを確保した
- 対象の隔離ディレクトリだけを削除し、`current.state` を `history/` へ移した
- 検証ログを保存し、整理後の status で「セッションなし」を確認した

記録: `/home/hatch/workspace/logs/cc-muse/restore/manual-cleanup-20261210_1701.txt`

**未検証事項・制約**:
- 実際の apt によるパッケージ導入（Muse では導入済みで、apt は実行されなかった）
- プラットフォーム側の apt との実際の競合
- Muse に既存の D-Bus・キーリングが存在する場合の非干渉（コンテナのテストでは検証済み）
- Unity CLI・認証ブローカーの追跡（後続 STEP）
- Unity ライセンスの復旧処理（`login`・`login-wait`・`activate`・`verify`・`run`。未実装）
- Muse でプロセス情報の読み取りが拒否される正確な原因
- 開始前から存在する読み取り不能なプロセスが、後から読み取り不能な形で隔離ディレクトリを参照した場合は検出できない（制約）
- 開始後に出現した読み取り不能なプロセスが cleanup の呼び出し元の祖先でない場合は、安全側で 88 になる可能性がある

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
| Blender | 4.5.17 LTS 導入済み（ヘッドレス実行、bpy によるモデル生成、BLEND・FBX・PNG 出力を検証済み。VM 交換後もパイプラインから実行できることを確認） |
| Blender サンプル（家） | Muse で実行確認済み |
| Unity | 6000.3.10f1 導入済み（batchmode 実行、Package Manager、WebGL ビルドを検証済み） |
| Unity ライセンス | Unity Personal 認証済み（VM 交換時は再認証が必要。2026-12-09 の VM 交換後に一時キーリング方式で再有効化済み。2026-12-11 に `restore_unity_license.sh` の分割モードで再有効化し、`verified` を確認） |
| Blender → Unity 連携（FBX） | 検証済み（メッシュ 7 個・マテリアル 5 種類が一致、座標系・スケール正常） |
| WebGL ビルド・表示 | 検証済み（テスト用プロジェクトの成果物を Windows PC の Chrome で表示を確認。本リポジトリのプロジェクトのビルドは成功、表示は未確認） |
| Unity プロジェクト（リポジトリ） | `unity/` に雛形・`SampleHouseBuilder.cs`・Unity が生成した設定ファイル（`ProjectSettings` 一式、`packages-lock.json`）を反映済み。Muse の検証用コピーでコンパイル・シーン生成（正常系・異常系）を検証済み。`WebGLBuilder.cs` による WebGL ビルドを Muse で検証済み（2026-12-09） |
| 一括実行パイプライン | `scripts/run_pipeline.sh` を Muse で正常系の一気通貫実行に成功（2026-12-09、351 秒）。認証ブローカー判定の修正版での再実行と異常系は未検証 |
| Unity テスト用プロジェクト（Muse） | `/home/hatch/workspace/tests/cc-muse/` で FBX 連携・WebGL ビルドを検証済み |
| 環境確認・ライセンス判定 | `scripts/restore_environment.sh` を実装（STEP 9-3b-1）。Muse 実機で検証済み（2026-12-10、段階 A〜C。ライセンス無効時に終了コード 74 で正しく判定。有効時の判定は未検証）。STEP 9-3b-4 で環境復旧の統一の入口とし、ライセンス無効時に `restore_unity_license.sh` を呼んで復旧・再開するよう統合し、分割実行（77 → 78 → 0）を Muse 実機で検証済み（2026-12-11、`26daf27`。対話型の統合実行と異常系は未検証） |
| ライセンス復旧セッションの準備・後片付け | `scripts/restore_unity_license.sh` の `prepare`・`status`・`cleanup` を実装（STEP 9-3b-2）。Muse 実機で検証済み（2026-12-10、`121810e`。隔離・I1〜I9・別の実行セッション間の監視プロセスの継続・SIGTERM による停止・隔離ディレクトリの削除に成功）。`login`・`login-wait`・`activate`・`cleanup`・`verify`（STEP 9-3b-3）は Muse 実機で全フェーズ成功（2026-12-11、`1975c96`。`verified` に到達、認証ブローカーは保持した pidfd で停止）。`run` の実機検証は未実施。`restore_environment.sh` からの分割実行（STEP 9-3b-4）は Muse 実機で `verified` に到達（2026-12-11、`26daf27`） |
| Git LFS | 未設定 |
