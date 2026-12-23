#!/usr/bin/env bash
# hc-claude が dev ディストリでだけ、権限確認なしの引数で claude を起動することを、偽の claude で検証する。
set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
launcher="$repository_root/.local/bin/hc-claude"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

config="$fixture/config/herdr-core/claude"
mkdir -p "$fixture/bin" "$config"
cp "$repository_root/.config/herdr-core/claude/session-settings.json" "$config/"
touch "$config/worker-prompt.md" "$config/supervisor-prompt.md"
export XDG_CONFIG_HOME="$fixture/config" HC_CLAUDE_ROLE_FILE="$fixture/dotfiles-role" HC_CLAUDE_BIN="$fixture/bin/claude"
export HC_CLAUDE_STATE_DIR="$fixture/state" HOME="$fixture/home"
unset HC_TERMINAL_ID HC_SUPERVISOR_TARGET
# 偽の hc。本物の hc の session に問い合わせない。
export HC_BIN="$fixture/bin/hc"
cat >"$HC_BIN" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == 'ls --json' ]] || exit 2
cat "$(dirname "$0")/ls.json"
exit "${FAKE_HC_STATUS:-0}"
EOF
chmod +x "$HC_BIN"
cat >"$fixture/bin/ls.json" <<'EOF'
{"hidden_finished":0,"terminals":[
{"address":"t1s8"},{"address":"t2","name":"supervisor"},{"address":"t3","name":"lead"},
{"address":"t10","name":"w","parent":"t1s8"},{"address":"t11","parent":"t2"},{"address":"t12","parent":"t3"},
{"address":"t13"},{"address":"t14","parent":"t99"}]}
EOF
cat >"$HC_CLAUDE_BIN" <<'EOF'
#!/usr/bin/env bash
(IFS=$'\x1f'; printf '%s\n' "$*") >"$(dirname "$0")/args"
printf '%s\n' "${HC_CLAUDE_ROLE-unset}" >"$(dirname "$0")/role"
printf '%s\n' "${HC_SUPERVISOR_TARGET-unset}" >"$(dirname "$0")/target"
EOF
chmod +x "$HC_CLAUDE_BIN"

failures=0
ng() { printf 'NG   %s\n' "$*" >&2; failures=1; }
ok() { printf 'OK   %s\n' "$*"; }
args() { tr '\037' ' ' <"$fixture/bin/args"; }

# 役割が使わない道具（2026-12-06）。--disallowed-tools は値を複数取るので、別のオプションの前に置く。
worker_deny="AskUserQuestion,SendFeedback,ScheduleWakeup,Artifact,ListAgents,CronCreate,CronDelete,CronList,DesignSync,EnterWorktree,ExitWorktree,RemoteTrigger,PushNotification,SendToProject,SendToProjectContext,McpTaskCheck,EnterPlanMode,ExitPlanMode,mcp__claude-artifacts,mcp__claude_ai_Claude_Docs"
supervisor_deny="SendFeedback,ScheduleWakeup,Artifact,DesignSync,mcp__claude-artifacts,mcp__claude_ai_Claude_Docs"

echo dev >"$HC_CLAUDE_ROLE_FILE"
"$launcher" worker '依頼文'
expected="--model opus --effort medium --permission-mode bypassPermissions --settings $config/session-settings.json --disallowed-tools $worker_deny --append-system-prompt-file $config/worker-prompt.md 依頼文"
[[ "$(args)" == "$expected" ]] && ok 'dev: ワーカーを effort medium・bypassPermissions・hc 用 settings・役割のプロンプトで起動する' \
  || ng "ワーカーの引数が違う: $(args)"
"$launcher" supervisor
[[ "$(args)" == "--model opus --effort high "*"--append-system-prompt-file $config/supervisor-prompt.md" ]] && ok 'dev: 監督役は opus・effort high・監督役のプロンプトで起動する' \
  || ng "監督役の引数が違う: $(args)"
[[ "$(args)" == *"--settings $config/session-settings.json --disallowed-tools $supervisor_deny --append-system-prompt-file "* ]] \
  && ok '道具: 監督役は使わない道具だけを外す' || ng "監督役の外す道具が違う: $(args)"
# 外す一覧に、役割が使う道具が入っていないこと（ワーカー: Bash・Read・Edit・Write・Skill・Agent など、監督役は加えて
# AskUserQuestion・Cron*・ListAgents）。
python3 - "$worker_deny" "$supervisor_deny" <<'EOF' && ok '道具: 役割が使う道具は外さない' || ng '役割が使う道具を外している'
import sys
worker, supervisor = (set(a.split(",")) for a in sys.argv[1:3])
worker_keep = {"Bash", "Read", "Edit", "Write", "Skill", "Agent", "Task", "ToolSearch", "Monitor", "TaskStop", "SendMessage", "WebSearch", "ReportFindings"}
supervisor_keep = worker_keep | {"AskUserQuestion", "CronCreate", "CronDelete", "CronList", "ListAgents"}
assert not worker & worker_keep, worker & worker_keep
assert not supervisor & supervisor_keep, supervisor & supervisor_keep
EOF

# 監督役が fable のときだけ --fallback-model opus を足す（opus の監督役とワーカーには足さない）。
fallback=" --fallback-model opus"
"$launcher" supervisor --model fable '依頼文'
[[ "$(args)" == *"/supervisor-prompt.md$fallback 依頼文" ]] && ok '切り替え先: 監督役の fable には --fallback-model opus を足す' \
  || ng "監督役 fable の切り替え先が違う: $(args)"
"$launcher" supervisor '依頼文'
[[ "$(args)" != *--fallback-model* ]] && ok '切り替え先: 監督役の opus（既定）には足さない' || ng "監督役 opus に切り替え先が付いた: $(args)"
worker_bad=0
for m in opus sonnet; do
  "$launcher" worker --model "$m" '依頼文'
  [[ "$(args)" != *--fallback-model* ]] || { ng "ワーカー $m に切り替え先が付いた: $(args)"; worker_bad=1; }
done
[[ "$worker_bad" == 0 ]] && ok '切り替え先: ワーカーには足さない'

# モデル: 既定は opus。ワーカーだけ役割の直後の --model で opus / sonnet を選べる（#33）。
worker_tail="--effort medium --permission-mode bypassPermissions --settings $config/session-settings.json --disallowed-tools $worker_deny --append-system-prompt-file $config/worker-prompt.md"
"$launcher" worker --model sonnet '依頼文'
[[ "$(args)" == "--model sonnet $worker_tail 依頼文" ]] \
  && ok 'モデル: ワーカーは --model sonnet で sonnet を使い、--model を claude に二重に渡さない' || ng "--model sonnet の引数が違う: $(args)"
"$launcher" worker --model=sonnet '依頼文'
[[ "$(args)" == "--model sonnet $worker_tail 依頼文" ]] && ok 'モデル: --model=sonnet の形も受け付ける' || ng "--model=sonnet の引数が違う: $(args)"
"$launcher" worker --model opus '依頼文'
[[ "$(args)" == "--model opus $worker_tail 依頼文" ]] && ok 'モデル: --model opus を明示できる' || ng "--model opus の引数が違う: $(args)"
bad_ok=1
for bad in haiku Sonnet fable 'opus sonnet' claude-sonnet-4-5 ''; do
  "$launcher" worker --model "$bad" '依頼文' 2>"$fixture/err"
  [[ "$(args)" == "--model opus $worker_tail 依頼文" ]] || { ng "許可しないモデル '$bad' で opus に戻らない: $(args)"; bad_ok=0; }
  grep -q '許可していないモデル' "$fixture/err" || { ng "許可しないモデル '$bad' を黙って捨てた"; bad_ok=0; }
done
[[ "$bad_ok" == 1 ]] && ok 'モデル: 許可しない名前（opus・sonnet 以外）は警告して opus で起動する（起動は止めない）'
"$launcher" supervisor --model opus 2>"$fixture/err"
[[ "$(args)" == "--model opus --effort high "*"--append-system-prompt-file $config/supervisor-prompt.md" && ! -s "$fixture/err" ]] \
  && ok 'モデル: 監督役は --model opus で opus を使う（既定）' || ng "監督役の --model opus の扱いが違う: $(args) / $(cat "$fixture/err")"
"$launcher" supervisor --model=fable 2>"$fixture/err"
[[ "$(args)" == "--model fable --effort high "* && ! -s "$fixture/err" ]] \
  && ok 'モデル: 監督役は --model=fable を明示できる' || ng "監督役の --model=fable の扱いが違う: $(args) / $(cat "$fixture/err")"
"$launcher" supervisor --model sonnet 2>"$fixture/err"
[[ "$(args)" == "--model opus --effort high "* && "$(args)" != *sonnet* ]] && grep -q '許可していないモデルなので、opus を使います' "$fixture/err" \
  && ok 'モデル: 監督役に許可しないモデルは、警告して既定の opus で起動する' || ng "監督役の --model の扱いが違う: $(args) / $(cat "$fixture/err")"

# effort: ワーカーだけ役割の直後の --effort で替えられる（#53）。既定は medium、値は claude --effort が受け付ける全部。
effort_tail() { printf '%s' "--effort $1 --permission-mode bypassPermissions --settings $config/session-settings.json --disallowed-tools $worker_deny --append-system-prompt-file $config/worker-prompt.md"; }
effort_ok=1
for value in low medium high xhigh max; do
  "$launcher" worker --effort "$value" '依頼文' 2>"$fixture/err"
  [[ "$(args)" == "--model opus $(effort_tail "$value") 依頼文" && ! -s "$fixture/err" ]] \
    || { ng "--effort $value の引数が違う: $(args)"; effort_ok=0; }
done
[[ "$effort_ok" == 1 ]] && ok 'effort: ワーカーは --effort low|medium|high|xhigh|max で起動し、--effort を claude に二重に渡さない'
"$launcher" worker --effort=xhigh '依頼文'
[[ "$(args)" == "--model opus $(effort_tail xhigh) 依頼文" ]] && ok 'effort: --effort=xhigh の形も受け付ける' || ng "--effort=xhigh の引数が違う: $(args)"
"$launcher" worker --model sonnet --effort high '依頼文'
first="$(args)"
"$launcher" worker --effort high --model=sonnet '依頼文'
[[ "$first" == "--model sonnet $(effort_tail high) 依頼文" && "$(args)" == "$first" ]] \
  && ok 'effort: --model と --effort はどちらの順でもよい' || ng "--model と --effort の組み合わせが違う: $first / $(args)"
bad_ok=1
for bad in High extreme 'high max' 'medium high' ''; do
  "$launcher" worker --effort "$bad" '依頼文' 2>"$fixture/err"
  [[ "$(args)" == "--model opus $(effort_tail medium) 依頼文" ]] || { ng "許可しない effort '$bad' で medium に戻らない: $(args)"; bad_ok=0; }
  grep -q '許可していない値' "$fixture/err" || { ng "許可しない effort '$bad' を黙って捨てた"; bad_ok=0; }
done
[[ "$bad_ok" == 1 ]] && ok 'effort: 許可しない値は警告して medium で起動する（起動は止めない）'
"$launcher" supervisor --effort low --model opus 2>"$fixture/err"
[[ "$(args)" == "--model opus --effort high "*"/supervisor-prompt.md" && "$(args)" != *"--effort low"* ]] && grep -q '監督役の effort は high のまま' "$fixture/err" \
  && ok 'effort: 監督役への --effort は警告して無視する（high のまま）' || ng "監督役の --effort の扱いが違う: $(args) / $(cat "$fixture/err")"
python3 - "$repository_root/.config/herdr-core/templates/claude-supervisor.md" "$repository_root/.config/herdr-core/templates/claude-supervisor-fable.md" \
  "$repository_root/dotfiles.toml" <<'PY' && ok 'テンプレート: claude-supervisor は opus（--model なし）、claude-supervisor-fable は --model fable、どちらも link する' \
  || ng '監督役のテンプレートが違う'
import re, sys, tomllib
def command(path):
    return re.search(r"^command: (.*)$", open(path).read(), re.M).group(1)
assert command(sys.argv[1]) == "hc-claude supervisor", command(sys.argv[1])
assert command(sys.argv[2]) == "hc-claude supervisor --model fable", command(sys.argv[2])
# 依頼文の前置き（本文）は同じにする（モデル以外の振る舞いを変えない）。
body = lambda p: open(p).read().split("---\n", 2)[2]
assert body(sys.argv[1]) == body(sys.argv[2])
sources = {c.get("source") for c in tomllib.load(open(sys.argv[3], "rb"))["config"]}
for name in ("claude-supervisor.md", "claude-supervisor-fable.md"):
    assert ".config/herdr-core/templates/" + name in sources, name
PY
python3 - "$repository_root/.config/herdr-core/templates/claude-worker.md" "$repository_root/.config/herdr-core/templates/claude-worker-high.md" \
  "$repository_root/dotfiles.toml" <<'EOF' && ok 'テンプレート: claude-worker-high は --model opus --effort high で、本文は claude-worker と同じ。link する' \
  || ng 'effort high のワーカーのテンプレートが違う'
import re, sys, tomllib
read = lambda p: open(p).read()
assert re.search(r"^command: (.*)$", read(sys.argv[2]), re.M).group(1) == "hc-claude worker --model opus --effort high"
body = lambda p: read(p).split("---\n", 2)[2]
assert body(sys.argv[1]) == body(sys.argv[2])
sources = {c.get("source") for c in tomllib.load(open(sys.argv[3], "rb"))["config"]}
assert ".config/herdr-core/templates/claude-worker-high.md" in sources
EOF
if "$launcher" worker --model 2>/dev/null; then ng '値のない --model を受け付けた'; else ok 'モデル: 値のない --model は使い方の誤りとして拒否'; fi
python3 - "$repository_root/.config/herdr-core/templates/claude-worker.md" "$repository_root/.config/herdr-core/templates/claude-worker-sonnet.md" \
  "$repository_root/dotfiles.toml" <<'EOF' && ok 'テンプレート: claude-worker は opus（--model なし）、claude-worker-sonnet は --model sonnet、どちらも link する' \
  || ng 'ワーカーのテンプレートが違う'
import re, sys, tomllib
def command(path):
    return re.search(r"^command: (.*)$", open(path).read(), re.M).group(1)
assert command(sys.argv[1]) == "hc-claude worker", command(sys.argv[1])
assert command(sys.argv[2]) == "hc-claude worker --model sonnet", command(sys.argv[2])
# 依頼文の前置き（本文）は同じにする（モデル以外の振る舞いを変えない）。
body = lambda p: open(p).read().split("---\n", 2)[2]
assert body(sys.argv[1]) == body(sys.argv[2])
sources = {c.get("source") for c in tomllib.load(open(sys.argv[3], "rb"))["config"]}
assert {".config/herdr-core/templates/claude-worker.md", ".config/herdr-core/templates/claude-worker-sonnet.md"} <= sources
EOF

# 役割（claude-token-metrics record が hc.role に記録する）。呼び出し元の値は持ち込まない。
role_of() { cat "$fixture/bin/role"; }
HC_CLAUDE_ROLE=supervisor "$launcher" worker x
[[ "$(role_of)" == worker ]] && ok '役割: ワーカーは HC_CLAUDE_ROLE=worker（呼び出し元の値を上書きする）' || ng "ワーカーの役割が違う: $(role_of)"
"$launcher" supervisor
[[ "$(role_of)" == supervisor ]] && ok '役割: 監督役は HC_CLAUDE_ROLE=supervisor' || ng "監督役の役割が違う: $(role_of)"

# ワーカーの監督役は起動した親。名前が supervisor なら supervisor、それ以外なら address。
target_of() { cat "$fixture/bin/target"; }
for pair in t10=t1s8 t12=t3; do
  want="${pair#*=}"
  HC_TERMINAL_ID="${pair%=*}" "$launcher" worker '依頼文'
  [[ "$(target_of)" == "$want" && "$(args)" == "--model opus $worker_tail --append-system-prompt このワーカーの監督役の送信先は $want です。プロンプト中の hc send supervisor はすべて hc send $want と読み替えて実行してください。"*"<hc from=\"$want\">"*" 依頼文" ]] \
    && ok "監督役: 親が supervisor でなければ親の address（$want）を監督役にし、プロンプトに足す" || ng "通常の親の扱いが違う: $(target_of) / $(args)"
done
target_default() {  # <説明>。直前の起動が supervisor を監督役にし、プロンプトに何も足していないこと
  [[ "$(target_of)" == supervisor && "$(args)" == "--model opus $worker_tail 依頼文" ]] && ok "監督役: $1" || ng "$1: $(target_of) / $(args)"
}
HC_SUPERVISOR_TARGET=t77 HC_TERMINAL_ID=t11 "$launcher" worker '依頼文'
target_default '親が supervisor なら supervisor のまま（呼び出し元の値も持ち込まない）'
HC_SUPERVISOR_TARGET=t77 "$launcher" worker '依頼文'; target_default 'hc の外では supervisor'
HC_TERMINAL_ID=t13 "$launcher" worker '依頼文'; target_default '親が無ければ supervisor'
HC_TERMINAL_ID=t14 "$launcher" worker '依頼文'; target_default '親がもう居なければ supervisor'
HC_TERMINAL_ID=t98 "$launcher" worker '依頼文'; target_default '自分が一覧に無ければ supervisor'
FAKE_HC_STATUS=1 HC_TERMINAL_ID=t10 "$launcher" worker '依頼文'; target_default 'hc が失敗したら supervisor'
HC_BIN="$fixture/none" HC_TERMINAL_ID=t10 "$launcher" worker '依頼文'; target_default 'hc が無ければ supervisor'
HC_BIN=/bin/echo HC_TERMINAL_ID=t10 "$launcher" worker '依頼文'; target_default 'hc の出力が読めなければ supervisor'
HC_SUPERVISOR_TARGET=t77 HC_TERMINAL_ID=t10 "$launcher" supervisor
[[ "$(target_of)" == unset && "$(args)" != *"--append-system-prompt "* ]] && ok '監督役: 監督役の役割には送り先を付けない' || ng "監督役の役割に送り先が付いた: $(target_of) / $(args)"

# hc 上の監督役: claude が終わったとき入れ替えの印があれば、印の依頼文で起動し直す。
state="$fixture/state"
cat >"$fixture/bin/claude-restart-once" <<'EOF'
#!/usr/bin/env bash
dir="$(dirname "$0")"
printf '%s\n' "${*: -1}" >>"$dir/runs"
if [[ ! -e "$dir/restarted" ]]; then
  touch "$dir/restarted"
  [[ -f "$HC_CLAUDE_STATE_DIR/t5.pid" ]] || echo 'no pid file' >>"$dir/runs"
  printf '新しい依頼' >"$HC_CLAUDE_STATE_DIR/t5.restart"
fi
exit 3
EOF
chmod +x "$fixture/bin/claude-restart-once"
status=0
HC_TERMINAL_ID=t5 HC_CLAUDE_STATE_DIR="$state" HC_CLAUDE_BIN="$fixture/bin/claude-restart-once" \
  "$launcher" supervisor '最初の依頼' >/dev/null || status=$?
[[ "$(tr '\n' '|' <"$fixture/bin/runs")" == '最初の依頼|新しい依頼|' ]] \
  && ok 'hc 上の監督役: 入れ替えの印があれば、同じプロセスの中で印の依頼文で claude を起動し直す' \
  || ng "起動し直しが違う: $(cat "$fixture/bin/runs")"
[[ "$status" == 3 && ! -e "$state/t5.pid" && ! -e "$state/t5.restart" ]] \
  && ok 'hc 上の監督役: 印が無ければ claude の終了コードで終わり、印を片付ける' || ng "終わり方が違う: status=$status / $(ls "$state")"
rm -f "$fixture/bin/runs" "$fixture/bin/restarted"
HC_TERMINAL_ID=t6 HC_CLAUDE_STATE_DIR="$state" HC_CLAUDE_BIN="$fixture/bin/claude-restart-once" "$launcher" worker x >/dev/null || true
[[ ! -e "$state/t6.pid" ]] && ok 'ワーカーは入れ替えの仕組みを使わない（exec で claude に置き換わる）' || ng 'ワーカーが pid の印を書いた'

# 手動のトピックのセッション（Issue #95）: 権限・設定は手動のまま。dev ディストリでなくても起動する。
echo admin >"$HC_CLAUDE_ROLE_FILE"
"$launcher" topic '依頼文'
[[ "$(args)" == '依頼文' ]] && ok 'トピック: hc の外では引数をそのまま claude に渡す（権限・設定・プロンプトを付けない）' \
  || ng "トピックの引数が違う: $(args)"
echo dev >"$HC_CLAUDE_ROLE_FILE"
cat >"$fixture/bin/claude-topic" <<'EOF'
#!/usr/bin/env bash
dir="$(dirname "$0")"
printf '%s|%s|%s|%s|%s\n' "$PWD" "$*" "$#" "${HC_CLAUDE_ROLE-unset}" "${HC_CLAUDE_TOPIC_PID:+pid}" >>"$dir/topic-runs"
base="$HC_CLAUDE_STATE_DIR/topic/t8"
case "$(wc -l <"$dir/topic-runs")" in
  1) [[ -f "$base.pid" ]] || echo 'no pid file' >>"$dir/topic-runs"
     printf 'wt-a' >"$base.restart-worktree"; printf '/goal 目標' >"$base.restart" ;;
  2) printf '%s' "$TOPIC_OTHER" >"$base.restart-cwd"; printf '/goal 目標' >"$base.restart" ;;
  # 目標の道具が無い /topic（Issue #101）: 同じ会話を --resume で続ける。worktree の印より優先する。
  3) printf 'sess-1' >"$base.restart-resume"; printf 'wt-a' >"$base.restart-worktree"; printf '/goal 目標' >"$base.restart" ;;
  # 会話を保存した場所（hook が書く <tN>.restart-cwd）で --resume する。引用符・$・` を含む条件も 1 引数のまま渡す。
  4) printf 'sess-2' >"$base.restart-resume"; printf '%s' "$TOPIC_OTHER" >"$base.restart-cwd"
     printf '%s' '/goal 目標 "q" $HOME `b`' >"$base.restart" ;;
esac
exit 4
EOF
chmod +x "$fixture/bin/claude-topic"
topic_home="$fixture/topic-home"
other="$fixture/other-worktree"
mkdir -p "$topic_home" "$other" "$state/topic"
echo old-goal >"$state/topic/t8.goal"
echo old-resume >"$state/topic/t8.resume"
echo old-request >"$state/topic/t8.topic-request"
status=0
(cd "$topic_home" && TOPIC_OTHER="$other" HC_TERMINAL_ID=t8 HC_CLAUDE_STATE_DIR="$state" \
  HC_CLAUDE_BIN="$fixture/bin/claude-topic" "$launcher" topic >/dev/null) || status=$?
expected_runs="$topic_home||0|topic|pid
$topic_home|-w wt-a /goal 目標|3|topic|pid
$other|/goal 目標|1|topic|pid
$topic_home|--resume sess-1 /goal 目標|3|topic|pid
$other|--resume sess-2 /goal 目標 \"q\" \$HOME \`b\`|3|topic|pid"
[[ "$(cat "$fixture/bin/topic-runs")" == "$expected_runs" ]] \
  && ok 'トピック: 作り直しの印があれば、同じタブのまま -w <名前>・worktree の中・--resume <id> で起動し直す' \
  || ng "トピックの起動し直しが違う: $(cat "$fixture/bin/topic-runs")"
[[ "$status" == 4 && ! -e "$state/topic/t8.pid" && ! -e "$state/topic/t8.restart" ]] \
  && ok 'トピック: 印が無ければ claude の終了コードで終わり、印を片付ける' || ng "トピックの終わり方が違う: status=$status"
[[ ! -e "$state/topic/t8.goal" && ! -e "$state/topic/t8.resume" && ! -e "$state/topic/t8.topic-request" \
  && ! -e "$state/topic/t8.restart-resume" ]] \
  && ok 'トピック: 起動時に前の起動の目標と再開の知らせを消す' || ng 'トピック: 前の起動の目標・再開の知らせが残った'

# 起動し直しでモデルが替われば、切り替え先もそのモデルに合わせる（fable → opus → fable）。
cat >"$fixture/bin/claude-switch-model" <<'EOF'
#!/usr/bin/env bash
dir="$(dirname "$0")"
printf '%s\n' "$*" >>"$dir/switch-runs"
case "$(wc -l <"$dir/switch-runs")" in
  1) next=opus ;;
  2) next=fable ;;
  *) exit 0 ;;
esac
printf '%s' "$next" >"$HC_CLAUDE_STATE_DIR/t7.model"
printf '依頼' >"$HC_CLAUDE_STATE_DIR/t7.restart"
EOF
chmod +x "$fixture/bin/claude-switch-model"
HC_TERMINAL_ID=t7 HC_CLAUDE_BIN="$fixture/bin/claude-switch-model" "$launcher" supervisor --model fable >/dev/null
mapfile -t runs <"$fixture/bin/switch-runs"
[[ "${#runs[@]}" == 3 && "${runs[0]}" == *'--fallback-model opus'* && "${runs[1]}" != *--fallback-model* && "${runs[2]}" == *'--fallback-model opus'* ]] \
  && ok '切り替え先: 起動し直しでモデルが替われば、fable のときだけ足す' || ng "起動し直しの切り替え先が違う: ${runs[*]}"

rm -f "$fixture/bin/args"
echo admin >"$HC_CLAUDE_ROLE_FILE"
if "$launcher" worker x 2>"$fixture/err"; then ng 'admin で起動した'; else ok 'admin では起動しない'; fi
[[ ! -e "$fixture/bin/args" ]] && grep -q 'dev ディストリでだけ' "$fixture/err" && ok 'admin: claude を呼ばず理由を出す' \
  || ng "admin での拒否が違う: $(cat "$fixture/err")"
rm "$HC_CLAUDE_ROLE_FILE"
if "$launcher" worker x 2>/dev/null; then ng '印のないディストリで起動した'; else ok '印のないディストリでは起動しない'; fi

echo dev >"$HC_CLAUDE_ROLE_FILE"
if "$launcher" bogus 2>/dev/null; then ng '不明な役割を受け付けた'; else ok '不明な役割は拒否'; fi
rm "$config/worker-prompt.md"
if "$launcher" worker 2>/dev/null; then ng 'プロンプトがないのに起動した'; else ok 'link されていなければ起動しない'; fi

python3 - "$repository_root/.config/herdr-core/claude/session-settings.json" <<'EOF' && ok 'session-settings: sandbox なし・bypassPermissions・事故よけ hook' || ng 'session-settings の内容が違う'
import json, sys
s = json.load(open(sys.argv[1]))
assert s["permissions"]["defaultMode"] == "bypassPermissions"
assert s["sandbox"]["enabled"] is False
commands = [h["command"] for g in s["hooks"]["PreToolUse"] for h in g["hooks"]]
assert any("hc-permission" in c and c.endswith(" hook") for c in commands)
assert "PermissionRequest" not in s["hooks"]
EOF

# 使わない skill を外す（2026-12-06）。監督役・ワーカーのプロンプトと規約が使う skill は外さない。
python3 - "$repository_root/.config/herdr-core/claude/session-settings.json" <<'EOF' && ok 'session-settings: 使わない skill だけを skillOverrides で外す' || ng 'session-settings の skillOverrides が違う'
import json, sys
overrides = json.load(open(sys.argv[1]))["skillOverrides"]
assert set(overrides.values()) == {"off"}, overrides
used = {"git-commit", "pr-description", "session-handoff", "issue-development-workflow", "adversarial-review",
        "implementation-cycle", "code-review", "simplify", "verify", "debug"}
assert not used & set(overrides), used & set(overrides)
EOF

# 作業ディレクトリの外の記録（#44）。~/.claude/settings.json の blockReadsOutsideWorkingDirectories: true は
# どの設定ファイルの false でも外せないので、hc のセッションだけ読める範囲を additionalDirectories で足す
# （リストは設定ファイルの間で足し合わされる）。手動セッション（ユーザー設定）の読み取り制限は弱めない。
# --add-dir は対話セッションで信頼の確認を出しうるので、hc-claude の引数では足さない（上のワーカー・監督役の
# 引数の完全一致の検査が、--add-dir を渡さないことも確かめている）。
python3 - "$repository_root/.config/herdr-core/claude/session-settings.json" "$repository_root/.claude/settings.json" <<'EOF' \
  && ok 'session-settings: 計測の記録（~/.claude/projects・claude-token-metrics・hc-supervisor）を additionalDirectories で読める範囲に足し、ユーザー設定の読み取り制限は変えない' \
  || ng 'session-settings の読める範囲（additionalDirectories）か、ユーザー設定の読み取り制限が違う'
import json, sys
session = json.load(open(sys.argv[1]))
user = json.load(open(sys.argv[2]))
permissions = session["permissions"]
assert permissions["additionalDirectories"] == [
    "~/.claude/projects",
    "~/.local/share/claude-token-metrics",
    "~/.local/share/hc-supervisor",
    "~/.local/state/agent-handoffs",
], permissions["additionalDirectories"]
# 読み取りを広げるのは上の 4 つだけ。block を false にする（効かない上に誤解を招く）・allow で広げることはしない。
assert set(permissions) == {"defaultMode", "additionalDirectories"}, sorted(permissions)
# 手動セッションの正本（リポジトリ版 .claude/settings.json）は、外の読み取りを止めたまま、読める範囲を足さない。
assert user["permissions"]["blockReadsOutsideWorkingDirectories"] is True
assert "additionalDirectories" not in user["permissions"]
EOF

# トークン記録。ユーザー設定（リポジトリ版 .claude/settings.json → ~/.claude/settings.json）
# と同じ command 文字列にしておくと、Claude Code が同じ hook として 1 回だけ実行する。
# 文脈の大きさで知らせる hook は Issue #105 で外した（作業の途中は自動 compact に任せる）。
python3 - "$repository_root/.config/herdr-core/claude/session-settings.json" "$repository_root/.claude/settings.json" <<'EOF' \
  && ok 'session-settings: SessionEnd → claude-token-metrics record（ユーザー設定と同じ command）、文脈の大きさの hook は無い' \
  || ng 'session-settings のトークン記録が違う、または文脈の大きさの hook が残っている'
import json, sys
session = json.load(open(sys.argv[1]))
user = json.load(open(sys.argv[2]))
expected = {
    "SessionEnd": "~/.local/bin/claude-token-metrics record || true",
}
for settings in (session, user):
    commands = [h.get("command", "") for groups in settings.get("hooks", {}).values() for g in groups for h in g["hooks"]]
    assert not any("context-guard" in c for c in commands), commands

def handlers(settings, event):
    return [h for g in settings.get("hooks", {}).get(event, []) for h in g["hooks"]]

for event, command in expected.items():
    mine = [h for h in handlers(session, event) if h.get("command") == command]
    assert len(mine) == 1, (event, handlers(session, event))
    assert mine[0]["type"] == "command" and 0 < mine[0].get("timeout", 0) <= 10, mine[0]
    # 呼ぶたびに全イベントで動かす（matcher で絞らない）。
    assert all("matcher" not in g for g in session["hooks"][event]), event
    assert command in [h.get("command") for h in handlers(user, event)], (event, "ユーザー設定と command 文字列が違う")
EOF

exit "$failures"
