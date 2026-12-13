# Muse 環境復元スクリプト 詳細設計（STEP 9-2）

本書は、Muse の VM 交換後に実行環境を確認・復元するスクリプト
`scripts/restore_environment.sh` と `scripts/restore_unity_license.sh` の詳細設計である。
**実装状況**: `restore_environment.sh` の「環境確認・Unity ライセンス判定」部分を STEP 9-3b-1 で実装した（5.7）。
`restore_unity_license.sh` の `prepare`・`status`・`cleanup`（パッケージ確認・apt の待機、隔離ディレクトリ、セッション監視プロセス、専用 D-Bus・一時キーリング、6.7 の検証、後片付け）を
STEP 9-3b-2 で実装し、2026-12-10 に Muse 実機で検証した（7.10）。`login`・`login-wait`・`activate`・`verify`・`run` を STEP 9-3b-3 で実装し、2026-12-11 に Muse 実機で検証した（7.11・7.12）。
`restore_environment.sh` を統一の入口とし、ライセンス無効時に `restore_unity_license.sh` を呼んで復旧・再開する統合（5.5 の `split`・`interactive`、終了コード 72・76〜79）を STEP 9-3b-4 で実装し、2026-12-11 に Muse 実機で分割実行（77 → 78 → 0、`verified` に到達）を検証した（5.8・5.9）。`run` を使う対話型の統合実行などは未検証である（5.9）。
隔離・継続追跡の事前検証（M0）は 2026-12-10 に Muse で成功した（13.4、[m0-isolation-check.md](m0-isolation-check.md) の 9 章）。M0 で解消した未検証事項と、引き続き未検証の事項は 3 章・15 章に示す。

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
| 隔離・継続追跡（M0） | 2026-12-10、コミット `f9fc09d` の M0 検証プログラムで全 19 項目 PASS（約 1 秒、終了コード 0）。`ptrace_scope=1` の下で、subreaper による子孫の引き取り（4 パターン）、子孫の `/proc/PID/exe` の取得、pidfd による SIGTERM・終了・回収、D-Bus ソケット・キーリングファイル（`data/keyrings/`）・制御ソケットの隔離ディレクトリ内への作成、`secret-tool` の store・lookup・clear、既存キーリングディレクトリの不変を確認。SIGKILL なし、残留なし、秘密情報のログ非混入。**実行時、既存の D-Bus・キーリングデーモン・認証ブローカーは存在しなかった** | [m0-isolation-check.md](m0-isolation-check.md) 9.1 |
| 認証ブローカーの exe（PR #13 の Muse 検証） | `license activate` の子として起動したブローカー（uid 0、comm `unity`）は監視プロセスの子孫として検出されたが、`/proc/PID/exe`・cwd・root・environ が EACCES。stat・status・comm・cmdline は読め、`pidfd_open` は成功。ptrace_scope=1、CAP_SYS_PTRACE なし、NoNewPrivs=1、Seccomp=2。修正前の実装では追跡不能として扱い、cleanup が 88 になった（8.9） | README「Muse 実機検証（PR #13）」 |
| ライセンス復旧の実機検証（STEP 9-3b-3） | 2026-12-11、コミット `1975c96` で `prepare`〜`verify` の全フェーズが 0、`verified` に到達（計測できた処理時間の合計 111 秒。ブラウザでのサインインを除く）。認証ブローカーは保持した pidfd で停止し、残留なし。`verify` のピークメモリ 576 MiB、最小 MemAvailable 469 MiB | 7.12 |
| プラットフォーム側の apt 処理 | VM 交換の後、キーリング関連 3 パッケージ（`gnome-keyring`・`libsecret-1-0`・`libsecret-tools`）が消失していた。プラットフォーム側の `apt-get update` が 10:48:41 から約 22 分間実行され（apt のロックと競合し得る）、その後の状態復元処理で 3 パッケージが再インストールされた（2026-12-10） | [m0-isolation-check.md](m0-isolation-check.md) 9.2 |

## 3. 設計上の仮定・未検証事項

実装・実機テストで確認するまでは仮定として扱う。**太字**は本 STEP で特に未検証と指定された事項。

| ID | 事項 | 本書での扱い |
| --- | --- | --- |
| U1 | **一時キーリングの完全隔離**。特に、`XDG_DATA_HOME`・`XDG_RUNTIME_DIR`・`--control-directory`・専用 D-Bus アドレスの指定で、キーリングの保存先・制御ソケット・D-Bus ソケットが隔離ディレクトリ内に収まり、既存のキーリング・D-Bus・認証情報に一切触れないこと（`XDG_DATA_HOME` 等でキーリングの保存先が変わること自体が未検証） | 6 章の隔離方式を第一案とし、毎回の実行で隔離の成立を検証する（6.7）。**検証できなければ停止し、既存のキーリングに影響し得る方式へ自動でフォールバックしない**。**M0（2026-12-10）で、保存先・制御ソケット・D-Bus ソケットが隔離ディレクトリ内に収まり、既存のキーリングディレクトリが変化しないことを確認した**。ただし、既存の D-Bus・キーリングデーモンが動いている状態での非干渉は未検証（M0 の実行時には存在しなかった）。本番でも毎回 6.7 の検証を行う |
| U2 | **認証ブローカーの自動追跡・終了**。監視プロセスを子プロセスの引き取り役（subreaper）にすることで、ブローカーが二重 fork・`setsid` しても監視プロセスの子孫として起動時から追跡できること | 8 章の方式で、起動時から継続して追跡できたプロセスだけを終了対象とする。追跡できなかったブローカーは終了せず、手動対応を案内する。M0 で仕組み（U11・U17）は確認したが、**実際の Unity CLI のブローカーに対しては未検証**（M6）。**2026-12-11 の Muse 最終検証（7.12）で、実際のブローカーを追跡し（exe は読めないが、所有関係・同一性・pidfd を確認）、`cleanup` で停止できた** |
| U3 | **Muse での対話的な標準入力** | 対話モードと分割モード（7.4）の両方を用意し、分割モードを既定の推奨とする |
| U4 | **ライセンス有効化上限に達した場合の対応** | 自動対応しない。失敗として報告し、ユーザーの手動対応を案内する（7.6） |
| U5 | `unity-cli auth login` が標準入力を必要とせず、URL を出力した後、サインイン完了まで待機して終了コードで結果を返す | 監視プロセスが出力を受け取り、終了コードを結果ファイルに記録する（7.4）。実機で確認する。**2026-12-11、実際の Unity CLI で URL の出力とサインイン完了の判定に成功した（7.12）** |
| U6 | `unity-cli license status` の出力に `Unity Personal`・`Assigned` が含まれる形式 | 文字列の照合で判定。形式が異なれば「判定不能」として停止する。**2026-12-11、`license status` 0（Unity Personal・Assigned）で判定に成功した（7.12）** |
| U7 | Unity CLI がトークンを Secret Service（D-Bus 経由のキーリング）に保存し、それ以外の秘密情報を `HOME` 配下に書き込まない | 実機で、実行前後の `~/.config`・`~/.local/share`・`~/.cache` の変更ファイル一覧（内容は読まない）を記録して確認する |
| U8 | Unity Editor のライセンス権利ファイルの場所は `HOME` で決まり、`XDG_*` の変更を Unity CLI・Editor に渡さなければ影響を受けない | Unity CLI・Editor には `HOME`・`XDG_*` を変更した環境を渡さない（6.3） |
| U9 | `dbus-daemon` は Muse の基本イメージに含まれる | 欠落時は報告のみ（パッケージ名を推測して追加しない）。M0（2026-12-10）の実行時には `/usr/bin/dbus-daemon`・`dbus-send` が存在した（VM 交換の後も常に存在するかは未確認） |
| U10 | `gnome-keyring-daemon --control-directory` と `dbus-daemon --address=unix:path=...` が Ubuntu 24.04 の版で期待どおり動く | 6.7 の検証に含める。動かなければ停止する。**M0（2026-12-10）で期待どおり動くことを確認した**（I1・I2・I5） |
| U11 | Muse のカーネル・Python で `pidfd_open`・`pidfd_send_signal`・`prctl(PR_SET_CHILD_SUBREAPER)` が利用できる | 監視プロセスの起動時に判定する。subreaper が使えない場合は所有権の追跡が成立しないため、ログインを開始せずに停止する（8.6）。**M0（2026-12-10）で利用できることを確認した**（C1・C2）。本番でも起動時に毎回判定する |
| U12 | 空の依存関係の最小 Unity プロジェクトでの起動確認は、フルプロジェクトより短時間・低メモリで済む | 実機で計測する |
| U13 | 最小プロジェクトでもライセンス無効時は終了コード `198` またはログのライセンスエラーになる | 次回の VM 交換時に確認する |
| U14 | WebGL Build Support の有無は `Editor/Data/PlaybackEngines/WebGLSupport/` の存在で判定できる | 実機で配置を確認する |
| U15 | `/tmp` が VM 交換で消える（隔離ディレクトリの置き場所として妥当） | キーリングはパスワードで暗号化されるため、仮定が外れても平文の秘密は残らない |
| U16 | 監視プロセス（`python3 -I` の補助処理）が、別の呼び出し（`login --detach` の終了後）でも動き続け、結果ファイルを書けること | 7.4 の結果ファイル方式で設計。監視プロセスの消失は「終了コード不明」として安全側で停止する。**未検証**（M0 は 1 回の呼び出しの中で完結するため対象外）。**2026-12-11、Unity CLI を含む分割実行（別の実行セッション間）で確認した（7.12）** |
| U17 | 監視プロセスは子孫プロセスの祖先であるため、`ptrace_scope=1` の下でも子孫の `/proc/PID/exe` を取得できる | 取得できない子孫は、監視プロセスの消失後の停止の根拠にしない（8.7・8.9）。**M0（2026-12-10）で、`ptrace_scope=1` の下、4 パターンすべての子孫の `exe` を取得できることを確認した**（C3）。**ただし PR #13 の Muse 検証で、実際の Unity CLI のブローカーの `exe` は EACCES だった**（dumpable でないためと推測。8.9）。exe を読めない子孫は、所有関係・同一性・pidfd を確認できれば監視プロセスだけが停止する（8.9） |
| U18 | Unity CLI（認証ブローカーを含む）が、`DBUS_SESSION_BUS_ADDRESS` だけを専用 D-Bus に変えた環境（6.3）で、隔離したキーリングの Secret Service に接続し、トークンを保存・参照できる | M0 では `secret-tool` での動作だけを確認した。Unity CLI からのアクセスは**未検証**（M4）。**PR #13 の Muse 検証と 2026-12-11 の最終検証で、認証情報が専用キーリングに保存され、既存のキーリングは変化しなかった（7.12）** |
| U19 | プラットフォーム側の apt 処理（VM 交換後の `apt-get update`・状態復元）の開始時刻・所要時間・ロックの保持の仕方、状態復元で導入されるパッケージは毎回同じとは限らない（2026-12-10 は約 22 分、3 パッケージが再インストールされた） | 7.2.1 のとおり、ロックの解放を最大 30 分待ち、解放後にパッケージを再確認し、不足時だけ apt を実行する。プラットフォーム側の処理には介入しない。本番での動作は**未検証**（M9）。**不足パッケージの自動導入は、複数回の実機検証で成功した（`apt-get update` に約 9 分半かかった例を含む）。スクリプトの内部で実際に競合した場合の再試行の経路は未検証** |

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

| スクリプト・プロセス | 役割 | 環境の変更 |
| --- | --- | --- |
| `scripts/restore_environment.sh` | VM 交換後の入口。環境を確認し、ライセンス無効時のみ `restore_unity_license.sh` を呼ぶ | `--check-only` ではなし（ログ・状態記録と、ライセンス確認用プロジェクトの `Library` 作成のみ）。通常モードでもライセンス以外は確認のみ |
| `scripts/restore_unity_license.sh` | 4.1 の手順をフェーズに分けて実行する | OS パッケージの導入、隔離ディレクトリ・D-Bus・キーリングの作成と削除、Unity CLI による認証・有効化 |
| セッション監視プロセス（`restore_unity_license.sh` が起動する `python3 -I` の補助処理） | 復旧セッションで起動するプロセス（D-Bus、キーリング、Unity CLI、認証ブローカー）の親・引き取り役（subreaper）となり、起動時から追跡・記録し、結果ファイルを書き、後片付けを行う（8 章） | なし（自身が起動したプロセスの管理のみ） |
| `scripts/run_pipeline.sh`（既存） | Blender → Unity → WebGL → ZIP | 変更しない（12 章） |

共通処理（ログ、ロック、プロセス判定、所有プロセスの記録と停止）は `scripts/lib/` 配下のライブラリに置く案とする（13.1）。

### 4.3 処理の流れ

```
restore_environment.sh [--check-only] [--license-mode ...] [--user-ready] [--retry-activate]
  ├─ 0. 準備: 引数確認、ロック（fd 8・9）、ログ・状態ディレクトリ
  ├─ 1. 環境確認（5.2 の各項目。ライセンス以外）
  ├─ 2. 復旧セッションの確認（current.state。読み取りのみ。5.8）
  │      └─ 同じ boot_id で進行中 → 続きから再開（3・4 は行わず、restore_unity_license.sh の各フェーズを呼ぶ）
  │         boot_id 不一致（VM 交換前）→ 再開せず、そのプロセスにも何もしない
  ├─ 3. 実行中の Blender・Unity 関連プロセスの確認（あれば停止して終了。終了させない）
  ├─ 4. ライセンス確認: 最小プロジェクトで Unity Editor を起動（unity-run 経由）
  │      ├─ 有効 → 5 へ（復旧しない）
  │      ├─ 無効（198 / ログ）→ --check-only・none なら報告して終了（74）
  │      │                    → それ以外は restore_unity_license.sh を呼んで復旧（5.5）
  │      └─ 判定不能（タイムアウト・その他の終了コード）→ 報告して終了（復旧は行わない）
  └─ 5. 状態記録とサマリー

restore_unity_license.sh <フェーズ>
  prepare    : パッケージ確認・導入 → 隔離ディレクトリ → セッション監視プロセスの起動
               → 監視プロセスが D-Bus・キーリングを起動 → 隔離の検証（6.7。失敗なら停止・後片付け）
  login      : 隔離の再確認 → ユーザーの準備完了を確認 → 監視プロセスが Unity CLI を起動して URL を発行
               （--detach: URL を表示して戻る／既定: そのまま login-wait と同じ待機を行う）
  login-wait : 監視プロセスが書いた結果ファイルを読み、サインインの成否を判定（7.4）
  activate   : 隔離の再確認 → license activate → license status の確認
  cleanup    : 監視プロセスに停止を依頼し、追跡したプロセスの停止を確認 → 隔離ディレクトリの削除
  verify     : コールド状態で最小プロジェクトの Unity Editor 起動を確認
  run        : prepare → login → activate → cleanup → verify を対話的に連続実行
  status     : 復旧セッションの状態を表示（変更なし）
```

## 5. restore_environment.sh

### 5.1 使い方

```
scripts/restore_environment.sh [--check-only] [--skip-network] [--skip-unity]
                               [--license-mode auto|interactive|split|none] [--user-ready] [--retry-activate] [-h|--help]
```

| オプション | 内容 |
| --- | --- |
| `--check-only` | 確認のみ行う。OS パッケージの導入、D-Bus・キーリングの作成、ライセンス復旧は行わない |
| `--skip-network` | `git ls-remote` による GitHub 接続確認を省略する（SSH の承認操作ができない場合） |
| `--skip-unity` | ライセンス確認用の Unity Editor 起動を省略する（ライセンスは「未確認」と記録） |
| `--license-mode` | ライセンス無効時の動作。`auto`（既定）: 標準入力と標準出力が端末なら `interactive`、そうでなければ `split`。`interactive`: `restore_unity_license.sh run` を呼ぶ。`split`: ユーザーの操作が必要な時点まで進めて終了し（77・78）、再実行で続きから再開する。`none`: 復旧せず報告のみ（74） |
| `--user-ready` | ブラウザで Unity ID にサインインできる状態であることを示す。`split` ではこの指定があるときだけサインイン URL を発行する（`login --user-ready --detach`）。`interactive` で再開する場合は準備完了の確認（`yes` の入力）を省略する |
| `--retry-activate` | 前回の `license activate` が失敗した（`activate_state=failed`）復旧セッションで、activate を再実行することを明示する。指定しなければ activate を自動では再試行しない（5.8） |

`--check-only`・`--skip-unity` では `--license-mode` は無視される（常に `none` と同じ。進行中の復旧セッションも再開しない）。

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
| apt の状態 | 7.2.1 の 2 と同じ読み取りのみの確認（ロックの保持、apt・dpkg のプロセス） | 確認のみ（保持中は WARN。プラットフォーム側の処理中である旨と経過時間を表示） |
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
| `--check-only` / `none` | 無効であること、machine-id の変化の有無、復旧コマンド（`scripts/restore_environment.sh`）を表示 | 74 |
| `split`（端末でない場合の既定） | `restore_unity_license.sh prepare` を実行して終了し、`--user-ready` を付けた再実行を案内する。`--user-ready` 付きの場合は続けて `login --user-ready --detach` で URL を表示して終了する。サインイン後の再実行で `login-wait` → `activate` → `cleanup` → `verify` まで続ける | 準備完了 77、URL 表示 78、完了 0、失敗 76（隔離 72、後片付け 79） |
| `interactive`（端末の場合の既定） | `restore_unity_license.sh run` を実行する（準備完了の確認・サインインの完了待ち・失敗時の後片付けは `run` が行う）。`run` の `verify` が 5.4 と同じコールド状態の確認のため、5.4 を重ねて実行しない | 成功 0、失敗 76（隔離 72、後片付け 79） |

進行中の復旧セッション（同じ boot_id）がある場合は、モードにかかわらず（`none` を除く）そのフェーズから再開する（5.8）。
`restore_unity_license.sh` の終了コード・呼んだサブコマンド・復旧セッションの状態はサマリーと状態ファイルに記録する。

### 5.6 出力

- 標準出力: 各項目の結果と、最後にサマリー（`run_pipeline.sh` と同じ形式の表）
- ログ: 10.5
- 状態: 10.6

### 5.7 実装状況（STEP 9-3b-1）

`scripts/restore_environment.sh`（共通処理は `scripts/lib/common.sh`・`process_check.sh`・`license_probe.sh`）として、5.1〜5.4、5.5 の `--check-only` / `none` 相当、
9 章、10.2（ロック）・10.4（タイムアウトのうち確認に関わるもの）・10.5・10.6（`environment-status.tsv`・`machine-id-history.tsv`）・10.7、11.1 の 0・2・70・71・73・74・75・130・143 を実装した。
使い方・出力は [README](../README.md) の「環境確認・ライセンス判定」を参照。

**未実装（後の STEP）**

- `restore_unity_license.sh` の呼び出しと、`--license-mode`（`auto`・`interactive`・`split`）、終了コード 76・77 → STEP 9-3b-4 で実装した（5.8）
- `--recreate-probe`（ライセンス確認用プロジェクトの作り直し）。既存のディレクトリに問題がある場合は、変更せずに 71 で停止し、手動での確認を求める
- `run_pipeline.sh` 側の変更（10.2 の逆方向の排他、プロセス判定の共通化。12 章）。`process_check.sh` は `run_pipeline.sh` と同じ規則の複製であり、`run_pipeline.sh` は変更していない

**設計からの具体化・変更点**

| 項目 | 実装 |
| --- | --- |
| `git ls-remote` の SSH | `ssh -F /home/hatch/.ssh/config` に `-o BatchMode=yes -o StrictHostKeyChecking=yes -o UpdateHostKeys=no` を加えた（known_hosts への追加・更新と対話を起こさないため。設定ファイルは変更しない）。出力は URL を含み得るため保存せず、既知のメッセージ（`Permission denied` など）で分類して記録する |
| ライセンス確認用プロジェクトの不備 | 目印なし・シンボリックリンク・Editor のバージョン違いは 71（環境確認の失敗）とする |
| 想定外のエラー | 70 とする（`set -e` で止まった場合を含む。作成途中のものと起動したプロセスグループは片付ける） |
| `--skip-unity` | 他に NG がなければ 0。ライセンスは状態ファイル・履歴に `unchecked` と記録する |
| 実行中のプロセスの再確認 | ライセンス確認用プロジェクトの用意の後、Editor 起動の直前に 5.3 を再実行する（検出したら 73） |
| Unity CLI | 見つからない場合も WARN（確認・判定には不要で、復旧にだけ必要なため） |
| `unity-run` の内容 | シバン・空行・コメントを除いた内容が既知の 1 行と完全に一致すること。不一致の場合は 71 とし、内容はログ・状態ファイル・画面に出力しない（秘密情報を含む可能性があるため。手動での確認を案内する） |
| 起動したプロセスの停止 | 5.4 の「プロセスグループに TERM → KILL」を具体化した。起動直後に PID・starttime・PGID・セッション ID を記録し、`scripts/lib/owned_group.py` が各プロセスの識別情報（PGID・セッション ID が起動した PID と一致、starttime が起動時以降）を確認してから pidfd で 1 件ずつ送る。**pidfd は必須**（M0 で Muse での利用を確認済み）で、`os.kill` へのフォールバックは行わない。pidfd を開いた後と、SIGTERM・SIGKILL の各送信の直前に、セッション ID・PGID・starttime が一致することを再確認する。SIGTERM の後に終了を確認し、残った場合だけ SIGKILL。シグナルを送らない場合: 真正性を確認できない（PID の再利用、PGID の不一致、グループ内の想定外のプロセス）、pidfd API がない、`pidfd_open` の失敗（権限エラーなど）、識別情報を読み取れない、PGID・セッション ID の変化。「既に終了した」（存在しない・ゾンビ・pidfd が終了を示す・starttime が異なる）とは区別し、後者以外は停止の失敗として `process_stop_failures` に記録する。停止・確認に失敗した場合、ライセンス確認では判定不能（75）、Blender・Unity CLI・GitHub 接続確認では 71 とする |
| タイムアウト中の判定 | タイムアウトした場合は、ログにライセンスエラーがあっても判定不能（75）とし、その旨をサマリーに記録する |
| 中断時の状態 | ライセンス確認の途中で中断した場合は `license` を `interrupted` と記録する |
| ロックの対象 | `run_pipeline.sh` のロックファイル（`logs/cc-muse/pipeline/.run_pipeline.lock`）がなければ作成する（ログ領域内） |

**検証状況**: 開発環境（Claude Code on the web）のスタブテスト `scripts/tests/test_restore_environment.sh` に加え、2026-12-10 に Muse の実機で検証した
（対象コミット `b807be5`、README の「Muse での検証結果（STEP 9-3b-1）」を参照）。検証時点は VM 交換直後でライセンスが無効な状態であり、
段階 A（`--check-only --skip-network --skip-unity`、終了コード 0、OK 20 件・WARN 3 件・SKIP 2 件）、段階 B（`--check-only --skip-unity`、終了コード 0、
GitHub への SSH 接続・`git ls-remote` 成功、ローカルとリモートの main の差分を WARN として検知）、段階 C（`--check-only`、終了コード 74、
Unity Editor の実際の終了コード 198 を検出してライセンス無効を判定。起動 3 秒、ピークメモリ 308 MiB、`process_stop_failures` 0 件、残留プロセスなし）を確認した。
既存の検証用プロジェクト・WebGL 成果物への影響はなく、Git 作業ツリー・Git・SSH 設定も変更されなかった。
未検証: ライセンス有効時の実機判定（0）、判定不能時（75）の実機動作、実際の Unity プロセスへの SIGTERM・SIGKILL による停止、root 以外のユーザーでの動作。

### 5.8 実装状況（STEP 9-3b-4: restore_unity_license.sh との統合）

`restore_environment.sh` を環境復旧の統一の入口とし、ライセンスが無効な場合に `restore_unity_license.sh` の既存のサブコマンドを呼んで復旧する。
復旧の処理（パッケージ、隔離、監視プロセス、Unity CLI、後片付け、verify）は `restore_unity_license.sh` の実装をそのまま使い、
`restore_environment.sh` には重複して実装していない（追加したのは、呼び出し・再開の判断・終了コードの対応付け・記録・案内だけ）。

**処理の流れ**

```
restore_environment.sh
  1. 前提確認（ロック fd 8・9 の取得）→ 2. 環境確認 → 3. Git・SSH
  4. 復旧セッションの確認（license-restore/current.state を読むだけ）
     ├─ なし・終了済み（aborted・verified、verify で無効だった cleaned）・boot_id 不一致 → 5 へ
     └─ 同じ boot_id で進行中 → 「再開」へ（5・6 は行わない）
  5. 実行中のプロセスの確認 → 6. ライセンス確認（5.4）
     ├─ 有効 → 0（復旧しない。restore_unity_license.sh を呼ばない）
     ├─ 判定不能 → 75（復旧しない）
     └─ 無効 → none・--check-only: 74 / interactive: run / split: prepare → 「再開」へ
  再開（フェーズごとに restore_unity_license.sh を呼び、状態が進む限り続ける）
     prepared       → split: --user-ready なし 77 / あり login --user-ready --detach → 78
                      interactive: 準備完了の確認（yes。--user-ready で省略）→ login --user-ready（完了まで待つ）
     login_started  → login-wait
     logged_in      → activate（activate_state=failed なら --retry-activate がない限り 76 で停止）
     activated・cleanup_pending・preparing → cleanup
     cleaned        → verify → verified → 0
     aborted（後片付けで中止された）→ 5 へ（確認し直して、必要なら新しいセッションを準備する）
```

**設計判断**

| 項目 | 実装 |
| --- | --- |
| ロックの引き継ぎ（10.2） | `restore_environment.sh` が取得したロック（fd 8 = `.restore.lock`、fd 9 = `run_pipeline.sh` のロック）を子に引き継ぐ。子には内部用の引数 `--lock-held-by-parent`（サブコマンドの前。環境変数ではない）を渡す。子はロックファイルを開き直さず、fd 8・9 が同じファイル（デバイス・inode の一致）を指すことを確認したうえで、同じオープンファイル記述への `flock -n` で保持を確かめる。fd が不正・ロックを保持できない場合は 80（開き直さない）。子は `flock -u` をしない（親と同じ記述のため、子が終了してもロックは親が保持し続ける）。監視プロセス・apt・Unity Editor の起動では従来どおり fd 8・9 を閉じる |
| デッドロックの防止 | ロックはすべて非ブロッキング（`flock -n`）で、待機しない。親の実行中に別の `restore_environment.sh`・`restore_unity_license.sh` を起動した場合は直ちに 70・80 で終了する。子が誤って開き直した場合も、別の記述になるため取得に失敗して 80 で終了する（待ち合わせにならない） |
| 段階的な実行（Muse 向け） | `split` では、ユーザーの操作が必要な時点（準備完了の確認、ブラウザでのサインイン）で終了し、再実行で続きから再開する。再実行は別のシェル・別の実行セッションからでよい（状態は `current.state` が持ち、監視プロセスが Unity CLI を保持する）。親のセッションが終了しても、`login --detach` の後のサインインは監視プロセスの下で続く |
| 再開の判断 | `current.state` を `restore_environment.sh` は読むだけで書かない（書き手は `restore_unity_license.sh` だけ）。所有者・権限 0600・セッション ID・phase・boot_id を確認し、不正なら再開も復旧もせずに案内する（76。自動では削除しない） |
| 再開時のプロセス確認 | 進行中のセッションでは、5.3 のプロセス確認と 5.4 のライセンス確認を行わない（復旧セッション自身の監視プロセス・exe を読めない認証ブローカーが「判別できないプロセス」として 73 になるため）。Unity Editor を起動する `verify` と、セッションを作る `prepare` では、`restore_unity_license.sh` が従来どおり確認する |
| 自動再試行をしない | `license activate` が失敗した（`activate_state=failed`）セッションでは、再実行しても activate を呼ばず 76 で停止し、`--retry-activate` の明示を求める。成否不明（`unknown`）の場合は、子の既存の動作どおり license status で確認し、activate は再実行しない。サインインの再試行は `--user-ready`（ユーザーの明示）がある場合だけ行い、試行回数の上限（3 回）は子が管理する。verify で無効だった場合は、新しいセッションの準備（77）まで進めるが、サインイン・有効化はユーザーの操作なしには行わない |
| VM 交換（boot_id の変化） | boot_id が異なる `current.state` は再開しない。親は記録を読むだけで、記録された PID・監視プロセス・隔離ディレクトリには何もしない（シグナル・削除を行わない）。ライセンスを確認し直し、無効なら子の `prepare` が記録を `history/` に移して新しいセッションを作る（10.6 の既存の動作） |
| 監視プロセスの消失 | 子の既存の判定に従う。`login-wait`・`activate` の途中で消失した場合は子が `cleanup_pending` にする（親は 79）。次の再実行で親が `cleanup` を呼び、記録に基づいて識別できるものだけを停止する（古い PID を推測で止めない。SIGKILL・`os.kill` へのフォールバックはしない）。待機中（`prepared`）に消失した場合は子が 80 で停止し、親は 76 で `restore_unity_license.sh cleanup` を案内する |
| 後片付けの失敗 | 子の `cleanup` が 88（識別できない・SIGTERM で終了しないプロセス、削除できないディレクトリ）なら 79 で停止する。再実行で `cleanup` を再試行する。SIGKILL は送らない |
| 中断 | Ctrl-C（プロセスグループへの SIGINT）では子が先に既存の中断処理を行い、親は子の終了後に 130/143 で終了して `license_recovery=interrupted` と復旧セッションの状態を記録する。再実行で続きから再開する |
| 出力 | 子の出力は端末に直接表示する（サインイン URL を含むため、親は取り込まず、親のログ・状態ファイルにも書かない）。子のログは子のログディレクトリに残る |
| 記録 | `environment-status.tsv` に `license_mode`・`license_recovery`・`license_recovery_detail`・`license_recovery_session`・`license_recovery_phase`・`license_recovery_last_command`・`license_recovery_exit_code` を記録し、`machine-id-history.tsv` の recovery 列に `license_recovery` の値を記録する（10.6） |

**子の終了コードと親の終了コードの対応**

| 子（`restore_unity_license.sh`） | 親（`restore_environment.sh`） | `license_recovery` |
| --- | --- | --- |
| 0（`prepare` の後、`--user-ready` なし） | 77 | `awaiting_user_ready` |
| 0（`login --user-ready --detach` の後） | 78 | `awaiting_signin` |
| 0（`verify` で verified） | 0 | `completed` |
| 82・83（起動・隔離の失敗） | 72 | `isolation_failed` |
| 88、または失敗後の状態が `cleanup_pending` | 79 | `cleanup_pending` |
| 90（verify で判定不能） | 75 | `undeterminable` |
| 80・81・84・85・86・87・89 | 76（次の手順を表示） | `failed` |
| 130・143 | 130・143 | `interrupted` |
| 2 | 70 | `failed` |

**既存の動作の変更と理由**

| 変更 | 理由 |
| --- | --- |
| オプションなしでライセンスが無効な場合、74 で停止せずに復旧を始める（端末でなければ `prepare` して 77） | 統一の入口とするため（設計書 5.1・5.5 の既定の `auto`）。従来の動作は `--license-mode none` で得られる。`--check-only` の動作は変えていない |
| `--license-mode` が不明な引数（2）ではなくなった | 5.1 の設計どおりの追加 |
| `environment-status.tsv` の `license_recovery` が `not_implemented` ではなく、上の値になる。`machine-id-history.tsv` の recovery 列が `none` ではなく同じ値になる | 復旧の結果を記録するため。列の数と順序は変えていない |
| 処理の番号（ログの見出し）が 4. 復旧セッションの確認、5. プロセス、6. ライセンス確認、7. 復旧になった | 再開の判断をプロセス確認の前に行うため |
| `restore_unity_license.sh` に内部用の引数 `--lock-held-by-parent` を追加した | 10.2 のロックの引き継ぎ。付けない場合の動作（各サブコマンドの単独実行）は従来と同じ |

`run_pipeline.sh`、Blender・Unity の C# スクリプト、`license_supervisor.py`・`owned_group.py`・M0 検証プログラムは変更していない。
停止の安全性（pidfd・識別情報の再確認・SIGKILL を送らないこと・隔離に失敗した場合の停止）は子の既存の実装のままで、緩和していない。

**テスト**: `scripts/tests/test_restore_integration.sh`（作業コンテナ専用。実際の `dbus-daemon`・`gnome-keyring-daemon` を使い、apt・Unity CLI・Unity Editor はスタブ）で、
有効時のスキップ、無効時の復旧開始（77）、`--user-ready` での URL 表示（78）、別のセッションからの再開と全フェーズの完了（0）、対話モード（`run`・再開・拒否）、
`none`・`--check-only`・`--skip-unity` で再開しないこと、判定不能で復旧しないこと、各フェーズの異常（apt 81 → 76、起動失敗 82 → 72、サインイン失敗、activate 失敗と自動再試行しないこと、
verify の無効・判定不能）、VM 交換（boot_id の変化。以前の監視プロセスにシグナルを送らないこと）、ロックの競合と引き継ぎ（子の実行中に他の実行が待たずに失敗すること）、
`--lock-held-by-parent` の検証、監視プロセスの消失（待機中・サインイン中）、後片付けの失敗（79）と再試行、中断（130）と再開、`restore_unity_license.sh` の単独実行の回帰を確認した（23 ケース）。

**Muse 実機検証**: 2026-12-11 に分割実行の正常系を検証した（5.9）。

### 5.9 Muse 実機検証（STEP 9-3b-4、2026-12-11）

対象コミット `26daf270215a26a1f51ff8c957248f67bc4d040e`。**STEP 9-3b-4 の主要な実機検証は完了した。**
machine-id・boot_id の実値、サインイン URL、トークン、キーリングの内容は記載しない。

**総合結果**: 統合スクリプト `restore_environment.sh` の分割実行が Muse 実機で正常に終了した。期待した終了コード 77 → 78 → 0 をすべて確認し、
復旧セッションは `prepared` → `login_started` → `logged_in` → `activated` → `cleaned` → `verified` と遷移した。
最終的な `environment-status.tsv` は `license_recovery=completed`、`license_recovery_phase=verified`。

**第 1 段階**: `restore_environment.sh --license-mode split`（親の終了コード 77、174 秒）

- 以前の復旧セッションの記録を、そのプロセスに操作せず履歴に移した
- 親のライセンス確認で無効と判定（判定結果 74）し、復旧へ進んだ
- 不足していたキーリング関連パッケージを自動で導入した
- 親が restore・pipeline のロックを取得し、子（`restore_unity_license.sh`）へ引き継いだ。デッドロックは起きなかった
- `prepare` は終了コード 0。隔離の検証 I1〜I9 はすべて PASS。状態は `prepared` で、監視プロセスは動き続けた
- `environment-status.tsv` に `license_recovery=awaiting_user_ready` が記録された

この検証の後に VM 交換が発生したため、別の boot で第 1 段階を再実施してから第 2 段階へ進んだ
（このときの以前のセッションの扱いは、下記の「復旧処理の途中での VM 交換」の検証とはみなさない）。

**第 2 段階**: `restore_environment.sh --license-mode split --user-ready`（親の終了コード 78）

- 既存の `prepared` セッションから再開し、親のライセンス確認・プロセス確認を省略した
- 親から子へロックを引き継いだ
- Unity CLI がサインイン URL を発行した（URL は端末にだけ表示。ここには記載しない）。状態は `login_started`、`environment-status.tsv` は `awaiting_signin`
- ユーザーがブラウザでサインインし、`login-wait` は終了コード 0、状態は `logged_in`（サインインの試行 2/3 で成功）

**第 3 段階**: `restore_environment.sh --license-mode split`（親の終了コード 0、23 秒）

既存の `logged_in` セッションから再開し、`activate` → `cleanup` → `verify` を続けて実行した。

| フェーズ | 結果 |
| --- | --- |
| `activate` | 終了コード 0。license status は Unity Personal / Assigned。状態 `activated` |
| 認証ブローカー | 実際のブローカーを `role=broker`、`owner=descendant`、`exe=unreadable`、`pidfd=held`、`stop=supervisor_only` として追跡し、保持していた pidfd で SIGTERM を送って正常に停止した |
| `cleanup` | 終了コード 0。stop-result は complete。SIGKILL は使っていない。隔離ディレクトリを削除し、状態 `cleaned`（`cleanup_pending` にはならなかった） |
| `verify` | 終了コード 0。Unity Editor の終了コード 0、ライセンス判定 valid、10 秒、ピークメモリ 552 MiB、最小 MemAvailable 435 MiB。状態 `verified` |
| 統合スクリプト | 終了コード 0。`license_recovery=completed`、`license_recovery_phase=verified` |

**最終確認**

| 項目 | 結果 |
| --- | --- |
| 監視プロセス・D-Bus・キーリング・認証ブローカーの残留 | なし |
| Unity Editor・Licensing Client の残留 | なし |
| 隔離ディレクトリの残留 | なし |
| 既存のキーリング | 変更なし |
| Unity のライセンスファイル | 保持 |
| Git 作業ツリー | クリーン |
| 既存の WebGL ZIP | SHA256 一致 |
| ログへの秘密情報の混入 | なし |
| `ptrace_scope` | 1 のまま（変更なし） |

**確認の範囲（実機と開発環境の区別）**

| 範囲 | Muse 実機で確認（2026-12-11、`26daf27`） | 開発環境のスタブテストのみ（`test_restore_integration.sh`） |
| --- | --- | --- |
| 分割実行の正常系 | 77 → 78 → 0、`prepared` → `login_started` → `logged_in` → `activated` → `cleaned` → `verified` | 同左（スタブ） |
| ロック | 親による restore・pipeline ロックの取得、子への引き継ぎ（`--lock-held-by-parent`）、デッドロックなし | 実行中の別の起動が待たずに 70・80 になること、`--lock-held-by-parent` の不正な fd の拒否 |
| 再開 | 別の実行で `prepared`・`logged_in` から再開、再開時に親のライセンス確認・プロセス確認を省略 | `login_started`・`activated`・`cleanup_pending`・`cleaned`（verify から）からの再開、終了済みのセッションからの新規準備 |
| 以前の記録 | 以前のセッションの記録を、プロセスに操作せず履歴に移した | boot_id 不一致のセッションの監視プロセス（停止状態）にシグナルを送らないこと |
| パッケージ | 不足パッケージの自動導入（`prepare` を親から呼んだ場合） | apt の失敗（81 → 76） |
| 認証ブローカー | 実際のブローカー（`exe=unreadable`、`pidfd=held`、`stop=supervisor_only`）を保持した pidfd の SIGTERM で停止、SIGKILL 不使用 | SIGTERM で終了しない場合の 88 → 79 と再試行 |
| 異常系 | なし（すべて正常系） | 72（起動の失敗）、76（サインイン・activate・verify の失敗、監視プロセスの消失）、79、75、`--retry-activate`、自動再試行をしないこと、Ctrl-C（130）と再開、interactive（`run`） |

**残る未検証事項**（今回の成功をもって合格とはしない）

- `run` サブコマンドを使った対話型の統合実行（`interactive`）
- 実際の Ctrl-C による中断
- 実際に apt の競合が起きた場合の再試行の経路
- 復旧処理の実行中の VM 交換
- 既存の D-Bus・キーリングが存在する環境での非干渉
- ライセンス有効化の上限に達した場合の挙動
- ライセンスの長期利用・更新時の挙動
- 異常系の終了コード（72・76・79・75）と `--retry-activate` の実機での経路（開発環境のテストのみ）

## 6. 一時キーリングと D-Bus の隔離

### 6.1 方針

- 第一案は「専用 D-Bus・専用キーリング・専用ディレクトリ」への隔離とする。D-Bus デーモンとキーリングデーモンは復旧セッション専用に起動し、
  ソケット・キーリングファイル・制御ディレクトリを隔離ディレクトリ内に置く
- `XDG_DATA_HOME` 等の指定でキーリングの保存先が隔離ディレクトリ内に変わることは、M0（2026-12-10）で Muse 上で確認した（U1）。版の更新や環境の違いに備え、
  本番でも毎回の実行で隔離が成立したことを検証し（6.7）、成立を確認できた場合だけ Unity CLI の認証に進む
- **隔離の成立を確認できない場合は停止する。既存のキーリングに影響し得る方式（`XDG_*` や D-Bus アドレスを指定しない方式、既定のセッションバスの利用など）へ自動でフォールバックしない**。
  停止時は原因と必要な手動対応を報告する（6.8）
- 既存の D-Bus セッション、既存のキーリング（ファイル・デーモン）、既存の認証情報を読み書き・変更・削除しない
- `HOME` は変更しない。`XDG_*` を変更するのは D-Bus デーモンとキーリングデーモンだけで、Unity CLI・Unity Editor には渡さない。これにより `HOME` 配下にある Unity ライセンス権利ファイルの保存場所を変えない（U8）
- 事前検証（M0、13.4）で、2026-12-10 に Muse で隔離が成立することを確認した。ただし、既存の D-Bus・キーリングデーモンが動いている状態での非干渉は未検証であり、本番でも毎回 6.7 の検証を行う

> 補足: 実測済みの手順（4.1）は、環境変数を変えずに一時キーリングを作成・削除する方式である。本設計はこれを既定の動作としては採用しない。
> 隔離方式が Muse で成立しないと分かった場合の代替方式は、STEP 9-3 の事前検証の結果を踏まえて改めて設計し、ユーザーの判断を得てから採用する。

### 6.2 隔離ディレクトリ

| 項目 | 内容 |
| --- | --- |
| 作成 | `mktemp -d /tmp/cc-muse-license.XXXXXXXX`（モード 0700、所有者は実行ユーザー）。`umask 077` の下で作成する |
| 構成 | `runtime/`（0700、`XDG_RUNTIME_DIR`）、`runtime/bus`（D-Bus ソケット）、`runtime/keyring/`（キーリングの制御ディレクトリ）、`data/`（0700、`XDG_DATA_HOME`。キーリングファイルは `data/keyrings/` に作られる想定）、`supervisor/`（0700、監視プロセスの状態・結果ファイル。7.4・8 章）、`login/`（0700、サインイン URL の一時ファイル。7.4） |
| 目印 | `.cc-muse-license-session`（復旧セッション ID と boot_id） |
| 置き場所 | `/tmp`（VM 交換で消える想定。U15）。永続領域には置かない |
| 削除 | `cleanup` フェーズで、監視プロセスと追跡したプロセスがすべて終了したことを確認してから、目印（セッション ID・boot_id の一致）・パターン（`/tmp/cc-muse-license.*`）・シンボリックリンクでないことを確認して削除する |

### 6.3 プロセスごとの環境

| プロセス | 渡す環境 |
| --- | --- |
| `dbus-daemon` | 既存の `DBUS_SESSION_BUS_ADDRESS` を外し、`XDG_RUNTIME_DIR=<隔離>/runtime`、`XDG_DATA_HOME=<隔離>/data` |
| `gnome-keyring-daemon` | 上記に加え `DBUS_SESSION_BUS_ADDRESS=unix:path=<隔離>/runtime/bus` |
| `secret-tool`、隔離の検証で使う `dbus-send` | `DBUS_SESSION_BUS_ADDRESS=unix:path=<隔離>/runtime/bus` のみ変更 |
| `unity-cli`（認証ブローカーを含む） | `DBUS_SESSION_BUS_ADDRESS=unix:path=<隔離>/runtime/bus` のみ変更。`HOME`・`XDG_*` は変更しない |
| Unity Editor（verify） | 復旧セッションの環境を一切渡さない（`DBUS_SESSION_BUS_ADDRESS` を外したコールド状態） |

- 呼び出し元のシェルに既存の `DBUS_SESSION_BUS_ADDRESS` があっても使わない（既存セッションのキーリングに書き込まないため）
- 環境変数は各コマンドの起動時にだけ渡し、呼び出し元のシェルには書き出さない

### 6.4 D-Bus

- 監視プロセス（8 章）が `dbus-daemon --session --fork --print-address=1 --print-pid=1 --address=unix:path=<隔離>/runtime/bus` を起動する
  （実測済みの方式に `--address` を加えたもの。U10）
- `--fork` で分離したデーモンは、監視プロセスが subreaper であるため監視プロセスの子として引き取られ、起動時から追跡できる（8.3）。`--print-pid` の出力は補強材料として突き合わせる
- `--address` が受け付けられない、または出力されたアドレスが `unix:path=<隔離>/runtime/bus` でない場合は**停止する**（既定アドレスでの起動にはフォールバックしない）
- 起動確認: `dbus-send --bus=unix:path=<隔離>/runtime/bus --dest=org.freedesktop.DBus --print-reply / org.freedesktop.DBus.GetId`（タイムアウト 10 秒）

### 6.5 キーリング

- パスワードは監視プロセスが `os.urandom(32)` から生成し、自身のメモリ上にだけ保持する。シェル変数・ファイル・コマンドライン引数・ログには現れない
- 監視プロセスが `gnome-keyring-daemon --unlock --components=secrets --control-directory=<隔離>/runtime/keyring` を起動し、パスワードをパイプ（標準入力）で渡して直ちにパイプを閉じ、変数を破棄する
  （実測済みの方式に `--control-directory` を加えたもの。U10）
- 分離したデーモンは監視プロセスに引き取られ、起動時から追跡される（8.3）
- 以降のフェーズではパスワードを使わない（キーリングは解錠されたまま残る）

### 6.6 キーリングの動作確認（実測済みの手順 6）

復旧セッション ID を属性に持つテスト用の項目を `secret-tool store`（値は乱数を標準入力で渡す）→ `lookup`（結果はメモリ上で比較し、表示・記録しない）→ `clear` の順に実行する。
この確認は 6.7 の検証の一部として行う。

### 6.7 隔離の検証（毎回の prepare と、login・activate の直前）

**prepare での検証**（すべて満たす場合だけ `prepared` とする）

| 項目 | 確認内容 |
| --- | --- |
| I1. 専用 D-Bus | D-Bus ソケットが `<隔離>/runtime/bus` に存在し、ソケットの所有者が実行ユーザー、親ディレクトリが 0700 |
| I2. D-Bus デーモンの所有 | ソケットを提供している `dbus-daemon` が、監視プロセスが起動時から追跡しているプロセスである（8.3） |
| I3. Secret Service の提供者 | 専用 D-Bus 上の `org.freedesktop.secrets` の所有者 PID（`GetConnectionUnixProcessID`）が、監視プロセスが追跡しているキーリングデーモンである |
| I4. キーリングの保存先 | 6.6 の `store` の後、`<隔離>/data/keyrings/` にキーリングファイルが作られる・更新されている |
| I5. 制御ディレクトリ | `<隔離>/runtime/keyring/` に制御ソケットがある |
| I6. 既存キーリングの不変 | 既定の保存先の候補（`$HOME/.local/share/keyrings/`、`/root/.local/share/keyrings/`、`/home/hatch/.local/share/keyrings/` のうち存在するもの）について、prepare 開始前と検証時でファイル一覧・サイズ・更新時刻が一致する（内容は読まない） |
| I7. 既存 D-Bus の不変 | 呼び出し元に既存のセッションバスがある場合、その `org.freedesktop.secrets` の所有者 PID が開始前と同じ（なければ「なし」のまま） |
| I8. 動作確認 | 6.6 の `store`・`lookup`・`clear` が成功する |

**login・activate の直前の再確認**: I1〜I3 と I6 を再確認する（別の呼び出しになるため。7.4）。

### 6.8 隔離に失敗した場合

1. Unity CLI を起動せずに停止する（終了コード 83。D-Bus・キーリングの起動自体の失敗は 82）
2. 監視プロセスに後片付けを依頼し、復旧セッションで起動したプロセスを停止し、隔離ディレクトリを削除する（7.7 と同じ手順）。後片付けが完了しない場合は状態を `cleanup_pending` として残す。
   `login`・`activate` の直前の再確認で失敗した場合も同じ扱いとする（そのフェーズの Unity CLI は起動しない。`activate` 前の失敗のため状態は `aborted`）
3. 既存のキーリング・D-Bus には何もしない。I6・I7 で変化を検出した場合も、元に戻す操作は行わない（意図しない削除を避けるため）
4. 報告内容: 失敗した検証項目（I1〜I8）、観測値（パス、所有者 PID の一致・不一致、変化したファイル名と更新時刻。内容は含めない）、後片付けの結果、
   次の手動対応の案内:
   - I6・I7 で変化を検出した場合: 変化したファイルをユーザーが確認すること（スクリプトは変更・削除しない）
   - I1〜I5 の場合: `gnome-keyring-daemon`・`dbus-daemon` の版と対応オプションの確認、STEP 9-3 の事前検証の結果に基づく方式の見直し
   - いずれの場合も、ライセンスの再有効化はこのスクリプトでは続行しない

## 7. restore_unity_license.sh

### 7.1 使い方

```
scripts/restore_unity_license.sh prepare
scripts/restore_unity_license.sh login --user-ready [--detach]
scripts/restore_unity_license.sh login-wait
scripts/restore_unity_license.sh activate
scripts/restore_unity_license.sh cleanup
scripts/restore_unity_license.sh verify
scripts/restore_unity_license.sh run       # 対話モード（prepare → login → activate → cleanup → verify）
scripts/restore_unity_license.sh status
```

各フェーズは状態ファイル（10.6）の `phase` を確認し、順序に従わない呼び出しは終了コード 80 で拒否する
（例外: `cleanup` と `status` はどの状態からでも実行できる）。

フェーズの遷移:

```
(なし) ─prepare→ prepared ─login→ login_started ─login-wait→ logged_in ─activate→ activated ─cleanup→ cleaned ─verify→ verified
                    │              │                 │
                    │              └─(タイムアウト・失敗・結果不明)→ prepared（login_attempts を加算）
                    └─(どの状態からでも) cleanup → cleaned（activated 前なら aborted）
prepare の失敗（隔離失敗を含む）→ aborted（後片付け未完了なら cleanup_pending）
```

### 7.2 prepare

1. 前提確認: root であること、ロック（10.2）、`restore_environment.sh` と同じプロセス確認（5.3）、boot_id の記録、
   Unity CLI・D-Bus・キーリング関連の既存プロセスの PID・starttime の記録（開始前から存在するプロセスとして除外するため。8.2）
2. 既存の復旧セッションの確認:
   - 同じ boot_id で `prepared` 以降の状態が残っていて、監視プロセスが生存し識別情報が一致（8.5 の再確認）し、6.7 の再確認に合格すれば再利用する（冪等）
   - 一致しない、または `cleanup_pending` の場合は `cleanup` を案内して終了する（終了コード 80）
   - boot_id が異なる記録は VM 交換前のものとして履歴に移し、プロセスには何もしない
3. パッケージ確認: `dpkg-query -W -f='${Status}' gnome-keyring libsecret-1-0 libsecret-tools`。すべて `install ok installed` なら apt を実行しない（apt のロックも待たない）
4. 不足時のみ導入: 7.2.1 の手順で、プラットフォーム側の apt 処理の終了を待ち、パッケージを再確認してから、まだ不足している場合だけ
   `apt-get update` → `apt-get install -y --no-install-recommends gnome-keyring libsecret-1-0 libsecret-tools` を実行する
5. `dbus-daemon`・`python3` の存在確認（U9）。なければ終了コード 82（パッケージ名を推測して導入しない）
6. 隔離ディレクトリ作成（6.2）→ セッション監視プロセスの起動（8.3）→ 監視プロセスが D-Bus（6.4）・キーリング（6.5）を起動
7. 隔離の検証（6.7）。失敗した場合は 6.8 に従い停止・後片付け（終了コード 83）
8. 状態を `prepared` にして、次のコマンドを表示する

#### 7.2.1 apt の扱い（プラットフォーム側の apt 処理との競合）

**背景（2026-12-10 の実測）**: VM 交換の後、キーリング関連パッケージが消失していた。プラットフォーム側の `apt-get update` が 10:48:41 から約 22 分間実行され、
その後のプラットフォーム側の状態復元処理で 3 パッケージが再インストールされた。プラットフォーム側の apt が動いている間にこちらが apt を実行すると、
ロックの競合で失敗する、またはプラットフォーム側の処理を妨げるおそれがある。また、待っている間に不足が解消されることがある。

**手順**

1. **パッケージの確認**: 7.2 の 3。すべて導入済みなら以降を行わない
2. **apt ロックの事前確認（読み取りのみ）**:
   - 対象のロックファイル: `/var/lib/dpkg/lock-frontend`、`/var/lib/dpkg/lock`、`/var/lib/apt/lists/lock`、`/var/cache/apt/archives/lock`
   - 判定材料: (a) `/proc/locks` に、各ロックファイルの inode（`stat` で取得）に対するロックがあるか（保持している PID を記録）、
     (b) プロセス名（`/proc/PID/comm`）が `apt`・`apt-get`・`aptitude`・`dpkg`・`unattended-upgr` などのプロセスの有無（引数は記録しない）
   - どちらかに該当すれば「保持中」とする
   - **判定のためにロックを取得しない**（`flock`・`fcntl` でロックを試みない）。短時間でもこちらがロックを持つと、プラットフォーム側の apt が失敗し得るため。
     `fuser`・`lsof` には依存しない（基本イメージに含まれるか未確認のため）
3. **ロック解放の待機**: 保持中の場合、**30 秒間隔**で 2 を繰り返し、**最大 30 分**待つ
   - 各回、経過時間・保持している PID・プロセス名をログに記録し、端末に進捗を表示する
   - 解放を確認したら、30 秒後にもう一度確認し、**2 回連続で解放されている**ことを確かめる（`apt-get update` と状態復元のように続けて実行される処理の合間で開始しないため）
   - 30 分を過ぎても解放されなければ、apt を実行せずに終了する（終了コード 81、理由 `apt_lock_timeout`）。保持しているプロセスを報告し、プラットフォーム側の処理の終了を待って再実行するよう案内する
4. **ロック解放後のパッケージ再確認**: 1 と同じ確認を行う。プラットフォーム側の状態復元で導入済みになっていれば、apt を実行しない（2026-12-10 に発生した場合）
5. **不足時のみ apt を実行**: `apt-get update` → `apt-get install -y --no-install-recommends gnome-keyring libsecret-1-0 libsecret-tools`
   - `DEBIAN_FRONTEND=noninteractive`、`-o DPkg::Lock::Timeout=120`（2 と 5 の間に始まったプラットフォーム側の処理に対する短い待ち）、各コマンドを `timeout 900`（実績最大約 10 分）
   - 出力は `apt.log` に保存（秘密情報を含まない）
   - 自身が起動した `apt-get` のタイムアウト時は SIGTERM だけを送る（SIGKILL は送らない）。部分的に導入されたパッケージは削除しない（次回の再実行で補完される）
6. **ロック確認の後に発生した競合の処理**: `apt-get` が失敗し、標準エラーがロック取得失敗の定型メッセージ（`Could not get lock`、`Unable to acquire the dpkg frontend lock`、`Unable to lock directory`、`is held by process`）に一致した場合は「ロック競合」と分類する
   - 3 の待機に戻る。待機の上限は 1 回目の開始からの通算で 30 分とし、競合による再試行は最大 2 回とする
   - 上限・回数を超えた場合は終了コード 81（理由 `apt_lock_contention`）
   - ロック競合以外の失敗は再試行せずに終了コード 81（理由 `apt_failed`。タイムアウトは `apt_timeout`）
   - `dpkg was interrupted` など dpkg の中断状態を示す場合は、`dpkg --configure -a` を自動で実行せずに終了コード 81（理由 `dpkg_interrupted`）とし、プラットフォーム側の処理が終わった後の手動対応を案内する
7. 導入の後に 1 と同じ確認を行い、すべて導入済みであることを確かめる。不足があれば終了コード 81（理由 `packages_missing_after_install`）

**禁止事項**

- プラットフォーム側の apt・dpkg のプロセスを終了させない（SIGTERM を含め、シグナルを送らない）。シグナルを送るのは、自身が起動した `apt-get` のタイムアウト時だけ
- ロックファイルを削除・変更しない
- `dpkg --configure -a` を自動で実行しない。apt・dpkg の設定（`/etc/apt` など）を変更しない
- 待機の上限を超えても apt を強行しない

**記録**: 待機の開始・終了時刻、待機時間、保持していたプロセス（PID・プロセス名・starttime）、待機中にパッケージが導入済みになったか、apt を実行したか、81 の理由を `restore.log` と状態ファイル（10.6）に記録する。

### 7.3 サインインのタイミング

サインイン URL の有効時間は約 5 分のため、次の順序を守る。

1. `prepare` を完了させる（パッケージ・キーリングの準備で時間を使い切らない）
2. ユーザーの準備完了を確認する
   - 対話モード（`run`）: 「ブラウザでサインインできる状態か」を表示し、`yes` の入力を待つ（タイムアウト 30 分。超えたら URL を発行せずに終了）
   - 分割モード: `login --user-ready` の指定をもって準備完了とする（ユーザーが準備できたことを Muse 上の操作者に伝えてから実行する運用）
3. その後に URL を発行する（7.4）
4. タイムアウト（既定 330 秒。URL の有効時間 約 5 分 + 余裕）で打ち切る。**自動では再試行しない**
5. 再試行はユーザーが `login --user-ready` を再実行した場合のみ。同じ復旧セッションでの試行回数を記録し、3 回を超えたら拒否する
   （`cleanup` からやり直す）

### 7.4 login と login-wait（ログイン完了の判定）

#### 前提

- `login --detach` と `login-wait` は**別のプロセス（別の呼び出し）として実行される**。`login-wait` は Unity CLI の親ではないため、`wait` で終了コードを取得できない。
  そのため、`login-wait` で `wait` を使う設計にはしない
- Unity CLI はセッション監視プロセスの子として起動する。監視プロセスが CLI の終了を `waitpid` で受け取り、終了コードを**結果ファイル**に書き込む
- 既定（`--detach` なし）の `login` も同じ方式で URL を発行し、同じ呼び出しの中で `login-wait` と同じ判定処理を行う（方式を 1 つにする）

#### URL の発行（`login --user-ready [--detach]`）

1. 状態が `prepared` であること、試行回数が上限未満であることを確認し、隔離を再確認する（6.7）
2. 監視プロセスにログイン開始を依頼する。依頼は `<隔離>/supervisor/request` を一時ファイルから原子的に置き換えて書き、監視プロセスへ SIGUSR1 を送る
   （送信前に監視プロセスの識別情報を 8.5 の手順で再確認する）。依頼にはセッション ID・boot_id・試行番号を含める
3. 監視プロセスは、依頼のセッション ID・boot_id を確認したうえで `unity-cli auth login` を子として起動する（`DBUS_SESSION_BUS_ADDRESS` のみ専用 D-Bus に変更）。
   CLI の標準出力・標準エラーはパイプで監視プロセスが受け取り、ファイルには書かない
4. 監視プロセスは、出力から URL の行を見つけたら、URL だけを `<隔離>/login/url`（0600）に一時ファイルからの置き換えで書く。それ以外の出力は、
   許可リストに一致する定型文（成功・失敗を示す行）だけを `<隔離>/login/messages`（0600）に残し、残りは破棄する
5. `login` は `login/url` が現れるまで最大 30 秒待ち、URL を**端末（標準出力）にだけ**表示した直後に `login/url` を削除する。ログには「URL を表示した」ことと時刻だけを記録する
6. 状態を `login_started`（試行番号、発行時刻、期限 = 発行時刻 + 330 秒）にする
7. `--detach` の場合はここで終了する（終了コード 0）。既定の場合は続けて「完了の判定」を行う

URL が 30 秒以内に現れない場合は、監視プロセスに CLI の停止を依頼し、終了コード 84 とする。

#### 結果ファイル

| 項目 | 内容 |
| --- | --- |
| パス | `<隔離>/supervisor/login-result`（隔離ディレクトリ内。0600、ディレクトリ 0700） |
| 書き込み | 監視プロセスだけが書く。同じディレクトリの一時ファイル（`umask 077`、`O_EXCL`）に書いて `fsync` した後、`rename` で原子的に置き換える |
| 内容 | `session_id`、`boot_id`、`attempt`、`supervisor_pid`・`supervisor_starttime`、`cli_pid`・`cli_starttime`、`state`（`running`・`exited`・`timed_out`・`cancelled`）、`exit_code`（`exited` のときのみ）、`started_at`・`deadline`・`finished_at`、`heartbeat_at`（`running` の間、5 秒ごとに更新） |
| 含めないもの | URL、トークン、CLI の出力 |
| 読み取り | `login-wait` は、`session_id`・`boot_id`・`attempt` が状態ファイルと一致し、ファイルの所有者が実行ユーザー・モードが 0600 であることを確認してから使う。一致しなければ使わない |

#### 完了の判定（`login-wait`）

1. 状態が `login_started` であることを確認する
2. 結果ファイルを読み、次の表で判定する。`running` の間は 2 秒間隔で再読み込みし、期限 + 30 秒まで待つ

| 結果ファイル・監視プロセスの状態 | 判定 | 遷移・終了コード |
| --- | --- | --- |
| `exited` かつ `exit_code=0` | サインイン成功 | `logged_in`、0 |
| `exited` かつ `exit_code≠0` | サインイン失敗 | `prepared`、84 |
| `timed_out`・`cancelled` かつ `cli_exited=yes` | タイムアウト・中止 | `prepared`、84 |
| `timed_out`・`cancelled` かつ `cli_exited=no`（SIGTERM の後も CLI が終了していない） | **結果不明**（7.11） | `login_started` のまま、89。追加の login は受け付けない |
| `running` で、監視プロセスが生存・識別情報一致・`heartbeat_at` が 30 秒以内 | 待機を続ける | — |
| `running` のまま期限 + 30 秒を過ぎた | 監視プロセスに CLI の停止を依頼し、試行の完了（最終結果と `cli_exited=yes`）を待つ（SIGTERM 後の猶予 + 10 秒） | 完了を確認できれば最終結果で判定。確認できなければ**結果不明**: `login_started` のまま、89（7.11） |
| 監視プロセスが消失（8.5 の再確認で一致しない・存在しない）し、最終結果がない | **終了コード不明**。安全側で停止 | `cleanup_pending`、89 |
| 結果ファイルがない・読めない・セッション ID や boot_id が一致しない | 結果不明 | 状態は変えずに 89 |

3. いずれの場合も、ログに残すのは判定結果・時刻・終了コードだけ。`login/messages` は判定後に削除する

#### タイムアウト・中断・後片付け

- タイムアウトは監視プロセスが管理する。期限を過ぎたら CLI に SIGTERM を送り（8.5）、15 秒で終了しなければ報告して `state=timed_out` を書く（SIGKILL は送らない）
- `login`（URL 表示前）の中断: 監視プロセスに CLI の停止を依頼し、CLI の終了と試行の完了を確認できた場合だけ `prepared` に戻す。確認できなければ `login_started` のまま（結果不明。7.11）
- `login --detach` の終了後・`login-wait` の中断: CLI と監視プロセスは動作を続ける。`login-wait` を再実行して判定できる
- 監視プロセスの消失: 監視プロセスが起動時から追跡していたプロセスの記録（8.3）は残るため、`cleanup` はその記録に基づいて 8.5 の確認を行う。確認できないものは終了させず報告する
- URL の一時ファイルは、表示直後・判定後・`cleanup` のいずれかで必ず削除する

### 7.5 activate

1. 状態が `logged_in` であることを確認し、隔離を再確認する（6.7）
2. `unity-cli license activate --personal --accept-eula`（タイムアウト 120 秒。`DBUS_SESSION_BUS_ADDRESS` のみ専用 D-Bus に変更）
3. `unity-cli license status`（タイムアウト 60 秒）の出力に `Unity Personal` と `Assigned` が含まれることを確認（U6）
4. 成功で `activated`。失敗は終了コード 85（activate 失敗）・86（status 不一致）

`activate` と `status` も `auth login` と同じく、**セッション監視プロセスの直接の子**として起動する（STEP 9-3b-3 で方式を統一。7.11）。
依頼は 7.4 と同じ `supervisor/request`（`action=activate`・`status`）で行い、結果は `supervisor/activate-result`・`supervisor/status-result` に原子的に書かれる。
出力は監視プロセスがパイプで受け取り、許可リストに一致する定型文だけを残す。`status` の出力から `Unity Personal`・`Assigned` の有無だけを結果ファイルに記録する。
これにより、`activate` 中に CLI が認証ブローカーを起動した場合も監視プロセスが起動時から追跡でき（subreaper）、スクリプトの中断・終了の影響を受けない。
`status` の表示と `cleanup` では 8.8 の確認を行い、追跡外のブローカーがあれば報告する。

`activate` の成否が不明（タイムアウト・中断・監視プロセスの消失）の場合は状態ファイルに `activate_state=unknown` を記録し、
次の `activate` は `license activate` を再実行せずに先に `license status` を確認する（Personal / Assigned なら `activated`、そうでなければ 86 で停止し再実行しない）。

`--accept-eula` は Unity Personal の利用規約への同意を意味する。ユーザーは本プロジェクトの初期段階で Unity Personal の規約に同意済みである。
規約の改定などで追加の同意が必要な旨が表示された場合は、自動で進めず報告する。

### 7.6 ライセンス有効化上限に達した場合（U4。未検証）

- 有効化の失敗はすべて終了コード 85 とし、自動で再試行しない
- `unity-cli` の出力から上限到達を判定する文言は不明のため、判定は行わない。失敗時は「Unity ID のアカウントページで
  不要になった有効化（過去の VM など）を解除してから再実行する」可能性を含めて案内する
- 過去の有効化の解除（返却）をスクリプトから行う機能は設けない
- machine-id が 7 種類観測されていることから、VM ごとに有効化が消費されている可能性がある。実機で上限・返却の扱いを確認するまで未検証とする

### 7.7 cleanup

1. 監視プロセスの識別情報を再確認し（8.5）、停止を依頼する（`supervisor/request` に `stop` を書いて SIGUSR1。応答がなければ SIGTERM）
2. 監視プロセスは、自身が起動時から追跡しているプロセスを 8.5 の手順で停止する（**実行中の Unity CLI → 認証ブローカー → その他 → キーリング → D-Bus** の順。理由は 7.11「停止の順序」）。
   結果（停止したもの、終了しなかったもの、識別できなかったもの）を `supervisor/stop-result` に原子的に書いて終了する
3. 監視プロセスが消失している場合は、状態ファイルと `supervisor/tracked`（8.3）の記録に基づき、スクリプト自身が 8.5 の確認を行って停止する
4. すべての停止を確認できたら、URL・結果ファイルを含む隔離ディレクトリを削除する（6.2）
5. 識別できない・SIGTERM で終了しないプロセスがあれば、隔離ディレクトリを削除せずに報告し、終了コード 88・状態 `cleanup_pending` とする
   （D-Bus のソケットを消すと、残ったプロセスの状態が分からなくなるため）
6. 状態を `cleaned` にする。`activated` を経ずに `cleanup` した場合は `aborted` とする

復旧処理の開始前から存在したプロセス、他の復旧セッションのプロセス、追跡できなかったブローカーには、一切シグナルを送らない（8.2）。

### 7.8 verify

1. 状態が `cleaned` であること（復旧セッションのプロセスが残っていないこと）を確認
2. `DBUS_SESSION_BUS_ADDRESS` などを外したコールド状態で、5.4 と同じ最小プロジェクトの起動確認を行う
3. 有効なら `verified`（終了コード 0）、`198` なら終了コード 87

### 7.9 run（対話モード）

`prepare` → 準備完了の確認 → `login`（既定の方式）→ `activate` → `cleanup` → `verify` を連続して行う。
途中で失敗した場合も `cleanup` を実行してから終了する（`activate` に成功していれば、その結果は保持される）。

### 7.10 実装状況（STEP 9-3b-2）

`scripts/restore_unity_license.sh` の `prepare`・`status`・`cleanup`・`--help` と、セッション監視プロセス `scripts/lib/license_supervisor.py` を実装した。
`login`・`login-wait`・`activate`・`verify`・`run` は STEP 9-3b-2 の時点では未実装で（指定すると終了コード 2）、STEP 9-3b-3 で実装した（7.11）。
使い方は [README](../README.md) の「Unity ライセンス復旧セッションの準備」を参照。

**実装した範囲**: 7.2（1〜8。7.2.1 を含む）、7.7、6 章（6.2〜6.8）、8.1〜8.5・8.7（認証ブローカー・ログイン CLI に関わる部分を除く）、10.1〜10.6 のうち prepare・status・cleanup に関わるもの、
11.2 の 0・2・80・81・82・83・88・130・143。

**設計からの具体化・変更点**（設計と実装の相違は、独自のフォールバックを加えずに次のとおりとした）

| 項目 | 設計 | 実装と理由 |
| --- | --- | --- |
| 状態 `preparing` | 7.1 の遷移にない | 隔離ディレクトリを作成した時点で `current.state` に `preparing` を記録し、監視プロセスの PID・starttime・実行ファイルを起動直後に追記する。prepare が強制終了された場合も、cleanup が記録に基づいて後片付けできるようにするため。`preparing` が残っている場合、prepare は 80 で拒否し cleanup を案内する |
| 監視プロセスの setsid | prepare が `setsid` で起動する（8.3） | 監視プロセス自身が、隔離ディレクトリ・識別情報の確認の後に `os.setsid()` を行う（`$!` を監視プロセスの PID と一致させ、`setsid` コマンドが fork した場合の PID の食い違いを避けるため）。失敗した場合は何も起動せずに、空の追跡記録・`supervisor/self`（failed）・`stop-result` を書いて終了し、prepare は 82 |
| 監視プロセスの実行ファイル | 8.4 | `$!` の直後に `/proc/PID/exe` を読むと exec 前の bash を指し得るため、`python3` の実体パスを期待値として記録し、`supervisor/self` の出現後に実際の `exe` と監視プロセス自身の記録の両方が一致することを確認する |
| スクリプト側の停止処理 | 13.1 の案は `owned_process.sh`（短い `python3 -I -c`） | `license_supervisor.py` のサブコマンド（`signal-supervisor`・`stop-tracked`・`inspect`・`verify`・`baseline`）として実装した。pidfd は必須で、pidfd を使えない・識別情報を読めない場合はシグナルを送らない。プローブ用の `owned_group.py`（SIGKILL を含む）は使わない |
| 隔離の検証の実行者 | 8.2: `secret-tool`・`dbus-send` はスクリプトが直接起動する短時間のプロセス | スクリプトが直接起動する `license_supervisor.py verify` が I1〜I8 を行い、`secret-tool`・`dbus-send` はその子として起動する（起動直後に pidfd を取得し、タイムアウト時は SIGTERM のみ） |
| 起動時の隔離の失敗 | 6.4: `--address` の不一致は停止。6.8: 隔離の失敗 83、起動の失敗 82 | 監視プロセスが起動確認の段階で、D-Bus のアドレスの不一致（`dbus_address_mismatch`）、キーリングの制御ディレクトリの不一致（`keyring_control_mismatch`）、`org.freedesktop.secrets` の所有者が追跡中のデーモンでない（`secrets_owner_mismatch`）を検出した場合は 83、それ以外の起動失敗（起動元の失敗、追跡できない、応答がない、subreaper・pidfd が使えない）は 82 とする。いずれも監視プロセスが自身で起動したものを停止してから終了する |
| 再利用時の再確認 | 10.1: 6.7 の再確認 | 7.4 の再確認（I1〜I3・I6）に I5・I7 を加えて行う（`verify --recheck`。`secret-tool` による I4・I8 は行わない）。監視プロセスの生存・識別情報の一致・`supervisor/self` の状態 `ready`・heartbeat が 30 秒以内であることも確認する |
| apt の 2 回連続の確認 | 7.2.1 の 3: 保持中の場合に待ち、解放後 30 秒で再確認 | 最初の確認で保持者がいない場合も、30 秒後にもう一度確認してから apt を実行する（パッケージが不足している場合だけ。導入済みならロックの確認自体を行わない） |
| apt の保持者のプロセス名 | `apt`・`apt-get`・`aptitude`・`dpkg`・`unattended-upgr` など | 上記に `apt.systemd.dai`・`apt-check`・`packagekitd` を加えた（待つ対象を広げるだけで、シグナルは送らない） |
| apt の失敗の記録 | 10.6 | 隔離ディレクトリの作成前の失敗のため、新しいセッション ID で状態 `aborted`、`reason` に 81 の理由を記録する |
| 監視プロセスへの停止依頼 | 7.7 の 1: `stop` と SIGUSR1、応答がなければ SIGTERM | SIGUSR1 の後 60 秒、SIGTERM の後さらに 60 秒まで `stop-result` を待つ。応答がない・識別できない場合は、その監視プロセスが管理している追跡プロセスには触れず 88（`cleanup_pending`） |
| 監視プロセスの停止が未完了で終了した場合 | 7.7 | 次の cleanup で、監視プロセスの消失として追跡記録に基づき 8.5 の手順で再度 SIGTERM を送り、終了を確認する（SIGKILL は送らない） |
| 隔離ディレクトリの削除の条件 | 6.2 | 6.2 の条件に加え、追跡記録のすべてのプロセスの終了、追跡記録と停止結果の整合、隔離ディレクトリ内の UNIX ソケットを開いているプロセスがないこと、隔離ディレクトリを参照する（コマンドライン・環境変数に含む、cwd・実行ファイル・開いているファイルが配下にある）プロセスがないこと（読み取れないプロセスの扱いは下の「隔離ディレクトリへの関与の判定」）を確認してから削除する |
| 追跡記録の欠落・破損・不一致（PR #12 レビュー対応） | 8.3・8.5 | `current.state` に `supervisor_launched`（`no`／`yes`）を記録する。監視プロセスを起動する**前**に `yes` を書く（キーがない場合は `yes` とみなす）。`yes` の場合、追跡記録（`supervisor/tracked`）の欠落、形式の不正（`count` を超える記録・想定外のキーを含む）、`session_id`・`boot_id`・監視プロセスの PID・starttime の不一致、停止結果（`stop-result`）との不整合（件数 `tracked_count` の不一致、追跡記録にない PID を挙げている）、隔離ディレクトリの欠落はいずれも「停止対象がないと確認できない」として 88（`cleanup_pending`）とし、隔離ディレクトリは削除せず、シグナルも送らない。`yes` で監視プロセスの PID の記録がない場合も 88。`no`（監視プロセスの起動前に中断）の場合だけ、追跡記録がないことを正常とし、隔離ディレクトリを参照するプロセスがないことを確認して削除する。cleanup は `stop-tracked` の終了コードだけでなく、`result complete` と整合性の確認結果（`consistency ok`／`not_started`）の両方を確認する。監視プロセスが生存している場合は、停止時に監視プロセス自身が追跡記録を書き直す |
| 追跡不能な子孫（PR #12 レビュー対応） | 8.3（追跡が途切れた場合は手動対応） | 監視プロセスは、子孫を見つけたが識別情報（stat・uid・実行ファイル）または pidfd を取得できなかった場合、監視プロセスより前に開始したものである場合に、取得できた範囲（PID・starttime・ppid・sid・pgid・uid。取得できない項目は -1）と理由を、役割 `untrackable`・`identified no`・`terminable no` として追跡記録に残す。追跡不能なプロセスにはシグナルを送らない。終了の判定は PID と starttime で行い（存在しない、または starttime が異なれば終了）、starttime を取得できなかった記録は PID が存在する限り終了とみなさない。停止時は他のプロセスを止めた後に猶予（15 秒）だけ終了を待ち、残っていれば `stop-result` の `untrackable_running` に記録して `incomplete` とする。監視プロセスの消失後の `stop-tracked` も同じ記録で判断する。残っている間の cleanup は 88、終了を確認できれば再実行で完了する。prepare の検証には I9（追跡不能な子孫が残っていないこと）を加え、残っていれば隔離の失敗（83）として後片付けする |
| status | 7.1 | ロックを取らず、ログ・状態ファイルを作成・変更しない。状態ファイルが不正な場合は 80 |
| boot_id 不一致の記録 | 10.6 | prepare・cleanup は `history/` に移すだけでプロセス・ディレクトリには何もしない（cleanup は 0 で終了）。status は表示のみ |
| 秘密情報の自己確認 | 10.5 | 監視プロセスはキーリングの起動後に全プロセスのコマンドライン・環境変数に、停止時に隔離ディレクトリとログディレクトリのファイルにパスワードが現れないことを確認し、`supervisor/self` の `secret_scan` に結果だけを記録する。verify も I8 の確認用の値について同様に確認する |
| 隔離ディレクトリへの関与の判定（Muse 実機検証の対応） | 6.2 | 読み取れないプロセスを一律に「参照の可能性あり」とすると、Muse では実行環境自身のプロセス（`hatch`・`hatch-execd`）を別の実行セッションから読み取れないため、常に 88 になる（2026-12-10 の実測）。prepare の開始前の記録（`baseline.json` の `procs`。全プロセスの PID・starttime・uid・comm と読み取れない項目。boot_id は baseline 全体で記録）と照合し、README「後片付けの判定」の表のとおり分類する。警告（`preexisting_unreadable`・`invoker_unreadable`）は、実際の参照がなく、追跡対象でなく、他の確認がすべて成立している場合に限る。プロセス名・固定 PID・読み取り不能の一律無視による除外は行わない。カーネルスレッドは PF_KTHREAD（カーネルが設定するフラグ）で除く。旧形式の baseline は `legacy_baseline` として 88（手動確認） |

**Muse 実機検証（2026-12-10、c258b92）**: status・prepare（I1〜I9 PASS、1 秒）・別の実行セッションからの status は 0。cleanup は追跡プロセスの停止・整合性・ソケットの確認まで成功したが、`iso_refs` が読み取れない実行環境のプロセス（590 `hatch`・843 `hatch-execd`・7743 一時プロセス）を検出して 88 となった。上表の「隔離ディレクトリへの関与の判定」で対応した。

**Muse 実機検証（2026-12-10、121810e、新形式の baseline）: 成功**。実行環境は root、Python 3.12.3、subreaper・pidfd 利用可能、ptrace_scope=1、必要なパッケージは導入済み（apt の実行なし）。
prepare 0（1 秒、I1〜I9 すべて PASS）、別の実行セッションからの status 0・cleanup 0（2 秒）、後片付け後の status 0、cleanup の再実行 0（対象なし）。
監視プロセスの別の実行セッション間での継続稼働、D-Bus・キーリングの子孫の追跡、全追跡プロセスの SIGTERM による停止（SIGKILL なし）、隔離ディレクトリの削除に成功し、
残留プロセス・`cleanup_pending` の発生・既存のキーリングと既存環境への影響はなかった。読み取れないプロセスは `hatch` が `preexisting_unreadable`、`hatch-execd` と cleanup 自身の bash が
`invoker_unreadable` に分類され、根拠付きの警告として処理された（`iso_unverified` は該当なし）。1 回目で残った旧形式のセッションは、利用者の承認のもとで手動で整理した
（自動判定は緩めていない。手順と結果は README「旧形式のセッションの手動確認」）。ログ: `/home/hatch/workspace/logs/cc-muse/restore/20261210_170129_11186/`・`20261210_170135_11667/`。

これにより、STEP 9-3b-2 の実装と主要な Muse 実機検証は完了した。14.2 の M4（分割実行の間の監視プロセスの維持）のうち、Unity CLI を含まない部分を確認したことになる。

**検証状況**: 開発環境（Claude Code on the web）で `scripts/tests/test_restore_unity_license.sh` を実行した（60 ケース。実際の `dbus-daemon`・`gnome-keyring-daemon`・`secret-tool` を使用。
apt・dpkg はスタブ）。Muse の実機では上記を確認した。

**残る未検証事項・制約**:
- 実際の apt によるパッケージ導入、プラットフォーム側の apt との実際の競合（M9）
- Muse に既存の D-Bus・キーリングが存在する場合の非干渉（M10。コンテナのテストでは検証済み）
- Unity CLI・認証ブローカーの追跡（後続 STEP）、Unity ライセンスの復旧処理（未実装）
- Muse でプロセス情報の読み取りが拒否される正確な原因
- 開始前から存在する読み取り不能なプロセスが、後から読み取り不能な形で隔離ディレクトリを参照した場合は検出できない（制約）
- 開始後に出現した読み取り不能なプロセスが cleanup の呼び出し元の祖先でない場合は、安全側で 88 になる可能性がある

### 7.11 実装状況（STEP 9-3b-3）

`restore_unity_license.sh` の `login --user-ready [--detach]`・`login-wait`・`activate`・`verify`・`run` を実装し、`prepare`・`status`・`cleanup` と監視プロセス
（`license_supervisor.py`）を拡張した。`restore_environment.sh` からの呼び出しは STEP 9-3b-4 で実装する。

**方式の統一: Unity CLI はすべて監視プロセスの直接の子**。7.5 の当初の設計（`activate`・`status` はスクリプトの直接の子）を改め、`auth login`・`license activate`・`license status` の
いずれも監視プロセスが起動する（7.5・8.2 を更新）。理由: (1) `activate` が認証ブローカーを起動した場合も、subreaper の監視プロセスが起動時から追跡できる（スクリプトの子だと、
スクリプトの終了でブローカーが init に引き取られ追跡が途切れる）、(2) 終了コードの受け取り・タイムアウト・出力の許可リスト・結果ファイルの書き方を 1 か所にまとめられる、
(3) スクリプトの中断・別の実行セッションからの呼び出しの影響を受けない。

**監視プロセスとの受け渡し**

| ファイル（`<隔離>/supervisor/`） | 書く側 | 内容 |
| --- | --- | --- |
| `request` | スクリプト（一時ファイルからの置き換え。送信後に pidfd で SIGUSR1） | `session_id`・`boot_id`・`request_id`・`action`（`stop`・`login`・`activate`・`status`・`cancel`）・`job`・`attempt` |
| `response` | 監視プロセス | 依頼の受理（`accepted yes/no`）と理由（`job_running`・`previous_cli_still_running`・`invalid_attempt` など）。スクリプトは 15 秒待つ |
| `login-result`・`activate-result`・`status-result` | 監視プロセス（7.4 の原子的な置き換え） | 7.4 の項目に `job`・`request_id`・`reason`・`cli_exited`・`url_issued`・`url_at`・`messages`（件数）を追加。`status-result` には `personal`・`assigned`（yes/no）だけを加える。`running` の間は 5 秒ごとに `heartbeat_at` を更新する。URL・トークン・CLI の出力は含めない |
| `<隔離>/login/url`・`login/messages` | 監視プロセス（0600） | URL（表示直後にスクリプトが削除）と、許可リストに一致した定型文（ログへ転記した後に削除） |

スクリプトは結果ファイルを、通常のファイル・所有者が実行ユーザー・0600 で、`session_id`・`boot_id`・`job`・`attempt`・`request_id` が状態ファイルと一致する場合だけ使う
（以前の試行・別セッションの結果は使わない）。CLI の実行中も監視プロセスのメインループ（0.2 秒間隔の子孫の走査・heartbeat・依頼の処理）は止まらない。出力は非ブロッキングのパイプで読み、
CLI の終了は `waitpid`（subreaper の回収処理）で受け取る（`Popen.wait` は使わない）。同時に実行できる CLI は 1 つで、前の CLI が終了を確認できない間は新しい依頼を拒否する。

**出力の扱い**: 1 行ごとに、URL（`https://` で始まる語）は最初の 1 件だけを `login/url` に書き、それ以外の行は「`://`・`@`・24 文字以上のトークン状の文字列・制御文字を含まず、
許可リストの語（success・logged in・error・timeout・license・personal・assigned・activat・limit など）を含む」場合だけ、200 文字までを `login/messages` に残す。
残りは破棄する。監視プロセスのログには「URL を発行した」ことと期限だけを書く。

**状態遷移（STEP 9-3b-3 で使うもの）**

```
prepared ─login（URL 表示）→ login_started ─login-wait（exit 0）→ logged_in ─activate（Personal・Assigned）→ activated ─cleanup→ cleaned ─verify（有効）→ verified
 ↑                            │                                  │
 │                            ├ 試行の完了を確認（CLI 終了済み）: 失敗・timed_out・cancelled・URL なし（84）→ prepared
 │                            │                                  ├ activate 失敗（85）・status 不一致（86）→ logged_in のまま
 │                            │                                  └ 成否不明 → activate_state=unknown（次回は status を先に確認）
 └────────────────────────────┤ 監視プロセスの消失（89）→ cleanup_pending
                              └ 結果不明（89）→ login_started のまま（追加の login は 80 で拒否。login-wait で再確認・cleanup で終了）:
                                CLI が SIGTERM の後も終了しない、停止依頼後に終了を確認できない、依頼に応答がない、
                                heartbeat の途絶、結果ファイルの欠落・破損・不一致
login は依頼を送る前に login_started にする（URL の表示前でも）。prepared に戻すのは試行の完了を確認できた場合と、依頼が受け付けられなかった場合（CLI 未起動）だけ
login・activate 直前の隔離の再確認の失敗（83）→ 後片付け → aborted（未完了なら cleanup_pending）
cleanup: activated（または activate_state=ok）からは cleaned、それより前は aborted、未完了は cleanup_pending（88）
verify: 無効（198）→ 87、判定不能 → 90（いずれも cleaned のまま。再実行できる）
```

状態ファイルに `login_request_id`・`login_url_at`・`login_deadline`・`activate_attempts`・`activate_request_id`・`activate_job`・`activate_state`（空・`unknown`・`failed`・`ok`）を追加した。

**設計からの具体化・変更点**

| 項目 | 設計 | 実装と理由 |
| --- | --- | --- |
| `activate`・`status` の起動者 | 7.5・8.2: スクリプトの直接の子 | 監視プロセスの直接の子（上記「方式の統一」） |
| `verify` の判定不能 | 11.2 に該当なし（87 は無効のみ） | 終了コード 90 を追加した。判定できない場合に 87（無効）として案内すると、不要な再認証を促すため |
| 認証ブローカーの識別 | 8.3: 起動時から追跡した子孫 | 所有の根拠は従来どおり継続追跡だけで、役割（表示・停止順）の判定にだけ、コマンドラインに `--internal-auth-broker-serve` を含むかを使う（記録はしない）。開始後に現れた追跡外のブローカー（同じ引数）は `inspect` で `untracked_broker` として報告するだけで、シグナルを送らない |
| exec 後の識別情報 | 8.4 | fork 直後に記録した子孫が後から exec した場合、pidfd が終了しておらず starttime が一致するときに限り、実行ファイル・役割を更新する |
| PID の再利用 | 8.4 | 走査で、記録済みの PID が終了済み、または starttime が異なる場合は、別の記録として追加する（古い記録は終了済みにする） |
| 追跡記録の件数（PR #13 レビュー対応） | 8.3 | 終了済みの記録も**自動では削除しない**（cleanup の整合性の確認・停止結果との照合に必要なため）。件数が 1000 に達したら新しい Unity CLI の依頼を拒否し（`tracked_limit`。スクリプトは 80・状態 `prepared`・理由 `login_refused:tracked_limit`）、2000 に達したら実行中の Unity CLI を停止する（結果の理由 `tracked_limit`）。いずれも記録・子孫の追跡は続け、ブローカーを見失わない。到達は監視プロセスのログと `supervisor/self` の `tracked_limit` に記録し、`status` に表示する。cleanup は上限に関係なく実行できる。読む側（`inspect`・`stop-tracked`）は 4 MiB・5000 件を超える追跡記録を不正として扱い（一部だけを読んで判断しない）、cleanup は 88。監視プロセスは超えたことをログと `supervisor/self` に記録する |
| ログインの結果不明（PR #13 レビュー対応） | 7.4・10.3 | 依頼を送る前に `login_started` にし、`prepared` に戻すのは、結果ファイル（セッション ID・boot_id・試行番号・依頼 ID・監視プロセスの PID・starttime を照合）が最終結果で `cli_exited=yes` の場合だけとした。停止を依頼しただけ・SIGTERM を送っただけでは戻さない。URL 発行のタイムアウト、login-wait の期限切れ、URL 表示前の Ctrl+C では、停止を依頼した後に試行の完了を待ち（SIGTERM 後の猶予 + 10 秒）、確認できなければ結果不明（89・`login_started`）として保持する。結果不明の間は追加の login を 80 で拒否し、自動で再試行しない。監視プロセスは、終了しなかった CLI が後で終了したときに結果ファイルの `cli_exited` を更新するため、`login-wait` の再実行で判定し直せる。監視プロセスの消失は `cleanup_pending` |
| 停止の順序（PR #13 レビュー対応） | 7.7: ブローカー → ログイン CLI の残り | **Unity CLI → ブローカー → その他 → キーリング → D-Bus** に統一した（7.7・README・`license_supervisor.py` の `stop_all`・`stop-tracked`）。理由: ブローカーを起動・再起動し得るのは実行中の Unity CLI であり、ブローカーを先に止めると、動いている CLI が代わりのブローカーを起動し得る。CLI を先に止めて終了を待ち、子孫を走査し直してから（CLI の終了処理の間に起動されたブローカーも引き取って記録してから）ブローカーを止める。各段の後に走査し直し、前の段の役割のプロセスが新たに現れたらその段に戻り、同じ段に新たに現れたものも止める（戻る・繰り返す回数には上限 10 を設け、超えた場合は残りを報告して 88）。CLI が SIGTERM で終了しなくても、後の段の停止は続ける。監視プロセスの消失後（`stop-tracked`）は同じ順序で、走査し直しはできないため、追跡外のブローカーは報告だけ行う |
| exec の途中の子孫の記録 | 8.4 | 識別情報の読み取りと pidfd の取得の間に子孫が exec した（実行ファイルが変わった）場合、同じ PID・starttime のプロセスの識別情報を読み直して取り直す（最大 5 回）。以前は追跡不能として記録され、シグナルを送れずに cleanup が 88 になることがあった |
| login-wait の heartbeat 途絶 | 7.4 の表に明記なし | 結果ファイル・監視プロセスの heartbeat が 30 秒を超えて途絶えた場合は、状態を変えずに 89（再実行で判定できる） |
| URL 表示前の login の中断 | 10.3: CLI の停止を依頼、`prepared` | 同じ。試行回数は依頼の前に加算しているため 1 回分を消費する（自動で再試行しないため、URL を受け取れなかった試行も数える） |
| activate の中断 | 10.3: 直接の子に SIGTERM | 監視プロセスに停止（`cancel`）を依頼する。`activate_state=unknown` とし、次回は status を先に確認する |
| activate の成否不明の扱い | 7.5・7.6 | タイムアウト・中断・監視プロセスの消失は `unknown`。次の `activate` は `license activate` を再実行せず、`license status` が Personal・Assigned なら `activated`、そうでなければ 86 で停止する（自動で activate を再実行しない） |
| run のロック | 7.9 | `run` は最初に 1 回だけロックを取り、各フェーズはロックを取らない内部関数として呼ぶ（二重ロックによるデッドロックの回避）。標準入力・標準出力が端末でない場合は、分割モードの手順を表示して 80 で停止する（ユーザー操作を自動化しない） |
| verify の前提 | 7.8 | 状態 `cleaned`・`verified` に加え、隔離ディレクトリがなく、復旧セッションのプロセス（監視プロセス・追跡記録）が残っていないこと。ライセンス判定は `license_probe.sh`（`restore_environment.sh` と共通）を使い、最小プロジェクト以外の Unity プロジェクトは変更しない |
| Bash 5.2 の不具合の回避 | — | Bash 5.2.21 で、`[[ ]]`・`case` の中のコマンド置換の実行中に SIGINT を受けると、trap の実行が構文エラーになり終了コードが 2 になることがある（コンテナで再現。後片付けは実行される）。中断され得る箇所では、コマンド置換の結果を先に変数へ代入してから比較する形に書き換えた（動作は同じ） |
| 中断時に開いたままのリダイレクト | 10.3 | `while read ... < 隔離ディレクトリ内のファイル` の途中で中断すると、trap はそのリダイレクトを開いたまま実行されるため、後片付けの「隔離ディレクトリを参照するプロセス」の確認でスクリプト自身が検出され 88 になることがあった（`run` の中断のテストで再現）。終了処理の最初に、自分が開いている隔離ディレクトリ内のファイルの fd を閉じる。判定（除外の条件）は変えていない |

**検証状況**: 開発環境で `scripts/tests/test_restore_unity_license.sh` を実行し、108 ケース（STEP 9-3b-2 の 60 ケース、STEP 9-3b-3 の 30 ケース、PR #13 レビュー対応で追加した 10 ケース、exe を読めない子孫への対応で追加した 8 ケース。8.9・14.1）がすべて PASS した（Unity CLI・`unity-run` はスタブ。実際の `dbus-daemon`・`gnome-keyring-daemon`・`secret-tool` を使用）。
中断のケースは繰り返し実行して確認した。Muse での実機確認は、14.2 の M4・M6 を 2026-12-11 に実施して成功した（7.12）。M7（`run`）・M8（サインインのタイムアウト）は未実施。

**残る未検証事項**: 7.12 の「残る未検証事項・制約」を参照（有効化上限に達した場合の出力（U4）、Muse の標準入力での `run`（U3）などを含む）。

### 7.12 Muse 最終実機検証（STEP 9-3b-3、2026-12-11）

**STEP 9-3b-3 の Muse 実機検証は完了した。次の作業は STEP 9-3b-4（`restore_environment.sh` との統合）である。**

検証対象はコミット `1975c96`。次の 6 ファイルの SHA256 がコミットと一致することを確認した:
`scripts/restore_unity_license.sh`、`scripts/lib/license_supervisor.py`、`scripts/lib/license_probe.sh`、`scripts/lib/common.sh`、`scripts/lib/process_check.sh`、`scripts/lib/owned_group.py`。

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

- 計測できた処理時間の合計は 111 秒（ブラウザでのサインイン時間・未計測のフェーズを含まない）
- 状態の遷移: `prepared` → `login_started` → `logged_in` → `activated` → `cleaned` → `verified`。`prepare` の開始から最終確認まで VM 交換なし

**パッケージの自動導入（7.2.1）**: `gnome-keyring`・`libsecret-1-0`・`libsecret-tools` の不足の検出、apt のロック・プロセスの確認、30 秒間隔での連続解放の確認、`apt-get update`・`apt-get install`、
導入後の隔離環境の構築は、複数回の実機検証で成功している（`apt-get update` に約 9 分半かかった例も正常に終了）。スクリプトの内部で実際に apt の競合が起きた場合の再試行の経路は、Muse では未検証（コンテナのスタブでのみ確認）。

**認証ブローカー（8.9）**: 実際の Unity CLI が起動したブローカーを `role=broker`・`owner=descendant`・`ident=ok`・`exe_state=unreadable`・`pidfd=held`・`stop=supervisor_only`・`terminable=no` として追跡した。
`cleanup` では `SIGTERM -> pid=... role=broker (exe unreadable; identity and ownership re-verified; held pidfd)` に相当するログが出て、保持した pidfd からの SIGTERM でブローカーが正常に終了した。
修正前（`577b789`）は untrackable・pidfd なしで cleanup 88・ブローカー残留だったが、修正後は cleanup 0・残留なし。`ptrace_scope=1` のまま、OS のセキュリティ設定を変更せずに成功した。
exe を読めない原因が dumpable フラグであるという点は、引き続き推測である。

**verify（7.8）**: Unity Editor の終了コード 0、ライセンスエラーなし、`owned_group.py` による残留プロセスの処理が正常に終了、判定 valid、`verify` 0（`verified`）。
10 秒、ピークメモリ 576 MiB、最小 MemAvailable 469 MiB。専用の D-Bus・キーリング・認証ブローカーを削除したコールド状態で Editor がライセンスを認識した。
以前の `verify` の終了コード 90 は、検証用ディレクトリへの `owned_group.py` の展開漏れ（検証環境の依存ファイルの不足）が原因で、実装の不具合ではない。
今後、検証用のコードは個別のファイルではなく、必要なディレクトリ単位で取得することを推奨する。

**最終確認**: 復旧関連プロセス・認証ブローカー・隔離ディレクトリの残留なし、`cleanup_pending` なし、`cleanup` の再実行 0、既存キーリングの変更 0 件、Unity ライセンスファイルを保持、
Git 作業ツリーはクリーン、既存の WebGL ZIP の SHA256 が一致、ログへの秘密情報の混入なし、`ptrace_scope` は変更なし。

**残る未検証事項・制約**（今回の成功をもって合格とはしない）:
- `run` サブコマンドによる一括復旧の Muse 実機検証（U3・M7）
- `restore_environment.sh` との統合（STEP 9-3b-4）
- 実際に apt の競合が起きた場合の再試行の経路（U19・M9）
- 既存のキーリング・D-Bus が存在する環境での非干渉（U1 の残り・M10）
- ライセンス有効化の上限に達した場合の実機での挙動（U4）
- ライセンスの更新・長期利用時の挙動
- 復旧処理の途中で VM 交換が起きた場合の制約
- 監視プロセスの消失後は、exe を読めないプロセスを自動では停止できない（8.9）
- 所有関係の走査が原子的でないことによる制約（8.9）

## 8. 認証ブローカーと所有プロセスの管理

### 8.1 原則

- **所有権判定の原則は「復旧処理によって起動されたプロセスを、起動時から継続して追跡していること」**とする。終了させてよいのは、その追跡によって識別情報を記録したプロセスだけである
- 専用 D-Bus への接続や SID（セッション ID）は、復旧処理が起動したことの証明にならない（専用 D-Bus のアドレスやセッションに、追跡外のプロセスが加わる可能性を否定できない）。これらは**補強材料**としてのみ使う
- argv[0]・コマンドライン・PID 集合の差分は、所有権の根拠にしない
- 復旧処理の開始前から存在するプロセス、他の復旧セッションのプロセスにはシグナルを送らない
- 追跡できなかったブローカーは自動で終了させず、PID・判定理由を報告して手動対応を案内する
- シグナルは SIGTERM のみ。猶予（既定 15 秒）内に終了しなければ SIGKILL は送らずに報告する
  （例外: 5.4・7.8 のライセンス確認の Unity Editor はスクリプトの直接の子プロセスグループであり、`run_pipeline.sh` と同じく SIGKILL まで行う）

### 8.2 追跡対象と対象外

| 区分 | 扱い |
| --- | --- |
| 監視プロセスが起動時から追跡したプロセス（8.3） | 所有。8.5 の確認後に SIGTERM |
| Unity CLI（`auth login`・`license activate`・`license status`） | **すべて監視プロセスの直接の子**として起動する（STEP 9-3b-3。7.11）。監視プロセスが `Popen` 直後に PID・starttime・boot_id・uid・exe を記録して pidfd を取得し、子孫（ブローカー）は subreaper として引き取って追跡する。終了は監視プロセスが `waitpid` で受け取り、結果ファイルに書く |
| `verify` が直接起動する短時間のプロセス（`secret-tool`、`dbus-send`。`license_supervisor.py verify` の子） | 所有（直接の子、起動直後に pidfd を取得）。終了を待つ。タイムアウト時は SIGTERM のみ |
| 復旧処理の開始前から存在したプロセス | 対象外。開始時に Unity CLI・`dbus-daemon`・`gnome-keyring-daemon` に該当し得るプロセスの PID・starttime を記録し、照合で除外する（記録は除外のためだけに使い、所有の判定には使わない） |
| 他の復旧セッションのプロセス | 対象外。状態ファイル・結果ファイルはセッション ID と boot_id で区別し、一致しない記録に基づく操作は行わない |
| 追跡外のブローカー（開始前から存在、別セッション、追跡が途切れて新たに見つかったもの） | 対象外。存在と、補強材料（専用 D-Bus への接続、SID）から推定される関係を報告するだけ |

### 8.3 セッション監視プロセスによる継続追跡

監視プロセスは `restore_unity_license.sh prepare` が `setsid` で起動する `python3 -I` の補助処理で、復旧セッションの間（`cleanup` まで）動き続ける。

**起動時の記録**: `prepare` は監視プロセスを直接の子として起動し、`$!` と同時に識別情報（8.4）を記録する。監視プロセス自身は、自分の識別情報と
セッション ID・boot_id を `supervisor/self`（0600、原子的な置き換え）に書き、`prepare` はそれが自分の記録と一致することを確認する。

**子孫の継続追跡**:

1. 起動直後に `prctl(PR_SET_CHILD_SUBREAPER, 1)` を設定する。これにより、監視プロセスの子孫が二重 fork・`setsid` しても、親を失ったプロセスは init ではなく監視プロセスに引き取られ、
   **常に監視プロセスの子孫のまま**となる（U2・U11）
2. D-Bus・キーリング・Unity CLI は監視プロセスが自ら起動する（直接の子）。起動直後に `pidfd_open` で pidfd を取得し、識別情報を記録する
3. 0.2 秒間隔で自身の子孫（`/proc/<自身>/task/*/children` を辿る。使えない場合は全プロセスの ppid から子孫を求める）を走査し、新たに現れた子孫について、
   **その時点で親子関係が自身につながっていること**を確認したうえで、直ちに pidfd を取得し、識別情報を記録する
4. 親を失った子孫は監視プロセスの直接の子になるため、走査の間隔より短い間に親が終了しても、追跡は途切れない
5. 記録は `supervisor/tracked`（0600、原子的な置き換え）に書く。各プロセスの `role` は、実行ファイル（`dbus-daemon`・`gnome-keyring-daemon`・Unity CLI の実体パス）と
   起動の文脈（D-Bus 起動中・キーリング起動中・ログイン中）から決める。ブローカーは「Unity CLI の実行ファイルで、引数が `--internal-auth-broker-serve` のもの」とし、
   引数は判定にだけ使って記録しない
6. 終了した子孫は `waitpid` で回収し（ゾンビを残さない）、記録に終了時刻と終了コードを書く

**監視プロセスの寿命**: `cleanup` の依頼（7.7）で、追跡中のプロセスを停止してから終了する。上限（既定 3 時間）を超えた場合も同様に後片付けを行って終了し、
`supervisor/stop-result` に `expired` と記録する（放置されたキーリング・ブローカーを残さないため）。

**監視プロセスが使えない場合**: `PR_SET_CHILD_SUBREAPER` を設定できない、または `pidfd_open` が使えない場合は、継続追跡が成立しないため `prepare` を終了コード 82 で停止する
（ブローカーの追跡を諦めて続行する方式は採らない）。

### 8.4 識別情報

| 項目 | 取得元 |
| --- | --- |
| `pid` | — |
| `starttime` | `/proc/PID/stat` の 22 番目のフィールド。コマンド名に空白・括弧を含む場合に備え、最後の `)` 以降を分割する |
| `boot_id` | `/proc/sys/kernel/random/boot_id` |
| `uid` | `/proc/PID/status` の `Uid`（実・実効） |
| `exe` | `/proc/PID/exe` の実体パス |
| `ppid`（記録時） | 親子関係の確認に使う |
| `sid`・`pgid` | `/proc/PID/stat` の 6・5 番目（補強材料） |
| `role`、`session_id`、`recorded_at` | 8.3 |

- コマンドライン引数は記録しない
- `exe` は他の項目と独立に取得し、取得状態（`exe_state`）を記録する。`exe` を取得できないプロセスの扱いは 8.9 による（監視プロセスの消失後の停止の根拠にはしない）

### 8.5 終了の手順

1. 状態ファイル・`supervisor/tracked` の `session_id`・`boot_id` が現在の復旧セッション・起動と一致することを確認（VM 交換・再起動後の古い記録、他のセッションの記録では何もしない）
2. 監視プロセスが生存している場合は、監視プロセスが保持している pidfd を使う。監視プロセスが消失している場合は、スクリプトが `pidfd_open` で pidfd を取得する
3. pidfd の取得後に、`starttime`・`uid`・`exe`・`boot_id` を再確認する（exe を読めないプロセスは 8.9 の条件による。監視プロセスの消失後は送らない）。`role=broker` は補助的にコマンドラインも確認する。
   pidfd を取得した後に `starttime` が一致すれば、その pidfd は記録したプロセスを指すため、確認と送信の間の PID 再利用の競合がない
4. すべて一致した場合だけ `pidfd_send_signal` で SIGTERM を送る
5. 15 秒待って終了を確認する（監視プロセスの子なら `waitpid`、そうでなければ pidfd のポーリング）。終了しなければ PID・役割を報告する（SIGKILL は送らない）
6. 一致しない、または `pidfd_open` が `EPERM`・`ESRCH` で失敗する場合は、シグナルを送らず「既に終了した」「PID が再利用された」「権限がない」のいずれかとして報告する

### 8.6 補強材料（専用 D-Bus・SID）の使い方

| 材料 | 使い方 | 所有権の根拠にしない理由 |
| --- | --- | --- |
| 専用 D-Bus への接続（`ListNames` → `GetConnectionUnixProcessID`） | 6.7 の I2・I3 で、追跡しているデーモンがソケット・`org.freedesktop.secrets` を提供していることの照合。追跡外の接続者がいれば報告する | アドレスを知り得るのは復旧処理だけという前提は、同じユーザーのプロセスがソケットを探索できる以上、証明にならない |
| SID・PGID | 追跡しているプロセスの記録に添え、報告時に「同じセッションに属する追跡外のプロセス」を示す | プロセスは自身で `setsid` できる。また、セッションの全メンバーが終了すると SID の番号は再利用され得る |
| `dbus-daemon --print-pid` の出力 | 追跡で記録した D-Bus デーモンの PID との突き合わせ | デーモンの自己申告であり、起動時からの追跡ではない |

補強材料が追跡の記録と矛盾する場合（例: 追跡している D-Bus デーモンとソケットの提供者が異なる）は、隔離の失敗として扱う（6.8）。

### 8.7 ptrace_scope と exe を確認できない場合

- `ptrace_scope` は変更しない
- 監視プロセスは追跡対象の祖先（subreaper）であるため、`ptrace_scope=1` の下でも通常の子孫の `/proc/PID/exe` を取得できる（U17。M0 で確認）。
  ただし dumpable でない子孫は、CAP_SYS_PTRACE がなければ祖先からも読めない（PR #13 の Muse 検証の認証ブローカー。8.9）
- `CAP_SYS_PTRACE` の追加、`ptrace_scope` の変更、Unity CLI の保護機能の無効化は行わない
- 監視プロセスが消失した後の `cleanup` で、スクリプトから `exe` を取得できない場合は、識別情報が揃わないため終了させずに報告する
- 別セッションのブローカーは root でも `exe` を取得できない場合がある（実測済み）。これらは追跡外であり、5.3 と同様に報告のみとする

### 8.8 追跡外のブローカーの報告と手動対応

各フェーズの終了時と `cleanup` の前後に、Unity CLI のブローカーに該当し得るプロセス（実行ファイルが確認できれば Unity CLI の実体パス、確認できなければプロセス名 `unity`）を列挙し、
追跡記録・開始前の記録と照合する。追跡外のものは次の情報だけを報告する（コマンドライン引数は出さない）。

- PID、プロセス名、実行ファイル（取得できた場合）、uid、起動時刻、開始前から存在したか、専用 D-Bus に接続しているか、SID
- 案内: 「復旧処理が起動したと確認できないため、自動では終了しません。不要であることを確認したうえで、`kill -TERM <PID>` で終了してください」

`run_pipeline.sh` は、実行ファイルとコマンドラインで確認できるブローカーを許可するため、追跡外のブローカーが残っていてもパイプラインは実行できる
（実行ファイルを確認できないブローカーは `run_pipeline.sh` でも停止対象になるため、その場合は手動対応が必要）。


### 8.9 exe を読めない子孫（PR #13 の Muse 検証への対応）

**実測**（Muse、コミット `577b789`）: activate の途中で `license activate`（PID 7751）の子として認証ブローカー（PID 7756、uid 0、comm `unity`、引数に `--internal-auth-broker-serve`）が起動した。
監視プロセス（PID 6434）の子孫として検出したが `/proc/PID/exe` が EACCES で、修正前の実装は `role=untrackable`・`identified=no`・`terminable=no`（note `exe unreadable`）として記録し、pidfd を取得しなかった。
cleanup は監視プロセス・D-Bus・キーリングを停止したが、ブローカーが残り 88（`cleanup_pending`）になった。cleanup の後も stat・status・comm・cmdline は読め、exe・cwd・root・environ は EACCES、
`pidfd_open` と pidfd による生存確認は成功した（ptrace_scope=1、CAP_SYS_PTRACE なし、NoNewPrivs=1、Seccomp=2）。

**原因**:
- 確認済み（開発環境で再現。開発環境のカーネルには Yama がない）: 読み手に CAP_SYS_PTRACE がなく、対象が dumpable でない（`PR_SET_DUMPABLE=0`）と、祖先（subreaper）からでも exe・cwd・root が EACCES になる。
  stat・status・cmdline は読め、pidfd の取得と SIGTERM の送信はできる
- 実装上の理由（Linux のソースによる。Muse では未確認）: `/proc` の読み取りは PTRACE_MODE_READ の確認を受け、dumpable でない対象には CAP_SYS_PTRACE が必要。Yama の ptrace_scope=1 は attach だけを制限し、この判定には関与しない
- 推測（未確認）: Unity CLI のブローカーが自ら dumpable でなくなる。開発環境では environ は読めたが、Muse では environ も EACCES だった（差異の理由は未確認）

**方針**: 所有関係・同一性の確認と exe による識別を分ける。exe を読めることを pidfd の取得の条件にしない。ただし exe を読めないことを理由に停止の条件を緩めない。
CAP_SYS_PTRACE の追加・ptrace_scope の変更・Unity CLI の保護機能の無効化・SIGKILL・`os.kill` へのフォールバックは行わない。

**分類**（追跡記録の `proc.N.owner`・`ident`・`exe_state`・`pidfd`・`stop` と `role`。それぞれ独立に記録する。inspect は `proc` 行の形式を変えず、別の `procinfo` 行で出す）:

| 項目 | 値と意味 |
| --- | --- |
| `owner` | `child`: 監視プロセスが起動した Unity CLI（未回収の直接の子のため PID の再利用がない）。`adopted`: 親が監視プロセス（subreaper として引き取った子。subreaper へ付け替えられるのは自身の子孫だけ）。`descendant`: 親をたどって監視プロセスに到達する。`unconfirmed`: 確認できない |
| `ident` | `ok`: PID・starttime・uid・boot_id（と ppid・sid・pgid）を読め、pidfd の取得の前後で一致。`partial`・`unreadable`: 一部・全部を読めない |
| `exe_state` | `ok`・`unreadable`（EACCES・EPERM）・`gone`・`invalid`・`error`・`unknown` |
| `pidfd` | `held`（監視プロセスが記録時から保持）・`released`・`none` |
| `role` | 実行ファイル・起動の文脈・引数 `--internal-auth-broker-serve` から決める。**役割と停止の順序にだけ使い、停止の許可には使わない** |
| `stop` | `supervisor_and_tracked`: exe を読める。監視プロセスの消失後も stop-tracked が exe を含めて再確認して停止できる（`terminable=yes`）。`supervisor_only`: exe を読めない。監視プロセスだけが停止できる（`terminable=no`）。`none`: 停止しない |

**記録の手順**（監視プロセス。exe を読めるプロセスも同じ所有の確認を通す）:
1. 識別情報を読む。exe は独立に読み、`exe_state` を得る
2. 監視プロセスの開始前に作られたもの、`exe_state` が `ok`・`unreadable` 以外のもの、exe を読めず uid・euid が監視プロセスと異なるものは、追跡不能として記録する
3. pidfd を取得し、取得後に読み直した PID・starttime・uid・boot_id が一致することを確認する（exe を読めるものは exe も一致。exe を読めないものは取得後も同じ理由で読めないこと）
4. 取得後に読んだ親子関係で所有を確認する（`owner_of`）。親が監視プロセスなら `child`・`adopted`。そうでなければ親をたどり、各祖先が「監視プロセスの開始後に作られ、かつ一つ前（子側）のプロセス以前に作られた」
   ことを確認して監視プロセスに到達すれば `descendant`（祖先の PID が再利用されていれば、その祖先は子より後に作られているため除外される）。深さは 64 まで
5. 最後に pidfd が終了していないことを確認する。終了していなければ、3〜4 で読んだ `/proc/PID` は pidfd のプロセスのもの（その間に PID は再利用されていない）
6. 3〜5 のどれかが成り立たない場合は、PID・starttime が同じ範囲で短い間隔で数回やり直し（exec の途中・親の終了の途中）、それでも成り立たなければ追跡不能として記録する。
   pidfd の取得前後で starttime が変わった（PID の再利用）場合は、そのプロセスは終了しているため記録しない（次の走査で新しいプロセスとして扱う）

記録の後に exe を読めなくなった場合（dumpable でなくなった）は、保持している pidfd が終了しておらず starttime が同じことを確認して `exe_state=unreadable` に変える（`stop=supervisor_only`）。最後に読めた exe は記録に残す。

**停止**（監視プロセスの生存中。停止の順序は 7.7 のまま: Unity CLI → ブローカー → その他 → キーリング → D-Bus。各段の後に走査し直す）:
- 記録時から保持している同じ pidfd を使う。停止の直前に PID・starttime・uid・boot_id を再確認し、exe を読めればそれも記録と比べる
- exe を読めない場合（記録時・記録後のどちらでも）: uid・euid が監視プロセスと同じで、所有関係（4）を改めて確認できた場合だけ送る。確認の後に pidfd が終了していないことを確かめ、その pidfd で SIGTERM を送る
- 送るのは SIGTERM だけ。猶予の間に終了しなければ `not_exited` として報告する（SIGKILL は送らない）

**監視プロセスの消失後**（stop-tracked）: exe を読めないプロセス（`stop=supervisor_only`）にはシグナルを送らない（結果 `exe_unreadable_no_signal`。cleanup は 88 で、手動での確認と `kill -TERM` を案内する）。
状態の確認（読み取りのみ）は PID・starttime・uid・boot_id で行う。旧形式の追跡記録（分類のキーがない）は `legacy` として読み、従来どおり `terminable` だけで判断する（後から停止を許可しない）。
分類のキーの一部だけがある記録・想定外の値は不正として扱い、`stop` が `supervisor_and_tracked` でない記録の `terminable=yes` は無視する。

**変えていないもの**: iso_refs・iso_unverified・socket_holders・stop-result の整合・`cleanup_pending` の判定、追跡記録の件数の上限、追跡外のブローカーの報告（8.8）。

**Muse での確認（2026-12-11、`1975c96`）**: 実際のブローカーが `owner=descendant`・`exe_state=unreadable`・`pidfd=held`・`stop=supervisor_only` として記録され、
`cleanup` で監視プロセスが同一性と所有関係を再確認してから、保持した pidfd で SIGTERM を送り、ブローカーは終了した（cleanup 0、残留なし。7.12）。原因が dumpable フラグであることは未確認のまま。

**残る制約**:
- 監視プロセスの消失後は、exe を読めないプロセスを自動では停止できない
- 祖先のたどりは原子的でない。starttime（クロック tick 単位）の比較と pidfd の生存確認で競合を除くが、同じ tick 内の PID の再利用は理論上区別できない（確認できない場合は追跡不能になる）
- exe を読めないプロセスの exec（実行ファイルの変化）は検出できない（同じ pidfd・starttime のプロセスとして扱う）
- 修正前に作った Muse のセッションの記録（ブローカーが `untrackable`）には適用しない。利用者が確認して終了させてから cleanup を再実行する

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
| 隔離ディレクトリ・監視プロセス・D-Bus・キーリング | 同じ boot_id の復旧セッションがあり、監視プロセスの識別情報が一致し、6.7 の再確認に合格すれば再利用。そうでなければ `cleanup` を案内して停止（自動で作り直さない） |
| login | `logged_in` 以降なら何もしない。`login_started` なら `login-wait` を案内 |
| login-wait | 結果ファイルが確定していれば同じ判定を返す |
| activate | `activated` 以降なら status の確認のみ |
| cleanup | 監視プロセス・追跡プロセスがなく、隔離ディレクトリもなければ何もしない |

### 10.2 多重起動防止

- `flock -n` によるロック: `/home/hatch/workspace/state/cc-muse/.restore.lock`（両スクリプトで共有）
- `restore_environment.sh` から `restore_unity_license.sh` を呼ぶ場合は、ロック用のファイル記述子を引き継ぎ、子側は「親がロックを保持している」ことを環境変数ではなく引数（内部用オプション）で受け取る。
  実装（STEP 9-3b-4）: 引数は `--lock-held-by-parent`（サブコマンドの前）。子は fd 8・9 がロックファイルと同じデバイス・inode を指すことと、同じオープンファイル記述への `flock -n` の成功を確認する（開き直さない・`flock -u` しない）。詳細は 5.8
- `run_pipeline.sh` のロック（`/home/hatch/workspace/logs/cc-muse/pipeline/.run_pipeline.lock`）も非ブロッキングで取得を試み、取得できなければ終了する（パイプラインの実行中に復旧しない）
- ロックは各呼び出しの間だけ保持する。セッション監視プロセスはロックのファイル記述子を引き継がない（`run_pipeline.sh` と同じく閉じてから起動する）
- 分割モードでは呼び出しの間にロックが解放されるため、復旧セッションが進行中（`current.state` の `phase` が `prepared`〜`activated`、または `cleanup_pending`）であること自体を排他の印とし、
  別の `prepare` は拒否する（終了コード 80）。同じセッションの次のフェーズだけを受け付ける
- 逆方向（復旧中・復旧セッションの進行中にパイプラインを実行しない）は、`run_pipeline.sh` への小さな追加変更として別 PR で行う（12 章）。
  実装（STEP 10-2）: `run_pipeline.sh` は事前確認で、復旧のロック（fd 8）→ パイプラインのロック（fd 9）の順に、復旧スクリプトと同じファイル・同じ順序で
  非ブロッキングに取得し、実行の終了まで両方を保持する。両方を取得した後に `current.state` を読み取りだけで確認し、同じ boot_id で途中の状態なら開始しない（12.1）。
  このため、パイプラインの実行中に `restore_environment.sh`・`restore_unity_license.sh` を起動すると、復旧のロックの取得で停止する（70・80。メッセージに `run_pipeline.sh` を含む）

### 10.3 中断時の後片付け

SIGINT・SIGTERM・ERR を受けた場合、各フェーズは次のとおり後片付けを行う。後片付けで識別できないものが残った場合は報告し、状態を `cleanup_pending` として `cleanup` の再実行を案内する。

| フェーズ | 中断時の動作 | 状態 |
| --- | --- | --- |
| `prepare`（監視プロセス起動前） | 作成した隔離ディレクトリを削除 | `aborted` |
| `prepare`（監視プロセス起動後） | 監視プロセスに停止を依頼（7.7 の手順）し、完了を確認できれば隔離ディレクトリを削除 | `aborted`（未完了なら `cleanup_pending`） |
| `prepare`（隔離の検証の失敗） | 6.8 と同じ | 同上 |
| `login`（URL 表示前） | 監視プロセスに CLI の停止を依頼し、CLI の終了と試行の完了を確認する | `prepared`（確認できなければ `login_started` のまま。結果不明） |
| `login --detach`（URL 表示後に終了した後） | 対象外（CLI と監視プロセスは意図的に動作を続ける） | `login_started` |
| `login-wait` | 何もしない（待機をやめるだけ。再実行で判定できる） | 変更なし |
| `activate` | 監視プロセスに実行中の `unity-cli` の停止（SIGTERM）を依頼する。有効化の成否は不明として `activate_state=unknown` を記録し、次回は `license status` を先に確認する | `logged_in` |
| `run` | 実行中のフェーズの中断処理の後、`cleanup` を行う | `aborted`・`cleaned`（`activate` 成功後）・`cleanup_pending` |
| `cleanup` | 中断した時点までの結果を記録。再実行で続きから行う | `cleanup_pending` |
| `verify` | Unity Editor のプロセスグループを停止（`run_pipeline.sh` と同じ） | `cleaned` |

監視プロセスは呼び出し元の中断の影響を受けない（`setsid` で独立したセッション）。監視プロセス自身が SIGTERM を受けた場合は、7.7 の停止処理を行ってから終了する。

### 10.4 タイムアウト

| 処理 | タイムアウト |
| --- | --- |
| `blender --version`、`unity-cli --version` | 60 秒 |
| `git ls-remote` | 60 秒 |
| ライセンス確認の Unity Editor 起動 | 600 秒 |
| apt ロック解放の待機（7.2.1） | 最大 30 分（通算）。30 秒間隔で確認。解放は 2 回連続で確認 |
| `apt-get update` / `install` | 各 900 秒（`DPkg::Lock::Timeout=120` を含む）。タイムアウト時は SIGTERM のみ |
| 監視プロセスの起動確認（`supervisor/self` の出現） | 10 秒 |
| D-Bus・キーリングの起動確認、隔離の検証 | 各 10 秒 |
| ユーザーの準備完了の待機（対話） | 30 分 |
| URL の出現（`login/url`） | 30 秒 |
| `auth login`（URL 発行から。監視プロセスが管理） | 330 秒 |
| `login-wait` の待機 | 期限（URL 発行 + 330 秒）+ 30 秒 |
| 監視プロセスの heartbeat の途絶 | 30 秒 |
| `license activate` / `license status` | 120 秒 / 60 秒 |
| 監視プロセスへの Unity CLI の依頼の応答（`supervisor/response`） | 15 秒 |
| SIGTERM 後の終了待ち | 15 秒 |
| 監視プロセスへの停止依頼の応答 | 60 秒（追跡プロセスの終了待ちを含む） |
| 監視プロセスの寿命の上限 | 3 時間 |

### 10.5 ログ

| 項目 | 内容 |
| --- | --- |
| 出力先 | `/home/hatch/workspace/logs/cc-muse/restore/<YYYYmmdd_HHMMSS>_<PID>/`（呼び出しごと） |
| ファイル | `restore.log`（全体）、`summary.txt`、`unity_license_probe.log`（Editor の `-logFile`）、`apt.log`、`unity_cli.log`（許可リストで絞った行のみ） |
| 出力しないもの | キーリングのパスワード、トークン、サインイン URL、Unity CLI の出力（許可リストの定型文以外）、`secret-tool lookup` の結果、コマンドライン引数（ブローカー判定時）、SSH 秘密鍵の内容、Git 設定の値（`user.*` 以外） |
| URL の一時保持 | 隔離ディレクトリ内の `login/url`（0600）に限る。表示直後・判定後・`cleanup` で削除する（7.4） |
| machine-id | ログ（`restore.log`・`summary.txt`）には SHA-256 の先頭 12 文字だけを出力する。全体（生値）は状態ファイル（`environment-status.tsv`・`machine-id-history.tsv`）にのみ記録し、状態ファイルの権限は 0600 とする。ドキュメントや PR 説明には実際の値を記載しない |
| 権限 | ログディレクトリ 0700、ファイル 0600 |
| シェルの設定 | `set -x` を使わない。秘密を扱う関数ではデバッグ出力を行わない |

### 10.6 状態の記録

| ファイル | 内容 |
| --- | --- |
| `/home/hatch/workspace/state/cc-muse/environment-status.tsv` | 最新の確認結果（時刻、boot_id、machine-id（生値）、各項目の結果、ライセンス判定、Unity 起動の時間・メモリ、ライセンス復旧の結果・復旧セッションの状態・子の終了コード（5.8））。権限は 0600 |
| `/home/hatch/workspace/state/cc-muse/machine-id-history.tsv` | 時刻、machine-id（生値）、boot_id、ライセンス判定（有効・無効・未確認・復旧中）、復旧の結果（`license_recovery` の値。5.8）。追記のみ。権限は 0600 |
| `/home/hatch/workspace/state/cc-muse/license-restore/current.state` | 復旧セッション: セッション ID、`phase`（7.1）、boot_id、隔離ディレクトリ、監視プロセスの識別情報、login の試行回数・発行時刻・期限、開始前から存在したプロセスの記録、直近の終了コード |
| `<隔離>/supervisor/self` | 監視プロセス自身の識別情報、セッション ID、boot_id（監視プロセスが書く） |
| `<隔離>/supervisor/tracked` | 監視プロセスが起動時から追跡したプロセスの識別情報（8.3・8.4） |
| `<隔離>/supervisor/login-result` | ログインの結果（7.4） |
| `<隔離>/supervisor/request`・`stop-result` | 監視プロセスへの依頼と、停止の結果 |
| `<隔離>/login/url`・`messages` | URL（表示直後に削除）、許可リストで絞った CLI の定型文（判定後に削除） |

**共通の扱い**

- 形式は `キー<TAB>値` の行とし、読み込みは `eval` を使わずに行ごとに解析する
- 書き込みは同じディレクトリの一時ファイルに書いて `fsync` した後、`rename` で原子的に置き換える。書き手は 1 ファイルにつき 1 者（スクリプトまたは監視プロセス）に限る
- ディレクトリ 0700、ファイル 0600。読む側は所有者・モードを確認する。Git 管理しない（リポジトリ外）
- すべてのファイルにセッション ID と boot_id を含め、読む側は状態ファイルと一致しない記録を使わない
- boot_id が現在と異なる `current.state` は「VM 交換・再起動前の記録」とみなし、プロセスに対する操作を一切行わない（記録を `history/` に移す）

**分割モードでの状態の引き継ぎ**

| 引き継ぐ情報 | 保持場所 | 次のフェーズでの確認 |
| --- | --- | --- |
| フェーズ・試行回数・期限 | `current.state` | フェーズの順序（7.1）、boot_id |
| 監視プロセスの識別情報 | `current.state`（`prepare` が起動時に記録）と `supervisor/self`（監視プロセスが記録） | 両者の一致と、8.5 の再確認（pidfd → starttime・uid・exe） |
| 隔離ディレクトリ | `current.state` | 目印のセッション ID・boot_id、6.7 の再確認 |
| 追跡プロセス | `supervisor/tracked` | セッション ID・boot_id、8.5 の再確認 |
| ログインの結果 | `supervisor/login-result` | セッション ID・boot_id・試行番号 |

監視プロセスの識別が一致しない、隔離の再確認に失敗した、などで引き継ぎが成立しない場合、そのフェーズは処理を行わずに停止する（隔離の失敗は 83、それ以外は 80。ログインの結果不明は 89）。

### 10.7 --check-only の動作

- 行うこと: 5.2 の全項目の確認、ライセンス確認（Unity Editor の起動。`--skip-unity` で省略可）、ログと状態の記録
- 行わないこと: パッケージの導入（`apt-get` を呼ばない）、監視プロセス・D-Bus・キーリングの作成、`unity-cli` の認証・有効化、プロセスの終了、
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
| 72 | ライセンス復旧の隔離環境（専用 D-Bus・一時キーリング・監視プロセス）の起動・検証の失敗（子の 82・83。STEP 9-3b-4 で割り当て。それまでは予約） |
| 73 | Blender・Unity Editor・判別できないプロセスが実行中 |
| 74 | ライセンス無効で、復旧を行わなかった（`--check-only`、`--license-mode none`） |
| 75 | ライセンス判定不能（タイムアウト、198 以外の失敗。復旧後の verify で判定できない場合を含む） |
| 76 | ライセンス復旧の失敗（`restore_unity_license.sh` の終了コードをサマリーと状態ファイルに記録し、次の手順を表示） |
| 77 | ライセンス復旧の準備完了（ユーザーの準備待ち。`--user-ready` を付けて再実行する） |
| 78 | ブラウザでのサインイン待ち（URL を表示した。サインイン後に再実行する。STEP 9-3b-4 で追加） |
| 79 | 復旧セッションの後片付けが必要・未完了（`cleanup_pending`。再実行で後片付けを再試行する。STEP 9-3b-4 で追加） |
| 130 / 143 | SIGINT / SIGTERM による中断 |

### 11.2 restore_unity_license.sh

| コード | 意味 |
| --- | --- |
| 0 | フェーズ成功（`login --detach` は URL を表示した時点で 0） |
| 2 | 引数が不正 |
| 80 | 前提・順序の不正（root でない、ロック、状態ファイルの不整合、フェーズの順序違反、boot_id 不一致、監視プロセスの識別不一致、`cleanup_pending` からの再開） |
| 81 | パッケージ導入の失敗・タイムアウト。理由（`apt_lock_timeout`・`apt_lock_contention`・`apt_failed`・`apt_timeout`・`dpkg_interrupted`・`packages_missing_after_install`）をログと状態ファイルに記録する（7.2.1） |
| 82 | D-Bus・キーリング・監視プロセスの起動失敗（`dbus-daemon`・`python3` がない、subreaper・pidfd が使えない場合を含む） |
| 83 | 隔離の検証の失敗（6.7 の I1〜I8。`secret-tool` による確認の失敗を含む）。Unity CLI は起動していない |
| 84 | ユーザーの準備未完了、URL が出力されない、サインインの失敗・タイムアウト・中止（いずれも CLI の終了を確認した場合）、試行回数超過 |
| 85 | `license activate` の失敗（有効化上限の可能性を含む）・タイムアウト。activate 中の監視プロセスの消失（`cleanup_pending`） |
| 86 | `license status` が Unity Personal / Assigned でない、または判定できない（成否不明の activate の後の確認を含む） |
| 87 | コールド状態での Unity Editor 起動確認でライセンス無効（198） |
| 90 | コールド状態での Unity Editor 起動確認で判定できない（タイムアウト・その他の失敗。STEP 9-3b-3 で追加。7.11） |
| 88 | 後片付けの未完了（識別できない・終了しないプロセス、削除できないディレクトリ） |
| 89 | ログインの結果不明（監視プロセスの消失、依頼への応答なし、結果ファイルの欠落・破損・不一致、heartbeat の途絶、SIGTERM 後も CLI が終了しない・停止依頼後に終了を確認できない）。消失以外は `login_started` のまま保持し、追加の login を拒否する |
| 130 / 143 | SIGINT / SIGTERM による中断 |

## 12. run_pipeline.sh との役割分担

| 観点 | restore_environment.sh | run_pipeline.sh |
| --- | --- | --- |
| 実行のタイミング | VM 交換後、またはパイプラインが 198・60 で止まったとき | 通常の作業時 |
| ライセンス確認 | 最小プロジェクトで確認し、無効なら復旧を案内・実行 | 検証用コピーで起動確認し、無効なら 198 で停止（復旧しない） |
| 環境の変更 | ライセンス復旧時のみ（パッケージ、一時的な D-Bus・キーリング） | なし（成果物・ログ・検証用コピーのみ） |
| プロセスの扱い | 監視プロセスが起動時から継続して追跡したものだけを、識別情報を再確認して SIGTERM | 自身が起動したプロセスグループのみ停止。ブローカー・Licensing Client は許可 |

- `run_pipeline.sh` は本設計では変更しない。実装段階で次の小さな変更を別 PR として提案する
  - 復旧のロックと復旧セッションの進行中の状態（10.2）を確認し、該当すれば事前確認で停止する（**STEP 10-2 で実装。12.1**）
  - プロセス判定関数を共通ライブラリに移す（動作は変えない）
  - `git fetch` で `GIT_SSH_COMMAND` が未設定の場合に `ssh -F /home/hatch/.ssh/config` を使う（`core.sshCommand` が除去された場合への備え。要検討）
- 推奨運用: VM 交換後は `restore_environment.sh --check-only` → 必要なら `restore_environment.sh`（または `restore_unity_license.sh` の各フェーズ）→ `run_pipeline.sh`

### 12.1 復旧とパイプラインの分離（B 方式。STEP 10-2）

復旧とパイプラインの実行は別のコマンドとし、`run_pipeline.sh` には環境の確認・復旧を組み込まない（B 方式）。

| 方式 | 内容 | 採否 |
| --- | --- | --- |
| A | `run_pipeline.sh` に環境確認・復旧を組み込む | 採用しない。ライセンス復旧はブラウザでの操作と分割実行が必要で、長いバッチの途中で人を待つことになる。fd 9 を保持したまま復旧を呼ぶとロックの取得順序（fd 8 → fd 9）が逆になる。パイプラインは環境を変更しないという原則（本章の表）に反する |
| B | `restore_environment.sh` で確認・復旧し、完了してから `run_pipeline.sh` を実行する | 採用。検証済みの復旧処理をそのまま使い、両者の間の空白は 10.2 の逆方向の排他で防ぐ |

推奨運用:

1. `scripts/restore_environment.sh --check-only` で環境を確認する（VM 交換後、パイプラインが 198・60 で止まったとき）
2. ライセンスの復旧が必要なら `scripts/restore_environment.sh --license-mode split`（Muse。各回の終了コードに従って再実行し、0 になるまで続ける）
3. 復旧の完了（終了コード 0）後に `scripts/run_pipeline.sh` を実行する

`run_pipeline.sh` の事前確認（ステップ 1）での判定:

| 確認 | 条件 | 結果 |
| --- | --- | --- |
| 復旧のロック（fd 8） | 取得できない（復旧スクリプトが実行中） | 60。復旧の終了を待ち、`--check-only` で確認してから再実行するよう案内 |
| パイプラインのロック（fd 9） | 取得できない（別の `run_pipeline.sh` が実行中） | 60（従来どおり。復旧の案内はしない） |
| ロックファイル・状態ディレクトリ | シンボリックリンク、状態ディレクトリの所有者が実行ユーザーでない・0700 にできない | 60。`--check-only` を案内 |
| `current.state` | ない | 通過 |
| 〃 | `verified`・`aborted`、または `cleaned` で `reason` が `verify_invalid`（verify で無効と判定済み） | 通過（終了した記録。後続の起動確認で無効なら 198） |
| 〃 | 同じ boot_id で `preparing`・`prepared`・`login_started`・`logged_in`・`activated`・`cleanup_pending`、または `cleaned`（verify が未実施・判定不能） | 60。新しいセッションを作らず、`--license-mode split` の再実行で続きから再開・完了するよう案内 |
| 〃 | boot_id が異なる途中の状態（VM 交換・再起動前の記録） | 通過。記録としてだけ扱い、状態ファイル・プロセスには何もしない（記録の移動は次の `prepare` が行う） |
| 〃 | 通常のファイルでない・シンボリックリンク・所有者が実行ユーザーでない・権限が 0600 でない・64 KiB 超・行やキーの形式が不正・キーの重複・`session_id`・`phase`・`boot_id` が不正、途中の状態で現在の boot_id を読めない | 60（安全側）。`--check-only` を案内。状態ファイルは削除・変更しない |

- 進行中の判定は `restore_environment.sh` の `lr_in_progress`、形式の検証は `restore_unity_license.sh` の `load_state` と同じ規則とする（判定に使わない `iso_dir`・監視プロセスの識別情報などの値までは検証しない）
- 状態ファイルは読み取りだけで、ロック・状態ファイルの書き手は従来どおり復旧スクリプトだけ（`run_pipeline.sh` が作成するのは、ない場合の状態ディレクトリ（0700）と復旧のロックファイル（0600）のみ）
- 両方のロックはスクリプトの終了まで保持し、正常終了・失敗・中断（130/143）の終了時に解放される。Blender・Unity・ZIP の子プロセスと `git fetch`・`git pull` には fd 8・9 を引き継がない
- 案内: 198 では `--check-only` と `--license-mode split` を、環境に関する 60（必要なコマンド・unity-run・Blender がない、実行中のプロセス、状態ファイルを検証できない）では `--check-only` を示す。Git（61）・検証用コピー（62）など、復旧スクリプトで解決しない問題には案内しない
- プロセス判定の共通化、タイムアウト・メモリ制限の追加は STEP 10-2 では行わない（STEP 10-1 の調査結果を参照）
- 検証: Claude Code の作業コンテナで、Unity・Blender のスタブによるテスト（`scripts/tests/test_run_pipeline_restore_lock.sh`、43 ケース）に成功。Muse 実機の検証は 12.2

### 12.2 Muse 実機検証（STEP 10-2、2026-12-11）

検証対象コミット `5d905f6a199921ab386e09d5b6f722adfff4375d`（PR #15）。全段階で合格した。

Muse 実機で検証済み:

| 段階 | 状況 | 結果 |
| --- | --- | --- |
| 第 2-A 段階 | VM 交換前（boot_id が異なる）の `verified` の記録があり、ライセンスが無効 | 記録を通過し、Unity の起動確認で終了コード 198。環境復旧の案内（`--check-only`・`--license-mode split`）を正常に表示。両方のロックの取得・解放に成功 |
| 第 2-B 段階 | 同じ boot_id で復旧セッションが `prepared` | 進行中のセッションを検出し、終了コード 60。Unity・Blender・WebGL の処理を開始せずに停止。復旧セッション（状態ファイル・プロセス）への影響なし |
| 第 2-C 段階 | Unity ライセンスを復旧（`verified`）した後 | 終了コード 0。Blender → Unity → WebGL → ZIP の生成に成功し、ZIP の整合性確認に成功。WebGL ビルド中の最小 MemAvailable は 117 MiB |
| 第 2-D 段階 | Unity ライセンスを復旧した後、パイプラインの実行中（Unity の起動確認中）に `restore_environment.sh --check-only` を実行 | パイプラインは実行中、復旧のロックとパイプラインのロックを保持していた。復旧側は終了コード 70 で即時停止し、パイプラインへの影響なし。パイプラインは終了コード 0（395 秒） |

第 2-D 段階の計測値:

| 項目 | 値 |
| --- | --- |
| パイプライン全体 | 終了コード 0、395 秒 |
| WebGL ビルド | 343 秒 |
| ピークメモリ（子プロセス込み） | 1,605 MiB |
| 最小 MemAvailable | 372 MiB |
| 最大スワップ使用量 | 481 MiB |
| ZIP | 4,011,909 bytes、17 ファイル、`testzip` 正常 |
| ZIP の SHA256 | `6f553edd4986dbbebbe4342e865933ca22883eade87ffaa7919bc854b850c7dc` |

- 12.1 の判定のうち、Muse で確認したのは次の 4 点。それ以外の判定（状態ファイルの破損・権限異常、他の途中の状態、`aborted` など）は作業コンテナのスタブテストでのみ確認している
  - boot_id が異なる `verified` の通過
  - 同じ boot_id の `prepared` での停止
  - 復旧のロックとパイプラインのロックの保持
  - パイプラインの実行中の `restore_environment.sh --check-only` の停止（70）
- WebGL ビルド中の最小 MemAvailable は 117 MiB（第 2-C 段階）まで下がった

未検証（Muse）:

- Muse でのスタブテスト（`test_run_pipeline_restore_lock.sh` の 43 ケース。Claude Code の作業コンテナでのみ成功）
- Muse での `shellcheck`（Muse に未導入）
- 実際の Ctrl+C による中断
- VM 交換によるパイプライン実行途中の中断
- 異常系での成果物の入れ替え・復元
- 長時間ハングした場合のタイムアウト（未実装）

### 12.3 実行履歴・中断の検知・ログの権限（STEP 10-3a）

STEP 10-3 の詳細設計の最初の PR。タイムアウト・メモリ制御は変更しない。形式・運用の詳細は README「実行履歴と中断の検知」。

- 置き場所: 復旧と同じ状態ディレクトリ（`/home/hatch/workspace/state/cc-muse`、0700、所有者を確認）に
  `pipeline-history.tsv`（0600、追記のみ）と `pipeline-current.state`（0600）を置く。書き手は `run_pipeline.sh` だけ
- 順序: 復旧のロック → パイプラインのロック → 復旧セッションの確認（12.1）→ **前回の実行の確認** → **状態ファイルの作成 → 履歴の `start`**
  → 各ステップ（開始時に状態ファイルを置き換え）→ 終了処理で **履歴の `end` → 状態ファイルの削除**
  - 状態ファイルを先に作るため、`start` の記録の前に停止した場合は「`start` のない状態ファイル」が残り、次回は不一致として停止する（安全側）
  - `start` を書けない場合は、作成した直後の状態ファイルを片付けて 60 で停止する
  - `end` を書けない場合は終了コードを変えず、状態ファイルに `phase=finished` と終了コードを残す（次回は不一致として停止し、確認を求める）
- 原子的な更新: 同じディレクトリの一時ファイル（0600）に全項目を書き、`sync` の後に `mv -T` で置き換える。失敗時は一時ファイルを削除し、前の内容を残す
- 未完了の実行の判定（ロックの保持中、読み取りのみで検証してから）:
  - 前回の boot_id ≠ 現在 → `vm_swap_or_reboot`
  - 同じ boot_id で、PID がない、または starttime が異なる（再利用）→ `abnormal_exit`
  - 同じ PID・starttime のプロセスが存在する → 60（終了していない可能性。シグナルは送らない）
  - `interrupted` は同じ `run_id` に 1 件だけ記録し、記録の後でだけ状態ファイルを削除する
  - ロックを取得できたことだけで前回の終了を断定しない。不正な状態ファイル・履歴は削除・上書きせず 60 で停止する
- ログの権限: 実行ごとのディレクトリを `mkdir -m 0700` で作り、親が setgid の場合に引き継ぐ setgid ビットも外す（`chmod 00700`。新規のディレクトリのみ）。
  `pipeline.log`・`summary.txt`・`*.stdout.log` は 0600 で作る。Unity・Blender が作るログはディレクトリの権限で保護する（umask を全体に設定すると成果物の権限も変わるため、設定しない）。
  既存の親ディレクトリ（Muse では 2770）は、利用中のグループ運用を壊さないよう変更しない。親がシンボリックリンク・所有者が実行ユーザーでない場合は 60。親に other の権限がある場合は変更せず警告のみ（実行ごとのディレクトリが 0700 のため）
- 履歴の検証: 読み取り（前回の実行の確認）・追記（start・interrupted・end）の前に、見出し行と全レコードを検証する。
  列数・version・event・run_id・boot_id・必須の列・exit_code などの形式、同じ run_id の start・end・interrupted の重複、
  end と interrupted の併存、start のない end・interrupted、start と異なる boot_id を不正とし、60 で停止する（自動修復・削除・上書きはしない）。
  end の追記の直前に不正になっていた場合は追記せず、end を書けなかった場合と同じく状態ファイルに finished を残す。
  start だけの実行（状態ファイルを手動で移した場合）は許容する。正確さを優先して毎回全体を走査する（容量が小さいため）
- 履歴の読み取りの失敗と内容の不正の区別（診断）: 見出し行は 1 つの記述子で開いて読み、開けない・読み取りエラー・シグナルによる中断（読み取りの失敗）と、
  空・改行のない見出し行・内容の不一致（内容の不正。長さ・最初に異なる位置・CR・BOM の有無だけを示す）を区別する。`tail`・`tr`・`awk` の失敗も
  読み取りの失敗として扱い、通過させない（以前は、読み取りに失敗すると「改行で終わる」「制御文字なし」とみなし得た）。
  `validate_history` は内容の不正で 1、読み取りの失敗で 2 を返し、開始時は「読み取れません」と「内容が不正です」、end の記録の失敗の理由は
  `validate_history（読み取りの失敗）:` と `validate_history:` で区別する。自動の再試行・検証の条件の緩和・履歴の形式の変更はしない。
  Muse の実行（run_id `20261212_164427_11916`）で、内容が正しい履歴に対して「見出し行が想定と異なります」と記録された事例の調査で、
  読み取りの失敗と見出しの不一致を区別できなかったことによる
- 実行履歴の自動削除・ローテーションは行わない（1 実行あたり 2 行、数百バイト）
- 検証（開発コンテナ）: スタブによるテスト（`scripts/tests/test_run_pipeline_history.sh`、59 ケース）がすべて成功
- 検証（Muse 実機、コミット `00260b2`）: **主要な実機検証は合格**。2026-12-11 に異常終了（ライセンス無効 74 → 198）、2026-12-12 に正常終了（0、318 秒、WebGL ビルド 267 秒）で、
  履歴の `start`・`end` 各 1 件（全レコード 16 列、0600）、`end` の結果・終了コード・WebGL のメモリ・ZIP の SHA256 の記録、状態ファイルの削除、
  ロックの解放、既存の親ディレクトリ 2770 と既存のログを変更しないこと、新しいログディレクトリ 0700・`pipeline.log`・`summary.txt` 0600 を確認した。
  Unity の `-logFile` は 0660 で作られるが、0700 のディレクトリで保護されている。詳細は README「Muse での検証結果（STEP 10-3a）」
- `summary.txt` と履歴のメモリ値は 1 MiB 異なる（例: ピーク 1,642 / 1,641 MiB）。同じ KiB の測定値を、`summary.txt` は四捨五入（`printf "%.0f"`）、
  履歴は切り捨て（整数除算）で MiB に換算しているため、端数が 0.5 MiB 以上なら 1 MiB 異なる。元の KiB の値は記録していないため断定はしていない
- **Muse 実機で未検証**: VM 交換後の未完了の実行の検知、同じ boot での異常終了の検知、実際の SIGINT・SIGTERM 時の履歴の記録、
  不正な履歴・状態ファイルの拒否、run_id の重複の拒否（いずれもスタブでのみ確認）

### 12.4 処理ごとのタイムアウト（STEP 10-3b）

STEP 10-3 の詳細設計の 2 番目の PR。詳細は README「タイムアウト（STEP 10-3b）」。

- 上限（秒、環境変数で上書き）: Unity 起動確認 900（`CC_MUSE_TIMEOUT_UNITY_STARTUP_SEC`）、Blender 600（`CC_MUSE_TIMEOUT_BLENDER_SEC`）、
  Unity シーン生成 900（`CC_MUSE_TIMEOUT_UNITY_SCENE_SEC`）、WebGL ビルド 3600（`CC_MUSE_TIMEOUT_WEBGL_SEC`）、ZIP 作成 300（`CC_MUSE_TIMEOUT_ZIP_SEC`）。
  Muse の実測（WebGL ビルド 267〜343 秒、Unity 起動 27〜31 秒、Blender 4〜5 秒）に対して十分な余裕を持たせた値
- 値は 1〜604800 の整数のみ。不正な値は事前確認（ロックの取得前）で 60
- 判定は `run_monitored` の既存の監視ループ（1 秒間隔）に追加した。経過時間が上限に達しても終了していなければタイムアウトとし、
  終了コード・ライセンスエラーの検知より優先して 67（`EXIT_TIMEOUT`）で終了する
- 停止は既存の `stop_child`・`stop_group`（自分が起動したプロセスグループだけ、SIGTERM → 15 秒後に SIGKILL）。停止の結果は `STOP_RESULT`・`STOP_REMAINING`
- 停止対象の同一性（レビュー対応）: 従来の `stop_child` は、グループの停止後に `kill -TERM pid; sleep 1; kill -KILL pid` を確認なしで送っていた。
  bash は終了した子プロセスを SIGCHLD で回収するため、この間に PID が再利用されると無関係のプロセスに送る可能性があった。`is_safe_pgid` も数値の確認だけだった。修正後:
  - 起動時に親（`$$`）・PGID・SID を確認して starttime を記録（`confirm_child`）。起動直後に中断された場合も、bash が回収していない子プロセスに限り停止時に確認する
  - リーダーへの直接の送信は、`jobs -r` で未回収（PID は再利用されない）かつ starttime・親が一致する場合だけ。SIGTERM 後に終了を確認できれば SIGKILL を送らない
  - グループへの送信は、メンバーのうち少なくとも 1 つがリーダーまたは監視中に記録したメンバー（PID・starttime・所有者が一致）の場合だけ（`verify_group`）。
    メンバーが残っている間は PGID の番号は再利用されないため、記録済みのメンバーが残っていれば同じグループである。SIGKILL の前にも再確認する
  - 確認できない場合はシグナルを送らず、「停止未完了」と残っているプロセスを記録する（タイムアウトは 67 のまま。リーダー終了後の残留は記録して続行）
  - 保証できない条件: 識別情報を読めない、記録後に起動したメンバーだけが残る、確認から送信までの間にメンバーが全滅して番号が再利用される（理論上のみ）。
    pidfd によるプロセスグループへの送信（`PIDFD_SIGNAL_PROCESS_GROUP`）は Linux 6.9 以降が必要で、Muse のカーネルでの可否を確認していないため採用しない
- 履歴: 通常の終了として `end`（failure・67・ステップ）を記録し、状態ファイルを削除する（12.3 の形式・検証規則は変更なし）。
  SIGINT・SIGTERM（interrupted）や、VM 交換・SIGKILL による突然の終了（次回の実行が interrupted を記録）とは区別できる
- 診断（レビュー対応）: 停止の結果（`STOP_RESULT`・`STOP_REMAINING`）、停止を拒否した場合の識別情報（記録と現在の PID・親・PGID・SID・状態・starttime・UID）、
  履歴に記録できなかった場合の失敗した確認と理由をログに出す（判定・シグナルの送信には影響しない。コマンドライン引数・履歴の内容は出さない）。
  終了済みで未回収のリーダー（starttime・親が一致するゾンビ）や確認中に回収されたリーダーは、残留として扱わない（シグナルは送らない。送信の条件は変更なし）
- 検証（Muse 実機、2026-12-12、コミット `72f9fc3`）: **主要な正常系の実機検証は合格**。
  - 第 1 段階（不正値の拒否）: `CC_MUSE_TIMEOUT_ZIP_SEC=0` で終了コード 60、事前確認で 0 秒で停止。Blender・Unity・WebGL ビルドは未起動、
    履歴は変更なし、`pipeline-current.state` は未作成、既存の ZIP は変更なし、両方のロックを解放、残留プロセスなし
  - 第 2 段階（正常系の回帰）: 既定のタイムアウトで終了コード 0、全体 322 秒（Unity 起動確認 26 秒・Blender 5 秒・シーン生成 10 秒・WebGL ビルド 278 秒・ZIP 1 秒）。
    タイムアウト（67）の誤検知・タイムアウトによる停止はなし。履歴は `start`・`end` 各 1 件（16 列、success・0、ZIP の SHA256・WebGL のメモリ値を記録）、
    状態ファイルは削除、両方のロックを解放、残留プロセスなし、boot_id は不変。詳細は README「Muse での検証結果（STEP 10-3b）」
- 検証（開発コンテナ・GitHub Actions）: `scripts/tests/test_run_pipeline_timeout.sh`（28 ケース）。PID・PGID の再利用・識別情報を読めない場合は、テスト用の失敗点で模擬した。
  GitHub Actions（run 48920880840）で `test_restore_unity_license.sh` 108/108・`test_restore_integration.sh` 23/23・`test_m0_isolation_check.sh` 26/26・ShellCheck 成功
- **Muse 実機で未検証**（強制タイムアウトの実機検証は未実施）: Unity・Blender・ZIP 作成の強制タイムアウト、終了コード 67 とプロセスの停止、
  実際の Unity の SIGTERM・SIGKILL に対する挙動、PID・PGID の再利用が実際に起きた場合の停止の拒否
- 既知の制約: 開発コンテナの ZIP 作成のタイムアウトのスタブテストで、end の記録の失敗と残留が間欠的に 2 回発生した。根本原因は未特定。
  診断ログを追加したため、再発時に調査する

### 12.5 Blender 成果物の保護（STEP 10-3c）

詳細は README「Blender 成果物の保護（STEP 10-3c）」。Blender の生成が失敗・タイムアウト・中断しても、既存の正常な成果物（`sample_house.blend`・`.fbx`・`.png`）を変更しない。

- 一時生成: 出力先と同じ親ディレクトリに実行ごとの一時領域 `.<出力先名>.staging.<実行 ID>`（0700、目印 `.cc-muse-blender-generation` に実行 ID）を作り、
  `run_blender_sample.sh --output-dir` をそこに向ける。一時領域が出力先と同じファイルシステムにない場合は公開しない
- 検証: 3 ファイルの存在・通常のファイル（シンボリックリンク・非通常ファイルは不可）・サイズ・更新時刻（今回の Blender の開始以降）・所有者・リンク数 1、
  一時領域に 3 ファイルと目印以外がないこと。FBX は 64、それ以外は 63。検証がすべて成功するまで既存の成果物は変更しない
- 公開: 3 ファイル・目印（実行 ID・SHA256）・一時領域を `fsync` してから、出力先ディレクトリと一時領域を `renameat2(RENAME_EXCHANGE)` で原子的に入れ替える。
  出力先は通常のディレクトリのままで、パスは変わらない。以前の成果物は `.<出力先名>.generations/<実行 ID または legacy-日時>` に移して保持する。
  出力先がない場合は `RENAME_NOREPLACE`。どちらも使えない場合は公開せずに失敗し（63）、既存の成果物を維持する
  （存在を確認してから `rename` する方法・2 回の `rename` は、上書きや出力先の欠落が起き得るため使わない）
- 公開の確定点: `renameat2` の成功。確定前の失敗（予期しない例外を含む）は「既存の成果物は変更していない」、確定後の失敗（`fsync`・公開後の確認）は
  「公開は確定済み（出力先は今回の世代に更新済み）」と報告する（63、Unity は実行しない）。確定したかは、公開処理の記録と出力先の目印の実行 ID で判定し、
  確定後は一時領域のパス（入れ替え後は以前の成果物）を削除しない。以前の成果物を置き場へ移せない場合は警告して続行し、一時領域のパスに残す
- Unity: シーン生成の直前に、出力先の目印の実行 ID と FBX の SHA256 が今回検証・公開したものと一致することを確認する（不一致は 64、Unity は実行しない）
- 後片付け: 今回の一時領域のうち、目印の実行 ID が今回のものだけを削除する（入れ替え後に以前の成果物が入った一時領域は削除しない）。
  強制終了で残った一時領域は次回の事前確認で警告するだけで、自動では削除しない
- 以前の世代: 自動では削除しない（目印のない既存の成果物 `legacy-*` を含め、すべて保持する）。公開のたびに 1 世代ずつ増えるため、不要な世代は手動で削除する。
  レビューで、検証の後に削除する方式は、検証と削除の間に想定外の変更があると、検証済みの世代のファイルを削除した後で中断し得る（完全な世代を失い得る）と指摘されたため、
  STEP 10-3c では自動の整理を行わない。保持数の上限の管理は、ログ・成果物の保持の管理として STEP 10-3e で設計する
- 移行: 既存の通常のディレクトリは最初の公開で入れ替わり、`legacy-<日時>` として内容・権限を変えずに保持される（移行作業は不要）。
  出力先・以前の世代の置き場がシンボリックリンクの場合は、事前確認（ロックの取得前）で 60 で停止し、何も変更しない
- 方式の比較: 世代別ディレクトリとシンボリックリンクの原子的な切り替えは、既存の通常のディレクトリをシンボリックリンクに原子的に置き換えられない（移行中にパスが存在しない）こと、
  成果物のパスにシンボリックリンクを持ち込むことから採用しない。3 ファイルを個別に `mv` する方式は、途中の失敗で世代が混在するため採用しない
- 停止処理の修正（STEP 10-3b の不具合）: 起動の直後（リーダーの識別情報だけを記録し、`setsid` によるグループの確定を待っている間）に SIGINT・SIGTERM を受けると、
  `stop_child` がグループを確認せずにリーダーだけを停止し、Blender などの子プロセスが残ることがあった（スタブのテストで間欠的に発生し、テスト用の失敗点で確実に再現した）。
  停止時にグループが未確定なら `confirm_child` で再確認するようにした（変更は再確認の条件 1 か所。同一性の確認の条件は変更なし）。
  テスト用の失敗点で、起動直後の SIGTERM で子孫までグループごと停止すること、同一性を確認できない場合（識別情報を読めない・PID の再利用）はシグナルを送らないことを確認した
- 検証: 開発コンテナのスタブによるテスト（`scripts/tests/test_run_pipeline_blender_publish.sh`）のみ。**Muse 実機では未検証**

### 12.6 メモリの診断（STEP 10-3d）

詳細は README「メモリの診断（STEP 10-3d）」。メモリ不足の兆候を記録する診断機能で、パイプラインの動作（停止の条件・タイムアウト 67・終了コード・履歴と状態ファイルの形式・Blender・Unity・ZIP の生成と公開）は変えない。

- 計測: `run_monitored` の 1 秒間隔のサンプリングに相乗りする。従来のピーク RSS・最小 MemAvailable・最大スワップは維持し、`/proc/meminfo` の読み取りを awk からシェルの組み込みの読み取りに変更（値は同じ）。
  PSI（`/proc/pressure/memory`）、cgroup v2（`/proc/self/cgroup` の `0::` の行のパスの `memory.current`・`memory.peak`・`memory.max`・`memory.swap.current`・`memory.events`）、
  `/proc/vmstat` の `oom_kill` を、読める場合だけ記録する。追加の読み取りはすべて組み込みの `read` で行い、1 秒ごとのプロセスの起動を増やさない
- 取得元の判定: 事前確認で 1 回だけ行い、取得できない取得元は以降読まない（「取得できません（理由）」を記録して続行）。実行中の不正な値は使わず、ステップごとに 1 回だけ警告する。
  末尾の改行がない最終行も読む。テストでは `CC_MUSE_PIPELINE_TEST_ROOT` の下の擬似のファイルを使う（`/proc/meminfo` は擬似のファイルがある場合だけ）
- 警告: MemAvailable < 256 MiB、スワップのステップ内の増加 ≥ 256 MiB、PSI some avg10 ≥ 10%、cgroup の `memory.events` の `max`・`oom_kill` の増加。
  種類ごとに、成立時に 1 回、継続中は 60 秒に 1 回まで（`CC_MUSE_MEM_WARN_REPEAT_SEC`）、解消時に 1 回。閾値は環境変数で変更でき、0 で無効、不正な値は既定値
- 解消の判定（PR #20 のレビューで修正）: 判定は「成り立つ」「正常な値で成り立たない」「値が不明（読めない・不正）」の 3 状態。不明な間は保留し（発生中の警告を解消とせず、新しい警告も出さない）、
  解消は正常な値で条件が成り立たない場合だけ記録する。cgroup のファイルが実行中に読めなくなった場合は「値が不正」と分けて「読めません（削除・移動の可能性）」と報告する
- OOM の診断: 異常終了（タイムアウト・中断を除く）の場合だけ。`/proc/vmstat`・cgroup の `oom_kill` がステップ内で増えていれば「OOM の疑い（断定ではない）」。
  137 で記録が増えていなければ「OOM 以外の SIGKILL の可能性」、記録を読めなければ「判断できない」。137 だけでは断定しない。`/proc/vmstat` はシステム全体の値のため、他のプロセスの OOM でも増える
- 記録: `pipeline.log`（警告・解消・ステップの終了時の KiB の値・PSI の最大・cgroup の要約・警告の回数・診断）、`summary.txt` の備考、`memory-samples.tsv`（ログディレクトリ、0600、1 秒ごと）
- 丸め: ログ・`summary.txt` は四捨五入（整数演算 `(KiB + 512) / 1024`。従来の awk `%.0f` の偶数丸めを解消）、履歴は従来どおり切り捨て。差は最大 1 MiB で、正確な値は `計測値（KiB）`
- 検証（開発コンテナ・GitHub Actions）: スタブと擬似の `/proc`・`/sys/fs/cgroup` によるテスト（`scripts/tests/test_run_pipeline_memory.sh`、20 ケース）
- Muse 実機での検証（PR #20 のコミット `240c77a`）: **主要な正常系は合格**
  - 実行条件: ライセンスの復旧の後に、既定の設定・`--skip-fetch` で 1 回実行した
  - 結果: 終了コード 0、全体 324 秒、WebGL ビルド 277 秒。WebGL のピーク RSS は 1,468 MiB、最小 MemAvailable は 239 MiB、最大スワップは 495 MiB
  - PSI: 取得できた。some avg10 の最大は 3.35%、full avg10 の最大は 3.17%
  - cgroup v2: メモリのコントローラーが無効のため「取得できません」と記録し、処理を継続した。`/proc/vmstat` の `oom_kill` は 0
  - 警告: 「MemAvailable が 256 MiB 未満」が WebGL ビルド中に 3 回出て、それぞれ数秒で解消した（抑制は 0 回）
  - `memory-samples.tsv`: 0600、276 サンプル
  - 履歴・状態・ロック・成果物: 正常（詳細は README）
- 実機で未確認の項目: PSI の 10% の警告、条件が続く間の 60 秒ごとの再通知、スワップの増加の警告、cgroup v2 の統計と警告、OOM の疑いの診断、値を読めない場合の保留、タイムアウト・中断時の動作。これらはスタブでのみ確認している

### 12.7 ZIP の永続化とバックアップ（STEP 10-3e-1）

詳細は README「ZIP の永続化とバックアップ（STEP 10-3e-1）」。STEP 10-3e は次の 3 段階に分ける（10-3e-2・10-3e-3 は別途）。

| 段階 | 内容 |
| --- | --- |
| 10-3e-1 | ZIP の永続化・バックアップ（本節） |
| 10-3e-2 | ログ・Blender の旧世代・残った一時ファイルの保持管理の report・dry-run（削除・移動はしない） |
| 10-3e-3 | 削除機能の安全性の再設計（実装は別途判断） |

- 作成（`ZIP_PY`、タイムアウトの監視下）: 実行ごとの一時 ZIP を `O_EXCL`・`O_NOFOLLOW` で作り、正常に close した後に開き直して（inode を照合）fsync し、読み直して検証・SHA256 を計算する。
  タイムアウト・中断はこの段階でしか起きないため、必ず公開の確定前になる（タイムアウト 67 の仕様は変更なし）
- 公開（`ZIP_PUBLISH_PY`、監視の外、SIGINT・SIGTERM を無視）: 一時 ZIP の再確認 → 既存の ZIP を開いて同一性を確認し、そのファイル記述子で fsync・
  `linkat("/proc/self/fd/N", AT_SYMLINK_FOLLOW)` でバックアップを作り、`.previous` と `RENAME_EXCHANGE`（ない場合は `RENAME_NOREPLACE`）・親ディレクトリの fsync
  （**失敗したら公開しない**）→ `RENAME_EXCHANGE`（既存あり）または link（既存なし）による公開（確定点）→ 入れ替えで出てきたものの確認・親ディレクトリの fsync・公開後の照合
- 上書きしない設計（PR #21 のレビューで修正）: 確認（lstat）と rename の間に外部で置き換えられると、確認していないファイルを上書きし得るため、上書きを伴う rename を使わない。
  入れ替えで出てきたものは、確認したもの（dev・inode・所有者・通常のファイル）と一致し、データがほかの名前に残る場合だけ名前を削除する。一致しなければ残して 66（確定後の異常）。
  限界: 確認と unlink の間の置き換え（今回の一時的な名前に限る）と、inode の再利用は区別できない（README「外部からの置き換え（競合）に対する保証の範囲」）
- 終了コード: 0 公開 / 2・3 確定前の失敗（既存の ZIP は変更なし）/ 5 確定後の失敗（今回の ZIP に更新済み）。パイプラインはいずれも 66
- 確定の判定: 確定の記録（`published`）があるか、出力先の inode が一時 ZIP の inode と同じ。中断で出力を解析できなかった場合も `on_exit` で判定してサマリーに記録する
- 後片付け: 一時 ZIP は、公開の確定前で、名前が今回の実行のもので、通常のファイルで、dev・inode・所有者が作成時と一致し、リンク数 1 の場合だけ削除する。
  識別情報が不明（作成・記録の前に終了した、ログを読めない）・不一致・確定後は削除せずに警告する（保全を優先する）。バックアップの一時ファイルはシェルでは削除しない（報告のみ）。
  以前の実行の一時ファイルは削除しない（報告のみ）
- 履歴の `zip_sha256`: 公開が確定した場合に記録する（確定後の失敗・中断でも、出力先の ZIP の値）
- 検証（開発コンテナ・GitHub Actions、スタブ）: `scripts/tests/test_run_pipeline_zip_persist.sh`（28 ケース）。異常系・競合・中断はスタブでのみ確認している
- Muse 実機での検証（PR #21 のコミット `8b73727`、RUN_ID `20261213_103123_8246`）: **正常系は合格**
  - 実行条件: VM 交換 2 回によるライセンスの失効を復旧した後、`--skip-fetch` で 1 回実行した
  - 結果: 終了コード 0、全体 317 秒、WebGL ビルド 266 秒
  - バックアップ: `.previous` は実行前の ZIP と同じ dev・inode（96・151626）、同じ SHA256 で、以前の ZIP の実体が保全されている
  - 公開: 方式は `exchange`。公開した ZIP（4,011,908 バイト、inode 154117）は testzip 正常で、SHA256 は `zip_publish.log`・履歴と一致した
  - 後片付け: 一時ファイルの残りなし。履歴・状態・ロック・Blender は正常（詳細は README）
- 直接観測と推定の区別: `zip: fsync OK` は直接観測した。親ディレクトリの fsync は専用のログ行がないため、正常終了（失敗すれば 66）から成功を推定できる範囲にとどまる
- 実機で未確認の項目: 電源断・VM 交換・SIGKILL・SIGTERM・タイムアウト、確定前・確定後の失敗、識別情報が不明・不一致の場合の後片付け、外部からの置き換え、初回の公開（link）、既存の `.previous` との `RENAME_EXCHANGE`（以前の版は `.previous` を作らないため、今回は `RENAME_NOREPLACE` の経路と推定）

### 12.8 ログ・成果物の保持管理の report・dry-run（STEP 10-3e-2）

詳細（使い方・保持の条件・出力形式）は README「ログ・成果物の保持管理（scripts/prune_outputs.sh）」。

- 構成: `scripts/prune_outputs.sh` が入口です。引数を検証し、`python3 -I -B` で `scripts/lib/retention.py` を実行します。判定と表示は `retention.py` が行います（標準ライブラリのみ。Muse の Python 3.12 で動く構文）
- 読み取り専用:
  - 作成・書き込み・削除・rename・unlink・rmtree をしない。シンボリックリンクは辿らない（`lstat`・`scandir`・`O_NOFOLLOW`）
  - ロックは取得しない。共有ロックでも、同時に起動したパイプラインが待たずにロックを取得できず 60 で終了しうるため
  - `--apply`・自動の回収（adopt）・`retention-journal.tsv` はない
  - 限界: 読み取りにより atime は更新され得る（`relatime` などのマウントの設定による。`O_NOATIME` は使わない）。ロックを取らないため、パイプラインの実行中は読み取りの間の一貫性（スナップショット）を保証しない
- 対象: `/home/hatch/workspace` の下の固定のパス（テスト用のルートの指定時だけその下）。外部から任意のディレクトリを指定できない
- 判定:
  - ログ: 保護の条件（最新 20 件、24 時間未満、未来、最新の success・failure・interrupted、start のみ、状態ファイルの参照、`.cc-muse-keep`、想定外の構成）に 1 つも当てはまらない場合だけ候補にする。期間は success 30 日・失敗系 90 日・履歴なし 30 日
  - Blender: 有効な管理世代（目印・SHA256・3 ファイルのみ）を created_at の新しい順に並べ、直前 2 世代・最新 5 世代・14 日未満を保護する。legacy・目印の不整合などは常に保護する
  - 残留一時ファイル: 報告のみ
  - 常時保護: 状態ディレクトリの全体、復旧のログ、公開中の成果物、ZIP とバックアップ、WebGLBuilder の作業用ディレクトリ
- 判定不能: 次の場合は、すべてのログを `undetermined` として候補にしない（保護側）
  - 履歴を読めない、形式が不正（`validate_history` と同じ規則）
  - 状態ファイルを解釈できない
  - 履歴・状態ファイルの `log_dir` が実行 ID と対応しない（PR #22 のレビューで追加）。固定のログの親の直接の子で、名前が run_id と一致し、`.`・`..`・空の要素・末尾の `/` がなく、同じ run_id の記録で同じであることを文字列で検証する
    - 別の実行のログ・親の外・シンボリックリンクを経由したパスを参照する記録があると、名前による対応付けでは参照先の実際のディレクトリを誤分類し得るため
- 保持の値は暫定です。Muse の容量の実測（`--report`）の後に確定します
- 検証: 開発コンテナ・GitHub Actions のテスト（`scripts/tests/test_prune_outputs.sh`）のみ。**Muse 実機では未実行**

### 12.9 ログ・成果物の自動削除と残留ファイルの回収（--apply。STEP 10-3e-3）

詳細（手順・条件・残るリスク）は README「--apply（STEP 10-3e-3）」。

- 開発体制: 共通 API（`scripts/lib/retention_ops.py`）を先に確定し、判定の担当モジュールを 4 つの作業ツリー・ブランチで並列に開発した。

  | 担当 | モジュール | 判定の対象 |
  | --- | --- | --- |
  | A | `retention_logs` | ログ |
  | B | `retention_generations` | Blender の旧世代 |
  | C | `retention_ziptmp` | 残留一時 ZIP |
  | D | `retention_staging` | staging の回収 |

  統合（`retention_apply`・`retention.py`・`prune_outputs.sh`）は別に実装した。各担当モジュールは次の 2 つを公開する。
  - `plan(ctx)`: 読み取りのみで、操作の一覧を返す
  - `recheck(ctx, action, parent_fd)`: ロックの保持中、操作の直前に判定の全体をやり直す

  変更を伴う操作（rename・削除）は `retention_apply` だけが行う
- 実行の流れ: 両方のロック → 前提（状態ファイル・ライセンスの復旧・ジャーナル）→ 中断からの復旧（ジャーナルとごみ箱の照合）→ 計画 → 1 件ごとの処理（下記）
  1. recheck
  2. 中身の一覧の再取得
  3. ジャーナル `planned`
  4. `renameat2(RENAME_NOREPLACE)`（ごみ箱・generations）
  5. fsync
  6. 移動後の同一性・中身の照合（不一致は元に戻す）
  7. ジャーナル `trashed`・`adopted`
  8. fd 基準の削除
  9. ジャーナル `deleted`
- ごみ箱: 対象と同じ親ディレクトリの `.cc-muse-trash/`（0700）。ログの親、generations、ZIP のディレクトリにある。rename が同じファイルシステムの中で完結する。report・dry-run は常時保護として報告し、判定の対象にしない
- ジャーナル: `state/cc-muse/retention-journal.tsv`（0600、追記のみ、記録ごとに fsync）。列は time・op_id・event・category・source・target・dev・ino・size_bytes・manifest_sha256・detail
  - 読み込み時に全行を検証する（PR #23 のレビューで追加）。1 行でも不正なら、復旧・削除・回収をすべて行わない（終了コード 3）。検証する内容は次のとおり
    - source・target が分類ごとの固定の親（ごみ箱は `<親>/.cc-muse-trash/<op_id>.<seq>.<source の名前>`）の直下の、決まった形の名前であること
    - event・分類の組み合わせ
    - 同じ target の記録の順序と、分類・source・dev・inode の一致
    - 形式
  - 書き込む記録も同じ規則で検証する
- 中身の一覧の記録: `state/cc-muse/retention-manifests/<op_id>.<seq>.tsv`（0700 の置き場・0600）
  - 移動の前に書き、SHA256 をジャーナルに記録する
  - ごみ箱の中の削除（通常の実行・中断からの再開の両方）は、この記録と一致する項目だけを対象にする（`remove_verified`）。照合は種類・dev・inode・所有者で、ファイルはサイズ・mtime・リンク数 1 も比べる
  - 記録にない・変更された・一覧の取得の後に追加された項目は残し、`quarantined` にして止める。完了したら記録は削除する
- 中断からの復旧: target ごとの最後の記録で判定する。
  - `trashed` で同じ dev・inode・所有者、かつ中身の一覧の記録を読める → 記録と一致する項目だけ削除を再開する
  - `planned` で中身が記録と完全に一致 → 元の場所に戻す（空いていなければ `quarantined`）
  - `planned` で何もない → `abandoned`
  - `planned_adopt` → 移動先の dev・inode で、完了か未実施かを判定する
  - 次の場合は触れずに止める（終了コード 4。新しい操作をしない）
    - 記録と一致しない、または保護対象と同じ inode
    - 中身の一覧の記録がない・改ざんされている
    - 追加・変更がある
    - ジャーナルにないごみ箱の項目、前回 `quarantined` にしたものが残っている
- 上限: 削除は 50 件・2 GiB、回収は 10 件。終了コードは 0・3（拒否）・4（中止）・5（中断）
- dry-run・report への反映: `annotate_with_apply_plans` が同じ `plan` を呼び、`candidate`・`adopt_candidate` を apply の計画と一致させる。apply の追加の確認で外れるものは `protect`（`apply_check`）
- 残るリスク: いずれも README に記載した
  - ロックに従わない同時の変更（1 項目ごとの照合と unlink の間の置き換え）
  - inode の再利用
  - 電源断の直前の記録の消失、VM 交換の後の dev 番号の変化（どちらも保護側に倒れて止まる）
  - 実行ユーザーの権限による、整合のとれたジャーナルの書き換え
  - パス固定の前提、保持の値は暫定
- `python3 -I` は 3.11 以降、スクリプトのディレクトリを `sys.path` に加えないため、`retention.py`・`retention_apply.py` は自身のディレクトリを明示的に加える（同じディレクトリのモジュールだけを読む）
- 検証: 開発コンテナ・GitHub Actions のテストのみ。**Muse 実機では未実行**（Muse の既存の成果物を使った削除のテストはしない）

## 13. 実装・運用上の補足

### 13.1 ファイル構成案

| ファイル | 内容 |
| --- | --- |
| `scripts/restore_environment.sh` | 5 章 |
| `scripts/restore_unity_license.sh` | 7 章 |
| `scripts/lib/common.sh` | ログ、ロック、状態ファイルの読み書き（原子的な置き換え）、タイムアウト付き実行 |
| `scripts/lib/process_check.sh` | 実行中のプロセスの判定（`run_pipeline.sh` から移す。STEP 9-3b-1 では複製として作成し、`run_pipeline.sh` は未変更） |
| `scripts/lib/license_probe.sh` | ライセンス確認用プロジェクトの用意と、Unity Editor の起動・判定（5.4。STEP 9-3b-1 で追加） |
| `scripts/lib/owned_group.py` | 自身が起動したプロセスグループの停止（識別情報の再確認と pidfd。pidfd 必須でフォールバックなし。STEP 9-3b-1 で追加。`python3 -I`、標準ライブラリのみ） |
| `scripts/lib/license_supervisor.py` | セッション監視プロセス（8.3）。`python3 -I` で実行し、標準ライブラリだけを使う（`os.pidfd_open`、`signal.pidfd_send_signal`、`ctypes` による `prctl`）。新たなパッケージは追加しない。STEP 9-3b-2 で追加（隔離の検証・状態確認・監視プロセス消失時の停止のサブコマンドを含む。7.10） |
| `scripts/lib/owned_process.sh` | スクリプト側での識別情報の再確認と停止（8.5。監視プロセスが消失した場合用）。pidfd の操作は短い `python3 -I -c` で行う。**STEP 9-3b-2 では作成せず、`license_supervisor.py stop-tracked` として実装した（7.10）** |

### 13.2 Muse の承認操作が必要な箇所

| 箇所 | 理由 |
| --- | --- |
| `apt-get update` / `install` | root 権限での OS 変更と外部通信 |
| `git ls-remote` | SSH 接続（承認が必要な場合がある。environment.md） |
| `unity-cli auth login` / `license activate` | Unity のサーバーとの通信、利用規約への同意（`--accept-eula`） |
| `prepare` での監視プロセスの起動 | 復旧セッションの間動き続けるバックグラウンドプロセスの起動 |
| `cleanup` でのプロセス終了 | プロセスへのシグナル送信 |
| ライセンス確認の Unity Editor 起動 | `unity-run`（root 権限への切り替え）の実行 |

### 13.3 完全には自動化できない処理

- ブラウザでのサインイン（ユーザー操作）
- ユーザーの準備完了の確認（対話または `--user-ready` による明示）
- 有効化上限に達した場合の、Unity ID アカウントページでの対応
- 識別できない・終了しないプロセスの扱い（報告を受けたユーザーの判断）
- 規約改定などによる追加の同意
- Muse の承認操作（13.2）

### 13.4 STEP 9-3 の進め方（隔離方式の事前検証を最初に行う）

隔離（U1）と継続追跡（U2・U11・U17）が Muse で成立しなければ、本設計の前提が崩れる。そのため STEP 9-3 は次の順で進める。

1. **事前検証（最初の作業）**: `prepare` と `cleanup` のうち、パッケージ確認、隔離ディレクトリ、監視プロセス、D-Bus・キーリングの起動、6.7 の検証（I1〜I8）、
   後片付けだけを実装し、Muse で実行する。Unity CLI は起動しない（ライセンスに影響しない）。確認する事項:
   - `XDG_DATA_HOME` 等で、キーリングファイル・制御ソケット・D-Bus ソケットが隔離ディレクトリ内に作られるか
   - 既存のキーリング・D-Bus に変化がないか（I6・I7）
   - `PR_SET_CHILD_SUBREAPER`・`pidfd_open`・`pidfd_send_signal` が使えるか、`--fork` した D-Bus・キーリングのデーモンを監視プロセスが引き取り、`exe` を取得できるか
   - `cleanup` で監視プロセス・デーモン・隔離ディレクトリが残らないか

   検証プログラムは本番スクリプトから独立した `scripts/tests/m0_isolation_check.py` として実装した（STEP 9-3a）。実行手順・確認項目・期待される出力・失敗時の対応は
   [M0 事前検証の手順](m0-isolation-check.md) を参照。

   **結果（2026-12-10）: M0 は Muse 実機で成功した**（コミット `f9fc09d`、終了コード 0、全 19 項目 PASS、約 1 秒。ログ `/home/hatch/workspace/logs/cc-muse/m0/20261210_111101_4069/`）。
   上の 4 つの確認事項はすべて成立した。ただし、既存の D-Bus・キーリングデーモン・認証ブローカーは実行時に存在しなかったため、それらがある状態での非干渉は未検証である。
   また、同日の実測でプラットフォーム側の apt 処理との競合の可能性が分かったため、7.2.1 を追加した。
2. 事前検証が成立しなかった場合は、実装を進めずに結果を報告し、方式を見直す（自動フォールバックを実装しない）
3. 成立した場合に、`login`・`login-wait`・`activate`・`verify` と `restore_environment.sh` を実装し、14 章のテストを行う（M0 が成立したため、この段階に進める。実装は別の STEP で行い、本 PR では行わない）

## 14. テスト計画

### 14.1 スタブ・コンテナでのテスト（Claude Code 上）

| 区分 | 内容 |
| --- | --- |
| 静的検証 | `bash -n`、`shellcheck`、Python の構文確認（`python3 -I -m py_compile`） |
| 環境確認 | 擬似の `/etc/os-release`・`/proc/meminfo`・インストール先（ルートディレクトリを差し替えられるテスト用の内部変数）で、OK・WARN・NG の各判定 |
| ライセンス確認 | `unity-run` のスタブ（終了コード 0・198・1、ライセンスエラーのログ、タイムアウト）で有効・無効・判定不能。最小プロジェクトの作成・再利用・目印のない既存ディレクトリの保護 |
| パッケージ | `dpkg-query`・`apt-get` のスタブ（導入済み、不足、失敗、タイムアウト）。導入済みで apt を呼ばないこと |
| apt ロック（7.2.1） | 擬似の `/proc/locks`・プロセス一覧とロックファイル（ルートを差し替えられるテスト用の内部変数）と、短縮した待機時間で次を確認する: 保持中に 30 秒間隔相当で待ち、2 回連続の解放を確認してから進むこと / 待機中にパッケージが導入済みになれば apt を呼ばないこと / 上限で 81（`apt_lock_timeout`）になること / `apt-get` のロック取得失敗で待機に戻り、2 回を超えると 81（`apt_lock_contention`）になること / ロック競合以外の失敗・dpkg の中断状態で再試行しないこと / 判定のためにロックを取得しないこと / プラットフォーム側を模したプロセスにシグナルを送らず、ロックファイルを削除・変更しないこと |
| 隔離（成功） | コンテナに実際の `dbus-daemon`・`gnome-keyring-daemon`・`secret-tool` を導入して実行（テスト環境のみ）。I1〜I8 がすべて成立し、テスト用に作成した既存のキーリングディレクトリ・既存のセッションバスに変化がないこと |
| 隔離（失敗） | (1) `--address` を受け付けない `dbus-daemon` のスタブ、(2) キーリングファイルを既定の場所に作るスタブ、(3) 既存のキーリングディレクトリのファイルを途中で変更するテスト、(4) `org.freedesktop.secrets` を別のプロセスが所有する状態、の各場合に 83 で停止し、Unity CLI のスタブが起動されないこと、フォールバックしないこと、後片付けされること、既存のファイルを変更・削除しないこと |
| 継続追跡 | ブローカーのスタブを (1) 直接の子、(2) 二重 fork、(3) `setsid` してから二重 fork、(4) 親が直ちに終了、の各パターンで起動し、監視プロセスが引き取って追跡・記録し、`cleanup` で SIGTERM により終了すること |
| 補強材料の扱い | 専用 D-Bus のソケットに接続しただけの追跡外のプロセス、同じ SID を名乗る（`setsid` で同じ番号にはできないため、擬似 `/proc` で再現）追跡外のプロセスが、所有と判定されず報告だけされること |
| 既存・他セッションのプロセスの保護 | 開始前から動いているブローカー（同じコマンドライン・同じ実行ファイル）、別の復旧セッション（別のセッション ID）の監視プロセス・ブローカーにシグナルが送られないこと。argv[0] だけを偽装したプロセスが所有と判定されないこと |
| PID 再利用 | 擬似 `/proc` で starttime・boot_id・uid・exe が異なる記録に対してシグナルを送らないこと。pidfd の取得後に starttime を確認する順序であること |
| exe を確認できない | 別ユーザー（uid 65534 など）から見て `exe` を取得できないプロセスを終了対象にしないこと |
| exe を読めない子孫（8.9） | 監視プロセス・Unity CLI を CAP_SYS_PTRACE なしで動かし、子孫が実際に `PR_SET_DUMPABLE=0` にする（**実際の EACCES**）。直接の子・二重 fork + setsid（subreaper による引き取り）・親が生存している孫を、所有を確認して pidfd で停止し終了を確認すること。activate・login の途中のブローカー（記録時から読めない・記録後に読めなくなる）、SIGTERM を無視するもの（88）、再生成、追跡記録の件数の上限、監視プロセスの消失後に送らないこと（88）、同じ名前・引数の追跡外のプロセス・開始前から存在するプロセスに送らないこと。PID の再利用・親の変化・pidfd の取得失敗・stat の読み取り不能・uid の不一致・所有の再確認の失敗は**模擬**（関数の差し替え・テスト用の指定）。旧形式の追跡記録の互換 |
| SIGTERM で終了しない | TERM を無視するスタブで、SIGKILL を送らずに 88 で報告し、隔離ディレクトリを残すこと |
| 秘密情報 | テスト中に `ps -eo args` を繰り返し取得し、パスワード・テスト用トークン・URL が現れないこと。ログ・状態ファイル・結果ファイル・`supervisor/tracked` に現れないこと。URL の一時ファイルが表示直後に削除されること |
| ログイン（分割モード） | `unity-cli` のスタブ（URL を出力して待機、終了コード 0・1、ブローカーを起動）で、`login --detach` → 別プロセスの `login-wait` が結果ファイルから判定すること。結果ファイルの原子的な置き換え（書き込み途中のファイルを読まないこと）、モード 0600、セッション ID・boot_id・試行番号の不一致を使わないこと |
| ログイン（異常） | URL が出ない（84）、期限切れ（監視プロセスが SIGTERM、`timed_out`、84）、監視プロセスを外部から SIGKILL して消失させた場合（89、`cleanup_pending`、その後の `cleanup` が記録に基づいて停止すること）、heartbeat の途絶（89）、試行回数超過（84） |
| 中断 | 10.3 の各フェーズでの SIGINT・SIGTERM。`login --detach` の後も CLI と監視プロセスが残ること、`login-wait` の中断で何も停止されないこと |
| 冪等性・多重起動 | 各フェーズの再実行、ロック中の起動、パイプラインのロック中の起動 |
| 状態ファイル | boot_id 不一致の記録で何もしないこと、壊れた状態ファイルで 80 になること、`cleanup_pending` からの `prepare` が拒否されること |
| 統合（5.8） | `scripts/tests/test_restore_integration.sh`: 有効時のスキップ、無効時の復旧開始・ユーザー操作待ち（77・78）、別のセッションからの再開と完了、各フェーズの異常、VM 交換、ロックの競合・引き継ぎ（デッドロックしないこと）、監視プロセスの消失、後片付けの失敗、中断と再開、自動再試行をしないこと、冪等な再実行、単独実行の回帰 |
| パイプラインのメモリの診断（12.6） | `scripts/tests/test_run_pipeline_memory.sh`: 擬似の `/proc/meminfo`・`/proc/pressure/memory`・`/proc/vmstat`・`/proc/self/cgroup`・`/sys/fs/cgroup` で、既存の計測の維持、取得元がある場合・ない場合、警告の発生・重複の抑制・再通知の間隔・解消、スワップ・PSI・cgroup の警告、不正な統計値・不正な設定、OOM の疑いの診断（137 と記録の増加・137 で増加なし・137 で記録を読めない・137 以外で増加・増加なしの失敗）、タイムアウト 67・SIGTERM 143 の動作に影響がないこと、MiB の丸め（summary 四捨五入・履歴切り捨て） |
| ZIP の永続化・バックアップ（12.7） | `scripts/tests/test_run_pipeline_zip_persist.sh`: 一時 ZIP の識別情報が不明・置き換え・所有者の変更で削除しないこと、公開の直前・バックアップの途中・`.previous` の外部での置き換え（上書き・削除しないこと）、公開の直前に出力先が作られた場合、`RENAME_EXCHANGE` が使えない場合、初回の公開・バックアップ付きの置き換え・1 世代、確定前の失敗（作成・fsync・検証・再確認・バックアップの fsync・link・rename・親ディレクトリの fsync・公開）で既存の ZIP が変わらないこと、確定後の失敗（fsync・照合）、シンボリックリンクの出力先・バックアップ先、残った一時ファイルを削除しないこと、公開中の SIGTERM、確定前・確定後の SIGKILL と次回の実行。`test_run_pipeline_timeout.sh` の ZIP のタイムアウト |
| 保持管理の report・dry-run（12.8） | `scripts/tests/test_prune_outputs.sh`: ログの最新 20 件・30 日・90 日・履歴なし 30 日の境界・24 時間未満・未来日時・最新の success・failure・interrupted・start のみ・状態ファイルの参照・`.cc-muse-keep`・シンボリックリンク・特殊ファイル・所有者不一致・別のファイルシステム（擬似）・想定外の名前と構成、履歴（なし・見出し・レコード・改行・ディレクトリ・シンボリックリンク・所有者）と状態ファイルの不正で判定不能、履歴・状態ファイルの `log_dir` が別の実行・親の外・`..`・末尾の `/`・相対パス・シンボリックリンクの親を経由・記録ごとに異なる場合に判定不能、Blender の 5 世代・14 日・直前 2 世代・legacy・目印と SHA256 の不整合、残留 staging・一時 ZIP の報告、常時保護、出力の安定性・エスケープ・引数（`--apply` の拒否）。各ケースでテスト用のルートの全体が変わらないこと |
| ログ・成果物の自動削除・回収（12.9） | 単体: `test_retention_logs.py`（20）・`test_retention_generations.py`（51）・`test_retention_ziptmp.py`（32）・`test_retention_staging.py`（111）。統合: `test_prune_apply.py`（33。ジャーナルの改ざん・不正、中断後・削除中のごみ箱への追加・置き換え、中身の一覧の記録の改ざん・削除を含む。正常系・保全・dry-run との一致・冪等性・前提による拒否・ロックの競合・二重実行・差し替え・中身の追加・シンボリックリンク・再判定での除外・削除途中の失敗と復旧・SIGTERM・各時点の SIGKILL と復旧・上限・不明なごみ箱の項目・履歴の不正）。`test_prune_outputs.sh`（31。report・dry-run） |

### 14.2 Muse での実機テスト

| 段階 | 内容 | 前提 |
| --- | --- | --- |
| M0 | **隔離・継続追跡の事前検証**（13.4 の 1。Unity CLI は起動しない）。U1・U10・U11・U17 を確認。手順は [m0-isolation-check.md](m0-isolation-check.md)。**2026-12-10 に成功**（全 19 項目 PASS。既存の D-Bus・キーリングデーモン・ブローカーが無い状態での結果） | STEP 9-3 の最初。いつでも可 |
| M1 | `restore_environment.sh --check-only`（ライセンス有効な状態）。全項目 OK、最小プロジェクトでの起動時間・メモリの計測（U12）、WebGL Build Support の配置（U14）、`unity-cli --version` の出力形式 | いつでも可 |
| M2 | `--check-only --skip-network --skip-unity` が環境を変更しないこと（実行前後の `dpkg -l`・プロセス一覧の比較） | いつでも可 |
| M3 | VM 交換直後の `--check-only` で、ライセンス無効（74）と machine-id の変化を記録できること（U13） | 次回の VM 交換 |
| M4 | 分割モードでの復旧: `prepare` → `login --user-ready --detach` → ブラウザでサインイン → `login-wait` → `activate` → `cleanup` → `verify`。各フェーズの時間を記録。U5・U6・U7・U16 を確認 | M0 成立後、次回の VM 交換。**2026-12-11 に成功（`verified` に到達。7.12）** |
| M5 | M4 の後に `restore_environment.sh`（終了コード 0）と `run_pipeline.sh` の正常系 | M4 の後 |
| M11 | 統一の入口（5.8）: VM 交換直後に `restore_environment.sh`（77）→ `--user-ready`（78、URL）→ サインイン → `restore_environment.sh`（0）。別の実行セッションからの再開、各終了コードと状態ファイル・履歴の記録 | 次回の VM 交換。**2026-12-11 に成功（`verified` に到達。5.9）** |
| M6 | 認証ブローカーの継続追跡と終了（U2）: M4 で起動されたブローカーが監視プロセスに追跡・記録され、`cleanup` で終了し、開始前から存在したブローカーが残ること | M4 と同時。**2026-12-11 に成功（exe を読めないブローカーを保持した pidfd で停止。開始前から存在するブローカーがある状態は未確認。7.12）** |
| M7 | 対話モード（`run`）が Muse の標準入力で使えるか（U3） | 次々回の VM 交換など |
| M8 | サインインのタイムアウト（URL を使わずに 330 秒経過）で 84 になり、再試行されないこと | M4 と別の機会 |
| M9 | VM 交換直後の `prepare` で、7.2.1 の apt の扱いを確認する: プラットフォーム側の apt 処理中のロック待機（30 秒間隔、最大 30 分）、待機中に導入済みになった場合に apt を実行しないこと、不足が残る場合の実際の導入（U19） | 次回の VM 交換。**不足パッケージの導入は複数回成功。スクリプトの内部で競合した場合の再試行の経路は未検証** |
| M10 | 既存の D-Bus セッション・キーリングデーモン（と、可能なら開始前から存在する認証ブローカー）が動いている状態での M0 の再実行、または `prepare`〜`cleanup`。I7・N1 が「対象あり」で成立し、既存のものに変化・終了がないこと（U1 の残り） | 既存のものが存在する機会 |

有効化上限（U4）は意図的に再現しない。発生した場合に記録する。

## 15. 未検証事項のまとめ

M0（2026-12-10）で次を確認した: 隔離ディレクトリへの保存先・制御ソケット・D-Bus ソケットの隔離（U1 の主要部分・U10）、subreaper・pidfd の利用（U11）、
`ptrace_scope=1` の下での子孫の `exe` の取得（U17）、既存のキーリングディレクトリの不変。**M0 の成功をもって、以下の未検証事項が解消されたわけではない。**
STEP 9-3b-2 の Muse 実機検証（2026-12-10、7.10）では、本番の `restore_unity_license.sh` で隔離・継続追跡・後片付けを確認し、監視プロセスが別の実行セッションの間で動き続けることも確認した（U16 のうち Unity CLI を含まない部分）。

STEP 9-3b-3 の Muse 最終実機検証（2026-12-11、7.12）で、分割モードの全フェーズ（U5・U6・U16・U18）、実際の認証ブローカーの追跡と停止（U2・M6）、不足パッケージの自動導入を確認した。
STEP 9-3b-4 の Muse 実機検証（2026-12-11、5.9）で、`restore_environment.sh` からの分割実行（77 → 78 → 0）、ロックの引き継ぎ、別の実行からの再開を確認した（M11）。
**これらの成功をもって、以下の未検証事項が解消されたわけではない。**

- **`run` による一括復旧の Muse 実機検証**（U3・M7。`restore_environment.sh` の `interactive` を含む）
- **実際の Ctrl-C による中断**（統合した親子の中断。開発環境のテストのみ）
- **統合の異常系の実機での経路**（終了コード 72・76・79・75、`--retry-activate`。開発環境のテストのみ。5.9）
- **ライセンスの更新・長期利用時の挙動**
- **復旧処理の途中で VM 交換が起きた場合の制約**
- **監視プロセスの消失後の exe を読めないプロセスの自動停止**（できない。制約。8.9）
- **所有関係の走査が原子的でないことによる制約**（8.9）
- **ブローカーの exe が読めない原因**（dumpable でないためと推測。environ まで読めない理由を含む。8.9）
- **既存の D-Bus・キーリングデーモンが動いている状態での非干渉**（U1 の残り。M10）: M0 の実行時には存在しなかった
- **スクリプトの内部で実際に apt の競合が起きた場合の再試行の経路**（U19。M9）: 不足パッケージの導入自体は複数回の実機検証で成功している
- **Muse での対話的な標準入力**（U3）
- **ライセンス有効化上限に達した場合の対応**（U4）
- `unity-cli` が `HOME` 配下に秘密情報を書き込まないこと（U7。ログへの秘密情報の混入がないことは確認済み）
- 最小プロジェクトでのライセンス確認の妥当性と所要時間（U12・U13）
- WebGL Build Support の配置（U14）、VM 交換後も `dbus-daemon` が常に存在するか（U9）、`/tmp` の扱い（U15）
- Git の global 設定が VM 交換後も維持されるか（environment.md の既存の未検証事項）
- **パイプラインの強制タイムアウト**（STEP 10-3b、12.4）: 不正値の拒否と既定値での正常系（誤検知なし）は 2026-12-12 に Muse で確認した。
  実際にタイムアウトさせた場合の終了コード 67・プロセスの停止、実際の Unity の SIGTERM・SIGKILL に対する挙動、PID・PGID の再利用が実際に起きた場合の停止の拒否は未検証
- **Blender 成果物の保護**（STEP 10-3c、12.5）: Muse 実機では未検証。実際の Blender での一時生成・検証・公開、既存の成果物からの移行、
  Muse のファイルシステムでの `renameat2(RENAME_EXCHANGE)`・`RENAME_NOREPLACE` の可否（使えない場合は公開せずに 63 で停止する）、失敗・中断時の既存の成果物の保持
