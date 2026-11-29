#!/usr/bin/env bash
# 本番の deploy を、ユーザーが Cloud Build で Approve したときだけ動かす仕組みを admin で用意する（Issue #67）。
# 対象ごとに、鍵のない deploy 用の service account（prod-deployer-<対象名>）・カスタムロール・その対象の資源だけへの付与・
# 承認つきの Cloud Build トリガー（tag の push で起動し、手順はトリガーのインライン設定）を作る。
# 既定は dry-run（作るもの・承認できる主体の一覧を表示し、GCP は読み取りしかしない）。--apply のときだけ作る。
# 何度実行しても同じ状態になる。流れと手順は docs/deploy-approval.md、決まりは docs/infra-credentials.md。
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: setup-deploy-approval-gcp.sh --target-file PATH --approver ACCOUNT [--apply] [--project ID] [--region REGION]

--target-file  対象の定義ファイル（TOML。形は docs/deploy-approval.md の「定義ファイルの形」）
--approver     承認してよい主体（ユーザー本人の Google アカウントのメールアドレス）。
               これ以外に承認できる主体・承認を外せる主体がいれば、--apply は何も変えずに止まる
--apply        実際に作る（既定は dry-run で、変更系の gcloud を呼ばない）。dev では拒否する
--project      GCP の project（既定 first-impression-490413）
--region       Cloud Build・Cloud Run・Artifact Registry の region（既定 asia-northeast1）
EOF
}

die() {
  printf 'setup-deploy-approval-gcp: %s\n' "$*" >&2
  exit 1
}

project="first-impression-490413"
region="asia-northeast1"
target_file=""
approver=""
apply=0
while (($#)); do
  case "$1" in
    --apply) apply=1; shift ;;
    --project|--region|--target-file|--approver)
      (($# >= 2)) || die "$1 に値を指定してください"
      case "$1" in
        --project) project="$2" ;;
        --region) region="$2" ;;
        --target-file) target_file="$2" ;;
        --approver) approver="$2" ;;
      esac
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "不明な引数: $1" ;;
  esac
done
[[ -n "$target_file" ]] || { usage >&2; die "--target-file を指定してください"; }
[[ -n "$approver" ]] || { usage >&2; die "--approver（ユーザー本人のアカウント）を指定してください"; }
[[ "$approver" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$ && "$approver" != *.gserviceaccount.com ]] \
  || die "--approver は人の Google アカウントのメールアドレスにしてください: $approver"

# dev では dry-run（読み取り）だけを動かす。変更（--apply）はユーザー本人の資格情報がある admin でだけ行う
# （docs/infra-credentials.md の「実装の流れ」）。gcloud を呼ぶ前に止める。
role_file="${DOTFILES_ROLE_FILE:-/etc/dotfiles-role}"
if ((apply)) && [[ "$(cat "$role_file" 2>/dev/null)" == dev ]]; then
  die "dev ディストリでは --apply しません。dry-run の表示を確かめたら、admin（Ubuntu-24.04）で --apply してください"
fi
[[ -f "$target_file" ]] || die "定義ファイルがありません: $target_file"
command -v gcloud >/dev/null || die "gcloud が見つかりません"
command -v python3 >/dev/null || die "python3 が見つかりません"

# --- 付ける権限・ロール（ここが唯一の一覧。dry-run の表示と --apply の実行で同じ値を使う） ---
job_role="deployJobImage"
job_role_permissions=(run.jobs.get run.jobs.update run.operations.get)
config_role="deployConfigObject"
config_role_permissions=(storage.objects.create storage.objects.delete)
# image の push（Artifact Registry）。roles/artifactregistry.writer は削除の権限（artifactregistry.attachments.delete）や
# push に要らない形式の書き込みを含むので付けず、push に要る権限だけのカスタムロールにする（docs/deploy-approval.md）。
# downloadArtifacts は docker push が既にある layer を確かめるのに使う。
image_role="deployImagePush"
image_role_permissions=(artifactregistry.repositories.get artifactregistry.repositories.downloadArtifacts
  artifactregistry.repositories.uploadArtifacts artifactregistry.tags.create artifactregistry.tags.update)
# 既定のロール（中身は毎回 gcloud iam roles describe で確かめる）
actas_role="roles/iam.serviceAccountUser"
log_role="roles/logging.logWriter"
predefined_roles=("$actas_role" "$log_role")

# 付けない権限・ロール（docs/deploy-approval.md の「deploy SA の権限」）。
# 鍵・トークンの発行、IAM の変更、Secret、課金、削除、ジョブの作成・実行、Scheduler、Cloud Build、オブジェクトの読み取り。
forbidden_permissions=(
  iam.serviceAccountKeys.create
  iam.serviceAccounts.getAccessToken
  iam.serviceAccounts.getOpenIdToken
  iam.serviceAccounts.signBlob
  iam.serviceAccounts.signJwt
  iam.serviceAccounts.implicitDelegation
  run.jobs.create
  run.jobs.run
  run.jobs.runWithOverrides
  storage.objects.get
  storage.objects.list
)
forbidden_roles=(roles/owner roles/editor roles/viewer roles/run.admin roles/run.developer)
# actAs の付与（roles/iam.serviceAccountUser）が持つ iam.* はこれだけを許す
allowed_iam_permissions=(iam.serviceAccounts.actAs iam.serviceAccounts.get iam.serviceAccounts.list)

# forbidden_permission <permission> [allow_object_delete]: 付けない権限なら 0。
# storage.objects.delete は deployConfigObject（object 1 つの条件つき）だけに許す。
forbidden_permission() {
  local perm="$1" allow_delete="${2:-0}" f
  for f in "${forbidden_permissions[@]}"; do [[ "$perm" == "$f" ]] && return 0; done
  case "$perm" in
    secretmanager.*|billing.*|cloudbuild.*|cloudscheduler.*) return 0 ;;
    *.setIamPolicy) return 0 ;;
    storage.objects.delete) ((allow_delete)) && return 1; return 0 ;;
    *.delete) return 0 ;;
    iam.*)
      for f in "${allowed_iam_permissions[@]}"; do [[ "$perm" == "$f" ]] && return 1; done
      return 0
      ;;
  esac
  return 1
}
forbidden_role() {
  local role="$1" f
  for f in "${forbidden_roles[@]}"; do [[ "$role" == "$f" ]] && return 0; done
  [[ "$role" == roles/cloudbuild.* || "$role" == roles/secretmanager.* ]] && return 0
  return 1
}

# 定義そのものを先に確かめる（一覧に付けない権限・ロールが入っていたら、gcloud を呼ばずに止める）。
self_check() {
  local role perm bad=0
  for role in "${predefined_roles[@]}"; do
    if [[ "$role" != roles/* ]] || forbidden_role "$role"; then
      printf 'setup-deploy-approval-gcp: 付けないロールが一覧にある: %s\n' "$role" >&2
      bad=1
    fi
  done
  for perm in "${job_role_permissions[@]}"; do
    if forbidden_permission "$perm"; then
      printf 'setup-deploy-approval-gcp: 付けない権限がカスタムロール %s にある: %s\n' "$job_role" "$perm" >&2
      bad=1
    fi
  done
  for perm in "${image_role_permissions[@]}"; do
    if forbidden_permission "$perm"; then
      printf 'setup-deploy-approval-gcp: 付けない権限がカスタムロール %s にある: %s\n' "$image_role" "$perm" >&2
      bad=1
    fi
  done
  for perm in "${config_role_permissions[@]}"; do
    if forbidden_permission "$perm" 1; then
      printf 'setup-deploy-approval-gcp: 付けない権限がカスタムロール %s にある: %s\n' "$config_role" "$perm" >&2
      bad=1
    fi
  done
  return "$bad"
}
self_check || die "ロール・権限の一覧に付けない権限があります。一覧を直してください"

# --- 実行の道具（setup-dev-infra-viewer-gcp.sh と同じ形） ---
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

section() { printf '\n== %s\n' "$*"; }
info() { printf '      %s\n' "$*"; }
quote_command() {
  local out="" arg
  for arg in "$@"; do
    if [[ "$arg" =~ ^[A-Za-z0-9_@%+=:,./-]+$ ]]; then
      out+=" $arg"
    elif [[ "$arg" != *"'"* ]]; then
      out+=" '$arg'"
    else
      out+=" $(printf '%q' "$arg")"
    fi
  done
  printf '%s' "${out# }"
}
# 変更系の gcloud。dry-run では表示だけで呼ばない。
change() {
  if ((apply)); then
    printf '  +   %s\n' "$(quote_command gcloud "$@")"
    gcloud "$@"
  else
    printf '  (dry-run) %s\n' "$(quote_command gcloud "$@")"
  fi
}
# 作ったばかりの service account は IAM に伝わるまで数秒かかり、付与が失敗することがあるので繰り返す。
change_retry() {
  local attempt
  for attempt in 1 2 3 4 5; do
    change "$@" && return 0
    ((apply)) || return 0
    ((attempt < 5)) || break
    printf '      失敗したので %s 秒後にやり直す（%s/5）\n' "${DEPLOY_APPROVAL_RETRY_SLEEP:-5}" "$attempt" >&2
    sleep "${DEPLOY_APPROVAL_RETRY_SLEEP:-5}"
  done
  return 1
}
# 読み取り専用の gcloud。dry-run でも今の状態を表示するために呼ぶ。失敗は「無い・確かめられない」として扱う。
read_gcloud() {
  CLOUDSDK_CORE_DISABLE_PROMPTS=1 gcloud "$@" 2>/dev/null </dev/null
}
join_by_comma() {
  local IFS=,
  printf '%s' "$*"
}

# --- 定義ファイルを読む（形を確かめ、対象ごとのインラインのビルド設定を JSON で書き出す） ---
# 1 行に 1 対象（区切りは \x1f。空の欄があっても詰まらない）: name, repository, tag_pattern, dockerfile, image,
# image のリポジトリ, jobs（カンマ区切り）, runtime_sa, config_src, config_dest, バケット, object, end
targets_tsv="$tmp_dir/targets.tsv"
read_target() {  # 定義の 1 行を fd 3 から読む（ループの中の gcloud が標準入力を読んでも、定義の行を食わない）
  IFS=$'\x1f' read -r -u 3 name repository tag_pattern dockerfile image image_repo jobs runtime_sa config_src config_dest bucket obj _end
}
python3 - "$target_file" "$project" "$region" "$tmp_dir" >"$targets_tsv" <<'PY' || die "定義ファイルの形が正しくありません: $target_file（docs/deploy-approval.md の「定義ファイルの形」）"
import json, re, sys, tomllib
from pathlib import Path

path, project, region, out_dir = sys.argv[1:5]
errors = []
try:
    data = tomllib.loads(Path(path).read_text())
except (OSError, tomllib.TOMLDecodeError) as error:
    sys.exit(f"setup-deploy-approval-gcp: 定義ファイルを読めません: {error}")

if set(data) - {"target"}:
    errors.append(f"知らないキー: {sorted(set(data) - {'target'})}")
targets = data.get("target")
if not isinstance(targets, list) or not targets:
    errors.append("[[target]] が 1 つもない")
    targets = []

required = ["name", "repository", "tag_pattern", "dockerfile", "image", "jobs", "runtime_sa"]
optional = ["config_src", "config_dest"]
rel_path = re.compile(r"^(?!/)(?!.*(^|/)\.\.(/|$))[A-Za-z0-9._/-]+$")
names = set()
rows = []
for index, target in enumerate(targets):
    label = f"target[{index}]"
    if not isinstance(target, dict):
        errors.append(f"{label}: 表ではない")
        continue
    unknown = set(target) - set(required) - set(optional)
    if unknown:
        errors.append(f"{label}: 知らないキー: {sorted(unknown)}")
    missing = [key for key in required if key not in target]
    if missing:
        errors.append(f"{label}: 足りないキー: {missing}")
        continue
    name = target["name"]
    # SA の ID は 6〜30 字の [a-z][a-z0-9-]*[a-z0-9]。prod-deployer- は 14 字なので、対象名は 16 字まで。
    if not isinstance(name, str) or not re.fullmatch(r"[a-z]([a-z0-9-]{0,14}[a-z0-9])?", name):
        errors.append(f"{label}: name は英小文字・数字・- の 16 字まで（prod-deployer-<name> が SA の 30 字に収まる）: {name!r}")
        continue
    label = f"target {name}"
    if name in names:
        errors.append(f"{label}: name が重複している")
    names.add(name)
    for key in required + optional:
        if key in target and key != "jobs" and not isinstance(target[key], str):
            errors.append(f"{label}: {key} は文字列にする")
    if errors:
        continue
    repository = target["repository"]
    if not re.fullmatch(rf"projects/{re.escape(project)}/locations/{re.escape(region)}/connections/[A-Za-z0-9_-]+/repositories/[A-Za-z0-9._-]+", repository):
        errors.append(f"{label}: repository は projects/{project}/locations/{region}/connections/<接続>/repositories/<名前>: {repository}")
    tag_pattern = target["tag_pattern"]
    if not tag_pattern.startswith("^") or not tag_pattern.endswith("$") or "\n" in tag_pattern:
        errors.append(f"{label}: tag_pattern は ^ で始まり $ で終わる 1 行の正規表現にする: {tag_pattern!r}")
    if not rel_path.fullmatch(target["dockerfile"]):
        errors.append(f"{label}: dockerfile はリポジトリの中の相対 path にする: {target['dockerfile']}")
    image = target["image"]
    match = re.fullmatch(rf"{re.escape(region)}-docker\.pkg\.dev/{re.escape(project)}/([a-z0-9-]+)/([a-z0-9._/-]+)", image)
    if not match or image.endswith("/"):
        errors.append(f"{label}: image は {region}-docker.pkg.dev/{project}/<リポジトリ>/<名前>（tag・digest を付けない）: {image}")
        image_repo = ""
    else:
        image_repo = match.group(1)
    jobs = target["jobs"]
    if not isinstance(jobs, list) or not jobs or not all(isinstance(j, str) and re.fullmatch(r"[a-z]([a-z0-9-]*[a-z0-9])?", j) for j in jobs):
        errors.append(f"{label}: jobs は Cloud Run のジョブ名の、空でない配列にする: {jobs!r}")
    elif len(set(jobs)) != len(jobs):
        errors.append(f"{label}: jobs が重複している")
    runtime_sa = target["runtime_sa"]
    if not re.fullmatch(r"[a-z][a-z0-9-]{4,28}[a-z0-9]@[a-z0-9-]+\.iam\.gserviceaccount\.com|[0-9]+-compute@developer\.gserviceaccount\.com", runtime_sa):
        errors.append(f"{label}: runtime_sa は service account のメールアドレスにする: {runtime_sa}")
    config_src, config_dest = target.get("config_src"), target.get("config_dest")
    bucket = obj = ""
    if (config_src is None) != (config_dest is None):
        errors.append(f"{label}: config_src と config_dest は両方書くか、両方書かない")
    elif config_src is not None:
        if not rel_path.fullmatch(config_src):
            errors.append(f"{label}: config_src はリポジトリの中の相対 path にする: {config_src}")
        dest = re.fullmatch(r"gs://([a-z0-9][a-z0-9._-]{1,61}[a-z0-9])/([A-Za-z0-9._/-]+)", config_dest)
        if not dest or config_dest.endswith("/"):
            errors.append(f"{label}: config_dest は gs://<バケット>/<object>（object 1 つ。ワイルドカードなし）: {config_dest}")
        else:
            bucket, obj = dest.group(1), dest.group(2)
    if errors:
        continue

    # インラインのビルド設定。承認した commit がここを変えられないよう、手順はすべてこのスクリプトが書く。
    # docker build に --network を付けない（付けると Dockerfile の RUN に build の ADC が渡る。build-config-file-schema）。
    # gcloud run jobs update は --image だけを変える（args・env・SA・Secret・volume は変えない）。
    tagged = f"{image}:$COMMIT_SHA"
    steps = [
        {"id": "build", "name": "gcr.io/cloud-builders/docker",
         "args": ["build", "-f", target["dockerfile"], "-t", tagged, "."]},
        {"id": "push", "name": "gcr.io/cloud-builders/docker", "entrypoint": "bash",
         "args": ["-c", f"docker push {tagged} && docker inspect --format='{{{{index .RepoDigests 0}}}}' {tagged} > /workspace/image-digest"]},
    ]
    for job in jobs:
        steps.append({"id": f"update-{job}", "name": "gcr.io/google.com/cloudsdktool/cloud-sdk:slim", "entrypoint": "bash",
                      "args": ["-c", f'gcloud run jobs update {job} --region={region} --project={project} --image="$$(cat /workspace/image-digest)" --quiet']})
    if config_src is not None:
        steps.append({"id": "put-config", "name": "gcr.io/google.com/cloudsdktool/cloud-sdk:slim", "entrypoint": "gcloud",
                      "args": ["storage", "cp", config_src, config_dest]})
    build = {"steps": steps, "options": {"logging": "CLOUD_LOGGING_ONLY"}, "timeout": "1800s"}
    (Path(out_dir) / f"inline-{name}.json").write_text(json.dumps(build, indent=2, ensure_ascii=False) + "\n")
    rows.append([name, repository, tag_pattern, target["dockerfile"], image, image_repo, ",".join(jobs), runtime_sa,
                 config_src or "", config_dest or "", bucket, obj, "end"])

if errors:
    for error in errors:
        print(f"setup-deploy-approval-gcp: {error}", file=sys.stderr)
    sys.exit(1)
for row in rows:
    print("\x1f".join(row))
PY

mode_label="dry-run（何も変更しません。実行するには admin で --apply）"
((apply)) && mode_label="apply"
printf 'setup-deploy-approval-gcp: %s\n' "$mode_label"
printf '  project: %s、region: %s、定義ファイル: %s\n' "$project" "$region" "$target_file"
printf '  承認してよい主体（--approver）: user:%s\n' "$approver"

blocked=()  # --apply を止める理由（dry-run では表示だけ）
unverified=()  # 確かめられなかったこと（--apply では止める）

# --- 1. 既定のロールの中身を確かめる（ロールは Google が増やすことがあるので毎回見る） ---
section "既定のロールの中身（付けない権限が入っていないか）"
for role in "${predefined_roles[@]}"; do
  if ! perms="$(read_gcloud iam roles describe "$role" --flatten=includedPermissions --format='value(includedPermissions)')" || [[ -z "$perms" ]]; then
    info "${role}: 中身を読めなかった（確かめられない）"
    unverified+=("${role} の中身")
    continue
  fi
  bad=()
  while IFS= read -r perm; do
    [[ -n "$perm" ]] || continue
    forbidden_permission "$perm" && bad+=("$perm")
  done <<<"$perms"
  if ((${#bad[@]})); then
    info "${role}: 付けない権限が入っている: ${bad[*]}"
    die "${role} に付けない権限が入っています。一覧から外すか、カスタムロールに置き換えてください"
  fi
  info "${role}: $(wc -l <<<"$perms") 個の権限。付けない権限は入っていない"
done

# --- 2. 承認できる主体・承認を外せる主体 ---
# cloudbuild.builds.approve を含むロール（承認できる）と、トリガーの承認の要否を変えられるロール（承認を外せる）。
section "承認できる主体・承認を外せる主体（project ${project}）"
approver_roles=(roles/owner roles/editor roles/cloudbuild.builds.approver roles/cloudbuild.builds.editor)
if policy="$(read_gcloud projects get-iam-policy "$project" --flatten='bindings[].members' --format='value(bindings.role,bindings.members)')"; then
  others=()
  found_self=0
  declare -A custom_checked=()
  while IFS=$'\t' read -r role member; do
    [[ -n "$role" ]] || continue
    hit=0
    for wanted in "${approver_roles[@]}"; do [[ "$role" == "$wanted" ]] && hit=1; done
    # カスタムロールは中身を読み、承認・トリガーの変更の権限があれば同じに扱う
    if ((!hit)) && [[ "$role" == projects/*/roles/* ]]; then
      if [[ -z "${custom_checked[$role]:-}" ]]; then
        custom_checked[$role]=no
        if ! custom_perms="$(read_gcloud iam roles describe "${role##*/}" --project "$project" --flatten=includedPermissions --format='value(includedPermissions)')"; then
          custom_checked[$role]=unknown
        elif grep -qxE 'cloudbuild\.builds\.(approve|create|update)|cloudbuild\.buildtriggers\.(create|update|delete|run)' <<<"$custom_perms"; then
          custom_checked[$role]=yes
        fi
      fi
      [[ "${custom_checked[$role]}" == yes ]] && hit=1
      [[ "${custom_checked[$role]}" == unknown ]] && unverified+=("カスタムロール ${role} の中身")
    fi
    ((hit)) || continue
    if [[ "$member" == "user:${approver}" ]]; then
      found_self=1
      info "${member}: ${role}（--approver。承認してよい）"
    else
      others+=("${member}（${role}）")
      info "${member}: ${role}  <- --approver 以外"
    fi
  done < <(sort -u <<<"$policy")
  ((found_self)) || info "user:${approver} は承認できるロールを持っていない（Approve するには roles/cloudbuild.builds.approver か owner が要る）"
  if ((${#others[@]})); then
    blocked+=("--approver 以外に承認できる・承認を外せる主体がある: ${others[*]}")
    info "--approver 以外の主体がいるので、--apply は何も変えずに止まる。外し方は docs/deploy-approval.md の「承認できる主体を本人だけにする」"
  else
    info "--approver 以外はいない"
  fi
else
  info "project の IAM ポリシーを読めなかった（確かめられない。dev では cloudresourcemanager API が無効だと失敗する）"
  unverified+=("project の IAM ポリシー")
fi

# --- 3. 対象ごとの今の状態 ---
declare -A sa_exists=() trigger_exists=()
has_config=0
while read_target; do
  [[ -n "$bucket" ]] && has_config=1
  sa_email="prod-deployer-${name}@${project}.iam.gserviceaccount.com"
  section "対象 ${name}: 今の状態"
  if read_gcloud iam service-accounts describe "$sa_email" --project "$project" --format='value(email)' >/dev/null; then
    sa_exists[$name]=1; info "deploy SA ${sa_email}: 既にある"
  else
    sa_exists[$name]=0; info "deploy SA ${sa_email}: ない（作る）"
  fi
  IFS=, read -r -a job_list <<<"$jobs"
  for job in "${job_list[@]}"; do
    if job_sa="$(read_gcloud run jobs describe "$job" --region "$region" --project "$project" --format='value(spec.template.spec.template.spec.serviceAccountName)')" && [[ -n "$job_sa" ]]; then
      if [[ "$job_sa" == "$runtime_sa" ]]; then
        info "ジョブ ${job}: 実行 SA は runtime_sa と同じ（${job_sa}）"
      else
        info "ジョブ ${job}: 実行 SA が runtime_sa と違う（ジョブ ${job_sa}、定義 ${runtime_sa}）"
        die "対象 ${name} のジョブ ${job} の実行 SA が runtime_sa と違います。定義ファイルを直してください（actAs は runtime_sa にだけ付けます）"
      fi
    else
      info "ジョブ ${job}: 読めなかった（確かめられない）"
      unverified+=("ジョブ ${job} の実行 SA")
    fi
  done
  repo_connection="${repository#*/connections/}"; repo_connection="${repo_connection%%/*}"
  if read_gcloud builds repositories describe "${repository##*/}" --connection "$repo_connection" --region "$region" --project "$project" --format='value(name)' >/dev/null; then
    info "GitHub 接続の repository 資源: ある（${repository}）"
  else
    info "GitHub 接続の repository 資源: 読めなかった（ないか、確かめられない）: ${repository}"
    unverified+=("repository 資源 ${repository}")
  fi
  if [[ -n "$bucket" ]]; then
    if ubla="$(read_gcloud storage buckets describe "gs://${bucket}" --project "$project" --format='value(uniform_bucket_level_access)')" && [[ -n "$ubla" ]]; then
      if [[ "$ubla" == True ]]; then
        info "バケット ${bucket}: uniform bucket-level access（IAM 条件を使える）"
      else
        info "バケット ${bucket}: uniform bucket-level access ではない（${ubla}）"
        die "対象 ${name} のバケット ${bucket} が uniform bucket-level access ではないので、object 1 つに絞った付与ができません"
      fi
    else
      info "バケット ${bucket}: 設定を読めなかった（確かめられない。dev の SA は storage.buckets.get を持たない）"
      unverified+=("バケット ${bucket} の設定")
    fi
  fi
  # filter が部分一致でも取り違えないよう、返った名前を 1 行ずつ完全一致で比べる。
  existing_triggers="$(read_gcloud builds triggers list --region "$region" --project "$project" --filter="name=${name}" --format='value(name)' || true)"
  if grep -Fxq -- "$name" <<<"$existing_triggers"; then
    trigger_exists[$name]=1; info "トリガー ${name}: 既にある（定義にそろえる）"
  else
    trigger_exists[$name]=0; info "トリガー ${name}: ない（作る）"
  fi
done 3<"$targets_tsv"

# --- 4. --apply を止めるか決める（ここより前に変更系は呼ばない） ---
section "判定"
if ((${#blocked[@]})); then
  for reason in "${blocked[@]}"; do info "止める理由: $reason"; done
fi
if ((${#unverified[@]})); then
  for item in "${unverified[@]}"; do info "確かめられない: $item"; done
  info "--apply では、確かめられないものがあれば止まる（admin で確かめられる状態にしてから --apply）"
fi
if ((apply)); then
  ((${#blocked[@]})) && die "--approver 以外に承認できる主体があるので、何も変えずに止めます（無視して進める方法はありません）"
  ((${#unverified[@]})) && die "確かめられないものがあるので、何も変えずに止めます"
  info "止める理由はない。作る"
elif ((${#blocked[@]} == 0 && ${#unverified[@]} == 0)); then
  info "止める理由はない（--apply で下のとおり作る）"
fi

# --- 5. カスタムロール（project に 1 つずつ。対象で共有する） ---
ensure_custom_role() {  # ensure_custom_role <ID> <title> <description> <permissions...>
  local id="$1" title="$2" description="$3" list deleted
  shift 3
  list="$(join_by_comma "$@")"
  section "カスタムロール projects/${project}/roles/${id}（${title}）"
  for perm in "$@"; do info "$perm"; done
  if deleted="$(read_gcloud iam roles describe "$id" --project "$project" --format='value(deleted)')"; then
    [[ "$deleted" == True ]] && change iam roles undelete "$id" --project "$project"
    change iam roles update "$id" --project "$project" --title="$title" --description="$description" \
      --permissions="$list" --stage=GA --quiet
  else
    change iam roles create "$id" --project "$project" --title="$title" --description="$description" \
      --permissions="$list" --stage=GA
  fi
}
ensure_custom_role "$job_role" "deploy job image" "Update only the image of a Cloud Run job (dotfiles wsl/admin/setup-deploy-approval-gcp.sh)" \
  "${job_role_permissions[@]}"
ensure_custom_role "$image_role" "deploy image push" "Push images to an Artifact Registry repository; no delete (dotfiles wsl/admin/setup-deploy-approval-gcp.sh)" \
  "${image_role_permissions[@]}"
if ((has_config)); then
  ensure_custom_role "$config_role" "deploy config object" "Replace one config object; granted with an IAM condition on the object name (dotfiles wsl/admin/setup-deploy-approval-gcp.sh)" \
    "${config_role_permissions[@]}"
fi

# --- 6. 対象ごとの SA・付与・トリガー ---
while read_target; do
  sa_id="prod-deployer-${name}"
  sa_email="${sa_id}@${project}.iam.gserviceaccount.com"
  member="serviceAccount:${sa_email}"
  section "対象 ${name}: deploy SA ${sa_email}（鍵は作らない。トリガーの実行 SA として使うだけ）"
  if [[ "${sa_exists[$name]}" != 1 ]]; then
    change iam service-accounts create "$sa_id" --project "$project" \
      --display-name="prod deployer ${name}" \
      --description="Runs the approval-gated Cloud Build trigger ${name}; no keys (dotfiles wsl/admin/setup-deploy-approval-gcp.sh)"
  fi

  section "対象 ${name}: 付与（その対象の資源だけ）"
  IFS=, read -r -a job_list <<<"$jobs"
  for job in "${job_list[@]}"; do
    change_retry run jobs add-iam-policy-binding "$job" --region "$region" --project "$project" \
      --member="$member" --role="projects/${project}/roles/${job_role}" --format=none
  done
  change_retry iam service-accounts add-iam-policy-binding "$runtime_sa" --project "$project" \
    --member="$member" --role="$actas_role" --format=none
  # Artifact Registry の IAM 条件はパッケージ（イメージ）名で絞れない（一次情報に Artifact Registry の resource 属性がない）ので、
  # リポジトリ単位で付ける。同じリポジトリのほかのイメージにも push できる（ジョブの image は変えられない）。
  change_retry artifacts repositories add-iam-policy-binding "$image_repo" --location "$region" --project "$project" \
    --member="$member" --role="projects/${project}/roles/${image_role}" --format=none
  if [[ -n "$bucket" ]]; then
    change_retry storage buckets add-iam-policy-binding "gs://${bucket}" --project "$project" \
      --member="$member" --role="projects/${project}/roles/${config_role}" \
      --condition="expression=resource.name == \"projects/_/buckets/${bucket}/objects/${obj}\",title=deploy-config-${name}"
  fi
  change_retry projects add-iam-policy-binding "$project" --member="$member" --role="$log_role" \
    --condition=None --quiet --format=none

  inline="$tmp_dir/inline-${name}.json"
  section "対象 ${name}: トリガー ${name}（承認つき。tag ${tag_pattern} の push で起動）"
  info "インラインのビルド設定（${inline##*/}）:"
  while IFS= read -r line; do info "  $line"; done <"$inline"
  trigger_args=(--region="$region" --project="$project" --repository="$repository" --tag-pattern="$tag_pattern"
    --inline-config="$inline" --require-approval --service-account="projects/${project}/serviceAccounts/${sa_email}"
    --description="Approval-gated deploy of ${name} (dotfiles wsl/admin/setup-deploy-approval-gcp.sh)")
  if [[ "${trigger_exists[$name]}" == 1 ]]; then
    change builds triggers update github "$name" "${trigger_args[@]}"
  else
    change builds triggers create github --name="$name" "${trigger_args[@]}"
  fi
done 3<"$targets_tsv"

section "このあと"
if ((apply)); then
  info "試しの tag を push し、ビルドが PENDING で止まることを確かめる: docs/deploy-approval.md の「ユーザーが 1 回だけ行う作業」"
  info "admin の作業が終わったら PowerShell で wsl --terminate Ubuntu-24.04"
else
  info "内容を確かめたら admin で同じ引数に --apply を足して実行する。手順と止め方は docs/deploy-approval.md"
fi
