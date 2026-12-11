#!/usr/bin/env bash
# dev ディストリの境界が効いているかを、作業ユーザーの立場で確かめる（root 不要、何も変更しない）。
# setup-dev-distro.sh のあと wsl --terminate してから実行する。手順は docs/wsl-dev-distro.md。
set -uo pipefail

failures=0
ok() { printf 'OK    %s\n' "$*"; }
ng() { printf 'NG    %s\n' "$*"; failures=$((failures + 1)); }

if [[ "$(cat /etc/dotfiles-role 2>/dev/null)" == dev ]]; then
  ok '役割の印: /etc/dotfiles-role = dev'
else
  ng '役割の印 /etc/dotfiles-role が dev ではない'
fi

((EUID != 0)) || ng 'root で実行している（作業ユーザーで実行してください）'

groups=" $(id -nG) "
for group in sudo admin docker lxd; do
  if [[ "$groups" == *" $group "* ]]; then
    ng "作業ユーザーが $group グループに入っている"
  fi
done
[[ "$groups" =~ \ (sudo|admin|docker|lxd)\  ]] || ok "root 相当のグループに入っていない（$(id -nG)）"

if sudo -n true 2>/dev/null; then
  ng 'パスワードなしで sudo できる'
else
  ok 'パスワードなしの sudo はできない'
fi

if [[ ":$PATH:" == *:/mnt/* ]]; then
  ng "PATH に Windows のパスが入っている: $PATH"
else
  ok 'PATH に Windows のパスがない'
fi

interop_enabled=0
for entry in /proc/sys/fs/binfmt_misc/WSLInterop*; do
  [[ -e "$entry" ]] || continue
  [[ "$(head -n1 "$entry" 2>/dev/null)" == enabled ]] && interop_enabled=1
done
if ((interop_enabled)); then
  ng '.exe を起動する binfmt（WSLInterop）が有効'
else
  ok '.exe を起動する binfmt（WSLInterop）がない'
fi

mounts="$(grep ' drvfs ' /etc/fstab 2>/dev/null | awk '{print $2}')"

# /mnt の下に見えてよいのは、/mnt/wsl（全ディストリ共有の tmpfs）、/mnt/wslg（WSLg の tmpfs とシステム領域。
# Herdr app を dev の WSLg で使うため）、fstab の mount point およびその親だけ。
# /mnt/wslg の中は辿らず、Windows のファイルを見せる mount（9p・drvfs・virtiofs）がないことだけを下で確かめる。
allowed() {
  local path="$1" mount_point
  [[ "$path" == /mnt/wsl || "$path" == /mnt/wslg ]] && return 0
  for mount_point in $mounts; do
    [[ "$mount_point" == "$path" || "$mount_point" == "$path"/* ]] && return 0
  done
  return 1
}
unexpected=()
while IFS= read -r path; do
  allowed "$path" || unexpected+=("$path")
done < <(find /mnt -mindepth 1 \( -path /mnt/wsl -o -path /mnt/wslg $(printf -- '-o -path %s ' $mounts) \) -prune -print -o -print 2>/dev/null)
while read -r _ mount_point fstype _; do
  case "$mount_point" in /mnt/wslg|/mnt/wslg/*) ;; *) continue ;; esac
  case "$fstype" in 9p|drvfs|virtiofs) unexpected+=("$mount_point($fstype)") ;; esac
done </proc/self/mounts
if ((${#unexpected[@]})); then
  ng "/mnt に想定外のものが見える: ${unexpected[*]:0:5}"
else
  ok '/mnt に Windows のドライブが見えない（VS Code 用の mount だけ）'
fi
if [[ -z "$mounts" ]]; then
  ng '/etc/fstab に VS Code 用の drvfs mount がない'
fi
for mount_point in $mounts; do
  if ! mountpoint -q "$mount_point"; then
    ng "mount されていない: $mount_point"
  elif touch "$mount_point/.dotfiles-write-test" 2>/dev/null; then
    rm -f "$mount_point/.dotfiles-write-test"
    ng "書き込める: $mount_point"
  else
    ok "読み取り専用で mount されている: $mount_point"
  fi
done

if python3 -c 'import json, sys; sys.exit(0 if json.load(open(sys.argv[1])).get("skipDangerousModePermissionPrompt") is True else 1)' \
  "$HOME/.claude/settings.json" 2>/dev/null; then
  ok 'Claude Code: bypassPermissions の確認ダイアログを省く設定がある'
else
  ng "$HOME/.claude/settings.json に skipDangerousModePermissionPrompt: true がない（hc の起動が確認ダイアログで止まる）"
fi

# GCP（Issue #107、docs/gcp-sa-token.md）: dev の作業ユーザーが読める GCP の資格情報は、root が SA の鍵から作る
# 1 時間の token（/run/gcp-sa-token/<名前>/token）だけにする。SA の鍵は root だけが読める /etc/gcp-sa-token/keys に置く。
# - 作業ユーザーが読める SA の鍵（~/.config の下の鍵のファイル、gcloud の credentials.db・legacy_credentials）があれば NG。
#   例外は、token に換えられない理由を docs に書いた鍵（mlbot-colab・gsc-mcp）だけで、WARN にする。
# - ユーザー本人の資格情報（service account 以外）があれば NG（docs/infra-credentials.md）。
# - token は gcloud の設定に書かず、~/.local/bin/gcloud（shim）が、呼び出し元が自分の資格情報を渡さないときだけ渡す
#   （既定の ~/.config/gcloud は dev-infra-viewer、deploy の専用の設定は dev-deployer、hc-remote の専用の設定は hc-remote-runner）。
#   設定に auth/access_token_file があれば NG（呼び出し元が渡す鍵より優先され、Colab の鍵の呼び出しまで別の SA で動く）。
#   仕組みが入っていて、PATH で最初の gcloud が shim でなければ WARN。
# - ユーザー本人の Google のログイン（Colab 用、Issue #110）も root の側（colab-user）に置き、Colab の範囲だけの token を渡す。
#   root に移した後、PATH で最初の colab が token で動かす wrapper でなければ WARN。
#   ~/.config/gcloud・~/.config/colab-cli に refresh token の形の文字列が書かれたファイル（gcloud のログなど）があれば NG。
# - token のファイルがほかのユーザーに読める、root の鍵の置き場所が作業ユーザーに読める、のどちらも NG。
# 1 行ごとに「OK|NG|WARN 説明」を出す。
gcp_lines="$(python3 - "$HOME" "${GCP_SA_TOKEN_DIR:-/run/gcp-sa-token}" "${GCP_SA_TOKEN_KEYS_DIR:-/etc/gcp-sa-token/keys}" \
  "${DEV_KEY_MAX_AGE_DAYS:-90}" <<'PY' 2>&1
import configparser, json, os, re, shutil, sqlite3, stat, sys, time

home, token_root, keys_dir, max_age = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
max_age = int(max_age) if max_age.isdigit() else 90
config = os.path.join(home, ".config")
doc = "docs/gcp-sa-token.md"
# token を使う gcloud の設定と、その token の名前
token_configs = {
    os.path.join(config, "gcloud"): "dev-infra-viewer",
    os.path.join(config, "dev-deployer", "gcloud"): "dev-deployer",
    os.path.join(config, "hc-remote", "gcloud"): "hc-remote-runner",
}
# 鍵のまま残す鍵（token に換えられない理由は docs/gcp-sa-token.md の「鍵のまま残すもの」）
kept_key_files = {
    os.path.join(config, "mlbot", "colab-sa.json"): "mlbot-colab（Colab の runtime に渡して長い job で使う）",
    os.path.join(config, "gsc-mcp", "search-console-sa.json"): "gsc-mcp（MCP サーバーが鍵のファイルを直接読む）",
}
kept_in_gcloud = {(os.path.join(config, "gcloud"), "mlbot-colab")}


def out(level, text):
    print(f"{level}\t{text}")


def local(account):
    return account.split("@", 1)[0]


def is_sa(account):
    return account.endswith(".gserviceaccount.com")


def accounts(path, table):
    db = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    try:
        # access_tokens.db にはアカウント以外（ADC のキャッシュのハッシュ）も入るので、メールアドレスの形だけを見る
        return {row[0] for row in db.execute(f"SELECT account_id FROM {table}") if "@" in row[0]}
    finally:
        db.close()


def token_files_in(root):
    """その設定ディレクトリの configuration のうち、auth/access_token_file を持つものの名前。"""
    found = []
    directory = os.path.join(root, "configurations")
    for entry in sorted(os.listdir(directory)) if os.path.isdir(directory) else []:
        if not entry.startswith("config_"):
            continue
        parser = configparser.ConfigParser(interpolation=None)
        try:
            parser.read(os.path.join(directory, entry))
        except configparser.Error:
            continue
        if parser.get("auth", "access_token_file", fallback="").strip():
            found.append(entry[len("config_"):])
    return found


any_gcloud = False
for root, token_name in token_configs.items():
    if not os.path.isdir(root):
        continue
    any_gcloud = True
    users, keys, kept = set(), set(), set()
    for name, table in (("credentials.db", "credentials"), ("access_tokens.db", "access_tokens")):
        path = os.path.join(root, name)
        if not os.path.exists(path):
            continue
        try:
            found = accounts(path, table)
        except sqlite3.Error as error:
            users.add(f"{name} を読めない（{error}）")
            continue
        users.update(a for a in found if not is_sa(a))
        if name == "credentials.db":  # access_tokens.db の SA は 1 時間で切れる token の写しなので見ない
            keys.update(a for a in found if is_sa(a))
    legacy = os.path.join(root, "legacy_credentials")
    if os.path.isdir(legacy):
        for entry in os.listdir(legacy):
            (keys if is_sa(entry) else users).add(entry)
    adc = os.path.join(root, "application_default_credentials.json")
    if os.path.exists(adc):
        try:
            data = json.load(open(adc))
            kind = data.get("type") if isinstance(data, dict) else "unknown"
        except (OSError, ValueError):
            kind = "unreadable"
        if kind == "service_account":
            keys.add("application_default_credentials.json")
        else:
            users.add(f"application_default_credentials.json（type={kind}。Colab 用なら {doc} の「Colab のログイン」で root の側へ移す）")
    for account in sorted(keys):
        if (root, local(account)) in kept_in_gcloud:
            kept.add(account)
    keys -= kept
    if users:
        out("NG", f"gcloud の資格情報にユーザー本人のもの（service account 以外）がある: {root}: {' '.join(sorted(users))}")
    if keys:
        out("NG", f"gcloud の中に SA の鍵がある（作業ユーザーが読める）: {root}: {' '.join(sorted(local(k) for k in keys))}。{doc} の手順で root の側へ移す")
    for account in sorted(kept):
        out("WARN", f"gcloud の中に鍵のまま残している SA がある: {root}: {local(account)}（理由は {doc} の「鍵のまま残すもの」）")
    if not users and not keys:
        out("OK", f"gcloud の中に SA の鍵もユーザー本人の資格情報もない: {root}")
    pinned = token_files_in(root)
    if pinned:
        out("NG", f"gcloud の設定に auth/access_token_file がある: {root}: {' '.join(pinned)}。呼び出し元が渡す鍵"
            f"（CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE。mlbot-dev の Colab など）より優先され、その呼び出しが {token_name} で動く。"
            f"gcloud config unset auth/access_token_file で消す（token は ~/.local/bin/gcloud が渡す。{doc}）")
if not any_gcloud:
    out("OK", "gcloud の設定がない（~/.config/gcloud・~/.config/dev-deployer/gcloud・~/.config/hc-remote/gcloud）")

# ~/.config の下の、作業ユーザーが読める SA の鍵のファイル
for directory, _, files in os.walk(config):
    for name in files:
        path = os.path.join(directory, name)
        if not name.endswith(".json") or os.path.islink(path):
            continue
        try:
            if os.path.getsize(path) > 1024 * 1024:
                continue
            with open(path) as handle:
                data = json.load(handle)
        except (OSError, ValueError, UnicodeDecodeError):
            continue
        if not (isinstance(data, dict) and data.get("type") == "service_account" and data.get("private_key")):
            continue
        if name == "application_default_credentials.json" and directory in token_configs:
            continue  # 上の gcloud の確認で数えた
        if path in kept_key_files:
            age = int((time.time() - os.stat(path).st_mtime) // 86400)
            out("WARN", f"鍵のまま残している SA の鍵: {path}: {kept_key_files[path]}。{age} 日前のもの（理由と作り直しは {doc}）")
        elif os.path.basename(directory) == "legacy_credentials" or os.path.basename(os.path.dirname(directory)) == "legacy_credentials":
            continue  # gcloud の中の鍵は上で数えた
        else:
            out("NG", f"作業ユーザーが読める SA の鍵のファイルがある: {path}。{doc} の手順で root の側へ移す")

# root の鍵の置き場所と token
if os.path.isdir(keys_dir) or os.path.exists(os.path.dirname(keys_dir)):
    readable = os.access(keys_dir, os.R_OK) or os.access(keys_dir, os.X_OK)
    if readable:
        out("NG", f"root の鍵の置き場所が作業ユーザーから読める: {keys_dir}")
    else:
        out("OK", f"root の鍵の置き場所は作業ユーザーから読めない: {keys_dir}")
else:
    out("WARN", f"SA の鍵から token を作る仕組みが入っていない（{keys_dir} がない）。{doc}")
if os.path.isdir(token_root):
    for name in sorted(os.listdir(token_root)):
        target = os.path.join(token_root, name)
        token = os.path.join(target, "token")
        if not os.path.isfile(token):
            continue
        if stat.S_IMODE(os.stat(token).st_mode) & 0o007:
            out("NG", f"token がほかのユーザーにも読める: {token}")
        try:
            left = int(open(os.path.join(target, "expiry")).read().strip()) - int(time.time())
        except (OSError, ValueError):
            left = -1
        if left > 0:
            out("OK", f"token {name} の残りは {left} 秒")
        else:
            out("WARN", f"token {name} の期限が切れている（次の gcloud で作り直す。続くなら journalctl -u 'gcp-sa-token-refresh*'）")
        try:
            age = int((time.time() - int(open(os.path.join(target, "key_mtime")).read().strip())) // 86400)
        except (OSError, ValueError):
            continue
        if name == "colab-user":  # ユーザー本人のログイン（鍵ではない。作り直しはログインし直し）
            out("OK", f"ユーザー本人のログイン {name}（Colab 用）は root の側にあり、{age} 日前のもの")
        elif age > max_age:
            out("WARN", f"SA の鍵 {name} が {age} 日前のもの（{max_age} 日より古い）。{doc} の「鍵の作り直し」で作り直す")
        else:
            out("OK", f"SA の鍵 {name} は {age} 日前のもの（{max_age} 日以内）")
    # token は gcloud の設定ではなく ~/.local/bin/gcloud が渡すので、PATH で最初の gcloud がそれでなければ使えない
    first = shutil.which("gcloud")
    try:
        is_shim = first is not None and "dotfiles の gcp-sa-token" in open(os.path.realpath(first), errors="replace").read(65536)
    except OSError:
        is_shim = False
    if is_shim:
        out("OK", f"PATH で最初の gcloud は token を渡す shim: {first}")
    else:
        out("WARN", f"PATH で最初の gcloud が token を渡す shim ではない: {first or 'なし'}"
            f"（~/.local/bin/gcloud を dotfiles の .local/bin/gcloud へリンクし、PATH で /usr/bin より前に置く。{doc}）")
    # ユーザー本人のログインを root に移した後は、Colab CLI を token で動かす ~/.local/bin/colab が要る（Issue #110）
    if os.path.isdir(os.path.join(token_root, "colab-user")):
        first = shutil.which("colab")
        try:
            is_wrapper = first is not None and "dotfiles の colab-token" in open(os.path.realpath(first), errors="replace").read(65536)
        except OSError:
            is_wrapper = False
        if is_wrapper:
            out("OK", f"PATH で最初の colab は token で動かす wrapper: {first}")
        else:
            out("WARN", f"PATH で最初の colab が token で動かす wrapper ではない: {first or 'なし'}"
                f"（~/.local/bin/colab を dotfiles の .local/bin/colab へリンクする。{doc} の「Colab のログイン」）")

# 作業ユーザーが読める所に、Google のログインの refresh token（1// で始まる）が書かれたファイル（gcloud のログなど。Issue #110）
refresh_like = re.compile(rb"1//[A-Za-z0-9_-]{20,}")
leaks = []
for top in (os.path.join(config, "gcloud"), os.path.join(config, "colab-cli")):
    for directory, _, files in os.walk(top):
        for name in files:
            path = os.path.join(directory, name)
            if name == "application_default_credentials.json" or os.path.islink(path):
                continue  # ADC のファイルは上の gcloud の確認で数えた
            try:  # FIFO などで止まらないよう、普通のファイルだけを読む
                fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            except OSError:
                continue
            with os.fdopen(fd, "rb") as handle:
                if stat.S_ISREG(os.fstat(fd).st_mode) and refresh_like.search(handle.read()):
                    leaks.append(path)
if leaks:
    out("NG", f"作業ユーザーが読めるファイルに refresh token の形の文字列がある（{len(leaks)} 個）: {' '.join(sorted(leaks)[:3])}"
        f"。{doc} の「Colab のログイン」の手順で消す")
else:
    out("OK", "~/.config/gcloud・~/.config/colab-cli に refresh token の形の文字列が書かれたファイルがない")
PY
)"
while IFS=$'\t' read -r level text; do
  case "$level" in
    OK) ok "$text" ;;
    NG) ng "$text" ;;
    WARN) printf 'WARN  %s\n' "$text" ;;
    *) [[ -z "$level$text" ]] || ng "GCP の確認が失敗した: $level $text" ;;
  esac
done <<<"$gcp_lines"

# 採らなかった承認つきの仕組みの SA（prod-infra・infra-planner・prod-deployer-*。docs/infra-approval.md の「採らない案」）。
# GCP には無いが、作られても資格情報を dev に置かない。
# ~/.config の下のどの gcloud の設定・鍵のファイル（client_email）にもないことを確かめる。
deployer_found="$(python3 - "$HOME/.config" <<'PY' 2>&1
import json, os, re, sqlite3, sys

root = sys.argv[1]
pattern = re.compile(r"(?<![a-z0-9-])(?:prod-deployer-[a-z0-9-]*|prod-infra|infra-planner)@[a-z0-9.-]+")
found = set()
for directory, subdirs, files in os.walk(root):
    for name in files:
        path = os.path.join(directory, name)
        try:
            if os.path.islink(path) or os.path.getsize(path) > 1024 * 1024:
                continue
            if name in ("credentials.db", "access_tokens.db"):
                db = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
                table = "credentials" if name == "credentials.db" else "access_tokens"
                for (account,) in db.execute(f"SELECT account_id FROM {table}"):
                    if pattern.search(account):
                        found.add(f"{path}: {account}")
            elif name.endswith(".json"):
                with open(path) as handle:
                    data = json.load(handle)
                email = data.get("client_email", "") if isinstance(data, dict) else ""
                if isinstance(email, str) and pattern.match(email):
                    found.add(f"{path}: {email}")
            elif os.path.basename(directory) == "configurations" or name == "properties":
                with open(path, errors="replace") as handle:
                    for match in pattern.finditer(handle.read()):
                        found.add(f"{path}: {match.group(0)}")
        except (OSError, ValueError, sqlite3.Error):
            continue
    # legacy_credentials/<account>/ はディレクトリ名がアカウント
    if os.path.basename(directory) == "legacy_credentials":
        found.update(f"{directory}: {d}" for d in subdirs if pattern.search(d))
print("\n".join(sorted(found)))
PY
)"
if [[ -n "$deployer_found" ]]; then
  ng "本番の SA（prod-infra・infra-planner・prod-deployer-*）の資格情報が dev にある: $(tr '\n' ' ' <<<"$deployer_found")"
else
  ok '本番の SA（prod-infra・infra-planner・prod-deployer-*）の資格情報が ~/.config の下にない'
fi

# SA の鍵の古さ（組織のポリシーで有効期限を強制できないので WARN を出す。NG にはしない）は、上の GCP の確認が
# root の鍵（token の置き場所の key_mtime）と、鍵のまま残す鍵について出す（環境変数 DEV_KEY_MAX_AGE_DAYS、既定 90 日）。

if ((failures)); then
  printf '\n%d 件の NG があります。docs/wsl-dev-distro.md を確認してください。\n' "$failures"
  exit 1
fi
printf '\n境界の確認はすべて OK です。\n'
