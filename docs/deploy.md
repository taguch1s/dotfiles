# 本番の application の deploy は、承認なしの tag のトリガーで動く（Issue #67・#71）

dev のセッション（エージェント）が、対象リポジトリの commit を本番に出す（Cloud Run のジョブの image と設定ファイルを置き直す）ための仕組みです。deploy は承認なしで動き、監督役が決めて進めます（D-20261129-2345 の 2）。deploy SA と deploy のトリガーを作る・変えるのは infra の変更で、ユーザーが Cloud Console で Approve したときだけ動きます（[infra-approval.md](infra-approval.md)）。資格情報の決まりは [infra-credentials.md](infra-credentials.md) にあります。

この文書は仕組み（SA・権限・トリガー・スクリプト・監督役の流れ）を扱います。対象ごとの定義ファイルと deploy の手順書は、deploy する側の非公開リポジトリが持ちます（中身はこの公開リポジトリに書きません）。

## 全体の流れ

```
dev（ワーカー）: 対象リポジトリの main に入った commit に deploy-<対象名>-<YYYYMMDD>-<HHMM> の tag を push する（gh のトークンでできる）
GCP: tag の push で対象のトリガー（承認なし、prod-deployer-<対象名>）が起動 → image の build・push → ジョブの image の更新 → 設定ファイルの置き直し
dev（監督役）: dev-infra-viewer でビルドの結果・ジョブの image・次の実行のログを確かめ、判断記録に残す（ユーザーに確認しない）
```

- deploy 用 SA（`prod-deployer-<対象名>`、以下 deploy SA）は対象ごとに 1 つです。各トリガーはその対象の SA だけを使い、SA の権限はその対象のイメージの push と、決めたジョブ・設定ファイル 1 つだけです。鍵は作りません。トリガーの実行 SA として使うだけです。
- 手順はトリガーのインライン設定です。deploy する commit は手順（どのジョブを、どの args・env・Secret の参照で更新するか）を変えられません。手順と deploy SA の権限を変えるのは infra の変更（承認つき）です。
- tag は main に入った commit にだけ付けます。これは監督役のプロンプトでワーカーに課す決まりで、防御線ではありません（下の「上限」）。

## 上限

| 場面 | 起こせること |
| --- | --- |
| 承認なしで dev から（deploy の tag の push） | deploy SA の権限まで: 定義のジョブの image の差し替え、定義のイメージのリポジトリへの push、定義の object 1 つの上書き・削除、ログの書き込み |
| deploy したコード（ジョブが次に動いたとき） | 本番の実行 SA の権限すべて（Secret の値を読むことを含む）。今の admin での deploy と同じ |

- dev の `gh` のトークンは main に書け（PR の merge）、トリガーは tag がどのブランチの commit かを制限しないので、エージェントが選んだ任意の commit を本番で動かせます。ビルドは 1 つの commit だけを checkout するので、tag を main の commit に限る検査はトリガーではできません。これはユーザーが受け入れた上限です（D-20261129-2345 の 2。#67 の承認つきの deploy より広い）。
- Artifact Registry の IAM 条件は、イメージ（パッケージ）の名前で絞れません（IAM 条件の resource 属性の一覧に Artifact Registry が無い。下の「一次情報」）。だから deploy SA は、定義のイメージのリポジトリの中のほかのイメージにも push できます。ジョブの image は、定義のジョブしか変えられません。

## dev から deploy SA の権限を越えられないこと

| 経路 | 塞ぎ方 |
| --- | --- |
| dev から任意の手順のビルドを deploy SA で動かす（`gcloud builds submit`・トリガーの直接実行） | `cloudbuild.builds.create` と deploy SA への actAs が要る。dev のどの SA にも持たせない（`check-infra-invariants-gcp.sh` が確かめる） |
| トリガーの手順・実行 SA を変える | `cloudbuild.builds.update`（作成は `cloudbuild.builds.create`）が要る（`cloudbuild.buildtriggers.*` という権限は無く、トリガーもこれで認可される）。dev のどの SA にも持たせない。変えるのは承認つきの infra の変更だけ |
| deploy SA の資格情報を持ち出す | 鍵を作らない。`docker build` に `--network=cloudbuild` を付けない。付けなければ、Dockerfile の `RUN`（deploy する commit のコード）に build の資格情報（ADC）を渡さない |
| dev に deploy SA の資格情報を置く | `wsl/dev/verify-dev-boundary.sh` が、どの gcloud の設定・`~/.config` の下の鍵のファイルにも `prod-deployer-*` があれば NG にする |

## deploy の単位と記録

- 単位: 1 つのビルド ID = 1 つの対象（トリガー 1 つ）× 1 つの commit SHA。tag 名は識別に使いません（tag を消して別の commit に付け直すと、同じ tag 名で SHA の違うビルドが並ぶため）。
- ビルドは tag を push した commit 1 つだけを checkout します。イメージの tag は `$COMMIT_SHA` です。
- 対象（ジョブ・イメージの置き場・設定ファイルの object・tag の形）は、トリガーのインラインの手順と deploy SA の権限で固定されます。`setup-deploy-gcp.sh --apply` は付与を足すだけで外さないので、定義から外した対象・ジョブ・SA・image・object への古い付与は残ります（下の「止め方」の「定義から一部だけ外したときの古い付与を外す」と「全部消す」）。
- 記録: ビルドのログは Cloud Logging（`CLOUD_LOGGING_ONLY`）。監督役は判断記録に、ビルド ID・対象・commit・結果を 1 件残します。

## 監督役の流れ

1. 監督役が deploy を決め、ワーカーに頼む（ユーザーに確認しない）。ワーカーは main に入った commit に tag を push し、【完了】に tag・commit・ビルド ID を書く。
2. 監督役が dev-infra-viewer で、ビルドの完了・ジョブの image が tag の commit のイメージになったこと・ジョブの次の実行のログを確かめ、判断記録に残してユーザーに報告する（報告だけ。確認は求めない）。
3. 失敗したら、前の commit に新しい tag を付けて戻すかを監督役が決める（下の「戻し方」）。

dev で読むコマンド:

```bash
gcloud builds list --region=asia-northeast1 --limit=5
gcloud builds describe <ID> --region=asia-northeast1 --format='yaml(status,substitutions.COMMIT_SHA,substitutions.TAG_NAME)'
gcloud run jobs describe <ジョブ> --region=asia-northeast1 --format='value(spec.template.spec.template.spec.containers[0].image)'
```

## 定義ファイルの形

`wsl/admin/setup-deploy-gcp.sh` は汎用で、対象は `--target-file <path>` で渡します。定義ファイルは deploy する側の非公開リポジトリが持ちます。形は TOML で、1 つの `[[target]]` が 1 つのトリガーです。キーはこれだけで、ほかのキーがあれば止まります。テストの fixture（作り物の名前）は `tests/fixtures/deploy/targets.toml` にあります。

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

## スクリプトが作るもの（`wsl/admin/setup-deploy-gcp.sh`）

ふつうは、対象リポジトリの infra スクリプトが承認つきの infra の変更（`infra-apply` のビルド、`prod-infra` で動く）の中で呼びます（[infra-approval.md](infra-approval.md) の「対象リポジトリとの受け渡し」）。admin から直接呼んでも同じです。

```bash
bash "$DOTFILES_DIR/wsl/admin/setup-deploy-gcp.sh" --target-file <定義ファイル> --project "$GCP_PROJECT" --region "$GCP_REGION"          # dry-run
bash "$DOTFILES_DIR/wsl/admin/setup-deploy-gcp.sh" --target-file <定義ファイル> --project "$GCP_PROJECT" --region "$GCP_REGION" --apply  # infra-apply の中か admin
```

- 既定は dry-run です。作る SA・ロール・付与・トリガー（インラインの手順を含む）を表示し、変更系の gcloud を 1 つも呼びません。`--apply` は、dry-run が表示したものと同じ引数で gcloud を呼びます（`tests/test_setup_deploy_gcp.sh` で確かめている）。同じ定義で何度実行しても同じ状態になります（ある SA・ロール・トリガーは作り直さず、定義にそろえる）。定義から消したものの付与・トリガーは外しません（上の「deploy の単位と記録」）。
- dev（`/etc/dotfiles-role` が `dev`）では、`--apply` は gcloud を呼ぶ前に止まります。Cloud Build の中には `/etc/dotfiles-role` が無いので `--apply` できます。
- `--apply` は、確かめられないもの（既定のロールの中身・ジョブの実行 SA・repository 資源・バケットの設定）があれば何も変えずに止まります。ジョブの実行 SA が `runtime_sa` と違う、バケットが uniform bucket-level access でない、のときは dry-run でも止まります。
- 承認できる主体の検査は、このスクリプトではなく `check-infra-invariants-gcp.sh` が infra の変更の前後に行います（[infra-approval.md](infra-approval.md) の「不変条件」）。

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

手順はスクリプトがトリガーに書き込みます。deploy する commit は手順（どのジョブを、どの args・env・Secret の参照で更新するか）を変えられません。対象ごとに同じ形です。

1. `docker build -f <dockerfile> -t <image>:$COMMIT_SHA .`（`--network` を付けない）
2. `docker push <image>:$COMMIT_SHA`、push したイメージの digest を `/workspace/image-digest` に書く
3. `gcloud run jobs update <ジョブ> --region --project --image=<digest> --quiet`（image だけ。args・env・SA・Secret・volume は変えない）。ジョブが複数なら 1 つずつ
4. 定義に設定ファイルがあれば `gcloud storage cp <config_src> <config_dest>`（1 つだけ）
5. `options.logging: CLOUD_LOGGING_ONLY`（指定した SA のビルドで必須）

トリガーは `--no-require-approval`（create・update とも明示し、前の承認の設定を残さない）、`--tag-pattern=<tag_pattern>`、`--service-account=projects/<project>/serviceAccounts/prod-deployer-<name>@…` で作ります。

初版に入れない操作（infra の変更か admin のまま）: Scheduler の pause・resume・作成、ジョブの args・env・SA・Secret の参照・volume の変更、ジョブの作成・実行・削除、ジョブが持つ状態のデータの操作、Secret の更新。

## 最初の 1 回

ユーザーの手作業は、[infra-approval.md](infra-approval.md) の「最初の 1 回」（GitHub の接続と bootstrap）だけです。deploy SA と deploy のトリガーは、そのあと最初の承認つきの infra の変更（対象リポジトリの infra スクリプトがこのスクリプトを呼ぶ）で作ります。定義ファイルの `repository` には、GitHub の接続でつないだ repository 資源の名前を書きます。

実機で確かめること（監督役とユーザー。結果は Issue #71 にコメントする）:

1. 最初の deploy の tag で、承認なしにビルドが動き、ジョブの image が tag の commit のイメージになる。
2. 試しの対象（Dockerfile の `RUN` で `curl -s -m 5 -H 'Metadata-Flavor: Google' http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/email` を実行し、成功したら build を失敗させるもの）で、`RUN` から metadata server に届かないことを確かめる。届いたら上限の「deploy したコード」に deploy SA の権限を足し、`docker build --network=none` にできるかを相談する。
3. admin の Policy Troubleshooter で、`dev-infra-viewer`・`hc-remote-runner` に `cloudbuild.builds.approve`・`cloudbuild.builds.create`・`cloudbuild.builds.update` と、deploy SA・`prod-infra` への `iam.serviceAccounts.actAs` が許可されないことを確かめる（[infra-credentials.md](infra-credentials.md) の「6. できないことを確かめる」と同じ形）。

## 戻し方

- 前のイメージに戻す: 前回の commit に新しい deploy の tag を付ける（承認なし。監督役が決めてよい）。急ぐときは admin で `gcloud run jobs update <ジョブ> --region=asia-northeast1 --image=<前の image>`。
- 設定ファイルを戻す: 前回の commit に新しい deploy の tag を付ける（設定ファイルも前回の commit のものになる）。

## 止め方

- 1 つの対象の deploy を止める（ユーザーが Console で、admin で、または承認つきの infra の変更で）: トリガーを無効にする。動いているビルドは Console で取り消す。

  ```bash
  gcloud builds triggers update github <対象名> --region=asia-northeast1 --project=first-impression-490413 --disabled
  ```

  `--disabled` を使えるかは admin の `gcloud builds triggers update github --help` で確かめる。使えなければ Console のトリガーの画面で「無効にする」。
- deploy SA を止める（admin か、承認つきの infra の変更）: SA を無効にすると、トリガーが動いても deploy できなくなる。

  ```bash
  gcloud iam service-accounts disable prod-deployer-<対象名>@first-impression-490413.iam.gserviceaccount.com --project=first-impression-490413
  ```

- 全部消す（admin か、承認つきの infra の変更）: トリガー（`gcloud builds triggers delete <対象名> --region=asia-northeast1`）、deploy SA（`gcloud iam service-accounts delete prod-deployer-<対象名>@…`）、カスタムロール（`gcloud iam roles delete deployJobImage --project=first-impression-490413`、`deployImagePush`・`deployConfigObject` も。この 3 つは全対象で共有するので、消すのは全対象を外すときだけ。1 対象だけ外すときはトリガーと deploy SA だけを消す）。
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

deploy は承認なしの tag のトリガー 1 つの方式にします（D-20261129-2345 の 2）。

| 案 | 採らない理由 |
| --- | --- |
| deploy を承認つきにする（#67 の形） | ユーザーの決定（deploy は任せてよい、承認つきで任せたいのは infra）と逆 |
| deploy SA の鍵を dev に置き、dev から `gcloud builds submit` する | dev に置く資格情報の上限が deploy SA の権限 + ビルドの作成になり、[infra-credentials.md](infra-credentials.md) の「鍵を作らない」を崩す。tag の push で足りる |
| dev の SA に `cloudbuild.builds.create` と deploy SA への actAs を足す | dev の SA が任意の手順のビルドを deploy SA で動かせる（手順を固定できない）。`dev-infra-viewer` の `forbidden_permissions` を崩す |
| main への push（merge）で deploy する | 出す時を選べない。今の tag の形（どの commit を出したかが tag で残る）を変える理由がない |
| ビルドの手順を非公開リポジトリの cloudbuild の yaml に置く | deploy する commit が手順（ジョブの args・env・Secret の参照）を変えられる |

## 一次情報（2026-11-29 に確認）

- トリガーのインライン設定、tag の正規表現、単一の commit の checkout: https://docs.cloud.google.com/build/docs/automating-builds/create-manage-triggers
- `gcloud builds triggers create github` の `--inline-config=PATH`・`--repository`・`--tag-pattern`・`--[no-]require-approval`・`--service-account=projects/<project>/serviceAccounts/<email>`: https://docs.cloud.google.com/sdk/gcloud/reference/builds/triggers/create/github 、更新は https://docs.cloud.google.com/sdk/gcloud/reference/builds/triggers/update/github
- ロールと権限: https://docs.cloud.google.com/build/docs/iam-roles-permissions
- 指定した SA（`CLOUD_LOGGING_ONLY`、作成・実行に actAs が要る）: https://docs.cloud.google.com/build/docs/securing-builds/configure-user-specified-service-accounts
- `--network=cloudbuild` で ADC が渡る: https://docs.cloud.google.com/build/docs/build-config-file-schema
- 2nd gen の GitHub 接続（トークンの Secret は Cloud Build の service agent が読む）: https://docs.cloud.google.com/build/docs/automating-builds/github/connect-repo-github 、 https://docs.cloud.google.com/build/docs/automating-builds/github/build-repos-from-github
- IAM 条件の resource 属性（Artifact Registry が無い）: https://docs.cloud.google.com/iam/docs/conditions-resource-attributes 、 https://docs.cloud.google.com/artifact-registry/docs/access-control
- 料金（無料枠: 月 2,500 build-minutes、e2-standard-2）: https://cloud.google.com/build/pricing
