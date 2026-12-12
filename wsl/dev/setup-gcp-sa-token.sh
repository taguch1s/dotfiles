#!/usr/bin/env bash
# dev の GCP の SA の鍵を root だけが読める所へ移し、root が 1 時間の access token を作って作業ユーザーに渡す形にする
# （dotfiles Issue #107）。Windows 側から root で実行する。引数なしは dry-run（変更を表示するだけ）:
#   wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh
#   wsl -d dev -u root -- bash /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh --apply
# 鍵の作り直しは admin の wsl/admin/rotate-dev-keys.sh が行う（下の --key-status・--install-key・--verify-key をここに頼む）。
# 戻すとき: --uninstall（dry-run）→ --uninstall --apply。
# ユーザー本人の Google のログイン（Colab 用の ADC）も root の側へ移し、Colab の範囲だけの 1 時間の token で動かす
# （Issue #110。token だけで Colab が動くことを確かめてから、作業ユーザーの側のログインを消す）。
# mlbot-colab（mlbot-dev の Colab の job とバケットへの書き込み）の鍵は、それを使う版の mlbot-remote・Colab の runtime が
# 動いている間は移さずに止まる（token で動く版の job は動いたままでよい）。
# 何度実行しても同じ状態になる。設計・手順・戻し方は docs/gcp-sa-token.md。
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: setup-gcp-sa-token.sh [--apply]
       setup-gcp-sa-token.sh --install-key NAME [--apply]   (標準入力に SA の鍵の JSON)
       setup-gcp-sa-token.sh --key-status NAME             (読むだけ)
       setup-gcp-sa-token.sh --verify-key NAME             (読むだけ)
       setup-gcp-sa-token.sh --uninstall [--apply]
       setup-gcp-sa-token.sh --uninstall-login [--apply]

--apply            変更する（付けなければ dry-run で、変更を表示するだけ）
--install-key      admin で作った NAME の SA の鍵を標準入力から root の置き場所に入れ、token を作り直す
--key-status       NAME の root の鍵の ID と、作り直しを待つ理由を 1 行ずつ表示する（鍵の中身は出さない）
--verify-key       NAME の今の鍵で作った token で、作業ユーザーの gcloud の読み取りが通るかを確かめる
--uninstall        入れたものを外し、鍵とログインを作業ユーザーの元の場所に戻す（戻し方）
--uninstall-login  ユーザー本人のログイン（Colab 用）だけを元の場所に戻し、colab を uv tool のものに戻す（SA の token はそのまま）
EOF
}

die() { printf 'setup-gcp-sa-token: %s\n' "$*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }
same() { printf '  変更なし: %s\n' "$*"; }

apply=0
mode=install
key_name=""
while (($#)); do
  case "$1" in
    --apply) apply=1; shift ;;
    --install-key) (($# >= 2)) || die '--install-key に名前を指定してください'; mode=install-key; key_name="$2"; shift 2 ;;
    --key-status|--verify-key) (($# >= 2)) || die "$1 に名前を指定してください"; mode="${1#--}"; key_name="$2"; shift 2 ;;
    --uninstall) mode=uninstall; shift ;;
    --uninstall-login) mode=uninstall-login; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

# テストは GCP_SA_TOKEN_TEST_ROOT（root の側のファイルの置き場所の頭）と GCP_SA_TOKEN_TEST_HOME で一時ディレクトリに向ける。
test_root="${GCP_SA_TOKEN_TEST_ROOT:-}"
user="issei"
project="first-impression-490413"
gcloud_bin="${GCP_SA_TOKEN_GCLOUD:-/usr/bin/gcloud}"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
src_dir="$repo/wsl/dev/gcp-sa-token"
etc_dir="$test_root/etc/gcp-sa-token"
keys_dir="$etc_dir/keys"
run_dir="$test_root/run/gcp-sa-token"
sbin="$test_root/usr/local/sbin/gcp-sa-token-refresh"
unit_dir="$test_root/etc/systemd/system"
tmpfiles="$test_root/etc/tmpfiles.d/gcp-sa-token.conf"
units=(gcp-sa-token-refresh.service gcp-sa-token-refresh@.service gcp-sa-token-refresh.socket gcp-sa-token-refresh.timer)

if [[ -n "$test_root" ]]; then
  home="${GCP_SA_TOKEN_TEST_HOME:?GCP_SA_TOKEN_TEST_HOME を指定してください}"
else
  ((EUID == 0)) || die 'root で実行してください（Windows 側から wsl -d dev -u root -- bash ...）'
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" ]] || die "ユーザーがいません: $user"
fi
[[ "$(cat "$test_root/etc/dotfiles-role" 2>/dev/null)" == dev ]] \
  || die "$test_root/etc/dotfiles-role が dev ではない（dev ディストリの中で実行してください）"

# 名前 | 作業ユーザーが持っていた鍵 | その SA を使う gcloud の設定ディレクトリ | その中の configuration
colab_sa="mlbot-colab"  # mlbot-dev の mlbot-remote（Colab）とバケットへの書き込みが使う SA
accounts=(
  "dev-infra-viewer|$home/.config/dev-infra/gcp-viewer-key.json|$home/.config/gcloud|default"
  "dev-deployer|$home/.config/dev-deployer/gcp-deployer-key.json|$home/.config/dev-deployer/gcloud|default"
  "hc-remote-runner|$home/.config/hc-remote/gcp-key.json|$home/.config/hc-remote/gcloud|default"
  "$colab_sa|$home/.config/mlbot/colab-sa.json|$home/.config/gcloud|mlbot-colab"
)
colab_sa_key="$home/.config/mlbot/colab-sa.json"
mlbot_repo="$home/mlbot-dev"  # mlbot-dev の本体の checkout（token に対応した版かを見る）
proc_dir="$test_root/proc"

# ユーザー本人の Google のログイン（Colab 用の ADC。Issue #110）。root が refresh token から Colab の範囲だけの token を作る
login_name="colab-user"
login_file="$home/.config/gcloud/application_default_credentials.json"
login_key="$keys_dir/$login_name.json"
colab_link="$home/.local/bin/colab"
colab_target="$repo/.local/bin/colab"
colab_tool="$home/.local/share/uv/tools/google-colab-cli/bin/colab"  # uv tool install が置くもの（戻すときのリンク先）
# 作業ユーザーが読める所で、ログインの refresh token が書かれていないかを探す場所
login_leak_dirs=("$home/.config/gcloud" "$home/.config/colab-cli")
check_colab="${GCP_SA_TOKEN_CHECK_COLAB:-bash $repo/wsl/dev/check-colab-token.sh}"

run() {  # run <説明> <コマンド...>: dry-run では表示だけ
  local what="$1"; shift
  if ((apply)); then
    printf '  + %s\n' "$what"
    "$@"
  else
    printf '  (dry-run) %s\n' "$what"
  fi
}

as_user() {  # 作業ユーザーとして動かす（root の権限を持たない）
  runuser -u "$user" -- env HOME="$home" "$@"
}

key_email() {  # key_email <鍵の JSON>: type が service_account の鍵の client_email（違えば空）
  /usr/bin/python3 -I - "$1" <<'PY' 2>/dev/null
import json, sys
try:
    # Windows の PowerShell を通した鍵は先頭に BOM が付くことがある
    data = json.load(open(sys.argv[1], encoding="utf-8-sig"))
except (OSError, ValueError):
    sys.exit(1)
if isinstance(data, dict) and data.get("type") == "service_account" and isinstance(data.get("client_email"), str):
    print(data["client_email"])
PY
}

key_id() {  # key_id <鍵の JSON>: 鍵の ID（private_key_id）。中身は出さない
  /usr/bin/python3 -I - "$1" <<'PY' 2>/dev/null
import json, re, sys
try:
    value = json.load(open(sys.argv[1], encoding="utf-8-sig")).get("private_key_id")
except (OSError, ValueError, AttributeError):
    sys.exit(1)
if not isinstance(value, str) or not re.fullmatch(r"[0-9A-Za-z_-]{1,64}", value):
    sys.exit(1)
print(value)
PY
}

is_login() {  # is_login <ファイル>: type が authorized_user で refresh token のあるログイン（ADC）
  /usr/bin/python3 -I - "$1" <<'PY' 2>/dev/null
import json, sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8-sig"))
except (OSError, ValueError):
    sys.exit(1)
ok = isinstance(data, dict) and data.get("type") == "authorized_user" and all(
    isinstance(data.get(k), str) and data[k] for k in ("client_id", "client_secret", "refresh_token"))
sys.exit(0 if ok else 1)
PY
}

login_leaks() {  # login_leaks <ログイン> <ディレクトリ...>: その refresh token が書かれたファイル（ログイン自身は除く）
  /usr/bin/python3 -I - "$@" <<'PY' 2>/dev/null
import json, os, sys
import stat
login, dirs = sys.argv[1], sys.argv[2:]
secret = json.load(open(login, encoding="utf-8-sig"))["refresh_token"].encode()
for top in dirs:
    for root, _, files in os.walk(top):  # リンクのディレクトリはたどらない
        for name in sorted(files):
            path = os.path.join(root, name)
            if os.path.realpath(path) == os.path.realpath(login):
                continue
            try:  # root で読むので、リンク・普通のファイル以外（FIFO など）は開かない
                fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            except OSError:
                continue
            with os.fdopen(fd, "rb") as handle:
                if stat.S_ISREG(os.fstat(fd).st_mode) and secret in handle.read():
                    print(path)
PY
}

install_file() {  # install_file <元> <先> <mode>
  if [[ -f "$2" ]] && cmp -s "$1" "$2"; then
    same "$2"
  else
    run "install -m $3 $1 $2" install -D -m "$3" "$1" "$2"
    if ((apply)) && [[ -z "$test_root" ]]; then chown root:root "$2"; fi
  fi
}

remove_path() {  # remove_path <path>
  if [[ -e "$1" || -L "$1" ]]; then run "rm -rf $1" rm -rf "$1"; else same "$1 はない"; fi
}

gcloud_has_account() {  # gcloud_has_account <設定ディレクトリ> <SA>: その設定に SA の資格情報（鍵）がある
  [[ -d "$1" ]] || return 1
  [[ -d "$1/legacy_credentials/$2" ]] && return 0
  [[ -n "$(as_user env CLOUDSDK_CONFIG="$1" "$gcloud_bin" auth list --filter="account:$2" --format='value(account)' 2>/dev/null)" ]]
}

db_has_key_residue() {  # db_has_key_residue <credentials.db>: 消した行の鍵が、読める形で残っている（SQLite は消した行の中身を残す）
  [[ -f "$1" ]] || return 1
  as_user /usr/bin/python3 -I - "$1" <<'PY' 2>/dev/null
import sqlite3, sys
marker = b"PRIVATE KEY-----"
with open(sys.argv[1], "rb") as handle:
    total = handle.read().count(marker)
db = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
live = 0
for (table,) in db.execute("SELECT name FROM sqlite_master WHERE type = 'table'").fetchall():
    for row in db.execute(f'SELECT * FROM "{table}"'):
        for value in row:
            data = value.encode() if isinstance(value, str) else value
            live += data.count(marker) if isinstance(data, bytes) else 0
sys.exit(0 if total > live else 1)
PY
}

vacuum_db() {  # vacuum_db <credentials.db>: 今ある行だけで作り直す（作業ユーザーとして）
  as_user /usr/bin/python3 -I - "$1" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1], timeout=30, isolation_level=None)
db.execute("VACUUM")
db.close()
PY
}

old_colab_runtimes() {  # 古い鍵を持っているかもしれない Colab の runtime（1 行ずつ）。token だけで動く runtime は出さない
  # mlbot-remote は、token で動く runtime の job の記録（runs/remote/<job>/record.json）の handle に auth: token と session を書く
  if [[ ! -x "$colab_link" ]]; then
    [[ ! -e "$mlbot_repo" ]] || printf 'Colab の runtime の一覧を読めない（%s が無いか、実行できない）\n' "$colab_link"
    return 0
  fi
  local sessions
  if ! sessions="$(as_user timeout 90 "$colab_link" --auth adc sessions 2>&1)"; then
    printf 'Colab の runtime の一覧を読めない（%s --auth adc sessions）: %s\n' "$colab_link" "$(tail -n 1 <<<"$sessions")"
    return 0
  fi
  as_user /usr/bin/python3 -I -c '
import glob, json, os, re, sys
token = set()
for path in glob.glob(os.path.join(sys.argv[1], "runs/remote/*/record.json")):
    try:
        with open(path) as handle:
            job = json.load(handle).get("handle")
    except (OSError, ValueError, AttributeError):
        continue
    if isinstance(job, dict) and job.get("auth") == "token":
        token.add(job.get("session"))
for name in re.findall(r"^\[(mlbot-[^\]]*|\?[^\]]*)\]", sys.argv[2], re.M):
    if name not in token:
        print(f"古い鍵を持っているかもしれない Colab の runtime: {name}")
' "$mlbot_repo" "$sessions" || printf 'Colab の job の記録を読めない（%s/runs/remote）\n' "$mlbot_repo"
}

key_users() {  # key_users: mlbot-colab の鍵を使っているかもしれないもの（1 行ずつ）。確かめられなければそれも 1 行にする
  # 鍵を runtime に上げる版の mlbot-remote は、動いている間と出し直しのときに鍵のファイルを読み、runtime は上げた鍵で動く。
  # token に対応した版（gcs_token.py がある）は、呼び出しのたびに token の置き場所を先に見るので、動いたまま切り替えられる
  /usr/bin/python3 -I - "$proc_dir" <<'PY' || printf '動いているプロセスの一覧（%s）を読めない\n' "$proc_dir"
import os, sys
proc = sys.argv[1]


def read(*path):
    with open(os.path.join(proc, *path), "rb") as handle:
        return handle.read()


def uses_tokens(pid, args):
    """token に対応した版の checkout で、その版になった後に始まったか（分からなければ False）。"""
    root = next((a.split("/.venv/bin/")[0] for a in args[:3] if "/.venv/bin/" in a), None)
    try:
        boot = next(int(line.split()[1]) for line in read("stat").decode().splitlines() if line.startswith("btime "))
        ticks = int(read(pid, "stat").decode(errors="replace").rpartition(")")[2].split()[19])
        started = boot + ticks / os.sysconf("SC_CLK_TCK")
        return root is not None and os.stat(os.path.join(root, "src/mlbot/remote/gcs_token.py")).st_mtime < started
    except (OSError, ValueError, IndexError, StopIteration):
        return False


found, parents = [], set()
for pid in sorted((p for p in os.listdir(proc) if p.isdigit()), key=int):
    try:
        args = [a.decode(errors="replace") for a in read(pid, "cmdline").split(b"\0") if a]
    except OSError:
        continue  # 見ている間に終わった
    # `…/bin/mlbot-remote …`（python が動かす形も）と、`--detach` の見張り `python -m mlbot.remote.cli …`
    script = any(os.path.basename(a) == "mlbot-remote" for a in args[:3])
    module = any(a == "-m" and b == "mlbot.remote.cli" for a, b in zip(args, args[1:]))
    if script or module:
        found.append((pid, args))
        try:
            parents.add(read(pid, "stat").decode(errors="replace").rpartition(")")[2].split()[1])
        except (OSError, IndexError):
            pass
for pid, args in found:
    if os.path.basename(args[0]) == "uv" and pid in parents:
        continue  # `uv run mlbot-remote …`。中の python を見る
    if not uses_tokens(pid, args):
        print(f"鍵を使う版の mlbot-remote: PID {pid}: {' '.join(args)[:160]}")
PY
  old_colab_runtimes
  if [[ -f "$mlbot_repo/src/mlbot/remote/colab_backend.py" ]] \
    && ! grep -q 'token_file' "$mlbot_repo/src/mlbot/remote/colab_backend.py"; then
    printf '%s が token に対応する前の版（git -C %s pull --ff-only で main を最新にする）\n' "$mlbot_repo" "$mlbot_repo"
  fi
}

require_idle_colab() {  # require_idle_colab <止まるときに付ける説明>: mlbot-colab の鍵を消してよいか。作業ユーザーの側に鍵が無ければ見ない
  [[ -f "$colab_sa_key" ]] || return 0
  local users
  users="$(key_users)" || die "$colab_sa の鍵を使っているものを調べられなかった。$1"
  if [[ -z "$users" ]]; then
    same "$colab_sa: 鍵を使う mlbot-remote・Colab の runtime はない"
    return 0
  fi
  sed 's/^/  ! /' <<<"$users"
  if ((apply)); then
    die "$colab_sa の鍵を使っているかもしれないもの（上の ! の行）がある。終わるのを待ってから実行し直す。$1"
  fi
  printf '  (dry-run) --apply はここで止まる（上の ! の行が無くなってから実行する）\n'
}

token_left() {  # token_left <名前>: token の残り秒（無ければ -1）
  local expiry
  expiry="$(cat "$run_dir/$1/expiry" 2>/dev/null || true)"
  [[ "$expiry" =~ ^[0-9]+$ && -s "$run_dir/$1/token" ]] || { echo -1; return; }
  echo $((expiry - $(date +%s)))
}

refresh_now() {
  run 'systemctl start gcp-sa-token-refresh.service（token を今すぐ作る）' systemctl start gcp-sa-token-refresh.service
}

install_root_files() {
  step 'root の側のファイル（作り直しのスクリプト・systemd・token の置き場所）'
  install_file "$src_dir/gcp-sa-token-refresh" "$sbin" 0755
  local unit changed=0
  for unit in "${units[@]}"; do
    if ! { [[ -f "$unit_dir/$unit" ]] && cmp -s "$src_dir/$unit" "$unit_dir/$unit"; }; then changed=1; fi
    install_file "$src_dir/$unit" "$unit_dir/$unit" 0644
  done
  install_file "$src_dir/gcp-sa-token.tmpfiles" "$tmpfiles" 0644
  if [[ -d "$keys_dir" ]] && [[ "$(stat -c %a "$keys_dir")" == 700 ]]; then
    same "$keys_dir（0700）"
  else
    run "install -d -m 0700 $keys_dir" install -d -m 0700 "$keys_dir"
    if ((apply)); then chmod 0700 "$etc_dir"; fi
  fi
  if ((changed)); then run 'systemctl daemon-reload' systemctl daemon-reload; else same 'systemd の unit'; fi
  if [[ -d "$run_dir" ]]; then same "$run_dir"; else run "systemd-tmpfiles --create $tmpfiles" systemd-tmpfiles --create "$tmpfiles"; fi
  local name
  for name in gcp-sa-token-refresh.socket gcp-sa-token-refresh.timer; do
    if systemctl is-enabled --quiet "$name" 2>/dev/null && systemctl is-active --quiet "$name" 2>/dev/null; then
      if ((changed)); then
        run "systemctl restart $name（unit が変わったので読み直す）" systemctl restart "$name"
      else
        same "$name（有効・動作中）"
      fi
    else
      run "systemctl enable --now $name" systemctl enable --now "$name"
    fi
  done
}

import_keys() {  # import_keys [check]: check は確かめるだけ（何かを変える前に、移せない鍵で止まるため）
  local check="${1:-}" entry name user_key gcloud_dir email dest
  [[ -n "$check" ]] || step '鍵を root だけが読める所へ移す（まず写し、token が作れてから元を消す）'
  for entry in "${accounts[@]}"; do
    IFS='|' read -r name user_key gcloud_dir _ <<<"$entry"
    dest="$keys_dir/$name.json"
    if [[ ! -f "$user_key" ]]; then
      [[ -n "$check" ]] && continue
      if [[ -f "$dest" ]]; then same "$name: 鍵は root の側だけにある"; else same "$name: 鍵がない（使っていない）"; fi
      continue
    fi
    email="$(key_email "$user_key")"
    [[ "$email" == "$name@$project.iam.gserviceaccount.com" ]] \
      || die "$user_key が $name の SA の鍵ではない（type が service_account で client_email が $name@$project… の鍵だけを移す）"
    if [[ -f "$dest" ]]; then
      cmp -s "$user_key" "$dest" \
        || die "$name: $user_key と $dest の中身が違う。どちらが今の鍵かを確かめ、古い方を消してから実行し直す（docs/gcp-sa-token.md）"
      [[ -n "$check" ]] || same "$name: $dest（同じ鍵）"
    elif [[ -n "$check" ]]; then
      :
    else
      run "install -m 0600 $user_key $dest" install -m 0600 "$user_key" "$dest"
    fi
  done
}

import_login() {  # import_login [check]: ユーザー本人のログイン（Colab 用の ADC）を root の側に写す（元は確かめの後で消す）
  local check="${1:-}"
  [[ -n "$check" ]] || step 'ユーザー本人の Google のログイン（Colab 用）を root だけが読める所へ写す'
  if [[ ! -f "$login_file" ]]; then
    [[ -n "$check" ]] && return 0
    if [[ -f "$login_key" ]]; then same "$login_name: ログインは root の側だけにある"; else same "$login_name: ログイン（$login_file）がない（使っていない）"; fi
    return 0
  fi
  is_login "$login_file" \
    || die "$login_file が refresh token のあるログイン（type が authorized_user）ではない。移さない（docs/gcp-sa-token.md の「Colab のログイン」）"
  if [[ -e "$colab_link" || -L "$colab_link" ]] && [[ "$(readlink "$colab_link" 2>/dev/null)" != "$colab_target" ]] \
    && [[ "$(readlink -f "$colab_link")" != "$(readlink -f "$colab_tool")" ]]; then
    die "$colab_link が uv tool の colab（$colab_tool）へのリンクではない。中身を確かめてから実行し直す"
  fi
  if [[ -f "$login_key" ]]; then
    cmp -s "$login_file" "$login_key" \
      || die "$login_name: $login_file と $login_key の中身が違う（ログインし直した？）。今のログインを使うなら root で rm $login_key してから実行し直す（docs/gcp-sa-token.md）"
    [[ -n "$check" ]] || same "$login_name: $login_key（同じログイン）"
  elif [[ -z "$check" ]]; then
    run "install -m 0600 $login_file $login_key" install -m 0600 "$login_file" "$login_key"
  fi
}

check_login_token() {  # --apply で、Colab の token ができたことを確かめる（できていなければ作業ユーザーの側の Colab は変えない）
  ((apply)) || return 0
  [[ -f "$login_key" ]] || return 0
  (($(token_left "$login_name") > 0)) \
    || die "$login_name の token が作れていない（journalctl -u gcp-sa-token-refresh.service）。作業ユーザーの側の Colab（ログイン・colab のリンク）は変えていない"
}

switch_colab() {
  step "Colab を token で動かす（~/.local/bin/colab を $colab_target へのリンクにし、作業ユーザーの側のログインを消す）"
  local login_src="$login_key"
  [[ -f "$login_src" ]] || login_src="$login_file"  # dry-run では、まだ写していない
  if [[ ! -f "$login_src" ]]; then
    same "$login_name: ログインがない（Colab は変えない）"
    return 0
  fi
  local linked=0 leaks=() leak
  if [[ -L "$colab_link" && "$(readlink "$colab_link")" == "$colab_target" ]]; then
    linked=1
  elif [[ -e "$colab_link" || -L "$colab_link" ]] \
    && ! [[ -L "$colab_link" && "$(readlink -f "$colab_link")" == "$(readlink -f "$colab_tool")" ]]; then
    die "$colab_link が uv tool の colab（$colab_tool）へのリンクではない。中身を確かめてから実行し直す（作業ユーザーの側の Colab は変えていない）"
  fi
  local found
  found="$(login_leaks "$login_src" "${login_leak_dirs[@]}")" \
    || die "refresh token が書かれたファイルを探せなかった（$login_src を読めない？）。作業ユーザーの側の Colab は変えていない"
  mapfile -t leaks < <(grep -vxF -e "$login_file" -e '' <<<"$found" || true)
  if ((linked)) && [[ ! -f "$login_file" ]] && ((${#leaks[@]} == 0)); then
    same "$colab_link -> $colab_target、ログインと refresh token の書かれたファイルは作業ユーザーの側にない"
    return 0
  fi
  # 1. ログインを隠した使い捨ての HOME で、root の token だけで見張りの 1 周が通るかを確かめる（通らなければ何も変えない）
  if ((apply)); then
    printf '  + (%s) %s --token-dir %s（ログインを隠し、token だけで colab usage・sessions・合図の token を確かめる）\n' \
      "$user" "$check_colab" "$run_dir/$login_name"
    # shellcheck disable=SC2086  # check_colab はコマンドと引数（テストで差し替える）
    as_user $check_colab --token-dir "$run_dir/$login_name" \
      || die "token だけでは Colab の確かめが通らなかった（上の NG）。作業ユーザーの側の Colab（ログイン・colab のリンク）は変えていない"
  else
    printf '  (dry-run) (%s) %s --token-dir %s（ログインを隠し、token だけで colab usage・sessions・合図の token を確かめる。通らなければ以下を行わない）\n' \
      "$user" "$check_colab" "$run_dir/$login_name"
  fi
  # 2. ~/.local/bin/colab を包む形にする（1 回の rename で置き換え、colab が無い瞬間を作らない）
  if ((linked)); then
    same "$colab_link -> $colab_target"
  else
    run "($user) ln -s $colab_target $colab_link（今のリンクは uv tool の colab）" \
      as_user sh -c 'ln -sfn "$1" "$2.dotfiles-tmp" && mv -T "$2.dotfiles-tmp" "$2"' _ "$colab_target" "$colab_link"
  fi
  # 3. 作業ユーザーが読める所から、ログイン（refresh token）を消す
  # 作業ユーザーの場所のファイルは作業ユーザーとして消す（root で消すと、途中でリンクに替えられたときに別の所を消す）
  if [[ -f "$login_file" ]]; then
    run "($user) rm $login_file（root の側に写した。Colab は token で動く）" as_user rm -f "$login_file"
  else
    same "$login_file はない"
  fi
  for leak in "${leaks[@]}"; do
    run "($user) rm $leak（ログインの refresh token が書かれている）" as_user rm -f "$leak"
  done
  ((${#leaks[@]})) || same 'ほかに refresh token が書かれたファイルはない（~/.config/gcloud・~/.config/colab-cli）'
}

restore_login() {  # ログインを作業ユーザーの元の場所に戻し、colab を uv tool のものに戻す（戻し方）
  step 'ユーザー本人のログイン（Colab 用）を元の場所に戻し、colab を uv tool のものに戻す'
  if [[ ! -f "$login_key" ]]; then
    same "$login_name: root の側にログインがない"
  elif [[ -f "$login_file" ]] && cmp -s "$login_key" "$login_file"; then
    same "$login_file"
  elif [[ -f "$login_file" ]]; then
    die "$login_file が root の側（$login_key）と違う（ログインし直した？）。どちらを残すかを確かめ、要らない方を消してから実行し直す"
  else
    run "($user) $login_file にログインを戻す（0600）" \
      as_user sh -c 'umask 077; mkdir -p "$(dirname "$1")"; cat >"$1"' _ "$login_file" <"$login_key"
  fi
  # colab を先に戻す（token のディレクトリが残っている間は、包む形が token を使い続けるため）
  if [[ -L "$colab_link" && "$(readlink "$colab_link")" == "$colab_target" ]]; then
    run "($user) ln -s $colab_tool $colab_link（uv tool の colab に戻す）" \
      as_user sh -c 'ln -sfn "$1" "$2.dotfiles-tmp" && mv -T "$2.dotfiles-tmp" "$2"' _ "$colab_tool" "$colab_link"
  else
    same "$colab_link は $colab_target へのリンクではない"
  fi
}

unset_token_files() {  # unset_token_files <gcloud の設定ディレクトリ>: どの configuration にも auth/access_token_file を残さない
  local file cname
  for file in "$1"/configurations/config_*; do
    [[ -f "$file" ]] && grep -qE '^[[:space:]]*access_token_file[[:space:]]*=' "$file" || continue
    cname="${file##*/config_}"
    run "($user) CLOUDSDK_CONFIG=$1 gcloud --configuration $cname config unset auth/access_token_file（鍵を渡す呼び出しより優先されるので消す）" \
      as_user env CLOUDSDK_CONFIG="$1" "$gcloud_bin" --configuration "$cname" config unset auth/access_token_file
  done
}

switch_gcloud() {
  # token は gcloud の設定に書かない。設定の auth/access_token_file は、呼び出し元が渡す鍵
  # （CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE。mlbot-dev の Colab など）より優先され、その呼び出しまで別の SA で動かすため。
  # token は ~/.local/bin/gcloud が、呼び出し元が自分の資格情報を渡さないときだけ環境変数で渡す。
  step 'gcloud の中の鍵を消し、作業ユーザーの側の鍵を消す（token は ~/.local/bin/gcloud が渡す）'
  local entry name user_key gcloud_dir sa revoked=" "
  require_idle_colab "$colab_sa の鍵は root の側に写してあり、作業ユーザーの側の鍵（どの SA のものも）は消していない"
  for entry in "${accounts[@]}"; do
    IFS='|' read -r name user_key gcloud_dir _ <<<"$entry"
    [[ -f "$keys_dir/$name.json" || -f "$user_key" ]] || continue
    sa="$name@$project.iam.gserviceaccount.com"
    if [[ -d "$gcloud_dir" ]]; then
      unset_token_files "$gcloud_dir"
      if gcloud_has_account "$gcloud_dir" "$sa"; then
        run "($user) CLOUDSDK_CONFIG=$gcloud_dir gcloud auth revoke $sa（手元の資格情報を消すだけ。GCP の鍵は消えない）" \
          as_user env CLOUDSDK_CONFIG="$gcloud_dir" "$gcloud_bin" auth revoke "$sa" --quiet
        if ((apply)) && [[ -d "$gcloud_dir/legacy_credentials/$sa" ]]; then as_user rm -rf "$gcloud_dir/legacy_credentials/$sa"; fi
        revoked+="$gcloud_dir "
      else
        same "$gcloud_dir: $name の鍵は gcloud の中にない"
      fi
    else
      same "$gcloud_dir はない（作るときは docs/gcp-sa-token.md）"
    fi
    if [[ -f "$user_key" ]]; then
      run "rm $user_key（root の側に写した。古い鍵は admin で無効にする）" rm -f "$user_key"
    fi
  done
  # auth revoke は credentials.db の行を消すだけで、鍵の中身はファイルの空きに読める形で残る。作り直して消す
  local db seen=" "
  for entry in "${accounts[@]}"; do
    IFS='|' read -r _ _ gcloud_dir _ <<<"$entry"
    db="$gcloud_dir/credentials.db"
    [[ -f "$db" && "$seen" != *" $gcloud_dir "* ]] || continue
    seen+="$gcloud_dir "
    # dry-run では、これから revoke する所も作り直しの対象になる
    if db_has_key_residue "$db" || { ((!apply)) && [[ "$revoked" == *" $gcloud_dir "* ]]; }; then
      run "($user) VACUUM $db（消した鍵の中身が読める形で残っているので、作り直して消す）" vacuum_db "$db"
      if ((apply)) && db_has_key_residue "$db"; then die "$db に、消した鍵の中身がまだ残っている"; fi
    else
      same "$db に、消した鍵の残りはない"
    fi
  done
}

check_tokens() {  # --apply で、作業ユーザーの側を変える前に、移す鍵すべての token ができたことを確かめる
  ((apply)) || return 0
  local entry name user_key
  for entry in "${accounts[@]}"; do
    IFS='|' read -r name user_key _ _ <<<"$entry"
    [[ -f "$keys_dir/$name.json" || -f "$user_key" ]] || continue
    (($(token_left "$name") > 0)) \
      || die "$name の token が作れていない（journalctl -u gcp-sa-token-refresh.service を確かめる）。作業ユーザーの側（gcloud・鍵・リンク）は変えていない"
  done
}

link_shim() {
  step "gcloud の前に token を確かめる ~/.local/bin/gcloud（$repo/.local/bin/gcloud へのリンク）"
  local link="$home/.local/bin/gcloud" target="$repo/.local/bin/gcloud"
  if [[ -L "$link" && "$(readlink "$link")" == "$target" ]]; then
    same "$link -> $target"
  elif [[ -e "$link" || -L "$link" ]]; then
    die "$link が既にある（$target へのリンクではない）。中身を確かめて消してから実行し直す"
  else
    run "($user) ln -s $target $link" as_user ln -s "$target" "$link"
  fi
}

show_status() {
  step 'token の状態'
  local entry name left
  for entry in "${accounts[@]}" "$login_name|||"; do
    IFS='|' read -r name _ _ _ <<<"$entry"
    [[ -f "$keys_dir/$name.json" ]] || continue
    left="$(token_left "$name")"
    if ((left > 0)); then printf '  %s: 残り %s 秒\n' "$name" "$left"; else printf '  %s: token がない\n' "$name"; fi
  done
}

if [[ "$mode" == key-status || "$mode" == verify-key ]]; then  # 読むだけ。wsl/admin/rotate-dev-keys.sh が出力を読む
  user_key="" gcloud_dir="" configuration=""
  for entry in "${accounts[@]}"; do
    [[ "${entry%%|*}" != "$key_name" ]] || IFS='|' read -r _ user_key gcloud_dir configuration <<<"$entry"
  done
  [[ -n "$user_key" ]] || die "--$mode の名前が違う: $key_name"
  key="$keys_dir/$key_name.json"
  sa="$key_name@$project.iam.gserviceaccount.com"
  if [[ "$mode" == key-status ]]; then
    if [[ -f "$key" ]]; then
      id="$(key_id "$key")" || die "$key の鍵の ID を読めない"
      printf 'key_id\t%s\n' "$id"
    else
      printf 'key_id\t\n'
    fi
    [[ ! -f "$user_key" ]] || printf 'wait\t作業ユーザーの側に鍵がまだある: %s\n' "$user_key"
    if gcloud_has_account "$gcloud_dir" "$sa"; then printf 'wait\t作業ユーザーの gcloud の中に鍵がまだある: %s\n' "$gcloud_dir"; fi
    for left in "$key.prev" "$run_dir/.$key_name.prev"; do
      [[ ! -e "$left" ]] || printf 'wait\t前の --install-key の途中のものが残っている: %s\n' "$left"
    done
    [[ "$key_name" != "$colab_sa" ]] || old_colab_runtimes | sed 's/^/wait\t/'
    printf 'end\n'  # 途中で切れた出力と見分ける
    exit 0
  fi
  [[ -f "$key" ]] || die "$key がない"
  [[ "$(cat "$run_dir/$key_name/key_mtime" 2>/dev/null)" == "$(stat -c %Y "$key")" ]] && (($(token_left "$key_name") > 0)) \
    || die "$key_name の token が、今の鍵で作ったものではない（journalctl -u gcp-sa-token-refresh.service）"
  if [[ "$key_name" == "$colab_sa" ]]; then
    reading=(storage ls "gs://mlbot-data-$project/remote/")
  elif [[ "$key_name" == hc-remote-runner ]]; then
    reading=(compute zones list --filter=name=asia-northeast1-a)
  else
    reading=(run jobs list --region=asia-northeast1 --limit=1)
  fi
  # token の置き場所を明示する（ほかの資格情報で通ったものを、新しい鍵で通ったと取り違えない）
  if ! result="$(as_user env CLOUDSDK_CONFIG="$gcloud_dir" CLOUDSDK_AUTH_ACCESS_TOKEN_FILE="$run_dir/$key_name/token" \
    timeout 120 "${GCP_SA_TOKEN_SHIM:-$home/.local/bin/gcloud}" --configuration="$configuration" --project="$project" "${reading[@]}" </dev/null 2>&1)"; then
    tail -n 5 <<<"$result" >&2
    die "$key_name の token で gcloud ${reading[*]} が通らない"
  fi
  printf 'OK   %s: 鍵 %s で作った token で gcloud %s が通った\n' "$key_name" "$(key_id "$key")" "${reading[*]}"
  exit 0
fi

case "$mode" in
  install)
    import_keys check
    import_login check
    require_idle_colab '何も変えていない'
    install_root_files
    import_keys
    import_login
    step 'token を作る'
    refresh_now
    check_tokens
    link_shim  # 鍵を消す前に、token を渡すリンクを置く（置けなければ鍵を消さずに止まる）
    switch_gcloud
    check_login_token
    switch_colab  # token だけで Colab が動くことを確かめてから、colab のリンクを替え、ログインを消す
    ;;
  install-key)
    [[ "$key_name" =~ ^(dev-infra-viewer|dev-deployer|hc-remote-runner|mlbot-colab)$ ]] \
      || die "--install-key の名前は dev-infra-viewer・dev-deployer・hc-remote-runner・mlbot-colab のどれか: $key_name"
    [[ -d "$keys_dir" ]] || die "$keys_dir がない。先に引数なし（dry-run）→ --apply で入れる"
    step "$key_name の新しい鍵を標準入力から入れる"
    incoming="$(mktemp)"
    trap 'rm -f "$incoming"' EXIT
    chmod 0600 "$incoming"
    cat >"$incoming"
    email="$(key_email "$incoming")"
    [[ "$email" == "$key_name@$project.iam.gserviceaccount.com" ]] \
      || die "標準入力が $key_name の SA の鍵ではない（type が service_account で client_email が $key_name@$project… の鍵だけを入れる）"
    key="$keys_dir/$key_name.json"
    # 前の --install-key が途中で止まると脇に置いたものが残る。上書きすると本物の古い鍵を失うので、先に止める
    [[ ! -e "$key.prev" && ! -e "$run_dir/.$key_name.prev" ]] \
      || die "前の --install-key の途中のもの（$key.prev か $run_dir/.$key_name.prev）が残っている。どちらの鍵が今の鍵かを確かめ、要らない方を消してから実行し直す（docs/gcp-sa-token.md）"
    if [[ -f "$key" ]] && cmp -s "$incoming" "$key"; then
      same "$key（同じ鍵）"
      refresh_now
    elif ((apply)); then
      # 古い鍵と token を脇に置き、新しい鍵で token を作れたら消す。作れなければ古い鍵と token に戻す。
      # 古い token の残りが長くても新しい鍵で作り直すよう、token は脇に置く（作り直しは残りの短いものだけを作る）。
      [[ ! -f "$key" ]] || cp -p "$key" "$key.prev"
      [[ ! -d "$run_dir/$key_name" ]] || { rm -rf "${run_dir:?}/.$key_name.prev"; mv "$run_dir/$key_name" "$run_dir/.$key_name.prev"; }
      printf '  + install -m 0600 <標準入力> %s（古い鍵は %s.prev に置き、新しい鍵で token を作れたら消す）\n' "$key" "$key"
      install -m 0600 "$incoming" "$key"
      printf '  + systemctl start gcp-sa-token-refresh.service（新しい鍵で token を作る）\n'
      # ほかの鍵の失敗で start が失敗しても、この名前の token ができていれば新しい鍵は使える（古い token は脇に置いてある）
      systemctl start gcp-sa-token-refresh.service || true
      if [[ -s "$run_dir/$key_name/token" ]]; then
        rm -f "$key.prev"
        rm -rf "${run_dir:?}/.$key_name.prev"
      else
        if [[ -f "$key.prev" ]]; then mv "$key.prev" "$key"; else rm -f "$key"; fi
        rm -rf "${run_dir:?}/$key_name"
        [[ ! -d "$run_dir/.$key_name.prev" ]] || mv "$run_dir/.$key_name.prev" "$run_dir/$key_name"
        die "新しい鍵で token を作れなかった（journalctl -u gcp-sa-token-refresh.service）。古い鍵と token に戻した。GCP で鍵が有効か、作ってすぐなら数分待ってからやり直す"
      fi
    else
      printf '  (dry-run) install -m 0600 <標準入力> %s（古い鍵は token を作れるまで残す）\n' "$key"
      printf '  (dry-run) systemctl start gcp-sa-token-refresh.service（新しい鍵で token を作る。作れなければ古い鍵に戻す）\n'
    fi
    ;;
  uninstall-login)
    restore_login
    step 'root の側のログインと Colab の token を消す（SA の鍵と token はそのまま）'
    remove_path "$login_key"
    remove_path "$run_dir/$login_name"
    ;;
  uninstall)
    step '鍵を作業ユーザーの元の場所に戻し、gcloud の設定を鍵に戻す'
    for entry in "${accounts[@]}"; do
      IFS='|' read -r name user_key gcloud_dir configuration <<<"$entry"
      [[ -f "$keys_dir/$name.json" ]] || { same "$name: root の側に鍵がない"; continue; }
      if [[ -f "$user_key" ]] && cmp -s "$keys_dir/$name.json" "$user_key"; then
        same "$user_key"
      else
        run "($user) $user_key に鍵を戻す（0600）" \
          as_user sh -c 'umask 077; mkdir -p "$(dirname "$1")"; cat >"$1"' _ "$user_key" <"$keys_dir/$name.json"
      fi
      if [[ -d "$gcloud_dir" ]]; then
        unset_token_files "$gcloud_dir"
        # activate-service-account は選んだ configuration の account を変える。default 以外の SA で default を変えないよう指定する
        if [[ "$configuration" == default ]]; then
          run "($user) CLOUDSDK_CONFIG=$gcloud_dir gcloud auth activate-service-account --key-file $user_key" \
            as_user env CLOUDSDK_CONFIG="$gcloud_dir" "$gcloud_bin" auth activate-service-account --key-file "$user_key"
        elif [[ -f "$gcloud_dir/configurations/config_$configuration" ]]; then
          run "($user) CLOUDSDK_CONFIG=$gcloud_dir gcloud --configuration $configuration auth activate-service-account --key-file $user_key" \
            as_user env CLOUDSDK_CONFIG="$gcloud_dir" "$gcloud_bin" --configuration "$configuration" auth activate-service-account --key-file "$user_key"
        else
          same "$gcloud_dir に configuration $configuration がない（gcloud には鍵を入れず、鍵のファイルだけを戻した）"
        fi
      fi
    done
    restore_login
    step 'root の側を外す'
    for name in gcp-sa-token-refresh.timer gcp-sa-token-refresh.socket; do
      if systemctl is-enabled --quiet "$name" 2>/dev/null || systemctl is-active --quiet "$name" 2>/dev/null; then
        run "systemctl disable --now $name" systemctl disable --now "$name"
      else
        same "$name は止まっている"
      fi
    done
    for unit in "${units[@]}"; do remove_path "$unit_dir/$unit"; done
    remove_path "$sbin"
    remove_path "$tmpfiles"
    remove_path "$run_dir"
    remove_path "$test_root/run/gcp-sa-token-refresh.sock"
    remove_path "$etc_dir"
    run 'systemctl daemon-reload' systemctl daemon-reload
    link="$home/.local/bin/gcloud"
    if [[ -L "$link" && "$(readlink "$link")" == "$repo/.local/bin/gcloud" ]]; then
      run "($user) rm $link" as_user rm -f "$link"
    else
      same "$link はリンクしていない"
    fi
    ;;
esac

[[ "$mode" == uninstall* ]] || show_status
if ((apply)); then
  printf '\n完了。dev の作業ユーザーで次を実行して確かめる: bash %s/wsl/dev/verify-dev-boundary.sh\n' "$repo"
else
  printf '\ndry-run です（何も変えていない）。表示を確かめてから --apply を付けて実行する。\n'
fi
