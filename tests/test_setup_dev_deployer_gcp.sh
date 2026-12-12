#!/usr/bin/env bash
# wsl/admin/setup-dev-deployer-gcp.sh（dev から deploy する SA）を偽の gcloud で検証する。
# dry-run は変更系の gcloud を呼ばず、--apply は表示したものと同じ引数で呼ぶこと、
# 付けない権限・ロールが一覧や既定のロールに入ると止まること、dev では --apply を拒否することを確かめる。
set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
setup="$repository_root/wsl/admin/setup-dev-deployer-gcp.sh"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

# 偽の gcloud: 呼ばれた引数を 1 行ずつ $FAKE_LOG に記録する。$FAKE_STATE/<名前> で状態を変える。
mkdir -p "$fixture/bin"
cat >"$fixture/bin/gcloud" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_LOG"
has() { [[ -e "$FAKE_STATE/$1" ]]; }
case "$1 $2" in
  "iam roles")
    if [[ "$3" == describe ]]; then
      if [[ "$4" == roles/* ]]; then
        has roles-unreadable && exit 1
        service="${4#roles/}"; service="${service%%.*}"
        if [[ "$4" == roles/iam.serviceAccountUser ]]; then
          printf 'iam.serviceAccounts.get\niam.serviceAccounts.list\niam.serviceAccounts.actAs\n'
        else
          printf '%s.things.get\n%s.things.list\n' "$service" "$service"
        fi
        has "bad-${4#roles/}" && cat "$FAKE_STATE/bad-${4#roles/}"
        exit 0
      fi
      has "role-$4" && { echo False; exit 0; }
      echo 'NOT_FOUND' >&2; exit 1
    fi
    exit 0 ;;
  "iam service-accounts")
    case "$3" in
      describe)
        id="${4%%@*}"
        if [[ "$id" == dev-deployer ]]; then has sa && { echo "$4"; exit 0; }; exit 1; fi
        has "missing-$id" && exit 1
        echo "$4"; exit 0 ;;
      keys)
        if [[ "$4" == list ]]; then has keys-unreadable && exit 1; has active-key && printf 'abc\t\n'; has disabled-key && printf 'def\tTrue\n'; exit 0; fi
        printf '{"type": "service_account"}\n' >"$5"; exit 0 ;;
    esac
    exit 0 ;;
  "storage buckets")
    if [[ "$3" == describe ]]; then
      has bucket-unreadable && exit 1
      has bucket-not-uniform && { echo False; exit 0; }
      echo True; exit 0
    fi
    exit 0 ;;
  "builds get-default-service-account")
    if has default-builder; then echo "projects/p/serviceAccounts/mlbot-builder@first-impression-490413.iam.gserviceaccount.com"
    else echo "projects/p/serviceAccounts/123-compute@developer.gserviceaccount.com"; fi
    exit 0 ;;
  "projects get-iam-policy")
    has policy-unreadable && exit 1
    cat "$FAKE_STATE/bound" 2>/dev/null; exit 0 ;;
  "projects add-iam-policy-binding")
    if [[ -e "$FAKE_STATE/binding-fail-once" ]]; then rm "$FAKE_STATE/binding-fail-once"; echo 'SA does not exist' >&2; exit 1; fi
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

case_no=0
# run_setup [script=<path>] [role=dev] <状態...> -- <引数...>: 新しい HOME・状態で実行し、$out・$log・$status・$home を残す。
run_setup() {
  case_no=$((case_no + 1))
  home="$fixture/case$case_no/home"
  local state="$fixture/case$case_no/state" script="$setup" role_file="$fixture/case$case_no/role"
  mkdir -p "$home" "$state"
  while (($#)) && [[ "$1" != -- ]]; do
    case "$1" in
      script=*) script="${1#script=}" ;;
      role=dev) printf 'dev\n' >"$role_file" ;;
      bound=*,*) local b="${1#bound=}"; printf '%s\t%s\n' "${b%%,*}" "${b#*,}" >>"$state/bound" ;;
      bound=*) printf '%s\tserviceAccount:%s\n' "${1#bound=}" "$sa" >>"$state/bound" ;;
      bad=*) printf '%s\n' "${1#bad=*:}" >>"$state/bad-$(cut -d: -f1 <<<"${1#bad=}")" ;;
      *) touch "$state/$1" ;;
    esac
    shift
  done
  shift
  log="$fixture/case$case_no/gcloud.log"
  : >"$log"
  status=0
  out="$(HOME="$home" PATH="$fixture/bin:$PATH" FAKE_LOG="$log" FAKE_STATE="$state" \
    DOTFILES_ROLE_FILE="$role_file" DEV_INFRA_SETUP_RETRY_SLEEP=0 bash "$script" "$@" 2>&1)" || status=$?
}
mutating='^(services enable|iam service-accounts (create|delete|add-iam-policy-binding|keys create|keys delete|keys disable)|iam roles (create|update|undelete|delete)|projects (add|remove)-iam-policy-binding|projects set-iam-policy|storage buckets add-iam-policy-binding|artifacts repositories (add|remove)-iam-policy-binding)'
called() { grep -qE -- "$1" "$log"; }
not_called() { ! grep -qE -- "$1" "$log"; }
out_has() { grep -qF -- "$1" <<<"$out"; }

project=first-impression-490413
sa=dev-deployer@$project.iam.gserviceaccount.com
member=serviceAccount:$sa
roles=(roles/run.developer roles/cloudscheduler.admin roles/cloudbuild.builds.editor roles/logging.viewer
  roles/serviceusage.serviceUsageConsumer "projects/$project/roles/devDeployer")
ar_binding="artifacts repositories add-iam-policy-binding mlbot --location asia-northeast1 --project $project --member=$member --role=roles/artifactregistry.reader --format=none"
config_condition='--condition=expression=resource.name == "projects/_/buckets/mlbot-data-first-impression-490413/objects/nursery/live/nursery.toml",title=dev-deployer-config'

# 1. dry-run: 変更系を呼ばず、SA・ロール・actAs・バケットの付与・鍵の場所・外す付与を表示する
run_setup bound=roles/run.developer bound=roles/storage.objectViewer "bound=roles/editor,deleted:serviceAccount:$sa?uid=1" --
check 'dry-run は成功する' test "$status" -eq 0
check 'dry-run は変更系の gcloud を呼ばない' not_called "$mutating"
check 'dry-run は鍵を作らない' test ! -e "$home/.config/dev-deployer"
check 'dry-run は dry-run と表示する' out_has 'dry-run（何も変更しません'
check 'dry-run は SA を表示する' out_has "$sa"
for role in "${roles[@]}"; do
  check "dry-run はロール $role を表示する" out_has "(dry-run) gcloud projects add-iam-policy-binding $project --member=$member --role=$role --condition=None --quiet --format=none"
done
for id in mlbot-bot mlbot-fetch mlbot-builder; do
  check "dry-run は $id への actAs を表示する" out_has "(dry-run) gcloud iam service-accounts add-iam-policy-binding $id@$project.iam.gserviceaccount.com --project $project --member=$member --role=roles/iam.serviceAccountUser"
done
check 'dry-run は source のバケットの付与を表示する' out_has "(dry-run) gcloud storage buckets add-iam-policy-binding gs://${project}_cloudbuild --project $project --member=$member --role=projects/$project/roles/devDeployerSource"
check 'dry-run は設定ファイルの付与を object の条件つきで表示する' out_has "$config_condition"
check 'dry-run は Artifact Registry のリポジトリ mlbot だけへの読み取りの付与を表示する' out_has "(dry-run) gcloud $ar_binding"
check 'dry-run は artifactregistry.reader を project に付けない' bash -c '! grep -qF -- "projects add-iam-policy-binding first-impression-490413 --member=serviceAccount:dev-deployer@first-impression-490413.iam.gserviceaccount.com --role=roles/artifactregistry.reader" <<<"$1"' _ "$out"
check 'dry-run は既定のロールの中身を確かめる' out_has 'roles/run.developer: 2 個の権限。付けない権限は入っていない'
check 'dry-run は artifactregistry.reader の中身を確かめる' out_has 'roles/artifactregistry.reader: 2 個の権限。付けない権限は入っていない'
check 'serviceAccountUser の actAs は止めない' out_has 'roles/iam.serviceAccountUser: 3 個の権限。付けない権限は入っていない'
check 'dry-run は一覧にない付与を外すと表示する' out_has "(dry-run) gcloud projects remove-iam-policy-binding $project --member=$member --role=roles/storage.objectViewer --all"
check 'dry-run は member が完全に同じでない付与（deleted:…）を外さない' bash -c '! grep -qF -- "--role=roles/editor" <<<"$1"' _ "$out"
check 'dry-run は鍵の置き場所を表示する' out_has "$home/.config/dev-deployer/gcp-deployer-key.json（0600"
check '既定のビルド SA が mlbot-builder でなければ警告する' out_has 'WARN 既定のビルド SA が mlbot-builder でないか'
dry_out="$out"

# 2. --apply（SA が無い状態）: dry-run で表示したものと同じ引数で呼ぶ
run_setup binding-fail-once bound=roles/run.developer bound=roles/storage.objectViewer -- --apply
check '--apply は成功する' test "$status" -eq 0
check 'SA を作る' called "^iam service-accounts create dev-deployer --project $project "
check 'カスタムロール devDeployer を作る' called "^iam roles create devDeployer --project $project .*--permissions=storage.buckets.list --stage=GA"
check 'カスタムロール devDeployerConfigObject を作る' called "^iam roles create devDeployerConfigObject --project $project .*--permissions=storage.objects.create,storage.objects.delete --stage=GA"
for role in "${roles[@]}"; do
  check "ロール $role を条件なしで付ける" called "^projects add-iam-policy-binding $project --member=$member --role=$role --condition=None --quiet --format=none\$"
done
check '付与の失敗（SA の伝わり待ち）をやり直す' test "$(grep -c 'roles/run.developer --condition=None' "$log")" -eq 2
check '設定ファイルの付与を条件つきで付ける' called 'objects/nursery/live/nursery.toml",title=dev-deployer-config'
check 'Artifact Registry のリポジトリ mlbot に読み取りを付ける' called "^$ar_binding\$"
check '一覧にない付与を外す' called "^projects remove-iam-policy-binding $project --member=$member --role=roles/storage.objectViewer --all --quiet --format=none\$"
check '鍵を作る' called "^iam service-accounts keys create $home/.config/dev-deployer/gcp-deployer-key.json.partial --iam-account=$sa --project $project\$"
check '鍵は 0600' test "$(stat -c %a "$home/.config/dev-deployer/gcp-deployer-key.json")" = 600
check '鍵のディレクトリは 0700' test "$(stat -c %a "$home/.config/dev-deployer")" = 700
sed -n 's/^  (dry-run) //p' <<<"$dry_out" | sed "s#$fixture/case1/home#HOME#" >"$fixture/dry.txt"
sed -n 's/^  +   //p' <<<"$out" | sed "s#$fixture/case$case_no/home#HOME#; s#gcp-deployer-key.json.partial#gcp-deployer-key.json#" \
  | awk '!seen[$0]++' >"$fixture/apply.txt"
# SA・カスタムロール 3・project の付与 6・外す付与 1・actAs 3・バケット 2・Artifact Registry 1・鍵 1
check 'dry-run の表示に変更系のコマンドがある（18 件）' test "$(wc -l <"$fixture/dry.txt")" -eq 18
check 'dry-run の表示と --apply の呼び出しが同じ' diff "$fixture/dry.txt" "$fixture/apply.txt"

# 3. --apply（すべてある状態、既定のビルド SA が mlbot-builder）: 作り直さない。ロールの権限だけ定義にそろえる
run_setup sa role-devDeployer role-devDeployerSource role-devDeployerConfigObject default-builder -- --apply
check '2 回目の --apply は成功する' test "$status" -eq 0
check '既にあるものは作らない' not_called '^(iam service-accounts create|iam roles create)'
check 'カスタムロールの権限を定義にそろえる' called "^iam roles update devDeployerSource --project $project "
check '外す付与がなければ外さない' not_called 'remove-iam-policy-binding'
check '既定のビルド SA が mlbot-builder なら警告しない' bash -c '! grep -qF WARN <<<"$1"' _ "$out"

# 4. 実行 SA・ビルド用 SA が無い: --apply はその actAs を飛ばして続ける
run_setup missing-mlbot-builder -- --apply
check 'mlbot-builder が無くても --apply は成功する' test "$status" -eq 0
check 'mlbot-builder が無ければ actAs を付けない' not_called '^iam service-accounts add-iam-policy-binding mlbot-builder@'
check 'mlbot-bot には actAs を付ける' called '^iam service-accounts add-iam-policy-binding mlbot-bot@'
check 'mlbot-builder が無ければもう一度 --apply するよう表示する' out_has 'cloudrun.sh setup の後、もう一度 --apply'

# 5. 設定ファイルのバケットが均一でない・読めない: 付与せずに止める（バケット全体に切り替えない）
run_setup bucket-not-uniform --
check 'バケットが均一でなければ dry-run も止まる' test "$status" -ne 0
check 'バケットが均一でなければ理由を表示する' out_has '均一なバケットレベルのアクセス制御ではない'
run_setup bucket-not-uniform -- --apply
check 'バケットが均一でなければ --apply は変更系を呼ばない' not_called "$mutating"
run_setup bucket-unreadable -- --apply
check 'バケットの設定を読めなければ --apply は止まる' test "$status" -ne 0
check 'バケットの設定を読めなければ変更系を呼ばない' not_called "$mutating"
run_setup bucket-unreadable --
check 'バケットの設定を読めなくても dry-run は止まらない' test "$status" -eq 0

# 6. 既定のロールに付けない権限が入っている（Google がロールを広げた）: 付与せずに止める
for perm in secretmanager.versions.access iam.serviceAccountKeys.create iam.serviceAccounts.getAccessToken \
  iam.serviceAccounts.actAs iam.roles.update run.jobs.setIamPolicy resourcemanager.projects.setIamPolicy \
  serviceusage.services.enable storage.buckets.create; do
  run_setup "bad=run.developer:$perm" -- --apply
  check "既定のロールに $perm があれば --apply は止まる" test "$status" -ne 0
  check "既定のロールに $perm があれば変更系を呼ばない" not_called "$mutating"
  check "既定のロールに $perm があれば理由を表示する" out_has "roles/run.developer: 付けない権限が入っている: $perm"
done
run_setup "bad=iam.serviceAccountUser:iam.serviceAccounts.getAccessToken" --
check 'serviceAccountUser に actAs 以外の iam があれば止まる' test "$status" -ne 0
run_setup "bad=artifactregistry.reader:artifactregistry.repositories.setIamPolicy" -- --apply
check 'artifactregistry.reader に付けない権限があれば --apply は止まる' test "$status" -ne 0
check 'artifactregistry.reader に付けない権限があれば変更系を呼ばない' not_called "$mutating"
check 'artifactregistry.reader に付けない権限があれば理由を表示する' out_has 'roles/artifactregistry.reader: 付けない権限が入っている: artifactregistry.repositories.setIamPolicy'
run_setup roles-unreadable -- --apply
check '既定のロールの中身を読めなければ --apply は止まる' test "$status" -ne 0
check '既定のロールの中身を読めなければ変更系を呼ばない' not_called "$mutating"
run_setup roles-unreadable policy-unreadable --
check '読めなくても dry-run は止まらない' test "$status" -eq 0
check '今の付与を読めなければ確かめられないと表示する' out_has '今の付与を読めなかった（確かめられない）'
run_setup policy-unreadable -- --apply
check '今の付与を読めなければ --apply は止まる' test "$status" -ne 0
check '今の付与を読めなければ外す処理を呼ばない' not_called 'projects remove-iam-policy-binding'

# 7. スクリプトの一覧に付けない権限・ロールを入れると、gcloud を呼ぶ前に止まる
mutate_script() {  # mutate_script <名前> <sed の式>: 一覧を書き換えた写しを作る
  sed "$2" "$setup" >"$fixture/$1.sh"
  printf '%s' "$fixture/$1.sh"
}
for role in roles/owner roles/editor roles/run.admin roles/storage.objectAdmin roles/iam.serviceAccountTokenCreator \
  roles/secretmanager.secretAccessor projects/other-project/roles/wide; do
  copy="$(mutate_script "role-${role//\//-}" "s#^  roles/run.developer\$#  roles/run.developer\\n  $role#")"
  grep -qx "  $role" "$copy" || ng "写しに $role を入れられなかった"
  run_setup "script=$copy" --
  check "一覧に $role があれば止まる" test "$status" -ne 0
  check "一覧に $role があれば gcloud を呼ばない" test ! -s "$log"
done
copy="$(mutate_script role-ar-owner 's#^ar_role="roles/artifactregistry.reader"$#ar_role="roles/owner"#')"
grep -qx 'ar_role="roles/owner"' "$copy" || ng '写しの ar_role を roles/owner にできなかった'
run_setup "script=$copy" --
check 'Artifact Registry のロールが付けないロールなら止まる' test "$status" -ne 0
check 'Artifact Registry のロールが付けないロールなら gcloud を呼ばない' test ! -s "$log"
for perm in secretmanager.versions.access iam.serviceAccountKeys.create iam.serviceAccounts.actAs storage.buckets.setIamPolicy \
  storage.objects.setIamPolicy resourcemanager.projects.setIamPolicy; do
  copy="$(mutate_script "perm-$perm" "s#^project_custom_permissions=(storage.buckets.list)\$#project_custom_permissions=(storage.buckets.list $perm)#")"
  grep -qF "storage.buckets.list $perm)" "$copy" || ng "写しに $perm を入れられなかった"
  run_setup "script=$copy" --
  check "カスタムロールに $perm があれば止まる" test "$status" -ne 0
  check "カスタムロールに $perm があれば gcloud を呼ばない" test ! -s "$log"
  check "カスタムロールに $perm があれば理由を表示する" out_has "付けない権限がカスタムロールにある: $perm"
done

# 7b. 鍵のファイルが admin に無くても、有効な鍵が GCP にあれば作らない（dev の root が持っている。rotate-dev-keys.sh の後）
run_setup sa active-key disabled-key -- --apply
check '有効な鍵が GCP にあれば作らない' bash -c '[[ "$1" == 0 ]] && ! grep -q "keys create" "$2"' _ "$status" "$log"
run_setup sa keys-unreadable -- --apply
check '鍵の一覧を読めなければ作らずに止まる' bash -c '[[ "$1" != 0 ]] && ! grep -q "keys create" "$2"' _ "$status" "$log"
run_setup sa disabled-key -- --apply
check '無効な鍵だけなら作る' called '^iam service-accounts keys create'

# 8. dev: dry-run は動き、--apply は gcloud を呼ばずに 0 以外で終わる
run_setup role=dev --
check 'dev の dry-run は成功する' test "$status" -eq 0
check 'dev の dry-run は変更系の gcloud を呼ばない' not_called "$mutating"
run_setup role=dev -- --apply
check 'dev の --apply は止まる' test "$status" -ne 0
check 'dev の --apply は gcloud を呼ばない' test ! -s "$log"
check 'dev の --apply は admin で実行するよう表示する' out_has 'dev ディストリでは --apply しません'

bash -n "$setup" || ng 'setup-dev-deployer-gcp.sh の構文'
exit "$failures"
