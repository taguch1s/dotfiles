# 本番の deploy は、ユーザーが chat で OK と言ったものを dev から `dev-deployer` で行う（Issue #71）

dev のセッション（エージェント）が、対象リポジトリ（mlbot-dev）の commit を本番に出す（Cloud Run のジョブの image・設定・定義、Cloud Scheduler、設定ファイルの置き直し）ための決まりです。決定は D-20261130-0139（ユーザー: 承認の機能は要らない。chat で OK と言ったら merge して deploy してよい。権限の管理は今と同じ程度でよい）。資格情報の決まりは [infra-credentials.md](infra-credentials.md) にあります。

SA の作成・IAM の付与・API の有効化（mlbot-dev の `cloudrun.sh setup`、alert の通知先の作成など）は、これまでどおりユーザーが admin で行います（[infra-approval.md](infra-approval.md)）。

## 全体の流れ

```
監督役: 何が変わるか・戻し方を【確認】で chat に出す
ユーザー: chat で OK
監督役: PR を merge する
ワーカー: dev から dev-deployer で、main の checkout の deploy/*/cloudrun.sh を実行する（下の「dev から deploy する」）
監督役: dev-infra-viewer でジョブの image・設定・次の実行のログを確かめ、判断記録に残してユーザーに報告する
```

- deploy するのは main に入った commit だけです（ワーカーは main を checkout した worktree で実行する）。これはワーカーへの決まりで、防御線ではありません（下の「上限」）。
- 失敗したら、監督役が戻し方（下の「戻し方」）をユーザーに出します。戻すのも同じ流れ（【確認】→ OK → dev から実行）です。

## dev から deploy する

dev の既定の gcloud は読み取り専用の `dev-infra-viewer` のままです。deploy のときだけ、環境変数 `CLOUDSDK_CONFIG` で `dev-deployer` の専用の設定に切り替えます（hc-remote と同じ形。コマンドの前に付けた 1 回だけ効く）。この設定で呼ぶと、`~/.local/bin/gcloud` が dev の root が作る 1 時間の token（`/run/gcp-sa-token/dev-deployer/token`）を渡します（Issue #107、[gcp-sa-token.md](gcp-sa-token.md)。token は設定には書かない）。gcloud を動かす前に `~/.local/bin/gcloud` が残りを確かめ、30 分より短ければ作り直してから動かすので、1 つのコマンドは少なくとも 30 分使えます。30 分を超える `cloudrun.sh image`（`gcloud builds submit`）は、ログの表示が途中で切れることがあります。ビルドは GCP の側で続くので、`gcloud builds describe <ID>` で結果を確かめます。

```bash
CLOUDSDK_CONFIG=$HOME/.config/dev-deployer/gcloud bash deploy/bot/cloudrun.sh image
CLOUDSDK_CONFIG=$HOME/.config/dev-deployer/gcloud BOT=mlbot-bot-nursery-live BROKER=bitflyer NURSERY=nursery/live/nursery.toml bash deploy/bot/cloudrun.sh schedule
CLOUDSDK_CONFIG=$HOME/.config/dev-deployer/gcloud BOT=mlbot-bot-nursery-live NURSERY=nursery/live/nursery.toml bash deploy/bot/cloudrun.sh config
```

- 作業ディレクトリは mlbot-dev の main の checkout です。`BOT`・`BROKER` などの環境変数は mlbot-dev の `docs/live_operations.md` のとおりに付けます。`schedule` で `BROKER`・`NURSERY` を省くと、ジョブの引数と Secret が変わります。
- 設定ファイルの置き直しは `config` で行います。手元のファイル（環境変数 `CONFIG`。既定は `deploy/nursery/deployed.toml`）を、`NURSERY` の object に Cloud Storage の JSON API の upload で置きます。`gcloud storage cp` は使いません（下の「既知の制限」の「実機で確かめたこと」）。
- 使える操作: bot の `image`・`init`・`schedule`・`pause`・`resume`・`measure-resume`・`config`（下の表の object の置き直し）、fetch の `image`・`deploy`・`run`・`schedule`・`pause`（fetch の `deploy` は `dev-deployer` では実機で未確認。下の「既知の制限」）。
- 使えない操作（admin で行う）: `setup`・`channel`・`alert`。

確かめるとき（監督役、dev の既定の gcloud = `dev-infra-viewer`）:

```bash
gcloud run jobs describe <ジョブ> --region=asia-northeast1 --format='value(spec.template.spec.template.spec.containers[0].image)'
gcloud run jobs executions list --job=<ジョブ> --region=asia-northeast1 --limit=3
gcloud logging read 'resource.type="cloud_run_job" AND resource.labels.job_name="<ジョブ>"' --freshness=1h --limit=50 --format='value(timestamp,textPayload)'
gcloud scheduler jobs describe <ジョブ> --location=asia-northeast1 --format='value(state,schedule)'
```

## `dev-deployer` の権限

一覧は `wsl/admin/setup-dev-deployer-gcp.sh` の 1 か所だけです。mlbot-dev の `deploy/bot/cloudrun.sh`・`deploy/fetch/cloudrun.sh` の上の操作が呼ぶ gcloud から選びました（2026-11-30）。

| 権限 | 付ける資源 | 理由 |
| --- | --- | --- |
| `roles/run.developer` | project | `gcloud run jobs deploy`（作成・更新）と `gcloud run jobs execute`（init・measure-resume・fetch の run） |
| `roles/cloudscheduler.admin` | project | Scheduler のジョブの作成・更新・pause・resume（Scheduler の既定のロールで書き込みがあるのはこれだけ） |
| `roles/cloudbuild.builds.editor` | project | `gcloud builds submit`（image） |
| `roles/logging.viewer` | project | `gcloud builds submit` がビルドのログ（`CLOUD_LOGGING_ONLY`）を読む |
| `roles/serviceusage.serviceUsageConsumer` | project | `gcloud builds submit` が API を使う権限（`serviceusage.services.use`）を求める |
| カスタムロール `devDeployer`（`storage.buckets.list`） | project | `gcloud builds submit` が source のバケットの持ち主を一覧で確かめる |
| `roles/iam.serviceAccountUser`（actAs） | SA 単位: `mlbot-bot`・`mlbot-fetch`（ジョブと Scheduler の実行 SA）、`mlbot-builder`（ビルド用 SA） | ジョブ・Scheduler のジョブの実行 SA の指定と、`builds submit --service-account` |
| カスタムロール `devDeployerSource`（`storage.buckets.get`・`storage.objects.create`・`get`・`list`） | バケット `gs://first-impression-490413_cloudbuild` | `gcloud builds submit` の source の upload |
| `roles/artifactregistry.reader` | Artifact Registry のリポジトリ単位: `mlbot`（`asia-northeast1`）だけ。project には付けない | `gcloud run jobs deploy` でジョブの image を更新すると、Cloud Run は呼び出し元に image の読み取り（`artifactregistry.repositories.downloadArtifacts`）を求める（実機で確認、2026-11-30。無いと `schedule` が `PERMISSION_DENIED` で失敗した） |
| カスタムロール `devDeployerConfigObject`（`storage.objects.create`・`delete`）+ IAM 条件 `resource.name == "projects/_/buckets/mlbot-data-first-impression-490413/objects/<object>"` | バケット `gs://mlbot-data-first-impression-490413`、object `nursery/live/nursery.toml` だけ | 設定ファイルの置き直し（上書きには delete が要る）。`storage.objects.get` は与えない。`gcloud storage cp` は置く前に宛先を読むので使えず、API の upload（`cloudrun.sh config`）で置く（D-20261130-0950）。条件は均一なバケットレベルのアクセス制御のバケットでだけ使えるので、違えば dry-run も止まる（バケット全体の付与には切り替えない。D-20261130-0142-3） |

持たせないもの（スクリプトの `forbidden_permission`・`forbidden_roles`。付けるロールの中身を毎回 `gcloud iam roles describe` で読み、入っていれば止まる）:

- IAM の変更（`*.setIamPolicy`）、SA の鍵・トークン（`iam.serviceAccountKeys.create`・`getAccessToken` など）、ロールの変更（`iam.roles.*`）。`iam.*` は get・list と、SA 単位の `roles/iam.serviceAccountUser` の actAs だけを許す。actAs はジョブの実行 SA とビルド用 SA の 3 つだけ
- Secret の値（`secretmanager.versions.access`）、API の有効化（`serviceusage.services.enable`・`disable`）、`resourcemanager.*` の変更、課金、バケットの作成・削除・設定の変更
- ロール: `roles/owner`・`editor`・`viewer`・`run.admin`・`storage.admin`・`storage.objectAdmin`・IAM と Secret の管理系

## 上限

| 場面 | 起こせること |
| --- | --- |
| dev から（`dev-deployer` の鍵で、OK の有無にかかわらず） | project の Cloud Run のジョブ・サービスの作成・変更・削除・実行（実行 SA は actAs のある 3 つか、actAs の要らない SA）、動いているジョブのコンテナへの接続（`roles/run.developer` の `run.jobs.sshRead`・`sshRoot`。Secret を環境変数に持つジョブを含む）、全 Scheduler のジョブ、ビルドの作成、ログの読み取り、上の設定ファイルの上書き・削除、Artifact Registry のリポジトリ `mlbot` の image の読み取り（取り出しを含む） |
| deploy したコード（ジョブが動いたとき） | 実行 SA（`mlbot-bot`・`mlbot-fetch`・`mlbot-builder`）の権限すべて（Secret の値を読むこと、データのバケットの読み書きを含む）。今の admin での deploy と同じ |
| `--service-account` なしのビルド | 既定のビルド SA の権限。2026-11-30 の dev の dry-run では既定のビルド SA が Compute Engine の既定の SA（`<project 番号>-compute@developer.gserviceaccount.com`）で、これが `roles/editor` を持っていれば、dev から editor 相当まで届く（actAs が要るかは一次情報で確定できなかった。D-20261130-0142） |

- 既定のビルド SA は、dry-run が `gcloud builds get-default-service-account` とその project のロールを読み、`mlbot-builder` でない・editor 以上を持つときは `WARN` を出します（`--apply` は止めない）。gcloud には既定のビルド SA を変える命令がありません（gcloud 565.0.0 の `builds`・`beta builds`・`alpha builds` の `--help` で確認）。ユーザーが Cloud Console の Cloud Build の「設定」で既定の SA を `mlbot-builder` にすると、この行の上限は `mlbot-builder` の権限に下がります（任意。`mlbot-builder` ができた後）。
- 「chat で OK と言ったものだけ deploy する」は監督役とワーカーの決まりで、防御線ではありません。dev の中のどのセッションも `dev-deployer` の鍵を読めます。これはユーザーが受け入れた上限です（D-20261130-0139。今の線は「dev が自分の権限を自分で広げられない」）。

## 既知の制限

- fetch の `deploy`（`deploy/fetch/cloudrun.sh`）が呼ぶ gcloud は `gcloud run jobs deploy` だけです。`roles/run.invoker` の付与（`gcloud run jobs add-iam-policy-binding`。`run.jobs.setIamPolicy` が要る）は、mlbot-dev の PR #436 で `deploy` から `setup` に移りました（D-20261130-0142-2）。`dev-deployer` での fetch の `deploy` は、実機ではまだ確かめていません。
- fetch のジョブがまだ無い初回は、`setup`（admin）→ `image` → `deploy` → `setup`（admin）の順です。ジョブが無いうちは `setup` が `run.invoker` を付けられないので、`deploy` の後にもう一度実行します。
- `mlbot-builder` は admin の `cloudrun.sh setup` が作ります。無いうちは、スクリプトはその actAs を飛ばします（setup の後に `--apply` をやり直す）。それまで dev から `image` はできません。
- 実機で確かめたこと（2026-11-30）: `image` の `gcloud builds submit` は、上の source のバケットの権限（`devDeployer`・`devDeployerSource`）で足りた。`schedule` の `gcloud run jobs deploy` は image の読み取りが足りずに失敗したので、リポジトリ `mlbot` だけに `roles/artifactregistry.reader` を足した（D-20261130-0234）。足した後の `schedule` は、`BROKER=bitflyer` の `--set-secrets` つきで通った（deploy する主体に Secret の参照の権限は要らなかった。値を読むのは実行 SA）。設定ファイルの `gcloud storage cp` は 403 で失敗した（置く前に宛先を読み、`storage.objects.get` を求める）。権限は足さず、Cloud Storage の JSON API の upload（create・delete だけで足りる）で置いた（D-20261130-0950）。
- 実機でまだ確かめていないこと: `cloudrun.sh config` の操作そのもの（mlbot-dev#432 の後片付けの PR で入る。同じ API の upload は上のとおり通った）。次の deploy のときに確かめる。権限が足りなければ、足す前に監督役に相談する（IAM の変更・Secret の値は足さない）。

## 最初の 1 回（ユーザー、admin）

admin（`Ubuntu-24.04`）の端末で、上から 1 行ずつ実行します。

```bash
git -C ~/dotfiles pull --ff-only
bash ~/dotfiles/wsl/admin/setup-dev-deployer-gcp.sh
```

dry-run の表示で、「付けない権限は入っていない」と、`(dry-run) gcloud …` の行が SA の作成・カスタムロール 3 つ・project の付与 6 件・actAs 3 件・バケットの付与 2 件・Artifact Registry のリポジトリ `mlbot` への付与 1 件・鍵の作成だけであることを確かめます。`remove-iam-policy-binding` があれば、外してよい付与かを確かめます。

```bash
bash ~/dotfiles/wsl/admin/setup-dev-deployer-gcp.sh --apply
```

鍵を dev の root に渡します（Windows の PowerShell、1 行。最後に admin を止める）。Issue #107 から、鍵は作業ユーザーの場所に置きません。先に [gcp-sa-token.md](gcp-sa-token.md) の「ユーザーの手順」の 1 で仕組みを入れておきます。

```powershell
wsl -d Ubuntu-24.04 -- sh -c 'cat ~/.config/dev-deployer/gcp-deployer-key.json' | wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh --install-key dev-deployer --apply; wsl --terminate Ubuntu-24.04
```

dev の専用の gcloud の設定を作ります（dev。既定の `~/.config/gcloud` は変えない）。token は設定に書きません。`~/.local/bin/gcloud` が、この `CLOUDSDK_CONFIG` の呼び出しに `dev-deployer` の token を渡します（[gcp-sa-token.md](gcp-sa-token.md) の「仕組み」）。

```bash
CLOUDSDK_CONFIG=$HOME/.config/dev-deployer/gcloud gcloud config set project first-impression-490413
CLOUDSDK_CONFIG=$HOME/.config/dev-deployer/gcloud gcloud config set core/disable_usage_reporting true
bash /home/issei/dotfiles-main/wsl/dev/verify-dev-boundary.sh
CLOUDSDK_CONFIG=$HOME/.config/dev-deployer/gcloud gcloud run jobs list --region=asia-northeast1
```

`verify-dev-boundary.sh` に `gcloud の中に SA の鍵がある` と `gcloud の設定に auth/access_token_file がある` の NG が無く、最後の行が成功すれば終わりです。`mlbot-builder` がまだ無ければ、admin で mlbot-dev の `cloudrun.sh setup` を実行した後に、`setup-dev-deployer-gcp.sh --apply` をもう一度実行します（鍵は作り直さない）。

## 戻し方

- 前のイメージに戻す: main の前の commit を checkout した worktree で bot は `image` と `schedule`、fetch は `image` と `deploy` を実行し直す。急ぐときは `gcloud run jobs update <ジョブ> --region=asia-northeast1 --image=<前の image>`（dev-deployer で）。前の image は `gcloud run jobs describe` の結果を判断記録に残しておく。
- 設定ファイルを戻す: 前の commit の設定ファイルで `cloudrun.sh config` をやり直す（`config` のある main の checkout で、環境変数 `CONFIG` に前の設定ファイルの path を渡す）。イメージも戻すときは、先に設定を戻す（前のイメージが今の設定を読めないことがある）。
- Scheduler を止める: `cloudrun.sh pause`。

## 止め方・鍵

- すぐ止める（漏れたと思われるとき、admin）: `gcloud iam service-accounts disable dev-deployer@first-impression-490413.iam.gserviceaccount.com --project=first-impression-490413`（`enable` で戻せる）。
- SA を無効にしても、dev の root が作り済みの token は最大 1 時間使える場合があるものとして扱う（新しい token は作れなくなる。[gcp-sa-token.md](gcp-sa-token.md) の「鍵の作り直し・無効化」）。
- 鍵の作り直し: [gcp-sa-token.md](gcp-sa-token.md) の「ユーザーの手順」の 3（`dev-deployer` の例）。admin で新しい鍵を作り、`setup-gcp-sa-token.sh --install-key dev-deployer --apply` で dev の root に渡し、古い鍵を消す。dev の gcloud の設定はそのまま（token を指している）。`verify-dev-boundary.sh` は 90 日より古い鍵に `WARN` を出す。
- 全部消す（admin）: project の付与 6 件を `gcloud projects remove-iam-policy-binding first-impression-490413 --member=serviceAccount:dev-deployer@first-impression-490413.iam.gserviceaccount.com --role=<ロール> --all` で外し、`gcloud iam service-accounts delete dev-deployer@first-impression-490413.iam.gserviceaccount.com`、`gcloud iam roles delete devDeployer`（`devDeployerSource`・`devDeployerConfigObject` も）を `--project=first-impression-490413` で実行する。SA 単位・バケット単位の付与は SA を消すと効かなくなる。dev では `rm -rf ~/.config/dev-deployer` と、dev の root の鍵を消す（Windows の PowerShell で `wsl -d dev -u root -- rm /etc/gcp-sa-token/keys/dev-deployer.json`。次の作り直しで token も消える）。
- 一覧から外したロール: project の付与は `--apply` が外す（dry-run にも出る）。actAs・バケットの付与は外さないので、admin で `gcloud iam service-accounts remove-iam-policy-binding`・`gcloud storage buckets remove-iam-policy-binding` で外す。

## 採らない案

| 案 | 採らない理由 |
| --- | --- |
| 承認つきの仕組み（Cloud Build の tag のトリガー `deploy`・`infra-plan`・`infra-apply`、`prod-infra`・`prod-deployer-*`、不変条件の検査、Console の Approve。PR #72） | ユーザーの決定 D-20261130-0139: 承認の機能は要らず、chat の OK で merge して deploy してよい。infra の変更のたびに Console の操作が残り、GitHub の接続と bootstrap も要る。時間をかけすぎて価値が出ていない。スクリプトとテストは消した（D-20261130-1024。Git の履歴に残る）。GCP に残っていないことの確かめは [infra-approval.md](infra-approval.md) の「採らない案」 |
| `dev-infra-viewer` に deploy の権限を足す | 既定の gcloud が常に書き込みできるようになる。用途ごとに SA を分ける決まり（[infra-credentials.md](infra-credentials.md) の「書き込みを足す」） |
| `dev-deployer` に owner 相当・IAM の変更を渡し、infra も dev から | dev の中のどのセッションも本番の IAM を変えられるようになり、今の線より大きく下がる（D-20261130-0139 の退けた案） |
| 設定ファイルにバケット全体の `roles/storage.objectAdmin` | データの読み取りと全削除まで入る。`storage.objectAdmin` は `setIamPolicy` も含む（D-20261130-0142-3） |
| fetch の `deploy` のためにジョブ単位で `run.jobs.setIamPolicy` を付ける | IAM の変更は admin のまま（D-20261130-0142-2）。`run.invoker` の付与は mlbot-dev の `setup` に移ったので（PR #436）、`deploy` にこの権限は要らない |
