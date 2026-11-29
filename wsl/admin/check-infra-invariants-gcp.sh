#!/usr/bin/env bash
# 承認つきの infra の変更（docs/infra-approval.md）の不変条件を、IAM ポリシーと Cloud Build のトリガーを読んで確かめる。
# 読み取りだけで、何も変えない。infra-plan（apply の前）・infra-apply（--apply の後）のビルドと bootstrap が実行する。
#
# 不変条件:
#   1. 危険な権限（承認・ビルドの作成と変更・トリガーの変更と直接実行・SA への actAs となりすまし・鍵の作成・setIamPolicy）を
#      project で持つのは、許可リストの主体だけ。許可リストは --approver（ユーザー本人）・prod-infra・
#      この project の番号の Google 管理の service agent（鍵を作れず、成り代われない。通したものは role と一緒に表示する）。
#   2. prod-infra と各 prod-deployer-* の SA の IAM で、actAs・なりすまし・鍵の作成・setIamPolicy を持つのも許可リストの主体だけ。
#   3. トリガー infra-apply は承認つき（approvalConfig.approvalRequired）で、実行 SA は prod-infra。
#      infra-plan の実行 SA は infra-planner。prod-infra で動くトリガーはすべて承認つき。
# 終了コード: 0 = 違反なし、1 = 違反あり、3 = 違反は見つからないが確かめられないものがある。
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: check-infra-invariants-gcp.sh --approver ACCOUNT [--project ID] [--region REGION] [--before-bootstrap]

--approver          承認してよいユーザー本人の account（user:<ACCOUNT> だけを許可リストに入れる）
--project           GCP の project（既定 first-impression-490413）
--region            Cloud Build のトリガーの region（既定 asia-northeast1）
--before-bootstrap  bootstrap の前の検査。トリガーの検査を飛ばし、Compute Engine の既定の SA の roles/editor を
                    「bootstrap が外す」として違反に数えない（ほかの違反はそのまま数える）
EOF
}

die() {
  printf 'check-infra-invariants-gcp: %s\n' "$*" >&2
  exit 2
}

project="first-impression-490413"
region="asia-northeast1"
approver=""
before_bootstrap=0
while (($#)); do
  case "$1" in
    --before-bootstrap) before_bootstrap=1; shift ;;
    --project|--region|--approver)
      (($# >= 2)) || die "$1 に値を指定してください"
      case "$1" in
        --project) project="$2" ;;
        --region) region="$2" ;;
        --approver) approver="$2" ;;
      esac
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "不明な引数: $1" ;;
  esac
done
[[ -n "$approver" ]] || { usage >&2; die "--approver を指定してください"; }
[[ "$approver" == *@* && "$approver" != *.gserviceaccount.com ]] || die "--approver はユーザー本人の account にしてください（service account は不可）: $approver"
command -v gcloud >/dev/null || die "gcloud が見つかりません"
command -v python3 >/dev/null || die "python3 が見つかりません"

infra_sa="prod-infra@${project}.iam.gserviceaccount.com"
planner_sa="infra-planner@${project}.iam.gserviceaccount.com"

# 危険な権限（project の付与で持てば、許可リストの外の主体は違反）。
danger_re='^(cloudbuild\.builds\.(approve|create|update)|cloudbuild\.buildtriggers\.(create|update|delete|run)|iam\.serviceAccounts\.(actAs|getAccessToken|getOpenIdToken|signBlob|signJwt|implicitDelegation)|iam\.serviceAccountKeys\.create|iam\.roles\.(create|update|undelete)|[A-Za-z0-9]+(\.[A-Za-z0-9]+)*\.setIamPolicy)$'
# SA の IAM で見る権限（その SA で動ける・成り代われる・付与を変えられる）。
sa_danger_re='^(iam\.serviceAccounts\.(actAs|getAccessToken|getOpenIdToken|signBlob|signJwt|implicitDelegation|setIamPolicy)|iam\.serviceAccountKeys\.create)$'

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

section() { printf '\n== %s\n' "$*"; }
info() { printf '      %s\n' "$*"; }
read_gcloud() {
  CLOUDSDK_CORE_DISABLE_PROMPTS=1 gcloud "$@" 2>/dev/null </dev/null
}

violations=()
unverified=()
violation() { violations+=("$1"); info "違反: $1"; }
cannot() { unverified+=("$1"); info "確かめられない: $1"; }

printf 'check-infra-invariants-gcp: project %s、region %s、承認してよい主体 user:%s%s\n' "$project" "$region" "$approver" \
  "$( ((before_bootstrap)) && printf '（bootstrap の前）')"

# --- ロールの中身（ファイルにキャッシュする。$(…) の中から呼ぶので、変数ではなくファイルで覚える） ---
role_perms() {  # role_perms <role>: 権限を 1 行ずつ出す。読めなければ 1
  local role="$1" file
  file="$tmp_dir/role-${role//[^A-Za-z0-9._-]/_}"
  if [[ ! -e "$file" && ! -e "$file.ng" ]]; then
    case "$role" in
      roles/*) read_gcloud iam roles describe "$role" --flatten=includedPermissions --format='value(includedPermissions)' >"$file" || : >"$file.ng" ;;
      projects/*/roles/*)
        local role_project="${role#projects/}"; role_project="${role_project%%/*}"
        read_gcloud iam roles describe "${role##*/}" --project "$role_project" --flatten=includedPermissions --format='value(includedPermissions)' >"$file" || : >"$file.ng"
        ;;
      *) : >"$file.ng" ;;  # 組織のカスタムロールなど。この project の検査では読まない
    esac
    [[ -s "$file" ]] || : >"$file.ng"
  fi
  [[ -e "$file.ng" ]] && return 1
  cat "$file"
}
dangerous_perms() {  # dangerous_perms <role> <regex>: そのロールの危険な権限を空白区切りで出す。読めなければ 1
  local perms
  perms="$(role_perms "$1")" || return 1
  grep -E -- "$2" <<<"$perms" | tr '\n' ' ' | sed 's/ $//' || true
}

# --- 主体の分類 ---
project_number=""
if project_number="$(read_gcloud projects describe "$project" --format='value(projectNumber)')" && [[ "$project_number" =~ ^[0-9]+$ ]]; then
  :
else
  project_number=""
fi
compute_sa_member=""
[[ -n "$project_number" ]] && compute_sa_member="serviceAccount:${project_number}-compute@developer.gserviceaccount.com"

# classify <member> <role>: allowed / agent / agent-role / agent-mismatch / agent-unknown / deleted / other
classify() {
  local member="$1"
  case "$member" in
    "user:${approver}"|"serviceAccount:${infra_sa}") printf allowed; return ;;
    deleted:*) printf deleted; return ;;
  esac
  local num=""
  # Google 管理の service agent: gcp-sa-* の形、旧形式の Cloud Run・Compute Engine（D-20261130-0042）、
  # Google APIs Service Agent。ほかの旧形式の domain は足していない（docs/infra-approval.md の「違反が出たとき」）。
  if [[ "$member" =~ ^serviceAccount:service-([0-9]+)@(gcp-sa-[a-z0-9-]+\.iam|serverless-robot-prod\.iam|compute-system\.iam)\.gserviceaccount\.com$ ]]; then
    num="${BASH_REMATCH[1]}"
  elif [[ "$member" =~ ^serviceAccount:([0-9]+)@cloudservices\.gserviceaccount\.com$ ]]; then
    num="${BASH_REMATCH[1]}"
  else
    printf other; return
  fi
  if [[ -z "$project_number" ]]; then printf agent-unknown
  elif [[ "$num" != "$project_number" ]]; then printf agent-mismatch
  elif agent_role_ok "$member" "$2"; then printf agent
  else printf agent-role
  fi
}
# agent_role_ok <member> <role>: service agent に付いていてよいロールか（D-20261130-0042-2）。
# 既定の roles/<名前>.serviceAgent（末尾の大文字・小文字は区別しない。roles/containerregistry.ServiceAgent がある）だけ。
# Google APIs Service Agent は roles/editor も可。projects/… のカスタムロールは通さない。
agent_role_ok() {
  local member="$1" role="$2"
  [[ "$role" =~ ^roles/[A-Za-z0-9]+\.[Ss][Ee][Rr][Vv][Ii][Cc][Ee][Aa][Gg][Ee][Nn][Tt]$ ]] && return 0
  [[ "$member" == *@cloudservices.gserviceaccount.com && "$role" == roles/editor ]]
}
label() {  # 名前の分かる主体に説明を付ける
  case "$1" in
    "serviceAccount:dev-infra-viewer@${project}.iam.gserviceaccount.com") printf '%s（dev の読み取り専用 SA）' "$1" ;;
    "serviceAccount:hc-remote-runner@${project}.iam.gserviceaccount.com") printf '%s（dev の hc-remote の SA）' "$1" ;;
    "serviceAccount:${planner_sa}") printf '%s（infra-plan の SA）' "$1" ;;
    serviceAccount:prod-deployer-*@"${project}".iam.gserviceaccount.com) printf '%s（deploy SA）' "$1" ;;
    *) printf '%s' "$1" ;;
  esac
}

# check_bindings <場所> <regex> <ファイル（role<TAB>member の行）>
check_bindings() {
  local where="$1" regex="$2" file="$3" role member kind perms
  while IFS=$'\t' read -r role member; do
    [[ -n "$role" && -n "$member" ]] || continue
    kind="$(classify "$member" "$role")"
    if ! perms="$(dangerous_perms "$role" "$regex")"; then
      # 中身を読めないロール。許可リストの主体なら気にしない
      [[ "$kind" == allowed || "$kind" == agent || "$kind" == deleted ]] || cannot "${where}: ${role} の中身（$(label "$member") に付いている）"
      continue
    fi
    [[ -n "$perms" ]] || continue
    case "$kind" in
      allowed) info "許可: ${member}: ${role}" ;;
      agent) info "許可（この project の Google 管理の service agent）: ${member}: ${role}" ;;
      deleted) info "消えた主体（表示だけ）: ${member}: ${role}" ;;
      agent-unknown) cannot "${where}: ${member}（project 番号を読めないので service agent か決められない）: ${role}" ;;
      agent-mismatch) violation "${where}: ${member}（番号がこの project と違う service agent の形）: ${role}（${perms}）" ;;
      agent-role) violation "${where}: ${member}（service agent に既定の roles/<名前>.serviceAgent 以外のロール）: ${role}（${perms}）" ;;
      *)
        if ((before_bootstrap)) && [[ "$member" == "$compute_sa_member" && "$role" == roles/editor ]]; then
          info "bootstrap が外す: ${member}: ${role}"
        else
          violation "${where}: $(label "$member"): ${role}（${perms}）"
        fi
        ;;
    esac
  done < <(sort -u "$file")
}

# --- 1. project の IAM ポリシー ---
section "project ${project} の IAM ポリシー（危険な権限を持つ主体）"
if [[ -z "$project_number" ]]; then
  cannot "project の番号（gcloud projects describe）"
else
  info "project の番号: ${project_number}"
fi
if read_gcloud projects get-iam-policy "$project" --flatten='bindings[].members' \
    --format='value(bindings.role,bindings.members)' >"$tmp_dir/project-policy"; then
  check_bindings "project" "$danger_re" "$tmp_dir/project-policy"
else
  cannot "project の IAM ポリシー（cloudresourcemanager API が無効だと読めない）"
fi

# --- 2. SA の IAM（prod-infra と各 prod-deployer-*） ---
section "SA の IAM（prod-infra・prod-deployer-* で動ける主体）"
if sa_list="$(read_gcloud iam service-accounts list --project "$project" --format='value(email)')"; then
  targets=()
  grep -Fxq -- "$infra_sa" <<<"$sa_list" && targets+=("$infra_sa")
  while IFS= read -r email; do
    [[ "$email" =~ ^prod-deployer-[a-z0-9-]+@ ]] && targets+=("$email")
  done <<<"$sa_list"
  if ! grep -Fxq -- "$infra_sa" <<<"$sa_list"; then
    if ((before_bootstrap)); then info "${infra_sa}: まだない（bootstrap が作る）"; else violation "${infra_sa} がない"; fi
  fi
  for email in "${targets[@]}"; do
    if read_gcloud iam service-accounts get-iam-policy "$email" --project "$project" --flatten='bindings[].members' \
        --format='value(bindings.role,bindings.members)' >"$tmp_dir/sa-policy"; then
      info "${email}: 読んだ"
      check_bindings "SA ${email}" "$sa_danger_re" "$tmp_dir/sa-policy"
    else
      cannot "SA ${email} の IAM ポリシー"
    fi
  done
else
  cannot "service account の一覧"
fi

# --- 3. トリガー ---
section "Cloud Build のトリガー（region ${region}）"
if ((before_bootstrap)); then
  info "bootstrap の前なので飛ばす"
elif read_gcloud builds triggers list --region "$region" --project "$project" --format=json >"$tmp_dir/triggers.json"; then
  while IFS=$'\x1f' read -r kind text; do
    case "$kind" in
      ok) info "$text" ;;
      ng) violation "$text" ;;
    esac
  done < <(python3 - "$tmp_dir/triggers.json" "$infra_sa" "$planner_sa" <<'PY'
import json, sys

path, infra_sa, planner_sa = sys.argv[1:4]
try:
    triggers = json.load(open(path)) or []
except ValueError:
    triggers = None
out = []
def emit(kind, text):
    print(f"{kind}\x1f{text}")
if not isinstance(triggers, list):
    emit("ng", "トリガーの一覧を JSON として読めない")
    sys.exit(0)
def sa_of(t):
    return (t.get("serviceAccount") or "").rsplit("/", 1)[-1]
def approval(t):
    return bool((t.get("approvalConfig") or {}).get("approvalRequired"))
by_name = {t.get("name"): t for t in triggers if isinstance(t, dict)}
apply_t = by_name.get("infra-apply")
if apply_t is None:
    emit("ng", "トリガー infra-apply がない")
else:
    if approval(apply_t):
        emit("ok", "infra-apply: 承認つき")
    else:
        emit("ng", "infra-apply が承認つきでない（approvalConfig.approvalRequired が true でない）")
    if sa_of(apply_t) == infra_sa:
        emit("ok", f"infra-apply: 実行 SA は {infra_sa}")
    else:
        emit("ng", f"infra-apply の実行 SA が {infra_sa} でない: {sa_of(apply_t) or '（既定の SA）'}")
plan_t = by_name.get("infra-plan")
if plan_t is None:
    emit("ng", "トリガー infra-plan がない")
elif sa_of(plan_t) == planner_sa:
    emit("ok", f"infra-plan: 実行 SA は {planner_sa}")
else:
    emit("ng", f"infra-plan の実行 SA が {planner_sa} でない: {sa_of(plan_t) or '（既定の SA）'}")
for name, t in sorted(by_name.items(), key=lambda item: str(item[0])):
    if sa_of(t) == infra_sa and not approval(t):
        emit("ng", f"トリガー {name} は {infra_sa} で動くのに承認つきでない")
PY
  )
else
  cannot "トリガーの一覧"
fi

# --- 結果 ---
section "結果"
if ((${#violations[@]})); then
  info "違反 ${#violations[@]} 件。直し方は docs/infra-approval.md の「不変条件」"
  exit 1
fi
if ((${#unverified[@]})); then
  info "違反は見つからないが、確かめられないものが ${#unverified[@]} 件ある"
  exit 3
fi
info "違反なし"
