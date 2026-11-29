#!/usr/bin/env bash
# wsl/admin/bootstrap-infra-approval-gcp.sh（承認つきの infra の変更の最初の 1 回）を偽の gcloud で検証する。
# dry-run は変更系の gcloud を呼ばず、--apply は表示したものと同じ引数で呼ぶこと、dev では --apply が gcloud を呼ぶ前に止まること、
# 承認できる主体の事前の検査で止まること、Compute Engine の既定の SA の roles/editor を外すこと、
# トリガーの承認・実行 SA とインラインの手順（固定の dotfiles の SHA の確認・不変条件の検査）を確かめる。
set -euo pipefail
# git の hook（pre-commit の make check）の中では GIT_DIR・GIT_INDEX_FILE などが本物の repo を指す。
# そのままだと下の一時の repo への git 操作が本物の repo に効くので外す。
unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE GIT_PREFIX GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

# スクリプトを一時の git repo に写す（--dotfiles-sha の既定と origin/main の確認を、このリポジトリの状態に依らずに試す）
repo="$fixture/dotfiles"
mkdir -p "$repo/wsl/admin"
cp "$repository_root/wsl/admin/bootstrap-infra-approval-gcp.sh" "$repository_root/wsl/admin/check-infra-invariants-gcp.sh" \
  "$repository_root/wsl/admin/setup-dev-infra-viewer-gcp.sh" "$repo/wsl/admin/"
git -C "$repo" init -q
git -C "$repo" -c user.name=test -c user.email=test@example.com add -A
git -C "$repo" -c user.name=test -c user.email=test@example.com commit -q -m test
git -C "$repo" update-ref refs/remotes/origin/main HEAD
sha="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m unpushed
unpushed_sha="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" checkout -q "$sha"
bootstrap="$repo/wsl/admin/bootstrap-infra-approval-gcp.sh"

project=first-impression-490413
region=asia-northeast1
number=111111111111
approver=owner@example.com
repository_name=projects/$project/locations/$region/connections/github-conn/repositories/example-infra
infra_sa=prod-infra@$project.iam.gserviceaccount.com
planner_sa=infra-planner@$project.iam.gserviceaccount.com
compute_sa=$number-compute@developer.gserviceaccount.com

# 偽の gcloud: 呼ばれた引数を $FAKE_LOG に記録し、$FAKE_STATE のファイルで答える。
# remove-iam-policy-binding は policy から行を消す（最後の不変条件の検査が、外した後の状態を読む）。
mkdir -p "$fixture/bin"
cat >"$fixture/bin/gcloud" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_LOG"
has() { [[ -e "$FAKE_STATE/$1" ]]; }
arg_value() { local a; for a in "${@:2}"; do [[ "$a" == "$1="* ]] && { printf '%s' "${a#"$1"=}"; return; }; done; }
case "$1 $2 $3" in
  "config get-value account") cat "$FAKE_STATE/account" 2>/dev/null; exit 0 ;;
  "projects describe "*) has number-unreadable && exit 1; echo 111111111111; exit 0 ;;
  "projects get-iam-policy "*) has policy-unreadable && exit 1; cat "$FAKE_STATE/policy"; exit 0 ;;
  "projects remove-iam-policy-binding "*)
    member="$(arg_value --member "$@")"; role="$(arg_value --role "$@")"
    grep -vxF -- "$role	$member" "$FAKE_STATE/policy" >"$FAKE_STATE/policy.new" || true
    mv "$FAKE_STATE/policy.new" "$FAKE_STATE/policy"; exit 0 ;;
  "iam roles describe")
    if [[ "$4" == roles/* ]]; then
      case "$4" in
        roles/owner|roles/editor|roles/cloudbuild.builds.approver) printf 'cloudbuild.builds.approve\niam.serviceAccounts.actAs\n' ;;
        *) printf 'logging.logEntries.create\n' ;;
      esac
      exit 0
    fi
    [[ "$4" == devInfraViewer ]] && ! has no-viewer-role && { echo resourcemanager.projects.get; exit 0; }
    exit 1 ;;
  "iam service-accounts describe") has "sa-$4" && { echo "$4"; exit 0; }; exit 1 ;;
  "iam service-accounts list") printf 'prod-infra@first-impression-490413.iam.gserviceaccount.com\n'; exit 0 ;;
  "iam service-accounts get-iam-policy") exit 0 ;;
  "builds connections list") cat "$FAKE_STATE/connections" 2>/dev/null; exit 0 ;;
  "builds repositories list")
    prev=""; conn=""; for a in "$@"; do [[ "$prev" == --connection ]] && conn="$a"; prev="$a"; done
    cat "$FAKE_STATE/repos-$conn" 2>/dev/null
    exit 0 ;;
  "builds repositories describe") has repo-unreadable && exit 1; echo "$4"; exit 0 ;;
  "builds triggers list")
    if [[ "$*" == *--format=json* ]]; then
      has triggers-empty && { echo '[]'; exit 0; }
      cat "$FAKE_STATE/triggers.json"; exit 0
    fi
    name="$(arg_value --filter "$@")"; name="${name#name=}"
    has "trigger-$name" && echo "$name"
    exit 0 ;;
  "builds triggers create"|"builds triggers update")
    name="$(arg_value --name "$@")"
    [[ -n "$name" ]] || name="$5"
    cp "$(arg_value --inline-config "$@")" "$FAKE_LOG.inline-$name"
    exit 0 ;;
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

good_triggers='[
 {"name": "infra-apply", "serviceAccount": "projects/'$project'/serviceAccounts/'$infra_sa'", "approvalConfig": {"approvalRequired": true}},
 {"name": "infra-plan", "serviceAccount": "projects/'$project'/serviceAccounts/'$planner_sa'"}
]'

case_no=0
# run_bootstrap [script=<path>] [role=dev] [policy=<role>,<member>] [account=<a>] [repos=<conn>:<name>] [noargs] [<状態>] -- <引数...>
#   既定の IAM ポリシーは「--approver が roles/owner、Compute Engine の既定の SA が roles/editor」。
#   noargs でなければ --approver と --repository を渡す。
run_bootstrap() {
  case_no=$((case_no + 1))
  state="$fixture/case$case_no/state"
  local role_file="$fixture/case$case_no/role" pass_args=1 p
  mkdir -p "$state"
  printf 'roles/owner\tuser:%s\nroles/editor\tserviceAccount:%s\n' "$approver" "$compute_sa" >"$state/policy"
  printf '%s\n' "$good_triggers" >"$state/triggers.json"
  while (($#)) && [[ "$1" != -- ]]; do
    case "$1" in
      role=dev) printf 'dev\n' >"$role_file" ;;
      policy=*) p="${1#policy=}"; printf '%s\t%s\n' "${p%%,*}" "${p#*,}" >>"$state/policy" ;;
      nocompute) printf 'roles/owner\tuser:%s\n' "$approver" >"$state/policy" ;;
      account=*) printf '%s\n' "${1#account=}" >"$state/account" ;;
      repos=*) p="${1#repos=}"; grep -qxF -- "${p%%:*}" "$state/connections" 2>/dev/null || printf 'projects/%s/locations/%s/connections/%s\n' "$project" "$region" "${p%%:*}" >>"$state/connections"
        printf '%s\n' "projects/$project/locations/$region/connections/${p%%:*}/repositories/${p#*:}" >>"$state/repos-${p%%:*}" ;;
      noargs) pass_args=0 ;;
      *) touch "$state/$1" ;;
    esac
    shift
  done
  shift
  local args=()
  ((pass_args)) && args=(--approver "$approver" --repository "$repository_name")
  log="$fixture/case$case_no/gcloud.log"
  : >"$log"
  status=0
  out="$(PATH="$fixture/bin:$PATH" FAKE_LOG="$log" FAKE_STATE="$state" DOTFILES_ROLE_FILE="$role_file" \
    BOOTSTRAP_RETRY_SLEEP=0 bash "$bootstrap" "${args[@]}" "$@" 2>&1)" || status=$?
}
mutating='(add-iam-policy-binding|remove-iam-policy-binding|set-iam-policy|^services (enable|disable)|^iam service-accounts (create|delete|keys)|^iam roles (create|update|undelete|delete)|^builds (triggers (create|update|delete|run)|submit|approve))'
called() { grep -qE -- "$1" "$log"; }
not_called() { ! grep -qE -- "$1" "$log"; }
out_has() { grep -qF -- "$1" <<<"$out"; }
inline() { printf '%s' "$log.inline-$1"; }

# 1. dry-run（何もない状態）: 変更系を呼ばず、作るものをすべて表示する
run_bootstrap --
dry_out="$out"
check 'dry-run は成功する' test "$status" -eq 0
check 'dry-run は変更系の gcloud を呼ばない' not_called "$mutating"
check 'dry-run は dry-run と表示する' out_has 'dry-run（何も変更しません'
check 'dry-run は固定の dotfiles の SHA を表示する' out_has "dotfiles: https://github.com/taguch1s/dotfiles.git @ $sha"
check 'dry-run は事前の検査の結果を表示する' out_has "bootstrap が外す: serviceAccount:$compute_sa: roles/editor"
check 'dry-run は止める理由がないと表示する' out_has '止める理由はない（--apply で下のとおり作る）'
check 'dry-run は API の有効化を表示する' out_has "(dry-run) gcloud services enable cloudbuild.googleapis.com cloudresourcemanager.googleapis.com iam.googleapis.com --project $project"
check 'dry-run は prod-infra の owner を表示する' out_has "(dry-run) gcloud projects add-iam-policy-binding $project --member=serviceAccount:$infra_sa --role=roles/owner"
check 'dry-run は Compute Engine の既定の SA の roles/editor を外すと表示する' out_has "(dry-run) gcloud projects remove-iam-policy-binding $project --member=serviceAccount:$compute_sa --role=roles/editor"
check 'dry-run は infra-planner に devInfraViewer を付けると表示する' out_has "--member=serviceAccount:$planner_sa --role=projects/$project/roles/devInfraViewer"
check 'dry-run は infra-planner にログの書き込みを付けると表示する' out_has "--member=serviceAccount:$planner_sa --role=roles/logging.logWriter"
check 'dry-run はインラインの手順を表示する' out_has '"id": "fetch-dotfiles"'
check 'dry-run は最後の検査のコマンドを表示する' out_has "(dry-run) bash $repo/wsl/admin/check-infra-invariants-gcp.sh --approver $approver --project $project --region $region"
check 'dry-run は最後まで表示する' out_has '内容を確かめたら admin で同じ引数に --apply を足して実行する'

# 2. --apply（何もない状態）: dry-run で表示したものと同じ引数で呼び、最後に不変条件を検査する
run_bootstrap -- --apply
check '--apply は成功する' test "$status" -eq 0
check 'SA の鍵を作る呼び出しが無い' not_called 'keys create'
normalize() { sed -E 's#=[^ ]*/inline-([a-z0-9-]+)\.json#=TMP/inline-\1.json#g'; }
sed -n 's/^  (dry-run) gcloud //p' <<<"$dry_out" | normalize >"$fixture/dry.txt"
sed -n 's/^  +   gcloud //p' <<<"$out" | normalize >"$fixture/apply.txt"
# API 1・SA 2・prod-infra 1・infra-planner 10（dev-infra-viewer の 9 + logWriter）・roles/editor を外す 1・トリガー 2
check 'dry-run の表示に変更系のコマンドが 17 ある' test "$(wc -l <"$fixture/dry.txt")" -eq 17
check 'dry-run の表示と --apply の呼び出しが同じ' diff "$fixture/dry.txt" "$fixture/apply.txt"
grep -E "$mutating" "$log" | normalize >"$fixture/called.txt"
sed "s/'//g" "$fixture/apply.txt" >"$fixture/shown.txt"
check '--apply で呼んだ変更系は表示したものだけ' diff "$fixture/shown.txt" "$fixture/called.txt"
check '--apply は Compute Engine の既定の SA の roles/editor を外す' called "^projects remove-iam-policy-binding $project --member=serviceAccount:$compute_sa --role=roles/editor "
check '--apply は最後に不変条件を検査する（トリガーを読む）' bash -c 'tail -n 20 "$1" | grep -q "^builds triggers list --region $2 --project $3 --format=json"' _ "$log" "$region" "$project"
check '--apply は最後の検査の結果を表示する' out_has 'infra-apply: 承認つき'

# 3. トリガー: infra-apply は承認つきで prod-infra、infra-plan は承認なしで infra-planner
check 'infra-apply は承認つきで prod-infra' called "^builds triggers create github --name=infra-apply .*--tag-pattern=\\^infra-\\[0-9\\]\\{8\\}-\\[0-9\\]\\{4\\}\\$ .*--require-approval --service-account=projects/$project/serviceAccounts/$infra_sa "
check 'infra-plan は承認なしで infra-planner' called "^builds triggers create github --name=infra-plan .*--no-require-approval --service-account=projects/$project/serviceAccounts/$planner_sa "
check 'infra-plan に --require-approval が無い' bash -c '! grep "^builds triggers create github --name=infra-plan " "$1" | grep -qE " --require-approval( |$)"' _ "$log"
check 'トリガーは --repository を使う' called "^builds triggers create github --name=infra-apply .*--repository=$repository_name "

# 4. インラインの手順
for name in infra-plan infra-apply; do
  file="$(inline "$name")"
  check "$name のインラインの設定がある" test -s "$file"
  check "$name: dotfiles を固定の SHA で取り、SHA を確かめる" python3 -c '
import json, sys
steps = json.load(open(sys.argv[1]))["steps"]
fetch = steps[0]
assert fetch["id"] == "fetch-dotfiles", fetch
script = fetch["args"][1]
sha = sys.argv[2]
assert f"fetch -q --depth=1 https://github.com/taguch1s/dotfiles.git {sha}" in script, script
assert f"test \"$$(git -C /dotfiles rev-parse HEAD)\" = {sha}" in script, script
assert script.startswith("set -euo pipefail;"), script' "$file" "$sha"
  check "$name: 最後に不変条件を、固定の SHA を取り直して検査する（共有の volume の中身を使わない）" python3 -c '
import json, sys
steps = json.load(open(sys.argv[1]))["steps"]
last = steps[-1]
script = last["args"][1]
sha = sys.argv[2]
assert f"git -C /tmp/dotfiles-check fetch -q --depth=1 https://github.com/taguch1s/dotfiles.git {sha}" in script, script
assert f"test \"$$(git -C /tmp/dotfiles-check rev-parse HEAD)\" = {sha}; bash /tmp/dotfiles-check/wsl/admin/check-infra-invariants-gcp.sh --approver owner@example.com --project first-impression-490413 --region asia-northeast1" in script, script
assert "bash /dotfiles/wsl/admin/check-infra-invariants-gcp.sh" not in script, script
# 共有の HOME・/workspace・git の hook を使わない
assert "cd /; export HOME=$$(mktemp -d) CLOUDSDK_CONFIG=$$(mktemp -d) GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1; unset DOTFILES_DIR; rm -rf /tmp/dotfiles-check;" in script, script
assert "git -C /tmp/dotfiles-check -c core.hooksPath=/dev/null checkout -q FETCH_HEAD; git -C /tmp/dotfiles-check diff --quiet HEAD;" in script, script
assert "--before-bootstrap" not in script, script' "$file" "$sha"
  check "$name: plan は infra スクリプトの dry-run" python3 -c '
import json, sys
steps = {s["id"]: s for s in json.load(open(sys.argv[1]))["steps"]}
assert steps["plan"]["args"][1].endswith("bash deploy/infra/apply.sh"), steps["plan"]
for s in list(steps.values())[1:]:
    assert s["name"] == "gcr.io/google.com/cloudsdktool/cloud-sdk:slim", s
    assert "export PATH=/usr/lib/google-cloud-sdk/platform/bundledpythonunix/bin:$$PATH" in s["args"][1], s
    assert "DOTFILES_DIR=/dotfiles" in s["env"] and "GCP_PROJECT=first-impression-490413" in s["env"], s
    if s["id"] != "invariants":
        assert {"name": "dotfiles", "path": "/dotfiles"} in s["volumes"], s' "$file"
  check "$name: ログは CLOUD_LOGGING_ONLY" python3 -c '
import json, sys
assert json.load(open(sys.argv[1]))["options"]["logging"] == "CLOUD_LOGGING_ONLY"' "$file"
done
check 'infra-apply の手順は fetch・plan・apply-invariants（apply が失敗しても検査し、apply の失敗も返す）' python3 -c '
import json, sys
steps = json.load(open(sys.argv[1]))["steps"]
assert [s["id"] for s in steps] == ["fetch-dotfiles", "plan", "apply-invariants"], steps
script = steps[2]["args"][1]
assert "rc=0; bash deploy/infra/apply.sh --apply || rc=$$?; cd /; export HOME=" in script, script
assert script.endswith("; test $$rc = 0"), script
assert not any(s.get("allowFailure") for s in steps), steps' "$(inline infra-apply)"
check 'infra-plan の手順に --apply が無く、検査の手順は共有の volume を持たない' python3 -c '
import json, sys
steps = json.load(open(sys.argv[1]))["steps"]
assert [s["id"] for s in steps] == ["fetch-dotfiles", "plan", "invariants"], steps
assert all("--apply" not in s["args"][1] for s in steps), steps
assert "volumes" not in steps[2], steps[2]' "$(inline infra-plan)"

# 5. 2 回目（すべてある・roles/editor は外れている）: 作り直さず、トリガーは定義にそろえる
run_bootstrap nocompute "sa-$infra_sa" "sa-$planner_sa" trigger-infra-plan trigger-infra-apply -- --apply
check '2 回目の --apply は成功する' test "$status" -eq 0
check '既にある SA・トリガーは作らない' not_called '^(iam service-accounts create|builds triggers create)'
check 'roles/editor が無ければ外さない' not_called 'remove-iam-policy-binding'
check 'infra-apply を定義にそろえる（承認つき）' called "^builds triggers update github infra-apply .*--require-approval --service-account=projects/$project/serviceAccounts/$infra_sa "
check 'infra-plan を定義にそろえる（update でも承認を外す）' called "^builds triggers update github infra-plan .*--no-require-approval --service-account=projects/$project/serviceAccounts/$planner_sa "

# 6. --approver・prod-infra・Compute Engine の既定の SA の roles/editor 以外に承認できる主体: --apply は変更系を呼ばずに止まる
for extra in "roles/owner,user:someone@example.com" "roles/cloudbuild.builds.approver,group:ops@example.com" \
  "roles/editor,serviceAccount:other@$project.iam.gserviceaccount.com" "roles/owner,serviceAccount:$compute_sa" \
  "roles/editor,serviceAccount:service-999@gcp-sa-cloudbuild.iam.gserviceaccount.com"; do
  run_bootstrap "policy=$extra" -- --apply
  check "${extra} がいると --apply は止まる" test "$status" -ne 0
  check "${extra} がいると変更系を呼ばない" not_called "$mutating"
  check "${extra} がいると理由を表示する" out_has "違反: project: "
done
run_bootstrap "policy=roles/owner,user:someone@example.com" --
check '承認できる主体がほかにいても dry-run は終わる' test "$status" -eq 0
check 'dry-run は --apply が止まると表示する' out_has '--apply は何も変えずに止まる'

# 7. 確かめられないもの: dry-run は終わり、--apply は変更系を呼ばずに止まる
for missing in policy-unreadable number-unreadable repo-unreadable no-viewer-role; do
  run_bootstrap "$missing" --
  check "${missing}: dry-run は終わる" test "$status" -eq 0
  check "${missing}: dry-run は確かめられないと表示する" out_has '確かめられない: '
  run_bootstrap "$missing" -- --apply
  check "${missing}: --apply は止まる" test "$status" -ne 0
  check "${missing}: --apply は変更系を呼ばない" not_called "$mutating"
done

# 8. 最後の不変条件の検査が通らなければ --apply は失敗する
run_bootstrap triggers-empty -- --apply
check '最後の検査で違反があれば --apply は失敗する' test "$status" -ne 0
check '最後の検査の失敗を表示する' out_has '最後の不変条件の検査が 0 で終わりませんでした'

# 9. dev: dry-run は動き、--apply は gcloud を呼ばずに 0 以外で終わる
run_bootstrap role=dev --
check 'dev の dry-run は成功する' test "$status" -eq 0
check 'dev の dry-run は変更系の gcloud を呼ばない' not_called "$mutating"
run_bootstrap role=dev -- --apply
check 'dev の --apply は止まる' test "$status" -ne 0
check 'dev の --apply は gcloud を呼ばない' test ! -s "$log"
check 'dev の --apply は admin で実行するよう表示する' out_has 'dev ディストリでは --apply しません'

# 10. 引数の既定と確かめ
run_bootstrap noargs account=$approver repos=github-conn:example-infra --
check '--approver と --repository を省くと、account と 1 つだけの repository 資源を使う' test "$status" -eq 0
check '省いた --approver は gcloud config の account' out_has "承認してよい主体（--approver）: user:$approver"
check '省いた --repository は接続の repository 資源' out_has "対象リポジトリ（--repository）: $repository_name"
run_bootstrap noargs account=$approver repos=github-conn:example-infra repos=github-conn:other -- --apply
check 'repository 資源が 2 つなら止まる' test "$status" -ne 0
check 'repository 資源が 2 つなら一覧を表示する' out_has "projects/$project/locations/$region/connections/github-conn/repositories/other"
check 'repository 資源が 2 つなら変更系を呼ばない' not_called "$mutating"
run_bootstrap noargs account=$approver -- --apply
check 'repository 資源が無ければ止まる' test "$status" -ne 0
run_bootstrap noargs account=$infra_sa -- --repository "$repository_name"
check 'gcloud の account が service account なら止まる' test "$status" -ne 0
run_bootstrap -- --approver "$planner_sa"
check '--approver が service account なら止まる' test "$status" -ne 0
run_bootstrap -- --repository "projects/other/locations/$region/connections/c/repositories/r" --apply
check 'ほかの project の repository 資源なら止まる' test "$status" -ne 0
check 'ほかの project の repository 資源なら変更系を呼ばない' not_called "$mutating"
run_bootstrap -- --infra-script ../evil.sh
check '--infra-script が外を指せば止まる' test "$status" -ne 0
run_bootstrap -- --dotfiles-sha abc
check '--dotfiles-sha が 40 桁でなければ止まる' test "$status" -ne 0
run_bootstrap -- --dotfiles-sha "$unpushed_sha"
check 'origin/main に無い SHA でも dry-run は終わる' test "$status" -eq 0
check 'origin/main に無い SHA なら dry-run が表示する' out_has '（origin/main に含まれない。--apply では止まる）'
run_bootstrap -- --dotfiles-sha "$unpushed_sha" --apply
check 'origin/main に無い SHA なら --apply は止まる' test "$status" -ne 0
check 'origin/main に無い SHA なら gcloud を呼ばない' test ! -s "$log"

bash -n "$bootstrap" || ng 'bootstrap-infra-approval-gcp.sh の構文'
exit "$failures"
