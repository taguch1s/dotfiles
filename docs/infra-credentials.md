# dev の資格情報は、権限を絞った service account を認証しておく（Issue #63・#65）

dev ディストリ（エージェントの境界、[wsl-dev-distro.md](wsl-dev-distro.md)）の中から、インフラ（まず GCP）の実際の状態を確かめながら実装できるようにするための決まりです。

## 決まり

> dev にはユーザー本人の資格情報を置かない。dev で使う認証は、権限を絞った service account（SA）を先に認証しておく。SA の権限が、そのまま被害の上限になる。

> dev の作業ユーザー（エージェント）が読める SA の資格情報は、1 時間で切れる token だけにする。既存の SA を 1 時間の区切りで払い出し、gcloud のコマンドを流す前に token を確かめ、期限切れなら再生成する（ユーザー、2026-12-12）。SA の鍵は dev の root だけが読める所に置き、root が token を作り直す（Issue #107、[gcp-sa-token.md](gcp-sa-token.md)）。例外は無い。期限の長い資格情報を作業ユーザーが読めれば、`verify-dev-boundary.sh` は NG を出す（ユーザー、2026-12-12。まだ残っているものは [gcp-sa-token.md](gcp-sa-token.md) の「まだ token にしていない鍵」）。

> 資格情報を守る作業は、権限の強いものから先に行う（ユーザー、2026-12-12）。dev で最も強かったユーザー本人の Google のログイン（Colab 用）は、root の側に移し、作業ユーザーには Colab の範囲だけの 1 時間の token を渡す（Issue #110、[gcp-sa-token.md](gcp-sa-token.md) の「Colab のログイン」）。

理由: dev にあるものは、エージェントが使え、外へ持ち出せます（dev の egress は無制限。#26）。だから、鍵を隠すかどうかではなく、その主体に何の権限があるかが被害の上限を決めます。token にしても上限は変わらず、変わるのは、持ち出された資格情報が使える時間（鍵は admin で無効にするまで、token は 1 時間）です。dev に置いてよいのは、被害の上限を事前に固定できる資格情報だけです。権限を広げられる操作（IAM、SA の鍵、firewall、quota、課金）と秘密の値は admin から出さず、dev に置くどの SA にも持たせません。

GCP 以外で例外としているものは、下の「dev にある資格情報の棚卸し」で「受け入れたリスク」としたものです。

### dev で使える主体

GCP の主体です。ほかのサービスは下の「dev にある資格情報の棚卸し」にあります。

| 主体 | 置き場所 | できること |
| --- | --- | --- |
| `dev-infra-viewer` | dev の既定の gcloud（`~/.config/gcloud`）。token は `/run/gcp-sa-token/dev-infra-viewer/token`、鍵は root の `/etc/gcp-sa-token/keys/`（[gcp-sa-token.md](gcp-sa-token.md)） | 構成・状態・ログと、Cloud Storage の object の読み取り。秘密の値は読めず、変更は一切できない |
| `hc-remote-runner` | `~/.config/hc-remote/gcloud`（今の dev には鍵も設定も無い。置き直すときは token の形。[gcp-sa-token.md](gcp-sa-token.md) の「鍵の作り直し・無効化」） | `hc-remote-*` の VM・disk の操作。IAM 条件 + quota + budget で上限を固定する（[hc-remote-gcp.md](hc-remote-gcp.md)） |
| `dev-deployer` | `~/.config/dev-deployer/gcloud`（`CLOUDSDK_CONFIG` で deploy のときだけ使う。token は `/run/gcp-sa-token/dev-deployer/token`、鍵は root の `/etc/gcp-sa-token/keys/`） | mlbot-dev の `cloudrun.sh` の deploy と運転の操作（Cloud Run のジョブ、Scheduler、ビルド、設定ファイル 1 つ、Artifact Registry のリポジトリ `mlbot` の読み取り）。IAM の変更・SA の鍵・Secret の値・API の有効化は無い（[deploy.md](deploy.md) の「`dev-deployer` の権限」と「上限」） |
| ユーザー本人 | admin（`Ubuntu-24.04`）だけ | IAM、SA の鍵、firewall、quota、課金、秘密の値、SA の作成と API の有効化（[infra-approval.md](infra-approval.md)） |

### 本番の deploy と infra の変更（Issue #71、D-20261130-0139）

本番への deploy は、ユーザーが chat で OK と言ったものを、ワーカーが dev から `dev-deployer` で行います（[deploy.md](deploy.md)）。SA・IAM・API の変更はユーザーが admin で行います（[infra-approval.md](infra-approval.md)）。dev のどの SA も、自分や他の SA の権限を広げられません（`setIamPolicy`・SA の鍵の作成・ロールの変更が無い）。ただし、既定のビルド SA を `mlbot-builder` にするまでは、`--service-account` なしのビルドで既定のビルド SA（今は Compute Engine の既定の SA）の権限に届きうる例外があります（[deploy.md](deploy.md) の「上限」）。承認つきの仕組み（`prod-infra`・`infra-planner`・`prod-deployer-*`）は採らず、これらの SA は GCP にありません（2026-11-30 に確認）。`verify-dev-boundary.sh` がそれらの資格情報を dev で NG にする検査は残しています。

### git の認証は dev に通しているのに、なぜ GCP の本人の資格情報は置かないのか

違いは原則ではなく、被害の大きさです。`gh` のトークンがないと、エージェントは push・PR ができません。リポジトリの被害は履歴から戻せることが多く、ruleset（設定したリポジトリで force push とブランチの削除を止める）と事故よけの hook で、一部に歯止めがあります。GCP の本人の資格情報は project の所有者の権限で、課金・秘密の値・IAM に歯止めがありません。

## 権限を足すとき

読み取りと書き込みで手順が違います。どちらも、足す前に「漏れたときに何が起こせるか」をこの文書に書きます。

### 読み取りを足す

1. 漏れたときに何が起こせるか（何が読めるようになるか）を、下の「読み取り専用 SA のロール」の表に書く。読めるものは、漏れてよいものに絞る（Cloud Storage はユーザーの決定で絞らない。下の「Cloud Storage のデータ」）。
2. `wsl/admin/setup-dev-infra-viewer-gcp.sh` のロールの一覧 `viewer_roles` に 1 行を足す。既定のロールが広すぎるときは、カスタムロールの一覧 `custom_permissions` に読み取りの権限を足す。ロールを足したら、テストの期待値、手順 1 の付与の件数、「読み取り専用 SA を全部消す」のコマンドも合わせる。
3. 下の「実装の流れ」のとおり、admin で `--apply` して dev で確かめる。

### 書き込みを足す

`dev-infra-viewer` には書き込みを足しません。名前・ラベルで絞れる用途ごとに SA を分けます（`hc-remote-runner` の形）。1 つの用途は、名前・ラベルの条件で絞れる資源のまとまりと、その被害の上限の組です。

1. 漏れたときに何が起こせるかと、その上限（IAM 条件 + quota + budget）を文書に書く。
2. その用途の SA・IAM 条件・quota・budget を、dry-run が変更系のコマンドをすべて表示するスクリプトで作る（「実装の流れ」のとおり admin で `--apply`）。
3. dev には用途専用の `CLOUDSDK_CONFIG` に認証し、`wsl/dev/verify-dev-boundary.sh` の、設定ごとにあってよい SA を決める `gcloud_allowed` と、調べる設定ディレクトリの一覧に足す。

## 実装の流れ

確認は dev で、変更の実行だけを admin で行います。admin で動かすのは、dry-run が変更系のコマンドをすべて表示するスクリプトだけにします。

```
dev: スクリプトを書く
dev: dry-run（読み取り専用 SA で今の状態を読み、作るもの・変わるものを表示）
admin: ユーザーが dry-run の表示を確かめて --apply（終わったら admin を止める）
dev: 適用後の状態を読み取り専用 SA で確かめる
```

admin が要るのは `--apply` の 1 回だけです。`wsl/admin/setup-hc-remote-gcp.sh`・`wsl/admin/setup-dev-infra-viewer-gcp.sh`・`wsl/admin/setup-dev-deployer-gcp.sh` は、dev（`/etc/dotfiles-role` が `dev`）では dry-run だけが動き、`--apply` は gcloud を呼ぶ前に止まります。

admin で `--apply` するスクリプトは dev のエージェントが書いたものです。ユーザーは admin で同じスクリプトの dry-run を実行し、表示された変更系のコマンド（`(dry-run) gcloud …` の行）を読んでから `--apply` します。`--apply` は、dry-run が表示したものと同じ引数で gcloud を呼びます（`setup-dev-infra-viewer-gcp.sh` は `tests/test_setup_dev_infra_viewer_gcp.sh` で、表示と呼び出しが同じことを確かめている。`setup-hc-remote-gcp.sh` のテストは、dry-run が変更系を呼ばないことと dev で `--apply` が止まることだけを確かめている）。

## 採らない案

| 案 | 採らない理由 |
| --- | --- |
| ユーザー本人の資格情報を dev に置く | 被害の上限がなくなる（project の所有者の権限、課金、秘密の値） |
| 鍵のファイルは読ませず、CLI だけ使わせる | dev では成り立たない。hc のエージェントは sandbox なしで同じユーザーとして動くので、CLI が読めるファイルは読める。隠せたとしても、エージェントは CLI を通してその権限をすべて使える。（鍵を読むのを dev の root にし、作業ユーザーには token だけを渡す形は採った。権限をすべて使えることは変わらない。[gcp-sa-token.md](gcp-sa-token.md) の「「採らない案」の 2 行との違い」） |
| admin に常駐の中継サービスを置く | admin を起動し続けるためメモリを食う。dev から届く localhost のサービスに独自の認可が要り、作るものが大きい。「中継」は、ユーザーが admin で `--apply` することで足りる |
| admin が短命のトークン（1 時間）を作って dev に渡す | 1 時間ごとに admin の起動と手作業が要る。組織がないので有効時間も延ばせない。（admin ではなく dev の root が自動で作る形は採った。有効時間が 1 時間なのは変わらない。[gcp-sa-token.md](gcp-sa-token.md)） |
| SA のなりすまし（impersonation）で token を作る | IAM の付与（Token Creator）と IAM Service Account Credentials API の有効化が要る。SA は自分の鍵で自分の token を作れるので要らない（Issue #107） |
| token を作り直す sudo の規則を作業ユーザーに与える | 作業ユーザーから root で動くものを増やす。`verify-dev-boundary.sh` の「パスワードなしの sudo」の確かめとも混ざる。作業ユーザーは socket に繋ぐだけにし、root の側は送られた中身を読まない（Issue #107） |
| `hc-remote-runner` に読み取りを足して兼用する | 用途の違う権限が 1 つの鍵に混ざり、鍵の無効化も監査も分けられなくなる |
| `roles/viewer` を付ける | 全サービスの読み取りが入り、サービスが増えるたびに勝手に広がるので、上限を固定できない |
| 開発用の project に閉じた SA に、広い書き込みを持たせる | 開発用の project は作らない。必要になったら別の Issue で決める（2026-11-29 のユーザーの決定、D-20261129-0124） |
| 本番の infra の変更: infra の権限（IAM の変更を含む）の鍵を dev に置き、chat の OK・hook・監督役の手順で止める | 決まりをすり抜けたときの上限が project の全権になる。hook は歯止めで、防御線ではない。SA・IAM・API の変更はまれなので admin のまま |
| 承認つきの仕組み（Cloud Build の `infra-apply` の Approve、tag のトリガーの deploy。PR #72） | ユーザーの決定 D-20261130-0139（承認の機能は要らない。chat の OK で merge して deploy してよい）。[infra-approval.md](infra-approval.md) の「採らない案」 |

## dev にある資格情報の棚卸し（2026-12-12）

Issue #107 の root の作業（[gcp-sa-token.md](gcp-sa-token.md) の「ユーザーの手順」。2026-12-12 に入れた）と、Issue #110 の root の作業（同じ文書の「Colab のログイン」。切り替える時刻はユーザーが決める）の後の形です。作業の前は、`dev-infra-viewer`・`dev-deployer` の鍵が作業ユーザーの場所（`~/.config/dev-infra/gcp-viewer-key.json`・`~/.config/dev-deployer/gcp-deployer-key.json` と、gcloud の `legacy_credentials`・`credentials.db`）にあります。

| 資格情報 | 置き場所（dev） | 扱い | 被害の上限 | 無効化 |
| --- | --- | --- | --- | --- |
| GCP `dev-infra-viewer` | token: `/run/gcp-sa-token/dev-infra-viewer/token`（既定の `~/.config/gcloud` が指す）。鍵: root だけが読める `/etc/gcp-sa-token/keys/` | 権限を絞った SA、作業ユーザーには 1 時間の token | 下の「読み取り専用 SA のロール」の読み取りだけ（Cloud Storage の全バケットの object を含む）。秘密の値・データアクセスの監査ログは読めない | [gcp-sa-token.md](gcp-sa-token.md) の「鍵の作り直し・無効化」 |
| GCP `dev-deployer` | token: `/run/gcp-sa-token/dev-deployer/token`（`~/.config/dev-deployer/gcloud` が指す）。鍵: root の `/etc/gcp-sa-token/keys/` | 権限を絞った SA（ユーザーが受け入れた上限。D-20261130-0139）、作業ユーザーには 1 時間の token | [deploy.md](deploy.md) の「上限」 | [deploy.md](deploy.md) の「止め方・鍵」 |
| GCP `hc-remote-runner` | 今の dev には無い（`~/.config/hc-remote/` は `config.toml` だけ）。置き直すときは token の形 | 権限を絞った SA | `hc-remote-*` の VM・disk だけ、quota・budget（[hc-remote-gcp.md](hc-remote-gcp.md) の「被害の上限」） | [hc-remote-gcp.md](hc-remote-gcp.md) の「鍵の作り直し・無効化」 |
| GCP `mlbot-colab` | token: `/run/gcp-sa-token/mlbot-colab/token`（mlbot-dev の `mlbot-remote` と、`gcloud --configuration=mlbot-colab` が使う）。鍵: root の `/etc/gcp-sa-token/keys/`（切り替えの手順を終えるまでは `~/.config/mlbot/colab-sa.json` と `~/.config/gcloud` の中） | 権限を絞った SA、作業ユーザーと Colab の runtime には 1 時間の token（[gcp-sa-token.md](gcp-sa-token.md) の「mlbot-colab の鍵」） | バケット `mlbot-data-first-impression-490413` の全体の読み書き（`roles/storage.objectUser`。mlbot-dev の `deploy/colab/setup.sh`） | [gcp-sa-token.md](gcp-sa-token.md) の「鍵の作り直し・無効化」 |
| GCP の Compute Engine の既定の SA（Codex の MCP サーバー `gsc` 用の鍵） | `~/.config/gsc-mcp/search-console-sa.json`（2026-07-12 に作成、project は `first-impression-490413`） | まだ鍵（[gcp-sa-token.md](gcp-sa-token.md) の「まだ token にしていない鍵」）。`verify-dev-boundary.sh` は NG を出す。専用の SA ではない | 未確認（この SA の project の IAM と Search Console での権限。既定の SA は project の編集者のことがある） | admin で `gcloud iam service-accounts keys disable`・`delete` |
| GCP のユーザー本人（Colab 用のログイン） | Issue #110 の root の作業の後: ログイン（refresh token）は root だけが読める `/etc/gcp-sa-token/keys/colab-user.json`。作業ユーザーには `/run/gcp-sa-token/colab-user/token`（1 時間、範囲は `openid`・`userinfo.email`・`colaboratory` だけ）。作業の前は `~/.config/gcloud/application_default_credentials.json`（`type=authorized_user`。Colab CLI のために 2026-12-06 に作った。範囲に `cloud-platform` を含む）と、gcloud のログ 1 つ（`~/.config/gcloud/logs/2026.12.06/13.34.08.060190.log`）に同じ refresh token がある | 作業ユーザーには Colab の範囲だけの 1 時間の token（[gcp-sa-token.md](gcp-sa-token.md) の「Colab のログイン」）。refresh token の範囲から `cloud-platform` は外せない（gcloud のログインが求める） | token: Colab（runtime の作成・停止・compute units の消費、runtime の中のデータ）を 1 時間。GCP には届かない。root の refresh token: ユーザー本人の権限（project の所有者） | 作業ユーザーの側に残っていれば `verify-dev-boundary.sh` が NG を出す。refresh token の取り消しは、Google アカウントの「サードパーティ製のアプリとサービス」で Google Cloud SDK のアクセスを取り消す（admin の gcloud のログインも同じ client なので一緒に切れる見込み。未確認） |
| GitHub（`gh` のトークン） | `~/.config/gh` | 受け入れたリスク（#26。スコープは限定していない） | トークンのスコープ（ユーザーのリポジトリへの書き込みを含む） | GitHub の Settings の「Applications」→「Authorized OAuth Apps」で GitHub CLI を取り消し、dev で `gh auth logout` |
| Modal のトークン | `~/.modal.toml` | 受け入れたリスク（ワークスペース全体で、資源を絞れない） | Modal のワークスペースの使用額（無料枠と hc-remote の記録上の予算。[hc-remote.md](hc-remote.md)）。Modal の Secret を関数に渡して読める | Modal の Settings の「API Tokens」で取り消す |
| Claude の認証 | `~/.claude` | 受け入れたリスク（エージェントそのものの認証） | アカウントの使用量 | claude.ai の設定でセッションを取り消し、dev で `/login` し直す |
| Antigravity CLI（agy）のログイン | `~/.gemini/antigravity-cli/antigravity-oauth-token-unified`（旧名 `antigravity-oauth-token`） | ユーザーがログインしたときだけできる、期限の長いログイン。`verify-dev-boundary.sh` は NG を出す。GCP を持たない Google アカウントで入る（[antigravity-cli.md](antigravity-cli.md)） | ログインしたアカウントの権限（`cloud-platform` を含む） | `agy logout` と、Google アカウントの接続の取り消し |
| AWS | `~/.aws/config`（`[default]` の `login_session`）と、`aws login` の cache（`~/.aws/login/cache/`、`~/.aws/cli/cache/`。2026-12-06） | cache の refresh token は期限が長いので、`verify-dev-boundary.sh` は NG を出す。`aws logout --all` で消す（使うときに `aws login` し直す） | `aws login` したユーザーの権限 | `aws logout --all` |

#63 で足したのは GCP の `dev-infra-viewer` だけで、GitHub・Modal・Claude・AWS の資格情報やスコープは変えていません。#107 は GCP の `dev-infra-viewer`・`dev-deployer`・`mlbot-colab` を token の形にし、ユーザー本人の ADC と AWS は変えていません。#110 はユーザー本人の ADC（Colab 用）を root の側に移し、Colab の範囲だけの token の形にします（AWS は変えていない）。

## 読み取り専用 SA のロール

`dev-infra-viewer` には、既定のロールを使うサービスごとに並べ、既定のロールが広すぎるものはカスタムロール `devInfraViewer` に読み取りだけを並べます。一覧は `wsl/admin/setup-dev-infra-viewer-gcp.sh` の `viewer_roles` の 1 か所だけです。ロールを外すときは、その 1 行を消して admin で `--apply` します。`--apply` は、一覧にない付与（消したロール・手で足したロール）を `gcloud projects remove-iam-policy-binding … --all` で外します（dry-run にも表示される）。

各ロールの中身は、2026-11-29 に公式ドキュメント（`https://docs.cloud.google.com/iam/docs/roles-permissions/<サービス>`、例: `…/roles-permissions/compute`）のロールの一覧で確かめました。スクリプトは毎回、既定のロールの中身を `gcloud iam roles describe` で読み、付けない権限が入っていれば付与せずに止まります（Google がロールを広げたときに気づくため）。

| ロール | 読めるもの | 確かめたこと |
| --- | --- | --- |
| `roles/run.viewer` | Cloud Run のサービス・ジョブ・実行 | 付けない権限なし。`run.jobs.get`・`run.services.get` は設定の全体（環境変数の値を含む）を返す |
| `roles/cloudscheduler.viewer` | Cloud Scheduler のジョブ | 付けない権限なし。`cloudscheduler.jobs.fullView` を含むので、ジョブの HTTP のヘッダ・本文まで読めるものとして扱う |
| `roles/cloudbuild.builds.viewer` | Cloud Build のビルド | 付けない権限なし。ビルドの設定（substitutions・環境変数）を読める。`remotebuildexecution.blobs.get`（Remote Build Execution の保存物の読み取り）も入る。この project では Remote Build Execution を使っていない前提で残す（使い始めたら外すか見直す） |
| `roles/monitoring.viewer` | 指標・アラート・ダッシュボード | 付けない権限なし |
| `roles/logging.viewer` | ログ（データアクセスの監査ログを除く） | `logging.privateLogEntries.list` は入っていない。get・list 以外は `logging.queries.usePrivate`（保存したクエリを使う）だけ |
| `roles/serviceusage.serviceUsageViewer` | 有効な API | 付けない権限なし |
| `roles/cloudquotas.viewer` | quota と quota preference | 付けない権限なし |
| `roles/secretmanager.viewer` | Secret の名前・設定（値は読めない） | `secretmanager.versions.access` は入っていない |
| `projects/first-impression-490413/roles/devInfraViewer` | Compute Engine の VM・disk・snapshot・image・template・network・subnet・firewall・route・router・address・region（quota を含む）・zone・operation の get・list、project の IAM ポリシー、IAM のロール・SA・鍵の一覧（鍵の中身は無い）、Artifact Registry の一覧（ダウンロードはできない）、Cloud Storage の全バケットの object の一覧と中身（下の「Cloud Storage のデータ」） | 下の外したロールの代わり。`setup-hc-remote-gcp.sh` の dry-run が読む `compute.instances.list`・`compute.firewalls.get`・`compute.regions.get`・`compute.projects.get` を含む |

外したロール:

| ロール | 外した理由 | 代わり |
| --- | --- | --- |
| `roles/iam.securityReviewer` | `logging.privateLogEntries.list`（データアクセスの監査ログ）を含む（2026-11-29 に公式ドキュメントで確認）。全サービスの list を含み、サービスが増えると広がる | `devInfraViewer` の `resourcemanager.projects.getIamPolicy`・`iam.roles.*`・`iam.serviceAccounts.get/list/getIamPolicy`・`iam.serviceAccountKeys.get/list` |
| `roles/artifactregistry.reader` | `artifactregistry.repositories.downloadArtifacts`・`artifactregistry.files.download` でイメージ・パッケージの中身を取り出せる | `devInfraViewer` の `artifactregistry.{repositories,dockerimages,packages,versions,tags}.{get,list}` |
| `roles/compute.viewer` | 公式ドキュメントの一覧に `compute.instances.getSerialPortOutput`（VM のシリアルポートの出力。起動ログに秘密が出ることがある）・`compute.instances.getScreenshot`・`compute.instances.getGuestAttributes` が入っているかを、公式ドキュメントで確定できなかった（読み方で結果が分かれた）ので、安全側に外した。全 compute の get・list を含み、サービスが増えると広がる | `devInfraViewer` の `compute.*.get`・`compute.*.list`（上の表） |

### 付けない権限

スクリプトの `forbidden_permissions` と `forbidden_roles` が一覧です。スクリプトは起動時に自分の一覧を確かめ、付けない権限・ロールが入っていれば gcloud を呼ぶ前に止まります。`tests/test_setup_dev_infra_viewer_gcp.sh` は、一覧に入れた写しのスクリプトが止まること、既定のロールに入っていたら付与しないことを確かめます。

- 秘密の値・イメージの中身: `secretmanager.versions.access`、`artifactregistry.repositories.downloadArtifacts`、`artifactregistry.files.download`
- 鍵・トークンの発行と SA のなりすまし: `iam.serviceAccountKeys.create`、`iam.serviceAccounts.getAccessToken`、`iam.serviceAccounts.getOpenIdToken`、`iam.serviceAccounts.signBlob`、`iam.serviceAccounts.signJwt`、`iam.serviceAccounts.implicitDelegation`、`iam.serviceAccounts.actAs`
- データアクセスの監査ログ: `logging.privateLogEntries.list`
- VM の中の出力: `compute.instances.getSerialPortOutput`、`compute.instances.getScreenshot`、`compute.instances.getGuestAttributes`
- Cloud Build のビルドの承認・作成とトリガーの変更: `cloudbuild.builds.approve`、`cloudbuild.builds.create`、`cloudbuild.builds.update`、`cloudbuild.buildtriggers.create`・`update`・`delete`・`run`
- 変更系すべて: 最後の語が `create`・`update`・`delete`・`undelete`・`set` で始まる権限（`setIamPolicy`・`setMetadata` などを含む）
- ロール: `roles/viewer`・`roles/editor`・`roles/owner`、上の外したロール。`viewer_roles` に入れてよいのは既定のロール（`roles/…`、実行時に中身を確かめる）と `devInfraViewer` だけで、それ以外の `projects/…`・`organizations/…` のロールがあれば止まる
- 一覧にない付与を外すときは、member が `serviceAccount:dev-infra-viewer@…` と完全に同じ付与だけを外す（`deleted:serviceAccount:…` などは触らない）

### ログを読み取り専用 SA に含める（D-20261129-0124-2）

`roles/logging.viewer` は読み取り専用 SA に含めます。確認の役に最も立つためです。そのかわり、ログの本文は dev から持ち出せるようになるので、`--apply` の前に、本番の処理が秘密の値をログに出していないことを admin で確かめます（下の「`--apply` の前に admin で確かめること」）。出していたら、`viewer_roles` から `roles/logging.viewer` の 1 行を消してから `--apply` します。

### Cloud Storage のデータ（D-20261130-2241-6）

カスタムロール `devInfraViewer` に `storage.objects.get` と `storage.objects.list` を入れ、dev の既定の gcloud で object を一覧・読み取りできるようにします。書き込み・削除の権限は入れません。

- 読めるもの: この project の全バケットの object。bot の測定の記録（`nursery/live/measure/`）、状態（`nursery/live/f`）、設定（`nursery/live/nursery.toml`）、Cloud Build に送ったソースを含む。バケットの一覧（`storage.buckets.list`）は入れないので、バケット名を指定して読む。
- 漏れたときに起こせること: 上のすべてを読まれ、外へ持ち出される（大量に読まれると、転送の料金もかかる）。書き換え・削除はできない。
- 秘密の値: bitFlyer の API キーなどは Secret Manager にあり、読めない（`secretmanager.versions.access` が無い）。バケットに置いたものは dev から読めるので、秘密の値をバケットに置かない。

適用した後に dev で確かめるコマンドです（効くまで数分かかることがある）。上の 3 行は成功し、4 行目は `storage.objects.get`・`storage.objects.list` の 2 つだけを表示し、5 行目（書き込み）は 403 で失敗するのが期待どおりです。5 行目が成功したら、admin でその object を消し、余分な付与を調べます。

```bash
gcloud storage ls 'gs://mlbot-data-first-impression-490413/nursery/live/measure/**'
gcloud storage cat gs://mlbot-data-first-impression-490413/nursery/live/measure/state.json > /dev/null && echo ok
gcloud storage rsync --recursive --dry-run gs://mlbot-data-first-impression-490413/nursery/live/measure "$(mktemp -d)"
gcloud iam roles describe devInfraViewer --project=first-impression-490413 --flatten=includedPermissions --format='value(includedPermissions)' | grep '^storage\.'
echo test | gcloud storage cp - gs://mlbot-data-first-impression-490413/dev-viewer-write-check.txt
```

戻すときは、admin で次の 1 行を実行し、この権限を足した commit の変更（スクリプト・テスト・文書）も戻します（戻さないと、次の `--apply` でまた付く）。

```bash
gcloud iam roles update devInfraViewer --project=first-impression-490413 --remove-permissions=storage.objects.get,storage.objects.list
```

## dev の読み取り専用 SA を用意する（ユーザーが行う）

Issue #63 の実装の後、main に入ってから行います。admin のコマンドは admin（`Ubuntu-24.04`）の端末で、dev のコマンドは dev の端末で、上から 1 行ずつ実行します。

### 1. `--apply` の前に admin で確かめること（admin）

```bash
git -C ~/dotfiles pull --ff-only
gcloud logging read 'textPayload:("password" OR "secret" OR "token" OR "api_key" OR "Bearer") OR jsonPayload.message:("password" OR "secret" OR "token" OR "api_key" OR "Bearer")' --project=first-impression-490413 --freshness=30d --limit=50 --format='value(timestamp,resource.type,textPayload,jsonPayload.message)'
gcloud logging read 'resource.type="cloud_run_job"' --project=first-impression-490413 --freshness=7d --limit=200 --format='value(textPayload,jsonPayload.message)'
gcloud run jobs list --project=first-impression-490413 --format='yaml(metadata.name,spec.template.spec.template.spec.containers[].env)'
gcloud run services list --project=first-impression-490413 --format='yaml(metadata.name,spec.template.spec.containers[].env)'
gcloud scheduler jobs list --project=first-impression-490413 --location=asia-northeast1 --format='yaml(name,httpTarget.uri,httpTarget.headers,httpTarget.body)'
gcloud builds list --project=first-impression-490413 --limit=20 --format='yaml(id,substitutions,steps[].env)'
bash ~/dotfiles/wsl/admin/setup-dev-infra-viewer-gcp.sh
```

- 1〜2 行目のログ: 秘密の値（パスワード・トークン・API キー・接続文字列）が出ていないこと。キーワードに当たった行は、本文を開いて値そのものが出ていないかを見ます。
- Cloud Run の `env`: 秘密の値が `value:` に直書きされておらず、`valueFrom.secretKeyRef`（Secret Manager の参照）になっていること。
- Cloud Scheduler の `headers`・`body`、Cloud Build の `substitutions`・`env`: 秘密の値が直書きされていないこと。Cloud Scheduler のジョブが `asia-northeast1` 以外にあるときは、`--location` をその region にして実行します（`gcloud scheduler locations list --project=first-impression-490413` で一覧）。
- 最後の dry-run: 表示が「付けない権限は入っていない」になっていて、`(dry-run) gcloud …` の行が SA の作成・カスタムロールの作成（または update）・上の表の 9 件の `add-iam-policy-binding`・鍵の作成だけであること。`remove-iam-policy-binding` があれば、外してよい付与かを確かめます。
- 秘密が混ざっていたら `--apply` せず、混ざっていたロール（多くは `roles/logging.viewer`・`roles/run.viewer`・`roles/cloudscheduler.viewer`・`roles/cloudbuild.builds.viewer`）を `viewer_roles` から外す Issue を作ります。VM の metadata（`startup-script`）は既に `hc-remote-runner` から読めます（[hc-remote-gcp.md](hc-remote-gcp.md) の「残る露出」）。

### 2. `--apply`（admin）

```bash
bash ~/dotfiles/wsl/admin/setup-dev-infra-viewer-gcp.sh --apply
```

### 3. 鍵を dev の root に渡す（Windows の PowerShell、1 行。最後に admin を止める）

Issue #107 から、鍵は作業ユーザーの場所ではなく dev の root に渡します（先に [gcp-sa-token.md](gcp-sa-token.md) の「ユーザーの手順」の 1 で仕組みを入れておく）。

```powershell
wsl -d Ubuntu-24.04 -- sh -c 'cat ~/.config/dev-infra/gcp-viewer-key.json' | wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh --install-key dev-infra-viewer --apply; wsl --terminate Ubuntu-24.04
```

### 4. dev の既定の gcloud を設定する（dev）

dev の `~/.config/gcloud` にユーザー本人の資格情報が残っていないことを先に確かめます（`verify-dev-boundary.sh` の gcloud の行が OK であること。残っていれば [hc-remote-gcp.md](hc-remote-gcp.md) の「dev の `~/.config/gcloud` からユーザー本人の資格情報を消す」）。

```bash
bash /home/issei/dotfiles-main/wsl/dev/verify-dev-boundary.sh
gcloud config set project first-impression-490413
gcloud config set core/disable_usage_reporting true
bash /home/issei/dotfiles-main/wsl/dev/verify-dev-boundary.sh
```

環境変数を付けない `gcloud …` が読み取り専用 SA で動きます（token は設定に書かず、`~/.local/bin/gcloud` が渡す。鍵を渡す呼び出しには渡さない。[gcp-sa-token.md](gcp-sa-token.md)）。hc-remote は自分の `CLOUDSDK_CONFIG=~/.config/hc-remote/gcloud` を指定して gcloud を呼ぶので、影響を受けません。

### 5. dev で確かめる（dev）

```bash
gcloud compute instances list
gcloud run jobs list
gcloud scheduler jobs list --location=asia-northeast1
gcloud projects get-iam-policy first-impression-490413
bash /home/issei/dotfiles-main/wsl/admin/setup-hc-remote-gcp.sh
bash /home/issei/dotfiles-main/wsl/admin/setup-dev-infra-viewer-gcp.sh
```

- 1〜4 行目が成功すること。`gcloud run jobs list` が region を聞いてきたら、`gcloud run jobs list --region=asia-northeast1` で実行し直します。`gcloud scheduler jobs list` の `--location` は上の 1. と同じ region にします。
- 5 行目（hc-remote の dry-run）が、今ある SA・ロール・firewall・quota の状態を表示すること。budget の節は課金アカウントを読めないため「確かめられない」になり、それで止まらないのが期待どおりです。
- 6 行目（読み取り専用 SA の dry-run）が「付けない権限は入っていない」と表示し、`(dry-run) gcloud …` の行に `add-iam-policy-binding`（付与は既にあっても毎回表示する）とカスタムロールの `update` だけが出ること。
- 秘密の値の読み取り（`gcloud secrets versions access` など）を dev で試さないでください。権限が誤って通っていたときに、値が dev に出てしまいます。「できないこと」は次の 6. で admin から確かめます。

### 6. できないことを確かめる（admin、Policy Troubleshooter）

```bash
gcloud services enable policytroubleshooter.googleapis.com --project=first-impression-490413
gcloud policy-intelligence troubleshoot-policy iam //cloudresourcemanager.googleapis.com/projects/first-impression-490413 --principal-email=dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com --permission=secretmanager.versions.access
gcloud policy-intelligence troubleshoot-policy iam //cloudresourcemanager.googleapis.com/projects/first-impression-490413 --principal-email=dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com --permission=compute.instances.delete
gcloud policy-intelligence troubleshoot-policy iam //cloudresourcemanager.googleapis.com/projects/first-impression-490413 --principal-email=dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com --permission=iam.serviceAccountKeys.create
gcloud policy-intelligence troubleshoot-policy iam //cloudresourcemanager.googleapis.com/projects/first-impression-490413 --principal-email=dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com --permission=resourcemanager.projects.setIamPolicy
gcloud policy-intelligence troubleshoot-policy iam //cloudresourcemanager.googleapis.com/projects/first-impression-490413 --principal-email=dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com --permission=compute.instances.list
```

2〜5 行目が許可されず（`NOT_GRANTED`・`access: DENIED` など）、6 行目（比べるための読み取り）が許可されれば期待どおりです。読み取り専用 SA の付与はすべて project に対するものなので、project で確かめれば足ります（個別の Secret・VM に付与を足した場合は、その資源の名前で確かめ直します）。終わったら PowerShell で `wsl --terminate Ubuntu-24.04` で admin を止めます。

## 鍵の作り直し・無効化

組織に属さない project なので、SA の鍵の有効期限は強制できません。`verify-dev-boundary.sh` は、dev の root の鍵の日付（`/run/gcp-sa-token/<名前>/key_mtime`）が 90 日より古いと `WARN` を出します（NG ではなく、終了コードも変わらない。D-20261129-0124-4）。日数は鍵のファイルの更新時刻（admin から渡した日）で数え、環境変数 `DEV_KEY_MAX_AGE_DAYS` で変えられます。

### 作り直す（新しい鍵を dev の root に渡し、古い鍵を無効にする）

[gcp-sa-token.md](gcp-sa-token.md) の「ユーザーの手順」の 3 です（PowerShell から `wsl/admin/rotate-dev-keys.sh` を実行する。`dev-infra-viewer`・`dev-deployer`・`mlbot-colab` をまとめて扱う）。新しい鍵は作業ユーザーの場所を通さずに dev の root に渡します。hc-remote の鍵は [hc-remote-gcp.md](hc-remote-gcp.md) の「鍵の作り直し・無効化」です。

### すぐ止める（漏れたと思われるとき、admin）

```bash
gcloud iam service-accounts keys list --iam-account=dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com --managed-by=user
gcloud iam service-accounts keys disable <一覧の ID> --iam-account=dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com
```

`gcloud iam service-accounts keys enable` で戻せます。戻さないなら、上の「作り直す」を行います。無効にした後、dev の root は新しい token を作れなくなりますが、作り済みの token は最大 1 時間使える場合があるものとして扱います（[gcp-sa-token.md](gcp-sa-token.md) の「鍵の作り直し・無効化」）。

### 読み取り専用 SA を全部消す（admin）

```bash
gcloud projects remove-iam-policy-binding first-impression-490413 --member=serviceAccount:dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com --role=roles/run.viewer --all
gcloud projects remove-iam-policy-binding first-impression-490413 --member=serviceAccount:dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com --role=roles/cloudscheduler.viewer --all
gcloud projects remove-iam-policy-binding first-impression-490413 --member=serviceAccount:dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com --role=roles/cloudbuild.builds.viewer --all
gcloud projects remove-iam-policy-binding first-impression-490413 --member=serviceAccount:dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com --role=roles/monitoring.viewer --all
gcloud projects remove-iam-policy-binding first-impression-490413 --member=serviceAccount:dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com --role=roles/logging.viewer --all
gcloud projects remove-iam-policy-binding first-impression-490413 --member=serviceAccount:dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com --role=roles/serviceusage.serviceUsageViewer --all
gcloud projects remove-iam-policy-binding first-impression-490413 --member=serviceAccount:dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com --role=roles/cloudquotas.viewer --all
gcloud projects remove-iam-policy-binding first-impression-490413 --member=serviceAccount:dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com --role=roles/secretmanager.viewer --all
gcloud projects remove-iam-policy-binding first-impression-490413 --member=serviceAccount:dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com --role=projects/first-impression-490413/roles/devInfraViewer --all
gcloud iam service-accounts delete dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com --project=first-impression-490413
gcloud iam roles delete devInfraViewer --project=first-impression-490413
rm -rf ~/.config/dev-infra
```

付与を先に外してから SA を消します。dev では `gcloud auth revoke dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com` と `rm -rf ~/.config/dev-infra` を実行します（SA の資格情報なので、`revoke` しても admin のユーザー本人の資格情報には影響しない）。

## 実装時に確かめたこと・dev では確かめられないこと（2026-11-29）

- 候補のロールの中身: 上の「読み取り専用 SA のロール」のとおり公式ドキュメントで確かめた。`roles/iam.securityReviewer`・`roles/artifactregistry.reader`・`roles/compute.viewer` は外し、カスタムロール `devInfraViewer` に置き換えた。
- 読み取り専用 SA で読めるものに秘密が混ざっていないこと: dev には資格情報がなく実状態を読めないので、上の「`--apply` の前に admin で確かめること」に入れた。
- 課金アカウントの読み取り: 読み取り専用 SA は project の権限だけなので、dev での `setup-hc-remote-gcp.sh` の dry-run の budget の節は「確かめられない」になり、止まらない（`tests/test_setup_hc_remote_gcp.sh` で確かめている）。
- admin での dry-run の表示をユーザーが確かめてから `--apply` する手順: 上の「dev の読み取り専用 SA を用意する」の 1〜2 に書いた。
