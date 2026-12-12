#!/usr/bin/env bash
# .local/bin/gcloud（呼び出し元が自分の資格情報を渡さないときだけ、root が作る token を環境変数で渡す。
# 残りが短ければ root の作り直しを socket で頼む）を、作り物の本物の gcloud・token の置き場所・socket で確かめる
# （Issue #107）。unix ソケットを使う。
set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
fixture="$(mktemp -d)"
server_pid=""
cleanup() { [[ -z "$server_pid" ]] || kill "$server_pid" 2>/dev/null || true; rm -rf "$fixture"; }
trap cleanup EXIT

failures=0
ng() { printf 'NG   %s\n' "$*" >&2; failures=1; }
ok() { printf 'OK   %s\n' "$*"; }

mkdir -p "$fixture/shim" "$fixture/real" "$fixture/tokens"
ln -s "$repository_root/.local/bin/gcloud" "$fixture/shim/gcloud"
cat >"$fixture/real/gcloud" <<'EOF'
#!/usr/bin/env bash
printf 'REAL token=%s project=%s args=%s\n' "${CLOUDSDK_AUTH_ACCESS_TOKEN_FILE:-}" "${CLOUDSDK_CORE_PROJECT:-}" "$*"
EOF
chmod +x "$fixture/real/gcloud"
tokens="$fixture/tokens"
socket="$fixture/refresh.sock"
log="$fixture/socket.log"
viewer="$tokens/dev-infra-viewer/token"
deployer="$tokens/dev-deployer/token"

# 作り直しの socket の作り物: 繋がれたら mode に従って token を作り直し、1 行を返す
start_server() {  # start_server <ok|fail|silent>
  stop_server
  python3 - "$socket" "$tokens" "$log" "$1" <<'PY' &
import os, socket, sys, time
path, tokens, log, mode = sys.argv[1:]
if os.path.exists(path):
    os.unlink(path)
server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(path)
server.listen(4)
while True:
    conn, _ = server.accept()
    with open(log, "a") as handle:
        handle.write("connected\n")
    if mode == "silent":
        time.sleep(30)
    elif mode == "ok":
        for name in os.listdir(tokens):
            with open(os.path.join(tokens, name, "expiry"), "w") as handle:
                handle.write(f"{int(time.time()) + 3599}\n")
        conn.sendall(b"ok\n")
    else:
        conn.sendall(b"failed dev-infra-viewer\n")
    conn.close()
PY
  server_pid=$!
  for _ in $(seq 50); do [[ -S "$socket" ]] && return; sleep 0.1; done
  ng 'socket の作り物が起動しない'
}
stop_server() { [[ -z "$server_pid" ]] || { kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; }; server_pid=""; rm -f "$socket"; }

make_token() {  # make_token <名前> <残り秒>
  mkdir -p "$tokens/$1"
  printf 'ya29.fake' >"$tokens/$1/token"
  printf '%s\n' "$(($(date +%s) + $2))" >"$tokens/$1/expiry"
}
make_config() {  # make_config <設定ディレクトリ> [account]: 入れた後の形（auth/access_token_file は書かない）
  mkdir -p "$1/configurations"
  printf 'default' >"$1/active_config"
  { printf '[core]\nproject = p\n'; [[ -z "${2:-}" ]] || printf 'account = %s\n' "$2"; } >"$1/configurations/config_default"
}

home="$fixture/home"
shim() {  # 作り物の HOME・PATH で shim を動かす。標準出力と標準エラーをまとめて返す
  env -i PATH="$fixture/shim:$fixture/real:/usr/bin:/bin" HOME="$home" GCP_SA_TOKEN_DIR="$tokens" \
    GCP_SA_TOKEN_SOCKET="$socket" GCP_SA_TOKEN_WAIT=3 "$@" 2>&1
}
connections() { [[ -f "$log" ]] && wc -l <"$log" || echo 0; }

# 1. 仕組みを入れる前（token のディレクトリがない）: 何も渡さず、socket にも繋がない
rm -rf "$home"; make_config "$home/.config/gcloud"; rm -f "$log"; start_server ok
out="$(shim gcloud run jobs list)"
[[ "$out" == "REAL token= project= args=run jobs list" && "$(connections)" == 0 ]] \
  && ok '入れる前はそのまま渡す' || ng "入れる前: $out / 接続 $(connections)"

# 2. 既定の設定・残りが十分: viewer の token を環境変数で渡し、socket に繋がない
make_token dev-infra-viewer 3000; rm -f "$log"
out="$(shim gcloud storage ls)"
[[ "$out" == "REAL token=$viewer project= args=storage ls" && "$(connections)" == 0 ]] \
  && ok '既定の設定には viewer の token を渡す' || ng "既定の設定: $out / 接続 $(connections)"

# 2b. 設定の account が viewer の SA（入れた後に残っている形）でも渡す
make_config "$home/.config/gcloud" dev-infra-viewer@first-impression-490413.iam.gserviceaccount.com
out="$(shim gcloud storage ls)"
[[ "$out" == "REAL token=$viewer project= args=storage ls" ]] && ok 'account が viewer の SA なら渡す' || ng "account が viewer: $out"

# 3. 残りが短い token: 作り直しを頼み、作り直された後に本物を動かす（警告なし）
make_token dev-infra-viewer 600; rm -f "$log"
out="$(shim gcloud storage ls)"
left=$(($(cat "$tokens/dev-infra-viewer/expiry") - $(date +%s)))
[[ "$out" == "REAL token=$viewer project= args=storage ls" && "$(connections)" == 1 && $left -gt 3000 ]] \
  && ok '残りが短ければ作り直してから動かす' || ng "残りが短い: $out / 接続 $(connections) / 残り $left"

# 4. 期限切れで作り直しも失敗: 本物を動かさず、理由を出して終了コード 1
make_token dev-infra-viewer -10; start_server fail; rm -f "$log"
status=0; out="$(shim gcloud storage ls)" || status=$?
[[ $status == 1 && "$out" != *REAL* && "$out" == *"作り直せなかった"* && "$out" == *"failed dev-infra-viewer"* ]] \
  && ok '期限切れで作り直せなければ止まる' || ng "期限切れ・作り直し失敗: status=$status $out"

# 5. 残りが短く作り直しが失敗: 残りがあるうちは警告して動かす
make_token dev-infra-viewer 600
out="$(shim gcloud storage ls)"
[[ "$out" == *"残りが"*"のまま動かす"* && "$out" == *"REAL token=$viewer"* ]] \
  && ok '作り直せなくても残りがあれば警告して動かす' || ng "残りがあるときの失敗: $out"

# 6. 入れてあるのに token も socket も無い: 止まって手順を出す
stop_server; rm -f "$viewer" "$tokens/dev-infra-viewer/expiry"
status=0; out="$(shim gcloud storage ls)" || status=$?
[[ $status == 1 && "$out" == *"setup-gcp-sa-token.sh"* ]] \
  && ok 'token も socket も無ければ止まって手順を出す' || ng "token が無い: status=$status $out"

# 7. 返事のない socket: GCP_SA_TOKEN_WAIT（ここでは 3 秒）で諦める
make_token dev-infra-viewer -10; start_server silent
start=$(date +%s); status=0; out="$(shim gcloud storage ls)" || status=$?; took=$(($(date +%s) - start))
[[ $status == 1 && $took -le 6 ]] && ok "返事がなければ待ちの上限で止まる（${took} 秒）" || ng "返事がない: status=$status ${took} 秒 $out"
start_server ok

# 8. CLOUDSDK_CONFIG が dev-deployer の設定（deploy）: dev-deployer の token を渡す。既定の token には左右されない
make_config "$home/.config/dev-deployer/gcloud"; make_token dev-deployer 600; make_token dev-infra-viewer 3000; rm -f "$log"
out="$(shim CLOUDSDK_CONFIG="$home/.config/dev-deployer/gcloud" gcloud builds submit)"
left=$(($(cat "$tokens/dev-deployer/expiry") - $(date +%s)))
[[ "$out" == "REAL token=$deployer project= args=builds submit" && "$(connections)" == 1 && $left -gt 3000 ]] \
  && ok 'dev-deployer の設定には dev-deployer の token を渡す' || ng "dev-deployer: $out / 接続 $(connections) / 残り $left"

# 9. 呼び出し元が渡した token（フラグ・環境変数）は替えずに、残りだけ確かめる
make_token dev-deployer 600; rm -f "$log"
out1="$(shim gcloud run jobs list "--access-token-file=$deployer")"
make_token dev-deployer 600
out2="$(shim CLOUDSDK_AUTH_ACCESS_TOKEN_FILE="$deployer" gcloud run jobs list)"
[[ "$(connections)" == 2 && "$out1" == "REAL token= project= args=run jobs list --access-token-file=$deployer" \
  && "$out2" == "REAL token=$deployer project= args=run jobs list" ]] \
  && ok '呼び出し元の token は替えずに確かめる' || ng "呼び出し元の token: $out1 / $out2 / 接続 $(connections)"

# 10. 呼び出し元が自分の資格情報を渡すと、token を渡さず、確かめもしない（viewer の token が期限切れでも止まらない）
make_config "$home/.config/gcloud"
printf '[core]\naccount = x@first-impression-490413.iam.gserviceaccount.com\n' >"$home/.config/gcloud/configurations/config_other"
make_token dev-infra-viewer -10; stop_server; rm -f "$log"
own_cases=(
  'CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE=/k.json gcloud storage ls'
  'gcloud --credential-file-override=/k.json storage ls'
  'gcloud --credential-file-override /k.json storage ls'
  'gcloud --account x@y storage ls'
  'gcloud --impersonate-service-account=x@y storage ls'
  'CLOUDSDK_CORE_ACCOUNT=x@y gcloud storage ls'
  'CLOUDSDK_AUTH_IMPERSONATE_SERVICE_ACCOUNT=x@y gcloud storage ls'
  'gcloud --configuration other storage ls'
  'gcloud --configuration=typo storage ls'
  'CLOUDSDK_ACTIVE_CONFIG_NAME=other gcloud storage ls'
  "CLOUDSDK_CONFIG=$home/.config/mlbot/gcloud gcloud logging write l m"
  'gcloud auth application-default print-access-token'
  'gcloud --user-output-enabled false auth application-default print-access-token'
  'gcloud --flags-file=/f.yaml storage ls'
  'gcloud --flags-file /f.yaml storage ls'
  'gcloud storage ls --account=x@y'
  'gcloud storage ls --access-token-file=/other/token'
)
for case in "${own_cases[@]}"; do
  read -r -a words <<<"$case"
  status=0; out="$(shim "${words[@]}")" || status=$?
  [[ $status == 0 && "$out" == "REAL token= project="* ]] && ok "自分の資格情報なら渡さない: $case" || ng "自分の資格情報: $case → status=$status $out"
done
# active_config（gcloud config configurations activate）で別の設定を選んでいる
printf 'other' >"$home/.config/gcloud/active_config"
out="$(shim gcloud storage ls)"
[[ "$out" == "REAL token= project= args=storage ls" ]] && ok 'active_config が別の設定なら渡さない' || ng "active_config: $out"
# 既定の設定の account をユーザーが別の主体にしている
make_config "$home/.config/gcloud" mlbot-colab@first-impression-490413.iam.gserviceaccount.com
out="$(shim gcloud storage ls)"
[[ "$out" == "REAL token= project= args=storage ls" ]] && ok '設定の account が別の主体なら渡さない' || ng "設定の account: $out"
# 既定の設定に鍵・なりすまし・token がある
for key in credential_file_override impersonate_service_account access_token_file; do
  make_config "$home/.config/gcloud"
  printf '[auth]\n%s = /x\n' "$key" >>"$home/.config/gcloud/configurations/config_default"
  out="$(shim gcloud storage ls)"
  [[ "$out" == "REAL token= project= args=storage ls" ]] && ok "設定に $key があれば渡さない" || ng "設定の $key: $out"
done
make_config "$home/.config/gcloud"

# 10a. -- より後（ssh などに渡す引数）は見ない: 呼び出し元の資格情報と数えず、token を渡す
make_token dev-infra-viewer 3000
out="$(shim gcloud compute ssh vm -- --account=x)"
[[ "$out" == "REAL token=$viewer project= args=compute ssh vm -- --account=x" ]] && ok '-- より後の引数は見ない' || ng "-- の後: $out"
make_token dev-infra-viewer -10

# PATH にこのスクリプトの写しが 2 つあっても（別の worktree の .local/bin）、本物の gcloud を動かす
mkdir -p "$fixture/copy"
cp "$repository_root/.local/bin/gcloud" "$fixture/copy/gcloud"
out="$(shim "PATH=$fixture/copy:$fixture/shim:$fixture/real:/usr/bin:/bin" timeout 10 gcloud version 2>&1)" || true
[[ "$out" == "REAL "*" args=version" ]] && ok 'shim の写しが PATH に 2 つあっても本物の gcloud を動かす' || ng "shim の写し: $out"

# 10c. 既定の設定のディレクトリの configuration mlbot-colab（バケットへの書き込み）には mlbot-colab の token を渡す
colab_sa_token="$tokens/mlbot-colab/token"
colab_account=mlbot-colab@first-impression-490413.iam.gserviceaccount.com
printf '[core]\naccount = %s\nproject = p\n' "$colab_account" >"$home/.config/gcloud/configurations/config_mlbot-colab"
out="$(shim gcloud storage cp --configuration=mlbot-colab a gs://b)"
[[ "$out" == "REAL token= project= args=storage cp --configuration=mlbot-colab a gs://b" ]] \
  && ok 'mlbot-colab の鍵を移す前は何も渡さない（gcloud の中の鍵で動く）' || ng "mlbot-colab（移す前）: $out"
make_token mlbot-colab 3000
for case in \
  'gcloud storage cp --configuration=mlbot-colab a gs://b' \
  'gcloud --configuration mlbot-colab storage ls' \
  'CLOUDSDK_ACTIVE_CONFIG_NAME=mlbot-colab gcloud storage ls'; do
  read -r -a words <<<"$case"
  out="$(shim "${words[@]}")"
  [[ "$out" == "REAL token=$colab_sa_token project= "* ]] && ok "mlbot-colab の token を渡す: $case" || ng "mlbot-colab: $case → $out"
done
printf 'mlbot-colab' >"$home/.config/gcloud/active_config"
out="$(shim gcloud storage ls)"
[[ "$out" == "REAL token=$colab_sa_token project= args=storage ls" ]] && ok 'active_config が mlbot-colab なら mlbot-colab の token を渡す' || ng "active_config mlbot-colab: $out"
printf 'default' >"$home/.config/gcloud/active_config"
for case in \
  'CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE=/k.json gcloud --configuration=mlbot-colab storage ls' \
  'gcloud --configuration=mlbot-colab --account=x@y storage ls' \
  "CLOUDSDK_CONFIG=$home/.config/dev-deployer/gcloud gcloud --configuration=mlbot-colab storage ls"; do
  read -r -a words <<<"$case"
  out="$(shim "${words[@]}")"
  [[ "$out" == "REAL token= project= "* ]] && ok "mlbot-colab の token を渡さない: $case" || ng "mlbot-colab と自分の資格情報: $case → $out"
done
# 選んだ configuration の中身（account・鍵）を見る。default の中身ではない
printf '[core]\naccount = x@first-impression-490413.iam.gserviceaccount.com\n' >"$home/.config/gcloud/configurations/config_mlbot-colab"
out="$(shim gcloud --configuration=mlbot-colab storage ls)"
[[ "$out" == "REAL token= project= "* ]] && ok 'configuration mlbot-colab の account が別の主体なら渡さない' || ng "mlbot-colab の account: $out"
printf '[auth]\ncredential_file_override = /x\n' >"$home/.config/gcloud/configurations/config_mlbot-colab"
out="$(shim gcloud --configuration=mlbot-colab storage ls)"
[[ "$out" == "REAL token= project= "* ]] && ok 'configuration mlbot-colab に鍵があれば渡さない' || ng "mlbot-colab の鍵: $out"
rm "$home/.config/gcloud/configurations/config_mlbot-colab"

# 10b. token を使わないコマンド（config・version）は、期限が切れていても確かめずに動かす
status=0; out="$(shim gcloud --project p config get account)" || status=$?
[[ $status == 0 && "$out" == "REAL token= project= args=--project p config get account" ]] \
  && ok 'token を使わないコマンドは確かめない' || ng "token を使わないコマンド: status=$status $out"
start_server ok

# 11. sandbox（~/.config/gcloud が読めない）: 読み取り専用の token と project を環境変数で渡す
rm -rf "$home/.config/gcloud"; make_token dev-infra-viewer 3000
out="$(shim gcloud run jobs list)"
[[ "$out" == "REAL token=$viewer project=first-impression-490413 args=run jobs list" ]] \
  && ok 'sandbox では dev-infra-viewer の token を環境変数で渡す' || ng "sandbox: $out"
# sandbox で configuration mlbot-colab を明示した呼び出しには、mlbot-colab の token を渡す
make_token mlbot-colab 3000
out="$(shim gcloud storage cp --configuration=mlbot-colab a gs://b)"
[[ "$out" == "REAL token=$colab_sa_token project=first-impression-490413 args=storage cp --configuration=mlbot-colab a gs://b" ]] \
  && ok 'sandbox でも --configuration=mlbot-colab には mlbot-colab の token を渡す' || ng "sandbox と mlbot-colab: $out"
out="$(shim gcloud --configuration=other storage ls)"
[[ "$out" == "REAL token= project= "* ]] && ok 'sandbox で知らない configuration には渡さない' || ng "sandbox と other: $out"
# sandbox でも、鍵を渡す呼び出しには渡さない
out="$(shim CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE=/k.json gcloud storage ls)"
[[ "$out" == "REAL token= project= args=storage ls" ]] && ok 'sandbox でも鍵を渡す呼び出しには渡さない' || ng "sandbox と鍵: $out"
# sandbox で dev-deployer の設定が読めない: dev-deployer の token は渡さない（sandbox で渡すのは読み取り専用だけ）
rm -rf "$home/.config/dev-deployer/gcloud"; make_token dev-deployer 3000
out="$(shim CLOUDSDK_CONFIG="$home/.config/dev-deployer/gcloud" gcloud run jobs list)"
[[ "$out" == "REAL token= project= args=run jobs list" ]] && ok 'sandbox では dev-deployer の token を渡さない' || ng "sandbox と dev-deployer: $out"

# 12. 本物の gcloud を探すとき、自分自身（リンク）を飛ばす
out="$(env -i PATH="$fixture/shim:$fixture/shim:$fixture/real:/usr/bin:/bin" HOME="$fixture/empty" GCP_SA_TOKEN_DIR="$fixture/none" gcloud version 2>&1)"
[[ "$out" == "REAL token= project= args=version" ]] && ok '自分自身を本物と取り違えない' || ng "本物の探し方: $out"

# 13. ユーザー本人のログイン（ADC のファイル）を root に移した後（Issue #110）: auth application-default print-access-token
# （Colab の runtime を生かす合図）に colab-user の token を答える。ほかの呼び出しには渡さない
make_config "$home/.config/gcloud"
make_token dev-infra-viewer 3000
make_token colab-user 3000
printf 'ya29.colab' >"$tokens/colab-user/token"
adc_file="$home/.config/gcloud/application_default_credentials.json"
printf '{"type": "authorized_user"}\n' >"$adc_file"
out="$(shim gcloud auth application-default print-access-token)"
[[ "$out" == "REAL token= project= args=auth application-default print-access-token" ]] \
  && ok 'ADC のファイルがある間（入れる前）は本物に渡す' || ng "ADC のファイルがある: $out"
rm -f "$adc_file"; rm -f "$log"
for case in \
  'gcloud auth application-default print-access-token' \
  'gcloud --verbosity=error auth application-default print-access-token' \
  'gcloud auth application-default print-access-token --quiet' \
  'CLOUDSDK_AUTH_ACCESS_TOKEN_FILE=/other/token gcloud auth application-default print-access-token'; do
  read -r -a words <<<"$case"
  status=0; out="$(shim "${words[@]}")" || status=$?
  [[ $status == 0 && "$out" == "ya29.colab" ]] && ok "ADC を移した後は colab-user の token を答える: $case" || ng "ADC の token: $case → status=$status $out"
done
[[ "$(connections)" == 0 ]] && ok '残りが十分なら作り直しを頼まない（ADC の token）' || ng "ADC の token の接続 $(connections)"
for case in \
  'gcloud auth application-default print-access-token --scopes=openid' \
  'gcloud auth application-default login' \
  'gcloud auth application-default revoke' \
  'gcloud --account=x@y auth application-default print-access-token' \
  'GOOGLE_APPLICATION_CREDENTIALS=/k.json gcloud auth application-default print-access-token'; do
  read -r -a words <<<"$case"
  out="$(shim "${words[@]}")"
  [[ "$out" == "REAL token= project="* ]] && ok "答えずに本物に渡す: $case" || ng "本物に渡す: $case → $out"
done
out="$(shim gcloud storage ls)"
[[ "$out" == "REAL token=$viewer project= args=storage ls" ]] && ok 'ほかの呼び出しには colab-user の token を渡さない' || ng "colab-user と storage: $out"
# 期限が近い: 作り直しを頼んでから答える。作り直せず期限切れなら答えずに止まる
make_token colab-user 100; printf 'ya29.colab' >"$tokens/colab-user/token"; start_server ok; rm -f "$log"
status=0; out="$(shim gcloud auth application-default print-access-token)" || status=$?
[[ $status == 0 && "$out" == "ya29.colab" && "$(connections)" == 1 ]] && ok 'ADC の token の残りが短ければ作り直しを頼む' || ng "ADC の作り直し: status=$status $out 接続 $(connections)"
make_token colab-user -10; stop_server
status=0; out="$(shim gcloud auth application-default print-access-token)" || status=$?
[[ $status == 1 && "$out" == *"作り直せなかった"* && "$out" != *ya29* ]] && ok 'ADC の token が期限切れで作り直せなければ止まる' || ng "ADC の期限切れ: status=$status $out"
rm -rf "$tokens/colab-user"
out="$(shim gcloud auth application-default print-access-token)"
[[ "$out" == "REAL token= project="* ]] && ok 'colab-user の token が無ければ本物に渡す（戻した後）' || ng "colab-user なし: $out"

bash -n "$repository_root/.local/bin/gcloud" || ng '.local/bin/gcloud の構文'
exit "$failures"
