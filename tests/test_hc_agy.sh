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
EOF
chmod +x "$fake_agy"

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
