#!/usr/bin/env bash
# dev の SA の鍵を作り直す（admin で実行する。Issue #107）。Windows の PowerShell から 1 行ずつ:
#   wsl -d Ubuntu-24.04 -- bash /home/issei/dotfiles/wsl/admin/rotate-dev-keys.sh
#   wsl -d Ubuntu-24.04 -- bash /home/issei/dotfiles/wsl/admin/rotate-dev-keys.sh --apply
# 1 行目は dry-run（変えることを表示するだけ）。SA ごとに次の順で行う:
#   1. 新しい鍵を admin に作る（0600、一時の置き場所）
#   2. dev の root に渡す（wsl/dev/setup-gcp-sa-token.sh --install-key）
#   3. 新しい鍵の token で、dev の gcloud の読み取りが通るかを確かめる。通らなければ、その SA はここで止める
#   4. その SA のほかの鍵を無効にする（消さない。表示する 1 行で戻せる）
#   5. admin に残る鍵のファイルを消す
# 最後に、作業ユーザーが読める Search Console 用の鍵（Compute Engine の既定の SA のもの）も無効にする。
# 途中で止まっても、実行し直せば続きから行う。終わった SA は変えない（鍵が 90 日より古くなれば、また作り直す）。
# 鍵の中身は表示しない。設計・手順・戻し方は docs/gcp-sa-token.md。
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: rotate-dev-keys.sh [--apply] [--skip NAME]...

--apply      変更する（付けなければ dry-run で、変更を表示するだけ）
--skip NAME  その名前を飛ばす（mlbot-colab・dev-deployer・dev-infra-viewer・search-console）
EOF
}

project="first-impression-490413"
# これより前に作られた鍵は、作業ユーザーが読めたもの。後で作られた鍵でも、作業ユーザーの側から root に移したものは、
# dev の側が記録していて（--key-status の from_user）、作り直す
exposed_before="2026-12-12T08:00:00Z"
max_age_days=90
# 名前 | admin に残る鍵のファイル（setup-dev-*-gcp.sh・mlbot-dev の deploy/colab/setup.sh が作る所と、脇に置いた古い鍵）
targets=(
  "mlbot-colab|$HOME/.config/mlbot/colab-sa.json|$HOME/.config/mlbot/colab-sa.old.json"
  "dev-deployer|$HOME/.config/dev-deployer/gcp-deployer-key.json|$HOME/.config/dev-deployer/gcp-deployer-key.old.json"
  "dev-infra-viewer|$HOME/.config/dev-infra/gcp-viewer-key.json|$HOME/.config/dev-infra/gcp-viewer-key.old.json"
)
search_sa="1072791952545-compute@developer.gserviceaccount.com"
search_key="8a1e4dfe31d4bbb3b783ecdc7eb8396a6f8d0951"
pending_dir="$HOME/.config/gcp-key-rotation"
dev_setup="/home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh"
retries="${ROTATE_RETRIES:-8}"             # 作ったばかりの鍵が使えるようになるまで、渡し直す回数
retry_seconds="${ROTATE_RETRY_SECONDS:-20}"

apply=0
skip=" "
while (($#)); do
  case "$1" in
    --apply) apply=1; shift ;;
    --skip)
      [[ "${2:-}" =~ ^(mlbot-colab|dev-deployer|dev-infra-viewer|search-console)$ ]] \
        || { usage >&2; exit 2; }
      skip+="$2 "; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

die() { printf 'rotate-dev-keys: %s\n' "$*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }
say() { printf '  %s\n' "$*"; }
plan() { if ((apply)); then printf '  + %s\n' "$*"; else printf '  (dry-run) %s\n' "$*"; fi; }

[[ "$(cat "${DOTFILES_ROLE_FILE:-/etc/dotfiles-role}" 2>/dev/null)" != dev ]] \
  || die 'dev ではなく admin（Ubuntu-24.04）で実行する'
command -v gcloud >/dev/null || die 'gcloud が見つからない'

# --- dev の root を呼ぶ（admin から Windows の wsl.exe を使う） ---
wsl_exe="${ROTATE_WSL:-}"
if [[ -z "$wsl_exe" ]]; then
  wsl_exe="$(command -v wsl.exe || true)"
  [[ -n "$wsl_exe" ]] || wsl_exe=/mnt/c/Windows/System32/wsl.exe
fi
[[ -x "$wsl_exe" ]] || die "wsl.exe が見つからない（$wsl_exe）。admin から Windows のプログラムを起動できないと、dev に鍵を渡せない"

dev_root() {  # dev_root <setup-gcp-sa-token.sh の引数...>: 標準入力はそのまま渡す。終了コードは dev の側のもの
  # 引用符の要らない引数だけを渡す。dev から来た表示の制御文字（端末を操作する並び）は落とす
  WSL_UTF8=1 WSLENV="${WSLENV:+$WSLENV:}WSL_UTF8" \
    "$wsl_exe" --cd / -d dev -u root --exec bash "$dev_setup" "$@" 2>&1 | LC_ALL=C tr -cd '\11\12\40-\176\200-\377'
}

# --- GCP と鍵のファイル ---
list_keys() {  # list_keys <SA>: ユーザーが作った鍵を「ID 作成時刻 状態」で 1 行ずつ（状態は on か off）
  local rows
  rows="$(CLOUDSDK_CORE_DISABLE_PROMPTS=1 gcloud iam service-accounts keys list --iam-account="$1" --project="$project" \
    --managed-by=user --format='value(name.basename(),validAfterTime,disabled)' </dev/null 2>"$work/err")" \
    || { sed 's/^/  /' "$work/err" >&2; return 1; }
  awk 'NF { print $1, $2, ($3 == "True" ? "off" : "on") }' <<<"$rows"
}

key_field() {  # key_field <鍵の JSON> <項目>: private_key_id か client_email（読めなければ失敗）
  /usr/bin/python3 -I - "$1" "$2" 2>/dev/null <<'PY'
import json, sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8-sig"))
except (OSError, ValueError):
    sys.exit(1)
if not isinstance(data, dict) or data.get("type") != "service_account" or not isinstance(data.get(sys.argv[2]), str):
    sys.exit(1)
print(data[sys.argv[2]])
PY
}

undo=()
disable_key() {  # disable_key <SA> <鍵の ID>
  plan "gcloud iam service-accounts keys disable $2 --iam-account=$1"
  undo+=("wsl -d Ubuntu-24.04 -- gcloud iam service-accounts keys enable $2 --iam-account=$1 --project=$project")
  ((apply)) || return 0
  CLOUDSDK_CORE_DISABLE_PROMPTS=1 gcloud iam service-accounts keys disable "$2" --iam-account="$1" --project="$project" \
    </dev/null >"$work/err" 2>&1 || { sed 's/^/  /' "$work/err"; return 1; }
}

work="$(mktemp -d)"
trap 'rm -rf "$work"; ((!apply)) || rm -f "$pending_dir"/*.partial' EXIT

rotate() {  # rotate <名前> <admin の鍵のファイル...>: 終わったら 0。待つ・失敗は 1（理由を表示する）
  local name="$1" sa="$1@$project.iam.gserviceaccount.com" pending="$pending_dir/$1.json"; shift
  local status line current="" from_user="" waits=() ended=0
  if ! status="$(dev_root --key-status "$name" </dev/null)"; then
    sed 's/^/  /' <<<"$status"
    say "dev の root で鍵の状態を読めない。何も変えていない（dev の /home/issei/dotfiles-main が古ければ、wsl -d dev -- git -C /home/issei/dotfiles-main pull --ff-only）"
    return 1
  fi
  while IFS= read -r line; do
    case "$line" in
      key_id$'\t'*) current="${line#*$'\t'}" ;;
      from_user$'\t'*) from_user=1 ;;
      wait$'\t'*) waits+=("${line#*$'\t'}") ;;
      end) ended=1 ;;
    esac
  done <<<"$status"
  ((ended)) || { say 'dev の root の返事が途中で切れている。何も変えていない'; return 1; }
  [[ -n "$current" ]] || { say 'dev の root にこの SA の鍵がない。先に setup-gcp-sa-token.sh --apply を行う。何も変えていない'; return 1; }
  [[ "$current" =~ ^[0-9A-Za-z_-]+$ ]] || { say 'dev の root の鍵の ID を読めない。何も変えていない'; return 1; }
  if ((${#waits[@]})); then
    for line in "${waits[@]}"; do say "! $line"; done
    say '上の ! が無くなってから（先に dev の setup-gcp-sa-token.sh --apply を行う）、実行し直す。この SA は何も変えない'
    return 1
  fi

  local rows id created state
  rows="$(list_keys "$sa")" || { say '鍵の一覧を読めない（admin の gcloud のログインを確かめる）。何も変えていない'; return 1; }
  local -A created_of=() state_of=()
  while read -r id created state; do
    [[ -n "$id" ]] || continue
    created_of[$id]="$created"; state_of[$id]="$state"
  done <<<"$rows"
  say "dev の root の今の鍵: $current（作成 ${created_of[$current]:-GCP に無い}）"

  # どの鍵を使うか: 前の実行で作りかけの鍵 → 今の鍵（作業ユーザーが読めたことがなく、90 日より新しい）→ 新しく作る
  local oldest target="" install=0
  oldest="$(date -u -d "$max_age_days days ago" +%Y-%m-%dT%H:%M:%SZ)"
  if ((apply)) && [[ -f "$pending" ]] && ! { id="$(key_field "$pending" private_key_id)" && [[ "${state_of[$id]:-}" == on ]]; }; then
    say "前の実行の鍵は使えないので消す: $pending"
    rm -f "$pending"
  fi
  if [[ -f "$pending" ]] && id="$(key_field "$pending" private_key_id)" && [[ "${state_of[$id]:-}" == on ]]; then
    target="$id"; install=1
    say "前の実行で作った鍵を使う: $target（$pending）"
  elif [[ "${state_of[$current]:-}" == on && -z "$from_user" && ! "${created_of[$current]}" < "$exposed_before" && ! "${created_of[$current]}" < "$oldest" ]]; then
    target="$current"
    say '今の鍵は作り直した後のもの（作らない）'
  else
    install=1
    plan "gcloud iam service-accounts keys create $pending --iam-account=$sa（0600。dev に渡した後で消す）"
    if ((apply)); then
      rm -f "$pending" "$pending.partial"
      if ! (umask 077; CLOUDSDK_CORE_DISABLE_PROMPTS=1 gcloud iam service-accounts keys create "$pending.partial" --iam-account="$sa" \
        --project="$project" </dev/null >"$work/err" 2>&1) || ! target="$(key_field "$pending.partial" private_key_id)"; then
        rm -f "$pending.partial"
        sed 's/^/  /' "$work/err"
        say '鍵を作れなかった。古い鍵は有効なまま'
        return 1
      fi
      chmod 0600 "$pending.partial"
      mv "$pending.partial" "$pending"
      say "作った鍵: $target"
    fi
  fi

  if ((install)); then
    plan "dev の root に渡す: wsl.exe -d dev -u root --exec bash $dev_setup --install-key $name --apply（標準入力に鍵）"
    if ((apply)); then
      local attempt reply
      for ((attempt = 1; ; attempt++)); do
        if reply="$(dev_root --install-key "$name" --apply <"$pending")"; then break; fi
        if ((attempt >= retries)) || [[ "$reply" != *"新しい鍵で token を作れなかった"* ]]; then
          tail -n 6 <<<"$reply" | sed 's/^/  /'
          say '新しい鍵を dev に入れられなかった。dev は前の鍵のまま、古い鍵も有効なまま。実行し直すと、作った鍵で続ける'
          return 1
        fi
        say "新しい鍵がまだ使えない。$retry_seconds 秒待って渡し直す（$attempt/$retries）"
        sleep "$retry_seconds"
      done
    fi
  fi

  # 作り直さないと決めた鍵・新しい鍵のほかは、有効なものを全部無効にする
  local others=() file files=()
  for id in "${!state_of[@]}"; do
    if [[ "$id" == "$target" ]]; then continue; fi
    if [[ "${state_of[$id]}" == on ]]; then others+=("$id"); else
      say "もう無効: $id（作成 ${created_of[$id]}）"
      undo+=("wsl -d Ubuntu-24.04 -- gcloud iam service-accounts keys enable $id --iam-account=$sa --project=$project")
    fi
  done
  for file in "$@"; do
    [[ -e "$file" ]] || continue
    if [[ "$(key_field "$file" client_email || true)" == "$sa" ]]; then files+=("$file"); else say "$file はこの SA の鍵ではないので消さない"; fi
  done
  if ((!install && ${#others[@]} == 0 && ${#files[@]} == 0)); then
    say '変更なし: 作り直しは終わっている'
    return 0
  fi

  plan "dev で、$name の今の鍵の token の gcloud の読み取りを確かめる（通らなければここで止め、古い鍵は有効なまま残す）"
  if ((apply)); then
    local now
    now="$(dev_root --key-status "$name" </dev/null)" || true
    if ! reply="$(dev_root --verify-key "$name" </dev/null)" || ! grep -qxF "key_id"$'\t'"$target" <<<"$now" || grep -q '^wait' <<<"$now"; then
      { grep '^wait' <<<"$now" || true; tail -n 6 <<<"$reply"; } | sed 's/^/  /'
      say '確かめが通らなかった。どの鍵も無効にしていない。実行し直すと続きから行う'
      return 1
    fi
    sed 's/^/  /' <<<"$reply"
  fi
  for id in "${others[@]}"; do
    disable_key "$sa" "$id" || { say "$id を無効にできなかった。実行し直す"; return 1; }
  done
  if ((apply && ${#others[@]})); then
    rows="$(list_keys "$sa")" || { say '無効にした後の一覧を読めない。実行し直して確かめる'; return 1; }
    for id in "${others[@]}"; do
      grep -q "^$id .* off$" <<<"$rows" || { say "$id がまだ有効と出る。少し待って実行し直す"; return 1; }
    done
  fi
  if ((install)); then files+=("$pending"); fi
  for file in "${files[@]}"; do
    plan "rm $file"
    if ((apply)); then rm -f "$file"; fi
  done
}

search_console() {  # 作業ユーザーが読める Search Console 用の鍵を無効にする
  local rows row
  say "鍵 $search_key（$search_sa）。dev の ~/.config/gsc-mcp/search-console-sa.json。Codex の MCP サーバー gsc は動かなくなる"
  rows="$(list_keys "$search_sa")" || { say '鍵の一覧を読めない。何も変えていない'; return 1; }
  row="$(grep "^$search_key " <<<"$rows" || true)"
  case "$row" in
    '') say '変更なし: この鍵は GCP にもう無い' ;;
    *' off')
      say '変更なし: もう無効になっている'
      undo+=("wsl -d Ubuntu-24.04 -- gcloud iam service-accounts keys enable $search_key --iam-account=$search_sa --project=$project") ;;
    *) disable_key "$search_sa" "$search_key" || { say '無効にできなかった'; return 1; } ;;
  esac
}

if ((apply)); then
  install -d -m 0700 "$pending_dir"
  exec 9>"$pending_dir/.lock"
  flock -n 9 || die 'ほかの rotate-dev-keys.sh が動いている'
fi

summary=() unfinished=0
for entry in "${targets[@]}"; do
  IFS='|' read -r name file_a file_b <<<"$entry"
  step "$name"
  if [[ "$skip" == *" $name "* ]]; then say '飛ばす（--skip）'; summary+=("$name: 飛ばした（--skip）"); continue; fi
  if rotate "$name" "$file_a" "$file_b"; then summary+=("$name: OK"); else summary+=("$name: 終わっていない（上の理由）"); unfinished=1; fi
done
step 'Search Console 用の鍵（別の手順）'
if [[ "$skip" == *' search-console '* ]]; then say '飛ばす（--skip）'; summary+=('search-console: 飛ばした（--skip）')
elif search_console; then summary+=('search-console: OK'); else summary+=('search-console: 終わっていない（上の理由）'); unfinished=1; fi

if ((${#undo[@]})); then
  step '戻すとき（PowerShell。1 行で、その鍵がまた使えるようになる）'
  printf '%s\n' "${undo[@]}"
fi
step 'まとめ'
for line in "${summary[@]}"; do say "$line"; done
if ((!apply)); then
  printf '\ndry-run です（何も変えていない）。表示を確かめてから --apply を付けて実行する。\n'
elif ((unfinished)); then
  printf '\n終わっていないものがある。理由を直して同じ行を実行し直す（終わったものは変えない）。\n'
else
  printf '\n完了。PowerShell で wsl --terminate Ubuntu-24.04 を実行して admin を止める。\n'
fi
exit "$unfinished"
