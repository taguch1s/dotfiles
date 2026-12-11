#!/usr/bin/env bash
# .local/bin/gcloud（gcloud の前に token の残りを確かめ、短ければ root の作り直しを socket で頼む）を、
# 作り物の本物の gcloud・token の置き場所・作り直しの socket で確かめる（Issue #107）。unix ソケットを使う。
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
make_config() {  # make_config <設定ディレクトリ> <token のファイル|"">
  mkdir -p "$1/configurations"
  printf 'default' >"$1/active_config"
  { printf '[core]\nproject = p\n'; [[ -z "$2" ]] || printf '[auth]\naccess_token_file = %s\n' "$2"; } >"$1/configurations/config_default"
}

home="$fixture/home"
shim() {  # 作り物の HOME・PATH で shim を動かす。標準出力と標準エラーをまとめて返す
  env -i PATH="$fixture/shim:$fixture/real:/usr/bin:/bin" HOME="$home" GCP_SA_TOKEN_DIR="$tokens" \
    GCP_SA_TOKEN_SOCKET="$socket" GCP_SA_TOKEN_WAIT=3 "$@" 2>&1
}
connections() { [[ -f "$log" ]] && wc -l <"$log" || echo 0; }

# 1. token を指さない設定はそのまま本物に渡し、socket に繋がない
rm -rf "$home"; make_config "$home/.config/gcloud" ""; rm -f "$log"; start_server ok
out="$(shim gcloud run jobs list)"
[[ "$out" == "REAL token= project= args=run jobs list" && "$(connections)" == 0 ]] \
  && ok 'token を指さない設定はそのまま渡す' || ng "token を指さない設定: $out / 接続 $(connections)"

# 2. 残りが十分な token: 繋がずに本物を動かす
make_config "$home/.config/gcloud" "$tokens/dev-infra-viewer/token"; make_token dev-infra-viewer 3000; rm -f "$log"
out="$(shim gcloud storage ls)"
[[ "$out" == "REAL token= project= args=storage ls" && "$(connections)" == 0 ]] \
  && ok '残りが十分なら作り直しを頼まない' || ng "残りが十分: $out / 接続 $(connections)"

# 3. 残りが短い token: 作り直しを頼み、作り直された後に本物を動かす（警告なし）
make_token dev-infra-viewer 600; rm -f "$log"
out="$(shim gcloud storage ls)"
left=$(($(cat "$tokens/dev-infra-viewer/expiry") - $(date +%s)))
[[ "$out" == "REAL token= project= args=storage ls" && "$(connections)" == 1 && $left -gt 3000 ]] \
  && ok '残りが短ければ作り直してから動かす' || ng "残りが短い: $out / 接続 $(connections) / 残り $left"

# 4. 期限切れで作り直しも失敗: 本物を動かさず、理由を出して終了コード 1
make_token dev-infra-viewer -10; start_server fail; rm -f "$log"
status=0; out="$(shim gcloud storage ls)" || status=$?
[[ $status == 1 && "$out" != *REAL* && "$out" == *"作り直せなかった"* && "$out" == *"failed dev-infra-viewer"* ]] \
  && ok '期限切れで作り直せなければ止まる' || ng "期限切れ・作り直し失敗: status=$status $out"

# 5. 残りが短く作り直しが失敗: 残りがあるうちは警告して動かす
make_token dev-infra-viewer 600
out="$(shim gcloud storage ls)"
[[ "$out" == *"残りが"*"のまま動かす"* && "$out" == *"REAL token="* ]] \
  && ok '作り直せなくても残りがあれば警告して動かす' || ng "残りがあるときの失敗: $out"

# 6. socket が無い（仕組みを入れていない）・token も無い: 止まって手順を出す
stop_server; rm -rf "$tokens/dev-infra-viewer"
status=0; out="$(shim gcloud storage ls)" || status=$?
[[ $status == 1 && "$out" == *"setup-gcp-sa-token.sh"* ]] \
  && ok 'token も socket も無ければ止まって手順を出す' || ng "仕組みが無い: status=$status $out"

# 7. 返事のない socket: GCP_SA_TOKEN_WAIT（ここでは 3 秒）で諦める
make_token dev-infra-viewer -10; start_server silent
start=$(date +%s); status=0; out="$(shim gcloud storage ls)" || status=$?; took=$(($(date +%s) - start))
[[ $status == 1 && $took -le 6 ]] && ok "返事がなければ待ちの上限で止まる（${took} 秒）" || ng "返事がない: status=$status ${took} 秒 $out"
start_server ok

# 8. CLOUDSDK_CONFIG の設定（deploy）の token を見る。既定の token の残りには左右されない
make_config "$home/.config/dev-deployer/gcloud" "$tokens/dev-deployer/token"; make_token dev-deployer 600; make_token dev-infra-viewer 3000; rm -f "$log"
out="$(shim CLOUDSDK_CONFIG="$home/.config/dev-deployer/gcloud" gcloud builds submit)"
left=$(($(cat "$tokens/dev-deployer/expiry") - $(date +%s)))
[[ "$out" == "REAL token= project= args=builds submit" && "$(connections)" == 1 && $left -gt 3000 ]] \
  && ok 'CLOUDSDK_CONFIG の設定の token を確かめる' || ng "CLOUDSDK_CONFIG: $out / 接続 $(connections) / 残り $left"

# 9. --access-token-file・CLOUDSDK_AUTH_ACCESS_TOKEN_FILE も見る
make_token dev-deployer 600; rm -f "$log"
shim gcloud run jobs list "--access-token-file=$tokens/dev-deployer/token" >/dev/null
make_token dev-deployer 600
shim CLOUDSDK_AUTH_ACCESS_TOKEN_FILE="$tokens/dev-deployer/token" gcloud run jobs list >/dev/null
[[ "$(connections)" == 2 ]] && ok 'フラグと環境変数の token も確かめる' || ng "フラグ・環境変数: 接続 $(connections)"

# 10. --configuration で別の設定を選んだら、その設定の token を見る
mkdir -p "$home/.config/gcloud/configurations"
printf '[auth]\naccess_token_file = %s\n' "$tokens/dev-deployer/token" >"$home/.config/gcloud/configurations/config_other"
make_token dev-deployer 600; make_token dev-infra-viewer 3000; rm -f "$log"
shim gcloud --configuration other run jobs list >/dev/null
[[ "$(connections)" == 1 ]] && ok '--configuration の設定の token を確かめる' || ng "--configuration: 接続 $(connections)"

# 10b. token を使わないコマンド（config・version）は、期限が切れていても確かめずに動かす
make_token dev-infra-viewer -10; stop_server; rm -f "$log"
status=0; out="$(shim gcloud --project p config get account)" || status=$?
[[ $status == 0 && "$out" == "REAL token= project= args=--project p config get account" ]] \
  && ok 'token を使わないコマンドは確かめない' || ng "token を使わないコマンド: status=$status $out"
start_server ok

# 10c. 設定のディレクトリが読めるのに --configuration の設定がない（打ち間違い）: viewer の token に切り替えない
make_token dev-infra-viewer 3000
out="$(shim gcloud --configuration typo run jobs list)"
[[ "$out" == "REAL token= project= args=--configuration typo run jobs list" ]] \
  && ok '--configuration の打ち間違いで viewer に切り替えない' || ng "打ち間違い: $out"

# 11. sandbox（~/.config/gcloud が読めない）: 読み取り専用の token と project を環境変数で渡す
rm -rf "$home/.config/gcloud"; make_token dev-infra-viewer 3000
out="$(shim gcloud run jobs list)"
[[ "$out" == "REAL token=$tokens/dev-infra-viewer/token project=first-impression-490413 args=run jobs list" ]] \
  && ok 'sandbox では dev-infra-viewer の token を環境変数で渡す' || ng "sandbox: $out"

# 12. 本物の gcloud を探すとき、自分自身（リンク）を飛ばす
out="$(env -i PATH="$fixture/shim:$fixture/shim:$fixture/real:/usr/bin:/bin" HOME="$fixture/empty" GCP_SA_TOKEN_DIR="$fixture/none" gcloud version 2>&1)"
[[ "$out" == "REAL token= project= args=version" ]] && ok '自分自身を本物と取り違えない' || ng "本物の探し方: $out"

bash -n "$repository_root/.local/bin/gcloud" || ng '.local/bin/gcloud の構文'
exit "$failures"
