# 本番の deploy は、ユーザーが Cloud Build で Approve したときだけ動く（Issue #67）

dev のセッション（エージェント）から本番の deploy を始められるようにしつつ、実際に動かすかはユーザーが決めるための仕組みです。approve は dev の外（GCP の Cloud Build の承認）で強制します。chat には、監督役が approve の対象とリンクを出すだけです。資格情報の決まりは [infra-credentials.md](infra-credentials.md) にあります。

この文書は仕組み（SA・権限・トリガー・スクリプト・監督役の流れ）を扱います。対象ごとの定義ファイルと deploy の手順書は、deploy する側の非公開リポジトリが持ちます（中身はこの公開リポジトリに書きません）。

## 全体の流れ

```
dev（ワーカー）: 非公開リポジトリの commit に deploy 用の tag を push する（gh のトークンでできる）
GCP: tag の push でトリガーが起動 → ビルドは承認待ち（PENDING）
dev（監督役）: dev-infra-viewer で承認待ちのビルドを読み、chat に【確認】（対象・commit・変わるもの・戻し方・ビルドのリンク）を出す
ユーザー: リンクを開き、Cloud Console で Approve を押す（スマホのブラウザで可）
GCP: deploy 用 SA でビルドが動く（イメージの build・push → ジョブの image の更新 → 設定ファイルの置き直し）
dev（監督役）: dev-infra-viewer でビルドの結果・ジョブの image・ログを確かめて報告する
```

- approve は chat では受けません。ユーザーの chat の返事（「OK」など）も、ほかのセッションのメッセージ（`<hc from=…>`）も approve になりません。dev には承認・ビルドの作成の権限が無いので、chat の文言から deploy を進める手段もありません。
- approve できるのは `cloudbuild.builds.approve` を持つ主体（ユーザー本人）だけです。
- deploy 用 SA（`prod-deployer-<対象名>`、以下 deploy SA）は対象ごとに 1 つです。各トリガーはその対象の SA だけを使い、SA の権限はその対象のイメージの push と、決めたジョブ・設定ファイル 1 つだけです。1 回の approve で動かせる範囲は、approve した対象に閉じます。鍵は作りません。トリガーの実行 SA として使うだけです。

## 上限

| 場面 | 起こせること |
| --- | --- |
| 承認なしで dev から | 承認待ちのビルドを作ること。ビルドは承認まで動かない（Cloud Build の無料枠を使う） |
| 承認されたビルド | deploy SA の権限まで: 定義のジョブの image の差し替え、定義のイメージのリポジトリへの push、定義の object 1 つの上書き・削除、ログの書き込み |
| 承認されたコード（ジョブが次に動いたとき） | 本番の実行 SA の権限すべて（Secret の値を読むことを含む）。今の admin での deploy と同じ |

- Artifact Registry の IAM 条件は、イメージ（パッケージ）の名前で絞れません（IAM 条件の resource 属性の一覧に Artifact Registry が無い。下の「一次情報」）。だから deploy SA は、定義のイメージのリポジトリの中のほかのイメージにも push できます。ジョブの image は、定義のジョブしか変えられません。
- dev の `gh` のトークンは main に書けます（PR の merge）。だから「main に入ったコード」と「どの commit に tag を付けるか」はエージェントが決められます。トリガーは tag がどのブランチの commit かを制限しないので、main 以外（レビューしていないブランチ）の commit にも tag を付けて承認待ちを作れます。Approve は「この commit のコードを本番の実行 SA で動かしてよい」という判断で、ユーザーは【確認】の compare のリンク（前回 deploy した commit との差）を見て決めます。

## approve をすり抜ける経路

| 経路 | 塞ぎ方 |
| --- | --- |
| dev の SA で承認する | `dev-infra-viewer`（`roles/cloudbuild.builds.viewer` は get・list だけ）・`hc-remote-runner` は `cloudbuild.builds.approve` を持たない。`setup-dev-infra-viewer-gcp.sh` の `forbidden_permissions` に `cloudbuild.builds.approve`・`create`・`update` と `cloudbuild.buildtriggers.create`・`update`・`delete`・`run` があり、入れば止まる |
| dev から承認なしのビルドを deploy SA で動かす（`gcloud builds submit`・トリガーの直接実行） | `cloudbuild.builds.create` と deploy SA への actAs が要る。dev のどの SA にも持たせない。deploy SA への actAs は、トリガーを作る admin（ユーザー本人）だけが持つ |
| トリガーの承認を外す・手順を変える | Cloud Build Editor のロールで、トリガーが承認を要求するかを変えられる。`roles/cloudbuild.builds.editor` は「承認を外せる主体」として扱い、dev のどの SA にも持たせない |
| dev の gh のトークンで承認する | 承認は GCP の権限で、GitHub では承認できない。GitHub でできるのは tag の push（承認待ちを作る）と、GitHub 接続を壊すこと（deploy が止まるだけ） |
| chat の文言を approve とみなす | approve を chat で受けないので、経路がない |
| deploy SA の資格情報を持ち出す | 鍵を作らない。ビルドの手順はトリガーのインライン設定で、`docker build` に `--network=cloudbuild` を付けない。付けなければ、Dockerfile の `RUN`（approve した commit のコード）に build の資格情報（ADC）を渡さない |
| 承認できる主体が増えている | `setup-deploy-approval-gcp.sh` の dry-run が、project で承認できる主体・承認を外せる主体（`roles/owner`・`roles/editor`・`roles/cloudbuild.builds.approver`・`roles/cloudbuild.builds.editor`、承認・ビルド・トリガーの変更の権限を持つカスタムロール）を一覧で出す。`--approver` で渡した主体以外がいれば、`--apply` は何も変えずに 0 以外で止まる。無視して進めるフラグは無い |

## approve の単位と記録

- 単位: 1 つのビルド ID = 1 つの対象（トリガー 1 つ）× 1 つの commit SHA。tag 名は識別に使いません（tag を消して別の commit に付け直すと、同じ tag 名で SHA の違うビルドが並ぶため）。
- 承認の根拠は Console のビルドの画面に出る SHA です。chat の【確認】は案内にすぎません（dev のエージェントが書くので、ずれて書かれうる）。ユーザーは Console の SHA が【確認】の SHA と同じことを確かめてから Approve します。
- 対象（ジョブ・イメージの置き場・設定ファイルの object・tag の形）は、トリガーのインラインの手順と deploy SA の権限で固定されます。対象を変えるには admin の `--apply` が要ります。`--apply` は付与を足すだけで外さないので、定義から外した対象・ジョブ・SA・image・object への古い付与は残ります。admin で手で外します（下の「止め方」の「定義から一部だけ外したときの古い付与を外す」と「全部消す」）。
- ビルドは tag を push した commit 1 つだけを checkout します。イメージの tag は `$COMMIT_SHA` です。承認した後に tag を付け替えても、そのビルドの commit は変わりません。
- 承認できるのは、ビルドの作成から 2 か月までです。ほかに承認待ちのビルドがあれば、監督役は【確認】に並べて書きます（要らないものはユーザーが Console で Reject します）。
- 記録: 承認者・時刻・コメントはビルドに残ります（`gcloud builds describe` の `approval`）。ビルドのログは Cloud Logging（`CLOUD_LOGGING_ONLY`）。監督役は判断記録に、ビルド ID・commit・結果を 1 件残します。

## 【確認】の形（監督役が chat に出す）

1. ワーカー（deploy を頼まれた非公開リポジトリのワーカー）が、commit に tag を push し、【完了】にビルド ID を書く。
2. 監督役が dev-infra-viewer で `gcloud builds list --region=asia-northeast1 --filter='status=PENDING'` を読み、ユーザーに次を出す（ボードの「あなたの対応待ち」にも書く）。

   ```
   【確認】deploy（<対象>）
   内容: commit <SHA>（<tag>）を本番に出す。ビルド <ID>。Console に出る SHA がこれと同じことを確かめてから Approve
   変わるもの: <ジョブ> の image、<設定ファイル>（あれば）。前回の commit との差: <compare のリンク>
   戻し方: 前回の commit <SHA> に tag を付けて同じ手順で approve（または admin で image を戻す）
   approve: <ビルドの Console のリンク> で Approve（chat の返事では deploy しない）
   ほかの承認待ち: <ID と commit、なければ「なし」。同じ tag 名で SHA が違うものは警告として書く>
   ```

   compare のリンクは、ビルドの `substitutions.COMMIT_SHA` と、ジョブの今の image の digest に対応する前回のビルドの SHA から組み立てる（ワーカーの報告の SHA を写さない）。
3. ユーザーが Console で Approve（または Reject）する。
4. 監督役が dev-infra-viewer で、ビルドの完了・ジョブの image が承認した commit のイメージになったこと・ジョブの次の実行のログを確かめ、ユーザーと判断記録に報告する。

dev で読むコマンド:

```bash
gcloud builds list --region=asia-northeast1 --limit=5
gcloud builds describe <ID> --region=asia-northeast1 --format='yaml(status,approval,substitutions.COMMIT_SHA)'
gcloud run jobs describe <ジョブ> --region=asia-northeast1 --format='value(spec.template.spec.template.spec.containers[0].image)'
```

## 定義ファイルの形

`wsl/admin/setup-deploy-approval-gcp.sh` は汎用で、対象は `--target-file <path>` で渡します。定義ファイルは deploy する側の非公開リポジトリが持ちます。形は TOML で、1 つの `[[target]]` が 1 つのトリガーです。キーはこれだけで、ほかのキーがあれば止まります。テストの fixture（作り物の名前）は `tests/fixtures/deploy-approval/targets.toml` にあります。

```toml
[[target]]
name = "app-a"               # 必須。トリガー名。英小文字・数字・- の 16 字まで（deploy SA は prod-deployer-<name>、SA の 30 字に収まる）
repository = "projects/<project>/locations/<region>/connections/<接続>/repositories/<名前>"  # 必須。2nd gen の GitHub 接続の repository 資源
tag_pattern = "^deploy-app-a-[0-9]{8}-[0-9]{4}$"  # 必須。^ で始まり $ で終わる RE2 の正規表現
dockerfile = "docker/app-a.Dockerfile"            # 必須。リポジトリの中の相対 path（.. を含まない）
image = "<region>-docker.pkg.dev/<project>/<リポジトリ>/<名前>"  # 必須。tag・digest を付けない
jobs = ["app-a-job-1", "app-a-job-2"]             # 必須。image だけを更新する Cloud Run のジョブ（1 つ以上）
runtime_sa = "app-a-runner@<project>.iam.gserviceaccount.com"  # 必須。jobs の実行 SA（actAs を付ける相手。これ以外に actAs を付けない）
config_src = "config/app-a.toml"                  # 任意。commit の中の path
config_dest = "gs://<バケット>/<object>"           # 任意（config_src と組）。object 1 つ。ワイルドカードなし
```

| キー | 型 | 必須 | 確かめること |
| --- | --- | --- | --- |
| `name` | 文字列 | 必須 | `[a-z]([a-z0-9-]{0,14}[a-z0-9])?`、ファイルの中で重複しない |
| `repository` | 文字列 | 必須 | `projects/<--project>/locations/<--region>/connections/<接続>/repositories/<名前>` |
| `tag_pattern` | 文字列 | 必須 | `^` で始まり `$` で終わる 1 行 |
| `dockerfile` | 文字列 | 必須 | 相対 path、`..` なし、`[A-Za-z0-9._/-]` だけ |
| `image` | 文字列 | 必須 | `<--region>-docker.pkg.dev/<--project>/<リポジトリ>/<名前>` |
| `jobs` | 文字列の配列 | 必須 | 空でない、重複しない、Cloud Run のジョブ名の形 |
| `runtime_sa` | 文字列 | 必須 | SA のメールアドレス。dry-run で各ジョブの実行 SA と同じか読んで確かめ、違えば止まる |
| `config_src` | 文字列 | 任意 | `config_dest` と両方書くか、両方書かない。相対 path |
| `config_dest` | 文字列 | 任意 | `gs://<バケット>/<object>`。バケットは uniform bucket-level access（dry-run で読んで確かめ、違えば止まる） |

## スクリプトが作るもの（`wsl/admin/setup-deploy-approval-gcp.sh`）

```bash
wsl/admin/setup-deploy-approval-gcp.sh --target-file <定義ファイル> --approver <ユーザー本人の account>          # dry-run
wsl/admin/setup-deploy-approval-gcp.sh --target-file <定義ファイル> --approver <ユーザー本人の account> --apply  # admin だけ
```

- 既定は dry-run です。作る SA・ロール・付与・トリガー（インラインの手順を含む）と、承認できる主体の一覧を表示し、変更系の gcloud を 1 つも呼びません。`--apply` は、dry-run が表示したものと同じ引数で gcloud を呼びます（`tests/test_setup_deploy_approval_gcp.sh` で確かめている）。同じ定義で何度実行しても同じ状態になります（ある SA・ロール・トリガーは作り直さず、定義にそろえる）。定義から消したものの付与・トリガーは外しません（上の「approve の単位と記録」）。
- dev（`/etc/dotfiles-role` が `dev`）では、`--apply` は gcloud を呼ぶ前に止まります。
- `--apply` は、次のどれかがあれば何も変えずに止まります: `--approver` 以外に承認できる・承認を外せる主体がいる、確かめられないもの（IAM ポリシー・既定のロールの中身・ジョブの実行 SA・repository 資源・バケットの設定）がある。ジョブの実行 SA が `runtime_sa` と違う、バケットが uniform bucket-level access でない、のときは dry-run でも止まります。

### deploy SA の権限

対象ごとの `prod-deployer-<対象名>` に、その対象の定義の資源だけに付けます。

| 権限 | 付ける資源 | 理由 |
| --- | --- | --- |
| カスタムロール `deployJobImage`（`run.jobs.get`・`run.jobs.update`・`run.operations.get`） | 定義の `jobs` の各ジョブ（ジョブ単位の IAM） | image の更新 |
| `roles/iam.serviceAccountUser`（actAs） | 定義の `runtime_sa` の SA だけ（SA 単位の IAM） | ジョブを更新するには実行 SA への actAs が要る |
| カスタムロール `deployImagePush`（`artifactregistry.repositories.get`・`artifactregistry.repositories.downloadArtifacts`・`artifactregistry.repositories.uploadArtifacts`・`artifactregistry.tags.create`・`artifactregistry.tags.update`） | 定義の `image` のリポジトリ | イメージの push。パッケージ名の IAM 条件は使えないので、リポジトリ単位（上の「上限」）。`downloadArtifacts` は push の途中の layer の確認のために入れていて、同じリポジトリの image を pull できる |
| カスタムロール `deployConfigObject`（`storage.objects.create`・`storage.objects.delete`）+ IAM 条件 `resource.name == "projects/_/buckets/<バケット>/objects/<object>"` | `config_dest` のバケット | object 1 つの置き直し（上書きには delete が要る） |
| `roles/logging.logWriter` | project | ビルドのログ |

`roles/artifactregistry.writer` は付けません。push に要らない権限（`artifactregistry.attachments.delete` などの削除、apt・yum・KFP の形式の書き込み、`packages.update`・`files.update`・`repositories.exportArtifacts` など）を含み、`*.delete` は下の「持たせないもの」に当たるからです。`deployImagePush` の権限は、Artifact Registry の IAM のドキュメント（[access-control](https://cloud.google.com/artifact-registry/docs/access-control)、[roles-permissions/artifactregistry](https://cloud.google.com/iam/docs/roles-permissions/artifactregistry)）と `gcloud iam roles describe roles/artifactregistry.writer`・`roles/artifactregistry.reader` の中身（2026-11-29）で選びました: push に `uploadArtifacts`・`tags.create`、tag の上書きに `tags.update`、リポジトリの確認と既にある layer の確認に `repositories.get`・`downloadArtifacts`。ドキュメントは docker の push を権限ごとに書いていないので、実機の初回の deploy で push が権限で失敗したら、足す権限を監督役に相談します（`*.delete`・リポジトリの作成や設定の変更・IAM の変更は足さない）。

GitHub 接続（2nd gen）から source を取るのに deploy SA に要る権限は、一次情報に書かれていません（接続のトークンの Secret を読むのは Cloud Build の service agent）。スクリプトは付けません。実機で source の取得が権限で失敗したら、監督役に相談します（`roles/cloudbuild.readTokenAccessor` を repository 資源に付けるかの判断）。

持たせないもの（スクリプトの `forbidden_permissions`・`forbidden_roles`。付けるロールの中身を毎回 `gcloud iam roles describe` で読み、入っていれば止まる）:

- 鍵・トークンの発行: `iam.serviceAccountKeys.create`・`iam.serviceAccounts.getAccessToken`・`getOpenIdToken`・`signBlob`・`signJwt`・`implicitDelegation`。`iam.*` は actAs・get・list だけを許す
- IAM の変更（`*.setIamPolicy`）、`secretmanager.*`、`billing.*`、`cloudbuild.*`、`cloudscheduler.*`
- 削除（`*.delete`。`deployConfigObject` の条件つきの `storage.objects.delete` だけを除く）
- `run.jobs.create`・`run.jobs.run`・`run.jobs.runWithOverrides`、`storage.objects.get`・`storage.objects.list`
- ロール: `roles/owner`・`roles/editor`・`roles/viewer`・`roles/run.admin`・`roles/run.developer`、`roles/cloudbuild.*`・`roles/secretmanager.*`

`gcloud storage cp` が上書きのときに `storage.objects.get`・`list` を要求しないかは実機で確かめます（要求するなら、同じ object 名の条件つきで `storage.objects.get` だけを足すかを相談する。`list` は足さない）。

### トリガーのインラインの手順

手順は admin のスクリプトがトリガーに書き込みます。承認した commit は手順（どのジョブを、どの args・env・Secret の参照で更新するか）を変えられません。対象ごとに同じ形です。

1. `docker build -f <dockerfile> -t <image>:$COMMIT_SHA .`（`--network` を付けない）
2. `docker push <image>:$COMMIT_SHA`、push したイメージの digest を `/workspace/image-digest` に書く
3. `gcloud run jobs update <ジョブ> --region --project --image=<digest> --quiet`（image だけ。args・env・SA・Secret・volume は変えない）。ジョブが複数なら 1 つずつ
4. 定義に設定ファイルがあれば `gcloud storage cp <config_src> <config_dest>`（1 つだけ）
5. `options.logging: CLOUD_LOGGING_ONLY`（指定した SA のビルドで必須）

トリガーは `--require-approval`、`--tag-pattern=<tag_pattern>`、`--service-account=projects/<project>/serviceAccounts/prod-deployer-<name>@…` で作ります。

初版に入れない操作（admin のまま）: Scheduler の pause・resume・作成、ジョブの args・env・SA・Secret の参照・volume の変更、ジョブの作成・実行・削除、ジョブが持つ状態のデータの操作、Secret の更新。

## ユーザーが 1 回だけ行う作業

deploy する側の非公開リポジトリに定義ファイルと手順書ができてから行います。

1. admin で cloudresourcemanager API を有効にする（dev の `gcloud projects get-iam-policy` が `SERVICE_DISABLED` で失敗する件）。

   ```bash
   gcloud services enable cloudresourcemanager.googleapis.com --project=first-impression-490413
   ```

2. GitHub: 非公開リポジトリだけに Cloud Build の GitHub App を入れる（GitHub の画面）。GCP の画面（Cloud Build → リポジトリ → 2nd gen）で接続を作り、そのリポジトリをつなぐ（接続のトークンは Secret Manager に入る）。つないだ repository 資源の名前を定義ファイルの `repository` に書く。
3. dev で dry-run を読み、admin で同じ dry-run を読んでから `--apply` する。

   ```bash
   wsl/admin/setup-deploy-approval-gcp.sh --target-file <定義ファイル> --approver <ユーザー本人の account>
   wsl/admin/setup-deploy-approval-gcp.sh --target-file <定義ファイル> --approver <ユーザー本人の account> --apply
   ```

   本人以外の承認できる主体がいれば `--apply` は止まります（下の「承認できる主体を本人だけにする」）。
4. 試しの tag を push し、ビルドが PENDING で止まる（承認なしでは deploy されない）ことを確かめてから、Console で Reject する。
5. 試しの対象（Dockerfile の `RUN` で `curl -s -m 5 -H 'Metadata-Flavor: Google' http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/email` を実行し、成功したら build を失敗させるもの）で Approve し、`RUN` から metadata server に届かないことを確かめる。届いたら上限の「承認されたコード」に deploy SA の権限を足し、`docker build --network=none` にできるかを相談する。
6. admin の Policy Troubleshooter で、`dev-infra-viewer`・`hc-remote-runner` に `cloudbuild.builds.approve`・`cloudbuild.builds.create`・`cloudbuild.buildtriggers.update` と、deploy SA への `iam.serviceAccounts.actAs` が許可されないことを確かめる（[infra-credentials.md](infra-credentials.md) の「6. できないことを確かめる」と同じ形）。
7. 実際の deploy で、スマホのブラウザから【確認】のリンクを開いて Approve し、ジョブの image が承認した commit のイメージになることを確かめる。

### 承認できる主体を本人だけにする

dry-run の「承認できる主体・承認を外せる主体」に `--approver` 以外が出たら、admin で外してから dry-run からやり直します。Compute Engine の既定の SA（`<project 番号>-compute@developer.gserviceaccount.com`）が `roles/editor` を持っていたら:

```bash
gcloud projects remove-iam-policy-binding first-impression-490413 \
  --member=serviceAccount:<project 番号>-compute@developer.gserviceaccount.com --role=roles/editor
```

外したあと、admin の `gcloud builds submit` には、ビルド専用の SA（image の push とログだけ）を `--service-account` で渡します（非公開リポジトリの手順書）。admin の deploy は、この仕組みが壊れたときの戻り道なので、トリガー経由には寄せません。

## 戻し方

- 前のイメージに戻す: 前回の commit に tag を付けて同じ流れで Approve する。急ぐときは admin で `gcloud run jobs update <ジョブ> --region=asia-northeast1 --image=<前の image>`。
- 設定ファイルを戻す: 前回の commit に tag を付けて同じ流れで Approve する（設定ファイルも前回の commit のものになる）。

## 止め方

- 1 つの対象の deploy を止める（admin）: トリガーを無効にする。承認待ちのビルドは Console で Reject する。

  ```bash
  gcloud builds triggers update github <対象名> --region=asia-northeast1 --project=first-impression-490413 --disabled
  ```

  `--disabled` を使えるかは admin の `gcloud builds triggers update github --help` で確かめる。使えなければ Console のトリガーの画面で「無効にする」。
- deploy SA を止める（admin）: SA を無効にすると、承認されたビルドも deploy できなくなる。

  ```bash
  gcloud iam service-accounts disable prod-deployer-<対象名>@first-impression-490413.iam.gserviceaccount.com --project=first-impression-490413
  ```

- 全部消す（admin）: トリガー（`gcloud builds triggers delete <対象名> --region=asia-northeast1`）、deploy SA（`gcloud iam service-accounts delete prod-deployer-<対象名>@…`）、カスタムロール（`gcloud iam roles delete deployJobImage --project=first-impression-490413`、`deployImagePush`・`deployConfigObject` も。この 3 つは全対象で共有するので、消すのは全対象を外すときだけ。1 対象だけ外すときはトリガーと deploy SA だけを消す）。
- 定義から一部だけ外したときの古い付与を外す（admin）: 対象を残したまま、ジョブを外す・`runtime_sa`・`image`・`config_dest` を変えたときは、deploy SA を消せないので、外したものの付与だけを外します。`<member>` は `serviceAccount:prod-deployer-<対象名>@first-impression-490413.iam.gserviceaccount.com` です。

  ```bash
  # 外したジョブ
  gcloud run jobs remove-iam-policy-binding <ジョブ> --region=asia-northeast1 --project=first-impression-490413 \
    --member=<member> --role=projects/first-impression-490413/roles/deployJobImage
  # 前の runtime_sa
  gcloud iam service-accounts remove-iam-policy-binding <前の runtime_sa> --project=first-impression-490413 \
    --member=<member> --role=roles/iam.serviceAccountUser
  # 前の image のリポジトリ。リポジトリが変わったときだけ（同じリポジトリの中でイメージ名だけ変えたときは外さない。付与はリポジトリ単位なので、外すと今の image も push できなくなる）。
  # ほかの対象が同じリポジトリを使っていても、付与は対象ごとの SA なので外してよい
  gcloud artifacts repositories remove-iam-policy-binding <前のリポジトリ> --location=asia-northeast1 --project=first-impression-490413 \
    --member=<member> --role=projects/first-impression-490413/roles/deployImagePush
  # 前の config_dest（条件つきの付与なので、付けたときと同じ条件を渡す）
  gcloud storage buckets remove-iam-policy-binding gs://<前のバケット> --project=first-impression-490413 \
    --member=<member> --role=projects/first-impression-490413/roles/deployConfigObject \
    --condition='expression=resource.name == "projects/_/buckets/<前のバケット>/objects/<前の object>",title=deploy-config-<対象名>'
  ```

  対象ごと外すときは、上の「全部消す」でその対象のトリガーと deploy SA を消します（SA を消すと、その SA への付与は効かなくなります）。

dev に deploy SA の資格情報が無いことは、`wsl/dev/verify-dev-boundary.sh` が確かめます（どの gcloud の設定・`~/.config` の下の鍵のファイルにも `prod-deployer-*` があれば NG）。

## 採らない案

| 案 | approve なしで dev から起こせることの上限 | 採らない理由 |
| --- | --- | --- |
| A. chat の approve だけ（deploy SA の鍵を dev に置き、hook・監督役の手順で止める） | deploy SA の権限すべて（ジョブの更新 + 実行 SA への actAs = 本番の実行 SA として任意のコードを動かせる） | approve をすり抜けたときの上限が本番の実行 SA の権限になる。hook は歯止めで、防御線ではない |
| B2. Cloud Deploy の承認 | dev にリリースの作成の権限が要る | delivery pipeline・manifest に作り直す必要があり大きい。料金を一次情報で確かめられなかった |
| B3. Privileged Access Manager | 承認後の時間内は dev の SA が deploy の権限を持つ | 組織のない project で使えるかが一次情報で分からない（組織の service agent を使う） |
| B4. 時間を切った IAM 条件 | 期限内は dev の SA が deploy の権限を持つ | 毎回 admin が要る |
| B5. GitHub Environments の承認 | dev の gh のトークン（承認者本人のトークン）で REST から承認できる | GitHub Free の非公開リポジトリでは使えない |
| ビルドの手順を非公開リポジトリの cloudbuild の yaml に置く | — | approve した commit が手順（ジョブの args・env・Secret の参照）を変えられる |

## 一次情報（2026-11-29 に確認）

- 承認つきトリガー、`cloudbuild.builds.approve`、2 か月: https://docs.cloud.google.com/build/docs/securing-builds/gate-builds-on-approval
- トリガーのインライン設定、tag の正規表現、単一の commit の checkout: https://docs.cloud.google.com/build/docs/automating-builds/create-manage-triggers
- `gcloud builds triggers create github` の `--inline-config=PATH`・`--repository`・`--tag-pattern`・`--require-approval`・`--service-account=projects/<project>/serviceAccounts/<email>`: https://docs.cloud.google.com/sdk/gcloud/reference/builds/triggers/create/github 、更新は https://docs.cloud.google.com/sdk/gcloud/reference/builds/triggers/update/github
- ロールと権限: https://docs.cloud.google.com/build/docs/iam-roles-permissions
- 指定した SA（`CLOUD_LOGGING_ONLY`、作成・実行に actAs が要る）: https://docs.cloud.google.com/build/docs/securing-builds/configure-user-specified-service-accounts
- `--network=cloudbuild` で ADC が渡る: https://docs.cloud.google.com/build/docs/build-config-file-schema
- 2nd gen の GitHub 接続（トークンの Secret は Cloud Build の service agent が読む）: https://docs.cloud.google.com/build/docs/automating-builds/github/connect-repo-github 、 https://docs.cloud.google.com/build/docs/automating-builds/github/build-repos-from-github
- IAM 条件の resource 属性（Artifact Registry が無い）: https://docs.cloud.google.com/iam/docs/conditions-resource-attributes 、 https://docs.cloud.google.com/artifact-registry/docs/access-control
- 料金（無料枠: 月 2,500 build-minutes、e2-standard-2）: https://cloud.google.com/build/pricing
