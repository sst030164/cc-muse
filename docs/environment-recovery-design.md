# Muse 環境復元スクリプト 詳細設計（STEP 9-2）

本書は、Muse の VM 交換後に実行環境を確認・復元するスクリプト
`scripts/restore_environment.sh` と `scripts/restore_unity_license.sh` の詳細設計である。
**本書は設計のみであり、スクリプトは未実装である。**

関連資料: [environment.md](environment.md)（Muse 実行環境情報）、[../CLAUDE.md](../CLAUDE.md)（開発ルール）、
[../README.md](../README.md) の「一括実行パイプライン」（`scripts/run_pipeline.sh`）。

## 1. 目的と範囲

### 1.1 目的

Muse では VM 交換が頻繁に発生する。`/home/hatch/` 配下の資産は維持されるが、OS パッケージ・D-Bus セッション・
一時キーリング・セッション環境変数・Unity ライセンスの machine binding は失われる、または無効になる場合がある。
VM 交換後に次の作業を、再現可能かつ安全に行えるようにする。

1. 実行環境が `scripts/run_pipeline.sh` を実行できる状態かを確認する（`--check-only` では確認のみ）
2. Unity ライセンスが無効な場合に限り、Unity CLI による正規の手順で再有効化する

### 1.2 範囲外

- machine-id の変更、ライセンス認証の回避（CLAUDE.md により禁止）
- `ptrace_scope` など OS のセキュリティ設定の変更
- Blender・Unity Editor・Unity CLI の再インストール（永続領域に維持されるため。欠落時は報告のみ）
- SSH 秘密鍵の再生成・表示・アップロード、Deploy Key への書き込み権限の付与
- Git の global 設定・リポジトリ設定の書き換え
- GitHub への自動 Push、成果物の外部公開
- ライセンス有効化上限に達した場合の自動対応（報告のみ。7.6 を参照）

## 2. 実測済みの事項

以下は Muse 上で実際に確認された事項であり、設計の根拠とする。

| 区分 | 事項 | 出典 |
| --- | --- | --- |
| 永続領域 | `/home/hatch/` 配下（Blender 4.5.17 LTS、Unity Editor 6000.3.10f1 と WebGL Build Support、Unity CLI 1.3.0、`unity-run`、Git リポジトリ、SSH Deploy Key と SSH 設定、Unity ライセンス権利ファイル、成果物・ログ）は VM 交換後も維持される | STEP 9-1 の報告 |
| 消失・無効化 | OS パッケージ、D-Bus セッション、一時キーリング、セッション環境変数、Unity ライセンスの machine binding は復旧が必要になる場合がある | 同上 |
| machine-id | これまでに 7 種類の値を観測 | 同上 |
| ライセンス無効 | VM 交換でライセンスが無効化され、Unity Editor の終了コードが `198` になる | environment.md |
| 再有効化手順 | 4.1 の 13 手順で再有効化に成功（2026-12-09 を含む） | STEP 7-5・9-1 の報告 |
| 所要時間 | パッケージ復元 47 秒〜10 分程度、直近の準備全体 53 秒 | STEP 9-1 の報告 |
| キーリング停止後 | 一時キーリング・D-Bus を停止した状態（コールド状態）でも Editor がライセンスを認識する | environment.md |
| 認証ブローカー | `unity --internal-auth-broker-serve`（実行ファイル `/home/hatch/tools/unity-cli/bin/unity`、RSS 約 23 MiB）が認証後に残る | STEP 7-5 |
| 認証ブローカーの識別 | Yama `ptrace_scope` は `1`。別セッションの認証ブローカーは root でも `/proc/PID/exe` を取得できない場合がある。ブローカーは init へ reparent される場合がある | STEP 9-1 の報告 |
| サインイン URL | 有効時間は約 5 分 | STEP 9-1 の報告 |
| Unity CLI | 実行ファイル `/home/hatch/tools/unity-cli/bin/unity`、ラッパー `/home/hatch/bin/unity-cli` | environment.md |
| Unity Editor の起動 | 必ず `/home/hatch/bin/unity-run`（`setpriv --reuid 0 --regid 65534 --clear-groups`）経由 | environment.md |
| SSH | `/home/hatch/.ssh/config` が永続化されている。OpenSSH は `/root/.ssh` を参照するため、設定ファイルの明示（`ssh -F`）が必要 | STEP 9-1 の報告 |
| Git | 実効 global 設定は `/var/lib/hatch/git/config`。リポジトリ内の `core.sshCommand` は Muse ランタイムによって除去される場合がある | 同上 |
| Unity 起動確認 | フルプロジェクト（検証用コピー）での起動確認: 34 秒、ピークメモリ 722 MiB | README（STEP 7-5） |
| メモリ | available は通常 400〜800 MiB。WebGL ビルドでは最小 MemAvailable 198 MiB まで低下 | environment.md |

## 3. 設計上の仮定・未検証事項

実装・実機テストで確認するまでは仮定として扱う。**太字**は本 STEP で特に未検証と指定された事項。

| ID | 事項 | 本書での扱い |
| --- | --- | --- |
| U1 | **一時キーリングの完全隔離**（`XDG_DATA_HOME`・`XDG_RUNTIME_DIR`・`--control-directory`・専用 D-Bus アドレスで、既存キーリング・既存 D-Bus に一切触れないこと） | 6 章の方式を第一案とし、実機テストで検証する。検証できなかった場合は実測済みの方式（環境変数を変えない作成・削除）に戻す選択肢を残す |
| U2 | **認証ブローカーの自動追跡・終了** | 8 章の方式で所有権を判定し、確実に識別できた場合のみ SIGTERM を送る。識別できない場合は終了せず報告する |
| U3 | **Muse での対話的な標準入力** | 対話モードと分割モード（7.4）の両方を用意する。分割モードを既定の推奨とする |
| U4 | **ライセンス有効化上限に達した場合の対応** | 自動対応しない。失敗として報告し、ユーザーの手動対応を案内する（7.6） |
| U5 | `unity-cli auth login` が標準入力を必要とせず、URL を標準出力に表示した後、サインイン完了まで待機して終了する | 出力の捕捉方法を 7.4 で設計。実機で確認する |
| U6 | `unity-cli license status` の出力に `Unity Personal`・`Assigned` が含まれる形式 | 文字列の照合で判定。形式が異なれば「判定不能」として停止する |
| U7 | Unity CLI がトークンを Secret Service（D-Bus 経由のキーリング）に保存し、それ以外の秘密情報を `HOME` 配下に書き込まない | 実機で、実行前後の `~/.config`・`~/.local/share`・`~/.cache` の変更ファイル一覧（内容は読まない）を記録して確認する |
| U8 | Unity Editor のライセンス権利ファイルの場所は `XDG_DATA_HOME`・`XDG_RUNTIME_DIR` の変更の影響を受けない | Unity CLI・Editor には `XDG_*` を変更した環境を渡さない設計で回避する（6.3） |
| U9 | `dbus-daemon` は Muse の基本イメージに含まれる | 欠落時は報告のみ（パッケージ名を推測して追加しない） |
| U10 | `gnome-keyring-daemon --control-directory` と `dbus-daemon --address=unix:path=...` が Ubuntu 24.04 の版で期待どおり動く | 実機テストで確認 |
| U11 | Muse のカーネルで `pidfd_open`（Linux 5.3 以降）と `pidfd_send_signal` が利用できる | 実行時に判定し、利用できない場合は starttime による検証のみで送信する（8.5） |
| U12 | 空の依存関係の最小 Unity プロジェクトでの起動確認は、フルプロジェクトより短時間・低メモリで済む | 実機で計測する |
| U13 | 最小プロジェクトでもライセンス無効時は終了コード `198` またはログのライセンスエラーになる | 次回の VM 交換時に確認する |
| U14 | WebGL Build Support の有無は `Editor/Data/PlaybackEngines/WebGLSupport/` の存在で判定できる | 実機で配置を確認する |
| U15 | `/tmp` が VM 交換で消える（隔離ディレクトリの置き場所として妥当） | キーリングは隔離ディレクトリ内でもパスワードで暗号化されるため、仮定が外れても平文の秘密は残らない |

## 4. 全体構成

### 4.1 ライセンス復旧の実績手順（実測済み）

1. `dpkg` でパッケージ確認
2. 不足時のみ `apt-get update`
3. `apt-get install -y --no-install-recommends gnome-keyring libsecret-1-0 libsecret-tools`
4. `dbus-daemon --session --fork --print-address=1 --print-pid=1`
5. メモリ内で生成したパスワードを標準入力で `gnome-keyring-daemon --unlock --components=secrets` に渡す
6. `secret-tool store` / `lookup` / `clear` による確認
7. `unity-cli auth login`
8. ユーザーによるブラウザサインイン
9. `unity-cli license activate --personal --accept-eula`
10. `license status` で Unity Personal / Assigned を確認
11. 認証ブローカー終了
12. 一時キーリングと D-Bus の停止・削除
13. コールド状態で Unity Editor の起動確認

### 4.2 スクリプトの役割

| スクリプト | 役割 | 環境の変更 |
| --- | --- | --- |
| `scripts/restore_environment.sh` | VM 交換後の入口。環境を確認し、ライセンス無効時のみ `restore_unity_license.sh` を呼ぶ | `--check-only` ではなし（ログ・状態記録と、ライセンス確認用プロジェクトの `Library` 作成のみ）。通常モードでもライセンス以外は確認のみ |
| `scripts/restore_unity_license.sh` | 4.1 の手順をフェーズに分けて実行する | OS パッケージの導入、隔離ディレクトリ・D-Bus・キーリングの作成と削除、Unity CLI による認証・有効化 |
| `scripts/run_pipeline.sh`（既存） | Blender → Unity → WebGL → ZIP | 変更しない（12 章） |

共通処理（ログ、ロック、プロセス判定、所有プロセスの記録と停止）は `scripts/lib/` 配下のライブラリに置く案とする（13.1）。

### 4.3 処理の流れ

```
restore_environment.sh [--check-only]
  ├─ 0. 準備: 引数確認、ロック、ログ・状態ディレクトリ
  ├─ 1. 環境確認（5.2 の各項目。ライセンス以外）
  ├─ 2. 実行中の Blender・Unity 関連プロセスの確認（あれば停止して終了）
  ├─ 3. ライセンス確認: 最小プロジェクトで Unity Editor を起動（unity-run 経由）
  │      ├─ 有効 → 4 へ
  │      ├─ 無効（198 / ログ）→ --check-only なら報告して終了
  │      │                    → 通常モードなら restore_unity_license.sh を呼ぶ（5.5）
  │      └─ 判定不能（タイムアウト・その他の終了コード）→ 報告して終了（復旧は行わない）
  └─ 4. 状態記録とサマリー

restore_unity_license.sh <フェーズ>
  prepare  : パッケージ確認・導入 → 隔離ディレクトリ → D-Bus → キーリング → secret-tool 確認
  login    : ユーザーの準備完了を確認 → サインイン URL を発行 → 完了を待つ（タイムアウトあり）
  activate : license activate → license status の確認
  cleanup  : 所有するプロセス（ブローカー・キーリング・D-Bus）の停止 → 隔離ディレクトリの削除
  verify   : コールド状態で最小プロジェクトの Unity Editor 起動を確認
  run      : prepare → login → activate → cleanup → verify を対話的に連続実行
  status   : 復旧セッションの状態を表示（変更なし）
```

## 5. restore_environment.sh

### 5.1 使い方

```
scripts/restore_environment.sh [--check-only] [--skip-network] [--skip-unity]
                               [--license-mode auto|interactive|split|none] [-h|--help]
```

| オプション | 内容 |
| --- | --- |
| `--check-only` | 確認のみ行う。OS パッケージの導入、D-Bus・キーリングの作成、ライセンス復旧は行わない |
| `--skip-network` | `git ls-remote` による GitHub 接続確認を省略する（SSH の承認操作ができない場合） |
| `--skip-unity` | ライセンス確認用の Unity Editor 起動を省略する（ライセンスは「未確認」と記録） |
| `--license-mode` | ライセンス無効時の動作。`auto`（既定）: 標準入力が端末なら `interactive`、そうでなければ `split`。`interactive`: `restore_unity_license.sh run` を呼ぶ。`split`: `restore_unity_license.sh prepare` まで実行し、続きのコマンドを案内して終了する。`none`: 復旧せず報告のみ |

`--check-only` では `--license-mode` は無視される（常に `none` と同じ）。

### 5.2 確認項目

各項目の結果は `OK` / `WARN` / `NG` / `SKIP` で記録する。`NG` が 1 件でもあれば、ライセンス確認より前の段階で終了する（ライセンス確認・復旧は行わない）。

| 項目 | 確認内容 | NG の条件（WARN の条件） |
| --- | --- | --- |
| OS | `/etc/os-release` の `ID=ubuntu`、`VERSION_ID=24.04` | 不一致（パッチ版の違いは WARN にしない） |
| CPU アーキテクチャ | `uname -m` が `x86_64` | 不一致 |
| machine-id | `/etc/machine-id` を読み、前回記録との差分を確認。履歴に追記（10.6） | 読めない場合は WARN（ライセンス判定には使わない） |
| boot_id | `/proc/sys/kernel/random/boot_id` を記録（プロセスの識別と、前回の状態が同じ起動中のものかの判定に使う） | 読めない場合は NG（プロセス管理の前提が崩れるため） |
| 実行ユーザー | `id -u`。apt・`unity-run`（`setpriv --reuid 0`）の実行可否に関わる | ライセンス復旧が必要で root でない場合は NG（確認のみなら WARN） |
| 永続領域 | `/home/hatch` がディレクトリで書き込み可能。必要なディレクトリ（`tools`・`bin`・`workspace`）が存在 | 存在しない・書き込めない |
| ディスク空き容量 | `/home/hatch` と `/`・`/tmp`（apt のため）の空き | `/home/hatch` が 1 GiB 未満は NG、5 GiB 未満は WARN。`/` が 500 MiB 未満は WARN（パッケージ導入時は NG） |
| Blender | `/home/hatch/bin/blender` の実体が `/home/hatch/tools/blender/blender-4.5.17-linux-x64/blender` であり実行可能。`blender --version` の 1 行目が `Blender 4.5.17` で始まる（タイムアウト 60 秒） | 不一致・実行不可 |
| Unity Editor | `/home/hatch/bin/unity` の実体が `/home/hatch/tools/unity/6000.3.10f1/Editor/Unity` で実行可能。バージョンは 5.4 のライセンス確認ログ（`Version '6000.3.10f1'` 相当の行）でも確認する | 不一致・実行不可 |
| WebGL Build Support | `.../Editor/Data/PlaybackEngines/WebGLSupport/` が存在（U14） | 存在しない |
| Unity CLI | `/home/hatch/bin/unity-cli` と実体 `/home/hatch/tools/unity-cli/bin/unity` が実行可能。`unity-cli --version` が成功し `1.3.0` を含む（出力形式は未検証。含まない場合は WARN） | 実行不可 |
| unity-run | 実行可能で、内容が既知の 1 行（`exec setpriv --reuid 0 --regid 65534 --clear-groups /home/hatch/bin/unity "$@"`）と一致 | 不一致（内容は表示するが変更しない） |
| Git | `git` の存在、リポジトリ `/home/hatch/workspace/repositories/cc-muse` が存在し `main`・作業ツリーがクリーン | 存在しない（クリーンでない・main でないは WARN） |
| SSH・GitHub 接続 | 9 章 | 9 章 |
| 実行中のプロセス | 5.3 | Blender・Unity Editor・判別できないプロセスがある |
| メモリ・スワップ | `/proc/meminfo` の MemAvailable・SwapTotal・SwapFree | MemAvailable が 600 MiB 未満は WARN（Unity 起動前に再確認） |
| D-Bus・キーリングの有無 | `dbus-daemon`・`gnome-keyring-daemon`・`secret-tool` の有無（`dpkg-query` と `command -v`） | 確認のみ（不足は WARN。ライセンス復旧時に導入） |
| Unity ライセンス | 5.4 | 無効・判定不能 |

### 5.3 実行中のプロセスの確認

`scripts/run_pipeline.sh` の判定（README「実行中のプロセスの確認」）と同じ規則を使う。実装時は判定関数を共通ライブラリ
`scripts/lib/process_check.sh` に移し、両スクリプトから使う（13.1）。

- Blender、Unity Editor とその関連プロセス、判別できないプロセス → NG（ライセンス確認の前に終了）
- Unity CLI 認証ブローカー（実行ファイルとコマンドラインが一致）、Unity Licensing Client → 許可し、PID・starttime・実行ファイルを記録
- 実行ファイルを取得できない認証ブローカー候補（別セッションのものなど） → `run_pipeline.sh` と同じく「判別できない」として NG。
  ただし `restore_environment.sh` では、終了させずに「VM 交換前・前回の復旧作業の残りの可能性がある」と案内する

いずれの場合も、このスクリプトがプロセスを終了させることはない。

### 5.4 ライセンス確認（最小 Unity プロジェクト）

machine-id の変化だけでライセンス無効と断定せず、Unity Editor の実際の起動結果で判定する。

**専用プロジェクト**

| 項目 | 内容 |
| --- | --- |
| パス | `/home/hatch/workspace/tests/cc-muse/license-probe`（固定。検証用コピー `unity-repo-test` や成果物とは別） |
| 内容 | スクリプトに埋め込んだテンプレートから生成する。`Assets/`（空）、`Packages/manifest.json`（`{"dependencies": {}}`）、`ProjectSettings/ProjectVersion.txt`（`m_EditorVersion: 6000.3.10f1`）、目印ファイル `.cc-muse-license-probe` |
| 再利用 | 存在し目印があれば再利用する（`Library` を残して 2 回目以降を短縮）。目印がない既存ディレクトリは変更せず NG とする |
| 作り直し | `--recreate-probe` 指定時のみ。`run_pipeline.sh` の検証用コピーと同じく、固定パス・シンボリックリンクなし・目印ありを確認してから削除する |

**起動コマンド**（`-executeMethod` なし。起動して終了するだけ）

```bash
/home/hatch/bin/unity-run -batchmode -nographics -quit \
  -projectPath /home/hatch/workspace/tests/cc-muse/license-probe \
  -logFile <ログディレクトリ>/unity_license_probe.log
```

- タイムアウト 600 秒（初回は `Library` 作成のため長め）。`setsid` で独立したプロセスグループとして起動し、タイムアウト時は
  `run_pipeline.sh` と同じくグループに SIGTERM → 猶予後 SIGKILL（このプロセスはスクリプト自身が起動したため所有が明確）
- メモリはピークを計測して記録する（U12）
- 実行前に 5.3 を再確認する（並列実行しない）

**判定**

| 結果 | 条件 | 扱い |
| --- | --- | --- |
| 有効 | 終了コード 0、かつログにライセンスエラーのパターンがない | OK |
| 無効 | 終了コード `198`、またはログにライセンスエラーのパターン（`run_pipeline.sh` と同じ） | 5.5 へ |
| 判定不能 | タイムアウト、その他の終了コード、ログがない | NG（復旧は行わず報告。ライセンス以外の原因の可能性があるため） |

有効と判定しても、将来の有効性は保証しない（README の記載と同じ）。

### 5.5 ライセンス無効時の動作

| モード | 動作 | 終了コード |
| --- | --- | --- |
| `--check-only` / `none` | 無効であること、machine-id の変化の有無、復旧コマンドを表示 | 74 |
| `split`（標準入力が端末でない場合の既定） | `restore_unity_license.sh prepare` を実行し、成功したら次に実行すべきコマンド（`login` 以降）を表示して終了 | prepare 成功時 77（ユーザー操作待ち）、失敗時 76 |
| `interactive` | `restore_unity_license.sh run` を実行し、成功後に 5.4 を再実行して有効を確認 | 成功 0、失敗 76 |

`restore_unity_license.sh` の終了コードはサマリーと状態ファイルに記録する。

### 5.6 出力

- 標準出力: 各項目の結果と、最後にサマリー（`run_pipeline.sh` と同じ形式の表）
- ログ: 10.5
- 状態: 10.6

## 6. 一時キーリングと D-Bus の隔離

### 6.1 方針

- 復旧処理専用の隔離ディレクトリを作り、D-Bus・キーリングのファイル・ソケットをその中に閉じ込める
- 既存のキーリング（`~/.local/share/keyrings` など）、既存の D-Bus セッション、既存の認証情報は読み書き・削除しない
- 隔離の範囲は「D-Bus デーモンとキーリングデーモン」に限定し、Unity CLI・Unity Editor には `XDG_*` を変更した環境を渡さない（U8）

### 6.2 隔離ディレクトリ

| 項目 | 内容 |
| --- | --- |
| 作成 | `mktemp -d /tmp/cc-muse-license.XXXXXXXX`（モード 0700、所有者は実行ユーザー） |
| 構成 | `runtime/`（0700、`XDG_RUNTIME_DIR`）、`runtime/bus`（D-Bus ソケット）、`runtime/keyring/`（キーリングの制御ディレクトリ）、`data/`（0700、`XDG_DATA_HOME`。キーリングファイルは `data/keyrings/`）、`login/`（0700、サインイン URL を一時的に置く。7.4） |
| 目印 | `.cc-muse-license-session`（復旧セッション ID と boot_id） |
| 置き場所 | `/tmp`（VM 交換で消える想定。U15）。永続領域には置かない |
| 削除 | `cleanup` フェーズで、所有するプロセスがすべて終了したことを確認してから、目印・パターン（`/tmp/cc-muse-license.*`）・シンボリックリンクでないことを確認して削除する |

### 6.3 プロセスごとの環境

| プロセス | 渡す環境 |
| --- | --- |
| `dbus-daemon` | `env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=<隔離>/runtime XDG_DATA_HOME=<隔離>/data` |
| `gnome-keyring-daemon` | 上記に加え `DBUS_SESSION_BUS_ADDRESS=unix:path=<隔離>/runtime/bus` |
| `secret-tool` | `DBUS_SESSION_BUS_ADDRESS=unix:path=<隔離>/runtime/bus` のみ変更 |
| `unity-cli`（認証ブローカーを含む） | `DBUS_SESSION_BUS_ADDRESS=unix:path=<隔離>/runtime/bus` のみ変更。`HOME`・`XDG_*` は変更しない |
| Unity Editor（verify） | 復旧セッションの環境を一切渡さない（`DBUS_SESSION_BUS_ADDRESS` を外したコールド状態） |

- 呼び出し元のシェルに既存の `DBUS_SESSION_BUS_ADDRESS` があっても使わない（既存セッションのキーリングに書き込まないため）
- 環境変数は各コマンドの起動時にだけ渡し、呼び出し元のシェルには書き出さない

### 6.4 D-Bus

- 第一案: `dbus-daemon --session --fork --print-address=1 --print-pid=1 --address=unix:path=<隔離>/runtime/bus`
  （実測済みの方式に `--address` を加えたもの。U10）
- `--address` が使えない場合: 実測済みの方式（`--address` なし）に戻す。この場合ソケットの場所は D-Bus の既定になるため、
  隔離は「専用のデーモンで、アドレスを知っているのはこの処理だけ」という水準になる（U1 として記録）
- 出力されたアドレスと PID を受け取り、直ちに 8.3 の識別情報を記録する
- 起動確認: `dbus-send --bus=<アドレス> --dest=org.freedesktop.DBus --print-reply / org.freedesktop.DBus.GetId`（タイムアウト 10 秒）

### 6.5 キーリング

- パスワードは `head -c 32 /dev/urandom | base64` の出力をシェル変数に保持する（ファイル・引数・ログに出さない）
- `printf '%s' "$password" | gnome-keyring-daemon --unlock --components=secrets --control-directory=<隔離>/runtime/keyring`
  （`printf` は bash の組み込みのため、パスワードがプロセスのコマンドラインに現れない。実測済みの方式に `--control-directory` を加えたもの。U10）
- 起動後、パスワード変数を `unset` する。以降のフェーズではパスワードを使わない（キーリングは解錠されたまま残る）
- キーリングデーモンの PID は、専用 D-Bus 上で `org.freedesktop.secrets` を所有するプロセスの PID
  （`org.freedesktop.DBus.GetConnectionUnixProcessID`）として取得する。専用 D-Bus のアドレスを知っているのはこの処理だけなので、
  所有権の根拠になる（8.2）
- 確認（実測済みの手順 6）: 復旧セッション ID を属性に持つテスト用の項目を `secret-tool store`（値は乱数を標準入力で渡す）→
  `lookup`（結果はメモリ上で比較し、表示・記録しない）→ `clear` の順に実行する

### 6.6 隔離の検証（実機テストで行う。U1）

- 実行前後で `~/.local/share/keyrings/` のファイル一覧・更新時刻・サイズが変わらないこと（内容は読まない）
- 既存の D-Bus セッション（あれば）に `org.freedesktop.secrets` の所有者の変化がないこと
- `cleanup` 後に隔離ディレクトリが残らず、復旧セッションの D-Bus・キーリングのプロセスが残らないこと

## 7. restore_unity_license.sh

### 7.1 使い方

```
scripts/restore_unity_license.sh prepare  [--yes]
scripts/restore_unity_license.sh login    --user-ready [--detach]
scripts/restore_unity_license.sh login-wait
scripts/restore_unity_license.sh activate
scripts/restore_unity_license.sh cleanup
scripts/restore_unity_license.sh verify
scripts/restore_unity_license.sh run       # 対話モード（prepare → login → activate → cleanup → verify）
scripts/restore_unity_license.sh status
```

各フェーズは状態ファイル（10.6）の `phase` を確認し、順序に従わない呼び出しは終了コード 80 で拒否する
（例外: `cleanup` と `status` はどの状態からでも実行できる）。

### 7.2 prepare

1. 前提確認: root であること、ロック（10.2）、`restore_environment.sh` と同じプロセス確認（5.3）、boot_id の記録
2. 既存の復旧セッションの確認: 同じ boot_id で `prepared` 以降の状態が残っていれば、所有プロセスの識別情報（8.3）を再確認し、
   すべて生存・一致していれば再利用する（冪等）。一致しないものがあれば `cleanup` を案内して終了する
3. パッケージ確認: `dpkg-query -W -f='${Status}' gnome-keyring libsecret-1-0 libsecret-tools`。すべて導入済みなら apt を実行しない
4. 不足時のみ導入: `apt-get update` → `apt-get install -y --no-install-recommends gnome-keyring libsecret-1-0 libsecret-tools`
   - `DEBIAN_FRONTEND=noninteractive`、`-o Dpkg::Lock::Timeout=120`、全体を `timeout 900`（実績最大約 10 分）
   - 出力は `apt.log` に保存（秘密情報を含まない）
   - 失敗・タイムアウト時は終了コード 81。部分的に導入されたパッケージは削除しない（次回の再実行で補完される）
5. `dbus-daemon` の存在確認（U9）。なければ終了コード 82（パッケージ名を推測して導入しない）
6. 隔離ディレクトリ作成（6.2）→ D-Bus 起動（6.4）→ キーリング起動（6.5）→ `secret-tool` による確認
7. 状態を `prepared` にして、次のコマンドを表示する

### 7.3 サインインのタイミング

サインイン URL の有効時間は約 5 分のため、次の順序を守る。

1. `prepare` を完了させる（パッケージ・キーリングの準備で時間を使い切らない）
2. ユーザーの準備完了を確認する
   - 対話モード（`run`）: 「ブラウザでサインインできる状態か」を表示し、`yes` の入力を待つ（タイムアウト 30 分。超えたら URL を発行せずに終了）
   - 分割モード: `login --user-ready` の指定をもって準備完了とする（ユーザーが準備できたことを Muse 上の操作者に伝えてから実行する運用）
3. その後に `unity-cli auth login` を起動して URL を発行する
4. タイムアウト（既定 330 秒。URL の有効時間 約 5 分 + 余裕）で打ち切る。**自動では再試行しない**
5. 再試行はユーザーが `login --user-ready` を再実行した場合のみ。同じ復旧セッションでの試行回数を記録し、3 回を超えたら拒否する
   （`cleanup` からやり直す）

### 7.4 login（URL の発行と完了待ち）

`unity-cli auth login` は、URL を表示してサインイン完了まで待機する想定（U5）。Muse で長時間のコマンド出力を逐次表示できない可能性（U3）に備え、2 方式を用意する。

| 方式 | 動作 | 用途 |
| --- | --- | --- |
| フォアグラウンド（既定） | `setsid` で新しいセッションとして `unity-cli auth login` を起動し、出力を逐次表示しながら完了（またはタイムアウト）を待つ | 出力が逐次表示される端末 |
| `--detach` | 同様に起動して出力を隔離ディレクトリの `login/output`（0600）に書き、URL の行が現れたら（最大 30 秒）URL を表示してコマンドは終了する。ログインプロセスは動作し続ける。その後 `login-wait` で完了・タイムアウトを確認する | コマンドの終了まで出力が表示されない環境 |

- URL はサインイン用の一時的な情報を含む可能性があるため、**端末（標準出力）にのみ表示し、ログ・状態ファイルには書かない**
- `login/output` には URL が含まれるため、`login-wait` の完了時と `cleanup` で削除する。ログには「URL を表示した」ことと時刻だけを記録する
- ログインプロセスは 8 章の方式で追跡する（このときに起動される認証ブローカーを含む）
- `login-wait`: ログインプロセスの終了を最大で「発行時刻 + 330 秒」まで待つ。終了コード 0 なら `logged_in`、それ以外・タイムアウトなら終了コード 84（タイムアウト時はログインプロセスに SIGTERM。8.4）
- `unity-cli` の出力のうち、ログに残すのは許可リストに一致する行（成功・失敗を示す定型文）だけとする。それ以外は記録しない

### 7.5 activate

1. 状態が `logged_in` であることを確認
2. `unity-cli license activate --personal --accept-eula`（タイムアウト 120 秒。`DBUS_SESSION_BUS_ADDRESS` のみ専用 D-Bus に変更）
3. `unity-cli license status`（タイムアウト 60 秒）の出力に `Unity Personal` と `Assigned` が含まれることを確認（U6）
4. 成功で `activated`。失敗は終了コード 85（activate 失敗）・86（status 不一致）

`--accept-eula` は Unity Personal の利用規約への同意を意味する。ユーザーは本プロジェクトの初期段階で Unity Personal の規約に同意済みである。
規約の改定などで追加の同意が必要な旨が表示された場合は、自動で進めず報告する。

### 7.6 ライセンス有効化上限に達した場合（U4。未検証）

- 有効化の失敗はすべて終了コード 85 とし、自動で再試行しない
- `unity-cli` の出力から上限到達を判定する文言は不明のため、判定は行わない。失敗時は「Unity ID のアカウントページで
  不要になった有効化（過去の VM など）を解除してから再実行する」可能性を含めて案内する
- 過去の有効化の解除（返却）をスクリプトから行う機能は設けない
- machine-id が 7 種類観測されていることから、VM ごとに有効化が消費されている可能性がある。実機で上限・返却の扱いを確認するまで未検証とする

### 7.7 cleanup

1. 所有するプロセスを 8 章の手順で停止する（認証ブローカー → ログインプロセスの残り → キーリング → D-Bus の順）
2. 停止を確認できたら隔離ディレクトリを削除する（6.2）
3. 識別できないプロセス・SIGTERM で終了しないプロセスがあれば、削除せずに報告し終了コード 88（隔離ディレクトリは残す。D-Bus のソケットを消すと
   残ったプロセスの状態が分からなくなるため）
4. 状態を `cleaned` にする。`activated` を経ずに `cleanup` した場合は `aborted` とする

既存の認証ブローカー（復旧処理の開始前から存在したもの）には一切シグナルを送らない。

### 7.8 verify

1. 復旧セッションのプロセスが残っていないこと（状態 `cleaned`）を確認
2. `DBUS_SESSION_BUS_ADDRESS` などを外したコールド状態で、5.4 と同じ最小プロジェクトの起動確認を行う
3. 有効なら `verified`（終了コード 0）、`198` なら終了コード 87

### 7.9 run（対話モード）

`prepare` → 準備完了の確認 → `login`（フォアグラウンド）→ `activate` → `cleanup` → `verify` を連続して行う。
途中で失敗した場合も `cleanup` を実行してから終了する（`activate` に成功していれば、その結果は保持される）。

## 8. 認証ブローカーと所有プロセスの管理

### 8.1 原則

- 復旧処理の開始前から存在するプロセスは終了しない（開始時に、Unity CLI・D-Bus・キーリング関連のプロセスの PID と starttime を記録し、除外する）
- 終了させてよいのは、復旧処理が起動し、起動中から追跡して識別情報を記録したプロセスだけ
- argv[0]・コマンドライン・PID 集合の差分は、所有権の根拠にしない（識別の補助にのみ使う）
- 確実に識別できない場合は、終了させず PID・判定理由を報告する
- シグナルは SIGTERM のみ。猶予（既定 15 秒）内に終了しなければ SIGKILL は送らずに報告する
  （例外: 5.4 のライセンス確認の Unity Editor はスクリプトの直接の子プロセスグループであり、`run_pipeline.sh` と同じく SIGKILL まで行う）

### 8.2 所有権の根拠

次のいずれか 1 つ以上を満たし、かつ 8.3 の識別情報が一致する場合に「所有」と判定する。

| 根拠 | 内容 | 想定する対象 |
| --- | --- | --- |
| A. 直接の子 | スクリプトが起動し、`$!` で PID を得たプロセス | `unity-cli auth login`（`setsid` で起動）、Unity Editor |
| B. 復旧セッションの SID | `setsid` で作ったセッション（SID = 起動したプロセスの PID）に属するプロセス。init へ reparent されても SID は変わらない。セッション ID は、そのセッションのプロセスが 1 つでも存在する間は再利用されない | ログインプロセスが起動した認証ブローカー（ブローカー自身が `setsid` しない場合） |
| C. 専用 D-Bus への接続 | 専用 D-Bus 上の接続名の所有者 PID（`ListNames` → `GetConnectionUnixProcessID`）。アドレスを知っているのは復旧処理だけ | キーリングデーモン、認証ブローカー（D-Bus 接続を保持している場合） |
| D. 起動時の自己申告 | `dbus-daemon --print-pid` が出力した PID を、出力直後に識別情報とともに記録したもの | D-Bus デーモン |
| E. 子孫の追跡記録 | ログインプロセスの実行中に 0.5 秒間隔で子孫（`/proc/PID/stat` の ppid を辿る）を走査し、まだ子孫である間に識別情報を記録したもの | 認証ブローカー（自身で `setsid` して B が使えない場合） |

いずれにも当たらない認証ブローカー（開始前から存在したもの、別セッションのもの）は対象外とし、存在だけを報告する。

### 8.3 識別情報

所有と判定した時点（実行ファイルのパスを確認できる段階）で、次を状態ファイルに記録する。

| 項目 | 取得元 |
| --- | --- |
| `pid` | — |
| `starttime` | `/proc/PID/stat` の 22 番目のフィールド（起動からのクロック数）。コマンド名に空白・括弧を含む場合に備え、最後の `)` 以降を分割する |
| `boot_id` | `/proc/sys/kernel/random/boot_id` |
| `sid`・`pgid` | `/proc/PID/stat` の 6・5 番目 |
| `exe` | `/proc/PID/exe` の実体パス（取得できた場合） |
| `uid` | `/proc/PID/status` の `Uid` |
| `role` | `dbus`・`keyring`・`login`・`broker` |
| `evidence` | 8.2 の A〜E のどれで判定したか |

コマンドライン引数は記録しない（ブローカーの判定に使った場合も、判定結果だけを記録する）。

### 8.4 終了の手順

1. 状態ファイルの `boot_id` が現在と一致することを確認（VM 交換・再起動後の古い記録では何もしない）
2. 8.5 の方法で対象プロセスへのハンドルを得て、`starttime`・`uid`・`exe`（記録がある場合。現在取得できない場合は不一致として扱う）を再確認する。
   `role=broker` は、さらにコマンドラインが `unity --internal-auth-broker-serve` であること（補助的な確認）
3. すべて一致した場合だけ SIGTERM を送る
4. 15 秒待って終了を確認する。終了しなければ PID・役割を報告し、`cleanup` を終了コード 88 で終える
5. 一致しない場合はシグナルを送らず、「PID が再利用されたか、別のプロセスに置き換わった可能性」として報告する

### 8.5 PID 再利用対策（pidfd の検討）

| 方式 | 内容 | 判断 |
| --- | --- | --- |
| PID + starttime + boot_id の再確認のみ | 確認とシグナル送信の間に再利用される競合が理論上残る | 最低限の方式（pidfd が使えない場合） |
| pidfd | `python3 -I` の小さな補助処理で `os.pidfd_open(pid)` → `/proc/PID/stat` の starttime を再確認 → 一致すれば `signal.pidfd_send_signal(fd, SIGTERM)`。pidfd を開いた後に starttime が一致すれば、その pidfd は記録したプロセスを指すため、送信までの競合がない | **採用**（システムの Python 3.12.3 は対応。カーネルの対応は実行時に判定する。U11） |
| bash だけでの pidfd | bash には pidfd を保持する手段がない | 不採用 |
| フェーズをまたいだ pidfd の保持 | 分割モードではプロセスが別の呼び出しになるため保持できない | 不採用（フェーズごとに 8.4 の再確認を行う） |

`pidfd_open` が `EPERM` などで失敗する場合（別ユーザーのプロセスなど）は、シグナルを送らずに報告する。

### 8.6 ptrace_scope と別セッションのブローカー

- `ptrace_scope` は変更しない
- 復旧処理が起動したプロセス（同じユーザー・子孫）の `/proc/PID/exe` は取得できる想定。取得できない場合は識別情報が揃わないため、終了させずに報告する
- 開始前から存在する別セッションのブローカーは、実行ファイルを取得できなくても対象外として扱う（5.3 の報告のみ）

## 9. GitHub 接続の確認

| 項目 | 確認内容 | 変更 |
| --- | --- | --- |
| SSH 設定 | `/home/hatch/.ssh/config` が存在し、所有者が実行ユーザーで、グループ・その他に書き込み権限がない | なし |
| 秘密鍵 | `config` の `IdentityFile`（`ssh -G -F /home/hatch/.ssh/config github.com` で解決）が存在し、モードが 0600 以下 | なし（内容は読まない・表示しない） |
| known_hosts | `ssh -G` の `userknownhostsfile` に `github.com` の項目がある（`ssh-keygen -F`） | なし |
| Git の global 設定 | `git config --global --show-origin --list` の出力元が `/var/lib/hatch/git/config` であること（値は表示しない。`user.*` のみ表示） | なし |
| `core.sshCommand` | リポジトリ設定にあるかを確認し、なければ WARN（Muse ランタイムで除去される場合があるため） | なし（書き戻さない） |
| 接続 | `GIT_SSH_COMMAND='ssh -F /home/hatch/.ssh/config' timeout 60 git -C <リポジトリ> ls-remote origin refs/heads/main`。結果の SHA とローカル `main` を比較 | なし（読み取りのみ。`--skip-network` で省略） |

- SSH 鍵の再生成・表示・アップロード、Deploy Key の権限変更は行わない
- 接続に失敗した場合は WARN とし、ライセンス確認は続行する（ライセンスとは独立のため）。ただしサマリーで目立つように表示する

## 10. 共通設計

### 10.1 冪等性

| 処理 | 再実行時の動作 |
| --- | --- |
| 確認（5.2） | 毎回同じ確認を行う。状態の変更なし |
| ライセンス確認用プロジェクト | 既存を再利用（目印を確認） |
| パッケージ | 導入済みならスキップ |
| 隔離ディレクトリ・D-Bus・キーリング | 同じ boot_id の生存中の復旧セッションがあれば再利用、なければ新規作成 |
| login | `logged_in` 以降なら何もしない |
| activate | `activated` 以降なら status の確認のみ |
| cleanup | 所有プロセスがなく、隔離ディレクトリもなければ何もしない |

### 10.2 多重起動防止

- `flock -n` によるロック: `/home/hatch/workspace/state/cc-muse/.restore.lock`（両スクリプトで共有）
- `restore_environment.sh` から `restore_unity_license.sh` を呼ぶ場合は、ロック用のファイル記述子を引き継ぎ、子側は「親がロックを保持している」ことを環境変数ではなく引数（内部用オプション）で受け取る
- `run_pipeline.sh` のロック（`/home/hatch/workspace/logs/cc-muse/pipeline/.run_pipeline.lock`）も非ブロッキングで取得を試み、取得できなければ終了する（パイプラインの実行中に復旧しない）
- 逆方向（復旧中にパイプラインを実行しない）は、`run_pipeline.sh` への小さな追加変更として別 PR で行う（12 章）

### 10.3 中断時の後片付け

- SIGINT・SIGTERM・ERR で、現在の呼び出しが起動してまだ状態ファイルに引き渡していないプロセスを 8.4 の手順で停止する
- `prepare` の途中で中断した場合: その呼び出しで起動した D-Bus・キーリングを停止し、隔離ディレクトリを削除する（状態は `aborted`）
- `login` の途中で中断した場合: ログインプロセスと、そのとき追跡したブローカーを停止する（状態は `prepared` に戻す）
- `--detach` で起動したログインプロセスは、呼び出しの終了後も意図的に残すため、中断時の停止対象から外す（`login-wait`・`cleanup` で扱う）
- 後片付けで識別できないものが残った場合は報告し、`cleanup` の再実行を案内する

### 10.4 タイムアウト

| 処理 | タイムアウト |
| --- | --- |
| `blender --version`、`unity-cli --version` | 60 秒 |
| `git ls-remote` | 60 秒 |
| ライセンス確認の Unity Editor 起動 | 600 秒 |
| `apt-get update` + `install` | 900 秒（ロック待ち 120 秒を含む） |
| D-Bus・キーリングの起動確認 | 各 10 秒 |
| ユーザーの準備完了の待機（対話） | 30 分 |
| `auth login`（URL 発行から） | 330 秒 |
| `--detach` で URL が出力されるまで | 30 秒 |
| `license activate` / `license status` | 120 秒 / 60 秒 |
| SIGTERM 後の終了待ち | 15 秒 |

### 10.5 ログ

| 項目 | 内容 |
| --- | --- |
| 出力先 | `/home/hatch/workspace/logs/cc-muse/restore/<YYYYmmdd_HHMMSS>_<PID>/`（呼び出しごと） |
| ファイル | `restore.log`（全体）、`summary.txt`、`unity_license_probe.log`（Editor の `-logFile`）、`apt.log`、`unity_cli.log`（許可リストで絞った行のみ） |
| 出力しないもの | キーリングのパスワード、トークン、サインイン URL、`secret-tool lookup` の結果、コマンドライン引数（ブローカー判定時）、SSH 秘密鍵の内容、Git 設定の値（`user.*` 以外） |
| machine-id | 全体は状態ファイル（0600）にのみ記録し、ログには SHA-256 の先頭 12 文字を出力する |
| 権限 | ログディレクトリ 0700、ファイル 0600 |
| シェルの設定 | `set -x` を使わない。秘密を扱う関数ではデバッグ出力を行わない |

### 10.6 状態の記録

| ファイル | 内容 |
| --- | --- |
| `/home/hatch/workspace/state/cc-muse/environment-status.tsv` | 最新の確認結果（時刻、boot_id、machine-id、各項目の結果、ライセンス判定、Unity 起動の時間・メモリ） |
| `/home/hatch/workspace/state/cc-muse/machine-id-history.tsv` | 時刻、machine-id、boot_id、ライセンス判定（有効・無効・未確認）、復旧の有無。追記のみ |
| `/home/hatch/workspace/state/cc-muse/license-restore/current.state` | 復旧セッション: セッション ID、`phase`（`prepared`・`logged_in`・`activated`・`cleaned`・`verified`・`aborted`）、boot_id、隔離ディレクトリ、所有プロセスの識別情報（8.3）、login の試行回数・時刻、直近の終了コード |

- 形式は `キー<TAB>値` の行とし、読み込みは `eval` を使わずに行ごとに解析する
- 書き込みは一時ファイルに書いてから `mv` で置き換える
- ディレクトリ 0700、ファイル 0600。Git 管理しない（リポジトリ外）
- boot_id が現在と異なる `current.state` は「VM 交換・再起動前の記録」とみなし、プロセスに対する操作を一切行わない（記録を `history/` に移す）

### 10.7 --check-only の動作

- 行うこと: 5.2 の全項目の確認、ライセンス確認（Unity Editor の起動。`--skip-unity` で省略可）、ログと状態の記録
- 行わないこと: パッケージの導入（`apt-get` を呼ばない）、D-Bus・キーリングの作成、`unity-cli` の認証・有効化、プロセスの終了、
  Git・SSH の設定変更、既存プロジェクト・成果物の変更
- 唯一の書き込み先: ログ・状態ディレクトリと、ライセンス確認用プロジェクト（初回作成と `Library`）

## 11. 終了コード

`run_pipeline.sh`（0、1〜26、60〜66、198、130/143）と重ならない範囲を使う。

### 11.1 restore_environment.sh

| コード | 意味 |
| --- | --- |
| 0 | すべて OK（ライセンス有効） |
| 2 | 引数が不正 |
| 70 | 前提確認の失敗（ロック取得不可、パイプライン実行中、状態ディレクトリを作れない） |
| 71 | 環境確認の失敗（OS・ツール・バージョン・ディスク・永続領域） |
| 72 | 予約（GitHub 接続は WARN 扱いのため、現時点では使わない） |
| 73 | Blender・Unity Editor・判別できないプロセスが実行中 |
| 74 | ライセンス無効（`--check-only`、`--license-mode none`） |
| 75 | ライセンス判定不能（タイムアウト、198 以外の失敗） |
| 76 | ライセンス復旧の失敗（`restore_unity_license.sh` の終了コードをサマリーに記録） |
| 77 | ライセンス復旧の準備完了（分割モード。ユーザー操作待ち） |
| 130 / 143 | SIGINT / SIGTERM による中断 |

### 11.2 restore_unity_license.sh

| コード | 意味 |
| --- | --- |
| 0 | フェーズ成功 |
| 2 | 引数が不正 |
| 80 | 前提・順序の不正（root でない、ロック、状態ファイルの不整合、フェーズの順序違反、boot_id 不一致） |
| 81 | パッケージ導入の失敗・タイムアウト |
| 82 | D-Bus・キーリングの起動失敗（`dbus-daemon` がない場合を含む） |
| 83 | `secret-tool` による確認の失敗 |
| 84 | ユーザーの準備未完了、サインインのタイムアウト・失敗、試行回数超過 |
| 85 | `license activate` の失敗（有効化上限の可能性を含む） |
| 86 | `license status` が Unity Personal / Assigned でない、または判定できない |
| 87 | コールド状態での Unity Editor 起動確認でライセンス無効（198） |
| 88 | 後片付けの未完了（識別できない・終了しないプロセス、削除できないディレクトリ） |
| 130 / 143 | SIGINT / SIGTERM による中断 |

## 12. run_pipeline.sh との役割分担

| 観点 | restore_environment.sh | run_pipeline.sh |
| --- | --- | --- |
| 実行のタイミング | VM 交換後、またはパイプラインが 198・60 で止まったとき | 通常の作業時 |
| ライセンス確認 | 最小プロジェクトで確認し、無効なら復旧を案内・実行 | 検証用コピーで起動確認し、無効なら 198 で停止（復旧しない） |
| 環境の変更 | ライセンス復旧時のみ（パッケージ、一時的な D-Bus・キーリング） | なし（成果物・ログ・検証用コピーのみ） |
| プロセスの扱い | 自身が起動したものだけを、識別できた場合に SIGTERM | 自身が起動したプロセスグループのみ停止。ブローカー・Licensing Client は許可 |

- `run_pipeline.sh` は本設計では変更しない。実装段階で次の小さな変更を別 PR として提案する
  - 復旧のロック（10.2）を確認し、復旧中は事前確認で停止する
  - プロセス判定関数を共通ライブラリに移す（動作は変えない）
  - `git fetch` で `GIT_SSH_COMMAND` が未設定の場合に `ssh -F /home/hatch/.ssh/config` を使う（`core.sshCommand` が除去された場合への備え。要検討）
- 推奨運用: VM 交換後は `restore_environment.sh --check-only` → 必要なら `restore_environment.sh`（または `restore_unity_license.sh` の各フェーズ）→ `run_pipeline.sh`

## 13. 実装・運用上の補足

### 13.1 ファイル構成案

| ファイル | 内容 |
| --- | --- |
| `scripts/restore_environment.sh` | 5 章 |
| `scripts/restore_unity_license.sh` | 7 章 |
| `scripts/lib/common.sh` | ログ、ロック、状態ファイルの読み書き、タイムアウト付き実行 |
| `scripts/lib/process_check.sh` | 実行中のプロセスの判定（`run_pipeline.sh` から移す） |
| `scripts/lib/owned_process.sh` | 所有プロセスの識別情報の記録・再確認・停止（8 章）。pidfd の補助処理（`python3 -I -c`）を含む |

### 13.2 Muse の承認操作が必要な箇所

| 箇所 | 理由 |
| --- | --- |
| `apt-get update` / `install` | root 権限での OS 変更と外部通信 |
| `git ls-remote` | SSH 接続（承認が必要な場合がある。environment.md） |
| `unity-cli auth login` / `license activate` | Unity のサーバーとの通信、利用規約への同意（`--accept-eula`） |
| `cleanup` でのプロセス終了 | プロセスへのシグナル送信 |
| ライセンス確認の Unity Editor 起動 | `unity-run`（root 権限への切り替え）の実行 |

### 13.3 完全には自動化できない処理

- ブラウザでのサインイン（ユーザー操作）
- ユーザーの準備完了の確認（対話または `--user-ready` による明示）
- 有効化上限に達した場合の、Unity ID アカウントページでの対応
- 識別できない・終了しないプロセスの扱い（報告を受けたユーザーの判断）
- 規約改定などによる追加の同意
- Muse の承認操作（13.2）

## 14. テスト計画

### 14.1 スタブ・コンテナでのテスト（Claude Code 上）

| 区分 | 内容 |
| --- | --- |
| 静的検証 | `bash -n`、`shellcheck` |
| 環境確認 | 擬似の `/etc/os-release`・`/proc/meminfo`・インストール先（ルートディレクトリを差し替えられるテスト用の内部変数）で、OK・WARN・NG の各判定 |
| ライセンス確認 | `unity-run` のスタブ（終了コード 0・198・1、ライセンスエラーのログ、タイムアウト）で有効・無効・判定不能。最小プロジェクトの作成・再利用・目印のない既存ディレクトリの保護 |
| パッケージ | `dpkg-query`・`apt-get` のスタブ（導入済み、不足、失敗、タイムアウト）。導入済みで apt を呼ばないこと |
| D-Bus・キーリング | コンテナに実際の `dbus-daemon`・`gnome-keyring-daemon`・`secret-tool` を導入して実行（テスト環境のみ）。隔離ディレクトリ外のファイルが変わらないこと、既存のキーリングディレクトリ（テスト用に作成）が変わらないこと |
| 秘密情報 | テスト中に `ps -eo args` を繰り返し取得し、パスワード・テスト用トークンが現れないこと。ログ・状態ファイル・`/proc/PID/environ`（自身の子）に現れないこと |
| サインイン | `unity-cli` のスタブ（URL を出力して待機、ブローカーを起動）。フォアグラウンド・`--detach`・`login-wait`・タイムアウト・試行回数超過・URL がログに残らないこと |
| ブローカーの追跡 | スタブのブローカーを (1) 同じセッションのまま、(2) 二重 fork で init へ reparent、(3) 自身で `setsid`、(4) 専用 D-Bus に接続、の各パターンで起動し、所有と判定されて SIGTERM で終了すること |
| 既存プロセスの保護 | 開始前から動いているブローカー（同じコマンドライン・同じ実行ファイル）にシグナルが送られないこと。argv[0] だけを偽装したプロセスが所有と判定されないこと |
| PID 再利用 | 擬似 `/proc` で starttime・boot_id が異なる記録に対してシグナルを送らないこと。pidfd が使えない場合の代替動作 |
| SIGTERM で終了しない | TERM を無視するスタブで、SIGKILL を送らずに 88 で報告すること |
| 中断 | 各フェーズでの SIGINT・SIGTERM。`prepare` 途中の後片付け、`--detach` のログインプロセスが残ること |
| 冪等性・多重起動 | 各フェーズの再実行、ロック中の起動、パイプラインのロック中の起動 |
| 状態ファイル | boot_id 不一致の記録で何もしないこと、壊れた状態ファイルで 80 になること |

### 14.2 Muse での実機テスト

| 段階 | 内容 | 前提 |
| --- | --- | --- |
| M1 | `restore_environment.sh --check-only`（ライセンス有効な状態）。全項目 OK、最小プロジェクトでの起動時間・メモリの計測（U12）、WebGL Build Support の配置（U14）、`unity-cli --version` の出力形式 | いつでも可 |
| M2 | `--check-only --skip-network --skip-unity` が環境を変更しないこと（実行前後の `dpkg -l`・プロセス一覧の比較） | いつでも可 |
| M3 | VM 交換直後の `--check-only` で、ライセンス無効（74）と machine-id の変化を記録できること（U13） | 次回の VM 交換 |
| M4 | 分割モードでの復旧: `prepare` → `login --user-ready --detach` → ブラウザでサインイン → `login-wait` → `activate` → `cleanup` → `verify`。各フェーズの時間を記録。U1・U5・U6・U7・U10・U11 を確認 | 次回の VM 交換 |
| M5 | M4 の後に `restore_environment.sh`（終了コード 0）と `run_pipeline.sh` の正常系 | M4 の後 |
| M6 | ブローカーの自動追跡・終了（U2）: M4 で生成されたブローカーが `cleanup` で終了し、開始前から存在したブローカーが残ること | M4 と同時 |
| M7 | 対話モード（`run`）が Muse の標準入力で使えるか（U3） | 次々回の VM 交換など |
| M8 | サインインのタイムアウト（URL を使わずに 330 秒経過）で 84 になり、再試行されないこと | M4 と別の機会 |

有効化上限（U4）は意図的に再現しない。発生した場合に記録する。

## 15. 未検証事項のまとめ

- **一時キーリングの完全隔離**（U1・U10）
- **認証ブローカーの自動追跡・終了**（U2・U11）
- **Muse での対話的な標準入力**（U3）
- **ライセンス有効化上限に達した場合の対応**（U4）
- `unity-cli` の出力形式と動作（U5・U6・U7）
- 最小プロジェクトでのライセンス確認の妥当性と所要時間（U12・U13）
- WebGL Build Support の配置（U14）、`dbus-daemon` の有無（U9）、`/tmp` の扱い（U15）
- Git の global 設定が VM 交換後も維持されるか（environment.md の既存の未検証事項）
