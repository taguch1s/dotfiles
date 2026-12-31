# dev の GCP の SA は、鍵ではなく 1 時間で切れる token で使う（Issue #107）

dev の作業ユーザー（エージェント）が読める GCP の SA の資格情報を、1 時間で切れる access token だけにします。token は dev の root が SA の鍵から作り直し、鍵は root だけが読める所に置きます。資格情報の決まりの全体は [infra-credentials.md](infra-credentials.md) にあります。

- 得られるもの: dev から資格情報が漏れても、1 時間で使えなくなる。今までの鍵は、admin で無効にするまで使えた。
- 得られないもの: dev のセッションがその SA の権限で行うことは止まらない。「SA の権限が、そのまま被害の上限になる」は変わらない。dev の root は鍵を読めるので、root になれる人（Windows 側の `wsl -d dev -u root`）には鍵が見える。
- ユーザー本人の Google のログイン（Colab CLI 用の ADC）も、同じ仕組みで root の側に移し、作業ユーザーには Colab の範囲だけの 1 時間の token を渡します（Issue #110。下の「Colab のログイン」）。
- mlbot-dev の Colab の job が使う `mlbot-colab` も token にします。Colab の runtime にも鍵は渡さず、1 時間の token だけを渡します（下の「mlbot-colab の鍵」）。

## 仕組み

```
root: /etc/gcp-sa-token/keys/<名前>.json（SA の鍵。root だけが読める）
  │  gcp-sa-token-refresh（root。鍵で JWT に署名し、oauth2.googleapis.com/token で 1 時間の token に換える）
  │    起動のきっかけ: gcp-sa-token-refresh.timer（起動の 15 秒後と 10 分ごと）
  │                  gcp-sa-token-refresh.socket（作業ユーザーが繋ぐと 1 回動き、結果の 1 行を返す）
  ▼
/run/gcp-sa-token/<名前>/token（0640 root:issei）、expiry（期限の UNIX 時刻）、key_mtime（鍵の日付）
  ▲
作業ユーザー: ~/.local/bin/gcloud（dotfiles の .local/bin/gcloud。PATH で /usr/bin/gcloud より前）が、
  呼び出し元が自分の資格情報を何も渡さないときだけ、設定のディレクトリに対応する token を
  環境変数 CLOUDSDK_AUTH_ACCESS_TOKEN_FILE で本物の gcloud に渡す。
  残りが 30 分より短ければ socket で作り直しを頼み、最大 30 秒待つ
```

token は gcloud の設定（`auth/access_token_file`）には書きません。gcloud はこの設定を、呼び出し元が渡す鍵（`CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE`・`--credential-file-override`）より優先するので、設定に書くと、自分の鍵を渡した呼び出しまで `dev-infra-viewer`（読み取りだけ）で動きます。環境変数 `CLOUDSDK_AUTH_ACCESS_TOKEN_FILE` も同じく鍵より優先されるので、shim は次のどれかがあれば token を渡しません（呼び出し元の主体のまま動く）:

- フラグ `--credential-file-override`・`--account`・`--impersonate-service-account`・`--access-token-file`・`--flags-file`（中身は読まないので、あれば渡さない）。`--` より後（`compute ssh` が ssh に渡す引数）は見ない
- 既定の設定の `auth/credential_file_override`・`auth/impersonate_service_account`・`auth/access_token_file`
- `auth application-default …`（ユーザー本人の ADC を使う。Colab の runtime を生かす合図）。ただし、ログインを root に移した後（ADC のファイルが無く `/run/gcp-sa-token/colab-user` がある）は、`auth application-default print-access-token`（`--quiet`・`--verbosity` 以外のフラグなし）に shim が colab-user の token を答える（下の「Colab のログイン」）
- 環境変数 `CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE`・`CLOUDSDK_CORE_ACCOUNT`・`CLOUDSDK_AUTH_IMPERSONATE_SERVICE_ACCOUNT`・`CLOUDSDK_AUTH_ACCESS_TOKEN_FILE`（空は無いのと同じ）
- 下の表にない configuration（`--configuration`・`CLOUDSDK_ACTIVE_CONFIG_NAME`・`gcloud config configurations activate`）
- 選んだ configuration の `account` が、その設定の token の SA 以外（ユーザーが別の主体を選んでいる）
- 下の表にない設定のディレクトリ（`CLOUDSDK_CONFIG`）

呼び出し元が渡した token（`--access-token-file`・`CLOUDSDK_AUTH_ACCESS_TOKEN_FILE`）が `/run/gcp-sa-token` の下なら、替えずに残りだけ確かめます。shim を通らずに `/usr/bin/gcloud` を絶対 path で呼ぶと、既定の設定には資格情報が無いので「does not have any valid credentials」で止まります（別の SA で動くことはない）。鍵を渡す呼び出しは、絶対 path でも今のまま動きます。

| 名前（token） | shim が token を渡す gcloud の設定のディレクトリと configuration | 鍵（移す前の場所） |
| --- | --- | --- |
| `dev-infra-viewer` | 既定の `~/.config/gcloud` の `default` | `~/.config/dev-infra/gcp-viewer-key.json` |
| `dev-deployer` | `CLOUDSDK_CONFIG=~/.config/dev-deployer/gcloud` の `default` | `~/.config/dev-deployer/gcp-deployer-key.json` |
| `hc-remote-runner` | `CLOUDSDK_CONFIG=~/.config/hc-remote/gcloud` の `default` | `~/.config/hc-remote/gcp-key.json`（今の dev には無い。置き直すときは下の「鍵を dev に渡す」） |
| `mlbot-colab` | 既定の `~/.config/gcloud` の `mlbot-colab`（`gcloud --configuration=mlbot-colab …`）。mlbot-dev の `mlbot-remote` は、このファイルを自分で指す | `~/.config/mlbot/colab-sa.json`（同じものが `~/.config/gcloud` の中にもある） |

- token の範囲（scope）は `cloud-platform` です。例外は `sidebiz-gsc`（Search Console 用）で、`https://www.googleapis.com/auth/webmasters` だけにします（token が漏れても GCP には届かない）。範囲を変える前に作った token は期限まで残るので、すぐ替えるときは dev の root で `/usr/local/sbin/gcp-sa-token-refresh --force` を実行します。
- SA が自分の鍵で自分の token を得る流れ（JWT bearer）は、Google の [Using OAuth 2.0 for Server to Server Applications](https://developers.google.com/identity/protocols/oauth2/service-account) の「HTTP/REST」と、[Service account credentials](https://cloud.google.com/iam/docs/service-account-creds) の「Using a service account key to sign a JSON Web Token (JWT) and exchange it for an access token」にあります。JWT の `exp` は `iat` から 1 時間までで、token は `expires_in`（約 3600 秒）の間使えます。IAM の付与（`iam.serviceAccounts.getAccessToken`・Token Creator）と IAM Service Account Credentials API が要るのは、別の主体が SA の token を作るとき（なりすまし）です。だから SA・IAM・API は変えません。
- dev で確かめたこと（2026-12-12）: `getAccessToken` を持たない `dev-infra-viewer` の鍵で、この仕組みの作り直しのスクリプトが 1 時間の token を得た。使い捨ての `CLOUDSDK_CONFIG` で、gcloud 565.0.0 が `auth/access_token_file` の token で `run jobs list`・`scheduler jobs list`・`storage ls`・`logging read` に成功し、`gcloud auth print-access-token` はファイルの token を返した（mlbot-dev の `cloudrun.sh` が使う）。`account` の値は無視され、設定のディレクトリに書けなくても、環境変数（`CLOUDSDK_AUTH_ACCESS_TOKEN_FILE`・`CLOUDSDK_CORE_PROJECT`）だけでも動いた。token が壊れていれば `UNAUTHENTICATED`、ファイルが無ければ `Unable to read file` で終了コード 1 になる。
- 同じく確かめたこと（2026-12-12、使い捨ての HOME と設定、Cloud Storage の読み取りだけ）: 設定の `auth/access_token_file` と、空でない `CLOUDSDK_AUTH_ACCESS_TOKEN_FILE` は、`CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE` より優先される（token が壊れていれば Colab の鍵を渡しても 401）。空の `CLOUDSDK_AUTH_ACCESS_TOKEN_FILE` は無いのと同じ。shim を通すと、既定の設定は token で動き（`print-access-token` が token のファイルと同じ）、Colab の鍵（環境変数・フラグ・`/usr/bin/gcloud` の絶対 path）、`--configuration`・`CLOUDSDK_ACTIVE_CONFIG_NAME` で選んだ Colab の SA の設定、`--account`、設定の `account` を Colab の SA にしたもの、のどれも、既定の token を壊しておいても Colab の SA で `gcloud storage ls` が通った。`gcloud auth revoke` は、有効な account を消すと設定の `account` も消す。
- root で動く部分は、作業ユーザーが書ける場所のコードを読みません。作り直しのスクリプトは `/usr/local/sbin` に写したもので、`/usr/bin/python3 -I` と `/usr/bin/openssl` だけを使い、systemd の service は `ProtectHome=yes`・`ProtectSystem=strict` で動きます。socket から起動されても、送られた中身は読みません（引数も受け取らない）。

### 期限と待ち

| 場面 | 動き |
| --- | --- |
| 動いている間 | timer が 10 分ごとに見て、残りが 45 分より短い token を作り直す。gcloud が見る token の残りは、いつも 30 分以上 |
| 1 つの gcloud のコマンド | 始めるときの token だけを使う（途中で読み直さない）。始めるときに残りが 30 分より短ければ、shim が作り直してから動かす。30 分を超えるコマンド（長い `gcloud builds submit` のログの表示など）は途中で token が切れることがある。ビルドそのものは GCP の側で続くので、`gcloud builds describe <ID>` で結果を見る |
| dev の起動の直後 | `/run` は空。timer が起動の 15 秒後に作る。それより前の最初の gcloud は、shim が socket で作り直しを頼み、できるまで待つ（最大 30 秒） |
| PC のスリープ明け | timer は時計の時刻（`OnCalendar`）で動くので、時計が進むと過ぎた分がすぐ動く。その前の gcloud は shim が待つ（最大 30 秒）。shim の判断は dev の時計に頼る（2026-12-12 の dev の時計は Google の `Date` と秒まで同じだった） |
| 作り直せない（通信がない、鍵が無効） | 残りが 60 秒以上あれば警告して動かす。なければ理由と確かめ方を出して終了コード 1（本物の gcloud を動かさない）。token を使わないコマンド（`gcloud config …`・`version`・`help`・`topic`・`info`・`components`）は確かめずに動かす。root の作り直しは鍵ごとに最大 10 秒待つ |
| sandbox の中（下） | socket に繋げないので作り直しを頼めない。timer が作り直すので、期限の切れた token を見るのは、起動・スリープ明けの後、timer が動くまでの約 1 分（timer の 15 秒・ずれ 30 秒と、作るのにかかる時間）だけ |

## 鍵を使っている所（洗い出し、2026-12-12）

「gcloud の呼び方」は、PATH の `gcloud`（`~/.local/bin/gcloud` の shim を通る）か、絶対 path か。「渡す資格情報」が「なし」のものだけに shim が token を渡し、ほかは入れる前と同じ主体で動きます。

| 使う所 | gcloud の呼び方 | 渡す資格情報 | 入れた後の主体 | token で動くか |
| --- | --- | --- | --- | --- |
| 既定の gcloud（`~/.config/gcloud`）の読み取り（端末・エージェント・`~/.claude/settings.json` の `excludedCommands` の `gcloud …`） | PATH | なし | `dev-infra-viewer` の token | 動く（上の確かめ） |
| deploy（[deploy.md](deploy.md)。`CLOUDSDK_CONFIG=~/.config/dev-deployer/gcloud bash deploy/bot/cloudrun.sh …`・`deploy/fetch/cloudrun.sh`・`deploy/recorder/gcp.sh`。中の `gcloud auth print-access-token` で Cloud Storage・Cloud Run の API を curl で呼ぶ） | PATH（スクリプトの中の `gcloud`） | `CLOUDSDK_CONFIG` だけ | `dev-deployer` の token | 動く見込み（`print-access-token` は token を返す）。読み取りは手順 2 で、変える操作（`cloudrun.sh image`・`schedule` など）は次の deploy で確かめる。`gcloud builds submit` が 30 分を超えるとログの表示が途中で切れうる（上の表） |
| `hc-remote` の gcp backend（`.local/bin/hc-remote`。`gcloud compute …`、`compute ssh/scp --tunnel-through-iap`） | PATH（`[gcp] gcloud` の既定は `gcloud`） | `CLOUDSDK_CONFIG=~/.config/hc-remote/gcloud` | `hc-remote-runner` の token | 今は dev に鍵も設定も無い。置き直すときは鍵を root の側に入れる（下）。`compute ssh` が VM の metadata に鍵を足す流れ（OS Login は使わない）と IAP の tunnel が token で動くかは、そのときに確かめる |
| mlbot-dev の `mlbot-remote` の colab backend（`src/mlbot/remote/colab_backend.py`・`gcs_store.py`・`gcs_token.py`。code・mirror の upload、sync） | PATH の `gcloud` | 自分で `CLOUDSDK_AUTH_ACCESS_TOKEN_FILE=/run/gcp-sa-token/mlbot-colab/token`（この置き場所が無い間だけ `~/.config/mlbot/colab-sa.json` の鍵） | `mlbot-colab` の token | 動く（実機で確かめた。下の「mlbot-colab の鍵」）。shim は渡された token を替えず、残りだけ確かめる |
| 同じく、Colab の runtime を生かす合図（`gcloud auth application-default print-access-token`） | PATH | ユーザー本人の ADC | ログインを root に移すまでは ADC。移した後は colab-user の token（Colab の範囲だけ） | 動く（下の「Colab のログイン」で確かめた）。移す前は shim が本物の gcloud に渡す（`CLOUDSDK_AUTH_ACCESS_TOKEN_FILE` があっても ADC の token が返ることも確かめた） |
| 同じく、Colab CLI（`colab --auth adc …`。`configs/remote.toml` の `colab = "colab"`） | PATH の `colab` | ユーザー本人の ADC | 移した後は colab-user の token（`~/.local/bin/colab` の包む形） | 動く（`usage`・`sessions` を確かめた。下の「Colab のログイン」） |
| 同じく、Colab の runtime の中の `gcloud storage`（`colab_runner.py`） | runtime の `gcloud` | 手元が送った token のファイル | `mlbot-colab` の token | 動く（同上）。鍵は runtime に渡さない |
| mlbot-dev の `deploy/recorder/beat.sh`（`ws-alive-beat.service`） | PATH（systemd の user service の PATH なら `/usr/bin/gcloud`） | 専用の `CLOUDSDK_CONFIG=~/.config/mlbot/gcloud` と `CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE` | `ws-alive` の鍵（今のまま。dev には無い） | 変わらない（shim の表にない設定。どちらの呼び方でも鍵で動く） |
| 既定の設定の `mlbot-colab` の configuration（`gcloud --configuration=mlbot-colab …`。バケットへの書き込み） | PATH | なし | `mlbot-colab` の token | 動く（sandbox の中からも。下の「sandbox ありの手動セッション」） |
| Codex の MCP サーバー `gsc`（`npx mcp-server-gsc`、`GOOGLE_APPLICATION_CREDENTIALS` で鍵を指す） | gcloud を使わない | 鍵のファイル | Compute Engine の既定の SA（project は `first-impression-490413`） | まだ鍵（下） |

### まだ token にしていない鍵

例外として認めた鍵はありません。`verify-dev-boundary.sh` は、次が残っている間 NG（終了コード 1）を出します（ユーザー、2026-12-12）。

- `~/.config/gsc-mcp/search-console-sa.json`（Codex の MCP サーバー `gsc`）: 中身は、Search Console 専用の SA ではなく、project の **Compute Engine の既定の SA の鍵**（2026-07-12 に作成）です。MCP サーバーが Google の認証ライブラリに鍵のファイルを直接渡すので、token にするには MCP サーバーの側を変えます。鍵は「ユーザーの手順」の 3 で無効にします。無効にしても、ファイルがある間は NG のままです（この確かめは GCP に問い合わせない）。`gsc` を使わないなら、dev の端末で `rm ~/.config/gsc-mcp/search-console-sa.json` を実行すると NG が消えます。
- `~/.aws/login/cache/*.json`（`aws login`）: 中に期限の長い refresh token があります。消すときは、dev の端末で次を実行します（AWS を使うときに `aws login` し直す）。ファイルが残れば `rm` で消します。

  ```bash
  aws logout --all
  ```

- `mlbot-colab` は、下の「mlbot-colab の鍵」の手順を終えるまで NG です。

### 境界の確かめ（`verify-dev-boundary.sh`）

- 作業ユーザーが読める期限の長い GCP・AWS の資格情報は、どれも NG です。例外の一覧はありません。
- 決まった場所だけでなく、ホームの下のすべてのファイルを中身で探します（SA の鍵、`1//` で始まる Google の refresh token、`AKIA` で始まる AWS の期限のない access key。会話の記録・ログ・gcloud の `credentials.db` に残った消した行も見る）。2026-12-12 の dev で 12 万個・10 GB、約 45〜80 秒でした。
- 見ない所（名前と理由。`wsl/dev/verify-dev-boundary.sh` の `SKIP_*` と同じ）:

  | 見ない所 | 理由 |
  | --- | --- |
  | `node_modules`・`.venv`・`venv`・`site-packages`・`__pycache__`・`.mypy_cache`・`.ruff_cache`・`.pytest_cache`（どこにあっても）、`~/.cache`・`~/.npm`・`~/.nvm`・`~/.elan`・`~/.vscode-server`・`~/.local/share/uv` | 依存とキャッシュ。作り直せる物で、数と量の大半を占める |
  | `.git` | 圧縮されていて中身では探せない（commit に入れた鍵は、ここでは見つからない） |
  | 拡張子 `.parquet`・`.npz`・`.npy`・`.pkl`・`.pt`・`.bin`・`.gz`・`.zst`・`.zip`・`.whl`・`.png`・`.jpg`・`.so`・`.a`・`.o`・`.olean`・`.ilean`・`.pyc`、ELF の実行ファイル | 圧縮・数値のデータ・実行ファイル |
  | ディレクトリの symlink の先 | 先がホームの中なら、そこで見る。ホームの外のディレクトリは見ない（2026-12-12 の dev に、外を指すものは無い。ファイルの symlink は、外でも先を見る） |

  リポジトリのテストのファイルは除外していません（テストの鍵は実行のときに作るので、ファイルには現れない）。
- 圧縮した・base64 で包んだ・上の拡張子を付けた鍵は見つかりません。探すのは置き忘れで、隠した物ではありません。
- 中身を読めなかったファイル（権限が無くて作業ユーザーにも読めないものを除く）があれば、最後の行は「確かめられなかった」になります。
- 最後の行が、目標（この Issue）に届いているかの答えです。`期限の長い GCP・AWS の資格情報を作業ユーザーが読めるか: 読めない。目標に届いている` が出れば終わりです。GitHub・Modal・Claude・Codex のログインはこの確かめの外にあり、その 1 つ上の行に並べます（[infra-credentials.md](infra-credentials.md) の棚卸し）。

## sandbox ありの手動セッション（Claude Code 2.1.341 以降）

Claude Code 2.1.341 から、sandbox の中のコマンドは `~/.config/gcloud` などの保存済みのログインを読めません（Claude Code の changelog）。

- token の置き場所 `/run/gcp-sa-token` は隠される場所ではありません。shim は、`~/.config/gcloud` の設定が読めず `CLOUDSDK_CONFIG` も無く、呼び出し元が資格情報を渡さないときに、読み取り専用の `dev-infra-viewer` の token と project を環境変数で渡し、ファイルのログを止めて動かします（gcloud は設定のディレクトリに書けなくても動く。上の確かめ）。`--configuration=mlbot-colab` と明示した呼び出しには `mlbot-colab` の token（バケットへの書き込み）を渡します。`dev-deployer` の token は sandbox の中では渡しません（設定が読めないとき。使うのは hc のワーカー）。
- sandbox の中から作り直しは頼めません（unix socket に繋げない）。上の「期限と待ち」の最後の行。
- 通信先: gcloud は API ごとの host（`run.googleapis.com` の地域の host `asia-northeast1-run.googleapis.com`、`compute.googleapis.com`、`logging.googleapis.com` など）に繋ぎます。一つずつは並べられないので、sandbox の許可に `*.googleapis.com` を足します（下の手順 4）。足すと、sandbox の中のコマンドが Google のすべての API の host に繋げるようになります。今も `storage.googleapis.com`・`oauth2.googleapis.com`・`www.googleapis.com` は許していて、`storage.googleapis.com` だけで外へ持ち出す道はあるので、持ち出しの道が大きく増えるわけではありません。この設定は端末ごとの `~/.claude/settings.json` にあり、dotfiles は管理していないので、ユーザーが足します。
- 今 sandbox の外で動かしている gcloud の読み取り（`~/.claude/settings.json` の `excludedCommands` の `gcloud storage …`・`gcloud logging read *`・`gcloud run jobs describe *`）は、既定の設定と socket をそのまま使えます。

## 「採らない案」の 2 行との違い

[infra-credentials.md](infra-credentials.md) の「採らない案」の 2 行の、前半の理由に当たらない形にしました。後半は変わりません。

| 採らない案 | 採らない理由の前半 | 今回の形 | 変わらないこと |
| --- | --- | --- | --- |
| admin が短命のトークン（1 時間）を作って dev に渡す | 1 時間ごとに admin の起動と手作業が要る | 作るのは admin ではなく dev の root（systemd）で、手作業は要らない | 有効時間は 1 時間のまま延ばせない |
| 鍵のファイルは読ませず、CLI だけ使わせる | エージェントは同じユーザーとして動くので、CLI が読めるファイルは読める | 鍵を読むのは root で、作業ユーザー（エージェント）は token だけを読む | エージェントは token を通して SA の権限をすべて使える |

## ユーザーの手順

上から 1 行ずつ貼って実行します。1〜3 は Issue #107 の PR が main に入った後に行います。

### 1. dev の root で入れる（Windows の PowerShell）

```powershell
wsl -d dev -- git -C /home/issei/dotfiles-main pull --ff-only
wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh
wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh --apply
wsl -d dev -- bash -lc 'bash /home/issei/dotfiles-main/wsl/dev/verify-dev-boundary.sh'
```

- 2 行目は dry-run です（何も変えない。作業ユーザーとして gcloud の読み取り `auth list` を呼ぶことがあり、そのときは gcloud のログのファイルだけが増える）。表示の `(dry-run) …` の行が、上から順に次のものだけであることを確かめます。root で動かすスクリプトは作業ユーザーが書き換えられる checkout にあるので、dry-run の表示がこれと違えば `--apply` しないでください。
  1. root の側のファイル 6 つの `install`（`/usr/local/sbin/gcp-sa-token-refresh`、`/etc/systemd/system/gcp-sa-token-refresh.service`・`gcp-sa-token-refresh@.service`・`.socket`・`.timer`、`/etc/tmpfiles.d/gcp-sa-token.conf`）
  2. `install -d -m 0700 /etc/gcp-sa-token/keys`、`systemctl daemon-reload`、`systemd-tmpfiles --create …`、`systemctl enable --now` の socket と timer
  3. 鍵 2 つの写し（`install -m 0600 ~/.config/dev-infra/gcp-viewer-key.json …`・`~/.config/dev-deployer/gcp-deployer-key.json …`）。`hc-remote-runner` は「変更なし: 鍵がない」
  4. `systemctl start gcp-sa-token-refresh.service`（token を今すぐ作る）
  5. `(issei) ln -s /home/issei/dotfiles-main/.local/bin/gcloud /home/issei/.local/bin/gcloud`
  6. 鍵ごとに 2 行ずつ: 既定の gcloud の `auth revoke dev-infra-viewer@…` と `rm ~/.config/dev-infra/gcp-viewer-key.json`、deploy の gcloud の `auth revoke dev-deployer@…` と `rm ~/.config/dev-deployer/gcp-deployer-key.json`。設定に `auth/access_token_file` が残っていれば、その前に `gcloud --configuration <名前> config unset auth/access_token_file` も出る（今の dev には無い）

  gcloud の設定の `config set` は出ません（token は設定に書かない。上の「仕組み」）。
- 3 行目は、鍵を root の側に写し、すべての token を作れたことを確かめてから、`~/.local/bin/gcloud` のリンクを置き、作業ユーザーの側の鍵（鍵のファイルと gcloud の中の写し）を消します。token が作れない、またはリンクを置けない（別のものがある）ときは、作業ユーザーの側（gcloud・鍵・リンク）を変えずに止まります。何度実行しても同じ状態になります。
- 4 行目で、`gcloud の中に SA の鍵がある`・この 2 つの SA の鍵のファイルの NG が消え、`PATH で最初の gcloud は token を渡す shim` が OK になり、`gcloud の設定に auth/access_token_file がある` の NG が出なければ終わりです。ユーザー本人の ADC の NG は、下の「Colab のログイン」の手順で消えます。`mlbot-colab` の鍵の NG は「mlbot-colab の鍵」の手順で消えます。
- 2026-12-12 の後にこの手順を実行し直すと、ユーザー本人のログイン（ADC のファイル）があれば、下の「Colab のログイン」の切り替えも行います（その手順の dry-run の表示を確かめる）。

### 2. 確かめる（dev の端末。エージェントに頼んでもよい）

```bash
[ "$(gcloud auth print-access-token)" = "$(cat /run/gcp-sa-token/dev-infra-viewer/token)" ] && echo token-ok
gcloud run jobs list --region=asia-northeast1
CLOUDSDK_CONFIG=$HOME/.config/dev-deployer/gcloud gcloud run jobs list --region=asia-northeast1
CLOUDSDK_CONFIG=$HOME/.config/dev-deployer/gcloud gcloud builds list --limit=3
ls /etc/gcp-sa-token/keys
systemctl list-timers gcp-sa-token-refresh.timer
gcloud --configuration mlbot-colab storage ls gs://mlbot-data-first-impression-490413/remote/ >/dev/null && echo colab-config-ok
```

1 行目が `token-ok`（token の中身は表示しない）、2〜4 行目が成功、5 行目が `Permission denied`、6 行目に次の実行の時刻、7 行目が `colab-config-ok`（バケットへの書き込みに使う主体で読める）が出れば期待どおりです。`dev-deployer` の変える操作は、次の deploy のときに確かめます。起動の直後に効くかは、`wsl --terminate dev` の後に dev の端末を開いてすぐ 2 行目を実行して確かめます（30 秒以内に結果が出る）。

### 3. 鍵を作り直し、古い鍵を無効にする（Windows の PowerShell）

root の側に移した鍵は、今まで作業ユーザー（`mlbot-colab` は Colab の runtime も）が読めた鍵です。漏れていてもよいように、新しい鍵に替えて、古い鍵を使えなくします。行うのは `wsl/admin/rotate-dev-keys.sh` で、`mlbot-colab`・`dev-deployer`・`dev-infra-viewer` をまとめて扱います。SA・IAM は変えません。

先に「mlbot-colab の鍵」の手順（`setup-gcp-sa-token.sh --apply`）を済ませておきます。済んでいない、または古い鍵を持つ Colab の runtime が動いている間は、`mlbot-colab` だけを飛ばします（理由を `!` の行に出す）。

```powershell
wsl -d Ubuntu-24.04 -- git -C /home/issei/dotfiles pull --ff-only
wsl -d Ubuntu-24.04 -- bash /home/issei/dotfiles/wsl/admin/rotate-dev-keys.sh
wsl -d Ubuntu-24.04 -- bash /home/issei/dotfiles/wsl/admin/rotate-dev-keys.sh --apply
wsl --terminate Ubuntu-24.04
```

- 2 行目は dry-run です。何も変えず、作る鍵・無効にする鍵の ID・消すファイル・戻す 1 行を表示します。鍵の中身は表示しません。
- 3 行目は、SA ごとに次の順で行います。途中の確かめが通らなければ、その SA の鍵は何も無効にせずに止まります（ほかの SA は進む）。
  1. 新しい鍵を admin の `~/.config/gcp-key-rotation/`（0700、ファイルは 0600）に作る。
  2. dev の root に渡す（admin から Windows の `wsl.exe` で、`setup-gcp-sa-token.sh --install-key` を root として動かす。作業ユーザーの場所は通らない）。dev の側は、新しい鍵で token を作れることを別の場所で確かめてから、鍵と token を置き換える（動いている job から見て token の無い瞬間はない。作れなければ今の鍵と token のまま）。作ったばかりの鍵がまだ使えない間は、20 秒おきに 8 回まで渡し直す。
  3. 新しい鍵で作った token で、dev の `gcloud` の読み取りが通るかを確かめる（`--verify-key`）。
  4. その SA の、ほかの有効な鍵を全部無効にする（`keys disable`。消さない）。
  5. admin に残る一時の鍵と古い鍵のファイルを消す。鍵を持つのは dev の root だけになる。
- 同じスクリプトが最後に別の手順として、Search Console 用の鍵（`8a1e4dfe…`、Compute Engine の既定の SA）を無効にします。Codex の MCP サーバー `gsc` は動かなくなります。残すときは 2・3 行目に `--skip search-console` を付けます（`--skip` は SA の名前でも使える）。
- 終わると「まとめ」の 4 行がどれも `OK`、最後が「完了。…」になります。「終わっていない」があれば、その上の理由を直して 3 行目を実行し直します。終わったものは変えず、途中だったものは作った鍵で続けます。
- 戻すとき: 表示された `wsl -d Ubuntu-24.04 -- gcloud iam service-accounts keys enable <ID> …` の行を貼ると、その鍵がまた使えるようになります（実行し直しても表示する）。dev は新しい鍵で動き続けるので、戻すのは、古い鍵を使っている物が見つかったときだけです。
- 要らないと分かった無効の鍵を消すのは、急ぎません（消すと戻せない）。
- `hc-remote-runner` の鍵（`364c4ea0…`）は含めません。作業ユーザーが読めたことがないためです。dev の `~/.config/hc-remote` は 2026-11-23 21:51（日本時間）に作られてから一度も中身が変わっておらず、鍵はその後の 22:53 に admin で作られました。2026-12-12 にホーム全体を中身で探しても見つかっていません。

### 4. sandbox の手動セッションから gcloud の読み取りを通す（dev の端末、任意）

sandbox の外の普通の端末で実行します。1 行目で足し、2 行目で `True` が出ることを確かめます。

```bash
python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); l=d.setdefault("sandbox",{}).setdefault("network",{}).setdefault("allowedDomains",[]); "*.googleapis.com" in l or l.append("*.googleapis.com"); open(p,"w").write(json.dumps(d,ensure_ascii=False,indent=2)+"\n")' ~/.claude/settings.json
python3 -c 'import json,sys; print("*.googleapis.com" in json.load(open(sys.argv[1]))["sandbox"]["network"]["allowedDomains"])' ~/.claude/settings.json
```

そのあと、新しく開いた sandbox ありの Claude Code のセッションで `gcloud run jobs list --region=asia-northeast1` を実行させ、ジョブの一覧が出れば期待どおりです。戻すときは次の 1 行です。

```bash
python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); l=d["sandbox"]["network"]["allowedDomains"]; l[:]=[x for x in l if x!="*.googleapis.com"]; open(p,"w").write(json.dumps(d,ensure_ascii=False,indent=2)+"\n")' ~/.claude/settings.json
```

### 戻し方（Windows の PowerShell）

```powershell
wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh --uninstall
wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh --uninstall --apply
wsl -d dev -- bash -lc 'bash /home/issei/dotfiles-main/wsl/dev/verify-dev-boundary.sh'
```

root の側の鍵（3 で作り直していれば新しい鍵）と、ユーザー本人のログイン（下の「Colab のログイン」で移していれば）を作業ユーザーの元の場所（0600）に戻し、`~/.local/bin/colab` を uv tool の colab に戻し、gcloud に鍵を入れ直し（`activate-service-account`。設定に `auth/access_token_file` が残っていれば `config unset` も表示する）、root の側のファイル・systemd・`~/.local/bin/gcloud` のリンクを外します。`mlbot-colab` の鍵も `~/.config/mlbot/colab-sa.json` に戻り、`mlbot-remote` は自動で鍵の形に戻ります（手元だけ。runtime にはどちらでも token を渡す）。1 行目の dry-run で、戻すものを確かめてから 2 行目を実行します。戻した後の `verify-dev-boundary.sh` は、作業ユーザーが読める鍵を NG にします（戻した状態は Issue #107 の前の状態）。

## Colab のログイン（Issue #110）

dev でいちばん強い資格情報だった、ユーザー本人の Google のログイン（`~/.config/gcloud/application_default_credentials.json`、`type=authorized_user`。Colab CLI のために 2026-12-06 に作り、範囲に `cloud-platform` を含む。期限のない refresh token）を root の側に移します。作業ユーザー（エージェント）が読めるのは、root がそのログインから作る、範囲を Colab だけに絞った 1 時間の token だけになります。

- 得られるもの: token が漏れても、1 時間で切れ、GCP（`cloud-platform`）には届かない。届くのは Colab（runtime の作成・停止、compute units の消費、runtime の中のデータ）だけ。
- 得られないもの: 作業ユーザーは token で Colab を 1 時間ずつ使い続けられる。root の refresh token には `cloud-platform` が残る（root になれる人には見える）。

### 仕組み

```
root: /etc/gcp-sa-token/keys/colab-user.json（ADC のファイルをそのまま移したもの）
  │  gcp-sa-token-refresh が type=authorized_user を見分け、refresh token で
  │  範囲を openid・userinfo.email・colaboratory に絞った 1 時間の token を作る（作り直しのきっかけは上と同じ）
  ▼
/run/gcp-sa-token/colab-user/token・expiry（0640 root:issei）
  ▲
作業ユーザー:
  ~/.local/bin/colab（dotfiles の .local/bin/colab）: token のディレクトリがあれば、Colab CLI の Python で
    .local/libexec/colab-token.py を動かす。Colab CLI の ADC を読む関数（colab_cli.auth._get_adc_credentials）だけを、
    token のファイルを読む google.oauth2 の Credentials に差し替え、残りは Colab CLI のまま動かす。
    期限が近づくと refresh_handler がファイルを読み直す（残りが短ければ socket で作り直しを頼む）
  ~/.local/bin/gcloud（shim）: ADC のファイルが無く token のディレクトリがあるとき、
    `auth application-default print-access-token` に token を答える（mlbot-dev の runtime を生かす合図）
```

- Colab CLI（google-colab-cli 0.8.1）には token だけを受け取る口がありません。ADC の探し方（`GOOGLE_APPLICATION_CREDENTIALS`、gcloud の ADC のファイル、GCE の metadata server）は、どれも refresh token なしでは使えません（metadata server の形は、Colab CLI が最初の検証で `compute_engine` の資格情報を捨てるので使えない）。そのため CLI の 1 関数を包みます。google-auth の `Credentials(refresh_handler=…)` は、この用途（外から token を受け取る）のための口です。Colab CLI の版が上がってこの関数が無くなると、包む側が理由を出して終了コード 1 で止まります（別の資格情報で黙って動くことはない）。`~/.local/bin/colab` は今（2026-12-12）、uv tool の colab（`~/.local/share/uv/tools/google-colab-cli/bin/colab`）へのリンクで、切り替えの dry-run の 5 行目はこれを dotfiles の `.local/bin/colab` へのリンクに替えることを示します。切り替えた後に `uv tool upgrade`・`uv tool install --force` などでこのリンクが uv のものに戻ると（uv が上書きするか断るかは未確認）、Colab CLI はログインが見つからずに止まり（「No valid default credentials found」）、`verify-dev-boundary.sh` が `WARN  PATH で最初の colab が token で動かす wrapper ではない: /home/issei/.local/bin/colab（~/.local/bin/colab を dotfiles の .local/bin/colab へリンクする。docs/gcp-sa-token.md の「Colab のログイン」）` を出します。`setup-gcp-sa-token.sh --apply` を実行し直すと、確かめてからリンクを戻します。
- `~/.local/bin/colab` は、新しい Google のログインを始めません（2026-12-12 に `--auth` を付けない `colab sessions` がログインの画面を出したため）。Colab CLI の既定の `--auth oauth2` は、`cloud-platform` の範囲の期限のないログインを作業ユーザーの側に作ります。そこで、`--auth` が無ければ `--auth adc` を足し、`adc` 以外は理由を出して終了コード 2 で断ります。token のディレクトリがまだ無いとき（dev の起動の直後）も同じです。`~/.local/share/uv/tools/google-colab-cli/bin/colab` を絶対 path で呼ぶと、この守りは効きません。
- mlbot-dev の変更は要りません。mlbot-dev が使うのは、PATH の `colab --auth adc …` と `gcloud auth application-default print-access-token` の 2 つだけです（`src/mlbot/remote/colab_backend.py`）。
- 範囲を絞るのは、Google の token の窓口が refresh のときに元より狭い範囲（`scope`）を受け付けるからです（`gcloud auth application-default print-access-token --scopes=…` と同じ）。
- 作り直しのスクリプトは、token の窓口を `https://oauth2.googleapis.com/token` に固定し、鍵・ログインに書かれた `token_uri` を読みません。鍵・ログインは作業ユーザーの場所から写したものなので、書き換えられた宛先に root が refresh token や署名を送らないためです（SA の鍵にも効く）。作業ユーザーの場所のファイルを消すのは、root ではなく作業ユーザーとして行います。

### 確かめたこと（2026-12-12、読むだけの操作）

使い捨ての HOME と `CLOUDSDK_CONFIG` で、`bwrap` で `~/.config/gcloud`・`~/.config/colab-cli` を空に見せた（ログインを読めない）状態で、Colab の範囲だけの token で次が通りました（今の `wsl/dev/check-colab-token.sh --from-adc` と同じ内容）。token は、`gcloud auth application-default print-access-token --scopes=openid,…/userinfo.email,…/colaboratory` のものと、`gcp-sa-token-refresh` がログインのファイルをその場で読んで作ったものの 2 つで確かめ、tokeninfo で範囲に `cloud-platform` が無いことを確かめました。

- `colab --auth adc usage`: 残高と `Active assignments: 3`
- `colab --auth adc sessions`: 動いている runtime 3 つ（Colab CLI の設定は `use_public_api: false` で、`colab.research.google.com` の `/tun/m/…` を使う）
- `gcloud auth application-default print-access-token`（shim）: token のファイルと同じ値
- runtime を生かす合図の URL に存在しない endpoint で送ると、その token で 404（認証は通る）、壊れた token で 401。動いている runtime には送っていない
- 対照: 包まない `colab` と本物の `gcloud auth application-default print-access-token` は、ログインが見つからずに失敗した
- 動いている `mlbot-remote fetch --wait`（3 つ）は、PATH で `~/.local/bin/gcloud`・`~/.local/bin/colab` を使う

- runtime を作り直す流れ（2026-12-12、同じ条件で 1 回だけ）: mlbot-dev の `colab_backend.py` が Colab に取り上げられた runtime を作り直すときと同じ形で、`colab --auth adc new -s dotfiles-scopetest-034427`（GPU・high-mem なしの CPU の runtime 1 つ）→ `upload -s … <手元の小さな text> /content/dotfiles-scope-test.txt` → `exec -s … -f <1 行の print> --timeout 120`（送った中身が表示された）→ `stop -s …` が、どれも終了コード 0 で通り、`sessions` からテストの runtime が消えた。全体で 13 秒、残高は前後とも 60.49 units。ほかの session には触れず、Colab CLI の状態は使い捨ての HOME にだけ書かれた（本物の `~/.config/colab-cli/sessions.json` は更新時刻・大きさとも変わらなかった）。これで mlbot-dev が使う Colab CLI の 6 つの操作（`usage`・`sessions`・`new`・`upload`・`exec`・`stop`）と合図が、すべて `cloud-platform` なしの token で動くことを確かめた。切り替えの前の確かめ（`check-colab-token.sh`）は runtime を作らないので、`new`・`upload`・`exec`・`stop` は含めない（手順に runtime の作成は入れない）。

### ログインの情報が残っている所（2026-12-12、読むだけで調べた）

| 場所 | 中身 | 扱い |
| --- | --- | --- |
| `~/.config/gcloud/application_default_credentials.json` | refresh token | root に移し、作業ユーザーの側から消す |
| `~/.config/gcloud/logs/2026.12.06/13.34.08.060190.log` | 今の refresh token と同じ値（2 か所） | 切り替えのときに消す（`setup-gcp-sa-token.sh` が、ログインと同じ refresh token が書かれたファイルを `~/.config/gcloud`・`~/.config/colab-cli` から探して消す） |
| gcloud のほかのログ（約 1,250 ファイル） | access token の形の文字列 | 1 時間で切れるので消さない |
| `~/.config/gcloud/access_tokens.db` | ユーザーの access token の行 1 つ（2026-12-06 に期限切れ） | 使えないので変えない |
| `~/.config/gcloud/credentials.db` | SA の行 1 つ（`mlbot-colab`） | 「mlbot-colab の鍵」の手順で消す |
| `~/.config/colab-cli/` | token・refresh token の形の文字列はない。`sessions.json` に runtime ごとの接続用の token | 変えない（Colab CLI が runtime に繋ぐのに使う） |

`verify-dev-boundary.sh` は、ホームの下のどこかに refresh token の形（`1//` で始まる）の文字列が書かれたファイルがあれば NG を出します（上の「境界の確かめ」）。

- 提案（ユーザーが決める。この Issue では行わない）: 切り替えても、2026-12-06 から切り替えまでの間に作業ユーザーが読めた refresh token は、Google の側で取り消すまで使えます（`cloud-platform` を含む）。SA の鍵の手順 3（古い鍵を admin で作り直す）に当たるものとして、ログインし直して古い refresh token を取り消し、新しいログインを作業ユーザーの場所を通さずに root に渡す手順が要ります。取り消しが同じ client（Google Cloud SDK）の admin の gcloud のログインまで切るかは未確認なので、別の Issue で確かめてから決めます。

### `cloud-platform` をログインから外せるか

- 外せません（gcloud を使う限り）。`gcloud auth application-default login` は、`--scopes` に `cloud-platform` が無いと「cloud-platform scope is required but not requested」で止まります（gcloud 565.0.0 の `surface/auth/application_default/login.py`）。Colab CLI 自身のログイン（`--auth oauth2`）も `cloud-platform` を求めます。
- そのため、root が token を作るときに範囲を絞ります（上）。作業ユーザーに届く token には `cloud-platform` がありません。
- 提案（ユーザーの作業、別の Issue）: refresh token からも外すには、自分の OAuth client で、gcloud を使わずに Colab の範囲だけのログインを作ります。

### 動いている Colab の job

止めずに切り替えられる見込みです。`mlbot-remote` は `colab` と `gcloud` を呼ぶたびに新しいプロセスを起こして PATH で探し、資格情報を持ち続けません。切り替えた後の呼び出しから token に替わります。runtime の側は `mlbot-colab` で動き、このログインの切り替えでは変わりません。`setup-gcp-sa-token.sh --apply` は、(1) root の token で見張りの 1 周を確かめ、(2) `~/.local/bin/colab` を 1 回の rename で包む形に替え（colab が無い瞬間を作らない）、(3) ADC のファイルとログを消します。どの時点でも `colab` と合図の token の取得は動きます（(2) の前は ADC、後は token）。動いている `mlbot-remote` が `~/.local/bin` の gcloud・colab を使わない（PATH で `/usr/bin` が先）と、(1) の確かめが NG を出して切り替えません。

### ユーザーの手順（Windows の PowerShell。切り替える時刻はユーザーが決める）

この Issue の PR が main に入った後に、上から 1 行ずつ貼って実行します。

```powershell
wsl -d dev -- git -C /home/issei/dotfiles-main pull --ff-only
wsl -d dev -- bash -lc 'bash /home/issei/dotfiles-main/wsl/dev/check-colab-token.sh --from-adc'
wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh
wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh --apply
wsl -d dev -- bash -lc 'bash /home/issei/dotfiles-main/wsl/dev/verify-dev-boundary.sh'
wsl -d dev -- bash -lc 'colab --auth adc sessions'
```

- 2 行目は切り替えの前の確かめです（何も変えない）。今のログインから Colab の範囲だけの token を 1 つ作り（一時ディレクトリに置き、終わりに消す）、ログインを隠した使い捨ての HOME で、見張りの 1 周（`colab usage`・`colab sessions`・合図の token の取得と認証）と、動いている `mlbot-remote` の PATH を確かめます。全部 `OK` で、最後に「見張りの 1 周が、ログインを読めない状態で token だけで通った」が出れば進みます。
- 3 行目は dry-run です。2026-12-12 に #107 を入れた dev では、`(dry-run) …` の行が次のものだけであることを確かめます（root で動かすスクリプトは作業ユーザーが書き換えられる checkout にあるので、違えば `--apply` しない）:
  1. `install -m 0755 …/wsl/dev/gcp-sa-token/gcp-sa-token-refresh /usr/local/sbin/gcp-sa-token-refresh`（作り直しのスクリプトの更新）
  2. `install -m 0600 /home/issei/.config/gcloud/application_default_credentials.json /etc/gcp-sa-token/keys/colab-user.json`
  3. `systemctl start gcp-sa-token-refresh.service`
  4. `(issei) bash /home/issei/dotfiles-main/wsl/dev/check-colab-token.sh --token-dir /run/gcp-sa-token/colab-user`（root の token での確かめ。通らなければ 5〜7 を行わない）
  5. `(issei) ln -s /home/issei/dotfiles-main/.local/bin/colab /home/issei/.local/bin/colab`（今のリンクは uv tool の colab）
  6. `(issei) rm /home/issei/.config/gcloud/application_default_credentials.json`
  7. `(issei) rm /home/issei/.config/gcloud/logs/2026.12.06/13.34.08.060190.log`（ログインの refresh token が書かれている）
- 4 行目は、token を作れない、確かめが通らない、`~/.local/bin/colab` が uv tool の colab へのリンクでない、のどれかなら、作業ユーザーの側の Colab（ログイン・リンク・ログ）を変えずに止まります。何度実行しても同じ状態になります。
- 5 行目で、`ユーザー本人のもの` と `Google のログインの refresh token` の NG が消え、`PATH で最初の colab は token で動かす wrapper` と `ユーザー本人のログイン colab-user（Colab 用）は root の側にあり` が OK になれば終わりです。6 行目で動いている runtime が見えることを確かめます。その後も、`mlbot-remote fetch --wait` のログに合図の失敗が出ていないかを見ます。

### 戻し方（Windows の PowerShell）

```powershell
wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh --uninstall-login
wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh --uninstall-login --apply
wsl -d dev -- bash -lc 'colab --auth adc usage'
```

1 行目の dry-run で戻すものを確かめ、2 行目で、ログインを元の場所（0600）に戻し、`~/.local/bin/colab` を uv tool の colab に戻し、root の側のログインと Colab の token を消します。SA の token（#107）はそのままです。3 行目で残高が出れば、Colab は切り替える前の形で動いています。消したログのファイルは戻りません（ログなので要らない）。全部（#107 も）戻すときは、上の「戻し方」の `--uninstall` です（ログインも戻す）。

### dev では確かめられないこと（root が要る）

Colab の操作そのもの（6 つと合図）は上で確かめました。残るのは、`setup-gcp-sa-token.sh --apply` の中で、root から作業ユーザーとして `check-colab-token.sh` を動かせること（`runuser` の下の `bwrap`）、systemd の service がログインから token を作れること（作り直しのスクリプトそのものは、作業ユーザーの権限で、ログインのファイルをその場で読んで確かめた）。上の手順の 4〜6 行目で確かめます。

## mlbot-colab の鍵（Issue #107）

mlbot-dev の `mlbot-remote` は、Colab の job の入力・途中の保存・結果を Cloud Storage のバケットで受け渡します。その SA `mlbot-colab` の鍵は、作業ユーザーが読めるファイルにあり、Colab の runtime にも上げていました。これを token にします。鍵を読めるのは dev の root だけになり、作業ユーザーも runtime も 1 時間の token しか持ちません。

### 仕組み

```
root: /etc/gcp-sa-token/keys/mlbot-colab.json → /run/gcp-sa-token/mlbot-colab/token・expiry（上の仕組みのまま。10 分ごと、残り 45 分で作り直す）
  ▼
作業ユーザー: mlbot-remote（run・fetch --wait・--detach の見張り）
  - 手元の gcloud storage: CLOUDSDK_AUTH_ACCESS_TOKEN_FILE でこの token を使う
  - runtime の token の残りが 45 分を切ったら、新しい token を送る（colab upload。30 秒ごとの確かめの中）
  ▼
Colab の runtime: /content/mlbot-token.json（送られた token と期限の JSON）
  → 全体が読めたときだけ /content/mlbot/token に 1 回の rename で置き換える → gcloud は呼ばれるたびにこれを読む
```

- runtime の token の残りは、手元と root が動いている間は約 34 分より短くなりません（45 分 − timer の 10 分 − 確かめの間隔）。発行の側（残り 45 分で作り直す）を早める必要はありません。残りが 25 分より短い token しか手元に無いとき（root の作り直しが失敗している）は、runtime を立てません。
- 手元が止まっている間（PC のスリープ・再起動・見張りの終了）は、新しい token が届きません。runtime の計算は続き、バケットへの読み書きだけが、次の token が届くまで待ちます（30 秒ごとに見る）。計算が終わっていれば結果を持ったまま待ちます（CPU は最大 12 時間、GPU は 1 時間）。手元が戻ると、見張りが最初の確かめで token を送り、たまった分が書き戻されます。
- その間に runtime が Colab に回収されると、**最後にバケットへ書けた途中の保存より後の計算**を失います（途中の保存の無いコマンドは全部）。`--high-mem` の runtime は約 3 時間で回収されるので、起動してすぐ手元が止まると最大で約 2.4 時間分です。前の形（runtime が鍵を持つ）では、手元が止まっていても保存は続きました。
- PC を再起動した後は、見張りが戻りません。`mlbot-remote fetch --wait <job>` を打ち直すと、token を送って待ち直します。
- mlbot-dev は、`/run/gcp-sa-token/mlbot-colab` があれば token を、無ければ今までの鍵のファイルを手元で使います。runtime にはどちらのときも token だけを渡します（鍵のときは、手元で鍵から 1 時間の token を作って送る）。そのため、2 つの PR のどちらが先に main に入っても、下の root の手順の前でも後でも job は動きます。

### 確かめたこと（2026-12-12、時刻は UTC）

root の手順の前なので、root の側は、今の鍵から 1 時間の token を 10 分ごとに作る手元の script で真似ました。job の側からは鍵のファイルと gcloud のログインを見えなくし（空のディレクトリを重ねた）、途中の保存を 60 秒ごとに書いて 9,300 秒眠るだけの job を、CPU 標準の runtime 1 本で動かしました（04:58〜07:41）。

| 場面 | 結果 |
| --- | --- |
| token の期限をまたぐ | 最初の token の期限は 05:52:36。見張りが期限の前に新しい token を 3 回送り（期限は 06:08:06・06:28:06・06:48:06）、途中の保存は 05:08・05:18・05:29・05:39・05:49・**05:59:23** と約 10 分ごとにバケットに届いた |
| 手元が 65 分止まる（06:03 に見張りを止めた。token も runtime を生かす合図も届かない） | 最後の token の期限（06:48:06）までは書けた（最後は 06:39:48）。その後は書けず、計算は続いた。07:08:09 に見張りを戻すと、**31 秒で**新しい token が届き、たまった分が書けた。同じ runtime のまま |
| 期限の切れた token を持ったまま計算が終わる（07:08 に、05:52 に切れた token を置いた） | 計算は 07:34:07 に終わり、結果は 07:40:37 になってもバケットに無かった（runtime が持って待った）。07:40:39 に見張りを戻すと 77 秒で結果を持ち帰り、runtime は解放された |

- 使ったのは約 0.22 units（単価 0.08 units/時 × 2 時間 43 分の計算。残高の差には、ほかに動いていた runtime の分が混ざる）。runtime とバケットの試しの物は消しました。
- 手元に持ち帰った job の記録・`job.json`・ログ・出力を、消す前に中身で検索し、鍵も token も入っていませんでした。
- job とは別に、sandbox を真似た環境（bwrap で `~/.config/gcloud` と `~/.config/mlbot` を空にした）で、`gcloud --configuration=mlbot-colab storage` の `ls`・`cp`・`cat`・`rm` が token で動きました。
- 確かめていないもの: root で動かす下の手順そのもの（一時のディレクトリでのテストだけ）と、PowerShell から鍵を渡す 1 行。

### ユーザーの手順

2 つの PR（dotfiles・mlbot-dev）が main に入り、**鍵を使う前のコードの Colab の job が動いていないとき**に行います。動いていれば、3 行目の `--apply` が何も変えずに止まります。token に対応したコード（mlbot-dev#666 より後）で出した job は、動いたままでかまいません（`mlbot-remote` は呼び出しのたびに token の置き場所を先に見て、runtime は初めから token だけを持つ）。

Windows の PowerShell で、上から 1 行ずつ:

```powershell
wsl -d dev -- bash -c 'git -C /home/issei/dotfiles-main pull --ff-only && git -C /home/issei/mlbot-dev pull --ff-only'
wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh
wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh --apply
wsl -d dev -- bash -lc 'gcloud --configuration=mlbot-colab storage ls gs://mlbot-data-first-impression-490413/remote/ && bash /home/issei/dotfiles-main/wsl/dev/verify-dev-boundary.sh'
```

- 2 行目は dry-run です。今の dev（2026-12-12。`dev-infra-viewer`・`dev-deployer`・Colab のログインは移し終えている）では、`(dry-run) …` の行が次の 6 行だけです。違えば 3 行目を実行しないでください。

  ```
  (dry-run) install -m 0600 /home/issei/.config/mlbot/colab-sa.json /etc/gcp-sa-token/keys/mlbot-colab.json
  (dry-run) systemctl start gcp-sa-token-refresh.service（token を今すぐ作る）
  (dry-run) (issei) CLOUDSDK_CONFIG=/home/issei/.config/gcloud gcloud auth revoke mlbot-colab@first-impression-490413.iam.gserviceaccount.com（手元の資格情報を消すだけ。GCP の鍵は消えない）
  (dry-run) rm /home/issei/.config/mlbot/colab-sa.json（root の側に写した。古い鍵は admin で無効にする）
  (dry-run) (issei) VACUUM /home/issei/.config/gcloud/credentials.db（消した鍵の中身が読める形で残っているので、作り直して消す）
  (dry-run) (issei) VACUUM /home/issei/.config/dev-deployer/gcloud/credentials.db（消した鍵の中身が読める形で残っているので、作り直して消す）
  ```

  `! …` の行と `(dry-run) --apply はここで止まる` が出たら、鍵を使っているかもしれないもの（token に対応する前のコードの `mlbot-remote`、記録に token で動くと書かれていない `mlbot-…` か名前の分からない Colab の runtime、Colab の一覧が読めない、token に対応する前の mlbot-dev）がその行に出ています。job が終わるのを待ってからやり直します。main を取り込んでいない worktree から job を出すと、また増えます。
- 3 行目は、鍵を root の側に写して token を作れたことを確かめ、もう一度、鍵を使うものが動いていないことを確かめてから、作業ユーザーの側の鍵（ファイルと gcloud の中の写し）を消します。何度実行しても同じ状態になります。
- 4 行目で、バケットの一覧が出て、`mlbot-colab` の NG が消えれば終わりです。最後の行は、`~/.config/gsc-mcp` の鍵と `~/.aws/login/cache` が残っている間は「読める（…）。目標に届いていない」です（上の「まだ token にしていない鍵」）。
- 切り替えた後は、main を取り込んでいない古い worktree の `mlbot-remote` は、Colab の job を新しく出せません（「no service account key」で止まる）。新しいコードで出した job を待つこと（`fetch --wait`）も、token を送れないのでできません。その worktree に main を取り込みます。

戻し方（この SA だけを戻す口は無く、上の「戻し方」で全部の SA を戻す）:

```powershell
wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh --uninstall --apply
```

### 古い鍵を無効にする

今の鍵は、作業ユーザーと Colab の runtime が読めたものです。上の手順の後に、「ユーザーの手順」の 3（`rotate-dev-keys.sh`）で新しい鍵に替え、古い鍵を無効にします。

## 鍵の作り直し・無効化（これから）

- 作り直す: 上の手順 3 の行をそのまま実行します。`rotate-dev-keys.sh` は、作り直してから 90 日より新しい鍵は変えず、それより古い鍵・無効にした鍵・作業ユーザーの側から root に移した鍵だけを作り直します。`verify-dev-boundary.sh` は、root の鍵の日付（`/run/gcp-sa-token/<名前>/key_mtime`）が 90 日より古いと `WARN` を出します（環境変数 `DEV_KEY_MAX_AGE_DAYS` で変えられる）。
- すぐ止める（漏れたと思われるとき、admin）: 鍵を無効にする（`gcloud iam service-accounts keys list --iam-account=<SA> --managed-by=user` で ID を見て、`gcloud iam service-accounts keys disable <鍵の ID> --iam-account=<SA>`。そのあと `rotate-dev-keys.sh --apply` が新しい鍵を作る）か、SA を無効にする（[deploy.md](deploy.md) の「止め方・鍵」）。どちらも新しい token は作れなくなります。作り済みの token は Google の文書に取り消す方法が書かれておらず、最大 1 時間使える場合があるものとして扱います。
- `hc-remote-runner` の鍵を dev に置き直すとき: 鍵は作業ユーザーの場所ではなく root に渡します（`wsl -d Ubuntu-24.04 -- sh -c 'cat ~/.config/hc-remote/gcp-key.json' | wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh --install-key hc-remote-runner --apply`）。そのあと dev で [hc-remote-gcp.md](hc-remote-gcp.md) の「専用の gcloud 設定を作る」の `config set` を行います（`activate-service-account` も `auth/access_token_file` もしない。token は shim が `CLOUDSDK_CONFIG=~/.config/hc-remote/gcloud` の呼び出しに渡す）。

## テスト

- `tests/test_gcp_sa_token_refresh.py`: その場で作った RSA の鍵と手元の作り物の token の窓口で、JWT の署名・claims、token のファイルの権限、残りが十分なら作り直さないこと、失敗時に秘密を出さないこと。
- `tests/test_setup_gcp_sa_token.sh`: 一時ディレクトリの root・HOME と作り物の `runuser`・`systemctl`・`gcloud` で、dry-run が変更を全部表示して何も変えないこと、2 回目の `--apply` が何も変えないこと、移せない鍵・token が作れないときに作業ユーザーの鍵と設定を変えずに止まること、`--install-key`・`--uninstall`。`mlbot-colab` は、上の dry-run の表示のとおりに出ること、鍵を使っているかもしれない `mlbot-remote`・runtime があれば何も変えずに止まること、`credentials.db` から消した鍵の残りを消すこと。
- `tests/test_rotate_dev_keys.sh`: 作り物の gcloud と `wsl.exe` で、dry-run が何も変えないこと、新しい鍵の確かめが通った後にだけ古い鍵を無効にすること、途中で止まった後に実行し直すと続きから行うこと、終わった後は何も変えないこと、鍵の中身を表示しないこと。
- `tests/test_gcloud_shim.sh`: 設定のディレクトリに対応する token を渡すこと、呼び出し元が自分の資格情報（鍵・account・なりすまし・token・表にない configuration・別の account・表にない設定・ADC）を渡すと token を渡さないこと、残りが短ければ作り直しを頼むこと、待ちの上限、sandbox のときの環境変数。
- `tests/test_verify_dev_boundary.sh`: 作業ユーザーが読める期限の長い資格情報の NG（例外なし、場所によらない、`credentials.db`・ログ・AWS の cache を含む）と最後の行、取り違えないもの（base64 の途中、公開の説明文）、設定の `auth/access_token_file` の NG、PATH で最初の gcloud が shim か、token の権限・期限・鍵の日付。refresh token の形の文字列が書かれたファイルの NG、ログインを移した後に PATH で最初の colab が wrapper か（Issue #110）。
- Issue #110 で足したもの: `tests/test_gcp_sa_token_refresh.py` にログイン（`authorized_user`）から範囲を絞った token を作ること、`tests/test_gcloud_shim.sh` に ADC を移した後の `auth application-default print-access-token`、`tests/test_setup_gcp_sa_token.sh` にログインの移し替え（dry-run、確かめが通らなければ変えない、2 回目は変えない、`--uninstall-login`・`--uninstall`）、`tests/test_colab_token.py`（`.local/bin/colab` と `.local/libexec/colab-token.py` を作り物の Colab CLI で）。

## dev では確かめられないこと（root が要る）

dev の作業ユーザーは root になれないので、次は上の手順 1〜3 の後に確かめます: systemd の unit が動くこと（`ProtectSystem=strict` の下で `/run/gcp-sa-token` に書けること、socket の権限）、起動の直後・スリープ明けの最初の gcloud、`dev-deployer` の token での読み取り（手順 2）、`mlbot-colab` の切り替え（上の「mlbot-colab の鍵」の手順）、sandbox の中の gcloud（手順 4）。

`rotate-dev-keys.sh` も、次は実機で確かめていません: admin から `wsl.exe --cd / -d dev -u root --exec bash …` で dev の root を呼べること（PowerShell の引用符と PowerShell の pipe は使わない）、標準入力に渡した鍵が `wsl.exe` を通って壊れずに届くこと（壊れていれば、dev の側が鍵として読めずに断り、古い鍵のまま止まる）、admin の gcloud での鍵の作成・無効化、作ったばかりの鍵が使えるまでの時間。1 つ目は 2 行目の dry-run で分かります（dev の root を読むだけで呼ぶ）。読み取りの確かめ（`--verify-key`）の gcloud のコマンドは、2026-12-12 の dev で `dev-deployer`・`dev-infra-viewer` の token で通りました。
