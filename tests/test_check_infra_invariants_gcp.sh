#!/usr/bin/env bash
# wsl/admin/check-infra-invariants-gcp.sh（承認つきの infra の変更の不変条件）を偽の gcloud で検証する。
# 許可リストの外の承認できる主体、dev の SA・infra-planner・deploy SA の禁止の権限、SA の IAM の actAs、
# 承認の外れた infra-apply、番号の違う service agent、古い Cloud Build の SA・ユーザーが作った SA を見つけたら 0 以外、
# 読めないものがあれば 3、読み取りしかしないことを確かめる。
set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
check_script="$repository_root/wsl/admin/check-infra-invariants-gcp.sh"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

project=first-impression-490413
region=asia-northeast1
number=111111111111
approver=owner@example.com
infra_sa=prod-infra@$project.iam.gserviceaccount.com
planner_sa=infra-planner@$project.iam.gserviceaccount.com
viewer_sa=dev-infra-viewer@$project.iam.gserviceaccount.com
runner_sa=hc-remote-runner@$project.iam.gserviceaccount.com
deployer_sa=prod-deployer-app-a@$project.iam.gserviceaccount.com
compute_sa=$number-compute@developer.gserviceaccount.com

# ロールの中身（偽の gcloud が返す。実物の一部だけ）
roles="$fixture/roles"
mkdir -p "$roles"
printf '%s\n' cloudbuild.builds.approve cloudbuild.builds.create resourcemanager.projects.setIamPolicy iam.serviceAccounts.actAs >"$roles/owner"
printf '%s\n' cloudbuild.builds.approve cloudbuild.builds.create iam.serviceAccounts.actAs run.jobs.update >"$roles/editor"
printf '%s\n' cloudbuild.builds.approve cloudbuild.builds.get >"$roles/cloudbuild.builds.approver"
printf '%s\n' cloudbuild.builds.approve cloudbuild.builds.create cloudbuild.builds.update >"$roles/cloudbuild.builds.editor"
printf '%s\n' cloudbuild.builds.create cloudbuild.builds.get logging.logEntries.create >"$roles/cloudbuild.builds.builder"
printf '%s\n' iam.serviceAccounts.getAccessToken iam.serviceAccounts.getOpenIdToken pubsub.topics.publish >"$roles/cloudbuild.serviceAgent"
printf '%s\n' iam.serviceAccounts.actAs iam.serviceAccounts.get iam.serviceAccounts.list >"$roles/iam.serviceAccountUser"
printf '%s\n' iam.serviceAccounts.getAccessToken iam.serviceAccounts.signBlob >"$roles/iam.serviceAccountTokenCreator"
printf '%s\n' run.jobs.get run.jobs.list >"$roles/run.viewer"
printf '%s\n' logging.logEntries.create >"$roles/logging.logWriter"
printf '%s\n' cloudbuild.builds.get cloudbuild.builds.list >"$roles/cloudbuild.builds.viewer"
printf '%s\n' cloudbuild.builds.create iam.serviceAccounts.actAs iam.serviceAccounts.getAccessToken iam.serviceAccounts.signBlob >"$roles/run.serviceAgent"
printf '%s\n' iam.serviceAccounts.actAs iam.serviceAccounts.getAccessToken iam.serviceAccounts.signJwt >"$roles/compute.serviceAgent"
printf '%s\n' iam.serviceAccounts.actAs storage.buckets.get >"$roles/containerregistry.ServiceAgent"
printf '%s\n' iam.roles.create iam.roles.get >"$roles/iam.roleAdmin"

# 偽の gcloud: 呼ばれた引数を $FAKE_LOG に記録し、$FAKE_STATE のファイルで答える。
mkdir -p "$fixture/bin"
cat >"$fixture/bin/gcloud" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_LOG"
has() { [[ -e "$FAKE_STATE/$1" ]]; }
case "$1 $2 $3" in
  "projects describe "*)
    has number-unreadable && exit 1
    cat "$FAKE_STATE/number"; exit 0 ;;
  "projects get-iam-policy "*)
    has policy-unreadable && exit 1
    cat "$FAKE_STATE/policy" 2>/dev/null; exit 0 ;;
  "iam roles describe")
    if [[ "$4" == roles/* ]]; then
      has roles-unreadable && exit 1
      [[ -e "$FAKE_ROLES/${4#roles/}" ]] || exit 1
      cat "$FAKE_ROLES/${4#roles/}"; exit 0
    fi
    has "custom-$4" || exit 1
    cat "$FAKE_STATE/custom-$4"; exit 0 ;;
  "iam service-accounts list")
    has sas-unreadable && exit 1
    cat "$FAKE_STATE/sas" 2>/dev/null; exit 0 ;;
  "iam service-accounts get-iam-policy")
    has "sapolicy-unreadable" && exit 1
    cat "$FAKE_STATE/sapolicy-$4" 2>/dev/null; exit 0 ;;
  "builds triggers list")
    has triggers-unreadable && exit 1
    cat "$FAKE_STATE/triggers.json"; exit 0 ;;
esac
echo "fake gcloud: 知らない呼び出し: $*" >&2
exit 1
FAKE
chmod +x "$fixture/bin/gcloud"

failures=0
ng() { printf 'NG   %s\n' "$*" >&2; failures=1; }
ok() { printf 'OK   %s\n' "$*"; }
check() {  # check <説明> <コマンド...>
  local description="$1"
  shift
  if "$@"; then ok "$description"; else ng "$description"; fi
}

good_policy=(
  "roles/owner,user:$approver"
  "roles/owner,serviceAccount:$infra_sa"
  "roles/cloudbuild.serviceAgent,serviceAccount:service-$number@gcp-sa-cloudbuild.iam.gserviceaccount.com"
  "roles/editor,serviceAccount:$number@cloudservices.gserviceaccount.com"
  "roles/run.viewer,serviceAccount:$viewer_sa"
  "roles/cloudbuild.builds.viewer,serviceAccount:$planner_sa"
  "projects/$project/roles/devInfraViewer,serviceAccount:$planner_sa"
  "roles/logging.logWriter,serviceAccount:$planner_sa"
  "roles/logging.logWriter,serviceAccount:$deployer_sa"
  "roles/owner,deleted:user:old@example.com?uid=1"
)
good_triggers='[
 {"name": "infra-apply", "serviceAccount": "projects/'$project'/serviceAccounts/'$infra_sa'", "approvalConfig": {"approvalRequired": true}},
 {"name": "infra-plan", "serviceAccount": "projects/'$project'/serviceAccounts/'$planner_sa'"},
 {"name": "app-a", "serviceAccount": "projects/'$project'/serviceAccounts/'$deployer_sa'", "approvalConfig": {}}
]'

case_no=0
# run_check [base=none] [policy=<role>,<member>] [sapolicy=<email>|<role>,<member>] [triggers=<json>] [nosa=<email>]
#   [custom=<id>:<perm>] [number=<n>] [<状態>] -- <引数...>
#   base=none でなければ、上の good_policy・SA 3 つ・good_triggers から始める。--approver は既定で渡す。
run_check() {
  case_no=$((case_no + 1))
  state="$fixture/case$case_no"
  mkdir -p "$state"
  local base=1 entry p
  for entry in "$@"; do [[ "$entry" == base=none ]] && base=0; [[ "$entry" == -- ]] && break; done
  printf '%s\n' "$number" >"$state/number"
  : >"$state/policy"
  printf '%s\n' "$infra_sa" "$planner_sa" "$deployer_sa" "$viewer_sa" "$runner_sa" >"$state/sas"
  printf '%s\n' "$good_triggers" >"$state/triggers.json"
  printf '%s\n' resourcemanager.projects.getIamPolicy iam.roles.get >"$state/custom-devInfraViewer"
  if ((base)); then
    for p in "${good_policy[@]}"; do printf '%s\t%s\n' "${p%%,*}" "${p#*,}" >>"$state/policy"; done
  fi
  while (($#)) && [[ "$1" != -- ]]; do
    case "$1" in
      base=none) ;;
      policy=*) p="${1#policy=}"; printf '%s\t%s\n' "${p%%,*}" "${p#*,}" >>"$state/policy" ;;
      sapolicy=*) p="${1#sapolicy=}"; local email="${p%%|*}" b="${p#*|}"; printf '%s\t%s\n' "${b%%,*}" "${b#*,}" >>"$state/sapolicy-$email" ;;
      triggers=*) printf '%s\n' "${1#triggers=}" >"$state/triggers.json" ;;
      nosa=*) grep -vFx -- "${1#nosa=}" "$state/sas" >"$state/sas.new" || true; mv "$state/sas.new" "$state/sas" ;;
      custom=*) p="${1#custom=}"; printf '%s\n' "${p#*:}" >>"$state/custom-${p%%:*}" ;;
      number=*) printf '%s\n' "${1#number=}" >"$state/number" ;;
      *) touch "$state/$1" ;;
    esac
    shift
  done
  shift
  log="$state/gcloud.log"
  : >"$log"
  status=0
  out="$(PATH="$fixture/bin:$PATH" FAKE_LOG="$log" FAKE_STATE="$state" FAKE_ROLES="$roles" \
    bash "$check_script" --approver "$approver" --project "$project" --region "$region" "$@" 2>&1)" || status=$?
}
out_has() { grep -qF -- "$1" <<<"$out"; }
# 読み取りの呼び出し（describe・list・get-iam-policy）以外が 1 行も無いこと
read_only() { ! grep -vE '^(iam roles describe|builds triggers list|projects (describe|get-iam-policy)|iam service-accounts (list|get-iam-policy)) ' "$log" | grep -q .; }

# 1. 正しい状態: 0。許可した service agent は role と一緒に表示する
run_check --
check '正しい状態は 0' test "$status" -eq 0
check '正しい状態は違反なしと表示する' out_has '違反なし'
check 'Cloud Build の service agent は role つきで表示する' out_has "許可（この project の Google 管理の service agent）: serviceAccount:service-$number@gcp-sa-cloudbuild.iam.gserviceaccount.com: roles/cloudbuild.serviceAgent"
check 'Google APIs Service Agent は role つきで表示する' out_has "許可（この project の Google 管理の service agent）: serviceAccount:$number@cloudservices.gserviceaccount.com: roles/editor"
check '--approver は許可' out_has "許可: user:$approver: roles/owner"
check 'prod-infra は許可' out_has "許可: serviceAccount:$infra_sa: roles/owner"
check '消えた主体は表示だけ' out_has '消えた主体（表示だけ）: deleted:user:old@example.com?uid=1: roles/owner'
check 'infra-apply は承認つきと表示する' out_has 'infra-apply: 承認つき'
check 'infra-plan の SA を表示する' out_has "infra-plan: 実行 SA は $planner_sa"
check 'SA の IAM を prod-infra と deploy SA について読む' bash -c 'grep -q "^iam service-accounts get-iam-policy $1 " "$3" && grep -q "^iam service-accounts get-iam-policy $2 " "$3"' _ "$infra_sa" "$deployer_sa" "$log"
check 'dev-infra-viewer の SA の IAM は読まない（対象は prod-infra と prod-deployer-*）' bash -c '! grep -q "^iam service-accounts get-iam-policy $1 " "$2"' _ "$viewer_sa" "$log"
check '読み取りしか呼ばない' read_only

# 2. 許可リストの外の承認できる主体: 1
for extra in "roles/owner,user:someone@example.com" "roles/cloudbuild.builds.approver,group:ops@example.com" \
  "roles/cloudbuild.builds.editor,serviceAccount:other@$project.iam.gserviceaccount.com" \
  "roles/editor,serviceAccount:$compute_sa" "projects/$project/roles/myApprover,user:x@example.com"; do
  run_check "policy=$extra" custom=myApprover:cloudbuild.builds.approve --
  check "${extra} は違反（1）" test "$status" -eq 1
  check "${extra} を role つきで表示する" out_has "違反: project: ${extra#*,}: ${extra%%,*}"
  check "${extra} でも読み取りしか呼ばない" read_only
done
run_check "policy=roles/owner,user:other-approver@example.com" --
check '--approver と違うユーザーの owner は違反' test "$status" -eq 1

# 3. dev の SA・infra-planner・deploy SA の禁止の権限: 1（名前を付けて表示する）
for spec in "roles/cloudbuild.builds.editor,serviceAccount:$viewer_sa|dev の読み取り専用 SA" \
  "roles/cloudbuild.builds.builder,serviceAccount:$runner_sa|dev の hc-remote の SA" \
  "roles/iam.serviceAccountUser,serviceAccount:$planner_sa|infra-plan の SA" \
  "roles/iam.serviceAccountTokenCreator,serviceAccount:$deployer_sa|deploy SA" \
  "projects/$project/roles/runnerWide,serviceAccount:$runner_sa|dev の hc-remote の SA"; do
  binding="${spec%%|*}"
  run_check "policy=$binding" custom=runnerWide:compute.instances.setIamPolicy --
  check "${binding} は違反（1）" test "$status" -eq 1
  check "${binding} は「${spec#*|}」と表示する" out_has "${binding#*,}（${spec#*|}）: ${binding%%,*}"
done
run_check "policy=projects/$project/roles/buildTriggerEditor,serviceAccount:$viewer_sa" custom=buildTriggerEditor:cloudbuild.buildtriggers.update --
check 'トリガーの変更の権限を持つカスタムロールは違反' test "$status" -eq 1
run_check "policy=projects/$project/roles/buildRunner,serviceAccount:$viewer_sa" custom=buildRunner:cloudbuild.buildtriggers.run --
check 'トリガーの直接実行の権限を持つカスタムロールは違反' test "$status" -eq 1

# 4. service agent の番号（D-20261129-2357 の (1)）
run_check "policy=roles/cloudbuild.serviceAgent,serviceAccount:service-999999@gcp-sa-cloudbuild.iam.gserviceaccount.com" --
check '番号の違う service agent は違反' test "$status" -eq 1
check '番号の違う service agent は理由を表示する' out_has '番号がこの project と違う service agent の形'
run_check "policy=roles/editor,serviceAccount:999999@cloudservices.gserviceaccount.com" --
check '番号の違う Google APIs Service Agent は違反' test "$status" -eq 1
run_check "policy=roles/editor,serviceAccount:service-$number@gcp-sa-cloudbuild.example.com" --
check 'service agent の形でない（ドメイン違い）ものは違反' test "$status" -eq 1

# 4b. 旧形式の Cloud Run・Compute Engine の service agent（D-20261130-0042）と、agent のロール（D-20261130-0042-2）
run_agent="serviceAccount:service-$number@serverless-robot-prod.iam.gserviceaccount.com"
compute_agent="serviceAccount:service-$number@compute-system.iam.gserviceaccount.com"
fake_agent="serviceAccount:service-$number@gcp-sa-cloudbuild.iam.gserviceaccount.com"
run_check "policy=roles/run.serviceAgent,$run_agent" "policy=roles/compute.serviceAgent,$compute_agent" \
  "policy=roles/containerregistry.ServiceAgent,serviceAccount:service-$number@gcp-sa-containerregistry.iam.gserviceaccount.com" --
check 'Cloud Run・Compute Engine の service agent と既定の serviceAgent ロールは 0' test "$status" -eq 0
check 'Cloud Run の service agent は role つきで表示する' out_has "許可（この project の Google 管理の service agent）: $run_agent: roles/run.serviceAgent"
check 'Compute Engine の service agent は role つきで表示する' out_has "許可（この project の Google 管理の service agent）: $compute_agent: roles/compute.serviceAgent"
run_check "policy=roles/run.serviceAgent,serviceAccount:service-999999@serverless-robot-prod.iam.gserviceaccount.com" --
check '番号の違う Cloud Run の service agent は違反' test "$status" -eq 1
run_check "policy=roles/compute.serviceAgent,serviceAccount:service-999999@compute-system.iam.gserviceaccount.com" --
check '番号の違う Compute Engine の service agent は違反' test "$status" -eq 1
for role in roles/owner roles/cloudbuild.builds.approver roles/editor "projects/$project/roles/fakeServiceAgent"; do
  run_check "policy=$role,$fake_agent" custom=fakeServiceAgent:cloudbuild.builds.approve --
  check "偽の agent に ${role} を付けると違反" test "$status" -eq 1
  check "偽の agent の ${role} は主体とロールを表示する" out_has "違反: project: $fake_agent（service agent に既定の roles/<名前>.serviceAgent 以外のロール）: $role"
done
run_check "policy=roles/owner,serviceAccount:$number@cloudservices.gserviceaccount.com" --
check 'Google APIs Service Agent に owner を付けると違反（editor だけ可）' test "$status" -eq 1

# 4c. カスタムロールを作り直せる権限は危険な権限
run_check "policy=roles/iam.roleAdmin,serviceAccount:$viewer_sa" --
check 'iam.roles.create を持てば違反' test "$status" -eq 1
check 'iam.roles.create を表示する' out_has 'roles/iam.roleAdmin（iam.roles.create）'

# 5. 古い Cloud Build の SA・ユーザーが作った SA は許可リストに入れない（D-20261129-2357 の (3)）
run_check "policy=roles/cloudbuild.builds.builder,serviceAccount:$number@cloudbuild.gserviceaccount.com" --
check '古い Cloud Build の SA が builds.create を持てば違反' test "$status" -eq 1
check '古い Cloud Build の SA の権限を表示する' out_has "serviceAccount:$number@cloudbuild.gserviceaccount.com: roles/cloudbuild.builds.builder（cloudbuild.builds.create）"
run_check "policy=roles/editor,serviceAccount:service-$number@$project.iam.gserviceaccount.com" --
check 'ユーザーが作った SA（service- で始まる名前でも）は違反' test "$status" -eq 1

# 6. SA の IAM（prod-infra・deploy SA で動ける主体）
run_check "sapolicy=$infra_sa|roles/iam.serviceAccountUser,serviceAccount:$viewer_sa" --
check 'dev の SA が prod-infra に actAs を持てば違反' test "$status" -eq 1
check 'SA の IAM の違反を表示する' out_has "違反: SA $infra_sa: serviceAccount:$viewer_sa（dev の読み取り専用 SA）: roles/iam.serviceAccountUser"
run_check "sapolicy=$deployer_sa|roles/iam.serviceAccountTokenCreator,serviceAccount:$planner_sa" --
check 'infra-planner が deploy SA に成り代われれば違反' test "$status" -eq 1
run_check "sapolicy=$infra_sa|roles/iam.serviceAccountUser,user:$approver" --
check 'ユーザー本人の prod-infra への actAs は違反でない' test "$status" -eq 0
run_check nosa=$infra_sa --
check 'bootstrap の後に prod-infra が無ければ違反' test "$status" -eq 1

# 7. トリガー
apply_no_approval='[{"name": "infra-apply", "serviceAccount": "projects/'$project'/serviceAccounts/'$infra_sa'", "approvalConfig": {"approvalRequired": false}},
 {"name": "infra-plan", "serviceAccount": "projects/'$project'/serviceAccounts/'$planner_sa'"}]'
run_check "triggers=$apply_no_approval" --
check '承認の外れた infra-apply は違反' test "$status" -eq 1
check '承認の外れた infra-apply を表示する' out_has 'infra-apply が承認つきでない'
check '承認なしで prod-infra で動くトリガーも表示する' out_has "トリガー infra-apply は $infra_sa で動くのに承認つきでない"
apply_wrong_sa='[{"name": "infra-apply", "serviceAccount": "projects/'$project'/serviceAccounts/'$planner_sa'", "approvalConfig": {"approvalRequired": true}},
 {"name": "infra-plan", "serviceAccount": "projects/'$project'/serviceAccounts/'$planner_sa'"}]'
run_check "triggers=$apply_wrong_sa" --
check 'infra-apply の SA が prod-infra でなければ違反' test "$status" -eq 1
plan_as_infra='[{"name": "infra-apply", "serviceAccount": "projects/'$project'/serviceAccounts/'$infra_sa'", "approvalConfig": {"approvalRequired": true}},
 {"name": "infra-plan", "serviceAccount": "projects/'$project'/serviceAccounts/'$infra_sa'"}]'
run_check "triggers=$plan_as_infra" --
check 'infra-plan が prod-infra で動けば違反' test "$status" -eq 1
check 'infra-plan が prod-infra で承認なしなら表示する' out_has "トリガー infra-plan は $infra_sa で動くのに承認つきでない"
other_infra='[{"name": "infra-apply", "serviceAccount": "projects/'$project'/serviceAccounts/'$infra_sa'", "approvalConfig": {"approvalRequired": true}},
 {"name": "infra-plan", "serviceAccount": "projects/'$project'/serviceAccounts/'$planner_sa'"},
 {"name": "sneaky", "serviceAccount": "projects/'$project'/serviceAccounts/'$infra_sa'"}]'
run_check "triggers=$other_infra" --
check 'ほかのトリガーが承認なしで prod-infra で動けば違反' test "$status" -eq 1
run_check 'triggers=[]' --
check 'infra-apply・infra-plan が無ければ違反' test "$status" -eq 1
check 'infra-apply が無いと表示する' out_has 'トリガー infra-apply がない'

# 8. bootstrap の前: Compute Engine の既定の SA の roles/editor だけを「外す」として通し、トリガーは読まない
run_check base=none "policy=roles/owner,user:$approver" "policy=roles/editor,serviceAccount:$compute_sa" nosa=$infra_sa nosa=$planner_sa \
  'triggers=[]' -- --before-bootstrap
check 'bootstrap の前は Compute Engine の既定の SA の roles/editor を通す' test "$status" -eq 0
check 'bootstrap の前は「bootstrap が外す」と表示する' out_has "bootstrap が外す: serviceAccount:$compute_sa: roles/editor"
check 'bootstrap の前はトリガーを読まない' bash -c '! grep -q "^builds triggers" "$1"' _ "$log"
check 'bootstrap の前は prod-infra が無くてよい' out_has 'まだない（bootstrap が作る）'
run_check base=none "policy=roles/owner,user:$approver" "policy=roles/owner,serviceAccount:$compute_sa" -- --before-bootstrap
check 'bootstrap の前でも Compute Engine の既定の SA の owner は違反' test "$status" -eq 1
run_check base=none "policy=roles/owner,user:$approver" "policy=roles/cloudbuild.builds.approver,user:someone@example.com" -- --before-bootstrap
check 'bootstrap の前でもほかの承認できる主体は違反' test "$status" -eq 1

# 9. 確かめられない: 3。違反があれば 1 が先
for missing in policy-unreadable sas-unreadable sapolicy-unreadable triggers-unreadable; do
  run_check "$missing" --
  check "${missing}: 3 で終わる" test "$status" -eq 3
  check "${missing}: 確かめられないと表示する" out_has '確かめられない: '
done
run_check number-unreadable --
check 'project 番号を読めなければ、service agent を決められず 3' test "$status" -eq 3
run_check "policy=projects/$project/roles/unknownRole,serviceAccount:$viewer_sa" --
check '許可リストの外の主体のロールを読めなければ 3' test "$status" -eq 3
run_check "policy=organizations/1/roles/orgRole,user:$approver" --
check '許可リストの主体のロールは読めなくてよい' test "$status" -eq 0
run_check policy-unreadable "sapolicy=$infra_sa|roles/iam.serviceAccountUser,serviceAccount:$viewer_sa" --
check '違反と確かめられないものがあれば 1' test "$status" -eq 1

# 10. 引数
run_check -- --approver ""
check '--approver が空なら止まる' test "$status" -ne 0
status=0
PATH="$fixture/bin:$PATH" FAKE_LOG="$fixture/noargs.log" FAKE_STATE="$fixture" FAKE_ROLES="$roles" bash "$check_script" >/dev/null 2>&1 || status=$?
check '--approver が無ければ止まる' test "$status" -eq 2
status=0
PATH="$fixture/bin:$PATH" FAKE_LOG="$fixture/noargs.log" FAKE_STATE="$fixture" FAKE_ROLES="$roles" bash "$check_script" --approver "$infra_sa" >/dev/null 2>&1 || status=$?
check '--approver が service account なら止まる' test "$status" -eq 2
check '引数の不足では gcloud を呼ばない' test ! -s "$fixture/noargs.log"

bash -n "$check_script" || ng 'check-infra-invariants-gcp.sh の構文'
exit "$failures"
