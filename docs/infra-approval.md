# 本番の infra の変更（SA・IAM・API）は、ユーザーが admin で行う（Issue #71）

本番の GCP の資源のうち、SA の作成・IAM の付与・API の有効化・Secret の作成と更新・課金に関わるもの（mlbot-dev の `cloudrun.sh setup`・`channel`・`alert`、`wsl/admin/setup-*-gcp.sh` の `--apply` など）は、これまでどおりユーザーが admin（`Ubuntu-24.04`）で行います。application の deploy（ジョブの image・設定・定義、Scheduler、設定ファイル）は、ユーザーが chat で OK と言ったものを dev から `dev-deployer` で行います（[deploy.md](deploy.md)）。資格情報の決まりは [infra-credentials.md](infra-credentials.md) にあります。

決定: D-20261130-0139（ユーザー: 承認の機能は要らない。chat で OK と言ったら merge して deploy してよい。権限の管理は今と同じ程度でよい）。

## 流れ

```
dev（ワーカー）: スクリプトを書き、dev で dry-run（dev-infra-viewer で今の状態を読み、変わるものを表示）
dev（監督役）: 【確認】に、何が変わるか・戻し方と、admin で貼って実行する手順（dry-run → --apply）を出す
admin（ユーザー）: dry-run の表示を確かめて --apply（終わったら admin を止める）
dev（監督役）: dev-infra-viewer で適用後の状態を確かめて報告する
```

- 監督役が出す手順は、上から 1 行ずつ貼って実行できる形にします（`git -C ~/dotfiles pull --ff-only` などの前準備を含める）。
- admin で `--apply` するのは、dry-run が変更系のコマンドをすべて表示するスクリプトだけです（[infra-credentials.md](infra-credentials.md) の「実装の流れ」）。

## 採らない案

承認つきの仕組み（Cloud Build の GitHub の接続、tag で起動するトリガー `infra-plan`・`infra-apply`・`deploy`、project の owner の `prod-infra` と `infra-planner`・`prod-deployer-*` の SA、不変条件の検査、Cloud Console の Approve。PR #72、D-20261129-2345）は採りません。ユーザーの決定 D-20261130-0139 で、D-20261129-2345 の「承認ベース」は Console の Approve ではなく chat の OK の意味だと訂正されました。承認の機能を付けなくても chat の OK で merge して deploy してよく、権限の管理は今と同じ程度（dev が自分の権限を自分で広げられない）でよいので、GitHub の接続・bootstrap・infra の変更のたびの Console の操作は要りません。bootstrap は実行していません。この仕組みのスクリプトとテストは消しました（D-20261130-1024。Git の履歴に残る）。

消す前に、この仕組みの資源が project に残っていないかを dev の `dev-infra-viewer` で読みました（2026-11-30）。

- 無かったもの: SA（`prod-infra`・`infra-planner`・`prod-deployer-*`）、カスタムロール（`deployJobImage`・`deployImagePush`・`deployConfigObject`。削除済みの一覧にも無い）、Cloud Build のトリガー（`asia-northeast1` と `global` に 1 件も無い）。`mlbot-bot`・`mlbot-fetch`・`mlbot-builder`・Compute Engine の既定の SA の SA 単位の IAM と、`asia-northeast1` の Cloud Run のジョブ 6 件の IAM にも、この仕組みの SA への付与は無い。
- 読めなかったもの: Cloud Build の GitHub の接続（`cloudbuild.connections.list` が無い）、project の IAM（Cloud Resource Manager API が無効）、Artifact Registry のリポジトリ `mlbot` の IAM（`getIamPolicy` の権限が無い）。バケットの IAM は読んでいない（`dev-infra-viewer` にバケットの読み取りが無い）。接続は、この仕組みのスクリプトではなくユーザーが Console で作るもので、あるかどうかは admin で `gcloud builds connections list --region=asia-northeast1 --project=first-impression-490413` を実行すると分かる（読むだけ）。
