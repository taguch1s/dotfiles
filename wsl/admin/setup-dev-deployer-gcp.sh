#!/usr/bin/env bash
# dev ディストリから本番へ deploy する service account（dev-deployer）を admin で用意する。
# 既定は dry-run（作る SA・付けるロール・外す付与・鍵の場所を表示し、GCP は読み取りしかしない）。
# --apply のときだけ、service account・カスタムロール・IAM の付与・鍵を作る。何度実行しても同じ状態になる。
# 決まりと手順は docs/deploy.md（「dev-deployer の権限」「最初の 1 回」）と docs/infra-credentials.md。
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: setup-dev-deployer-gcp.sh [--apply] [--project ID] [--key-dir DIR]

--apply    実際に作る（既定は dry-run で、変更系の gcloud を呼ばない）。dev では拒否する
--project  GCP の project（既定 first-impression-490413）
--key-dir  鍵を置くディレクトリ（既定 ~/.config/dev-deployer）。鍵は <dir>/gcp-deployer-key.json（0600）
EOF
}

die() {
  printf 'setup-dev-deployer-gcp: %s\n' "$*" >&2
  exit 1
}

project="first-impression-490413"
key_dir="${HOME}/.config/dev-deployer"
apply=0
while (($#)); do
  case "$1" in
    --apply) apply=1; shift ;;
    --project|--key-dir)
      (($# >= 2)) || die "$1 に値を指定してください"
      case "$1" in
        --project) project="$2" ;;
        --key-dir) key_dir="$2" ;;
      esac
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "不明な引数: $1" ;;
  esac
done

# dev では dry-run（読み取り）だけを動かす。変更（--apply）はユーザー本人の資格情報がある admin でだけ行う。
role_file="${DOTFILES_ROLE_FILE:-/etc/dotfiles-role}"
if ((apply)) && [[ "$(cat "$role_file" 2>/dev/null)" == dev ]]; then
  die "dev ディストリでは --apply しません。dry-run の表示を確かめたら、admin（Ubuntu-24.04）で --apply してください"
fi
command -v gcloud >/dev/null || die "gcloud が見つかりません"

# --- 作るものの定義（dry-run の表示と --apply の実行で同じ値を使う。ここが唯一の一覧） ---
sa_id="dev-deployer"
sa_email="${sa_id}@${project}.iam.gserviceaccount.com"
member="serviceAccount:${sa_email}"
key_file="${key_dir}/gcp-deployer-key.json"

# project に付ける既定のロール。mlbot-dev の deploy/*/cloudrun.sh の image・schedule・deploy・init・run・pause・
# resume・measure-resume に要る分（理由は docs/deploy.md の「dev-deployer の権限」）。
project_roles=(
  roles/run.developer
  roles/cloudscheduler.admin
  roles/cloudbuild.builds.editor
  roles/logging.viewer
  roles/serviceusage.serviceUsageConsumer
  "projects/${project}/roles/devDeployer"
)
# project のカスタムロール。gcloud builds submit が source のバケットの持ち主を確かめるのに buckets.list を呼ぶ。
project_custom_role="devDeployer"
project_custom_permissions=(storage.buckets.list)

# actAs（roles/iam.serviceAccountUser）を付ける SA。ジョブ・Scheduler の実行 SA とビルド用 SA だけ。
act_as_ids=(mlbot-bot mlbot-fetch mlbot-builder)
act_as_role="roles/iam.serviceAccountUser"

# gcloud builds submit が source を上げるバケット（バケット単位の付与）。
source_bucket="${project}_cloudbuild"
source_custom_role="devDeployerSource"
source_custom_permissions=(storage.buckets.get storage.objects.create storage.objects.get storage.objects.list)

# 置き直す設定ファイル（object ごとに IAM 条件で絞る。上書きには delete が要る）。
config_bucket="mlbot-data-${project}"
config_objects=(nursery/live/nursery.toml)
config_custom_role="devDeployerConfigObject"
config_custom_permissions=(storage.objects.create storage.objects.delete)

# ジョブの image を置く Artifact Registry のリポジトリ（リポジトリ単位の付与。project には付けない）。
# gcloud run jobs deploy で image を更新すると、Cloud Run は呼び出し元に image の読み取りを求める（実機で確認、2026-11-30）。
ar_repository="mlbot"
ar_location="asia-northeast1"
ar_role="roles/artifactregistry.reader"

build_sa_email="mlbot-builder@${project}.iam.gserviceaccount.com"

# 付けないロール（docs/deploy.md の「dev-deployer に持たせないもの」）。
forbidden_roles=(roles/owner roles/editor roles/viewer roles/run.admin roles/storage.admin roles/storage.objectAdmin
  roles/iam.serviceAccountAdmin roles/iam.serviceAccountKeyAdmin roles/iam.serviceAccountTokenCreator roles/iam.roleAdmin
  roles/iam.securityAdmin roles/resourcemanager.projectIamAdmin roles/secretmanager.admin roles/secretmanager.secretAccessor
  roles/serviceusage.serviceUsageAdmin)

# forbidden_permission <permission> [actas]: 付けない権限なら 0。2 つ目に actas を渡すと actAs だけを許す（SA 単位の付与）。
# IAM の変更・SA の鍵とトークン・ロールの変更・Secret の値・API の有効化・課金を持たせない。
forbidden_permission() {
  local perm="$1" allow_actas="${2:-}"
  [[ "$perm" == *.setIamPolicy ]] && return 0
  case "$perm" in
    iam.serviceAccounts.get|iam.serviceAccounts.list|iam.roles.get|iam.roles.list) return 1 ;;
    iam.serviceAccounts.actAs) [[ "$allow_actas" == actas ]] && return 1; return 0 ;;
    iam.*|secretmanager.versions.access|serviceusage.services.enable|serviceusage.services.disable|billing.*|orgpolicy.*) return 0 ;;
    resourcemanager.*.get|resourcemanager.*.list|resourcemanager.*.getIamPolicy) return 1 ;;
    resourcemanager.*) return 0 ;;
    storage.buckets.create|storage.buckets.delete|storage.buckets.update|storage.hmacKeys.*) return 0 ;;
  esac
  return 1
}

# 定義そのものを先に確かめる（一覧に付けない権限・ロールが入っていたら、何もせずに止める）。
self_check() {
  local role f perm bad=0
  for role in "${project_roles[@]}" "$act_as_role" "$ar_role"; do
    if [[ "$role" != roles/* && "$role" != "projects/${project}/roles/${project_custom_role}" ]]; then
      printf 'setup-dev-deployer-gcp: 既定のロールでも devDeployer でもないロールが一覧にある: %s\n' "$role" >&2
      bad=1
    fi
    for f in "${forbidden_roles[@]}"; do
      if [[ "$role" == "$f" ]]; then
        printf 'setup-dev-deployer-gcp: 付けないロールが一覧にある: %s\n' "$role" >&2
        bad=1
      fi
    done
  done
  for perm in "${project_custom_permissions[@]}" "${source_custom_permissions[@]}" "${config_custom_permissions[@]}"; do
    if forbidden_permission "$perm"; then
      printf 'setup-dev-deployer-gcp: 付けない権限がカスタムロールにある: %s\n' "$perm" >&2
      bad=1
    fi
  done
  return "$bad"
}
self_check || die "ロール・権限の一覧に付けない権限があります。一覧を直してください"

join_by_comma() {
  local IFS=,
  printf '%s' "$*"
}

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
    printf '      失敗したので %s 秒後にやり直す（%s/5）\n' "${DEV_INFRA_SETUP_RETRY_SLEEP:-5}" "$attempt" >&2
    sleep "${DEV_INFRA_SETUP_RETRY_SLEEP:-5}"
  done
  return 1
}
# 読み取り専用の gcloud。dry-run でも今の状態を表示するために呼ぶ。失敗は「無い・確かめられない」として扱う。
read_gcloud() {
  CLOUDSDK_CORE_DISABLE_PROMPTS=1 gcloud "$@" 2>/dev/null </dev/null
}

mode_label="dry-run（何も変更しません。実行するには admin で --apply）"
((apply)) && mode_label="apply"
printf 'setup-dev-deployer-gcp: %s\n' "$mode_label"
printf '  project: %s\n' "$project"

# --- 1. 既定のロールの中身を確かめる（ロールは Google が増やすことがあるので毎回見る） ---
section "既定のロールの中身（付けない権限が入っていないか）"
roles_checked=1
for role in "${project_roles[@]}" "$act_as_role" "$ar_role"; do
  [[ "$role" == roles/* ]] || continue
  allow=""
  [[ "$role" == "$act_as_role" ]] && allow=actas
  if ! perms="$(read_gcloud iam roles describe "$role" --flatten=includedPermissions --format='value(includedPermissions)')" || [[ -z "$perms" ]]; then
    info "${role}: 中身を読めなかった（確かめられない）"
    roles_checked=0
    continue
  fi
  bad=()
  while IFS= read -r perm; do
    [[ -n "$perm" ]] || continue
    forbidden_permission "$perm" "$allow" && bad+=("$perm")
  done <<<"$perms"
  if ((${#bad[@]})); then
    info "${role}: 付けない権限が入っている: ${bad[*]}"
    die "${role} に付けない権限が入っています。一覧から外すか、カスタムロールに置き換えてください"
  fi
  info "${role}: $(wc -l <<<"$perms") 個の権限。付けない権限は入っていない"
done
if ((!roles_checked)); then
  ((apply)) && die "既定のロールの中身を確かめられないので、付与せずに止めます（gcloud の認証を確かめてください）"
  info "確かめられないロールがある。--apply では確かめられるまで止まる"
fi

# 設定ファイルの付与は IAM 条件を使うので、均一なバケットレベルのアクセス制御のバケットでだけ付けられる。
# 違えば何も変えずに止める（バケット全体の付与に切り替えない）。
section "設定ファイルのバケット gs://${config_bucket}（均一なバケットレベルのアクセス制御か）"
if ubla="$(read_gcloud storage buckets describe "gs://${config_bucket}" --format='value(uniform_bucket_level_access)')" && [[ -n "$ubla" ]]; then
  if [[ "${ubla,,}" != true ]]; then
    die "gs://${config_bucket} は均一なバケットレベルのアクセス制御ではないので、object ごとの IAM 条件を付けられません（バケット全体には付けません）"
  fi
  info "有効"
else
  ((apply)) && die "gs://${config_bucket} の設定を読めないので、何も変えずに止めます"
  info "読めなかった（確かめられない。dev-infra-viewer はバケットの設定を読めない）。--apply では読めるまで止まる"
fi

# --- 2. service account ---
section "service account: $sa_email"
if read_gcloud iam service-accounts describe "$sa_email" --project "$project" --format='value(email)' >/dev/null; then
  info "既にある"
else
  change iam service-accounts create "$sa_id" --project "$project" \
    --display-name="dev deployer" \
    --description="dev distro: deploy and operate mlbot Cloud Run jobs and Scheduler; no IAM, keys or secret values (dotfiles wsl/admin/setup-dev-deployer-gcp.sh)"
fi

# --- 3. カスタムロール ---
# ensure_custom_role <id> <title> <description> <permission...>: 無ければ作り、あれば権限を定義にそろえる。
ensure_custom_role() {
  local id="$1" title="$2" description="$3" list deleted
  shift 3
  list="$(join_by_comma "$@")"
  section "カスタムロール projects/${project}/roles/${id}（${title}）"
  info "$list"
  if deleted="$(read_gcloud iam roles describe "$id" --project "$project" --format='value(deleted)')"; then
    if [[ "$deleted" == True ]]; then
      change iam roles undelete "$id" --project "$project"
    fi
    change iam roles update "$id" --project "$project" --title="$title" --description="$description" \
      --permissions="$list" --stage=GA --quiet
  else
    change iam roles create "$id" --project "$project" --title="$title" --description="$description" \
      --permissions="$list" --stage=GA
  fi
}
ensure_custom_role "$project_custom_role" "dev deployer" \
  "List bucket names for gcloud builds submit (dotfiles wsl/admin/setup-dev-deployer-gcp.sh)" "${project_custom_permissions[@]}"
ensure_custom_role "$source_custom_role" "dev deployer source upload" \
  "Upload build sources to the Cloud Build source bucket (dotfiles wsl/admin/setup-dev-deployer-gcp.sh)" "${source_custom_permissions[@]}"
ensure_custom_role "$config_custom_role" "dev deployer config object" \
  "Replace config objects; granted with an IAM condition on each object name (dotfiles wsl/admin/setup-dev-deployer-gcp.sh)" \
  "${config_custom_permissions[@]}"

# --- 4. project の IAM の付与（条件なし） ---
section "project の IAM の付与（project ${project}、member ${member}）"
for role in "${project_roles[@]}"; do
  info "$role"
done
for role in "${project_roles[@]}"; do
  change_retry projects add-iam-policy-binding "$project" --member="$member" --role="$role" --condition=None --quiet --format=none
done
# 一覧にない project の付与（一覧から消したロール・手で足したロール）は外す。
section "一覧にない project の付与（外す）"
# filter の「:」は部分一致で deleted:serviceAccount:… などにも当たるので、member が完全に同じ行だけを使う。
if bound="$(read_gcloud projects get-iam-policy "$project" --flatten='bindings[].members' \
  --filter="bindings.members:${member}" --format='value(bindings.role,bindings.members)')"; then
  stale=0
  while IFS=$'\t' read -r role bound_member; do
    [[ -n "$role" && "$bound_member" == "$member" ]] || continue
    keep=0
    for wanted in "${project_roles[@]}"; do [[ "$role" == "$wanted" ]] && keep=1; done
    ((keep)) && continue
    stale=1
    change projects remove-iam-policy-binding "$project" --member="$member" --role="$role" --all --quiet --format=none
  done < <(sort -u <<<"$bound")
  ((stale)) || info "ない"
else
  # 付与は冪等なので、読めるようにしてやり直せば続きから同じ状態になる。
  ((apply)) && die "今の付与を読めないので、一覧にない付与を外せません。ここで止めます（読めるようにして --apply をやり直してください）"
  info "今の付与を読めなかった（確かめられない）。--apply では読めるまで止まる"
fi

# --- 5. 実行 SA・ビルド用 SA への actAs（SA 単位） ---
section "actAs（${act_as_role}）を付ける SA"
missing_sa=0
for id in "${act_as_ids[@]}"; do
  target="${id}@${project}.iam.gserviceaccount.com"
  if ! read_gcloud iam service-accounts describe "$target" --project "$project" --format='value(email)' >/dev/null; then
    info "${target}: 無い（または読めない）。admin の cloudrun.sh setup が作る。作った後にもう一度 --apply する"
    missing_sa=1
    ((apply)) && continue
  fi
  change_retry iam service-accounts add-iam-policy-binding "$target" --project "$project" \
    --member="$member" --role="$act_as_role" --condition=None --quiet --format=none
done

# --- 6. バケット単位の付与 ---
section "source のバケット gs://${source_bucket}（gcloud builds submit の source の置き場）"
change_retry storage buckets add-iam-policy-binding "gs://${source_bucket}" --project "$project" \
  --member="$member" --role="projects/${project}/roles/${source_custom_role}" --format=none
section "設定ファイル（gs://${config_bucket} の object ごとに IAM 条件で絞る）"
for obj in "${config_objects[@]}"; do
  change_retry storage buckets add-iam-policy-binding "gs://${config_bucket}" --project "$project" \
    --member="$member" --role="projects/${project}/roles/${config_custom_role}" \
    --condition="expression=resource.name == \"projects/_/buckets/${config_bucket}/objects/${obj}\",title=dev-deployer-config" \
    --format=none
done

# --- 7. Artifact Registry のリポジトリ単位の付与（ジョブの image の更新で Cloud Run が image の読み取りを求める） ---
section "Artifact Registry のリポジトリ ${ar_repository}（${ar_location}、${ar_role}）"
change_retry artifacts repositories add-iam-policy-binding "$ar_repository" --location "$ar_location" --project "$project" \
  --member="$member" --role="$ar_role" --format=none

# --- 8. 既定のビルド SA（--service-account なしの gcloud builds submit が使う SA。表示だけ） ---
section "既定のビルド SA（--service-account を付けないビルドが使う SA）"
if default_build_sa="$(read_gcloud builds get-default-service-account --project "$project" --format='value(serviceAccountEmail)')" \
  && [[ -n "$default_build_sa" ]]; then
  default_build_sa="${default_build_sa##*/}"
  info "$default_build_sa"
  build_roles=""
  if policy="$(read_gcloud projects get-iam-policy "$project" --flatten='bindings[].members' \
    --filter="bindings.members:${default_build_sa}" --format='value(bindings.role,bindings.members)')"; then
    while IFS=$'\t' read -r role bound_member; do
      [[ -n "$role" && "$bound_member" == "serviceAccount:${default_build_sa}" ]] && build_roles+="${build_roles:+ }${role}"
    done <<<"$policy"
    info "project のロール: ${build_roles:-なし}"
  else
    info "project のロールを読めなかった（確かめられない）"
  fi
  if [[ "$default_build_sa" != "$build_sa_email" ]] || [[ " $build_roles " == *" roles/editor "* || " $build_roles " == *" roles/owner "* ]]; then
    # gcloud には既定のビルド SA を変える命令が無い（gcloud 565.0.0 の builds・beta builds・alpha builds の --help で確認）。
    info "WARN 既定のビルド SA が mlbot-builder でないか、editor 以上を持つ。dev-deployer は --service-account なしのビルドでこの SA の権限を使える"
    info "admin（ユーザー）で Cloud Console の Cloud Build の「設定」→ サービス アカウントで既定を ${build_sa_email} にする（docs/deploy.md の「上限」）"
  fi
else
  info "読めなかった（確かめられない）。admin で gcloud builds get-default-service-account --project ${project}"
fi

# --- 9. 鍵 ---
section "service account の鍵: ${key_file}（0600、ディレクトリは 0700）"
if [[ -s "$key_file" ]]; then
  info "既にある（作り直すときは docs/infra-credentials.md の「鍵の作り直し」と同じ形）"
elif ! keys="$(read_gcloud iam service-accounts keys list --iam-account="$sa_email" --project "$project" --managed-by=user \
  --format='value(name.basename(),disabled)')" && ((apply)); then
  die "鍵の一覧を読めない。余分な鍵を作らないように止める（SA を作った直後なら、少し待って実行し直す）"
elif grep -qv -e 'True$' -e '^$' <<<"$keys"; then
  info "有効な鍵が GCP にあるので作らない（鍵は dev の root が持つ。作り直すときは wsl/admin/rotate-dev-keys.sh。docs/gcp-sa-token.md）"
elif ((apply)); then
  (umask 077 && mkdir -p "$key_dir")
  chmod 700 "$key_dir"
  partial="${key_file}.partial"
  rm -f "$partial"
  printf '  +   %s\n' "$(quote_command gcloud iam service-accounts keys create "$partial" --iam-account="$sa_email" --project "$project")"
  if ! (umask 077 && gcloud iam service-accounts keys create "$partial" --iam-account="$sa_email" --project "$project") 2>"$tmp_dir/key.err"; then
    rm -f "$partial"
    cat "$tmp_dir/key.err" >&2
    die "鍵を作れませんでした（上の gcloud のエラーを確かめてください）"
  fi
  chmod 600 "$partial"
  mv "$partial" "$key_file"
  info "作った: $key_file"
else
  printf '  (dry-run) %s\n' "$(quote_command gcloud iam service-accounts keys create "$key_file" --iam-account="$sa_email" --project "$project")"
fi

section "このあと"
if ((apply)); then
  ((missing_sa)) && info "無い SA への actAs は付けていない。admin で cloudrun.sh setup の後、もう一度 --apply する"
  info "鍵を dev に渡し、dev の専用の gcloud の設定に登録する: docs/deploy.md の「最初の 1 回」"
  info "admin の作業が終わったら PowerShell で wsl --terminate Ubuntu-24.04"
else
  info "内容を確かめたら admin で --apply する。手順は docs/deploy.md の「最初の 1 回」"
fi
