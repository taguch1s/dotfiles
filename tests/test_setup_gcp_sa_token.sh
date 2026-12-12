#!/usr/bin/env bash
# wsl/dev/setup-gcp-sa-token.sh（root で入れる、SA の鍵を root の側へ移して token に切り替えるスクリプト）を、
# 一時ディレクトリの root・HOME と、作り物の runuser・systemctl・systemd-tmpfiles・gcloud で確かめる（Issue #107）。
# - dry-run は変更を全部表示し、何も変えない
# - --apply の後にもう一度 --apply しても変わらない（何度実行しても同じ状態）
# - 移せない鍵・token が作れないときは、作業ユーザーの鍵と gcloud の設定を変える前に止まる
# - --install-key・--uninstall
set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
setup="$repository_root/wsl/dev/setup-gcp-sa-token.sh"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

failures=0
ng() { printf 'NG   %s\n' "$*" >&2; failures=1; }
ok() { printf 'OK   %s\n' "$*"; }
check() {  # check <説明> <条件のコマンド...>
  local description="$1"; shift
  if "$@"; then ok "$description"; else ng "$description"; fi
}

fakes="$fixture/bin"
mkdir -p "$fakes"
cat >"$fakes/runuser" <<'EOF'
#!/usr/bin/env bash
# runuser -u <user> -- <command...>
[[ "$1" == -u && "$3" == -- ]] || { echo "runuser: unexpected $*" >&2; exit 2; }
shift 3
exec "$@"
EOF
cat >"$fakes/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$FAKE_LOG"
state="$FAKE_LOG.systemd"  # 有効・動作中の状態（root の外に置き、dry-run の比較に入れない）
case "$1" in
  is-enabled|is-active) [[ -f "$state/${*: -1}.$1" ]]; exit $? ;;
  enable) mkdir -p "$state"; for unit in "${@:3}"; do touch "$state/$unit.is-enabled" "$state/$unit.is-active"; done ;;
  disable) for unit in "${@:3}"; do rm -f "$state/$unit.is-enabled" "$state/$unit.is-active"; done ;;
  start)
    # gcp-sa-token-refresh.service の作り物: 鍵ごとに token を置く（FAKE_NO_TOKEN=1 なら作れない）
    [[ "${FAKE_NO_TOKEN:-}" == 1 ]] && exit 1
    for key in "$GCP_SA_TOKEN_TEST_ROOT"/etc/gcp-sa-token/keys/*.json; do
      [[ -f "$key" ]] || continue
      name="$(basename "$key" .json)"
      mkdir -p "$GCP_SA_TOKEN_TEST_ROOT/run/gcp-sa-token/$name"
      printf 'ya29.fake' >"$GCP_SA_TOKEN_TEST_ROOT/run/gcp-sa-token/$name/token"
      echo $(($(date +%s) + 3599)) >"$GCP_SA_TOKEN_TEST_ROOT/run/gcp-sa-token/$name/expiry"
    done ;;
esac
exit 0
EOF
cat >"$fakes/systemd-tmpfiles" <<'EOF'
#!/usr/bin/env bash
printf 'systemd-tmpfiles %s\n' "$*" >>"$FAKE_LOG"
mkdir -p "$GCP_SA_TOKEN_TEST_ROOT/run/gcp-sa-token"
EOF
# gcloud の作り物: 設定ディレクトリの configurations/config_*・fake_accounts で状態を持つ
cat >"$fakes/gcloud" <<'EOF'
#!/usr/bin/env bash
printf 'gcloud CLOUDSDK_CONFIG=%s %s\n' "$CLOUDSDK_CONFIG" "$*" >>"$FAKE_LOG"
dir="$CLOUDSDK_CONFIG"
cfg=default
if [[ "$1" == --configuration ]]; then cfg="$2"; shift 2; fi
case "$1 $2" in
  "config unset")
    f="$dir/configurations/config_$cfg"
    if [[ -f "$f" ]]; then grep -v access_token_file "$f" >"$f.new" || true; mv "$f.new" "$f"; fi ;;
  "auth list") account="${3#--filter=account:}"; grep -xF "$account" "$dir/fake_accounts" 2>/dev/null || true ;;
  "auth revoke") grep -vxF "$3" "$dir/fake_accounts" >"$dir/fake_accounts.new" || true; mv "$dir/fake_accounts.new" "$dir/fake_accounts" ;;
  "auth activate-service-account")
    printf '[core]\naccount = activated\n' >"$dir/activated.$cfg"
    python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["client_email"])' "$4" >>"$dir/fake_accounts" ;;
esac
EOF
# check-colab-token.sh の作り物（FAKE_CHECK_FAIL=1 なら通らない）
cat >"$fakes/check-colab" <<'EOF'
#!/usr/bin/env bash
printf 'check-colab %s\n' "$*" >>"$FAKE_LOG"
exit "${FAKE_CHECK_FAIL:-0}"
EOF
# gcp-sa-token-refresh の作り物（--install-key が新しい鍵を試すとき。本物は Google に繋ぐ）
cat >"$fakes/refresh" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == --keys-dir && "$3" == --out-dir ]] || exit 9
[[ "${FAKE_NO_TOKEN:-}" != 1 ]] || { echo 'token を作れなかった: HTTP 400 (invalid_grant)'; exit 1; }
for key in "$2"/*.json; do
  dir="$4/$(basename "$key" .json)"; mkdir -p "$dir"
  printf 'ya29.new' >"$dir/token"; echo $(($(date +%s) + 3599)) >"$dir/expiry"; stat -c %Y "$key" >"$dir/key_mtime"
done
EOF
chmod +x "$fakes"/*
export GCP_SA_TOKEN_REFRESH="$fakes/refresh"
export GCP_SA_TOKEN_CHECK_COLAB="$fakes/check-colab"

project=first-impression-490413
case_root="" case_home=""
new_case() {  # new_case: dev の root と HOME を作る。dev-infra-viewer と dev-deployer の鍵と gcloud の設定がある状態
  case_root="$fixture/case$((++case_no))/root"
  case_home="$fixture/case$case_no/home"
  mkdir -p "$case_root/etc" "$case_root/proc" "$case_home/.local/bin"
  echo dev >"$case_root/etc/dotfiles-role"
  user_key dev-infra-viewer "$case_home/.config/dev-infra/gcp-viewer-key.json"
  user_key dev-deployer "$case_home/.config/dev-deployer/gcp-deployer-key.json"
  mkdir -p "$case_home/.config/gcloud/legacy_credentials/dev-infra-viewer@$project.iam.gserviceaccount.com" "$case_home/.config/dev-deployer/gcloud"
  echo "dev-infra-viewer@$project.iam.gserviceaccount.com" >"$case_home/.config/gcloud/fake_accounts"
  echo "mlbot-colab@$project.iam.gserviceaccount.com" >>"$case_home/.config/gcloud/fake_accounts"
  echo "dev-deployer@$project.iam.gserviceaccount.com" >"$case_home/.config/dev-deployer/gcloud/fake_accounts"
}
case_no=0
user_key() {  # user_key <SA の名前> <path>: 鍵の形の JSON（中身は作り物）
  mkdir -p "$(dirname "$2")"
  printf '{"type": "service_account", "client_email": "%s@%s.iam.gserviceaccount.com", "private_key_id": "%s"}\n' \
    "$1" "$project" "kid-$1" >"$2"
  chmod 600 "$2"
}
run_setup() {  # run_setup <引数...>: 出力を $out、終了コードを $status に
  status=0
  out="$(PATH="$fakes:$PATH" FAKE_LOG="$fixture/case$case_no/log" GCP_SA_TOKEN_TEST_ROOT="$case_root" \
    GCP_SA_TOKEN_TEST_HOME="$case_home" GCP_SA_TOKEN_GCLOUD="$fakes/gcloud" bash "$setup" "$@" 2>&1)" || status=$?
}
snapshot() {  # 変わっていないことを比べるための一覧（path・mode・中身の hash）
  find "$fixture/case$case_no/root" "$fixture/case$case_no/home" -printf '%p %m %l\n' | sort
  find "$fixture/case$case_no/root" "$fixture/case$case_no/home" -type f -exec sha256sum {} + | sort
}
mutating_calls() { grep -E 'systemctl (enable|disable|start|daemon-reload)|systemd-tmpfiles|config (set|unset)|auth (revoke|activate)' "$fixture/case$case_no/log" 2>/dev/null || true; }

# 1. dry-run: 変更を全部表示し、何も変えない
new_case
before="$(snapshot)"
run_setup
check 'dry-run は終了コード 0' test "$status" = 0
for expected in \
  "(dry-run) install -m 0755 $repository_root/wsl/dev/gcp-sa-token/gcp-sa-token-refresh $case_root/usr/local/sbin/gcp-sa-token-refresh" \
  "(dry-run) install -m 0644 $repository_root/wsl/dev/gcp-sa-token/gcp-sa-token-refresh.timer $case_root/etc/systemd/system/gcp-sa-token-refresh.timer" \
  "(dry-run) install -m 0644 $repository_root/wsl/dev/gcp-sa-token/gcp-sa-token-refresh.socket $case_root/etc/systemd/system/gcp-sa-token-refresh.socket" \
  "(dry-run) install -m 0644 $repository_root/wsl/dev/gcp-sa-token/gcp-sa-token.tmpfiles $case_root/etc/tmpfiles.d/gcp-sa-token.conf" \
  "(dry-run) install -d -m 0700 $case_root/etc/gcp-sa-token/keys" \
  '(dry-run) systemctl daemon-reload' \
  '(dry-run) systemctl enable --now gcp-sa-token-refresh.socket' \
  '(dry-run) systemctl enable --now gcp-sa-token-refresh.timer' \
  "(dry-run) install -m 0600 $case_home/.config/dev-infra/gcp-viewer-key.json $case_root/etc/gcp-sa-token/keys/dev-infra-viewer.json" \
  "(dry-run) install -m 0600 $case_home/.config/dev-deployer/gcp-deployer-key.json $case_root/etc/gcp-sa-token/keys/dev-deployer.json" \
  '(dry-run) systemctl start gcp-sa-token-refresh.service' \
  "(dry-run) (issei) CLOUDSDK_CONFIG=$case_home/.config/gcloud gcloud auth revoke dev-infra-viewer@$project.iam.gserviceaccount.com" \
  "(dry-run) (issei) CLOUDSDK_CONFIG=$case_home/.config/dev-deployer/gcloud gcloud auth revoke dev-deployer@$project.iam.gserviceaccount.com" \
  "(dry-run) rm $case_home/.config/dev-infra/gcp-viewer-key.json" \
  "(dry-run) rm $case_home/.config/dev-deployer/gcp-deployer-key.json" \
  "(dry-run) (issei) ln -s $repository_root/.local/bin/gcloud $case_home/.local/bin/gcloud"; do
  check "dry-run が表示する: ${expected:10:90}" grep -qF -- "$expected" <<<"$out"
done
check 'dry-run は何も変えない（ファイル）' test "$before" = "$(snapshot)"
check 'dry-run は変更系のコマンドを呼ばない' test -z "$(mutating_calls)"
check 'dry-run は hc-remote-runner（鍵がない）を飛ばす' bash -c '! grep -q "hc-remote/gcloud gcloud" <<<"$1"' _ "$out"
check 'gcloud の設定に token を書かない（鍵を渡す呼び出しより優先されるため）' bash -c '! grep -q "access_token_file" <<<"$1"' _ "$out"
check 'リンクを置いてから鍵を消す' bash -c '[[ "$(grep -n "ln -s" <<<"$1" | cut -d: -f1)" -lt "$(grep -n "auth revoke" <<<"$1" | head -1 | cut -d: -f1)" ]]' _ "$out"

# 2. --apply: root の側に鍵を移し、gcloud を token に切り替え、作業ユーザーの鍵を消す
original_viewer="$(cat "$case_home/.config/dev-infra/gcp-viewer-key.json")"
run_setup --apply
check '--apply は終了コード 0' test "$status" = 0 || printf '%s\n' "$out" >&2
check '作り直しのスクリプトを 0755 で置く' test "$(stat -c %a "$case_root/usr/local/sbin/gcp-sa-token-refresh")" = 755
check 'systemd の unit を 4 つ置く' test "$(find "$case_root/etc/systemd/system" -name 'gcp-sa-token-refresh*' | wc -l)" = 4
check '鍵の置き場所は 0700' test "$(stat -c %a "$case_root/etc/gcp-sa-token/keys")" = 700
check '鍵は 0600 で、中身は元の鍵' bash -c '[[ "$(stat -c %a "$1")" == 600 && "$(cat "$1")" == "$2" ]]' _ "$case_root/etc/gcp-sa-token/keys/dev-infra-viewer.json" "$original_viewer"
check '作業ユーザーの鍵を消す' bash -c '[[ ! -e "$1" && ! -e "$2" ]]' _ "$case_home/.config/dev-infra/gcp-viewer-key.json" "$case_home/.config/dev-deployer/gcp-deployer-key.json"
check 'gcloud の設定に access_token_file を書かない' bash -c '! grep -rq access_token_file "$1" "$2"' _ "$case_home/.config/gcloud" "$case_home/.config/dev-deployer/gcloud"
check 'gcloud の中の SA の鍵を消す（mlbot-colab は残す）' test "$(cat "$case_home/.config/gcloud/fake_accounts")" = "mlbot-colab@$project.iam.gserviceaccount.com"
check 'legacy_credentials の残りも消す' test ! -e "$case_home/.config/gcloud/legacy_credentials/dev-infra-viewer@$project.iam.gserviceaccount.com"
check 'shim をリンクする' test "$(readlink "$case_home/.local/bin/gcloud")" = "$repository_root/.local/bin/gcloud"
check 'socket と timer を有効にする' grep -qF 'systemctl enable --now gcp-sa-token-refresh.timer' "$fixture/case$case_no/log"
check 'token の状態を表示する' grep -qE 'dev-deployer: 残り 3[0-9]{3} 秒' <<<"$out"

# 3. もう一度 --apply: 何も変わらない
: >"$fixture/case$case_no/log"
before="$(snapshot | grep -v '/run/gcp-sa-token/')"
run_setup --apply
check '2 回目の --apply は終了コード 0' test "$status" = 0
check '2 回目の --apply は変更を表示しない（token の作り直しの依頼だけ）' \
  test -z "$(grep -E '^  \+ ' <<<"$out" | grep -v 'systemctl start gcp-sa-token-refresh.service' || true)"
check '2 回目の --apply はファイルを変えない（token の置き場所を除く）' test "$before" = "$(snapshot | grep -v '/run/gcp-sa-token/')"
check '2 回目の --apply は gcloud の設定を変えない' bash -c '! grep -qE "config (set|unset)|auth revoke" "$1"' _ "$fixture/case$case_no/log"
# 設定に auth/access_token_file が残っていれば（鍵を渡す呼び出しより優先される）、消す
mkdir -p "$case_home/.config/gcloud/configurations"
printf '[core]\nproject = p\n[auth]\naccess_token_file = /run/gcp-sa-token/dev-infra-viewer/token\n' >"$case_home/.config/gcloud/configurations/config_default"
printf '[auth]\naccess_token_file = /run/gcp-sa-token/dev-infra-viewer/token\n' >"$case_home/.config/gcloud/configurations/config_other"
printf '[core]\naccount = mlbot-colab@x\n' >"$case_home/.config/gcloud/configurations/config_mlbot-colab"
run_setup --apply
check '設定に残った access_token_file を、どの configuration からも消す' bash -c '[[ "$1" == 0 ]] && ! grep -rq access_token_file "$2" && grep -q "configuration other config unset auth/access_token_file" <<<"$3" && grep -q "project = p" "$2/config_default"' _ "$status" "$case_home/.config/gcloud/configurations" "$out"
check 'access_token_file の無い configuration には触れない' bash -c '! grep -q "configuration mlbot-colab" "$1"' _ "$fixture/case$case_no/log"

# 4. root の側の鍵と作業ユーザーの鍵が違う: 何も変えずに止まる
new_case
mkdir -p "$case_root/etc/gcp-sa-token/keys"
user_key dev-deployer "$case_root/etc/gcp-sa-token/keys/dev-deployer.json"
printf ' ' >>"$case_root/etc/gcp-sa-token/keys/dev-deployer.json"
before="$(snapshot)"
run_setup --apply
check '鍵が食い違えば止まる' bash -c '[[ "$1" == 1 && "$2" == *"中身が違う"* ]]' _ "$status" "$out"
check '鍵が食い違えば何も変えない' test "$before" = "$(snapshot)"

# 5. 別の SA の鍵が置かれている: 何も変えずに止まる
new_case
user_key someone-else "$case_home/.config/dev-deployer/gcp-deployer-key.json"
before="$(snapshot)"
run_setup --apply
check '名前の違う SA の鍵なら止まる' bash -c '[[ "$1" == 1 && "$2" == *"dev-deployer の SA の鍵ではない"* ]]' _ "$status" "$out"
check '名前の違う SA の鍵なら何も変えない' test "$before" = "$(snapshot)"

# 6. token が作れない: 作業ユーザーの鍵と gcloud の設定を変えずに止まる
new_case
FAKE_NO_TOKEN=1 run_setup --apply
check 'token が作れなければ止まる' bash -c '[[ "$1" != 0 ]]' _ "$status"
check 'token が作れなければ作業ユーザーの鍵を残す' test -f "$case_home/.config/dev-infra/gcp-viewer-key.json"
check 'token が作れなければ gcloud の中の鍵を残す' grep -q "dev-infra-viewer@" "$case_home/.config/gcloud/fake_accounts"
check 'token が作れなければリンクを置かない' test ! -e "$case_home/.local/bin/gcloud"

# 7. --install-key: 標準入力の鍵を入れ、名前の違う鍵は断る
new_case
run_setup --apply >/dev/null
user_key dev-deployer "$fixture/new-key.json"
printf ' ' >>"$fixture/new-key.json"
status=0
out="$(PATH="$fakes:$PATH" FAKE_LOG="$fixture/case$case_no/log" GCP_SA_TOKEN_TEST_ROOT="$case_root" GCP_SA_TOKEN_TEST_HOME="$case_home" \
  GCP_SA_TOKEN_GCLOUD="$fakes/gcloud" bash "$setup" --install-key dev-deployer <"$fixture/new-key.json" 2>&1)" || status=$?
check '--install-key の dry-run は鍵を変えない' bash -c '[[ "$1" == 0 ]] && ! cmp -s "$2" "$3"' _ "$status" "$fixture/new-key.json" "$case_root/etc/gcp-sa-token/keys/dev-deployer.json"
out="$(PATH="$fakes:$PATH" FAKE_LOG="$fixture/case$case_no/log" GCP_SA_TOKEN_TEST_ROOT="$case_root" GCP_SA_TOKEN_TEST_HOME="$case_home" \
  GCP_SA_TOKEN_GCLOUD="$fakes/gcloud" bash "$setup" --install-key dev-deployer --apply <"$fixture/new-key.json" 2>&1)" || status=$?
check '--install-key --apply は新しい鍵を 0600 で入れる' bash -c '[[ "$1" == 0 && "$(stat -c %a "$3")" == 600 ]] && cmp -s "$2" "$3"' _ "$status" "$fixture/new-key.json" "$case_root/etc/gcp-sa-token/keys/dev-deployer.json"
status=0
out="$(PATH="$fakes:$PATH" FAKE_LOG="$fixture/case$case_no/log" GCP_SA_TOKEN_TEST_ROOT="$case_root" GCP_SA_TOKEN_TEST_HOME="$case_home" \
  GCP_SA_TOKEN_GCLOUD="$fakes/gcloud" bash "$setup" --install-key dev-infra-viewer --apply <"$fixture/new-key.json" 2>&1)" || status=$?
check '--install-key は名前の違う鍵を断る' bash -c '[[ "$1" == 1 && "$2" == *"dev-infra-viewer の SA の鍵ではない"* ]]' _ "$status" "$out"
# 新しい鍵で token を作れない: 古い鍵と token に戻して止まる
cp "$case_root/etc/gcp-sa-token/keys/dev-deployer.json" "$fixture/current-key.json"
cp "$case_root/run/gcp-sa-token/dev-deployer/token" "$fixture/current-token"
user_key dev-deployer "$fixture/bad-key.json"
printf '  ' >>"$fixture/bad-key.json"
status=0
out="$(FAKE_NO_TOKEN=1 PATH="$fakes:$PATH" FAKE_LOG="$fixture/case$case_no/log" GCP_SA_TOKEN_TEST_ROOT="$case_root" GCP_SA_TOKEN_TEST_HOME="$case_home" \
  GCP_SA_TOKEN_GCLOUD="$fakes/gcloud" bash "$setup" --install-key dev-deployer --apply <"$fixture/bad-key.json" 2>&1)" || status=$?
check '新しい鍵で token を作れなければ止まる' bash -c '[[ "$1" == 1 && "$2" == *"今の鍵と token は変えていない"* ]]' _ "$status" "$out"
check '新しい鍵で token を作れなければ古い鍵に戻す' cmp -s "$fixture/current-key.json" "$case_root/etc/gcp-sa-token/keys/dev-deployer.json"
check '新しい鍵で token を作れなければ古い token を残す' cmp -s "$fixture/current-token" "$case_root/run/gcp-sa-token/dev-deployer/token"
check '試した鍵を残さない' test -z "$(find "$case_root" -name '.new')"
# Windows の PowerShell を通して BOM が付いた鍵も入れられる
{ printf '\xef\xbb\xbf'; cat "$fixture/new-key.json"; printf ' '; } >"$fixture/bom-key.json"
status=0
out="$(PATH="$fakes:$PATH" FAKE_LOG="$fixture/case$case_no/log" GCP_SA_TOKEN_TEST_ROOT="$case_root" GCP_SA_TOKEN_TEST_HOME="$case_home" \
  GCP_SA_TOKEN_GCLOUD="$fakes/gcloud" bash "$setup" --install-key dev-deployer --apply <"$fixture/bom-key.json" 2>&1)" || status=$?
check 'BOM の付いた鍵も入れられる' bash -c '[[ "$1" == 0 ]] && cmp -s "$2" "$3"' _ "$status" "$fixture/bom-key.json" "$case_root/etc/gcp-sa-token/keys/dev-deployer.json"
cp "$fixture/new-key.json" "$case_root/etc/gcp-sa-token/keys/dev-deployer.json"
# 置き換えの間も token の無い瞬間を作らず（token のディレクトリは同じもの）、token・鍵の日付も新しい鍵のものになる
inode="$(stat -c %i "$case_root/run/gcp-sa-token/dev-deployer")"
echo old-token >"$case_root/run/gcp-sa-token/dev-deployer/token"
run_setup --install-key dev-deployer --apply <"$fixture/bad-key.json"
check '--install-key は token のディレクトリを残したまま中身を替える' test "$status:$(stat -c %i "$case_root/run/gcp-sa-token/dev-deployer"):$(cat "$case_root/run/gcp-sa-token/dev-deployer/token")" = "0:$inode:ya29.new"
check '--install-key の後の token は今の鍵のもの' test "$(cat "$case_root/run/gcp-sa-token/dev-deployer/key_mtime")" = "$(stat -c %Y "$case_root/etc/gcp-sa-token/keys/dev-deployer.json")"
check '試した所に何も残さない' test -z "$(find "$case_root" -name '.new')"
# 途中で切れて、鍵だけが新しく token が前のもの: 同じ鍵を渡し直すと token も替わる
echo 1 >"$case_root/run/gcp-sa-token/dev-deployer/key_mtime"; echo old-token >"$case_root/run/gcp-sa-token/dev-deployer/token"
run_setup --install-key dev-deployer --apply <"$fixture/bad-key.json"
check '同じ鍵でも、token が前の鍵のものなら替える' test "$status:$(cat "$case_root/run/gcp-sa-token/dev-deployer/token")" = "0:ya29.new"
cp "$fixture/new-key.json" "$case_root/etc/gcp-sa-token/keys/dev-deployer.json"
# unit が変わっていれば、動いている socket と timer を読み直す
printf '# changed\n' >>"$case_root/etc/systemd/system/gcp-sa-token-refresh.timer"
run_setup --apply
check 'unit が変われば socket と timer を restart する' bash -c '[[ "$1" == 0 ]] && grep -q "systemctl restart gcp-sa-token-refresh.timer" "$2"' _ "$status" "$fixture/case$case_no/log"

# 8. --uninstall: dry-run は何も変えず、--apply で元の形（作業ユーザーの鍵と gcloud の鍵）に戻す
before="$(snapshot)"
: >"$fixture/case$case_no/log"
run_setup --uninstall
check '--uninstall の dry-run は何も変えない' bash -c '[[ "$1" == 0 && "$2" == "$3" ]]' _ "$status" "$before" "$(snapshot)"
check '--uninstall の dry-run は変更系のコマンドを呼ばない' test -z "$(mutating_calls)"
run_setup --uninstall --apply
check '--uninstall --apply は終了コード 0' test "$status" = 0 || printf '%s\n' "$out" >&2
check '鍵を作業ユーザーの元の場所に 0600 で戻す' bash -c '[[ "$(stat -c %a "$1")" == 600 ]] && cmp -s "$1" "$2"' _ "$case_home/.config/dev-deployer/gcp-deployer-key.json" "$fixture/new-key.json"
check 'gcloud の設定を鍵に戻す' grep -qx "dev-deployer@$project.iam.gserviceaccount.com" "$case_home/.config/dev-deployer/gcloud/fake_accounts"
check 'root の側を消す' bash -c '[[ ! -e "$1/etc/gcp-sa-token" && ! -e "$1/usr/local/sbin/gcp-sa-token-refresh" && -z "$(find "$1/etc/systemd/system" -name "gcp-sa-token*")" ]]' _ "$case_root"
check 'shim のリンクを消す' test ! -e "$case_home/.local/bin/gcloud"

# 10. ユーザー本人のログイン（Colab 用の ADC。Issue #110）: root の側へ移し、token だけで動くと確かめてから消す
colab_case() {  # colab_case: new_case に、ADC・uv tool の colab とそのリンク・refresh token の書かれたログを足す
  new_case
  adc="$case_home/.config/gcloud/application_default_credentials.json"
  printf '{"type": "authorized_user", "client_id": "cid", "client_secret": "cs", "refresh_token": "1//fake-refresh-token-%s"}\n' "$case_no" >"$adc"
  chmod 600 "$adc"
  tool="$case_home/.local/share/uv/tools/google-colab-cli/bin/colab"
  mkdir -p "$(dirname "$tool")" "$case_home/.config/gcloud/logs/2026.12.06" "$case_home/.config/colab-cli"
  printf '#!/bin/sh\n' >"$tool"
  ln -s "$tool" "$case_home/.local/bin/colab"
  leak="$case_home/.config/gcloud/logs/2026.12.06/13.34.08.log"
  printf 'DEBUG body: refresh_token=1//fake-refresh-token-%s\n' "$case_no" >"$leak"
  clean="$case_home/.config/gcloud/logs/2026.12.06/13.40.00.log"
  printf 'DEBUG nothing secret\n' >"$clean"
  printf '{"sessions": {}}\n' >"$case_home/.config/colab-cli/sessions.json"
}
colab_case
original_adc="$(cat "$adc")"
before="$(snapshot)"
run_setup
check 'Colab: dry-run は終了コード 0' test "$status" = 0 || printf '%s\n' "$out" >&2
for expected in \
  "(dry-run) install -m 0600 $adc $case_root/etc/gcp-sa-token/keys/colab-user.json" \
  "(dry-run) (issei) $fakes/check-colab --token-dir $case_root/run/gcp-sa-token/colab-user" \
  "(dry-run) (issei) ln -s $repository_root/.local/bin/colab $case_home/.local/bin/colab" \
  "(dry-run) (issei) rm $adc" \
  "(dry-run) (issei) rm $leak"; do
  check "Colab: dry-run が表示する: ${expected:10:90}" grep -qF -- "$expected" <<<"$out"
done
check 'Colab: dry-run は refresh token の無いログを消さない' bash -c '! grep -qF "$1" <<<"$2"' _ "$clean" "$out"
check 'Colab: dry-run は何も変えない' test "$before" = "$(snapshot)"
check 'Colab: dry-run は確かめを動かさない' bash -c '! grep -q check-colab "$1" 2>/dev/null' _ "$fixture/case$case_no/log"
check 'Colab: dry-run は refresh token を表示しない' bash -c '! grep -q "fake-refresh-token" <<<"$1"' _ "$out"
# token だけでは確かめが通らない: 作業ユーザーの側の Colab（ログイン・リンク・ログ）を変えずに止まる
FAKE_CHECK_FAIL=1 run_setup --apply
check 'Colab: 確かめが通らなければ止まる' bash -c '[[ "$1" == 1 && "$2" == *"Colab の確かめが通らなかった"* ]]' _ "$status" "$out"
check 'Colab: 確かめが通らなければログイン・リンク・ログを残す' bash -c '[[ "$(cat "$1")" == "$2" && "$(readlink "$3")" == "$4" && -f "$5" ]]' \
  _ "$adc" "$original_adc" "$case_home/.local/bin/colab" "$tool" "$leak"
# 通る: リンクを替え、ログインと refresh token の書かれたログを消す
: >"$fixture/case$case_no/log"
run_setup --apply
check 'Colab: --apply は終了コード 0' test "$status" = 0 || printf '%s\n' "$out" >&2
check 'Colab: ログインを root の側に 0600 で写す' bash -c '[[ "$(stat -c %a "$1")" == 600 && "$(cat "$1")" == "$2" ]]' _ "$case_root/etc/gcp-sa-token/keys/colab-user.json" "$original_adc"
check 'Colab: root の token で確かめる' grep -qF "check-colab --token-dir $case_root/run/gcp-sa-token/colab-user" "$fixture/case$case_no/log"
check 'Colab: colab を包む形にリンクする' test "$(readlink "$case_home/.local/bin/colab")" = "$repository_root/.local/bin/colab"
check 'Colab: 作業ユーザーの側のログインを消す' test ! -e "$adc"
check 'Colab: refresh token の書かれたログを消し、ほかのログは残す' bash -c '[[ ! -e "$1" && -f "$2" ]]' _ "$leak" "$clean"
check 'Colab: Colab CLI の状態（sessions.json）は残す' test -f "$case_home/.config/colab-cli/sessions.json"
check 'Colab: token の状態に colab-user を出す' grep -qE 'colab-user: 残り 3[0-9]{3} 秒' <<<"$out"
check 'Colab: --apply は refresh token を表示しない' bash -c '! grep -q "fake-refresh-token" <<<"$1"' _ "$out"
# もう一度 --apply: 何も変わらず、確かめも動かさない
: >"$fixture/case$case_no/log"
before="$(snapshot | grep -v '/run/gcp-sa-token/')"
run_setup --apply
check 'Colab: 2 回目の --apply は変えない' bash -c '[[ "$1" == 0 && "$2" == "$3" ]] && ! grep -q check-colab "$4"' \
  _ "$status" "$before" "$(snapshot | grep -v '/run/gcp-sa-token/')" "$fixture/case$case_no/log"
# 戻す: ログインを元の場所に 0600 で戻し、colab を uv tool のものに戻す
run_setup --uninstall --apply
check 'Colab: --uninstall はログインを 0600 で戻す' bash -c '[[ "$(stat -c %a "$1")" == 600 && "$(cat "$1")" == "$2" ]]' _ "$adc" "$original_adc"
check 'Colab: --uninstall は colab を uv tool のものに戻す' test "$(readlink "$case_home/.local/bin/colab")" = "$tool"
# Colab だけを戻す（--uninstall-login）: SA の鍵と token はそのまま
colab_case
original_adc="$(cat "$adc")"
run_setup --apply
before="$(snapshot)"
: >"$fixture/case$case_no/log"
run_setup --uninstall-login
check 'Colab: --uninstall-login の dry-run は何も変えない' bash -c '[[ "$1" == 0 && "$2" == "$3" ]] && [[ -z "$4" ]]' _ "$status" "$before" "$(snapshot)" "$(mutating_calls)"
run_setup --uninstall-login --apply
check 'Colab: --uninstall-login はログインを戻し、colab を uv tool に戻す' \
  bash -c '[[ "$1" == 0 && "$(cat "$2")" == "$3" && "$(stat -c %a "$2")" == 600 && "$(readlink "$4")" == "$5" ]]' \
  _ "$status" "$adc" "$original_adc" "$case_home/.local/bin/colab" "$tool"
check 'Colab: --uninstall-login は root の側のログインと Colab の token を消す' \
  bash -c '[[ ! -e "$1/etc/gcp-sa-token/keys/colab-user.json" && ! -e "$1/run/gcp-sa-token/colab-user" ]]' _ "$case_root"
check 'Colab: --uninstall-login は SA の鍵と token を残す' \
  bash -c '[[ -f "$1/etc/gcp-sa-token/keys/dev-deployer.json" && -f "$1/run/gcp-sa-token/dev-deployer/token" && "$(readlink "$2")" == "$3" ]]' \
  _ "$case_root" "$case_home/.local/bin/gcloud" "$repository_root/.local/bin/gcloud"
# ログインし直して root の側と違う: 何も変えずに止まる
colab_case
mkdir -p "$case_root/etc/gcp-sa-token/keys"
printf '{"type": "authorized_user", "client_id": "cid", "client_secret": "cs", "refresh_token": "1//older"}\n' >"$case_root/etc/gcp-sa-token/keys/colab-user.json"
before="$(snapshot)"
run_setup --apply
check 'Colab: root の側のログインと違えば止まり、何も変えない' bash -c '[[ "$1" == 1 && "$2" == *"中身が違う"* && "$3" == "$4" ]]' _ "$status" "$out" "$before" "$(snapshot)"
# ~/.local/bin/colab が uv tool の colab 以外: 何も変えずに止まる
colab_case
rm "$case_home/.local/bin/colab"
printf '#!/bin/sh\n' >"$case_home/.local/bin/colab"
before="$(snapshot)"
run_setup --apply
check 'Colab: colab が uv tool のリンクでなければ止まり、何も変えない' bash -c '[[ "$1" == 1 && "$2" == *"uv tool の colab"* && "$3" == "$4" ]]' _ "$status" "$out" "$before" "$(snapshot)"
# ADC が refresh token のログインでない（SA の鍵など）: 何も変えずに止まる
colab_case
user_key mlbot-colab "$adc"
before="$(snapshot)"
run_setup --apply
check 'Colab: ADC が authorized_user でなければ止まり、何も変えない' bash -c '[[ "$1" == 1 && "$2" == *"authorized_user"* && "$3" == "$4" ]]' _ "$status" "$out" "$before" "$(snapshot)"

# 11. mlbot-colab（mlbot-dev の Colab の job とバケットへの書き込み）の鍵
colab_sa="mlbot-colab@$project.iam.gserviceaccount.com"
write_db() {  # write_db <credentials.db> <消す SA> <残す SA...>: 鍵の形の行を入れ、1 つ目を消す（消した行の中身がファイルに残る）
  python3 - "$@" <<'PY'
import sqlite3, sys
path, gone, *keep = sys.argv[1:]
db = sqlite3.connect(path)
db.execute("PRAGMA secure_delete = OFF")
db.execute("CREATE TABLE IF NOT EXISTS credentials (account_id TEXT PRIMARY KEY, value BLOB)")
for name in (gone, *keep):
    edge = "-----%s PRIVATE" + " KEY-----"
    key = '{"type": "service_account", "private_key": "%s%s-FAKE%s"}' % (edge % "BEGIN", name, edge % "END")
    db.execute("INSERT INTO credentials VALUES (?, ?)", (name, key))
db.commit()
db.execute("DELETE FROM credentials WHERE account_id = ?", (gone,))
db.commit()
PY
}
colab_sa_case() {  # colab_sa_case: 今の dev の形（viewer・deployer は移し終え、mlbot-colab の鍵が作業ユーザーの側にある）
  new_case
  mkdir -p "$case_home/.config/gcloud/configurations"
  printf '[core]\naccount = %s\n' "$colab_sa" >"$case_home/.config/gcloud/configurations/config_mlbot-colab"
  run_setup --apply
  [[ "$status" == 0 ]] || printf '%s\n' "$out" >&2
  colab_key="$case_home/.config/mlbot/colab-sa.json"
  user_key mlbot-colab "$colab_key"
  mkdir -p "$case_home/.config/gcloud/legacy_credentials/$colab_sa" "$case_home/mlbot-dev/src/mlbot/remote"
  echo 'token_file' >"$case_home/mlbot-dev/src/mlbot/remote/colab_backend.py"
  printf '#!/usr/bin/env bash\necho "${FAKE_SESSIONS-[colab] No active sessions found on server.}"; exit "${FAKE_SESSIONS_STATUS:-0}"\n' >"$case_home/.local/bin/colab"
  chmod +x "$case_home/.local/bin/colab"
  : >"$fixture/case$case_no/log"
}
fake_process() {  # fake_process <pid> <引数...>: /proc の作り物
  mkdir -p "$case_root/proc/$1"
  printf '%s\0' "${@:2}" >"$case_root/proc/$1/cmdline"
}
colab_sa_case
write_db "$case_home/.config/dev-deployer/gcloud/credentials.db" dev-deployer
write_db "$case_home/.config/gcloud/credentials.db" dev-infra-viewer
fake_process 10 /usr/bin/zsh -c 'grep mlbot-remote log'
before="$(snapshot)"
run_setup
changes="$(grep -F '(dry-run) ' <<<"$out" | grep -v '^dry-run' || true)"
want="  (dry-run) install -m 0600 $colab_key $case_root/etc/gcp-sa-token/keys/mlbot-colab.json
  (dry-run) systemctl start gcp-sa-token-refresh.service（token を今すぐ作る）
  (dry-run) (issei) CLOUDSDK_CONFIG=$case_home/.config/gcloud gcloud auth revoke $colab_sa（手元の資格情報を消すだけ。GCP の鍵は消えない）
  (dry-run) rm $colab_key（root の側に写した。古い鍵は admin で無効にする）
  (dry-run) (issei) VACUUM $case_home/.config/gcloud/credentials.db（消した鍵の中身が読める形で残っているので、作り直して消す）
  (dry-run) (issei) VACUUM $case_home/.config/dev-deployer/gcloud/credentials.db（消した鍵の中身が読める形で残っているので、作り直して消す）"
check 'mlbot-colab: dry-run の変更は、移す・作る・revoke・rm・VACUUM だけ' test "$changes" = "$want" || diff <(echo "$want") <(echo "$changes") >&2 || true
check 'mlbot-colab: dry-run は何も変えない' bash -c '[[ "$1" == 0 && "$2" == "$3" ]]' _ "$status" "$before" "$(snapshot)"
run_setup --apply
check 'mlbot-colab: --apply は終了コード 0' test "$status" = 0 || printf '%s\n' "$out" >&2
check 'mlbot-colab: 鍵を root の側へ移し、作業ユーザーの側から消す' bash -c '[[ -f "$1/etc/gcp-sa-token/keys/mlbot-colab.json" && ! -e "$2" ]]' _ "$case_root" "$colab_key"
check 'mlbot-colab: gcloud の中の写しも消す' bash -c '! grep -q mlbot-colab "$1/fake_accounts" && [[ ! -e "$1/legacy_credentials/$2" ]]' _ "$case_home/.config/gcloud" "$colab_sa"
check 'mlbot-colab: configuration は残す（shim が token を渡す）' test -f "$case_home/.config/gcloud/configurations/config_mlbot-colab"
check '消した鍵の残りを credentials.db から消す' bash -c '! grep -qa "dev-deployer-FAKE" "$1"' _ "$case_home/.config/dev-deployer/gcloud/credentials.db"
run_setup --apply
check 'mlbot-colab: 2 回目の --apply は変えない' test -z "$(grep -E '^  \+ ' <<<"$out" | grep -v 'systemctl start gcp-sa-token-refresh.service' || true)"
run_setup --uninstall --apply
check 'mlbot-colab: --uninstall は鍵を戻し、mlbot-colab の configuration にだけ入れる' \
  bash -c '[[ "$1" == 0 && "$(stat -c %a "$2")" == 600 && -f "$3/activated.mlbot-colab" ]] && [[ "$(grep -c "configuration mlbot-colab auth activate" "$4")" == 1 ]]' \
  _ "$status" "$colab_key" "$case_home/.config/gcloud" "$fixture/case$case_no/log"
# 生きている行の鍵だけなら VACUUM しない（何度実行しても同じ）
colab_sa_case
write_db "$case_home/.config/dev-deployer/gcloud/credentials.db" gone keep
python3 -c 'import sqlite3, sys; sqlite3.connect(sys.argv[1], isolation_level=None).execute("VACUUM")' "$case_home/.config/dev-deployer/gcloud/credentials.db"
run_setup
check '今ある行の鍵だけなら VACUUM しない' bash -c '! grep -q "VACUUM.*dev-deployer" <<<"$1"' _ "$out"
# 鍵を使っているかもしれないものがあれば、何も変えずに止まる
blocked() {  # blocked <説明> <表示に含まれる文字列>: dry-run は止まる理由を出し、--apply は何も変えずに止まる
  local before
  before="$(snapshot)"
  run_setup
  check "$1: dry-run が理由を出す" bash -c '[[ "$1" == 0 && "$2" == *"$3"* && "$2" == *"--apply はここで止まる"* ]]' _ "$status" "$out" "$2"
  run_setup --apply
  check "$1: --apply は何も変えずに止まる" bash -c '[[ "$1" == 1 && "$2" == *"$3"* && "$4" == "$5" ]]' _ "$status" "$out" "$2" "$before" "$(snapshot)"
}
colab_sa_case; fake_process 21 /w/.venv/bin/python -m mlbot.remote.cli fetch --wait JOB-1
blocked 'mlbot-remote の見張りが動いている' 'PID 21: /w/.venv/bin/python -m mlbot.remote.cli fetch --wait JOB-1'
colab_sa_case; fake_process 22 /w/.venv/bin/python /w/.venv/bin/mlbot-remote run --backend colab
blocked 'mlbot-remote run が動いている' 'PID 22'
colab_sa_case; export FAKE_SESSIONS='[mlbot-2026-a1] m-s-x | Hardware: CPU | Shape: Standard'
blocked 'mlbot の Colab の runtime が動いている' 'Colab の runtime: mlbot-2026-a1'
colab_sa_case; export FAKE_SESSIONS='[?] m-s-x | Hardware: CPU | Shape: Standard'
blocked '名前の分からない runtime がある' 'Colab の runtime: ?'
colab_sa_case; export FAKE_SESSIONS='boom' FAKE_SESSIONS_STATUS=1
blocked 'Colab の一覧を読めない' 'Colab の runtime の一覧を読めない'
colab_sa_case; rm "$case_home/.local/bin/colab"
blocked 'colab が無い' 'が無いか、実行できない'
colab_sa_case
unset FAKE_SESSIONS_STATUS; export FAKE_SESSIONS='[notebook] m-s-x | Hardware: CPU | Shape: Standard'
run_setup
check 'mlbot でない名前の runtime だけなら止まらない' bash -c '! grep -q "ここで止まる" <<<"$1"' _ "$out"
unset FAKE_SESSIONS
colab_sa_case; echo 'key_file only' >"$case_home/mlbot-dev/src/mlbot/remote/colab_backend.py"
blocked 'mlbot-dev の本体が古い' 'token に対応する前の版'
# token で動く版の job（新しいコードの checkout で始めた mlbot-remote と、記録に auth: token がある runtime）は、動いたままでよい
started_process() {  # started_process <pid> <親の pid> <boot からの秒> <引数...>
  fake_process "$1" "${@:4}"
  echo "btime $(($(date +%s) - 1000))" >"$case_root/proc/stat"
  printf '%s (a) b) S %s 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 %s 0\n' "$1" "$2" "$(($3 * $(getconf CLK_TCK)))" >"$case_root/proc/$1/stat"
}
token_job() {  # token_job <checkout>: 新しいコードの checkout（500 秒前に更新）と、その job の記録
  mkdir -p "$1/src/mlbot/remote" "$case_home/mlbot-dev/runs/remote/JOB-3"
  touch -d '500 seconds ago' "$1/src/mlbot/remote/gcs_token.py"
  echo '{"handle": {"session": "mlbot-job-3-a1", "auth": "token"}}' >"$case_home/mlbot-dev/runs/remote/JOB-3/record.json"
}
colab_sa_case; wt="$fixture/case$case_no/wt"; token_job "$wt"
started_process 30 1 600 /usr/bin/uv run mlbot-remote run
started_process 31 30 601 "$wt/.venv/bin/python" "$wt/.venv/bin/mlbot-remote" run
export FAKE_SESSIONS='[mlbot-job-3-a1] m-s-x | Hardware: CPU | Shape: Standard'
run_setup --apply
check 'token で動く版の job が動いていても止まらない' bash -c '[[ "$1" == 0 && ! -e "$2" ]]' _ "$status" "$colab_key" || printf '%s\n' "$out" >&2
colab_sa_case; wt="$fixture/case$case_no/wt"; token_job "$wt"
started_process 32 1 400 "$wt/.venv/bin/python" "$wt/.venv/bin/mlbot-remote" run
blocked '新しいコードにする前に始まった mlbot-remote' 'PID 32'
colab_sa_case; token_job "$fixture/case$case_no/wt"
export FAKE_SESSIONS='[mlbot-job-3-a2] m-s-x | Hardware: CPU | Shape: Standard'
blocked '記録と違う名前の runtime' 'Colab の runtime: mlbot-job-3-a2'
unset FAKE_SESSIONS
# 鍵を移した後は、job が動いていても --apply できる（鍵を使っているものはない）
colab_sa_case; run_setup --apply; fake_process 23 python -m mlbot.remote.cli fetch --wait JOB-2
run_setup --apply
check '鍵を移した後は mlbot-remote が動いていても止まらない' test "$status" = 0
# 新しい鍵を root に渡す
user_key mlbot-colab "$fixture/new-colab-key.json"; printf ' ' >>"$fixture/new-colab-key.json"
run_setup --install-key mlbot-colab --apply <"$fixture/new-colab-key.json"
check '--install-key mlbot-colab で新しい鍵を入れる' bash -c '[[ "$1" == 0 ]] && cmp -s "$2" "$3"' _ "$status" "$fixture/new-colab-key.json" "$case_root/etc/gcp-sa-token/keys/mlbot-colab.json"

# 12. --key-status・--verify-key（admin の rotate-dev-keys.sh が読む。何も変えない）
export GCP_SA_TOKEN_SHIM="$fakes/gcloud"
colab_sa_case
run_setup --key-status mlbot-colab
check '--key-status: 移す前は待つ理由を出す' bash -c '[[ "$1" == 0 && "$2" == *"key_id"$'"'\t\n'"'* && "$2" == *"wait"*"作業ユーザーの側に鍵がまだある"* && "$2" == *"gcloud の中に鍵がまだある"* && "$2" == *$'"'\n'"'end ]]' _ "$status" "$out"
run_setup --apply
before="$(snapshot)"
run_setup --key-status mlbot-colab
check '--key-status: 移した後は鍵の ID と、作業ユーザーの側から移した印だけ' test "$status:$out" = "0:key_id"$'\t'"kid-mlbot-colab"$'\n'"from_user"$'\t'"kid-mlbot-colab"$'\n'"end"
export FAKE_SESSIONS='[mlbot-2026-a1] m-s-x | Hardware: CPU | Shape: Standard'
run_setup --key-status mlbot-colab
check '--key-status: 古い鍵を持つかもしれない runtime があれば待つ' grep -q '^wait.*mlbot-2026-a1' <<<"$out"
run_setup --key-status dev-deployer
check '--key-status: ほかの SA は runtime を見ない' bash -c '! grep -q "^wait" <<<"$1"' _ "$out"
unset FAKE_SESSIONS
run_setup --verify-key mlbot-colab
check '--verify-key: 今の鍵で作った token でなければ失敗する' bash -c '[[ "$1" == 1 && "$2" == *"今の鍵で作ったものではない"* ]]' _ "$status" "$out"
check '--key-status・--verify-key は何も変えない' test "$before" = "$(snapshot)"
for name in mlbot-colab dev-deployer dev-infra-viewer; do
  stat -c %Y "$case_root/etc/gcp-sa-token/keys/$name.json" >"$case_root/run/gcp-sa-token/$name/key_mtime"
done
run_setup --verify-key mlbot-colab
check '--verify-key: token で読めれば成功する' bash -c '[[ "$1" == 0 && "$2" == "OK "*"kid-mlbot-colab"* ]] && grep -q "configuration=mlbot-colab .*storage ls" "$3"' _ "$status" "$out" "$fixture/case$case_no/log"
run_setup --verify-key dev-deployer
check '--verify-key: dev-deployer は自分の設定で読む' bash -c '[[ "$1" == 0 ]] && grep -q "dev-deployer/gcloud .*run jobs list" "$2"' _ "$status" "$fixture/case$case_no/log"
GCP_SA_TOKEN_SHIM=/bin/false run_setup --verify-key dev-infra-viewer
check '--verify-key: 読めなければ失敗する' bash -c '[[ "$1" == 1 && "$2" == *"通らない"* ]]' _ "$status" "$out"
printf '{"type": "service_account", "client_email": "dev-deployer@%s.iam.gserviceaccount.com", "private_key_id": "kid-rotated"}\n' "$project" >"$fixture/rotated.json"
run_setup --install-key dev-deployer --apply <"$fixture/rotated.json"
run_setup --key-status dev-deployer
check '--key-status: admin から渡した鍵には、移した印が付かない' test "$out" = "key_id"$'\t'"kid-rotated"$'\n'"end"
run_setup --key-status nobody
check '--key-status: 知らない名前は断る' test "$status" = 1
unset GCP_SA_TOKEN_SHIM

# 9. dev でないディストリでは止まる
new_case
echo admin >"$case_root/etc/dotfiles-role"
run_setup
check 'dev でなければ止まる' bash -c '[[ "$1" == 1 && "$2" == *"dev ではない"* ]]' _ "$status" "$out"

bash -n "$setup" || ng 'setup-gcp-sa-token.sh の構文'
exit "$failures"
