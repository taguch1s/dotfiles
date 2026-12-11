# dev の GCP の SA は、鍵ではなく 1 時間で切れる token で使う（Issue #107）

dev の作業ユーザー（エージェント）が読める GCP の SA の資格情報を、1 時間で切れる access token だけにします。token は dev の root が SA の鍵から作り直し、鍵は root だけが読める所に置きます。資格情報の決まりの全体は [infra-credentials.md](infra-credentials.md) にあります。

- 得られるもの: dev から資格情報が漏れても、1 時間で使えなくなる。今までの鍵は、admin で無効にするまで使えた。
- 得られないもの: dev のセッションがその SA の権限で行うことは止まらない。「SA の権限が、そのまま被害の上限になる」は変わらない。dev の root は鍵を読めるので、root になれる人（Windows 側の `wsl -d dev -u root`）には鍵が見える。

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

token は gcloud の設定（`auth/access_token_file`）には書きません。gcloud はこの設定を、呼び出し元が渡す鍵（`CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE`・`--credential-file-override`）より優先するので、設定に書くと、Colab の鍵で動く mlbot-dev の呼び出しまで `dev-infra-viewer`（読み取りだけ）で動いて書き込めなくなります。環境変数 `CLOUDSDK_AUTH_ACCESS_TOKEN_FILE` も同じく鍵より優先されるので、shim は次のどれかがあれば token を渡しません（呼び出し元の主体のまま動く）:

- フラグ `--credential-file-override`・`--account`・`--impersonate-service-account`・`--access-token-file`・`--flags-file`（中身は読まないので、あれば渡さない）。`--` より後（`compute ssh` が ssh に渡す引数）は見ない
- 既定の設定の `auth/credential_file_override`・`auth/impersonate_service_account`・`auth/access_token_file`
- `auth application-default …`（ユーザー本人の ADC を使う。Colab の runtime を生かす合図）
- 環境変数 `CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE`・`CLOUDSDK_CORE_ACCOUNT`・`CLOUDSDK_AUTH_IMPERSONATE_SERVICE_ACCOUNT`・`CLOUDSDK_AUTH_ACCESS_TOKEN_FILE`（空は無いのと同じ）
- `default` 以外の configuration（`--configuration`・`CLOUDSDK_ACTIVE_CONFIG_NAME`・`gcloud config configurations activate`）
- 設定の `account` が、その設定の token の SA 以外（ユーザーが別の主体を選んでいる）
- 下の表にない設定のディレクトリ（`CLOUDSDK_CONFIG`）

呼び出し元が渡した token（`--access-token-file`・`CLOUDSDK_AUTH_ACCESS_TOKEN_FILE`）が `/run/gcp-sa-token` の下なら、替えずに残りだけ確かめます。shim を通らずに `/usr/bin/gcloud` を絶対 path で呼ぶと、既定の設定には資格情報が無いので「does not have any valid credentials」で止まります（別の SA で動くことはない）。鍵を渡す呼び出しは、絶対 path でも今のまま動きます。

| 名前（token） | shim が token を渡す gcloud の設定のディレクトリ（configuration は `default`） | 鍵（移す前の場所） |
| --- | --- | --- |
| `dev-infra-viewer` | 既定の `~/.config/gcloud` | `~/.config/dev-infra/gcp-viewer-key.json` |
| `dev-deployer` | `CLOUDSDK_CONFIG=~/.config/dev-deployer/gcloud` | `~/.config/dev-deployer/gcp-deployer-key.json` |
| `hc-remote-runner` | `CLOUDSDK_CONFIG=~/.config/hc-remote/gcloud` | `~/.config/hc-remote/gcp-key.json`（今の dev には無い。置き直すときは下の「鍵を dev に渡す」） |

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
| mlbot-dev の `mlbot-remote` の colab backend（`src/mlbot/remote/colab_backend.py`・`gcs_store.py`。code・mirror の upload、sync） | PATH（`configs/remote.toml` の `[backends.colab]` に `gcloud` は無く、既定の `gcloud`） | `CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE=~/.config/mlbot/colab-sa.json` | `mlbot-colab` の鍵（今のまま） | 鍵のまま（下）。shim は token を渡さない（上の確かめ。絶対 path でも同じ） |
| 同じく、Colab の runtime を生かす合図（`gcloud auth application-default print-access-token`） | PATH | ユーザー本人の ADC | ADC（今のまま） | shim は `auth application-default` に token を渡さない。`CLOUDSDK_AUTH_ACCESS_TOKEN_FILE` があっても ADC の token が返ることも確かめた |
| mlbot-dev の `deploy/recorder/beat.sh`（`ws-alive-beat.service`） | PATH（systemd の user service の PATH なら `/usr/bin/gcloud`） | 専用の `CLOUDSDK_CONFIG=~/.config/mlbot/gcloud` と `CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE` | `ws-alive` の鍵（今のまま。dev には無い） | 変わらない（shim の表にない設定。どちらの呼び方でも鍵で動く） |
| 既定の設定の `mlbot-colab` の configuration（`gcloud --configuration mlbot-colab …`） | PATH | `default` 以外の configuration | `mlbot-colab`（gcloud の中の鍵、今のまま） | 鍵のまま（下）。shim は token を渡さない |
| Codex の MCP サーバー `gsc`（`npx mcp-server-gsc`、`GOOGLE_APPLICATION_CREDENTIALS` で鍵を指す） | gcloud を使わない | 鍵のファイル | `~/.config/gsc-mcp/search-console-sa.json` の SA（project は `first-impression-490413`） | 鍵のまま（下） |

### 鍵のまま残すもの（ユーザーが決める）

- `mlbot-colab`（`~/.config/mlbot/colab-sa.json` と、既定の `~/.config/gcloud` の中の写し）: `mlbot-remote` が鍵を Colab の runtime に上げ、runtime はそれで 1 回最大 11 時間（`slice_hours`）の間 Cloud Storage を読み書きする。1 時間の token は runtime の中で作り直せない。token にするには mlbot-dev の作りを変える（runtime に鍵を渡さず、手元から token を送り続けるなど）。
- `gsc-mcp`（`~/.config/gsc-mcp/search-console-sa.json`、2026-07 のもの）: MCP サーバーが Google の認証ライブラリに鍵のファイルを直接渡す。認証ライブラリの `GOOGLE_APPLICATION_CREDENTIALS` には、決まった token を読む形が無い。token にするには MCP サーバーを替える。
- この仕組みを入れた後も、この 2 つは入れる前と同じ主体で動きます（shim は鍵を渡す呼び出しに token を渡さず、gcloud の設定にも token を書かない）。手順 2 の最後の 2 行で、Colab の鍵の読み取りが通ることを確かめます。
- `verify-dev-boundary.sh` は、この 2 つを NG にせず `WARN` で毎回出します。権限と使い道を確かめ、使っていなければ admin で鍵を消す・残すなら作り直す、をユーザーが決めます（Issue #107 のコメント）。

## sandbox ありの手動セッション（Claude Code 2.1.341 以降）

Claude Code 2.1.341 から、sandbox の中のコマンドは `~/.config/gcloud` などの保存済みのログインを読めません（Claude Code の changelog）。

- token の置き場所 `/run/gcp-sa-token` は隠される場所ではありません。shim は、`~/.config/gcloud` の設定が読めず `CLOUDSDK_CONFIG` も無く、呼び出し元が資格情報を渡さないときに、読み取り専用の `dev-infra-viewer` の token と project を環境変数で渡し、ファイルのログを止めて動かします（gcloud は設定のディレクトリに書けなくても動く。上の確かめ）。`dev-deployer` の token は sandbox の中では渡しません（設定が読めないとき。使うのは hc のワーカー）。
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
- 4 行目で、`gcloud の中に SA の鍵がある`・`作業ユーザーが読める SA の鍵のファイルがある` の NG が消え、`PATH で最初の gcloud は token を渡す shim` が OK になり、`gcloud の設定に auth/access_token_file がある` の NG が出なければ終わりです。ユーザー本人の ADC の NG と、鍵のまま残す 2 つの `WARN` は残ります（Issue #107 のコメントの案）。

### 2. 確かめる（dev の端末。エージェントに頼んでもよい）

```bash
[ "$(gcloud auth print-access-token)" = "$(cat /run/gcp-sa-token/dev-infra-viewer/token)" ] && echo token-ok
gcloud run jobs list --region=asia-northeast1
CLOUDSDK_CONFIG=$HOME/.config/dev-deployer/gcloud gcloud run jobs list --region=asia-northeast1
CLOUDSDK_CONFIG=$HOME/.config/dev-deployer/gcloud gcloud builds list --limit=3
ls /etc/gcp-sa-token/keys
systemctl list-timers gcp-sa-token-refresh.timer
CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE=$HOME/.config/mlbot/colab-sa.json gcloud storage ls gs://mlbot-data-first-impression-490413/remote/ >/dev/null && echo colab-ok
gcloud --configuration mlbot-colab storage ls gs://mlbot-data-first-impression-490413/remote/ >/dev/null && echo colab-config-ok
```

1 行目が `token-ok`（token の中身は表示しない）、2〜4 行目が成功、5 行目が `Permission denied`、6 行目に次の実行の時刻、7・8 行目が `colab-ok`・`colab-config-ok`（Colab の鍵が入れる前と同じ主体で読める。mlbot-dev の `mlbot-remote` の colab backend の形）が出れば期待どおりです。7 行目が 401 などで失敗したら、Colab の job を止めないよう、すぐ下の「戻し方」を実行します。`dev-deployer` の変える操作は、次の deploy のときに確かめます。起動の直後に効くかは、`wsl --terminate dev` の後に dev の端末を開いてすぐ 2 行目を実行して確かめます（30 秒以内に結果が出る）。

### 3. 古い鍵を admin で作り直す（admin と Windows の PowerShell）

1 で root の側に写した鍵は、今まで作業ユーザーが読めていた鍵です。漏れていてもよいように、admin で新しい鍵を作って dev の root に直接渡し、古い鍵を消します（新しい鍵は作業ユーザーの場所を通らない）。1 の `auth revoke` は gcloud の中の写しを消しますが、gcloud のデータベースのファイルには消した行の残りが読める形で残ることがあるので、古い鍵を使えなくするのはこの手順です。SA・IAM は変えません。`dev-deployer` の例です。`dev-infra-viewer` は、path を `~/.config/dev-infra/gcp-viewer-key.json`、SA を `dev-infra-viewer@…`、`--install-key` の名前を `dev-infra-viewer` に読み替えて、同じことを行います。

admin（`Ubuntu-24.04`）の端末:

```bash
mv ~/.config/dev-deployer/gcp-deployer-key.json ~/.config/dev-deployer/gcp-deployer-key.old.json
(umask 077; gcloud iam service-accounts keys create ~/.config/dev-deployer/gcp-deployer-key.json --iam-account=dev-deployer@first-impression-490413.iam.gserviceaccount.com --project=first-impression-490413)
```

Windows の PowerShell（新しい鍵を dev の root に渡す）:

```powershell
wsl -d Ubuntu-24.04 -- sh -c 'cat ~/.config/dev-deployer/gcp-deployer-key.json' | wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh --install-key dev-deployer --apply
wsl -d dev -- bash -lc 'CLOUDSDK_CONFIG=$HOME/.config/dev-deployer/gcloud gcloud run jobs list --region=asia-northeast1'
```

2 行目が成功したら、admin の端末で古い鍵を消し、admin を止めます:

```bash
gcloud iam service-accounts keys delete "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["private_key_id"])' ~/.config/dev-deployer/gcp-deployer-key.old.json)" --iam-account=dev-deployer@first-impression-490413.iam.gserviceaccount.com --quiet
rm ~/.config/dev-deployer/gcp-deployer-key.old.json
gcloud iam service-accounts keys list --iam-account=dev-deployer@first-impression-490413.iam.gserviceaccount.com --managed-by=user
```

最後の行で、ユーザーが作った鍵が 1 つだけになっていることを確かめ、Windows の PowerShell で `wsl --terminate Ubuntu-24.04` を実行します。`--install-key` は、標準入力が `type` が `service_account` で `client_email` がその名前の SA の鍵でなければ、何も変えずに止まります（PowerShell が付ける先頭の BOM は読み飛ばす）。新しい鍵で token を作れなければ（GCP で無効、作ってすぐでまだ効かない、など）、古い鍵と token に戻して止まるので、数分待ってから PowerShell の 1 行目をやり直します。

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

root の側の鍵（3 で作り直していれば新しい鍵）を作業ユーザーの元の場所（0600）に戻し、gcloud に鍵を入れ直し（`activate-service-account`。設定に `auth/access_token_file` が残っていれば `config unset` も表示する）、root の側のファイル・systemd・`~/.local/bin/gcloud` のリンクを外します。Colab の鍵と設定は、入れるときにも戻すときにも変えません。1 行目の dry-run で、戻すものを確かめてから 2 行目を実行します。戻した後の `verify-dev-boundary.sh` は、作業ユーザーが読める鍵を NG にします（戻した状態は Issue #107 の前の状態）。

## 鍵の作り直し・無効化（これから）

- 作り直す: 上の手順 3 と同じです。`verify-dev-boundary.sh` は、root の鍵の日付（`/run/gcp-sa-token/<名前>/key_mtime`）が 90 日より古いと `WARN` を出します（環境変数 `DEV_KEY_MAX_AGE_DAYS` で変えられる）。
- すぐ止める（漏れたと思われるとき、admin）: 鍵を無効にする（`gcloud iam service-accounts keys disable <鍵の ID> --iam-account=<SA>`。鍵の ID は admin の鍵のファイルの `private_key_id`）か、SA を無効にする（[deploy.md](deploy.md) の「止め方・鍵」）。どちらも新しい token は作れなくなります。作り済みの token は Google の文書に取り消す方法が書かれておらず、最大 1 時間使える場合があるものとして扱います。
- `hc-remote-runner` の鍵を dev に置き直すとき: 鍵は作業ユーザーの場所ではなく root に渡します（`wsl -d Ubuntu-24.04 -- sh -c 'cat ~/.config/hc-remote/gcp-key.json' | wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh --install-key hc-remote-runner --apply`）。そのあと dev で [hc-remote-gcp.md](hc-remote-gcp.md) の「専用の gcloud 設定を作る」の `config set` を行います（`activate-service-account` も `auth/access_token_file` もしない。token は shim が `CLOUDSDK_CONFIG=~/.config/hc-remote/gcloud` の呼び出しに渡す）。

## テスト

- `tests/test_gcp_sa_token_refresh.py`: その場で作った RSA の鍵と手元の作り物の token の窓口で、JWT の署名・claims、token のファイルの権限、残りが十分なら作り直さないこと、失敗時に秘密を出さないこと。
- `tests/test_setup_gcp_sa_token.sh`: 一時ディレクトリの root・HOME と作り物の `runuser`・`systemctl`・`gcloud` で、dry-run が変更を全部表示して何も変えないこと、2 回目の `--apply` が何も変えないこと、移せない鍵・token が作れないときに作業ユーザーの鍵と設定を変えずに止まること、`--install-key`・`--uninstall`。
- `tests/test_gcloud_shim.sh`: 設定のディレクトリに対応する token を渡すこと、呼び出し元が自分の資格情報（鍵・account・なりすまし・token・別の configuration・別の account・表にない設定・ADC）を渡すと token を渡さないこと、残りが短ければ作り直しを頼むこと、待ちの上限、sandbox のときの環境変数。
- `tests/test_verify_dev_boundary.sh`: 作業ユーザーが読める鍵の NG、鍵のまま残す 2 つの `WARN`、設定の `auth/access_token_file` の NG、PATH で最初の gcloud が shim か、token の権限・期限・鍵の日付。

## dev では確かめられないこと（root が要る）

dev の作業ユーザーは root になれないので、次は上の手順 1〜3 の後に確かめます: systemd の unit が動くこと（`ProtectSystem=strict` の下で `/run/gcp-sa-token` に書けること、socket の権限）、起動の直後・スリープ明けの最初の gcloud、`dev-deployer` の token での読み取りと、Colab の鍵の読み取りが入れた後も通ること（手順 2）、sandbox の中の gcloud（手順 4）。
