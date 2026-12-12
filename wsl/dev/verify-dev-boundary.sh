#!/usr/bin/env bash
# dev ディストリの境界が効いているかを、作業ユーザーの立場で確かめる（root 不要、何も変更しない）。
# setup-dev-distro.sh のあと wsl --terminate してから実行する。手順は docs/wsl-dev-distro.md。
set -uo pipefail

failures=0
long_lived=0      # 作業ユーザーが読める、期限の長い資格情報の数
scan_complete=0   # 資格情報の確認が最後まで動いた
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

# GCP・AWS（Issue #107、docs/gcp-sa-token.md）: dev の作業ユーザーが読める資格情報は、root が作る 1 時間の token
# （/run/gcp-sa-token/<名前>/token）だけにする。鍵は root だけが読める /etc/gcp-sa-token/keys に置く。
# - 作業ユーザーが読める期限の長い資格情報は、どれも NG（LONG）。例外の一覧は持たない（ユーザー、2026-12-12）。
#   最後の行で「期限の長い資格情報を作業ユーザーが読めるか」を答える。
# - 決まった場所だけでなく、ホーム全体のファイルを中身で探す（SA の鍵と Google の refresh token。gcloud の credentials.db に
#   残った消した行や、ログ・会話の記録も含む）。見ない所は下の SKIP_*（一覧と理由は docs/gcp-sa-token.md の「境界の確かめ」）。
# - ユーザー本人の資格情報（service account 以外）も NG（docs/infra-credentials.md）。
# - AWS は、`aws login` の cache の refresh token と、期限のない access key を NG にする。
# - token は gcloud の設定に書かず、~/.local/bin/gcloud（shim）が、呼び出し元が自分の資格情報を渡さないときだけ渡す
#   （既定の ~/.config/gcloud は dev-infra-viewer、その configuration mlbot-colab は mlbot-colab、deploy の専用の設定は
#   dev-deployer、hc-remote の専用の設定は hc-remote-runner）。
#   設定に auth/access_token_file があれば NG（呼び出し元が渡す資格情報より優先され、別の SA で動く）。
#   仕組みが入っていて、PATH で最初の gcloud が shim でなければ WARN。
# - ユーザー本人の Google のログイン（Colab 用、Issue #110）も root の側（colab-user）に置き、Colab の範囲だけの token を渡す。
#   root に移した後、PATH で最初の colab が token で動かす wrapper でなければ WARN。
# - token のファイルがほかのユーザーに読める、root の鍵の置き場所が作業ユーザーに読める、のどちらも NG。
# 1 行ごとに「OK|NG|LONG|WARN 説明」を出し、最後に DONE を出す（LONG は期限の長い資格情報の NG）。
[[ ! -t 2 ]] || printf '（ホーム全体を、期限の長い資格情報がないか探しています。1〜2 分かかります）\n' >&2
gcp_lines="$(python3 - "$HOME" "${GCP_SA_TOKEN_DIR:-/run/gcp-sa-token}" "${GCP_SA_TOKEN_KEYS_DIR:-/etc/gcp-sa-token/keys}" \
  "${DEV_KEY_MAX_AGE_DAYS:-90}" <<'PY' 2>&1
import configparser, errno, glob, json, mmap, os, re, shutil, sqlite3, stat, sys, time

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
# 中身を見ないもの（一覧と理由は docs/gcp-sa-token.md の「境界の確かめ」。変えるときは文書も変える）
SKIP_NAMES = {"node_modules", ".venv", "venv", "site-packages", "__pycache__", ".git",
              ".mypy_cache", ".ruff_cache", ".pytest_cache"}
SKIP_DIRS = {os.path.join(home, path) for path in (".cache", ".npm", ".nvm", ".elan", ".vscode-server", ".local/share/uv")}
SKIP_SUFFIXES = {".parquet", ".npz", ".npy", ".pkl", ".pt", ".bin", ".gz", ".zst", ".zip", ".whl",
                 ".png", ".jpg", ".so", ".a", ".o", ".olean", ".ilean", ".pyc"}
# SA の鍵: PEM の秘密鍵（JSON の中では改行が \\n になる）で、近くに service_account の字があるもの
PEM = re.compile(rb"-----BEGIN (?:RSA )?PRIVATE KEY-----(?:\\+[nr]|\s)*[A-Za-z0-9+/]{40}")
# Google の refresh token（1// で始まる約 100 字。URL の中では 1%2F%2F）。前の字を見て、base64 の途中と取り違えない
# AWS の期限のない access key（ID が AKIA で始まるもの。一時の鍵は ASIA）と、その近くの secret
AWS_ID = re.compile(rb"(?<![A-Za-z0-9/+])AKIA[0-9A-Z]{16}(?![A-Za-z0-9/+])")
AWS_SECRET = re.compile(rb"(?i)secret_?access_?key[\"'\\\\]*\s*[=:]\s*[\"'\\\\]*[A-Za-z0-9/+]{40}(?![A-Za-z0-9/+=])")
REFRESH = re.compile(rb"(?<![A-Za-z0-9+/_-])1(?://|%2F%2F)[A-Za-z0-9_-]{40,}")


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
    users, keys = set(), set()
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
    if users:
        out("LONG", f"gcloud の資格情報にユーザー本人のもの（service account 以外）がある: {root}: {' '.join(sorted(users))}")
    if keys:
        out("LONG", f"gcloud の中に SA の鍵がある（作業ユーザーが読める）: {root}: {' '.join(sorted(local(k) for k in keys))}。{doc} の手順で root の側へ移す")
    if not users and not keys:
        out("OK", f"gcloud の中に SA の鍵もユーザー本人の資格情報もない: {root}")
    pinned = token_files_in(root)
    if pinned:
        out("NG", f"gcloud の設定に auth/access_token_file がある: {root}: {' '.join(pinned)}。呼び出し元が渡す鍵"
            f"（CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE）より優先され、その呼び出しが {token_name} で動く。"
            f"gcloud config unset auth/access_token_file で消す（token は ~/.local/bin/gcloud が渡す。{doc}）")
if not any_gcloud:
    out("OK", "gcloud の設定がない（~/.config/gcloud・~/.config/dev-deployer/gcloud・~/.config/hc-remote/gcloud）")


def kinds_in(path):
    """そのファイルに書かれた期限の長い資格情報の種類（sa・refresh・aws）。普通のファイルだけを読む（リンク・FIFO は開かない）。"""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size == 0 or os.pread(fd, 4, 0) == b"\x7fELF":
            return set()
        with mmap.mmap(fd, 0, access=mmap.ACCESS_READ) as data:
            found = set()
            if data.find(b"PRIVATE KEY-----") >= 0:
                for match in PEM.finditer(data):
                    if b"service_account" in data[max(0, match.start() - 4000):match.end() + 6000]:
                        found.add("sa")
                        break
            if (data.find(b"1//") >= 0 or data.find(b"1%2F%2F") >= 0) and REFRESH.search(data):
                found.add("refresh")
            if data.find(b"AKIA") >= 0:
                for match in AWS_ID.finditer(data):
                    if AWS_SECRET.search(data[max(0, match.start() - 2000):match.end() + 2000]):
                        found.add("aws")
                        break
            return found
    finally:
        os.close(fd)


# 作業ユーザーが読める、期限の長い Google・AWS の資格情報（ホーム全体を中身で探す）
hits, scanned, unread = [], 0, []
# 確かめなくてよい失敗: 消えた、作業ユーザーに読めない、リンク・ソケットなど普通のファイルでない
PASS = {errno.ENOENT, errno.EACCES, errno.EPERM, errno.ELOOP, errno.ENXIO, errno.ENODEV}
for directory, subdirs, files in os.walk(home):
    subdirs[:] = [d for d in subdirs if d not in SKIP_NAMES and os.path.join(directory, d) not in SKIP_DIRS]
    for name in files:
        if os.path.splitext(name)[1] in SKIP_SUFFIXES:
            continue
        path = os.path.join(directory, name)
        target = path
        if os.path.islink(path):  # 先がホームの中なら、そこで見る。外なら先のファイルを見る
            target = os.path.realpath(path)
            if target.startswith(home + os.sep):
                continue
        kinds = None
        for _ in range(2):  # 見ている間に縮んだら（ValueError）もう 1 度だけ見る
            try:
                kinds = kinds_in(target)
                break
            except OSError as error:
                if error.errno in PASS:
                    break
                problem = error
            except ValueError as error:
                problem = error
        else:
            unread.append(f"{path}（{problem}）")
        if kinds is None:
            continue
        scanned += 1
        if kinds:
            hits.append((path, kinds))
hints = {
    os.path.join(config, "mlbot", "colab-sa.json"): f"mlbot-colab の鍵。{doc} の「mlbot-colab の鍵」の手順で root の側へ移す",
    os.path.join(config, "gsc-mcp", "search-console-sa.json"):
        f"Codex の MCP サーバー gsc が読む、Compute Engine の既定の SA の鍵。{doc} の「まだ token にしていない鍵」",
    os.path.join(home, ".gemini", "antigravity-cli", "antigravity-oauth-token"):
        "Antigravity CLI（agy）のログイン。cloud-platform の範囲を含む。agy logout で消す。docs/antigravity-cli.md",
    os.path.join(home, ".gemini", "antigravity-cli", "antigravity-oauth-token-unified"):
        "Antigravity CLI（agy）のログイン。cloud-platform の範囲を含む。agy logout で消す。docs/antigravity-cli.md",
}
for path, kinds in sorted(hits):
    what = "・".join({"sa": "SA の鍵", "refresh": "Google のログインの refresh token", "aws": "AWS の期限のない access key"}[kind] for kind in sorted(kinds, reverse=True))
    if path in hints:
        how = hints[path]
    elif os.path.basename(path) == "credentials.db":
        how = f"gcloud が消した行の中身も残る。{doc} の手順（setup-gcp-sa-token.sh --apply）で作り直して消す"
    else:
        how = f"{doc} の手順で root の側へ移すか、要らなければ消す"
    out("LONG", f"作業ユーザーが読めるファイルに {what} がある: {path}（{how}）")
if unread:
    out("NG", f"中身を確かめられなかったファイルがある（{len(unread)} 個）: {' '.join(unread[:3])}")
if not hits and not unread:
    out("OK", f"ホームのファイル {scanned} 個に、SA の鍵も Google の refresh token も AWS の access key も書かれていない（見ない所は {doc} の「境界の確かめ」）")

# AWS: `aws login`（と SSO）の cache の refresh token、期限のない access key
aws_found = False
for sub, logout in (("login", "aws logout --all"), ("sso", "aws sso logout")):
    for path in sorted(glob.glob(os.path.join(home, ".aws", sub, "cache", "*.json"))):
        try:
            with open(path) as handle:
                data = json.load(handle)
        except (OSError, ValueError):
            continue
        if isinstance(data, dict) and data.get("refreshToken"):
            aws_found = True
            out("LONG", f"AWS のログインの refresh token がある: {path}（{logout} で消す。ファイルが残れば rm で消す）")
static = configparser.ConfigParser(interpolation=None, strict=False)
try:
    static.read([os.path.join(home, ".aws", "credentials"), os.path.join(home, ".aws", "config")])
except (configparser.Error, OSError, UnicodeDecodeError):
    out("NG", "~/.aws の credentials・config を読めない（形が崩れている？）")
for section in static.sections():
    if static.get(section, "aws_secret_access_key", fallback="") and not static.get(section, "aws_session_token", fallback=""):
        aws_found = True
        out("LONG", f"AWS の期限のない access key がある: ~/.aws の [{section}]（AWS の側で無効にし、ファイルから消す）")
if not aws_found:
    out("OK", "~/.aws に refresh token も期限のない access key もない")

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

if not unread:
    print("DONE\t")
PY
)"
while IFS=$'\t' read -r level text; do
  case "$level" in
    OK) ok "$text" ;;
    NG) ng "$text" ;;
    LONG) ng "$text"; long_lived=$((long_lived + 1)) ;;
    DONE) scan_complete=1 ;;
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
# root の鍵（token の置き場所の key_mtime）について出す（環境変数 DEV_KEY_MAX_AGE_DAYS、既定 90 日）。

if ((failures)); then
  printf '\n%d 件の NG があります。docs/wsl-dev-distro.md と、上の行にある文書を確認してください。\n' "$failures"
else
  printf '\n境界の確認はすべて OK です。\n'
fi
# この確かめの外にある、期限の長いログイン（受け入れたリスク。docs/infra-credentials.md の棚卸し）。黙って「読めない」と言わない
others=()
for entry in "GitHub:.config/gh/hosts.yml" "Modal:.modal.toml" "Claude:.claude/.credentials.json" "Codex:.codex/auth.json"; do
  [[ ! -r "$HOME/${entry#*:}" ]] || others+=("${entry%%:*}（~/${entry#*:}）")
done
((${#others[@]} == 0)) || printf 'この確かめの外: %s のログインは期限が長く、作業ユーザーが読める（docs/infra-credentials.md）\n' "$(printf '%s・' "${others[@]}" | sed 's/・$//')"
# 最後の行: 目標（Issue #107）に届いているか
if ((long_lived)); then
  printf '期限の長い GCP・AWS の資格情報を作業ユーザーが読めるか: 読める（%d か所）。目標に届いていない\n' "$long_lived"
elif ((!scan_complete)); then
  printf '期限の長い GCP・AWS の資格情報を作業ユーザーが読めるか: 確かめられなかった（上の NG）\n'
else
  printf '期限の長い GCP・AWS の資格情報を作業ユーザーが読めるか: 読めない。目標に届いている\n'
fi
((failures == 0))
