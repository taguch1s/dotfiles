# 本番の infra の変更は、ユーザーが Cloud Build で Approve したときだけ動く（Issue #71）

dev のセッション（エージェント）が本番の GCP の資源（SA・付与・トリガー・ジョブの定義など）の作成・変更を始められるようにしつつ、実際に変えるかはユーザーが Cloud Console の Approve で決めるための仕組みです。application の deploy は承認なしで動きます（[deploy.md](deploy.md)）。資格情報の決まりは [infra-credentials.md](infra-credentials.md) にあります。

この文書は仕組み（SA・トリガー・不変条件・スクリプト・監督役の流れ）を扱います。infra の定義と infra スクリプトの中身は対象の非公開リポジトリが持ちます（この公開リポジトリには書きません）。

決定: D-20261129-2345（ユーザー。infra は project の全権でも承認ベースなら可、ユーザーの手作業を無くす、application の deploy は承認なしでよい）。#67（deploy を承認つき、infra は admin の手作業）の作り直しです。

## 全体の流れ

```
dev（ワーカー）: 対象リポジトリの infra の定義・スクリプトを直して main に入れ、その commit に infra-<YYYYMMDD>-<HHMM> の tag を push する
GCP: 同じ tag で 2 つのビルドが起動する
  infra-plan  （承認なし、読み取り専用の infra-planner SA）: commit の infra スクリプトの dry-run と、不変条件の検査を出す
  infra-apply （--require-approval、prod-infra SA = project の owner）: 承認待ち（PENDING）
dev（監督役）: dev-infra-viewer で 2 つのビルドを読み、chat に【確認】infra を出す
ユーザー: plan のログと compare の差分を読み、Console で infra-apply を Approve（または Reject）
GCP: infra-apply が commit の infra スクリプトを dry-run → --apply で実行 → 最後に不変条件の検査（違反があればビルドを失敗にする）
dev（監督役）: 結果を dev-infra-viewer で確かめて報告する
```

- Approve は chat では受けません。ユーザーの chat の返事も、ほかのセッションのメッセージ（`<hc from=…>`）も Approve になりません。dev のどの SA にも承認・ビルドの作成・トリガーの変更の権限が無いので、chat の文言から infra の変更を進める手段もありません。
- Approve は「この commit の infra スクリプトを project の owner の権限で実行してよい」という判断です。plan の出力は commit のスクリプトが書くので、判断の根拠は compare の差分（GitHub が出す）で、plan は助けにすぎません。不変条件の検査は dotfiles の固定の SHA のコードなので、commit からは変えられません。

## 主体と上限

| 主体 | 作り方 | 権限 | 鍵 |
| --- | --- | --- | --- |
| `prod-infra`（infra SA） | bootstrap（admin、1 回だけ） | `roles/owner`（project の全権。D-20261129-2345） | 作らない。`infra-apply` の実行 SA としてだけ使う |
| `infra-planner`（plan SA） | bootstrap | `dev-infra-viewer` と同じロール（`setup-dev-infra-viewer-gcp.sh --print-roles` の一覧を共有）+ `roles/logging.logWriter`（`CLOUD_LOGGING_ONLY` のビルドに要る） | 作らない |
| `prod-deployer-<対象名>`（deploy SA） | 承認つきの infra の変更（対象リポジトリの infra スクリプトが `setup-deploy-gcp.sh` を呼ぶ） | [deploy.md](deploy.md) の「deploy SA の権限」（#67・#69 から変えない） | 作らない |
| ビルド専用の SA など、対象リポジトリの資源 | 承認つきの infra の変更 | 対象リポジトリの定義のとおり | — |

| 場面 | 起こせること（上限） |
| --- | --- |
| 承認なしで dev から（infra） | `infra-plan` のビルドを作ること（commit のスクリプトが `infra-planner` の読み取りの範囲で動く。dev がすでに `dev-infra-viewer` で読める範囲と同じ）と、承認待ちの `infra-apply` を作ること |
| 承認なしで dev から（deploy） | deploy SA の権限まで、かつ deploy したコードがジョブの次の実行で本番の実行 SA の権限すべて（Secret の値を読むことを含む）を使える。dev の `gh` のトークンは main に書け、tag は main 以外の commit にも付けられるので、エージェントが選んだ任意の commit を本番で動かせる（ユーザーが受け入れた。D-20261129-2345 の 2。[deploy.md](deploy.md)） |
| 承認された `infra-apply` | project の全権。承認した commit のスクリプトが何をしてもよい（IAM・トリガー・承認できる主体の変更を含む） |

- `prod-infra` は `roles/owner` なので承認の権限（`cloudbuild.builds.approve`）も持ちます。`prod-infra` は承認されたビルドの中でしか動かず、承認されたビルドはどうせ owner の権限を持つので、上限は変わりません。だから不変条件の許可リストに入れます。
- `infra-plan` は承認なしで commit のスクリプトを動かしますが、`infra-planner` は読み取りだけで、dev の `dev-infra-viewer` と同じ範囲です。plan のビルドのログは Cloud Logging に残り、公開されません。

## 不変条件

承認できる主体と dev の SA の決まりを、`wsl/admin/check-infra-invariants-gcp.sh`（読み取りだけ）が IAM ポリシーとトリガーを読んで確かめます。`infra-plan` は apply の前の状態で、`infra-apply` は `--apply` の後で実行します（apply の後に違反があればビルドを失敗にし、監督役がユーザーに知らせる）。検査の手順はトリガーのインライン設定に置くので、commit から外せません。承認された commit は owner なので違反を作ることはできます（防げない）が、黙っては作れません。

```bash
bash ~/dotfiles/wsl/admin/check-infra-invariants-gcp.sh --approver <ユーザー本人の account>                      # bootstrap の後
bash ~/dotfiles/wsl/admin/check-infra-invariants-gcp.sh --approver <ユーザー本人の account> --before-bootstrap   # bootstrap の前
```

終了コード: 0 = 違反なし、1 = 違反あり、2 = 引数の誤り、3 = 確かめられないもの（読めない IAM ポリシー・ロールの中身など）がある。

確かめること:

1. project の付与で、許可リストの外の主体が次の権限を持たない。各ロールの中身は `gcloud iam roles describe` で読み、ロール名で決め打ちしません。
   - 承認とビルド: `cloudbuild.builds.approve`・`create`・`update`
   - トリガーの変更: `cloudbuild.buildtriggers.create`・`update`・`delete`・`run`（この名前の権限は実在しません。トリガーの作成・変更は `cloudbuild.builds.create`・`update` で認可されるので、実際には上の行で見ています。将来できたときのために正規表現には残しています）
   - SA として動くこと・なりすまし: `iam.serviceAccounts.actAs`・`getAccessToken`・`getOpenIdToken`・`signBlob`・`signJwt`・`implicitDelegation`、`iam.serviceAccountKeys.create`
   - IAM の変更: `*.setIamPolicy`、カスタムロールの中身の変更 `iam.roles.create`・`update`・`undelete`（許可した主体のカスタムロールに権限を足されないため）
2. `prod-infra` と各 `prod-deployer-*` の SA 単位の IAM で、許可リストの外の主体が actAs などを持たない。
3. トリガー（bootstrap の後）: `infra-apply` は承認つき（`approvalConfig.approvalRequired`）で実行 SA が `prod-infra`、`infra-plan` は実行 SA が `infra-planner`。`prod-infra` で動く承認なしのトリガーが無い。
4. `dev-infra-viewer`・`hc-remote-runner`・`infra-planner`・`prod-deployer-*` は、上の危険な権限を持てば名前を出して違反にする。

許可リスト（上の権限を持ってよい主体）:

| 主体 | 理由 |
| --- | --- |
| `user:<--approver>`（ユーザー本人） | 承認する人 |
| `serviceAccount:prod-infra@<project>.iam.gserviceaccount.com` | 承認されたビルドの中でしか動かない（上の「主体と上限」） |
| `serviceAccount:service-<project 番号>@gcp-sa-*.iam.gserviceaccount.com`、旧形式の `serviceAccount:service-<project 番号>@serverless-robot-prod.iam.gserviceaccount.com`（Cloud Run）と `serviceAccount:service-<project 番号>@compute-system.iam.gserviceaccount.com`（Compute Engine）、`serviceAccount:<project 番号>@cloudservices.gserviceaccount.com`（Google APIs Service Agent）。どれも Google 管理の service agent | Google が管理し、鍵を作れず、ユーザーやエージェントが成り代われない。Google APIs Service Agent は既定で `roles/editor` を持つ。D-20261129-2357、D-20261130-0042 |

- service agent は、`<project 番号>` がこの project の番号と一致するものだけを通します（番号が違う・形に合わないものは違反）。通したものは role と一緒に必ず表示します。Issue #71 の受け入れ条件の文言（`--approver`・`prod-infra`・Compute Engine の既定の SA）より 1 種類広いのは、この service agent のためです。
- service agent でも、通すのはロールが既定の `roles/<名前>.serviceAgent`（末尾の大文字・小文字は区別しない。`roles/containerregistry.ServiceAgent` があるため）のときだけです。Google APIs Service Agent は `roles/editor` も通します。それ以外のロール（`roles/owner`・`roles/cloudbuild.builds.approver`・`projects/…` のカスタムロールなど）で危険な権限を持てば、主体とロールを出して違反にします（D-20261130-0042-2。service agent の形の主体に承認やなりすましの権限を足されても通さないため）。
- 古い Cloud Build の SA（`<project 番号>@cloudbuild.gserviceaccount.com`）とユーザーが作った SA は許可リストに入れません。古い Cloud Build の SA は、それを使うビルドを作れる主体が成り代われるからです。`roles/cloudbuild.builds.builder`（`cloudbuild.builds.create` を含む）を持っていれば違反になります（下の「違反が出たとき」）。
- `deleted:` の member は表示だけします。
- Compute Engine の既定の SA（`<project 番号>-compute@developer.gserviceaccount.com`）の `roles/editor` は、`--before-bootstrap` のときだけ「bootstrap が外す」として違反に数えません。bootstrap の `--apply` が外します。

### 違反が出たとき

- 許可リストの外の主体が承認・ビルドの作成・トリガーの変更・actAs・`setIamPolicy` を持っている: admin で付与を外してからやり直します。

  ```bash
  gcloud projects remove-iam-policy-binding first-impression-490413 --member=<member> --role=<role>
  ```

- 古い Cloud Build の SA が `roles/cloudbuild.builds.builder` を持っている: 使っていなければ外します（admin の `gcloud builds submit` が既定の SA に頼っているなら、ビルド専用の SA を `--service-account` で渡す形にしてから外す）。

  ```bash
  gcloud projects remove-iam-policy-binding first-impression-490413 \
    --member=serviceAccount:<project 番号>@cloudbuild.gserviceaccount.com --role=roles/cloudbuild.builds.builder
  ```

- 上の形に入らない旧形式の service agent（`service-<project 番号>@<別の domain>.iam.gserviceaccount.com`）が危険な権限を持って違反になった: Google 管理の service agent か [service agents の一覧](https://cloud.google.com/iam/docs/service-agents) で確かめ、そうなら `wsl/admin/check-infra-invariants-gcp.sh` の `classify` の正規表現に domain を足す Issue を立てます。足すまでは検査は違反のまま止まります（付与を外すと、その Google のサービスが動かなくなるので外さない）。
- 確かめられない（終了コード 3）: たいてい cloudresourcemanager API が無効で IAM ポリシーを読めないときです。admin で `gcloud services enable cloudresourcemanager.googleapis.com --project=first-impression-490413` を実行してからやり直します。

## 何が実行されるか（トリガーのインラインの手順）

bootstrap がトリガーに書き込みます。承認した commit は手順を変えられません。

| 手順 | `infra-plan` | `infra-apply` |
| --- | --- | --- |
| `fetch-dotfiles`（`gcr.io/cloud-builders/git`） | `git fetch --depth=1 https://github.com/taguch1s/dotfiles.git <固定の SHA>` を `/dotfiles` に取り、`git rev-parse HEAD` が固定の SHA と同じかを確かめる | 同じ |
| `plan` | `bash <infra スクリプト>`（dry-run） | `bash <infra スクリプト>`（dry-run。apply の直前の状態をログに残す） |
| `invariants` | 固定の SHA を `/tmp/dotfiles-check`（共有の volume ではない）に取り直し、`git rev-parse HEAD` を確かめてから `bash /tmp/dotfiles-check/wsl/admin/check-infra-invariants-gcp.sh --approver … --project … --region …` | — |
| `apply-invariants` | — | `bash <infra スクリプト> --apply` の後、成否にかかわらず `invariants` と同じ検査をする。apply か検査のどちらかが失敗すればビルドを失敗にする |

- 検査が共有の volume `/dotfiles` を使わないのは、`plan`・`apply` の手順が `/dotfiles` を書けるからです。`infra-plan` は承認の無い commit を動かすので、その commit が `/dotfiles` の検査スクリプトを書き換えて「違反なし」を偽れないよう、検査の手順は自分で取り直します。同じ理由で、Cloud Build が全手順に mount する HOME（`/builder/home`）と `/workspace` も使いません（`cd /` し、HOME・`CLOUDSDK_CONFIG` を空の一時ディレクトリにし、git の global・system の設定と hook を読まず、取り直した作業ツリーが HEAD と同じかを `git diff --quiet HEAD` で確かめる。gcloud の資格情報は metadata から取る）。`infra-apply` は承認された commit（`prod-infra` で動く）なので、同じ container の中での改ざんは上限として受け入れます。
- `plan`・`apply-invariants`・`invariants` は `gcr.io/google.com/cloudsdktool/cloud-sdk:slim` で動き、`export PATH=/usr/lib/google-cloud-sdk/platform/bundledpythonunix/bin:$PATH` で gcloud に同梱の python3（3.14）を使います（このイメージには system の python3 が無い）。
- 環境変数: `DOTFILES_DIR=/dotfiles`、`GCP_PROJECT`、`GCP_REGION`、`CLOUDSDK_CORE_DISABLE_PROMPTS=1`。
- `options.logging: CLOUD_LOGGING_ONLY`（指定した SA のビルドで必須）、timeout 3600s。
- tag の形: `^infra-[0-9]{8}-[0-9]{4}$`（2 つのトリガーで同じ）。
- 固定の SHA は bootstrap の `--dotfiles-sha`（既定は bootstrap を実行した checkout の HEAD。`--apply` では origin/main に含まれる commit に限る）。段 1 では、SHA を上げるには admin で bootstrap を同じ 2 行で実行し直します（`git -C ~/dotfiles pull --ff-only` の後）。承認つきの infra の変更の中で SHA を上げる形は段 2 以降で決めます。

## 対象リポジトリとの受け渡し（子 Issue 向け）

対象リポジトリ（非公開）の infra スクリプトが守る形です。

- 入口: リポジトリの root からの `deploy/infra/apply.sh`（bootstrap の `--infra-script` の既定。変えるなら bootstrap に渡す）。トリガーは `bash deploy/infra/apply.sh` と `bash deploy/infra/apply.sh --apply` で、リポジトリの root を作業ディレクトリにして呼びます。
- 既定は dry-run: 変更系の gcloud をすべて表示し、1 つも呼ばない。`--apply` は dry-run と同じ引数で呼ぶ。同じ commit で何度実行しても同じ状態になる（「定義にそろえる」形。消すものは明示する）。
- `plan`（dry-run）は `infra-planner`（読み取りだけ）で動くので、dry-run は読み取りの gcloud しか呼ばないこと。読めないものは「確かめられない」と表示して最後まで進む形にすると、plan のログが読みやすい。
- 渡される環境変数: `DOTFILES_DIR`（固定の SHA の dotfiles）、`GCP_PROJECT`、`GCP_REGION`。python3 は gcloud に同梱の 3.14（`tomllib` が使える）。
- deploy SA と deploy のトリガーを作るときは、固定の SHA の dotfiles の `setup-deploy-gcp.sh` を呼ぶ（定義ファイルの形は [deploy.md](deploy.md) の「定義ファイルの形」）。

  ```bash
  bash "$DOTFILES_DIR/wsl/admin/setup-deploy-gcp.sh" --target-file <定義ファイル> --project "$GCP_PROJECT" --region "$GCP_REGION"           # dry-run
  bash "$DOTFILES_DIR/wsl/admin/setup-deploy-gcp.sh" --target-file <定義ファイル> --project "$GCP_PROJECT" --region "$GCP_REGION" --apply   # apply.sh --apply のとき
  ```

  `setup-deploy-gcp.sh` は `/etc/dotfiles-role` が `dev` のときだけ `--apply` を拒みます。Cloud Build の中には `/etc/dotfiles-role` が無いので `--apply` できます。
- dev での dry-run（読み取り専用の `dev-infra-viewer` で動く）:

  ```bash
  DOTFILES_DIR=/home/issei/dotfiles-main GCP_PROJECT=first-impression-490413 GCP_REGION=asia-northeast1 bash deploy/infra/apply.sh
  ```

- infra の変更の tag は main に入った commit にだけ付ける: `git tag infra-$(date +%Y%m%d-%H%M) <main の commit> && git push origin <tag>`。deploy の tag は `deploy-<対象名>-<YYYYMMDD>-<HHMM>`（[deploy.md](deploy.md)）。

## 最初の 1 回（ユーザー）

前提: Issue #71（この仕組み）と対象リポジトリの子 Issue の段 1 が main に入っていること。

1. **GitHub の接続（ブラウザ、1 回だけ）**: OAuth の画面があるのでスクリプトにできません。
   1. Cloud Console の Cloud Build → リポジトリ → 「2nd gen」（https://console.cloud.google.com/cloud-build/repositories/2nd-gen?project=first-impression-490413 ）で、region `asia-northeast1` の「ホスト接続を作成」→ GitHub を選び、接続を作る（接続のトークンは Secret Manager に入る）。
   2. GitHub の画面で Cloud Build の GitHub App を入れるとき、「Only select repositories」で対象リポジトリだけを選ぶ。
   3. 接続の「リポジトリをリンク」で対象リポジトリをつなぐ。手順の一次情報: https://cloud.google.com/build/docs/automating-builds/github/connect-repo-github
2. **admin で貼って実行する**（`Ubuntu-24.04`。ユーザー本人の gcloud で）:

   ```bash
   git -C ~/dotfiles pull --ff-only
   gcloud config set project first-impression-490413
   gcloud services enable cloudresourcemanager.googleapis.com --project=first-impression-490413
   bash ~/dotfiles/wsl/admin/bootstrap-infra-approval-gcp.sh
   ```

   最後の行は dry-run です。表示を読み、「判定」に「止める理由はない」と出ていれば、同じ行に `--apply` を足して実行します。

   ```bash
   bash ~/dotfiles/wsl/admin/bootstrap-infra-approval-gcp.sh --apply
   ```

   - `--approver` を省くと、gcloud の account（ユーザー本人）を使います。SA のときは止まります。
   - `--repository` を省くと、`asia-northeast1` の接続にある repository 資源がちょうど 1 つならそれを使います。0 個・2 個以上なら一覧を出して止まるので、`--repository projects/first-impression-490413/locations/asia-northeast1/connections/<接続>/repositories/<名前>` を足します。
   - dev（`/etc/dotfiles-role` が `dev`）では `--apply` は gcloud を呼ぶ前に止まります。同じ引数で何度実行しても同じ状態になります。
3. 以後は dev から始めます。最初の infra の変更（対象リポジトリの子 Issue。deploy SA と deploy のトリガーを作る）の【確認】infra が出たら、Console で Approve します。

bootstrap がすること（dry-run がすべて表示する）:

- 読む: project 番号、SA の有無、repository 資源、トリガーの有無、Compute Engine の既定の SA の `roles/editor`、`check-infra-invariants-gcp.sh --before-bootstrap` の結果。`--apply` は、事前の検査で違反がある・確かめられないものがあるときは、変更系を 1 つも呼ばずに止まります（無視して進めるフラグは無い）。
- API の有効化: `cloudbuild`・`cloudresourcemanager`・`iam`（ほかの API は infra の変更で有効にする）。
- `prod-infra` SA の作成と `roles/owner` の付与、`infra-planner` SA の作成とロールの付与（鍵は作らない）。
- Compute Engine の既定の SA の `roles/editor` を外す（あるときだけ）。
- トリガー `infra-plan`（`--no-require-approval`、`infra-planner`）と `infra-apply`（`--require-approval`、`prod-infra`）。ある場合は定義にそろえる。
- 最後に `check-infra-invariants-gcp.sh` を実行し、0 以外なら失敗にする。

### 最初の 1 回で失敗したとき

- `roles/owner` を SA に付けられない: setIamPolicy の REST のページは「Service accounts can be made owners of a project directly without any restrictions」と書き、roles-overview は組織の無い project の basic roles について Console を使う旨を書いていて、一次情報が食い違います。gcloud で失敗したら、Console の IAM の画面で `prod-infra@first-impression-490413.iam.gserviceaccount.com` にオーナーを付け、bootstrap を同じ行でやり直します（ある付与は飛ばす）。
- 事前の検査で違反・確かめられない: 上の「違反が出たとき」。

## 【確認】infra の形（監督役が chat に出す）

1. ワーカーが main の commit に `infra-…` の tag を push し、【完了】に tag と commit を書く。
2. 監督役が dev-infra-viewer で 2 つのビルドを読み、ユーザーに次を出す（ボードの「あなたの対応待ち」にも書く）。

   ```
   【確認】infra（<対象リポジトリ>）
   内容: commit <SHA>（<tag>）の infra スクリプトを project の owner の権限で実行する。Console に出る SHA がこれと同じことを確かめてから Approve
   plan: <infra-plan のビルドのリンク>（結果: <成功・失敗>。変わるもの: <plan の要約>）
   差分: <前回 apply した commit との compare のリンク>
   不変条件: <infra-plan の invariants の結果（違反なし・違反あり・確かめられない）>
   approve: <infra-apply のビルドの Console のリンク> で Approve（chat の返事では変えない）
   ほかの承認待ち: <ID と commit、なければ「なし」>
   ```

3. ユーザーが plan のログと差分を読み、Console で Approve（または Reject）する。
4. 監督役が、`infra-apply` の結果（`apply-invariants` の手順の apply と検査）を dev-infra-viewer で確かめて報告する。検査が失敗していたら、違反の内容をユーザーに知らせる。

dev で読むコマンド:

```bash
gcloud builds list --region=asia-northeast1 --limit=5 --format='table(id,status,substitutions.TRIGGER_NAME,substitutions.TAG_NAME,substitutions.COMMIT_SHA)'
gcloud builds describe <ID> --region=asia-northeast1 --format='yaml(status,approval,substitutions.COMMIT_SHA,steps[].id,steps[].status)'
gcloud builds log <ID> --region=asia-northeast1
```

同じ tag で 2 つのトリガーが両方起動するかは、一次情報に書かれていません。最初の infra の変更（実機）で、`infra-plan` と `infra-apply` の両方のビルドができることを確かめます。

## 戻し方・止め方

- infra の変更を戻す: 前の状態に戻す commit を作り、同じ流れ（tag → plan → Approve）で戻す。
- deploy を戻す: 前の commit に新しい deploy の tag を付ける（承認なし。[deploy.md](deploy.md)）。
- 承認つきの infra を止める（ユーザー）: Console で `infra-apply` のトリガーを無効にする、または `prod-infra` を無効にする（承認されたビルドも何も変えられなくなる）。承認待ちのビルドは Console で Reject する。

  ```bash
  gcloud iam service-accounts disable prod-infra@first-impression-490413.iam.gserviceaccount.com --project=first-impression-490413
  ```

- 仕組みが壊れたときの戻り道: admin の運用スクリプト（対象リポジトリの手順書）はそのまま残します。
- 全部消す（admin）: トリガー、SA、カスタムロール。deploy のトリガーと deploy SA は対象ごとに消す（[deploy.md](deploy.md) の「全部消す」）。

  ```bash
  gcloud builds triggers delete infra-apply --region=asia-northeast1 --project=first-impression-490413
  gcloud builds triggers delete infra-plan --region=asia-northeast1 --project=first-impression-490413
  gcloud projects remove-iam-policy-binding first-impression-490413 \
    --member=serviceAccount:prod-infra@first-impression-490413.iam.gserviceaccount.com --role=roles/owner
  gcloud iam service-accounts delete prod-infra@first-impression-490413.iam.gserviceaccount.com --project=first-impression-490413
  gcloud iam service-accounts delete infra-planner@first-impression-490413.iam.gserviceaccount.com --project=first-impression-490413
  ```

  `infra-planner` の project の付与は SA を消すと効かなくなります（`deleted:` の member として残る）。Compute Engine の既定の SA の `roles/editor` は戻しません（要るときだけ、admin で `gcloud projects add-iam-policy-binding` で付け直す）。

dev に `prod-infra`・`infra-planner` の資格情報が無いことは、`wsl/dev/verify-dev-boundary.sh` が確かめます。

## 採らない案・追加の歯止め

| 案 | 採らない理由 |
| --- | --- |
| infra を admin の手作業のまま（#67） | ユーザーの手作業を無くす決定（D-20261129-2345）に反する |
| Terraform などの宣言的な道具 | Non-goal。今の `setup-*-gcp.sh` の形（dry-run と `--apply`）にそろえる |
| infra の手順を対象リポジトリの cloudbuild の yaml に置く | 承認した commit が不変条件の検査を外せる。手順はインライン設定に置く |
| 承認なしで `infra-apply` を動かす | project の全権が dev から使える |

追加の歯止め（別の Issue）: IAM の deny policy で `prod-infra` から `cloudbuild.googleapis.com/builds.approve` を外す。deny policy は「organization, folder, or project」に付けられ、`builds.approve` は deny の対応一覧にありますが、組織の無い project で使えるか（`roles/iam.denyAdmin` は組織で付ける書き方）は一次情報に書かれていません。

## 一次情報（2026-11-29 に確認。URL は docs.cloud.google.com へ転送される）

1. `cloudbuild.builds.approve` を含む既定のロール: `roles/owner`・`roles/editor`・`roles/cloudbuild.builds.editor`・`roles/cloudbuild.builds.approver` など。`roles/cloudbuild.builds.builder` と `roles/cloudbuild.serviceAgent` には approve・actAs・`buildtriggers.update` が無い（serviceAgent は `getAccessToken`・`getOpenIdToken` を持つ）。トリガーの get・list は `cloudbuild.builds.get`・`list`、create・patch は `cloudbuild.builds.create` で認可される。だから検査はロール名で決め打ちせず、ロールの中身を読む。https://cloud.google.com/iam/docs/roles-permissions/cloudbuild 、https://cloud.google.com/build/docs/iam-roles-permissions
2. SA への `roles/owner`: 「Service accounts can be made owners of a project directly without any restrictions」（https://cloud.google.com/resource-manager/reference/rest/v1/projects/setIamPolicy ）。basic roles の説明（https://cloud.google.com/iam/docs/roles-overview ）と食い違うので、上の「最初の 1 回で失敗したとき」に Console の戻り道を書いた。
3. default pool のビルドは public internet に出られる（https://cloud.google.com/build/docs/private-pools/private-pools-overview の表）。`gcr.io/cloud-builders/git` は公式の builder。だから dotfiles は `git fetch --depth=1 <url> <SHA>` で取り、SHA を確かめる。
4. 同じ tag で 2 つのトリガーが両方起動するか: 一次情報に書かれていない。実機で確かめる。
5. IAM deny: https://cloud.google.com/iam/docs/deny-overview 、https://cloud.google.com/iam/docs/deny-permissions-support
6. `gcloud builds triggers create github`・`update github` の `--[no-]require-approval`・`--inline-config`・`--tag-pattern`・`--service-account`・`--repository`: https://cloud.google.com/sdk/gcloud/reference/builds/triggers/create/github 、https://cloud.google.com/sdk/gcloud/reference/builds/triggers/update/github 。承認なしのトリガーは create・update とも `--no-require-approval` を明示する（update で前の承認を残さない）。
7. cloud-sdk のイメージには system の python3 が無く（592.0.0 で削除）、同梱の python は `/usr/lib/google-cloud-sdk/platform/bundledpythonunix/bin/python3`（3.14）: https://cloud.google.com/sdk/docs/release-notes 、https://github.com/GoogleCloudPlatform/cloud-sdk-docker
8. 指定した SA のビルドは `CLOUD_LOGGING_ONLY` が必須、トリガーを作る主体に実行 SA への actAs が要る: https://cloud.google.com/build/docs/securing-builds/configure-user-specified-service-accounts
9. Google APIs Service Agent（`<project 番号>@cloudservices.gserviceaccount.com`）は既定で `roles/editor` を持つ: https://cloud.google.com/iam/docs/service-agents
10. 承認つきトリガー: https://cloud.google.com/build/docs/securing-builds/gate-builds-on-approval
