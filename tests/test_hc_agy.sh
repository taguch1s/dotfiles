#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
script="$root/.local/bin/hc-agy"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# 偽の agy を用意し、渡された引数を 1 行ずつ記録する
fake_agy="$tmp/agy"
record="$tmp/args.txt"
cat <<'EOF' >"$fake_agy"
#!/usr/bin/env bash
printf '%s\n' "$@" >"$FAKE_AGY_RECORD"
printf '%s\n' "${HC_SUPERVISOR_TARGET-unset}" >"$FAKE_AGY_RECORD.target"
EOF
chmod +x "$fake_agy"

# 偽の hc。本物の hc の session に問い合わせない
unset HC_TERMINAL_ID HC_SUPERVISOR_TARGET
export HC_BIN="$tmp/hc"
cat <<'EOF' >"$HC_BIN"
#!/usr/bin/env bash
[[ "$*" == 'ls --json' ]] || exit 2
printf '%s\n' '{"terminals":[{"address":"t1s8"},{"address":"t2","name":"supervisor"},{"address":"t10","parent":"t1s8"},{"address":"t11","parent":"t2"},{"address":"t13"},{"address":"t14","parent":"t99"}]}'
exit "${FAKE_HC_STATUS:-0}"
EOF
chmod +x "$HC_BIN"

# 設定とロールファイルを用意
export XDG_CONFIG_HOME="$tmp/config"
mkdir -p "$XDG_CONFIG_HOME/herdr-core/agy"
printf '# supervisor\n' >"$XDG_CONFIG_HOME/herdr-core/agy/supervisor-prompt.md"
printf '# worker\n' >"$XDG_CONFIG_HOME/herdr-core/agy/worker-prompt.md"
role_file="$tmp/dotfiles-role"

export HC_AGY_BIN="$fake_agy"
export HC_AGY_ROLE_FILE="$role_file"
export FAKE_AGY_RECORD="$record"

# dev 以外では拒否される
printf 'admin\n' >"$role_file"
if "$script" worker >/dev/null 2>&1; then
  echo 'Expected hc-agy to fail outside dev distro' >&2
  exit 1
fi

# dev で引数なし起動（hc テンプレート経由: -i を付けない）
printf 'dev\n' >"$role_file"
"$script" worker
grep -qx -- '--dangerously-skip-permissions' "$record"
grep -qx -- 'Gemini 4 Neon (Medium)' "$record"
if grep -qx -- '-i' "$record"; then
  echo 'Expected no -i flag when invoked without initial prompt' >&2
  exit 1
fi

# dev で監督役（既定モデル: Gemini 4 Neon (High)、初期依頼文あり）
"$script" supervisor "作業を開始"
grep -qx -- '--dangerously-skip-permissions' "$record"
grep -qx -- 'Gemini 4 Neon (High)' "$record"
grep -qx -- '-i' "$record"
grep -q 'supervisor-prompt.md' "$record"
grep -q '作業を開始' "$record"

# dev でワーカー（短縮モデル名・effort 指定・-- 経由で - 始まりの依頼文）
"$script" worker --model neon-medium --effort high -- "- Issue #1 を修正"
grep -qx -- 'Gemini 4 Neon (Medium)' "$record"
grep -qx -- '--effort' "$record"
grep -qx -- 'high' "$record"
grep -qx -- '-i' "$record"
grep -q 'worker-prompt.md' "$record"
grep -q -- '- Issue #1 を修正' "$record"

# ワーカーの監督役は起動した親。名前が supervisor なら supervisor、それ以外なら address
check_target() {  # <期待する送り先> <説明>
  local notice=0 want_notice=1
  [[ "$1" != supervisor ]] || want_notice=0
  [[ "$(cat "$record.target")" == "$1" ]] || { echo "$2: expected target $1, got $(cat "$record.target")" >&2; exit 1; }
  grep -qx -- '依頼文' "$record" || { echo "$2: task missing" >&2; exit 1; }
  if grep -q 'このワーカーの監督役の送信先は' "$record"; then notice=1; fi
  [[ "$notice" == "$want_notice" ]] || { echo "$2: unexpected notice state $notice" >&2; exit 1; }
}
HC_TERMINAL_ID=t10 "$script" worker '依頼文'
check_target t1s8 '通常の親'
grep -q 'hc send supervisor はすべて hc send t1s8 と読み替えて' "$record"
HC_SUPERVISOR_TARGET=t77 HC_TERMINAL_ID=t11 "$script" worker '依頼文'
check_target supervisor 'supervisor の親'
HC_SUPERVISOR_TARGET=t77 "$script" worker '依頼文'
check_target supervisor 'hc の外'
for id in t13 t14 t98; do
  HC_TERMINAL_ID="$id" "$script" worker '依頼文'
  check_target supervisor "親が分からない $id"
done
FAKE_HC_STATUS=1 HC_TERMINAL_ID=t10 "$script" worker '依頼文'
check_target supervisor 'hc の失敗'
HC_BIN="$tmp/none" HC_TERMINAL_ID=t10 "$script" worker '依頼文'
check_target supervisor 'hc が無い'
# 引数なし（テンプレート）では -i を付けず、環境変数で渡す（worker-prompt.md が読む）
HC_TERMINAL_ID=t10 "$script" worker
[[ "$(cat "$record.target")" == t1s8 ]] || { echo 'Expected target without initial prompt' >&2; exit 1; }
if grep -qx -- '-i' "$record"; then echo 'Expected no -i flag for template launch' >&2; exit 1; fi
grep -q 'HC_SUPERVISOR_TARGET' "$root/.config/herdr-core/agy/worker-prompt.md"
HC_SUPERVISOR_TARGET=t77 HC_TERMINAL_ID=t10 "$script" supervisor '依頼文'
[[ "$(cat "$record.target")" == unset ]] || { echo 'Expected no target for supervisor role' >&2; exit 1; }

# topic（Herdr app の Antigravity タブ）: dev 以外でも動き、権限を広げない。正常終了でだけ記録を閉じる（Issue #119）
cat <<'EOF' >"$fake_agy"
#!/usr/bin/env bash
printf '%s\n' "$@" >"$FAKE_AGY_RECORD"
printf '%s\n' "${HC_AGY_ROLE:-}" >"$FAKE_AGY_RECORD.role"
exit "${FAKE_AGY_STATUS:-0}"
EOF
fake_restore="$tmp/hc-tab-restore"
closed="$tmp/closed.txt"
cat <<'EOF' >"$fake_restore"
#!/usr/bin/env bash
printf '%s %s\n' "$*" "${HC_TERMINAL_ID:-}" >>"$FAKE_CLOSED"
EOF
chmod +x "$fake_restore"
export HC_TAB_RESTORE_BIN="$fake_restore" FAKE_CLOSED="$closed"
printf 'admin\n' >"$role_file"

HC_TERMINAL_ID=t101 "$script" topic --resume c-1
grep -qx -- '--resume' "$record"
grep -qx -- 'c-1' "$record"
grep -qx -- 'topic' "$record.role"
if grep -q -- '--dangerously-skip-permissions\|--model' "$record"; then
  echo 'Expected hc-agy topic not to add permission or model flags' >&2
  exit 1
fi
[[ "$(cat "$closed")" == 'close --agy t101' ]] || { echo "Expected close --agy after normal exit: $(cat "$closed")" >&2; exit 1; }

# 異常終了では閉じず、終了コードをそのまま返す
rm -f "$closed"
status=0
FAKE_AGY_STATUS=3 HC_TERMINAL_ID=t101 "$script" topic || status=$?
[[ "$status" -eq 3 ]] || { echo "Expected exit status 3, got $status" >&2; exit 1; }
[[ ! -e "$closed" ]] || { echo 'Expected no close after abnormal exit' >&2; exit 1; }

# hc の外では agy に置き換わるだけ（記録しない）
(unset HC_TERMINAL_ID; "$script" topic)
[[ ! -e "$closed" ]] || { echo 'Expected no close outside hc' >&2; exit 1; }

echo 'hc-agy tests passed'
