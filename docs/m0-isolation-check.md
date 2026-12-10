# M0 事前検証（隔離・継続追跡）の手順

[環境復旧スクリプトの設計](environment-recovery-design.md) 13.4 の **M0 事前検証**を行う検証プログラム
`scripts/tests/m0_isolation_check.py` の使い方・確認項目・期待される出力・失敗時の対応をまとめる。

> **状態: M0 は 2026-12-10 に Muse 実機で成功した**（検証対象コミット `f9fc09d`、終了コード 0、全 19 項目 PASS。結果は 9 章）。
> ただし M0 が確認したのは、隔離と継続追跡の**仕組み**（D-Bus・キーリングのデーモンとプローブに対するもの）だけである。
> 実際の Unity CLI・認証ブローカーに対する追跡、分割実行の間の監視プロセスの維持、既存の D-Bus・キーリングデーモンが動いている状態での非干渉などは、引き続き未検証である（9.3）。

## 1. 目的

本番の復旧スクリプト（`restore_unity_license.sh` など。未実装）を作る前に、設計の前提が Muse で成立するかを確認する。

- `XDG_RUNTIME_DIR`・`XDG_DATA_HOME`・`--control-directory`・`--address` の指定で、キーリングファイル・制御ソケット・D-Bus ソケットが隔離ディレクトリ内に作られるか（U1・U10）
- 既存のキーリング・既存の D-Bus に変化がないか（I6・I7）
- `PR_SET_CHILD_SUBREAPER`・`pidfd_open`・`pidfd_send_signal` が使えるか。`--fork` した D-Bus・キーリングのデーモンを引き取り、`/proc/PID/exe` を取得できるか（U11・U17）
- 後片付けで、起動したプロセス・隔離ディレクトリが残らないか

検証プログラムは本番スクリプトから独立している（共通のコードを持たない）。検証の結果が本番の実装の誤りに引きずられないようにするためである。

## 2. 安全上の制約

検証プログラムは次を守る。

| 制約 | 実装 |
| --- | --- |
| Unity CLI・Unity Editor を起動しない。ライセンスの認証・返却を行わない | 起動するのは `dbus-daemon`・`gnome-keyring-daemon`・`secret-tool`・`dbus-send`・`dpkg-query`（と `--install-packages` 指定時の `apt-get`）だけ |
| 既存の D-Bus・キーリング・認証ブローカーを終了しない | シグナルを送るのは自身の子孫だけ（後述の T2）。既存のセッションバスには `NameHasOwner`・`GetNameOwner`・`GetConnectionUnixProcessID` の問い合わせだけを行う（サービスの起動を伴わない） |
| OS のセキュリティ設定を変更しない | `ptrace_scope` は読むだけ（結果に記録） |
| 既存のキーリングファイルを削除しない | 既存のキーリングディレクトリは、ファイル名・種類・サイズ・更新時刻・inode だけを見る（内容を読まない）。変化を検出しても戻さない |
| 秘密情報をログに出さない | キーリングのパスワード（`os.urandom(32)`）とテスト用の値（`os.urandom(24)`）はメモリ上にだけ置き、標準入力でだけ渡す。外部コマンドの出力と例外は 2.1 のとおり内容を記録しない。さらに、ログの各行・確認項目の詳細を書き込む前に秘密が含まれないかを調べ、含まれていれば書かずに止める（S1 は FAIL）。結果を書く前にも、ログディレクトリの全ファイル・結果・要約に含まれないことを確認する（S1） |
| 処理対象は自身が起動したプロセスだけ | 自身を subreaper にし、子孫（`/proc` の親子関係で自身につながり、かつ自身より後に起動したもの）だけを対象にする。停止は pidfd を取得し、取得後に starttime・uid・exe・boot_id を再確認してから `pidfd_send_signal(SIGTERM)` で行う。自身が直接起動したコマンド・起動元は、起動直後（回収前で PID が再利用されない時点）に取得した pidfd で停止する。所有権を確認できないもの（`exe` を読めないものを含む）にはシグナルを送らず、失敗として報告し、隔離ディレクトリを残す。**SIGKILL は送らない** |
| 成立しなければ停止する。自動フォールバックしない | subreaper・pidfd・隔離（C1〜C3・D0・I1〜I5・T1）のいずれかが成立しなければ、以降の処理を行わずに後片付けして失敗を報告する。既定のアドレス・既定の保存先での再試行はしない |

### 2.1 外部コマンドの出力・例外の扱い

| 対象 | 記録するもの | 記録しないもの |
| --- | --- | --- |
| `dbus-daemon`・`gnome-keyring-daemon`・`secret-tool`・`dbus-send` の標準エラー | バイト数・行数と、許可した定型メッセージ（`Address already in use`、`Failed to start message bus` など）に一致したパターンの ID | 標準エラーの本文 |
| `dbus-daemon` の標準出力 | 書式（`unix:path=<パス>,guid=<16 進>`・PID）に一致した場合だけ、その値 | 書式に合わない行（行数だけ記録） |
| `gnome-keyring-daemon` の標準出力 | `GNOME_KEYRING_CONTROL=<パス>`（パスの書式に一致した場合） | その他の行（行数だけ記録） |
| `dbus-send` の失敗 | D-Bus のエラー名（`org.freedesktop.DBus.Error.*`）、終了コード、タイムアウト | メッセージ本文 |
| `--version` | 1 行目が版の書式に一致した場合だけ、その行 | 書式に合わない出力（バイト数だけ記録） |
| 例外 | 種類、`errno` の名前、発生箇所（ファイル名・行・関数名） | 例外のメッセージ |

### 2.2 タイムアウトした子プロセス

- 外部コマンド（`run_cmd`）がタイムアウトした場合、および `--fork` 型デーモンの起動元（`launch_forking`）が時間内に終了しない場合は、SIGTERM を送り 5 秒待つ。
  終了しなければ「未終了」として記録し（ログと結果の T3）、後片付けで再度 SIGTERM の対象にする
- 起動した直接の子（コマンド・起動元・プローブ）と追跡した子孫のすべてについて、終了（回収、または pidfd による終了の確認）を確認できない限り T3 は PASS にならず、M0 は成立しない（終了コード 4）
- デーモンの起動元が失敗した場合（終了コードが 0 以外、またはタイムアウト）は、その時点で新しく現れた子孫をすべて記録してから停止し、後片付けで SIGTERM の対象にする

`--install-packages` を指定した場合だけ、OS パッケージ（`gnome-keyring`・`libsecret-1-0`・`libsecret-tools`）を `apt-get` で導入する（設計 4.1 の実測済みの手順 2・3）。既定では導入せず、不足していれば終了コード 3 で止まる。

## 3. 前提

- Muse（Ubuntu 24.04）で、これまでの作業と同じユーザー（root）で実行する
- `python3`（3.9 以上。`os.pidfd_open` を使う）
- `dbus-daemon`・`dbus-send`（`dbus` パッケージ）、`gnome-keyring-daemon`（`gnome-keyring`）、`secret-tool`（`libsecret-tools`）
- Unity・Blender・パイプラインを実行していないとき（メモリの余裕のため。検証プログラム自体は数十 MiB 程度）

## 4. 実行手順（Muse）

本 PR は main にマージしていないため、作業ブランチから検証プログラムだけを取り出して実行する（リポジトリの作業ツリーは変更しない）。

```bash
REPO=/home/hatch/workspace/repositories/cc-muse; M0DIR=/home/hatch/workspace/tests/cc-muse/m0; git -C "$REPO" fetch origin test/m0-isolation-check && mkdir -p "$M0DIR" && git -C "$REPO" archive FETCH_HEAD scripts/tests/m0_isolation_check.py | tar -x -C "$M0DIR" && ls -l "$M0DIR/scripts/tests/m0_isolation_check.py"
```

パッケージの有無を確認する（導入済みなら 3 行とも `install ok installed`）。

```bash
dpkg-query -W -f='${Package} ${Status}\n' gnome-keyring libsecret-1-0 libsecret-tools
```

M0 を実行する（パッケージが導入済みの場合）。

```bash
python3 -I /home/hatch/workspace/tests/cc-muse/m0/scripts/tests/m0_isolation_check.py; echo "exit=$?"
```

パッケージが不足している場合（終了コード 3、P0 が FAIL）は、導入を承認したうえで `--install-packages` を付けて実行する。

> **apt の注意（2026-12-10 の実測）**: VM 交換の直後は、プラットフォーム側の `apt-get update`・状態復元処理が長時間（約 22 分）動いていることがあり、
> その処理でキーリング関連パッケージが再インストールされる場合がある。M0 の `--install-packages` は apt のロックを待つ仕組みを持たない
> （`apt-get` の `DPkg::Lock::Timeout=120` だけ）。実行前に次でプラットフォーム側の apt・dpkg が動いていないことを確認し、
> 動いている場合は終了を待ってから、まず `dpkg-query` でパッケージを再確認する。apt・dpkg のプロセスを終了させたり、ロックファイルを削除したりしない。

```bash
ps -eo pid,etimes,comm,args | grep -E '[a]pt-get|[a]pt |[d]pkg|[u]nattended' | cut -c1-160
```

```bash
python3 -I /home/hatch/workspace/tests/cc-muse/m0/scripts/tests/m0_isolation_check.py --install-packages; echo "exit=$?"
```

実行後、結果を報告する（パスワード・テスト用の値は含まれない）。

```bash
D=$(ls -1d /home/hatch/workspace/logs/cc-muse/m0/*_* | tail -n 1); cat "$D/summary.txt"; cat "$D/result.json"
```

`result.json` には、プロセスの識別情報（PID・starttime・exe・ppid・sid・pgid・祖先のプロセス名）、`boot_id`、`ptrace_scope` の値、
既存のキーリングディレクトリのファイル名が含まれる。報告にはこれらをそのまま使ってよい（秘密情報は含まない）。

### オプション

| オプション | 内容 |
| --- | --- |
| `--install-packages` | 不足しているパッケージを `apt-get update` → `apt-get install -y --no-install-recommends gnome-keyring libsecret-1-0 libsecret-tools` で導入する（root のみ。各 900 秒で SIGTERM） |
| `--log-root DIR` | ログの親ディレクトリ（既定: `/home/hatch/workspace/logs/cc-muse/m0`） |

テスト用の内部オプション（`--test-pause-at`・`--test-bin-dir`）はヘルプに表示しない。`--test-bin-dir` を使った実行は結果に `TEST MODE` と表示され、M0 の結果としては無効である。

## 5. 処理の流れと確認項目

| 順 | 処理 | 確認項目 |
| --- | --- | --- |
| 1 | ロック（`<log-root>/.m0.lock`）、開始前の D-Bus・キーリング・Unity 関連のプロセス（PID・starttime）の記録、**`prctl(PR_SET_CHILD_SUBREAPER)` の設定（子プロセスを 1 つも起動しないうちに行う）**、以前の実行の隔離ディレクトリの確認（警告のみ。削除しない） | C1（設定できなければ停止） |
| 2 | パッケージ・コマンドの確認。続けて、既存のキーリングディレクトリ・既存のセッションバスの `org.freedesktop.secrets` の所有者を記録 | P0 |
| 3 | プローブ（sleep だけを行う子孫）を 4 通り（直接の子、二重 fork、`setsid` して二重 fork、中間の親が直ちに終了）で作る | C1・C3 |
| 4 | プローブを pidfd で SIGTERM し、終了・回収を確認 | C2 |
| 5 | 隔離ディレクトリ `/tmp/cc-muse-m0.XXXXXXXX`（0700）と `runtime/`・`runtime/keyring/`・`data/`・`supervisor/`・`login/`、目印 `.cc-muse-m0-session` を作成 | D0 |
| 6 | `dbus-daemon --session --fork --print-address=1 --print-pid=1 --address=unix:path=<隔離>/runtime/bus`（`XDG_RUNTIME_DIR`・`XDG_DATA_HOME` を隔離ディレクトリに、既存の `DBUS_SESSION_BUS_ADDRESS` などを外す） | I1・I2・T1 |
| 7 | `gnome-keyring-daemon --unlock --components=secrets --control-directory=<隔離>/runtime/keyring`（パスワードは標準入力で渡して直ちに閉じる） | T1・I5・I3・S1 |
| 8 | `secret-tool store`（値は標準入力）→ `lookup`（メモリ上で比較）→ `clear` → `lookup`（無いこと） | I4・I8・S1 |
| 9 | 補強材料: 専用 D-Bus の全接続の PID を確認し、自身の子孫でない接続者がいれば警告 | （警告） |
| 10 | 後片付け: 子孫を走査し、pidfd を取得・再確認して SIGTERM。15 秒待つ。全て終了した場合だけ、目印・パターン・シンボリックリンクでないこと・所有者を確認して隔離ディレクトリを削除 | T2・R1 |
| 11 | 後片付けの後の確認 | I6・I7・N1・S1 |

| ID | 成立条件 |
| --- | --- |
| P0 | `gnome-keyring`・`libsecret-1-0`・`libsecret-tools` が導入済みで、`dbus-daemon`・`dbus-send`・`gnome-keyring-daemon`・`secret-tool` が `/usr/bin` にある |
| C1 | subreaper を設定でき、4 通りのプローブがすべて自身の直接の子（`ppid` が自身）として引き取られ、子孫の走査で見つかる |
| C2 | 4 通りのプローブすべてで `pidfd_open` → 再確認 → `pidfd_send_signal(SIGTERM)` → 終了（SIGTERM による終了として回収） |
| C3 | 4 通りのプローブすべてで `/proc/PID/exe` を取得できる（`ptrace_scope` を変えずに。U17） |
| D0 | 隔離ディレクトリが `/tmp/cc-muse-m0.` で始まり、モード 0700、所有者が実行ユーザー、シンボリックリンクを含まない |
| I1 | `dbus-daemon` が出力したアドレスが `unix:path=<隔離>/runtime/bus` で、そのパスがソケット、所有者が実行ユーザー、親ディレクトリが 0700 |
| I2 | そのソケットの inode（`/proc/net/unix`）を保持するプロセスが、追跡中の `dbus-daemon` だけ。`GetId` が応答し、バス自身が報告する PID（`GetConnectionUnixProcessID org.freedesktop.DBus`、取得できた場合）が追跡中の PID と一致 |
| I3 | 専用 D-Bus 上の `org.freedesktop.secrets` の所有者 PID が、追跡中の `gnome-keyring-daemon` |
| I4 | `store` の後、`<隔離>/data/keyrings/` にファイルがあり、`store` の前後で変化がある |
| I5 | `<隔離>/runtime/keyring/control` がソケットで、所有者が実行ユーザー。キーリングが出力した `GNOME_KEYRING_CONTROL` が制御ディレクトリと一致（出力がある場合） |
| I6 | 既存のキーリングディレクトリの候補（`$HOME/.local/share/keyrings`、`/root/.local/share/keyrings`、`/home/hatch/.local/share/keyrings`、呼び出し元の `$XDG_DATA_HOME/keyrings`・`$XDG_RUNTIME_DIR/keyring`、`/run/user/<uid>/keyring`）の存在・ファイル一覧・種類・サイズ・更新時刻・inode が、開始前・`store` の後・後片付けの後で一致 |
| I7 | 既存のセッションバス（呼び出し元の `DBUS_SESSION_BUS_ADDRESS` が `unix:` の場合と `/run/user/<uid>/bus`）の `org.freedesktop.secrets` の所有者 PID が開始前と後で一致（無ければ「なし」のまま。既存のバスが無ければ成立） |
| I8 | `store`・`lookup`（値が一致）・`clear` が成功し、`clear` の後の `lookup` で見つからない |
| T1 | D-Bus・キーリングのデーモンがそれぞれ 1 つだけ子孫に現れ、自身に引き取られ（`ppid` が自身）、pidfd と識別情報（pid・starttime・boot_id・uid・exe・ppid・sid・pgid・祖先）を取得できる。D-Bus は `--print-pid` の出力と一致 |
| T2 | 後片付けで、生存している子孫すべてに pidfd 経由で SIGTERM を送れ、15 秒以内に全て終了する（SIGKILL は送らない）。所有権を確認できない子孫があれば FAIL |
| T3 | 自身が起動した直接の子（外部コマンド・デーモンの起動元・プローブ）と追跡した子孫のすべてについて、終了を確認できた。タイムアウトしたコマンドは `timed_out_commands` に記録する |
| R1 | 後片付けの後に、自身の子孫、隔離ディレクトリ、隔離ディレクトリ内のパスを持つ UNIX ソケットが残っていない |
| N1 | 開始前から存在した `dbus-daemon`・`gnome-keyring-d`・`unity` などのプロセスが、同じ starttime で生存している |
| S1 | 子孫を含む全プロセスのコマンドライン・環境変数、ログディレクトリの全ファイル・結果・要約に、パスワード・テスト用の値が現れない。ログの書き込み前の確認で止めた行・詳細が 1 つでもあれば FAIL |

**M0 の成立**: 上記 19 項目がすべて PASS で、終了コードが 0 であること（`summary.txt` の 1 行目が `M0 PASS (exit 0)`）。

## 6. 出力

### 6.1 ファイル

`<log-root>/<YYYYmmdd_HHMMSS>_<PID>/`（0700）に次を作る（各 0600）。

| ファイル | 内容 |
| --- | --- |
| `m0.log` | 進行と各確認項目の詳細 |
| `result.json` | 判定、終了コード、各確認項目の状態と観測値、警告、実行環境の情報（boot_id、カーネル、Python、`ptrace_scope`、子孫の走査方式） |
| `summary.txt` | 要約（標準出力にも出す） |
| `apt.log` | `--install-packages` で `apt-get` を実行した場合だけ |

### 6.2 期待される出力（成立する場合）

標準出力（コンテナでの実行例。Muse の結果ではない）:

```text
M0 isolation check: M0 PASS (exit 0)
  P0  PASS    必要なパッケージ・コマンドがある
  C1  PASS    PR_SET_CHILD_SUBREAPER が設定でき、二重 fork・setsid した子孫を引き取る
  C2  PASS    pidfd_open・pidfd_send_signal(SIGTERM) で子孫を終了できる
  C3  PASS    子孫の /proc/PID/exe を取得できる
  D0  PASS    隔離ディレクトリを作成できる（0700・所有者・目印）
  I1  PASS    専用 D-Bus のソケットが隔離ディレクトリ内にある
  I2  PASS    ソケットを提供する dbus-daemon が追跡中のプロセスである
  I3  PASS    専用 D-Bus の org.freedesktop.secrets の所有者が追跡中のキーリングデーモンである
  I4  PASS    store の後、隔離ディレクトリの data/keyrings/ にキーリングファイルがある
  I5  PASS    隔離ディレクトリの runtime/keyring/ に制御ソケットがある
  I6  PASS    既存のキーリングディレクトリが変化していない
  I7  PASS    既存のセッションバスの org.freedesktop.secrets の所有者が変化していない
  I8  PASS    secret-tool の store・lookup・clear が成功する
  T1  PASS    D-Bus・キーリングのデーモンが監視プロセス（本プログラム）に引き取られ、識別情報を取得できる
  T2  PASS    後片付けで、追跡したプロセスが SIGTERM だけで終了する
  T3  PASS    起動したすべての子プロセス・子孫の終了を確認できた（タイムアウトしたものを含む）
  R1  PASS    後片付けの後に子孫プロセス・隔離ディレクトリ・ソケットが残っていない
  N1  PASS    開始前から存在した D-Bus・キーリング・Unity 関連のプロセスが終了していない
  S1  PASS    パスワード・テスト用の値がログ・コマンドライン引数・環境変数に現れない
log: /home/hatch/workspace/logs/cc-muse/m0/<YYYYmmdd_HHMMSS>_<PID>
```

`m0.log` の主な行（コンテナでの例）:

```text
dbus-daemon launcher rc=0 timed_out=False address=unix:path=/tmp/cc-muse-m0.XXXXXXXX/runtime/bus,guid=... pid=<PID> stdout={"lines": 2, "address_format_ok": true, "pid_format_ok": true} stderr={"bytes": 0}
tracked pid=<PID> role=dbus-daemon exe=/usr/bin/dbus-daemon ppid=<自身> ... pidfd=yes
gnome-keyring-daemon launcher rc=0 timed_out=False control=['/tmp/cc-muse-m0.XXXXXXXX/runtime/keyring'] stdout={"lines": 1, "unexpected_lines": 0} stderr={"bytes": 0}
tracked pid=<PID> role=gnome-keyring-daemon exe=/usr/bin/gnome-keyring-daemon ppid=<自身> ... pidfd=yes
CHECK I4  PASS ...  detail: {"after": ["login.keyring", "user.keystore"], ...}
cleanup: SIGTERM -> pid=<PID> role=gnome-keyring-daemon
cleanup: SIGTERM -> pid=<PID> role=dbus-daemon
```

### 6.3 終了コード

| コード | 意味 |
| --- | --- |
| 0 | M0 成立（全項目 PASS） |
| 1 | 確認項目のいずれかが FAIL・NOT_RUN（後片付けは完了） |
| 2 | 引数の誤り |
| 3 | 前提条件を満たさない（パッケージ・コマンドの不足、別の M0 が実行中、ログディレクトリを作れない）。何も起動していない |
| 4 | 後片付けが完了しない（T2・T3・R1 のいずれかが FAIL）。SIGTERM で終了しないプロセス、終了を確認できない子プロセス、所有権を確認できない子孫、隔離ディレクトリのいずれかが残っている |
| 129・130・143 | SIGHUP・SIGINT・SIGTERM で中断（後片付けは完了。完了しない場合は 4） |

## 7. 失敗した場合の対応

**いずれの場合も、M0 が成立するまで本番スクリプト（`login`・`activate` など）の実装・実行に進まない。** 検証プログラムは代替方式を自動で試さない。
結果（`summary.txt`・`result.json`）を報告し、方式を見直す（設計 13.4 の 2）。

| 失敗した項目 | 意味・対応 |
| --- | --- |
| P0 | パッケージが不足。導入を承認できる場合は `--install-packages` で再実行。`apt-get` の失敗は `apt.log` を確認 |
| C1・C2 | subreaper・pidfd が使えない（カーネル・コンテナの制限）。継続追跡の前提が崩れるため、設計 8.3 の見直しが必要 |
| C3 | 子孫の `exe` を取得できない（U17 が不成立）。`ptrace_scope` は変更せず、結果を報告して設計 8.7 を見直す |
| D0 | `/tmp` に 0700 のディレクトリを作れない。`/tmp` のマウント・権限を確認 |
| I1 | `dbus-daemon --address` が効かない、または既定のアドレスが使われた（U10）。結果の `printed_address` を報告 |
| I2 | ソケットを提供するプロセスが追跡中の `dbus-daemon` と異なる。`holders` を報告 |
| I3・I5 | キーリングが専用 D-Bus で `org.freedesktop.secrets` を所有していない、または制御ソケットの場所が違う（U10）。`owner`・`entries` を報告 |
| I4 | キーリングファイルが隔離ディレクトリにできない（`XDG_DATA_HOME` が効かない。U1）。I6 と合わせて、既定の場所に作られていないかを確認 |
| I6 | 既存のキーリングディレクトリに変化があった。**検証プログラムは何も戻さない・削除しない**。`changes` に示されたファイル（名前・サイズ・更新時刻。内容は含まない）をユーザーが確認する。M0 の実行中に他の処理がキーリングを使った可能性もあるため、他の処理が無いときに再実行して再現するかを確認 |
| I7 | 既存のセッションバスの `org.freedesktop.secrets` の所有者が変わった。既存のバスには問い合わせしかしていないため、他の処理の影響の可能性も含めて報告する |
| I8 | `secret-tool` の操作が失敗。各操作の終了コード・タイムアウト・標準エラーの分類（`known` のパターン ID。本文は記録しない）を報告。本文が必要な場合は、秘密を扱わない状態で手動で再現する |
| T1 | `--fork` したデーモンが子孫として見つからない、複数ある、引き取られていない、pidfd を取得できない、またはキーリングの起動元が失敗した。`tracked_pids`・`other_descendants`・識別情報・標準エラーの分類を報告 |
| T2・T3・R1（終了コード 4） | SIGTERM で 15 秒以内に終了しないプロセスがある、または隔離ディレクトリが残った。**SIGKILL は送っていない**。結果の `not_exited_after_15s`（T2）・`unconfirmed`（T3）の PID が `/tmp/cc-muse-m0.` を含むコマンドラインの `dbus-daemon`・`gnome-keyring-daemon` であることを `ps -o pid,ppid,lstart,comm -p <PID>` で確認したうえで手動で終了し、隔離ディレクトリ（`info.tmp_dir`）を確認して削除する |
| N1 | 開始前から存在したプロセスが終了した。検証プログラムは子孫以外にシグナルを送らないため、他の要因（ブローカーの自然終了など）を確認する。結果を報告する |
| S1 | 秘密情報の露出を検出した、またはログの書き込み前に秘密を含む行を止めた（`blocked_before_write`）。露出を検出した場合、結果ファイルは判定だけに置き換えられる。報告し、実装を見直す |
| X | 予期しない例外。種類・`errno`・発生箇所だけが記録される（メッセージは記録しない）。後片付けは行われる |
| 警告「以前の実行の隔離ディレクトリが残っている」 | 以前の M0 が SIGKILL などで後片付けできずに終了した跡。検証プログラムは削除しない。中のソケットを使うプロセスが無いことを確認して手動で削除する |

**制限**: 検証プログラム自体が SIGKILL された場合（OOM killer を含む）は後片付けできない。その場合、D-Bus・キーリングのデーモンは init（または上位の subreaper）に引き取られて残る。
次回の実行時に残った隔離ディレクトリを警告するので、上表の T2・R1 と同じ手順で手動で対応する。

## 8. コンテナでのテスト（Claude Code 上）

`scripts/tests/test_m0_isolation_check.sh` は Claude Code の作業コンテナ専用のテストである（`/home/hatch/tools` がある環境では実行を拒否する）。
コンテナに `dbus-daemon`・`gnome-keyring-daemon`・`secret-tool` を導入し（テスト環境のみ）、擬似の既存環境（`HOME` 配下のキーリングファイル、既存のセッションバスとそのキーリングデーモン）を作業ディレクトリ内に作って実行する。

| ケース | 確認内容 |
| --- | --- |
| normal | 全 19 項目 PASS、終了コード 0。擬似の既存バス・キーリングデーモンが生存し、所有者・ファイルが不変。I7・N1 が既存のものを記録。ログのモード |
| interrupt_<phase>_<INT/TERM> | `after_dbus`・`after_keyring`・`after_store`・`before_cleanup` の各時点で SIGINT・SIGTERM。終了コード 130・143、T2・R1・I6・I7・N1 が PASS、隔離ディレクトリ・デーモンが残らない。`after_keyring` で `ps -eo args` とコマンドラインに秘密らしい値が無い |
| dbus_ignores_address | `--address` を捨てる `dbus-daemon` のラッパー: I1 FAIL・終了コード 1、キーリングを起動しない（フォールバックしない）、後片付け完了 |
| existing_keyring_modified | `store` の後に擬似の既存キーリングファイルを変更: I6 FAIL、変更したファイル・他のファイルをそのまま残す、変化を報告 |
| term_ignored | SIGTERM を無視する子孫を残すキーリングのスタブ: 終了コード 4、`sigkill_sent: false`、隔離ディレクトリを残す（テストの後始末でスタブだけを停止） |
| version_check_forks | `--version` で子孫を残すキーリングのスタブ: subreaper をパッケージ確認より前に設定しているため、その子孫も追跡され、後片付けで SIGTERM により終了する（init に逃げない） |
| missing_tool | テスト用のマウント名前空間の中だけで `secret-tool` を隠す: P0 FAIL・終了コード 3、導入方法の案内、何も起動しない（名前空間の外の `secret-tool` は不変） |
| cmd_timeout_child_remains | `secret-tool lookup` がタイムアウトし、SIGTERM で本体は終了するが子が残る: タイムアウトを記録、残った子を後片付けで SIGTERM、T2・T3・R1 PASS、I8 FAIL・終了コード 1 |
| cmd_timeout_term_ignored | タイムアウトした `secret-tool` が SIGTERM を無視する: 未終了として記録（T3 の `unconfirmed`）、SIGKILL なし、終了コード 4、隔離ディレクトリを残す |
| launcher_hangs | `dbus-daemon` の起動元が終了しない: SIGTERM で停止し終了を確認、I1 FAIL（`launcher_timed_out`）、キーリングは起動しない、終了コード 1 |
| launcher_hangs_term_ignored | 起動元が SIGTERM を無視する: 未終了として記録、終了コード 4 |
| keyring_start_fails_leaves_child | キーリングの起動元が `setsid` した子を残して失敗: 子を記録して後片付けで停止、標準エラーの本文を保存しない（バイト数のみ）、終了コード 1 |
| dbus_start_fails_leaves_child | `dbus-daemon` の起動元が二重 fork した子を残して失敗: 同上。定型メッセージはパターン ID でだけ記録 |
| stderr_contains_secret | キーリング・`secret-tool` のラッパーがパスワード・テスト用の値を標準エラーに出す: 値がログディレクトリのどのファイルにも、標準出力・標準エラーにも現れない。S1 PASS |
| exception_contains_secret | 秘密を含むメッセージの例外を発生させる: 種類・発生箇所だけを記録し、値は現れない。後片付け完了、終了コード 1 |
| log_secret_blocked | 秘密を含む行をログに書こうとする: 書き込み前に止め（`BLOCKED`）、S1 FAIL、値は現れない |
| lock_busy | ロック中の起動: 終了コード 3、何も起動しない |
| bad_args | 引数の誤り: 終了コード 2 |
| test_mode_marked | `--test-bin-dir` 使用時に `TEST MODE` と表示 |

追加の各ケースでも、擬似の既存セッションバス・キーリングデーモンの生存と所有者、既存キーリングファイルの不変を確認する。
テストのスタブが残した、SIGTERM を無視するプロセスは、テストの後始末でだけ停止する（検証プログラムは SIGKILL を送らない）。

コンテナでの結果は PR の説明に記載する。次はコンテナでは確認できず、Muse でだけ確認できる事項である。2026-12-10 の Muse での M0（9 章）による結果を併記する。

| 事項 | Muse の M0（2026-12-10）での結果 |
| --- | --- |
| Muse のカーネル・権限で subreaper・pidfd・`exe` の取得が成立するか。特に `ptrace_scope=1` の下での C3（U17）。作業コンテナには Yama がなく、この条件はコンテナでは再現できない | **確認済み**。`ptrace_scope=1` の下で 4 パターンすべての `exe` を取得し、subreaper による引き取りと pidfd による SIGTERM・終了・回収が成立した |
| Ubuntu 24.04 の `dbus-daemon`・`gnome-keyring-daemon` の版で、`--address`・`--control-directory`・`XDG_DATA_HOME` が期待どおりに効くか | **確認済み**（I1・I4・I5） |
| Muse の既存のキーリング（`/root/.local/share/keyrings` など）に影響がないか | **確認済み**（I6。既存のキーリングディレクトリに変化なし） |
| 既存のセッションバス・既存の D-Bus・キーリングデーモン・認証ブローカーに影響がないか | **未検証**。実行時、Muse にはこれらが存在しなかった（I7・N1 は「対象なし」として PASS） |
| Muse のメモリ状況で 15 秒の SIGTERM 待ちが足りるか | 今回は足りた（全体で約 1 秒。デーモンは SIGTERM で直ちに終了）。メモリが逼迫した状態では未確認 |
| `--install-packages` による `apt-get` の実行 | **未検証**。`--install-packages` を付けて実行したが、パッケージは導入済みと判定され、`apt-get` は実行されなかった（9.2） |

## 9. Muse での実測結果（2026-12-10）

### 9.1 M0 の結果

| 項目 | 内容 |
| --- | --- |
| 実施日 | 2026-12-10 |
| 検証対象コミット | `f9fc09dd56e643e7a36e5ecd43f44e205afdb723`（ブランチ `test/m0-isolation-check`） |
| 実行 | `python3 -I .../m0_isolation_check.py --install-packages`（4 章の手順で取り出したもの） |
| 実行時間 | 約 1 秒 |
| 終了コード | 0（`M0 PASS (exit 0)`。テストモードではない） |
| 結果 | 全 19 項目 PASS（P0、C1〜C3、D0、I1〜I8、T1〜T3、R1、N1、S1） |
| ログ | `/home/hatch/workspace/logs/cc-muse/m0/20261210_111101_4069/`（`m0.log`・`result.json`・`summary.txt`） |

確認できた事項:

| 事項 | 対応する項目 |
| --- | --- |
| `ptrace_scope=1` の下で、直接の子・二重 fork・中間の親の即時終了・`setsid` と二重 fork の全 4 パターンについて `/proc/PID/exe` を取得できた | C3（U17） |
| subreaper により、4 パターンのプローブと `--fork` した D-Bus・キーリングのデーモンが本プログラムに引き取られた | C1・T1（U11） |
| pidfd 経由の SIGTERM で終了し、終了・回収を確認できた | C2・T2・T3（U11） |
| D-Bus ソケットが隔離ディレクトリの `runtime/bus` に作られ、追跡中の `dbus-daemon` が提供していた | I1・I2（U10） |
| キーリングファイルが隔離ディレクトリの `data/keyrings/` に作られた | I4（U1） |
| 制御ソケットが隔離ディレクトリの `runtime/keyring/` に作られた | I5（U10） |
| 専用 D-Bus の `org.freedesktop.secrets` の所有者が追跡中のキーリングデーモンだった | I3 |
| `secret-tool` の store・lookup・clear が成功した | I8 |
| 既存のキーリングディレクトリに変化がなかった | I6 |
| SIGKILL を送っていない（`sigkill_sent: false`） | T2 |
| 後片付けの後に、残留プロセス・隔離ディレクトリ・隔離ディレクトリ内のソケットがなかった | R1・T3 |
| パスワード・テスト用の値がログ・結果・プロセスの引数・環境変数に現れなかった | S1 |

実行時の環境の条件: Muse には、開始前から動いている D-Bus・キーリングデーモン・Unity CLI の認証ブローカーが**存在しなかった**。
そのため I7（既存のセッションバスの不変）と N1（既存プロセスの生存）は「対象なし」で PASS しており、既存のものがある状態での非干渉は確認できていない。

### 9.2 プラットフォーム側の apt 処理（同日の実測）

| 事項 | 内容 |
| --- | --- |
| パッケージの消失 | VM 交換の後、キーリング関連パッケージ（`gnome-keyring`・`libsecret-1-0`・`libsecret-tools`）が消失していた |
| プラットフォーム側の `apt-get update` | 10:48:41 から実行され、約 22 分後に終了した。この間は apt のロックが保持されるため、こちらの apt 処理と競合し得る |
| プラットフォーム側の状態復元 | 状態復元処理によって、上記 3 パッケージが再インストールされた |
| M0 の動作 | `--install-packages` を付けて実行したが、P0 の時点でパッケージは導入済みと判定され、`apt-get` は実行されなかった |

この結果を踏まえ、本番の復旧スクリプトの apt 処理を設計に反映した（[environment-recovery-design.md](environment-recovery-design.md) 7.2.1）。M0 検証プログラム自体は変更していない。

### 9.3 M0 の成功後も未検証の事項

M0 の成功をもって、設計の未検証事項がすべて解消されたわけではない。次は引き続き未検証である（設計 15 章）。

- 実際の Unity CLI の認証ブローカーの継続追跡・終了（M0 で確認したのはプローブと D-Bus・キーリングのデーモンに対する仕組みだけ。U2）
- 分割実行（`login --detach` → `login-wait` など）の間での監視プロセスの維持と結果ファイルの受け渡し（U16）
- Unity CLI から隔離したキーリング（専用 D-Bus 経由）へのアクセス（U18）
- Muse で既存の D-Bus・キーリングデーモンが動いている状態での非干渉（I7・N1 は今回「対象なし」。U1 の一部）
- `--install-packages` による実際のパッケージ導入（`apt-get` は実行されなかった）。本番スクリプトの apt ロック待ち（設計 7.2.1）を含む（U19）
