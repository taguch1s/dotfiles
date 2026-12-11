#!/usr/bin/env bash
# dev: ユーザー本人の Google のログイン（Colab）を読めない状態で、1 時間の token だけで mlbot-remote の見張りの 1 周
# （colab --auth adc usage・colab --auth adc sessions・runtime を生かす合図の token の取得と認証）が通るかを確かめる。
# 読むだけ（runtime を作らない・止めない。合図は存在しない endpoint に送り、認証が通るか［404］だけを見る）。
# 作業ユーザーで実行する。bwrap で ~/.config/gcloud と ~/.config/colab-cli を空に見せ、使い捨ての HOME で動かす。
#   bash wsl/dev/check-colab-token.sh                 root が作った token（/run/gcp-sa-token/colab-user）で確かめる
#   bash wsl/dev/check-colab-token.sh --from-adc      切り替えの前に、今のログインから Colab の範囲だけの token を
#                                                     1 つ作って確かめる（token は一時ディレクトリに置き、終わりに消す）
# 通れば終了コード 0。設計と手順は docs/gcp-sa-token.md の「Colab のログイン」（dotfiles Issue #110）。
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
token_dir="${COLAB_TOKEN_DIR:-/run/gcp-sa-token/colab-user}"
tool_dir="${COLAB_TOOL_DIR:-$HOME/.local/share/uv/tools/google-colab-cli}"
colab_url="${COLAB_KEEP_ALIVE_URL:-https://colab.research.google.com}"
scopes="openid,https://www.googleapis.com/auth/userinfo.email,https://www.googleapis.com/auth/colaboratory"
from_adc=0
inner=0
while (($#)); do
  case "$1" in
    --from-adc) from_adc=1; shift ;;
    --token-dir) token_dir="${2:?--token-dir に path を指定してください}"; shift 2 ;;
    --inner) inner=1; shift ;;
    -h|--help) sed -n '2,9p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) printf 'check-colab-token: 知らない引数: %s\n' "$1" >&2; exit 2 ;;
  esac
done

failures=0
ok() { printf 'OK    %s\n' "$*"; }
ng() { printf 'NG    %s\n' "$*"; failures=$((failures + 1)); }

if ((inner)); then
  # ここは bwrap の中（本物のログインは見えない）。PATH の先頭は dotfiles の .local/bin
  [[ ! -e "$REAL_HOME/.config/gcloud/application_default_credentials.json" ]] \
    && ok 'ユーザー本人のログイン（ADC のファイル）が見えない' || ng 'ユーザー本人のログイン（ADC のファイル）が見える'
  out="$HOME/out"
  mkdir -p "$out"
  if colab --auth adc usage >"$out/usage" 2>&1 && grep -q 'balance' "$out/usage"; then
    ok "colab --auth adc usage: $(grep -m1 'balance' "$out/usage")"
  else
    ng "colab --auth adc usage が失敗した: $(tail -n 3 "$out/usage" | tr '\n' ' ')"
  fi
  # 認証が失敗しても sessions は空の一覧で終了コード 0 になるので、包む側のエラーと ADC のエラーも見る
  if colab --auth adc sessions >"$out/sessions" 2>&1 \
    && ! grep -qE 'colab（dotfiles の colab-token）|No valid default credentials' "$out/sessions"; then
    ok "colab --auth adc sessions: runtime $(grep -c ' | Hardware: ' "$out/sessions") 個"
  else
    ng "colab --auth adc sessions が失敗した: $(tail -n 3 "$out/sessions" | tr '\n' ' ')"
  fi
  if gcloud auth application-default print-access-token >"$out/token" 2>"$out/token.err" \
    && cmp -s "$out/token" <(printf '%s\n' "$(<"$COLAB_TOKEN_DIR/token")"); then
    ok 'gcloud auth application-default print-access-token が token のファイルを返す（runtime を生かす合図の token）'
  else
    ng "gcloud auth application-default print-access-token が token のファイルを返さない: $(tail -n 2 "$out/token.err" | tr '\n' ' ')"
  fi
  code="$(/usr/bin/python3 -I - "$out/token" "$colab_url" <<'PY'
import sys, urllib.error, urllib.request
token = open(sys.argv[1]).read().strip()
request = urllib.request.Request(
    f"{sys.argv[2]}/tun/m/dotfiles-check-no-such-endpoint/keep-alive/?authuser=0",
    headers={"Authorization": f"Bearer {token}", "X-Colab-Tunnel": "Google", "X-Colab-Client-Agent": "colab-cli"})
try:
    with urllib.request.urlopen(request, timeout=30) as response:
        print(response.status)
except urllib.error.HTTPError as error:
    print(error.code)
except OSError as error:
    print(f"error {error}")
PY
)"
  if [[ "$code" == 404 ]]; then
    ok 'runtime を生かす合図の認証が通る（存在しない endpoint に送って 404。動いている runtime には送らない）'
  else
    ng "runtime を生かす合図の認証が通らない（存在しない endpoint に送って $code。401・403 なら token が使えない）"
  fi
  exit $((failures > 0))
fi

((EUID != 0)) || { echo 'check-colab-token: 作業ユーザーで実行してください' >&2; exit 2; }
command -v bwrap >/dev/null || { echo 'check-colab-token: bwrap がない（sudo apt install bubblewrap）' >&2; exit 2; }
[[ -x "$tool_dir/bin/python" ]] || { echo "check-colab-token: Colab CLI がない: $tool_dir" >&2; exit 2; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
chmod 0700 "$work"
mkdir -p "$work/home/.config/colab-cli" "$work/home/.config/gcloud"
# Colab CLI の設定（どの API を使うか。秘密は入っていない）だけを写す
[[ ! -f "$HOME/.config/colab-cli/settings.json" ]] || cp "$HOME/.config/colab-cli/settings.json" "$work/home/.config/colab-cli/"
socket="${GCP_SA_TOKEN_SOCKET:-/run/gcp-sa-token-refresh.sock}"

if ((from_adc)); then
  mkdir -p "$work/run/colab-user"
  (umask 077; CLOUDSDK_CORE_DISABLE_FILE_LOGGING=1 "${GCP_SA_TOKEN_REAL_GCLOUD:-/usr/bin/gcloud}" \
    auth application-default print-access-token --scopes="$scopes" >"$work/run/colab-user/token") \
    || { echo 'check-colab-token: 今のログインから token を作れなかった（gcloud auth application-default print-access-token）' >&2; exit 1; }
  # gcloud は期限を出さないので、短めに 30 分とする（確かめは数分で終わる）
  echo $(($(date +%s) + 1800)) >"$work/run/colab-user/expiry"
  token_dir="$work/run/colab-user"
  socket="$work/no-refresh.sock"  # 作り直しを頼まない
else
  [[ -r "$token_dir/token" ]] || { echo "check-colab-token: token が読めない: $token_dir/token（root で setup-gcp-sa-token.sh を入れる）" >&2; exit 1; }
fi
[[ "${token_dir##*/}" == colab-user ]] || { echo "check-colab-token: token のディレクトリの名前は colab-user: $token_dir" >&2; exit 2; }

# 動いている mlbot-remote（見張り）が、切り替えた後も token で動く ~/.local/bin の gcloud と colab を使うか
# （呼ぶたびに PATH で探すので、PATH で ~/.local/bin が /usr/bin より前なら、切り替えの後の呼び出しから token を使う）
while IFS=$'\t' read -r level text; do
  case "$level" in OK) ok "$text" ;; NG) ng "$text" ;; esac
done < <(/usr/bin/python3 -I - "$HOME" <<'PY'
import os, shutil, sys
home = sys.argv[1]
want = {name: os.path.join(home, ".local/bin", name) for name in ("gcloud", "colab")}
found = 0
for pid in sorted((p for p in os.listdir("/proc") if p.isdigit()), key=int):
    try:
        cmd = open(f"/proc/{pid}/cmdline", "rb").read().split(b"\0")
        if not any(c.endswith(b"mlbot-remote") for c in cmd):
            continue
        env = dict(e.split("=", 1) for e in open(f"/proc/{pid}/environ", "rb").read().decode(errors="replace").split("\0") if "=" in e)
    except OSError:
        continue
    found += 1
    path = env.get("PATH", "")
    wrong = [f"{name}={shutil.which(name, path=path)}" for name in want if shutil.which(name, path=path) != want[name]]
    if wrong:
        print(f"NG\t動いている mlbot-remote（pid {pid}）が ~/.local/bin の gcloud・colab を使わない: {' '.join(wrong)}。切り替えると合図・colab が失敗する")
    else:
        print(f"OK\t動いている mlbot-remote（pid {pid}）は PATH で ~/.local/bin の gcloud と colab を使う")
if not found:
    print("OK\t動いている mlbot-remote はない")
PY
)

hide=()
for dir in "$HOME/.config/gcloud" "$HOME/.config/colab-cli"; do
  [[ ! -d "$dir" ]] || hide+=(--tmpfs "$dir")
done
bwrap --dev-bind / / "${hide[@]}" -- env -i \
  PATH="$repo/.local/bin:/usr/local/bin:/usr/bin:/bin" HOME="$work/home" REAL_HOME="$HOME" LANG="${LANG:-C.UTF-8}" \
  CLOUDSDK_CONFIG="$work/home/.config/gcloud" CLOUDSDK_CORE_DISABLE_FILE_LOGGING=1 \
  COLAB_TOKEN_DIR="$token_dir" COLAB_TOOL_DIR="$tool_dir" COLAB_KEEP_ALIVE_URL="$colab_url" \
  GCP_SA_TOKEN_DIR="${token_dir%/*}" GCP_SA_TOKEN_SOCKET="$socket" \
  bash "$repo/wsl/dev/check-colab-token.sh" --inner
status=$?
((failures == 0)) || status=1
if ((status == 0)); then
  echo '見張りの 1 周が、ログインを読めない状態で token だけで通った'
else
  echo '見張りの 1 周が通らなかった（上の NG）。切り替えない'
fi
exit "$status"
