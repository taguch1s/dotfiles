#!/usr/bin/env bash
# wsl/dev/verify-dev-boundary.sh のうち、本番の SA（prod-infra・infra-planner・prod-deployer-*）の確認を、作り物の HOME で確かめる。
# ほかの確認（役割の印・sudo・/mnt など）はこの環境の実物を見るので、ここでは本番の SA の行だけを見る。
set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
verify="$repository_root/wsl/dev/verify-dev-boundary.sh"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

failures=0
ng() { printf 'NG   %s\n' "$*" >&2; failures=1; }
ok() { printf 'OK   %s\n' "$*"; }

ok_line='OK    本番の SA（prod-infra・infra-planner・prod-deployer-*）の資格情報が ~/.config の下にない'
ng_line='NG    本番の SA（prod-infra・infra-planner・prod-deployer-*）の資格情報が dev にある'
case_no=0
# expect <OK|NG> <説明> <準備のコマンド...>: 新しい HOME で準備してから verify を実行し、prod-deployer の行を見る
expect() {
  local want="$1" description="$2" out
  shift 2
  case_no=$((case_no + 1))
  home="$fixture/case$case_no"
  mkdir -p "$home/.config"
  "$@"
  out="$(HOME="$home" bash "$verify" 2>&1 || true)"
  if [[ "$want" == OK ]] && grep -qxF -- "$ok_line" <<<"$out" && ! grep -qF -- "$ng_line" <<<"$out"; then
    ok "$description"
  elif [[ "$want" == NG ]] && grep -qF -- "$ng_line" <<<"$out" && ! grep -qxF -- "$ok_line" <<<"$out"; then
    ok "$description"
  else
    ng "$description: $(grep -F '本番の SA' <<<"$out" || echo '行がない')"
  fi
}

sa=prod-deployer-app-a@first-impression-490413.iam.gserviceaccount.com
nothing() { :; }
gcloud_config() {
  mkdir -p "$home/.config/gcloud/configurations"
  printf '[core]\naccount = %s\nproject = first-impression-490413\n' "$1" >"$home/.config/gcloud/configurations/config_default"
}
key_file() {
  mkdir -p "$home/.config/$1"
  printf '{"type": "service_account", "client_email": "%s"}\n' "$2" >"$home/.config/$1/key.json"
}
credentials_db() {
  mkdir -p "$home/.config/$1"
  python3 -c 'import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE credentials (account_id TEXT PRIMARY KEY, value BLOB)")
db.execute("INSERT INTO credentials VALUES (?, ?)", (sys.argv[2], b"{}"))
db.commit()' "$home/.config/$1/credentials.db" "$2"
}
legacy() { mkdir -p "$home/.config/gcloud/legacy_credentials/$1"; }

expect OK '~/.config に何もなければ OK' nothing
expect OK 'dev-infra-viewer の設定・鍵だけなら OK' bash -c 'mkdir -p "$1/.config/gcloud/configurations" "$1/.config/dev-infra"
  printf "[core]\naccount = dev-infra-viewer@p.iam.gserviceaccount.com\n" >"$1/.config/gcloud/configurations/config_default"
  printf "{\"client_email\": \"dev-infra-viewer@p.iam.gserviceaccount.com\"}\n" >"$1/.config/dev-infra/gcp-viewer-key.json"' _ "$fixture/case$((case_no + 1))"
expect OK 'dev-deployer の専用の設定・鍵だけなら OK' bash -c 'mkdir -p "$1/.config/dev-deployer/gcloud/configurations"
  printf "[core]\naccount = dev-deployer@p.iam.gserviceaccount.com\n" >"$1/.config/dev-deployer/gcloud/configurations/config_default"
  printf "{\"client_email\": \"dev-deployer@p.iam.gserviceaccount.com\"}\n" >"$1/.config/dev-deployer/gcp-deployer-key.json"' _ "$fixture/case$((case_no + 1))"
expect NG 'gcloud の設定の account が prod-deployer なら NG' gcloud_config "$sa"
expect NG '~/.config の下の鍵の client_email が prod-deployer なら NG' key_file somewhere/deep "$sa"
expect NG '別の gcloud の設定（credentials.db）に prod-deployer があれば NG' credentials_db hc-remote/gcloud "$sa"
expect NG '既定の gcloud の credentials.db に prod-deployer があれば NG' credentials_db gcloud "$sa"
expect NG 'legacy_credentials に prod-deployer があれば NG' legacy "$sa"

infra_sa=prod-infra@first-impression-490413.iam.gserviceaccount.com
planner_sa=infra-planner@first-impression-490413.iam.gserviceaccount.com
expect NG 'gcloud の設定の account が prod-infra なら NG' gcloud_config "$infra_sa"
expect NG '~/.config の下の鍵の client_email が prod-infra なら NG' key_file somewhere/deep "$infra_sa"
expect NG 'credentials.db に prod-infra があれば NG' credentials_db hc-remote/gcloud "$infra_sa"
expect NG 'legacy_credentials に prod-infra があれば NG' legacy "$infra_sa"
expect NG 'gcloud の設定の account が infra-planner なら NG' gcloud_config "$planner_sa"
expect NG '~/.config の下の鍵の client_email が infra-planner なら NG' key_file somewhere/deep "$planner_sa"
expect NG 'credentials.db に infra-planner があれば NG' credentials_db gcloud "$planner_sa"
expect NG 'legacy_credentials に infra-planner があれば NG' legacy "$planner_sa"
expect OK '名前の一部が似ているだけ（my-prod-infra）なら OK' gcloud_config my-prod-infra@p.iam.gserviceaccount.com

bash -n "$verify" || ng 'verify-dev-boundary.sh の構文'
exit "$failures"
