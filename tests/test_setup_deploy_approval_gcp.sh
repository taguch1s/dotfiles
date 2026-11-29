#!/usr/bin/env bash
# wsl/admin/setup-deploy-approval-gcp.sh（本番の deploy の承認つきトリガー）を偽の gcloud で検証する。
# dry-run は変更系の gcloud を呼ばず、--apply は表示したものと同じ引数で呼ぶこと、--approver 以外の承認できる主体・
# 付けない権限・ロール・実行 SA の食い違い・dev では --apply が止まること、インラインの手順の中身を確かめる。
set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
setup="$repository_root/wsl/admin/setup-deploy-approval-gcp.sh"
targets="$repository_root/tests/fixtures/deploy-approval/targets.toml"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

# 偽の gcloud: 呼ばれた引数を 1 行ずつ $FAKE_LOG に記録する。$FAKE_STATE/<名前> で状態を変える。
# トリガーの作成・更新では、--inline-config のファイルを $FAKE_LOG.inline-<トリガー名> に写す。
mkdir -p "$fixture/bin"
cat >"$fixture/bin/gcloud" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_LOG"
has() { [[ -e "$FAKE_STATE/$1" ]]; }
arg_value() { local a; for a in "${@:2}"; do [[ "$a" == "$1="* ]] && { printf '%s' "${a#"$1"=}"; return; }; done; }
case "$1 $2 $3" in
  "iam roles describe")
    if [[ "$4" == roles/* ]]; then
      has roles-unreadable && exit 1
      case "$4" in
        roles/iam.serviceAccountUser) printf 'iam.serviceAccounts.actAs\niam.serviceAccounts.get\niam.serviceAccounts.list\nresourcemanager.projects.get\n' ;;
        # 実際の writer（2026-11-29）と同じく削除の権限を含む。スクリプトは writer を付けないので、読んでも止まらないこと
        roles/artifactregistry.writer) printf 'artifactregistry.attachments.delete\nartifactregistry.repositories.uploadArtifacts\nartifactregistry.tags.create\nartifactregistry.tags.update\n' ;;
        *) printf 'logging.logEntries.create\n' ;;
      esac
      has "bad-${4#roles/}" && cat "$FAKE_STATE/bad-${4#roles/}"
      exit 0
    fi
    if [[ "$*" == *includedPermissions* ]]; then
      has "customperms-$4" && { cat "$FAKE_STATE/customperms-$4"; exit 0; }
      exit 1
    fi
    has "role-$4" && { echo False; exit 0; }
    echo 'NOT_FOUND' >&2; exit 1 ;;
  "projects get-iam-policy "*)
    has policy-unreadable && exit 1
    cat "$FAKE_STATE/policy" 2>/dev/null; exit 0 ;;
  "iam service-accounts describe")
    has "sa-$4" && { echo "$4"; exit 0; }
    echo 'NOT_FOUND' >&2; exit 1 ;;
  "run jobs describe")
    has jobs-unreadable && exit 1
    has "jobsa-$4" && { cat "$FAKE_STATE/jobsa-$4"; exit 0; }
    printf '%s-runner@first-impression-490413.iam.gserviceaccount.com\n' "${4%%-job*}"; exit 0 ;;
  "builds repositories describe")
    has repo-unreadable && exit 1
    echo "$4"; exit 0 ;;
  "storage buckets describe")
    has bucket-unreadable && exit 1
    has ubla-off && { echo False; exit 0; }
    echo True; exit 0 ;;
  "builds triggers list")
    name="$(arg_value --filter "$@")"; name="${name#name=}"
    has "trigger-$name" && echo "$name"
    has trigger-partial && echo "${name}-old"
    exit 0 ;;
  "builds triggers create"|"builds triggers update")
    name="$(arg_value --name "$@")"
    [[ -n "$name" ]] || name="$5"
    cp "$(arg_value --inline-config "$@")" "$FAKE_LOG.inline-$name"
    exit 0 ;;
esac
case "$*" in
  *add-iam-policy-binding*)
    if [[ -e "$FAKE_STATE/binding-fail-once" ]]; then rm "$FAKE_STATE/binding-fail-once"; echo 'SA does not exist' >&2; exit 1; fi ;;
esac
exit 0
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

project=first-impression-490413
region=asia-northeast1
approver=owner@example.com
sa_a=prod-deployer-app-a@$project.iam.gserviceaccount.com
sa_b=prod-deployer-app-b@$project.iam.gserviceaccount.com

case_no=0
# run_setup [script=<path>] [role=dev] [policy=<role>,<member>] [jobsa=<job>:<sa>] [bad=<role>:<perm>] [customperms=<id>:<perm>]
#   <状態...> -- <引数...>: 新しい状態で実行し、$out・$log・$status を残す。--target-file と --approver は既定で渡す。
#   policy= を 1 つも書かなければ、IAM ポリシーは「--approver が roles/owner を持つだけ」。
run_setup() {
  case_no=$((case_no + 1))
  state="$fixture/case$case_no/state"
  local script="$setup" role_file="$fixture/case$case_no/role" policy_given=0 file="$targets"
  mkdir -p "$state"
  while (($#)) && [[ "$1" != -- ]]; do
    case "$1" in
      script=*) script="${1#script=}" ;;
      file=*) file="${1#file=}" ;;
      role=dev) printf 'dev\n' >"$role_file" ;;
      policy=*) local p="${1#policy=}"; printf '%s\t%s\n' "${p%%,*}" "${p#*,}" >>"$state/policy"; policy_given=1 ;;
      jobsa=*) local j="${1#jobsa=}"; printf '%s\n' "${j#*:}" >"$state/jobsa-${j%%:*}" ;;
      bad=*) local b="${1#bad=}"; printf '%s\n' "${b#*:}" >>"$state/bad-${b%%:*}" ;;
      customperms=*) local c="${1#customperms=}"; printf '%s\n' "${c#*:}" >>"$state/customperms-${c%%:*}" ;;
      *) touch "$state/$1" ;;
    esac
    shift
  done
  shift
  ((policy_given)) || printf 'roles/owner\tuser:%s\n' "$approver" >"$state/policy"
  log="$fixture/case$case_no/gcloud.log"
  : >"$log"
  status=0
  out="$(PATH="$fixture/bin:$PATH" FAKE_LOG="$log" FAKE_STATE="$state" DOTFILES_ROLE_FILE="$role_file" \
    DEPLOY_APPROVAL_RETRY_SLEEP=0 bash "$script" --target-file "$file" --approver "$approver" "$@" 2>&1)" || status=$?
}
mutating='(add-iam-policy-binding|remove-iam-policy-binding|set-iam-policy|^iam service-accounts (create|delete|keys)|^iam roles (create|update|undelete|delete)|^builds (triggers (create|update|delete|run)|submit|approve)|^run jobs (update|deploy|execute)|^storage (cp|rm))'
called() { grep -qE -- "$1" "$log"; }
not_called() { ! grep -qE -- "$1" "$log"; }
out_has() { grep -qF -- "$1" <<<"$out"; }
inline() { printf '%s' "$log.inline-$1"; }

# 1. dry-run（すべて読める状態）: 変更系を呼ばず、作るものと承認できる主体を表示する
run_setup --
dry_out="$out"
check 'dry-run は成功する' test "$status" -eq 0
check 'dry-run は変更系の gcloud を呼ばない' not_called "$mutating"
check 'dry-run は dry-run と表示する' out_has 'dry-run（何も変更しません'
check 'dry-run は承認できる主体を表示する' out_has "user:$approver: roles/owner（--approver。承認してよい）"
check 'dry-run は止める理由がないと表示する' out_has '止める理由はない（--apply で下のとおり作る）'
for sa in "$sa_a" "$sa_b"; do
  check "dry-run は deploy SA $sa を作ると表示する" out_has "(dry-run) gcloud iam service-accounts create ${sa%%@*} --project $project"
done
check 'dry-run はカスタムロール deployJobImage を表示する' out_has "(dry-run) gcloud iam roles create deployJobImage --project $project"
check 'dry-run はカスタムロール deployImagePush を push に要る権限だけで表示する' grep -qE "^  \(dry-run\) gcloud iam roles create deployImagePush --project $project .* --permissions=artifactregistry.repositories.get,artifactregistry.repositories.downloadArtifacts,artifactregistry.repositories.uploadArtifacts,artifactregistry.tags.create,artifactregistry.tags.update --stage=GA\$" <<<"$out"
check 'dry-run は最後まで表示する' out_has '内容を確かめたら admin で同じ引数に --apply を足して実行する'
check 'dry-run は roles/artifactregistry.writer を使わない' bash -c '! grep -qF artifactregistry.writer <<<"$1"' _ "$out"
check 'dry-run は既定のロールとして writer を読まない' not_called '^iam roles describe roles/artifactregistry\.'
check 'dry-run はジョブへの付与を表示する' out_has "(dry-run) gcloud run jobs add-iam-policy-binding app-a-job-1 --region $region --project $project --member=serviceAccount:$sa_a --role=projects/$project/roles/deployJobImage"
check 'dry-run はインラインの手順を表示する' out_has '"gcr.io/cloud-builders/docker"'
check 'dry-run はトリガーを表示する' out_has "(dry-run) gcloud builds triggers create github --name=app-a --region=$region --project=$project"

# 2. --apply（何もない状態）: dry-run で表示したものと同じ引数で呼ぶ
run_setup binding-fail-once -- --apply
check '--apply は成功する' test "$status" -eq 0
check 'SA の鍵を作る呼び出しが無い' not_called 'keys create'
check '付与の失敗（SA の伝わり待ち）をやり直す' test "$(grep -c "app-a-job-1 .*deployJobImage" "$log")" -eq 2
normalize() { sed -E 's#=[^ ]*/inline-([a-z0-9-]+)\.json#=TMP/inline-\1.json#g'; }
sed -n 's/^  (dry-run) //p' <<<"$dry_out" | normalize >"$fixture/dry.txt"
sed -n 's/^  +   //p' <<<"$out" | normalize | awk '!seen[$0]++' >"$fixture/apply.txt"
check 'dry-run の表示に変更系のコマンドがある（ロール 3・SA 2・付与 10・トリガー 2）' test "$(wc -l <"$fixture/dry.txt")" -eq 17
check 'dry-run の表示と --apply の呼び出しが同じ' diff "$fixture/dry.txt" "$fixture/apply.txt"
# 偽の gcloud の記録は引数を空白でつないだもの。表示の引用符を外して比べる（引用符を含む引数は無い）
grep -E "$mutating" "$log" | normalize | awk '!seen[$0]++' >"$fixture/called.txt"
sed "s/^gcloud //; s/'//g" "$fixture/apply.txt" | grep -E "$mutating" >"$fixture/shown.txt" || true
check '--apply で呼んだ変更系は表示したものだけ' diff "$fixture/shown.txt" "$fixture/called.txt"

# 3. 対象が 2 つ: SA が対象ごと、トリガーの --service-account がその対象の SA、付与がその対象の資源だけ
check 'app-a のトリガーは app-a の SA で、承認つき' called "^builds triggers create github --name=app-a .*--tag-pattern=\\^deploy-app-a-.*--require-approval --service-account=projects/$project/serviceAccounts/$sa_a "
check 'app-b のトリガーは app-b の SA で、承認つき' called "^builds triggers create github --name=app-b .*--require-approval --service-account=projects/$project/serviceAccounts/$sa_b "
check 'トリガーは定義の repository を使う' called "^builds triggers create github --name=app-a .*--repository=projects/$project/locations/$region/connections/github-conn/repositories/example-app "
for job in app-a-job-1 app-a-job-2; do
  check "app-a の SA はジョブ $job に付く" called "^run jobs add-iam-policy-binding $job .*--member=serviceAccount:$sa_a --role=projects/$project/roles/deployJobImage"
  check "app-b の SA はジョブ $job に付かない" not_called "^run jobs add-iam-policy-binding $job .*--member=serviceAccount:$sa_b "
done
check 'app-b の SA はジョブ app-b-job に付く' called "^run jobs add-iam-policy-binding app-b-job .*--member=serviceAccount:$sa_b "
check 'app-a の SA はジョブ app-b-job に付かない' not_called "^run jobs add-iam-policy-binding app-b-job .*--member=serviceAccount:$sa_a "
check 'app-a の actAs は app-a の実行 SA だけ' test "$(grep -c "^iam service-accounts add-iam-policy-binding .*--member=serviceAccount:$sa_a " "$log")" -eq 1
check 'app-a の actAs の相手は runtime_sa' called "^iam service-accounts add-iam-policy-binding app-a-runner@$project.iam.gserviceaccount.com .*--member=serviceAccount:$sa_a --role=roles/iam.serviceAccountUser"
check 'app-b の actAs の相手は app-b の runtime_sa' called "^iam service-accounts add-iam-policy-binding app-b-runner@$project.iam.gserviceaccount.com .*--member=serviceAccount:$sa_b "
check 'app-a の push は app-a のイメージのリポジトリだけ' called "^artifacts repositories add-iam-policy-binding example-images --location $region .*--member=serviceAccount:$sa_a --role=projects/$project/roles/deployImagePush "
check 'app-b の push は app-b のイメージのリポジトリだけ' called "^artifacts repositories add-iam-policy-binding example-images-b --location $region .*--member=serviceAccount:$sa_b --role=projects/$project/roles/deployImagePush "
for sa in "$sa_a" "$sa_b"; do
  check "${sa%%@*} のリポジトリの付与は 1 回だけ" test "$(grep -c "^artifacts repositories add-iam-policy-binding .*--member=serviceAccount:$sa " "$log")" -eq 1
done
check 'カスタムロール deployImagePush は 1 回だけ作る' test "$(grep -c '^iam roles create deployImagePush ' "$log")" -eq 1
check 'roles/artifactregistry.writer を付けない' not_called '--role=roles/artifactregistry\.'
check 'app-a の設定ファイルは object 1 つの条件つき' called "^storage buckets add-iam-policy-binding gs://example-config-bucket .*--member=serviceAccount:$sa_a --role=projects/$project/roles/deployConfigObject --condition=expression=resource.name == \"projects/_/buckets/example-config-bucket/objects/app-a/config.toml\",title=deploy-config-app-a"
check 'config のない app-b にはバケットの付与がない' not_called "^storage buckets add-iam-policy-binding .*$sa_b"
check 'ログの書き込みは project に付ける' called "^projects add-iam-policy-binding $project --member=serviceAccount:$sa_b --role=roles/logging.logWriter "
check '付けない既定のロールを付けない' not_called '--role=roles/(owner|editor|viewer|run\.admin|run\.developer|cloudbuild\.|secretmanager\.)'

# 4. インラインの手順: docker build に --network が無い、run jobs update は --image だけ、ログは CLOUD_LOGGING_ONLY
for name in app-a app-b; do
  file="$(inline "$name")"
  check "$name のインラインの設定がある" test -s "$file"
  check "$name: docker build に --network が無い" python3 -c '
import json, sys
steps = json.load(open(sys.argv[1]))["steps"]
build = [s for s in steps if s["id"] == "build"][0]
assert build["args"][0] == "build" and not any(a.startswith("--network") for a in build["args"]), build
assert all("--network" not in " ".join(s["args"]) for s in steps)' "$file"
  check "$name: run jobs update は --image だけを変える" python3 -c '
import json, re, sys
steps = json.load(open(sys.argv[1]))["steps"]
updates = [" ".join(s["args"]) for s in steps if "run jobs update" in " ".join(s["args"])]
assert updates, steps
for line in updates:
    flags = sorted(set(re.findall(r"(--[a-z-]+)", line)))
    assert flags == ["--image", "--project", "--quiet", "--region"], flags
' "$file"
  check "$name: ログは CLOUD_LOGGING_ONLY" python3 -c '
import json, sys
assert json.load(open(sys.argv[1]))["options"]["logging"] == "CLOUD_LOGGING_ONLY"' "$file"
  check "$name: イメージの tag は COMMIT_SHA" grep -qF "/$name:\$COMMIT_SHA" "$file"
done
check 'app-a: ジョブを 1 つずつ更新する' test "$(grep -c '"id": "update-app-a-job-' "$(inline app-a)")" -eq 2
check 'app-a: 設定ファイルを置き直す' grep -qF '"gs://example-config-bucket/app-a/config.toml"' "$(inline app-a)"
check 'app-b: 設定ファイルの手順が無い' bash -c '! grep -q put-config "$1"' _ "$(inline app-b)"

# 5. 2 回目（すべてある）: 作り直さず、トリガーは定義にそろえる
run_setup "sa-$sa_a" "sa-$sa_b" role-deployJobImage role-deployImagePush role-deployConfigObject trigger-app-a trigger-app-b -- --apply
check '2 回目の --apply は成功する' test "$status" -eq 0
check '既にある SA・ロール・トリガーは作らない' not_called '^(iam service-accounts create|iam roles create|builds triggers create)'
check 'トリガーを定義にそろえる' called "^builds triggers update github app-a --region=$region .*--require-approval --service-account=projects/$project/serviceAccounts/$sa_a "
check 'カスタムロールの権限を定義にそろえる' called "^iam roles update deployJobImage --project $project .*--permissions=run.jobs.get,run.jobs.update,run.operations.get "
check 'push のカスタムロールの権限を定義にそろえる' called "^iam roles update deployImagePush --project $project .*--permissions=artifactregistry.repositories.get,artifactregistry.repositories.downloadArtifacts,artifactregistry.repositories.uploadArtifacts,artifactregistry.tags.create,artifactregistry.tags.update "

# 5b. filter が名前の似たトリガー（app-a-old）だけを返しても、ある扱いにしない
run_setup "sa-$sa_a" "sa-$sa_b" role-deployJobImage role-deployImagePush role-deployConfigObject trigger-partial -- --apply
check '似た名前だけなら --apply は成功する' test "$status" -eq 0
check '似た名前だけならトリガーを作る' called "^builds triggers create github --name=app-a "
check '似た名前のトリガーを update しない' not_called '^builds triggers update'

# 6. --approver 以外の承認できる主体: --apply は変更系を 1 つも呼ばずに 0 以外
compute_sa=123456789-compute@developer.gserviceaccount.com
for extra in "roles/editor,serviceAccount:$compute_sa" "roles/owner,user:someone@example.com" \
  "roles/cloudbuild.builds.approver,serviceAccount:other@$project.iam.gserviceaccount.com" \
  "roles/cloudbuild.builds.editor,group:ops@example.com"; do
  run_setup "policy=roles/owner,user:$approver" "policy=$extra" -- --apply
  check "${extra} がいると --apply は止まる" test "$status" -ne 0
  check "${extra} がいると変更系を呼ばない" not_called "$mutating"
  check "${extra} がいると理由を表示する" out_has "${extra#*,}: ${extra%%,*}  <- --approver 以外"
done
run_setup "policy=roles/owner,user:$approver" "policy=roles/editor,serviceAccount:$compute_sa" --
check '--approver 以外がいても dry-run は終わる' test "$status" -eq 0
check 'dry-run は --apply が止まると表示する' out_has '--approver 以外の主体がいるので、--apply は何も変えずに止まる'
run_setup "policy=roles/owner,user:$approver" "policy=projects/$project/roles/myApprover,user:x@example.com" \
  "customperms=myApprover:cloudbuild.builds.approve" -- --apply
check '承認の権限を持つカスタムロールの主体がいると --apply は止まる' test "$status" -ne 0
check '承認の権限を持つカスタムロールでも変更系を呼ばない' not_called "$mutating"
run_setup "policy=roles/owner,user:$approver" "policy=roles/run.viewer,serviceAccount:dev-infra-viewer@$project.iam.gserviceaccount.com" -- --apply
check '承認できないロールの主体は止める理由にならない' test "$status" -eq 0

# 7. 確かめられないもの: dry-run は終わり、--apply は変更系を呼ばずに止まる
for missing in policy-unreadable jobs-unreadable repo-unreadable bucket-unreadable roles-unreadable; do
  run_setup "$missing" --
  check "${missing}: dry-run は終わる" test "$status" -eq 0
  check "${missing}: dry-run は確かめられないと表示する" out_has '確かめられない: '
  run_setup "$missing" -- --apply
  check "${missing}: --apply は止まる" test "$status" -ne 0
  check "${missing}: --apply は変更系を呼ばない" not_called "$mutating"
done

# 8. 実行 SA が runtime_sa と違う・バケットが uniform でない: dry-run でも止まる
run_setup "jobsa=app-a-job-2:other-runner@$project.iam.gserviceaccount.com" --
check '実行 SA が runtime_sa と違えば止まる' test "$status" -ne 0
check '実行 SA が違えば理由を表示する' out_has 'ジョブ app-a-job-2 の実行 SA が runtime_sa と違います'
run_setup "jobsa=app-a-job-2:other-runner@$project.iam.gserviceaccount.com" -- --apply
check '実行 SA が違えば --apply は変更系を呼ばない' not_called "$mutating"
run_setup ubla-off -- --apply
check 'バケットが uniform bucket-level access でなければ止まる' test "$status" -ne 0
check 'バケットが uniform でなければ変更系を呼ばない' not_called "$mutating"

# 9. 既定のロールに付けない権限が入っている（Google がロールを広げた）: 付与せずに止める
for bad in iam.serviceAccountUser:iam.serviceAccounts.getAccessToken iam.serviceAccountUser:iam.serviceAccountKeys.create \
  logging.logWriter:artifactregistry.attachments.delete logging.logWriter:secretmanager.versions.access \
  logging.logWriter:storage.objects.get iam.serviceAccountUser:resourcemanager.projects.setIamPolicy; do
  run_setup "bad=$bad" -- --apply
  check "既定のロール ${bad%%:*} に ${bad#*:} があれば止まる" test "$status" -ne 0
  check "既定のロール ${bad%%:*} に ${bad#*:} があれば変更系を呼ばない" not_called "$mutating"
done

# 10. スクリプトの一覧に付けない権限・ロールを入れると、gcloud を呼ぶ前に止まる
mutate_script() {  # mutate_script <名前> <sed の式>: 一覧を書き換えた写しを作る
  sed "$2" "$setup" >"$fixture/$1.sh"
  printf '%s' "$fixture/$1.sh"
}
for perm in iam.serviceAccountKeys.create iam.serviceAccounts.getAccessToken iam.serviceAccounts.signBlob \
  iam.serviceAccounts.signJwt iam.serviceAccounts.implicitDelegation secretmanager.versions.access secretmanager.secrets.update \
  billing.accounts.get run.jobs.create run.jobs.run run.jobs.runWithOverrides run.jobs.delete cloudscheduler.jobs.pause \
  cloudbuild.builds.approve cloudbuild.builds.create storage.objects.get storage.objects.list storage.objects.delete \
  resourcemanager.projects.setIamPolicy iam.roles.create; do
  copy="$(mutate_script "perm-$perm" "s#^job_role_permissions=(run.jobs.get run.jobs.update run.operations.get)\$#job_role_permissions=(run.jobs.get run.jobs.update run.operations.get $perm)#")"
  grep -q "run.operations.get $perm)" "$copy" || ng "写しに $perm を入れられなかった"
  run_setup "script=$copy" --
  check "deployJobImage に $perm があれば止まる" test "$status" -ne 0
  check "deployJobImage に $perm があれば gcloud を呼ばない" test ! -s "$log"
done
for perm in artifactregistry.attachments.delete artifactregistry.repositories.delete artifactregistry.tags.delete \
  artifactregistry.repositories.setIamPolicy storage.objects.delete storage.objects.get; do
  copy="$(mutate_script "iperm-$perm" "s#^  artifactregistry.repositories.uploadArtifacts artifactregistry.tags.create artifactregistry.tags.update)\$#  artifactregistry.repositories.uploadArtifacts artifactregistry.tags.create artifactregistry.tags.update $perm)#")"
  grep -q "artifactregistry.tags.update $perm)" "$copy" || ng "写しに $perm を入れられなかった"
  run_setup "script=$copy" --
  check "deployImagePush に $perm があれば止まる" test "$status" -ne 0
  check "deployImagePush に $perm があれば gcloud を呼ばない" test ! -s "$log"
done
for perm in storage.objects.get storage.objects.list run.jobs.run secretmanager.versions.access; do
  copy="$(mutate_script "cperm-$perm" "s#^config_role_permissions=(storage.objects.create storage.objects.delete)\$#config_role_permissions=(storage.objects.create storage.objects.delete $perm)#")"
  grep -q "storage.objects.delete $perm)" "$copy" || ng "写しに $perm を入れられなかった"
  run_setup "script=$copy" --
  check "deployConfigObject に $perm があれば止まる" test "$status" -ne 0
  check "deployConfigObject に $perm があれば gcloud を呼ばない" test ! -s "$log"
done
for role in roles/owner roles/editor roles/viewer roles/run.admin roles/run.developer roles/cloudbuild.builds.editor \
  roles/secretmanager.secretAccessor projects/other/roles/wide; do
  copy="$(mutate_script "role-${role//\//-}" "s#^predefined_roles=(\"\$actas_role\" \"\$log_role\")\$#predefined_roles=(\"\$actas_role\" \"\$log_role\" $role)#")"
  grep -qF "\"\$log_role\" $role)" "$copy" || ng "写しに $role を入れられなかった"
  run_setup "script=$copy" --
  check "付けるロールに $role があれば止まる" test "$status" -ne 0
  check "付けるロールに $role があれば gcloud を呼ばない" test ! -s "$log"
done

# 11. 定義ファイルの形が違えば、gcloud を呼ばずに止まる
bad_file() {  # bad_file <名前> <sed の式>: fixture を書き換えた写し
  sed "$2" "$targets" >"$fixture/$1.toml"
  printf '%s' "$fixture/$1.toml"
}
for spec in 'long-name|s#^name = "app-a"#name = "app-a-very-long-name"#' \
  'upper-name|s#^name = "app-a"#name = "App-A"#' \
  'dup-name|s#^name = "app-b"#name = "app-a"#' \
  'unknown-key|s#^dockerfile = "docker/app-b.Dockerfile"#dockerfile = "docker/app-b.Dockerfile"\nargs = ["x"]#' \
  'other-project-image|s#^image = "asia-northeast1-docker.pkg.dev/first-impression-490413/example-images/app-a"#image = "asia-northeast1-docker.pkg.dev/other/example-images/app-a"#' \
  'image-with-tag|s#/app-a"$#/app-a:latest"#' \
  'dotdot|s#^dockerfile = "docker/app-a.Dockerfile"#dockerfile = "../app-a.Dockerfile"#' \
  'config-half|s#^config_dest = .*##' \
  'config-wildcard|s#^config_dest = .*#config_dest = "gs://example-config-bucket/app-a/*"#' \
  'no-anchor|s#^tag_pattern = "^deploy-app-a-#tag_pattern = "deploy-app-a-#' \
  'empty-jobs|s#^jobs = \["app-b-job"\]#jobs = []#' \
  'other-repository|s#^repository = "projects/first-impression-490413/locations/asia-northeast1/connections/github-conn/repositories/example-app"$#repository = "projects/other/locations/asia-northeast1/connections/c/repositories/r"#'; do
  name="${spec%%|*}"
  copy="$(bad_file "$name" "${spec#*|}")"
  cmp -s "$copy" "$targets" && ng "定義ファイルの写し $name を書き換えられなかった"
  run_setup "file=$copy" --
  check "定義ファイル ${name}: 止まる" test "$status" -ne 0
  check "定義ファイル ${name}: gcloud を呼ばない" test ! -s "$log"
done

# 12. dev: dry-run は動き、--apply は gcloud を呼ばずに 0 以外で終わる。引数の不足
run_setup role=dev --
check 'dev の dry-run は成功する' test "$status" -eq 0
check 'dev の dry-run は変更系の gcloud を呼ばない' not_called "$mutating"
run_setup role=dev -- --apply
check 'dev の --apply は止まる' test "$status" -ne 0
check 'dev の --apply は gcloud を呼ばない' test ! -s "$log"
check 'dev の --apply は admin で実行するよう表示する' out_has 'dev ディストリでは --apply しません'
status=0
PATH="$fixture/bin:$PATH" FAKE_LOG="$fixture/noargs.log" FAKE_STATE="$fixture" bash "$setup" --target-file "$targets" >/dev/null 2>&1 || status=$?
check '--approver が無ければ止まる' test "$status" -ne 0
status=0
PATH="$fixture/bin:$PATH" FAKE_LOG="$fixture/noargs.log" FAKE_STATE="$fixture" bash "$setup" --target-file "$targets" \
  --approver "prod-deployer-x@$project.iam.gserviceaccount.com" >/dev/null 2>&1 || status=$?
check '--approver が service account なら止まる' test "$status" -ne 0
check '引数の不足では gcloud を呼ばない' test ! -s "$fixture/noargs.log"

bash -n "$setup" || ng 'setup-deploy-approval-gcp.sh の構文'
exit "$failures"
