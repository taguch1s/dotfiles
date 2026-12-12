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

# Issue #107: 作業ユーザーが読める期限の長い資格情報はどれも NG（例外なし）、token の設定・置き場所の確認。
# expect_line <OK|NG|WARN|last>（last は最後の行） <行に含まれる文字列> <説明> <準備のコマンド...>: 新しい HOME・token の置き場所で verify を実行する
expect_line() {
  local want="$1" text="$2" description="$3" out
  shift 3
  case_no=$((case_no + 1))
  home="$fixture/case$case_no"
  tokens="$home/run/gcp-sa-token"
  etc="$home/etc/gcp-sa-token"
  mkdir -p "$home/.config" "$etc/keys" "$tokens"
  chmod 700 "$etc/keys"
  "$@"
  out="$(PATH="${verify_path:-$PATH}" HOME="$home" GCP_SA_TOKEN_DIR="$tokens" GCP_SA_TOKEN_KEYS_DIR="$etc/keys" bash "$verify" 2>&1 || true)"
  chmod -R u+rwx "$home/etc" 2>/dev/null || true
  if [[ "$want" == last ]]; then
    if [[ "$(tail -n 1 <<<"$out")" == *"$text"* ]]; then ok "$description"; else ng "$description: $(tail -n 1 <<<"$out")"; fi
  elif grep -E "^$want +" <<<"$out" | grep -qF -- "$text"; then
    ok "$description"
  else
    ng "$description: $(grep -F -- "$text" <<<"$out" || echo "「$text」の行がない")"
  fi
}
viewer=dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com
filler() { printf "%${1}s" '' | tr ' ' "${2:-A}"; }  # filler <字数> [字]: このファイル自身が鍵・token の形に見えないよう、その場で作る
sa_key() {  # sa_key <ホームの中の path> <SA>: SA の鍵の形（中身は作り物）
  mkdir -p "$(dirname "$home/$1")"
  printf '{"type": "service_account", "client_email": "%s", "private_key": "-----BEGIN %s KEY-----\\n%s\\n-----END %s KEY-----\\n"}\n' \
    "$2" PRIVATE "$(filler 64)" PRIVATE >"$home/$1"
}
refresh_file() {  # refresh_file <ホームの中の path> <前の文字列> <区切り（// か %2F%2F）>: refresh token の形が書かれたファイル
  mkdir -p "$(dirname "$home/$1")"
  printf '%s1%s0e%s\n' "$2" "$3" "$(filler 90 x)" >"$home/$1"
}
aws_cache() {  # aws_cache <login|sso> <JSON>
  mkdir -p "$home/.aws/$1/cache"
  printf '%s\n' "$2" >"$home/.aws/$1/cache/0fb6.json"
}
token_config() {  # token_config <設定ディレクトリ> <token のファイル>
  mkdir -p "$1/configurations"
  printf '[auth]\naccess_token_file = %s\n' "$2" >"$1/configurations/config_default"
}
make_token() {  # make_token <名前> <残り秒> <鍵の日数> <mode>
  mkdir -p "$tokens/$1"
  printf 'ya29.fake' >"$tokens/$1/token"
  chmod "$4" "$tokens/$1/token"
  echo $(($(date +%s) + $2)) >"$tokens/$1/expiry"
  echo $(($(date +%s) - $3 * 86400)) >"$tokens/$1/key_mtime"
}
expect_line NG 'SA の鍵 がある: ' '作業ユーザーが読める SA の鍵のファイルは NG' sa_key .config/dev-infra/gcp-viewer-key.json "$viewer"
expect_line NG '.config/mlbot/colab-sa.json（mlbot-colab の鍵' 'mlbot-colab の鍵も NG（例外にしない）' sa_key .config/mlbot/colab-sa.json mlbot-colab@p
expect_line NG '.config/gsc-mcp/search-console-sa.json（Codex の MCP' 'gsc-mcp の鍵も NG（例外にしない）' sa_key .config/gsc-mcp/search-console-sa.json x-compute@p
# agy のログインの形（agy 1.5.30 が読む JSON。docs/antigravity-cli.md）
agy_token=.gemini/antigravity-cli/antigravity-oauth-token
expect_line NG "$agy_token（Antigravity CLI（agy）のログイン" 'Antigravity CLI のログインは NG で、消し方を出す' \
  refresh_file "$agy_token" '{"auth_method":"consumer","token":{"refresh_token":"' //
expect_line last '読める（1 か所）' 'Antigravity CLI のログインも最後の行に数える' \
  refresh_file "$agy_token" '{"auth_method":"consumer","token":{"refresh_token":"' //
agy_token_unified=.gemini/antigravity-cli/antigravity-oauth-token-unified
expect_line NG "$agy_token_unified（Antigravity CLI（agy）のログイン" 'Antigravity CLI 1.5.30 の unified ログインも NG で、消し方を出す' \
  refresh_file "$agy_token_unified" '{"auth_method":"consumer","token":{"refresh_token":"' //
# 決まった場所でなくても、中身で見つける
expect_line NG 'work/notes/key copy.txt' 'ホームのどこにあっても、名前が違っても SA の鍵は NG' sa_key 'work/notes/key copy.txt' "$viewer"
expect_line NG '.claude/projects/x.jsonl' '会話の記録に書かれた refresh token は NG' refresh_file .claude/projects/x.jsonl '{"text": "refresh_token=' //
expect_line NG '.local/state/x.log' 'URL の形（1%2F%2F）の refresh token も NG' refresh_file .local/state/x.log 'grant_type=refresh_token&refresh_token=' %2F%2F
expect_line last '読める（1 か所）。目標に届いていない' '鍵が 1 つでもあれば、最後の行は「読める」' sa_key some/where.json "$viewer"
expect_line last '読めない。目標に届いている' '期限の長い資格情報が無ければ、最後の行は「読めない」' nothing
expect_line OK 'SA の鍵も Google の refresh token も AWS の access key も書かれていない' 'base64 の途中の 1// は refresh token と取り違えない' refresh_file report.html 'data:image/png;base64,iVBORw0' //
expect_line OK 'SA の鍵も Google の refresh token も AWS の access key も書かれていない' '依存・キャッシュの中は見ない' sa_key .cache/uv/x/key.json "$viewer"
expect_line OK 'SA の鍵も Google の refresh token も AWS の access key も書かれていない' '名前が似ているだけの公開鍵の話は NG にしない' \
  bash -c 'printf "type service_account, private_key is -----BEGIN %s KEY----- and so on\n" PRIVATE >"$1/memo.md"' _ "$fixture/case$((case_no + 1))"
# ホームの外を指すリンクの先も見る
expect_line NG 'linked.json' 'ホームの外の鍵を指すリンクは NG' bash -c 'mkdir -p "$2"; printf "%s" "$3" >"$2/k.json"; ln -s "$2/k.json" "$1/linked.json"' \
  _ "$fixture/case$((case_no + 1))" "$fixture/outside-home" "{\"type\": \"service_account\", \"private_key\": \"-----BEGIN $(printf PRIVATE) KEY-----\\n$(filler 64)\"}"
# AWS
aws_key_file() {  # aws_key_file <AKIA|ASIA>: ~/.aws の外に書かれた access key の形
  mkdir -p "$home/work"
  printf 'AWS_ACCESS_KEY_ID=%s%s\nAWS_SECRET_ACCESS_KEY=%s\n' "$1" "$(filler 16 B)" "$(filler 40 c)" >"$home/work/.env"
}
expect_line NG 'work/.env' '~/.aws の外に書かれた AWS の期限のない access key も NG' aws_key_file AKIA
expect_line last '読める（1 か所）' '~/.aws の外の AWS の access key も最後の行に数える' aws_key_file AKIA
expect_line last '読めない。目標に届いている' 'AWS の一時の鍵（ASIA）は数えない' aws_key_file ASIA
expect_line NG 'AWS のログインの refresh token がある' 'aws login の cache に refresh token があれば NG' aws_cache login '{"accessToken": {}, "refreshToken": "r"}'
expect_line NG 'aws logout --all で消す' 'aws login の消し方を出す' aws_cache login '{"accessToken": {}, "refreshToken": "r"}'
expect_line last '読める（1 か所）' 'AWS の refresh token も最後の行に数える' aws_cache login '{"refreshToken": "r"}'
expect_line OK '~/.aws に refresh token も期限のない access key もない' 'refresh token の無い cache は NG にしない' aws_cache login '{"accessToken": {"accessKeyId": "x"}}'
expect_line NG '期限のない access key がある' 'session token の無い access key は NG' \
  bash -c 'mkdir -p "$1/.aws"; printf "[default]\naws_access_key_id = x\naws_secret_access_key = y\n" >"$1/.aws/credentials"' _ "$fixture/case$((case_no + 1))"
expect_line NG '.aws' '読めない形の credentials は NG' bash -c 'mkdir -p "$1/.aws"; printf "broken\n" >"$1/.aws/credentials"' _ "$fixture/case$((case_no + 1))"
expect_line NG 'gcloud の中に SA の鍵がある' '既定の gcloud の legacy_credentials に dev-infra-viewer があれば NG' legacy "$viewer"
expect_line NG 'gcloud の中に SA の鍵がある' '既定の gcloud の mlbot-colab も NG（例外にしない）' legacy mlbot-colab@first-impression-490413.iam.gserviceaccount.com
expect_line NG 'gcloud の中に SA の鍵がある' 'deploy の gcloud の credentials.db に dev-deployer があれば NG' \
  credentials_db dev-deployer/gcloud dev-deployer@first-impression-490413.iam.gserviceaccount.com
expect_line OK 'gcloud の中に SA の鍵もユーザー本人の資格情報もない' 'access_tokens.db の SA（1 時間の token の写し）は NG にしない' \
  bash -c 'mkdir -p "$1/.config/gcloud"; python3 -c "import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute(\"CREATE TABLE access_tokens (account_id TEXT PRIMARY KEY, access_token TEXT, token_expiry TIMESTAMP, rapt_token TEXT, id_token TEXT)\")
db.execute(\"INSERT INTO access_tokens (account_id) VALUES (?)\", (sys.argv[2],))
db.commit()" "$1/.config/gcloud/access_tokens.db" "$2"' _ "$fixture/case$((case_no + 1))" "$viewer"
expect_line NG 'ユーザー本人のもの' 'ユーザー本人の ADC は NG' \
  bash -c 'mkdir -p "$1/.config/gcloud"; printf "{\"type\": \"authorized_user\"}" >"$1/.config/gcloud/application_default_credentials.json"' _ "$fixture/case$((case_no + 1))"
expect_line NG 'gcloud の設定に auth/access_token_file がある' '既定の gcloud の設定に token のファイルがあれば NG（鍵を渡す呼び出しより優先される）' \
  token_config "$fixture/case$((case_no + 1))/.config/gcloud" /run/gcp-sa-token/dev-infra-viewer/token
expect_line NG 'gcloud の設定に auth/access_token_file がある' 'deploy の gcloud の設定に token のファイルがあれば NG' \
  token_config "$fixture/case$((case_no + 1))/.config/dev-deployer/gcloud" /run/gcp-sa-token/dev-deployer/token
mkdir -p "$fixture/shim-bin" "$fixture/plain-bin"
ln -s "$repository_root/.local/bin/gcloud" "$fixture/shim-bin/gcloud"
printf '#!/bin/sh\n' >"$fixture/plain-bin/gcloud"; chmod +x "$fixture/plain-bin/gcloud"
verify_path="$fixture/shim-bin:$fixture/plain-bin:/usr/bin:/bin"
expect_line OK 'PATH で最初の gcloud は token を渡す shim' 'PATH で最初の gcloud が shim なら OK' make_token dev-deployer 3000 1 640
verify_path="$fixture/plain-bin:$fixture/shim-bin:/usr/bin:/bin"
expect_line WARN 'PATH で最初の gcloud が token を渡す shim ではない' 'PATH で最初の gcloud が shim でなければ WARN' make_token dev-deployer 3000 1 640
unset verify_path
expect_line OK 'token dev-deployer の残りは' '残りのある token は OK' make_token dev-deployer 3000 1 640
expect_line WARN 'token dev-deployer の期限が切れている' '期限の切れた token は WARN' make_token dev-deployer -5 1 640
expect_line NG 'token がほかのユーザーにも読める' 'ほかのユーザーに読める token は NG' make_token dev-deployer 3000 1 644
expect_line WARN 'SA の鍵 dev-deployer が 120 日前のもの' '90 日より古い root の鍵は WARN' make_token dev-deployer 3000 120 640
expect_line NG 'root の鍵の置き場所が作業ユーザーから読める' '作業ユーザーが読める鍵の置き場所は NG' nothing
expect_line OK 'root の鍵の置き場所は作業ユーザーから読めない' '鍵の置き場所が読めなければ OK' \
  bash -c 'chmod 000 "$1/etc/gcp-sa-token"' _ "$fixture/case$((case_no + 1))"
expect_line WARN '仕組みが入っていない' '仕組みを入れていなければ WARN' bash -c 'rm -rf "$1/etc"' _ "$fixture/case$((case_no + 1))"

# Issue #110: ユーザー本人のログイン（Colab 用）を root に移した後の確認
expect_line NG '.config/gcloud/logs/2026.12.06/x.log' 'gcloud のログに refresh token の形の文字列があれば NG' refresh_file .config/gcloud/logs/2026.12.06/x.log 'body refresh_token=' //
expect_line OK 'SA の鍵も Google の refresh token も AWS の access key も書かれていない' '1 時間の token だけなら OK' \
  bash -c 'mkdir -p "$1/.config/colab-cli"; printf "{\"token\": \"ya29.short\"}" >"$1/.config/colab-cli/sessions.json"' _ "$fixture/case$((case_no + 1))"
expect_line OK 'ユーザー本人のログイン colab-user（Colab 用）は root の側にあり' 'root の側のログインは鍵の古さの WARN にしない' make_token colab-user 3000 200 640
mkdir -p "$fixture/colab-bin" "$fixture/plain-colab-bin"
ln -s "$repository_root/.local/bin/colab" "$fixture/colab-bin/colab"
printf '#!/bin/sh\n' >"$fixture/plain-colab-bin/colab"; chmod +x "$fixture/plain-colab-bin/colab"
verify_path="$fixture/colab-bin:$fixture/plain-colab-bin:/usr/bin:/bin"
expect_line OK 'PATH で最初の colab は token で動かす wrapper' 'ログインを移した後、PATH で最初の colab が wrapper なら OK' make_token colab-user 3000 1 640
verify_path="$fixture/plain-colab-bin:$fixture/colab-bin:/usr/bin:/bin"
expect_line WARN 'PATH で最初の colab が token で動かす wrapper ではない' 'ログインを移した後、PATH で最初の colab が wrapper でなければ WARN' make_token colab-user 3000 1 640
unset verify_path

bash -n "$verify" || ng 'verify-dev-boundary.sh の構文'
exit "$failures"
