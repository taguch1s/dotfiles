#!/usr/bin/env bash
# 承認つきの infra の変更（docs/infra-approval.md）の最初の 1 回（bootstrap）を admin で行う。
# 作るもの: API の有効化（cloudbuild・cloudresourcemanager・iam）、prod-infra SA（roles/owner）、
# infra-planner SA（dev-infra-viewer と同じロール + roles/logging.logWriter）、Compute Engine の既定の SA の roles/editor を外すこと、
# トリガー infra-plan（承認なし、infra-planner）と infra-apply（承認つき、prod-infra）。どちらも tag ^infra-[0-9]{8}-[0-9]{4}$ で起動し、
# 手順はトリガーのインライン設定（dotfiles を固定の SHA で取り、対象リポジトリの infra スクリプトと不変条件の検査を実行する）。
# 既定は dry-run（作るものを表示し、GCP は読み取りしかしない）。--apply のときだけ同じ引数で作る。
# --apply は、事前の不変条件の検査（check-infra-invariants-gcp.sh --before-bootstrap）が 0 でなければ何も変えずに止まり、
# 最後にもう一度検査して 0 でなければ失敗する。何度実行しても同じ状態になる。鍵は作らない。
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: bootstrap-infra-approval-gcp.sh [--approver ACCOUNT] [--repository RESOURCE] [--apply]
                                       [--project ID] [--region REGION] [--dotfiles-sha SHA] [--infra-script PATH]

--approver      承認してよいユーザー本人の account（既定は gcloud config の account。service account は不可）
--repository    つないだ対象リポジトリの repository 資源
                projects/<project>/locations/<region>/connections/<接続>/repositories/<名前>
                （既定は region の接続にある repository 資源がちょうど 1 つならそれ）
--apply         実際に作る（既定は dry-run で、変更系の gcloud を呼ばない）。dev では拒否する
--project       GCP の project（既定 first-impression-490413）
--region        Cloud Build の region（既定 asia-northeast1）
--dotfiles-sha  ビルドが取る dotfiles の commit（40 桁。既定はこのスクリプトのある checkout の HEAD）。
                --apply では origin/main に含まれる commit に限る
--infra-script  対象リポジトリの infra スクリプトの path（リポジトリの root から。既定 deploy/infra/apply.sh）
EOF
}

die() {
  printf 'bootstrap-infra-approval-gcp: %s\n' "$*" >&2
  exit 1
}

project="first-impression-490413"
region="asia-northeast1"
approver=""
repository=""
dotfiles_sha=""
infra_script="deploy/infra/apply.sh"
apply=0
while (($#)); do
  case "$1" in
    --apply) apply=1; shift ;;
    --project|--region|--approver|--repository|--dotfiles-sha|--infra-script)
      (($# >= 2)) || die "$1 に値を指定してください"
      case "$1" in
        --project) project="$2" ;;
        --region) region="$2" ;;
        --approver) approver="$2" ;;
        --repository) repository="$2" ;;
        --dotfiles-sha) dotfiles_sha="$2" ;;
        --infra-script) infra_script="$2" ;;
      esac
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "不明な引数: $1" ;;
  esac
done

# dev では dry-run（読み取り）だけを動かす。変更（--apply）はユーザー本人の資格情報がある admin でだけ行う
# （docs/infra-credentials.md の「実装の流れ」）。gcloud を呼ぶ前に止める。
role_file="${DOTFILES_ROLE_FILE:-/etc/dotfiles-role}"
if ((apply)) && [[ "$(cat "$role_file" 2>/dev/null)" == dev ]]; then
  die "dev ディストリでは --apply しません。dry-run の表示を確かめたら、admin（Ubuntu-24.04）で --apply してください"
fi
command -v gcloud >/dev/null || die "gcloud が見つかりません"
command -v python3 >/dev/null || die "python3 が見つかりません"
command -v git >/dev/null || die "git が見つかりません"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
check_script="$script_dir/check-infra-invariants-gcp.sh"
viewer_script="$script_dir/setup-dev-infra-viewer-gcp.sh"
[[ -f "$check_script" && -f "$viewer_script" ]] || die "同じディレクトリに check-infra-invariants-gcp.sh と setup-dev-infra-viewer-gcp.sh がありません"

# --- 作るものの定義（dry-run の表示と --apply の実行で同じ値を使う） ---
dotfiles_url="https://github.com/taguch1s/dotfiles.git"
tag_pattern='^infra-[0-9]{8}-[0-9]{4}$'
infra_sa_id="prod-infra"
planner_sa_id="infra-planner"
infra_sa="${infra_sa_id}@${project}.iam.gserviceaccount.com"
planner_sa="${planner_sa_id}@${project}.iam.gserviceaccount.com"
infra_role="roles/owner"  # project の全権（D-20261129-2345）。承認されたビルドの中でしか動かない
apis=(cloudbuild.googleapis.com cloudresourcemanager.googleapis.com iam.googleapis.com)
build_image="gcr.io/google.com/cloudsdktool/cloud-sdk:slim"
git_image="gcr.io/cloud-builders/git"
# cloud-sdk のイメージには system の python3 が無い（592.0.0 で削除）ので、同梱の Python（3.14）を PATH に入れる。
bundled_python_dir="/usr/lib/google-cloud-sdk/platform/bundledpythonunix/bin"

# infra-planner には dev-infra-viewer と同じロール（一覧は setup-dev-infra-viewer-gcp.sh だけに置く）と、ログの書き込みを付ける。
planner_roles=()
viewer_roles_out="$(bash "$viewer_script" --project "$project" --print-roles)" || die "setup-dev-infra-viewer-gcp.sh --print-roles が失敗しました"
while IFS= read -r role; do
  [[ -n "$role" ]] && planner_roles+=("$role")
done <<<"$viewer_roles_out"
((${#planner_roles[@]})) || die "dev-infra-viewer のロールの一覧が空です"
planner_roles+=(roles/logging.logWriter)

# --- 実行の道具（setup-deploy-gcp.sh と同じ形） ---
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
change() {
  if ((apply)); then
    printf '  +   %s\n' "$(quote_command gcloud "$@")"
    gcloud "$@"
  else
    printf '  (dry-run) %s\n' "$(quote_command gcloud "$@")"
  fi
}
change_retry() {
  local attempt
  for attempt in 1 2 3 4 5; do
    change "$@" && return 0
    ((apply)) || return 0
    ((attempt < 5)) || break
    printf '      失敗したので %s 秒後にやり直す（%s/5）\n' "${BOOTSTRAP_RETRY_SLEEP:-5}" "$attempt" >&2
    sleep "${BOOTSTRAP_RETRY_SLEEP:-5}"
  done
  return 1
}
read_gcloud() {
  CLOUDSDK_CORE_DISABLE_PROMPTS=1 gcloud "$@" 2>/dev/null </dev/null
}

unverified=()  # 確かめられなかったこと（--apply では止める）
cannot() { unverified+=("$1"); info "確かめられない: $1"; }

# --- 引数を確かめる（変更の前） ---
[[ "$infra_script" =~ ^[A-Za-z0-9._/-]+$ && "$infra_script" != /* && ! "$infra_script" =~ (^|/)\.\.(/|$) ]] \
  || die "--infra-script はリポジトリの中の相対 path にしてください: $infra_script"

dotfiles_root="$(git -C "$script_dir" rev-parse --show-toplevel 2>/dev/null)" || die "このスクリプトが dotfiles の git の checkout の中にありません"
if [[ -z "$dotfiles_sha" ]]; then
  dotfiles_sha="$(git -C "$dotfiles_root" rev-parse HEAD)"
fi
[[ "$dotfiles_sha" =~ ^[0-9a-f]{40}$ ]] || die "--dotfiles-sha は 40 桁の commit SHA にしてください: $dotfiles_sha"
git -C "$dotfiles_root" cat-file -e "${dotfiles_sha}^{commit}" 2>/dev/null || die "dotfiles の checkout に commit ${dotfiles_sha} がありません"
sha_on_main=0
git -C "$dotfiles_root" merge-base --is-ancestor "$dotfiles_sha" refs/remotes/origin/main 2>/dev/null && sha_on_main=1
if ((apply && !sha_on_main)); then
  die "dotfiles の commit ${dotfiles_sha} が origin/main に含まれません（公開リポジトリから取れる main の commit にしてください。git -C ${dotfiles_root} fetch origin の後に実行）"
fi

if [[ -z "$approver" ]]; then
  approver="$(read_gcloud config get-value account || true)"
  [[ -n "$approver" ]] || die "--approver を指定してください（gcloud config の account が空です）"
fi
[[ "$approver" == *@* && "$approver" != *.gserviceaccount.com ]] \
  || die "--approver はユーザー本人の account にしてください（service account は不可）: $approver"

repo_re="^projects/${project}/locations/${region}/connections/[A-Za-z0-9_-]+/repositories/[A-Za-z0-9._-]+$"
if [[ -z "$repository" ]]; then
  found=()
  if connections="$(read_gcloud builds connections list --region "$region" --project "$project" --format='value(name)')"; then
    while IFS= read -r connection; do
      [[ -n "$connection" ]] || continue
      connection="${connection##*/}"
      while IFS= read -r repo; do
        [[ -n "$repo" ]] || continue
        found+=("projects/${project}/locations/${region}/connections/${connection}/repositories/${repo##*/}")
      done < <(read_gcloud builds repositories list --connection "$connection" --region "$region" --project "$project" --format='value(name)' || true)
    done <<<"$connections"
  fi
  if ((${#found[@]} == 1)); then
    repository="${found[0]}"
  else
    ((${#found[@]})) && printf '  %s\n' "${found[@]}" >&2
    die "--repository を指定してください（region ${region} の接続の repository 資源が ${#found[@]} 個。docs/infra-approval.md の「最初の 1 回」）"
  fi
fi
[[ "$repository" =~ $repo_re ]] || die "--repository は projects/${project}/locations/${region}/connections/<接続>/repositories/<名前> にしてください: $repository"

mode_label="dry-run（何も変更しません。実行するには admin で同じ引数に --apply）"
((apply)) && mode_label="apply"
printf 'bootstrap-infra-approval-gcp: %s\n' "$mode_label"
printf '  project: %s、region: %s\n' "$project" "$region"
printf '  承認してよい主体（--approver）: user:%s\n' "$approver"
printf '  対象リポジトリ（--repository）: %s、infra スクリプト: %s\n' "$repository" "$infra_script"
printf '  dotfiles: %s @ %s%s\n' "$dotfiles_url" "$dotfiles_sha" "$( ((sha_on_main)) || printf '（origin/main に含まれない。--apply では止まる）')"

# --- 1. 今の状態 ---
section "今の状態"
project_number=""
if project_number="$(read_gcloud projects describe "$project" --format='value(projectNumber)')" && [[ "$project_number" =~ ^[0-9]+$ ]]; then
  info "project の番号: ${project_number}"
else
  project_number=""
  cannot "project の番号（gcloud projects describe）"
fi
declare -A sa_exists=() trigger_exists=()
for sa_id in "$infra_sa_id" "$planner_sa_id"; do
  if read_gcloud iam service-accounts describe "${sa_id}@${project}.iam.gserviceaccount.com" --project "$project" --format='value(email)' >/dev/null; then
    sa_exists[$sa_id]=1; info "SA ${sa_id}: 既にある"
  else
    sa_exists[$sa_id]=0; info "SA ${sa_id}: ない（作る）"
  fi
done
repo_connection="${repository#*/connections/}"; repo_connection="${repo_connection%%/*}"
if read_gcloud builds repositories describe "${repository##*/}" --connection "$repo_connection" --region "$region" --project "$project" --format='value(name)' >/dev/null; then
  info "GitHub 接続の repository 資源: ある（${repository}）"
else
  cannot "repository 資源 ${repository}（GitHub の接続を作ったか。docs/infra-approval.md の「最初の 1 回」）"
fi
if read_gcloud iam roles describe devInfraViewer --project "$project" --format='value(name)' >/dev/null; then
  info "カスタムロール devInfraViewer: ある（infra-planner に付ける）"
else
  cannot "カスタムロール devInfraViewer（setup-dev-infra-viewer-gcp.sh --apply を先に実行したか）"
fi
compute_member=""
compute_editor=0
if [[ -n "$project_number" ]]; then
  compute_member="serviceAccount:${project_number}-compute@developer.gserviceaccount.com"
  if policy="$(read_gcloud projects get-iam-policy "$project" --flatten='bindings[].members' --format='value(bindings.role,bindings.members)')"; then
    if grep -qxF -- "roles/editor	${compute_member}" <<<"$policy"; then
      compute_editor=1; info "Compute Engine の既定の SA: roles/editor を持つ（外す）"
    else
      info "Compute Engine の既定の SA: roles/editor を持たない"
    fi
  else
    cannot "project の IAM ポリシー（Compute Engine の既定の SA の roles/editor）"
  fi
fi
for trigger in infra-plan infra-apply; do
  existing="$(read_gcloud builds triggers list --region "$region" --project "$project" --filter="name=${trigger}" --format='value(name)' || true)"
  if grep -Fxq -- "$trigger" <<<"$existing"; then
    trigger_exists[$trigger]=1; info "トリガー ${trigger}: 既にある（定義にそろえる）"
  else
    trigger_exists[$trigger]=0; info "トリガー ${trigger}: ない（作る）"
  fi
done

# --- 2. 事前の不変条件の検査（承認できる主体が --approver・prod-infra・service agent だけか） ---
section "事前の不変条件の検査（check-infra-invariants-gcp.sh --before-bootstrap）"
precheck=0
bash "$check_script" --approver "$approver" --project "$project" --region "$region" --before-bootstrap \
  >"$tmp_dir/precheck.txt" 2>&1 || precheck=$?
while IFS= read -r line; do info "  $line"; done <"$tmp_dir/precheck.txt"

# --- 3. --apply を止めるか決める（ここより前に変更系は呼ばない） ---
section "判定"
case "$precheck" in
  0) info "事前の検査: 違反なし" ;;
  1) info "事前の検査: 違反あり（--approver・prod-infra・Compute Engine の既定の SA の roles/editor 以外に承認できる主体などがいる）。--apply は何も変えずに止まる。直し方は docs/infra-approval.md の「不変条件」" ;;
  *) unverified+=("事前の不変条件の検査（終了コード ${precheck}）") ;;
esac
# 確かめられなかったものをまとめて出す（上で 1 度ずつ出したものも、--apply を止める理由として並べ直す）
for item in "${unverified[@]}"; do info "確かめられない: $item"; done
if ((apply)); then
  ((precheck == 1)) && die "事前の不変条件の検査で違反があるので、何も変えずに止めます（無視して進める方法はありません）"
  ((${#unverified[@]})) && die "確かめられないものがあるので、何も変えずに止めます"
  info "止める理由はない。作る"
elif ((precheck == 0 && ${#unverified[@]} == 0)); then
  info "止める理由はない（--apply で下のとおり作る）"
fi

# --- 4. インラインのビルド設定（commit からは変えられない。dotfiles の固定の SHA と不変条件の検査を含む） ---
python3 - "$tmp_dir" "$dotfiles_url" "$dotfiles_sha" "$infra_script" "$approver" "$project" "$region" \
  "$build_image" "$git_image" "$bundled_python_dir" <<'PY' || die "インラインのビルド設定を書けませんでした"
import json, sys
from pathlib import Path

out_dir, url, sha, infra_script, approver, project, region, build_image, git_image, python_dir = sys.argv[1:11]
volumes = [{"name": "dotfiles", "path": "/dotfiles"}]
env = ["DOTFILES_DIR=/dotfiles", f"GCP_PROJECT={project}", f"GCP_REGION={region}", "CLOUDSDK_CORE_DISABLE_PROMPTS=1"]
# シェルの $ は Cloud Build の置換と区別するため $$ と書く。
prelude = f"set -euo pipefail; export PATH={python_dir}:$$PATH; "
fetch = {
    "id": "fetch-dotfiles", "name": git_image, "entrypoint": "bash", "volumes": volumes,
    "args": ["-c", "set -euo pipefail; git init -q /dotfiles; "
             f"git -C /dotfiles fetch -q --depth=1 {url} {sha}; git -C /dotfiles checkout -q FETCH_HEAD; "
             f'test "$$(git -C /dotfiles rev-parse HEAD)" = {sha}; echo "dotfiles {sha}"'],
}
def step(step_id, command, shared=True):
    s = {"id": step_id, "name": build_image, "entrypoint": "bash", "env": env, "args": ["-c", prelude + command]}
    if shared:
        s["volumes"] = volumes
    return s
plan = step("plan", f"bash {infra_script}")
# 不変条件の検査は、共有の volume /dotfiles を使わない。plan・apply の手順（infra-plan では承認の無い commit）は
# /dotfiles を書けるので、検査は固定の SHA を volume ではない場所に取り直し、SHA を確かめてから実行する。
# Cloud Build が全手順に mount する HOME（/builder/home）と /workspace も plan が書けるので、検査は使わない
# （git の設定・hook、gcloud の設定、python の user site で検査を偽れないように）。gcloud の資格情報は metadata から取る。
check_dir = "/tmp/dotfiles-check"
check = ("cd /; export HOME=$$(mktemp -d) CLOUDSDK_CONFIG=$$(mktemp -d) GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1; "
         "unset DOTFILES_DIR; "
         f"rm -rf {check_dir}; git init -q {check_dir}; "
         f"git -C {check_dir} fetch -q --depth=1 {url} {sha}; git -C {check_dir} -c core.hooksPath=/dev/null checkout -q FETCH_HEAD; "
         f"git -C {check_dir} diff --quiet HEAD; "
         f'test "$$(git -C {check_dir} rev-parse HEAD)" = {sha}; '
         f"bash {check_dir}/wsl/admin/check-infra-invariants-gcp.sh --approver {approver} --project {project} --region {region}")
invariants = step("invariants", check, shared=False)
# infra-apply は、apply が失敗しても検査を必ず実行し、apply の失敗も返す（1 つの手順にまとめる）。
apply_and_check = step("apply-invariants", f"rc=0; bash {infra_script} --apply || rc=$$?; {check}; test $$rc = 0")
builds = {
    "infra-plan": [fetch, plan, invariants],
    "infra-apply": [fetch, plan, apply_and_check],
}
for name, steps in builds.items():
    build = {"steps": steps, "options": {"logging": "CLOUD_LOGGING_ONLY"}, "timeout": "3600s"}
    (Path(out_dir) / f"inline-{name}.json").write_text(json.dumps(build, indent=2, ensure_ascii=False) + "\n")
PY

# --- 5. API ---
section "API の有効化（ほかの API は承認つきの infra の変更で有効にする）"
change services enable "${apis[@]}" --project "$project"

# --- 6. SA（鍵は作らない。トリガーの実行 SA として使うだけ） ---
section "SA ${infra_sa}（${infra_role}。infra-apply の実行 SA）"
if [[ "${sa_exists[$infra_sa_id]}" != 1 ]]; then
  change iam service-accounts create "$infra_sa_id" --project "$project" --display-name="prod infra" \
    --description="Runs the approval-gated Cloud Build trigger infra-apply; no keys (dotfiles wsl/admin/bootstrap-infra-approval-gcp.sh)"
fi
change_retry projects add-iam-policy-binding "$project" --member="serviceAccount:${infra_sa}" --role="$infra_role" \
  --condition=None --quiet --format=none

section "SA ${planner_sa}（dev-infra-viewer と同じロール + ログの書き込み。infra-plan の実行 SA）"
if [[ "${sa_exists[$planner_sa_id]}" != 1 ]]; then
  change iam service-accounts create "$planner_sa_id" --project "$project" --display-name="infra planner" \
    --description="Runs the read-only Cloud Build trigger infra-plan; no keys (dotfiles wsl/admin/bootstrap-infra-approval-gcp.sh)"
fi
for role in "${planner_roles[@]}"; do
  change_retry projects add-iam-policy-binding "$project" --member="serviceAccount:${planner_sa}" --role="$role" \
    --condition=None --quiet --format=none
done

# --- 7. Compute Engine の既定の SA の roles/editor（承認できる主体を減らす） ---
section "Compute Engine の既定の SA の roles/editor"
if ((compute_editor)); then
  change projects remove-iam-policy-binding "$project" --member="$compute_member" --role=roles/editor \
    --condition=None --quiet --format=none
elif [[ -z "$compute_member" ]]; then
  info "project の番号を読めないので決められない（--apply では止まる）"
else
  info "持っていないので何もしない"
fi

# --- 8. トリガー ---
for trigger in infra-plan infra-apply; do
  inline="$tmp_dir/inline-${trigger}.json"
  if [[ "$trigger" == infra-apply ]]; then
    approval=--require-approval sa="$infra_sa" what="承認つき、${infra_sa}"
    description="Approval-gated infra change: runs the infra script of the target repository with --apply (dotfiles wsl/admin/bootstrap-infra-approval-gcp.sh)"
  else
    approval=--no-require-approval sa="$planner_sa" what="承認なし、${planner_sa}"
    description="Read-only infra plan: dry-run of the infra script of the target repository (dotfiles wsl/admin/bootstrap-infra-approval-gcp.sh)"
  fi
  section "トリガー ${trigger}（${what}。tag ${tag_pattern} の push で起動）"
  info "インラインのビルド設定（${inline##*/}）:"
  while IFS= read -r line; do info "  $line"; done <"$inline"
  trigger_args=(--region="$region" --project="$project" --repository="$repository" --tag-pattern="$tag_pattern"
    --inline-config="$inline" "$approval" --service-account="projects/${project}/serviceAccounts/${sa}"
    --description="$description")
  if [[ "${trigger_exists[$trigger]}" == 1 ]]; then
    change builds triggers update github "$trigger" "${trigger_args[@]}"
  else
    change builds triggers create github --name="$trigger" "${trigger_args[@]}"
  fi
done

# --- 9. 最後の不変条件の検査 ---
section "最後の不変条件の検査（check-infra-invariants-gcp.sh）"
final_check=(bash "$check_script" --approver "$approver" --project "$project" --region "$region")
if ((apply)); then
  printf '  +   %s\n' "$(quote_command "${final_check[@]}")"
  status=0
  "${final_check[@]}" || status=$?
  ((status == 0)) || die "最後の不変条件の検査が 0 で終わりませんでした（終了コード ${status}）。docs/infra-approval.md の「不変条件」を見て直してください"
else
  printf '  (dry-run) %s\n' "$(quote_command "${final_check[@]}")"
fi

section "このあと"
if ((apply)); then
  info "対象リポジトリの main の commit に infra-YYYYMMDD-HHMM の tag を push すると、infra-plan が動き、infra-apply が承認待ちになる"
  info "admin の作業が終わったら PowerShell で wsl --terminate Ubuntu-24.04"
else
  info "内容を確かめたら admin で同じ引数に --apply を足して実行する。手順と止め方は docs/infra-approval.md"
fi
