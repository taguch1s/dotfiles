#!/usr/bin/env bash
# hc-supervisor が監督役を正しい引数で起動・停止し、dev ディストリ以外では起動しないことを、偽の hc で検証する。
# 偽の hc は $MOCK_HC_DIR/live/<名前> があれば `hc get` に成功する（中身は最上位の state）。
set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
launcher="$repository_root/.local/bin/hc-supervisor"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

mkdir -p "$fixture/bin" "$fixture/live" "$fixture/labels" "$fixture/alias" "$fixture/home"
export MOCK_HC_DIR="$fixture" PATH="$fixture/bin:$PATH" HOME="$fixture/home"
export MOCK_HC_TEMPLATES="$repository_root/.config/herdr-core/templates"
export HC_CLAUDE_ROLE_FILE="$fixture/dotfiles-role"
echo dev >"$HC_CLAUDE_ROLE_FILE"
unset XDG_DATA_HOME HC_TERMINAL_ID HC_CLAUDE_STATE_DIR HC_CLAUDE_BIN HC_SUPERVISOR_NAME
# pre-commit hook から make check を実行すると GIT_DIR などが入っており、fixture の git が
# このリポジトリを指してしまう。git の環境変数は引き継がない。
unset $(compgen -e | grep '^GIT_' || true)
cat >"$fixture/bin/hc" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
# 1 回の呼び出しを 1 行に残す（複数行の依頼文の改行は \n と書く）。
(IFS=$'\x1f'; line="$*"; printf '%s\n' "${line//$'\n'/\\n}") >>"$MOCK_HC_DIR/hc.log"
case "$1" in
  get)
    # $MOCK_HC_DIR/alias/<tN> があれば、その tN を中身の名前の terminal として扱う。
    [[ ! -f "$MOCK_HC_DIR/alias/$2" ]] || set -- "$1" "$(<"$MOCK_HC_DIR/alias/$2")" "${@:3}"
    if [[ "$2" == self ]]; then
      echo '{"address":"t1","state":"live","labels":{"herdr.space":"spABC","herdr.tab":"tbOLD"}}'
      exit 0
    fi
    [[ -f "$MOCK_HC_DIR/live/$2" ]] || { echo '{"error":{"kind":"not_found"}}' >&2; exit 3; }
    # $MOCK_HC_DIR/labels/<名前> があれば、その JSON をラベルとして返す（ワーカーの role・引き継ぎ回数）。
    labels='{"herdr.space":"spSUP","herdr.tab":"tbSUP"}'
    [[ ! -f "$MOCK_HC_DIR/labels/$2" ]] || labels="$(<"$MOCK_HC_DIR/labels/$2")"
    # MOCK_CWD は起動フォルダ（hc の cwd）。空なら hc-supervisor は --cwd（既定のフォルダ）を使う。
    # MOCK_AGENT_STATE が空なら、エージェントの状態は無い（status null。実機のシェルと同じ形）。
    # MOCK_FOREGROUND は前面のプログラムの argv（JSON の配列）。
    status='null'
    [[ -z "${MOCK_AGENT_STATE-done}" ]] || status="{\"state\":\"${MOCK_AGENT_STATE-done}\"}"
    printf '{"address":"t9","name":"%s","state":"%s","cwd":"%s","labels":%s,"status":%s,"foreground":{"argv":%s}}\n' \
      "$2" "$(<"$MOCK_HC_DIR/live/$2")" "${MOCK_CWD:-}" "$labels" "$status" "${MOCK_FOREGROUND:-[\"bash\",\"/x/hc-claude\",\"supervisor\"]}"
    ;;
  run)
    shift
    # MOCK_RUN_FAILS=1 なら、hc run は terminal を作らずに失敗する（起動の失敗）。
    [[ "${MOCK_RUN_FAILS:-}" != 1 ]] || { echo '{"error":{"kind":"spawn_failed"}}' >&2; exit 1; }
    while [[ "$1" == --* ]]; do
      [[ "$1" == --name ]] && echo live >"$MOCK_HC_DIR/live/$2"
      # --label handoffs=N は、起動した terminal のラベルとして残す（resume-worker の引き継ぎ回数）。
      [[ "$1" == --label && "$2" == handoffs=* ]] && printf '%s\n' "${2#handoffs=}" >"$MOCK_HC_DIR/run-handoffs"
      case "$1" in --) break ;; --bg|--no-parent|--keep|--no-notify|--outlive-parent|--rm) shift ;; *) shift 2 ;; esac
    done
    # テンプレートで起動したときに Claude Code に届く最初の発言を prompt に残す。hc はテンプレートの本文を
    # 空行を挟んで依頼文の前に付ける（実機の監督役の transcript、2026-12-05 で確かめた形）。
    if [[ "$1" != -- && -f "$MOCK_HC_TEMPLATES/$1.md" ]]; then
      body="$(awk 'n >= 2 { print } /^---$/ { n++ }' "$MOCK_HC_TEMPLATES/$1.md")"
      printf '%s\n\n%s' "$body" "${2:-}" >"$MOCK_HC_DIR/prompt"
    fi
    ;;
  kill)
    target="$2"
    [[ ! -f "$MOCK_HC_DIR/alias/$2" ]] || target="$(<"$MOCK_HC_DIR/alias/$2")"
    rm -f "$MOCK_HC_DIR/live/$target"
    ;;
  send)
    # MOCK_SEND_WRITES_HANDOFF=1 なら、依頼を受けた監督役が引き継ぎを書いたことにする。
    if [[ "${MOCK_SEND_WRITES_HANDOFF:-}" == 1 ]]; then
      mkdir -p "$HOME/.local/share/hc-supervisor"
      echo handoff >"$HOME/.local/share/hc-supervisor/handoff.md"
    fi
    ;;
  ls)
    # $MOCK_HC_DIR/ls.json があれば、それを hc ls --json の結果として返す。無ければ core が使えない失敗。
    [[ -f "$MOCK_HC_DIR/ls.json" ]] || { echo '{"error":{"kind":"unavailable"}}' >&2; exit 3; }
    cat "$MOCK_HC_DIR/ls.json"
    ;;
  wait) sleep "${MOCK_WAIT_SLEEP:-0}" ;;
  label|rm) ;;
  *) echo "unexpected hc command: $*" >&2; exit 1 ;;
esac
EOF
printf '#!/bin/sh\n' >"$fixture/bin/hc-claude"
chmod +x "$fixture/bin/"*

failures=0
ng() {
  printf 'NG   %s\n' "$*" >&2
  failures=1
}
ok() { printf 'OK   %s\n' "$*"; }

runs() { grep $'^run\x1f' "$fixture/hc.log" | tr '\037' ' ' || true; }
cmds() { grep -v $'^get\x1f' "$fixture/hc.log" | cut -d $'\x1f' -f 1 | tr '\n' ' ' || true; }
reset() { : >"$fixture/hc.log"; }

reset
echo admin >"$HC_CLAUDE_ROLE_FILE"
if "$launcher" >/dev/null 2>"$fixture/err"; then ng 'admin で起動した'; else ok 'start: dev ディストリ以外では起動しない'; fi
[[ -z "$(runs)" ]] && grep -q 'dev ディストリでだけ' "$fixture/err" && ok 'start: 理由を出し、hc run しない' \
  || ng "admin での拒否が違う: $(runs) / $(<"$fixture/err")"
rm "$HC_CLAUDE_ROLE_FILE"
if "$launcher" >/dev/null 2>&1; then ng '印のないディストリで起動した'; else ok 'start: 印のないディストリ（admin）では起動しない'; fi
echo dev >"$HC_CLAUDE_ROLE_FILE"

reset
"$launcher" >/dev/null 2>"$fixture/err"
home="$fixture/home/.local/share/hc-supervisor"
expected_supervisor="run --bg --timeout 20 --no-parent --keep --name supervisor --label role=supervisor --label model=fable --cwd $home claude-supervisor 監督を開始してください。"
if [[ "$(runs)" == "$expected_supervisor" ]]; then
  ok 'start: 監督役（role=supervisor、親なし、keep）だけを起動する（watcher はない）'
else
  ng "start の hc run が違う: $(runs)"
fi
rm -f "$fixture/live/supervisor"
reset
"$launcher" start --compact-trial >/dev/null 2>"$fixture/err"
[[ "$(runs)" == "${expected_supervisor% *} 【自動要約の試行】監督を開始してください。"* ]] \
  && ok 'start --compact-trial: 試行の印で始まる最初の依頼文で起動する（claude-context-guard がその印で試行と見分ける）' || ng "start --compact-trial の hc run が違う: $(runs)"
# Claude Code に届く文（テンプレートの本文が前に付いた物）で、claude-context-guard が試行と見分けるか。
# 引数 1 は最初の人の発言のファイル。試行の知らせ（作り直さず）を出せば 0。
guard_sees_trial() {
  python3 - "$1" "$fixture/guard" "$repository_root/.local/bin/claude-context-guard" <<'PY'
import json, os, subprocess, sys
first, work, guard = open(sys.argv[1], encoding="utf-8").read(), sys.argv[2], sys.argv[3]
os.makedirs(work, exist_ok=True)
transcript = os.path.join(work, "t.jsonl")
usage = {"input_tokens": 1, "cache_creation_input_tokens": 100, "cache_read_input_tokens": 210_000}
with open(transcript, "w", encoding="utf-8") as f:
    f.write(json.dumps({"type": "user", "message": {"role": "user", "content": first}}, ensure_ascii=False) + "\n")
    f.write(json.dumps({"type": "assistant", "message": {"role": "assistant", "usage": usage, "content": []}}) + "\n")
payload = {"session_id": "s1", "transcript_path": transcript, "hook_event_name": "UserPromptSubmit"}
env = dict(os.environ, HC_CLAUDE_ROLE="supervisor", CLAUDE_CTX_GUARD_STATE_DIR=os.path.join(work, "state"))
out = subprocess.run([guard], input=json.dumps(payload), capture_output=True, text=True, env=env).stdout
sys.exit(0 if "自動要約の試行中" in out else 1)
PY
}
[[ "$(head -n 1 "$fixture/prompt")" == 'システムプロンプトの監督役の役割で動いてください。' ]] && guard_sees_trial "$fixture/prompt" \
  && ok 'start --compact-trial: テンプレートの本文が前に付いた、Claude Code に届く文でも、claude-context-guard が試行と見分ける' \
  || ng "start --compact-trial で届く文を試行と見分けない: $(cat "$fixture/prompt" 2>/dev/null)"

reset
"$launcher" >/dev/null 2>&1
[[ -z "$(runs)" ]] && ok 'start: 起動済みなら何も起動しない' || ng "二重に起動した: $(runs)"
reset
"$launcher" >"$fixture/out" 2>&1
grep -q '起動済みです' "$fixture/out" && ! grep -q 'フォルダ信頼' "$fixture/out" \
  && ok 'start: 起動済みのときは、新しく起動したときの案内（フォルダ信頼など）を出さない' || ng "起動済みの出力が違う: $(<"$fixture/out")"

# Claude Code が終わってシェルだけになった terminal（実機: status null、前面は引数なしの zsh）。
reset
echo '{"herdr.space":"spSUP","herdr.tab":"tbSUP","model":"opus"}' >"$fixture/labels/supervisor"
MOCK_AGENT_STATE= MOCK_FOREGROUND='["/usr/bin/zsh"]' "$launcher" >"$fixture/out" 2>&1
[[ "$(cmds)" == 'kill wait rm run label ' && "$(runs)" == *'--label model=opus '*'claude-supervisor-opus 監督を開始してください。' ]] \
  && grep -q 'シェルだけになっています' "$fixture/out" && grep -q 'フォルダ信頼' "$fixture/out" \
  && grep -q $'^label\x1fsupervisor\x1fherdr.space=spSUP\x1fherdr.tab=tbSUP' "$fixture/hc.log" \
  && ok 'start: シェルだけの terminal はそう出して止め、同じモデル・同じタブで起動し直す' \
  || ng "シェルだけの terminal の start が違う: $(cmds) / $(runs) / $(<"$fixture/out")"
rm -f "$fixture/labels/supervisor"
reset
if MOCK_AGENT_STATE= "$launcher" >"$fixture/out" 2>&1; then ng '状態の無い（シェルでない）terminal を起動済みとみなして成功した'; fi
[[ -z "$(cmds)" ]] && grep -q 'Claude Code の状態がありません' "$fixture/out" \
  && ok 'start: 状態が無くシェルでもない terminal（起動の途中など）は止めずに、そう出して終了コード 1' \
  || ng "状態の無い terminal の start が違う: $(cmds) / $(<"$fixture/out")"

echo finished >"$fixture/live/supervisor"
reset
"$launcher" >/dev/null 2>&1
[[ "$(runs)" == "$expected_supervisor" ]] && ok 'start: 終了済みの監督役は無いものとみなす' || ng "終了済みの扱いが違う: $(runs)"

rm -f "$fixture/live/"*
reset
"$launcher" >/dev/null 2>&1
grep -q $'^label' "$fixture/hc.log" && ng 'Herdr app の外から起動したのにラベルを付けた' || ok 'start: Herdr app の外ではタブのラベルを付けない'

rm -f "$fixture/live/"*
reset
HC_TERMINAL_ID=self "$launcher" >/dev/null 2>&1
label_line="$(grep $'^label' "$fixture/hc.log" | tr '\037' ' ')"
if [[ "$label_line" =~ ^label\ supervisor\ herdr\.space=spABC\ herdr\.tab=tb[0-9a-f]{32}\ where=supervisor$ ]]; then
  ok 'start: Herdr app のタブから起動すると、同じスペースの新しいタブに出すラベルを付ける'
else
  ng "タブのラベルが違う: $label_line"
fi

reset
"$launcher" stop >/dev/null
[[ "$(grep $'^kill' "$fixture/hc.log" | tr '\037' ' ')" == 'kill supervisor' ]] \
  && ok 'stop: 監督役を止める' || ng "stop が違う: $(cat "$fixture/hc.log")"

# restart
sup_handoff="$home/handoff.md"
# ひな形どおりの引き継ぎ（supervisor-prompt.md の「作り直し」のひな形と同じ見出し・順番）。
valid_handoff() {
  printf '%s\n' '# Supervisor handoff (2026-12-03 22:00, t9, threshold)' '## Pending consultations' 'none' \
    '## Unanswered user questions' 'none' '## Reports to re-send' 'none' '## Next actions' '1. wait' '## State' 'none'
}

# check-handoff: 題・見出し・順番・大きさの上限を確かめる。hc を使わない（admin でも使える）。
mkdir -p "$home"
valid_handoff >"$sup_handoff"
reset
out="$("$launcher" check-handoff 2>&1)" && [[ "$out" == *'ひな形どおりです'* && -z "$(cmds)" ]] \
  && ok 'check-handoff: ひな形どおりなら終了コード 0 で、hc を使わない' || ng "check-handoff（正しい）が違う: $out / $(cmds)"
valid_handoff | grep -v '^## Pending consultations$' >"$fixture/h1"
out="$("$launcher" check-handoff "$fixture/h1" 2>&1)" && ng '見出しの欠けた引き継ぎを通した' \
  || { [[ "$out" == *'見出し「## Pending consultations」がありません'* ]] && ok 'check-handoff: 見出しの欠けを知らせる' || ng "見出しの欠けの表示が違う: $out"; }
{ valid_handoff | sed -n '1,7p'; printf '%s\n' '## State' 'none' '## Next actions' '1. wait'; } >"$fixture/h2"
out="$("$launcher" check-handoff "$fixture/h2" 2>&1)" && ng '順番の違う引き継ぎを通した' \
  || { [[ "$out" == *'見出しの順番がひな形と違います'* ]] && ok 'check-handoff: 見出しの順番の違いを知らせる' || ng "順番の表示が違う: $out"; }
{ valid_handoff; head -c 7000 /dev/zero | tr '\0' 'x'; } >"$fixture/h3"
out="$("$launcher" check-handoff "$fixture/h3" 2>&1)" && ng '上限を超えた引き継ぎを通した' \
  || { [[ "$out" == *'大きさが上限を超えています'*'> 6144 バイト'* ]] && ok 'check-handoff: 6 KB を超えたら知らせる' || ng "上限超えの表示が違う: $out"; }
HC_SUPERVISOR_HANDOFF_MAX_BYTES=20000 "$launcher" check-handoff "$fixture/h3" >/dev/null 2>&1 \
  && ok 'check-handoff: 上限は HC_SUPERVISOR_HANDOFF_MAX_BYTES で変えられる' || ng '上限の環境変数が効かない'
{ valid_handoff | sed -n 1p; printf '%s\n' '## Workers' '- w1 (t5): stage impl'; valid_handoff | sed 1d; } >"$fixture/h5"
out="$("$launcher" check-handoff "$fixture/h5" 2>&1)" && ng 'スクリプトが書くワーカーの一覧を含む引き継ぎを通した' \
  || { [[ "$out" == *'見出し「## Workers」は要りません'*'handoff-auto.md'* ]] && ok 'check-handoff: ワーカーの一覧（## Workers）はスクリプトが書くので、引き継ぎに含めたら知らせる' || ng "## Workers の表示が違う: $out"; }
# プロンプトのひな形そのものが検査を通る（見出しの一覧がプロンプトとずれていない）。
prompt="$repository_root/.config/herdr-core/claude/supervisor-prompt.md"
sed -n '/^     # Supervisor handoff (/,/^     ```/p' "$prompt" | sed -e 's/^     //' -e '/^```/d' >"$fixture/h4"
[[ -s "$fixture/h4" ]] && "$launcher" check-handoff "$fixture/h4" >/dev/null 2>"$fixture/err" \
  && ok 'check-handoff: supervisor-prompt.md のひな形はそのまま検査を通る' || ng "プロンプトのひな形が検査を通らない: $("$launcher" check-handoff "$fixture/h4" 2>&1)"
grep -q '最初に `hc --skill` を読んでください' "$prompt" && ng 'プロンプトが hc --skill の全文を読ませている' \
  || ok 'supervisor-prompt.md: 起動時に hc --skill の全文を読ませない'
rm -f "$sup_handoff"

rm -f "$fixture/live/"* "$sup_handoff"
echo live >"$fixture/live/supervisor"
reset
MOCK_SEND_WRITES_HANDOFF=1 "$launcher" restart >"$fixture/out" 2>"$fixture/err"
grep -q '警告: 引き継ぎ' "$fixture/out" && grep -q '1 行目が' "$fixture/out" \
  && ok 'restart: 監督役が書いた引き継ぎがひな形と違えば、作り直しは止めずに警告する' || ng "崩れた引き継ぎの警告が違う: $(<"$fixture/out")"
send_line="$(grep $'^send' "$fixture/hc.log" | tr '\037' ' ')"
label_line="$(grep $'^label' "$fixture/hc.log" | tr '\037' ' ')"
[[ "$send_line" == 'send --wait --timeout 600 supervisor 【再起動の準備】'* ]] \
  && ok 'restart: 動いている監督役に引き継ぎを書かせ、ターンの終わりまで待つ' || ng "restart の send が違う: $send_line"
[[ "$(cmds)" == 'send ls kill wait rm run label ' ]] \
  && ok 'restart: 引き継ぎの後にワーカーの一覧を読み、止めて、同じ名前で起動し直す' || ng "restart の順序が違う: $(cmds) / $(<"$fixture/err")"
[[ "$(runs)" == "$expected_supervisor" ]] && ok 'restart: 起動の引数は start と同じ' || ng "restart の hc run が違う: $(runs)"
[[ "$label_line" == 'label supervisor herdr.space=spSUP herdr.tab=tbSUP where=supervisor' ]] \
  && ok 'restart: Herdr app の同じスペース・同じタブに出す' || ng "restart のラベルが違う: $label_line"

rm -f "$sup_handoff"
echo live >"$fixture/live/supervisor"
reset
if "$launcher" restart >/dev/null 2>"$fixture/err"; then ng '引き継ぎが書かれないのに作り直した'; fi
[[ "$(cmds)" == 'send ' ]] && grep -q '監督役は止めていません' "$fixture/err" \
  && ok 'restart: 引き継ぎが書かれなければ止めない' || ng "引き継ぎなしの扱いが違う: $(cmds) / $(<"$fixture/err")"

echo live >"$fixture/live/supervisor"
reset
if MOCK_AGENT_STATE= MOCK_SEND_WRITES_HANDOFF=1 "$launcher" restart >/dev/null 2>"$fixture/err"; then ng 'エージェントでない terminal に作り直しを頼んだ'; fi
[[ -z "$(cmds)" ]] && grep -q 'Claude Code が応答できる状態ではありません' "$fixture/err" \
  && ok 'restart: 監督役の terminal がシェル（エージェントの状態なし）なら依頼を打ち込まず止めない' || ng "シェルの扱いが違う: $(cmds)"
reset
if MOCK_AGENT_STATE=blocked "$launcher" restart >/dev/null 2>&1; then ng 'blocked の監督役を作り直した'; fi
[[ -z "$(cmds)" ]] && ok 'restart: ダイアログ待ち（blocked）の監督役には頼まない' || ng "blocked の扱いが違う: $(cmds)"

echo old >"$sup_handoff"
touch -d '2000-01-01' "$sup_handoff"
reset
if "$launcher" restart >/dev/null 2>&1; then ng '古い引き継ぎのまま作り直した'; fi
[[ "$(cmds)" == 'send ' ]] && ok 'restart: 依頼より前の古い引き継ぎでは止めない' || ng "古い引き継ぎの扱いが違う: $(cmds)"

rm -f "$sup_handoff"
reset
if HC_TERMINAL_ID=t9 "$launcher" restart >/dev/null 2>"$fixture/err"; then ng '監督役自身が引き継ぎなしで作り直した'; fi
[[ -z "$(cmds)" ]] && grep -q '先に引き継ぎを' "$fixture/err" \
  && ok 'restart（監督役自身）: 引き継ぎがなければ何もしない' || ng "監督役自身・引き継ぎなしが違う: $(cmds)"

echo handoff >"$sup_handoff"
reset
if HC_TERMINAL_ID=t9 "$launcher" restart >/dev/null 2>"$fixture/err"; then ng '監督役自身が崩れた引き継ぎで作り直した'; fi
[[ -z "$(cmds)" ]] && grep -q 'ひな形と違うので、作り直していません' "$fixture/err" && grep -q '見出し「## Pending consultations」がありません' "$fixture/err" \
  && ok 'restart（監督役自身）: 引き継ぎがひな形と違えば理由を出して何もしない' || ng "監督役自身・崩れた引き継ぎが違う: $(cmds) / $(<"$fixture/err")"

valid_handoff >"$sup_handoff"
reset
HC_TERMINAL_ID=t9 "$launcher" restart >/dev/null 2>&1
run_line="$(runs)"
[[ "$run_line" == "run --bg --no-parent --rm --no-notify --name supervisor-restart -- env bash -c "*" $home/restart.log --handoff-ready --cwd $home" ]] \
  && [[ "$(cmds)" == 'run ' ]] \
  && ok 'restart（監督役自身）: 親のない別の terminal に切り離し、自分では止めない' || ng "監督役自身の restart が違う: $(cmds) / $run_line"
# 切り離した terminal の中身（bash -c 以降）をそのまま動かし、restart.log の各行に日時が付くか確かめる。
# 入れ替えの仕組みが無いので terminal を作り直す（新しく起動する）ので、案内は 1 回だけ出る。
IFS=$'\x1f' read -r -a run_fields < <(grep $'^run\x1f' "$fixture/hc.log")
for ((i = 0; i < ${#run_fields[@]}; i++)); do [[ "${run_fields[i]}" != -c ]] || break; done
rm -f "$home/restart.log"
reset
bash "${run_fields[@]:i}" >/dev/null 2>&1
stamp_line='^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} restart: '
[[ -s "$home/restart.log" && "$(grep -cEv "$stamp_line" "$home/restart.log")" == 0 ]] \
  && grep -qE "${stamp_line}開始（引数: --handoff-ready --cwd $home）" "$home/restart.log" \
  && grep -qE "${stamp_line}起動しました: supervisor" "$home/restart.log" \
  && grep -qE "${stamp_line}終了（終了コード 0）" "$home/restart.log" \
  && [[ "$(grep -c 'フォルダ信頼' "$home/restart.log")" == 1 ]] \
  && ok 'restart（切り離し）: restart.log の各行に日時を付け、開始と終了コードを残す。新しく起動したので案内は 1 回' \
  || ng "切り離した restart の restart.log が違う: $(cat "$home/restart.log" 2>/dev/null)"
rm -f "$home/restart.log"

reset
HC_TERMINAL_ID=t9 "$launcher" restart --compact-trial >/dev/null 2>&1
[[ "$(runs)" == *" $home/restart.log --handoff-ready --cwd $home --compact-trial" ]] \
  && ok 'restart --compact-trial（監督役自身）: 切り離した terminal の restart に --compact-trial を渡す' || ng "監督役自身の試行の restart が違う: $(runs)"
reset
HC_TERMINAL_ID=t9 "$launcher" restart >/dev/null 2>&1
[[ "$(runs)" == *" $home/restart.log --handoff-ready --cwd $home" ]] \
  && ok 'restart（監督役自身、--compact-trial なし）: 試行の印を渡さない' || ng "監督役自身の通常の restart が違う: $(runs)"
reset
HC_TERMINAL_ID=t9 "$launcher" restart --model opus >/dev/null 2>&1
[[ "$(runs)" == *" $home/restart.log --handoff-ready --cwd $home --model opus" ]] \
  && ok 'restart --model（監督役自身）: 切り離した terminal の restart に --model を渡す' || ng "監督役自身の --model の restart が違う: $(runs)"
if "$launcher" status --compact-trial >/dev/null 2>"$fixture/err"; then ng 'status に --compact-trial が付いた'; fi
grep -q 'start か restart にだけ' "$fixture/err" && ok '--compact-trial は start・restart にだけ付けられる' || ng "--compact-trial の拒否が違う: $(<"$fixture/err")"

echo live >"$fixture/live/supervisor"
reset
"$launcher" restart --handoff-ready >/dev/null 2>&1
[[ "$(cmds)" == 'ls kill wait rm run label ' ]] \
  && ok 'restart --handoff-ready: 引き継ぎを頼まずに作り直す' || ng "--handoff-ready が違う: $(cmds)"

# restart は handoff-auto.md に、ワーカーの一覧・直近 24 時間の判断・ユーザーとの直近の会話の原文を書く。
# 合成した transcript（Claude Code の jsonl の形）を、監督役の起動フォルダ（hc の cwd）の projects の下に置く。
auto="$home/handoff-auto.md"
transcripts="$fixture/home/.claude/projects/$(python3 -c 'import re, sys; print(re.sub(r"[^A-Za-z0-9]", "-", sys.argv[1]))' "$fixture/supcwd")"
mkdir -p "$transcripts"
python3 - "$transcripts" <<'PY'
import json, os, sys
folder = sys.argv[1]
def user(content, **extra):
    return {"type": "user", "timestamp": "2026-12-04T15:30:00.000Z", "message": {"role": "user", "content": content}, **extra}
def reply(*blocks):
    return {"type": "assistant", "message": {"role": "assistant", "content": list(blocks)}}
text = lambda t: {"type": "text", "text": t}
tool = {"type": "tool_use", "id": "x", "name": "Bash", "input": {"command": "true"}}
queued = lambda prompt, kind: {"type": "attachment", "timestamp": "2026-12-04T15:40:00.000Z", "attachment": {
    "type": "queued_command", "prompt": prompt, "commandMode": "prompt" if kind == "human" else "task-notification", "origin": {"kind": kind}}}
# terminal を作り直して起動した監督役の最初の発言は、テンプレートの本文が前に付く（Claude Code に届く形）。
preamble = "システムプロンプトの監督役の役割で動いてください。\n\n"
rows = [
    user(preamble + "【自動要約の試行】監督を開始してください。このセッションは試行です。"), reply(text("SCRIPT_REPLY 起動しました")),
    user(preamble + "監督を開始してください。"), reply(text("SCRIPT_REPLY 2")),
    user("古い発言 1"), reply(text("返答 1")),
    user("古い発言 2"), reply(text("返答 2")),
    user("古い発言 3"), reply(text("返答 3")),
    user('<hc from="t5 w1">【相談】HC_BARE_TEXT</hc>'), reply(text("HC_REPLY_TEXT")),
    user('\n\n<pasted_content id="ab12">\n<hc from="t6 w2">【完了】HC_PASTED_TEXT</hc>\n</pasted_content id="ab12">'), reply(text("HC_PASTED_REPLY")),
    # Issue #87 の事例 2: 作り直しの直前の会話で出したユーザーの案。
    user("<system-reminder>HOOK_REMINDER_TEXT</system-reminder>案: ボードの「進行中」を 2 列に分けて、\n待ちの行を上に出してはどうでしょう"),
    {"type": "attachment", "attachment": {"type": "hook_additional_context", "content": ["HOOK_CONTEXT_TEXT"]}},
    reply(tool), user([{"type": "tool_result", "tool_use_id": "x", "content": "TOOL_RESULT_TEXT"}], toolUseResult={"stdout": "TOOL_RESULT_TEXT"}),
    queued("色は変えないでください", "human"), queued("TASK_NOTIFICATION_TEXT", "task-notification"),
    reply(text("途中の文")), reply(tool), reply(text("案どおり 2 列にします。色は変えません。")),
    user("META_TEXT", isMeta=True),
    user("最後の発言"),
    user("【再起動の準備】hc-supervisor restart からの依頼です。"), reply(text("RESTART_PREP_REPLY")),
]
with open(os.path.join(folder, "new.jsonl"), "w", encoding="utf-8") as f:
    for row in rows:
        f.write(json.dumps(row, ensure_ascii=False) + "\n")
with open(os.path.join(folder, "old.jsonl"), "w", encoding="utf-8") as f:
    for row in (user(preamble + "【上限で作り直し】監督を開始してください。"), user("OLD_SESSION_TEXT")):
        f.write(json.dumps(row, ensure_ascii=False) + "\n")
os.utime(os.path.join(folder, "old.jsonl"), (1, 1))
# 同じ起動フォルダで手動で開いたセッション（いちばん新しい）。監督役の transcript ではない（12-05 の事例）。
with open(os.path.join(folder, "manual.jsonl"), "w", encoding="utf-8") as f:
    for row in (user("kantoku yaku no saikai"), user("MANUAL_SESSION_TEXT")):
        f.write(json.dumps(row, ensure_ascii=False) + "\n")
os.utime(os.path.join(folder, "new.jsonl"), (2, 2))
PY
printf '%s\n' '' "## D-$(date +%Y%m%d-%H%M) 要確認: なし" '- 日時: now / 判断者: 監督役' '- 相手: w1（t5）' \
  '- 決定: 待ちの行を上に出す。理由: DECISION_REASON_TEXT' '' '## D-20000101-0000 要確認: なし' '- 決定: OLD_DECISION_TEXT' >"$home/decisions.md"
printf '%s\n' '{"terminals":[' \
  '{"address":"t5","name":"w1","state":"live","cwd":"/wt/a","labels":{"role":"worker","model":"sonnet","route":"Full","handoffs":"1"},"status":{"state":"idle"}},' \
  '{"address":"t9","name":"supervisor","state":"live","cwd":"/sup","labels":{"role":"supervisor"},"status":{"state":"working"}},' \
  '{"address":"t7","name":"gone","state":"finished","cwd":"/wt/b","labels":{"role":"worker"}}]}' >"$fixture/ls.json"
echo live >"$fixture/live/supervisor"
echo stale >"$auto"
reset
MOCK_CWD="$fixture/supcwd" "$launcher" restart --handoff-ready >"$fixture/out" 2>&1
[[ "$(cmds)" == 'ls kill wait rm run label ' && -f "$auto" ]] && grep -q 'handoff-auto.md' "$fixture/out" \
  && ok 'restart: 作り直す前に handoff-auto.md を書く' || ng "handoff-auto.md を書いていない: $(cmds) / $(<"$fixture/out")"
grep -qxF -e '- w1 (t5): status idle, cwd /wt/a, model sonnet, route Full, handoffs 1' "$auto" \
  && ! grep -q 'supervisor (t9)\|gone (t7)' "$auto" \
  && ok 'handoff-auto.md: ワーカーの一覧（名前・tN・cwd・ラベル・状態）を hc ls --json から書く（監督役・終了済みは書かない）' \
  || ng "ワーカーの一覧が違う: $(cat "$auto")"
grep -q '^- D-[0-9]\{8\}-[0-9]\{4\}: 待ちの行を上に出す$' "$auto" && ! grep -q 'DECISION_REASON_TEXT\|OLD_DECISION_TEXT' "$auto" \
  && ok 'handoff-auto.md: 直近 24 時間の判断の ID と決定を書く（理由と古い判断は書かない）' || ng "判断が違う: $(cat "$auto")"
python3 -c 'import sys; t = open(sys.argv[1], encoding="utf-8").read(); sys.exit(0 if "案: ボードの「進行中」を 2 列に分けて、\n待ちの行を上に出してはどうでしょう" in t else 1)' "$auto" \
  && ok 'handoff-auto.md: 作り直しの直前にユーザーが出した案が、原文のまま入る（Issue #87 の事例 2）' || ng "ユーザーの案が原文で入っていない: $(cat "$auto")"
grep -qxF '色は変えないでください' "$auto" && grep -qxF '案どおり 2 列にします。色は変えません。' "$auto" && grep -qxF '最後の発言' "$auto" \
  && ok 'handoff-auto.md: 監督役が動いている間に打った発言と、それへの監督役の最後のテキストの返答を書く' || ng "会話の発言・返答が違う: $(cat "$auto")"
noise_found=""
for noise in HC_BARE_TEXT HC_REPLY_TEXT HC_PASTED_TEXT HC_PASTED_REPLY pasted_content HOOK_REMINDER_TEXT HOOK_CONTEXT_TEXT \
  TOOL_RESULT_TEXT TASK_NOTIFICATION_TEXT META_TEXT SCRIPT_REPLY 監督を開始してください 再起動の準備 RESTART_PREP_REPLY OLD_SESSION_TEXT 途中の文 \
  システムプロンプトの監督役 自動要約の試行 上限で作り直し kantoku MANUAL_SESSION_TEXT; do
  ! grep -q "$noise" "$auto" || noise_found+=" $noise"
done
[[ -z "$noise_found" ]] && ok 'handoff-auto.md: <hc …> で届いた文と返答、hook・system-reminder の文、tool の結果、スクリプトの依頼文（テンプレートの本文が前に付いた物も）、古い session、同じフォルダの手動のセッションは入らない' \
  || ng "handoff-auto.md にユーザーの発言でない物が入った:$noise_found"
! grep -q '古い発言 1' "$auto" && grep -qxF '古い発言 2' "$auto" && [[ "$(grep -c '^### user (' "$auto")" == 5 ]] \
  && ok 'handoff-auto.md: ユーザーの発言は直近 5 件だけ' || ng "件数が違う: $(cat "$auto")"
[[ "$(HC_SUPERVISOR_HANDOFF_AUTO_MESSAGES=2 MOCK_CWD="$fixture/supcwd" "$launcher" restart --handoff-ready >/dev/null 2>&1; grep -c '^### user (' "$auto")" == 2 ]] \
  && ok 'handoff-auto.md: 件数は HC_SUPERVISOR_HANDOFF_AUTO_MESSAGES で変えられる' || ng "件数の環境変数が効かない: $(cat "$auto")"
echo live >"$fixture/live/supervisor"
HC_SUPERVISOR_HANDOFF_AUTO_MESSAGES=8 MOCK_CWD="$fixture/supcwd" "$launcher" restart --handoff-ready >/dev/null 2>&1
[[ "$(grep -A1 -m1 '^### user (' "$auto" | tail -n 1)" == OLD_SESSION_TEXT && "$(grep -c '^### user (' "$auto")" == 7 ]] \
  && ! grep -q 'MANUAL_SESSION_TEXT\|manual.jsonl' "$auto" \
  && ok 'handoff-auto.md: いまの監督役の発言が件数に足りなければ、前の監督役の transcript から古い順に足す（手動のセッションは足さない）' || ng "前の transcript からの補いが違う: $(cat "$auto")"
python3 -c 'import json, sys; print(json.dumps({"type": "user", "message": {"content": "長い" + "あ" * 3000}}, ensure_ascii=False))' >>"$transcripts/new.jsonl"
echo live >"$fixture/live/supervisor"
MOCK_CWD="$fixture/supcwd" "$launcher" restart --handoff-ready >/dev/null 2>&1
grep -q 'bytes omitted; full text in the transcript' "$auto" && [[ "$(wc -c <"$auto")" -lt 20000 ]] \
  && ok 'handoff-auto.md: 長すぎる発言は中ほどを省き、省いたと書く' || ng "長い発言の扱いが違う: $(wc -c <"$auto")"
# 監督役が /clear した後の transcript は /clear の行で始まる。監督役の物として選ぶ。
printf '%s\n' '{"type":"user","message":{"content":"<command-name>/clear</command-name>"}}' \
  '{"type":"user","message":{"content":"CLEARED_SESSION_TEXT"}}' >"$transcripts/cleared.jsonl"
echo live >"$fixture/live/supervisor"
MOCK_CWD="$fixture/supcwd" "$launcher" restart --handoff-ready >/dev/null 2>&1
grep -qxF CLEARED_SESSION_TEXT "$auto" && ! grep -q 'MANUAL_SESSION_TEXT' "$auto" \
  && ok 'handoff-auto.md: 監督役が /clear した後の transcript も監督役の物として選ぶ' || ng "/clear の後の transcript を選ばない: $(cat "$auto")"
rm -f "$transcripts/cleared.jsonl"

# transcript が無い・hc ls が失敗する・decisions.md が無い: 書ける部分だけ書き、作り直しは止めない。
rm -rf "$fixture/home/.claude" "$fixture/ls.json" "$home/decisions.md"
echo live >"$fixture/live/supervisor"
reset
if "$launcher" restart --handoff-ready >"$fixture/out" 2>&1; then
  [[ "$(cmds)" == 'ls kill wait rm run label ' && "$(grep -c '^unavailable: ' "$auto")" == 3 ]] \
    && grep -q '^unavailable: hc ls --json failed' "$auto" && grep -q '^unavailable: no transcript in ' "$auto" \
    && ok 'restart: transcript が無く hc ls も失敗しても、読めない理由を書いて作り直す' || ng "読めないときの handoff-auto.md が違う: $(cmds) / $(cat "$auto")"
else
  ng "読めないときに restart が失敗した: $(<"$fixture/out")"
fi
# handoff-auto.md を書けない（同じ名前のディレクトリがある）: 警告を出して作り直す。
rm -f "$auto"
mkdir "$auto"
echo live >"$fixture/live/supervisor"
reset
"$launcher" restart --handoff-ready >"$fixture/out" 2>&1 && [[ "$(cmds)" == 'ls kill wait rm run label ' ]] && grep -q '警告: .*handoff-auto.md を書けませんでした' "$fixture/out" \
  && ok 'restart: handoff-auto.md を書けなくても、警告を出して作り直す' || ng "書けないときの restart が違う: $(cmds) / $(<"$fixture/out")"
rmdir "$auto"

rm -f "$fixture/live/"* "$sup_handoff"
reset
"$launcher" restart >/dev/null 2>&1
[[ "$(cmds)" == 'run ' && "$(runs)" == "$expected_supervisor" ]] \
  && ok 'restart: 監督役がいなければ start と同じく起動する' || ng "監督役なしの restart が違う: $(cmds)"

# restart（同じ terminal で入れ替え）: 本物の hc-claude を偽の claude で動かし、terminal t9 の中身とみなす。
config="$fixture/config/herdr-core/claude"
mkdir -p "$config"
touch "$config/session-settings.json" "$config/supervisor-prompt.md"
cat >"$fixture/fake-claude" <<'EOF'
#!/usr/bin/env bash
printf 'claude %s\n' "${*: -1}" >>"$MOCK_HC_DIR/claude.log"
printf '%s\n' "$2" >>"$MOCK_HC_DIR/claude-model.log"
exec sleep 60
EOF
chmod +x "$fixture/fake-claude"
HC_TERMINAL_ID=t9 XDG_CONFIG_HOME="$fixture/config" HC_CLAUDE_BIN="$fixture/fake-claude" \
  "$repository_root/.local/bin/hc-claude" supervisor '監督を開始してください。' >"$fixture/hc-claude.out" 2>&1 &
hc_claude_pid=$!
for _ in $(seq 50); do [[ -f "$fixture/claude.log" ]] && break; sleep 0.1; done
old_claude="$(pgrep -P "$hc_claude_pid")"
echo live >"$fixture/live/supervisor"
echo handoff >"$sup_handoff"
reset
"$launcher" restart --handoff-ready >"$fixture/out" 2>&1
new_claude="$(pgrep -P "$hc_claude_pid" || true)"
[[ "$(cmds)" == 'ls ' ]] && grep -q '同じ terminal（t9）のまま' "$fixture/out" \
  && ok 'restart: hc-claude で動く監督役は、terminal を消さず・作らずに入れ替える' || ng "入れ替えの hc 操作が違う: $(cmds) / $(<"$fixture/out")"
! grep -q 'フォルダ信頼' "$fixture/out" && [[ ! -e "$home/board.md" && ! -e "$home/board.json" ]] \
  && ok 'restart: 同じ terminal で入れ替えたら、新しく起動したときの案内を出さず、ボードにも書かない' \
  || ng "入れ替えの案内・ボードが違う: $(<"$fixture/out") / $(cat "$home/board.md" 2>/dev/null)"
[[ -n "$new_claude" && "$new_claude" != "$old_claude" && "$(tail -n 1 "$fixture/claude.log")" == 'claude 監督を開始してください。' ]] \
  && ok 'restart: 新しい claude を最初の依頼文で起動する' || ng "入れ替え後の claude が違う: $old_claude → $new_claude / $(cat "$fixture/claude.log")"
[[ ! -e "$fixture/home/.local/state/hc-claude/t9.restart" ]] && ok 'restart: 入れ替えの印は使い終わると消える' || ng '入れ替えの印が残った'
[[ "$(tail -n 1 "$fixture/claude-model.log")" == fable ]] && ok 'restart: --model がなければ、同じモデル（既定の fable）のまま入れ替える' \
  || ng "入れ替え後のモデルが違う: $(cat "$fixture/claude-model.log")"
# restart --after-limit（on-limit が使う）: 引き継ぎを頼まず・無くても、同じ terminal のまま opus で起動し直す。
old_claude="$new_claude"
rm -f "$sup_handoff"
reset
"$launcher" restart --after-limit >"$fixture/out" 2>&1
new_claude="$(pgrep -P "$hc_claude_pid" || true)"
[[ -n "$new_claude" && "$new_claude" != "$old_claude" && "$(tail -n 1 "$fixture/claude-model.log")" == opus ]] \
  && [[ "$(tail -n 1 "$fixture/claude.log")" == 'claude 【上限で作り直し】監督を開始してください。'* ]] \
  && ! grep -q $'^send' "$fixture/hc.log" && tr '\037' ' ' <"$fixture/hc.log" | grep -q 'label supervisor model=opus' \
  && ok 'restart --after-limit: 引き継ぎを頼まず、同じ terminal のまま opus で、上限で作り直したと分かる依頼で起動し直す' \
  || ng "restart --after-limit の入れ替えが違う: $(cat "$fixture/claude-model.log") / $(tail -n 1 "$fixture/claude.log") / $(<"$fixture/out") / $(cat "$fixture/hc.log")"
echo handoff >"$sup_handoff"
# restart --model: 同じ terminal のまま、起動し直す claude のモデルだけを替える。
old_claude="$new_claude"
reset
"$launcher" restart --handoff-ready --model opus >"$fixture/out" 2>&1
new_claude="$(pgrep -P "$hc_claude_pid" || true)"
[[ -n "$new_claude" && "$new_claude" != "$old_claude" && "$(tail -n 1 "$fixture/claude-model.log")" == opus ]] \
  && grep -q 'モデルは opus にしました' "$fixture/out" && tr '\037' ' ' <"$fixture/hc.log" | grep -q 'label supervisor model=opus' \
  && ok 'restart --model opus: 同じ terminal のまま opus で起動し直し、ラベル model を直す' \
  || ng "restart --model の入れ替えが違う: $(cat "$fixture/claude-model.log") / $(<"$fixture/out") / $(cat "$fixture/hc.log")"
[[ ! -e "$fixture/home/.local/state/hc-claude/t9.model" ]] && ok 'restart --model: モデルの印は使い終わると消える' || ng 'モデルの印が残った'
# restart --compact-trial（Issue #88 作業 3）: 同じ terminal のまま、試行の印で始まる依頼文で起動し直す
# （claude-context-guard はこの依頼文で試行を見分ける）。付けない restart で通常の依頼文に戻る。
old_claude="$new_claude"
reset
"$launcher" restart --handoff-ready --compact-trial >"$fixture/out" 2>&1
new_claude="$(pgrep -P "$hc_claude_pid" || true)"
[[ -n "$new_claude" && "$new_claude" != "$old_claude" ]] \
  && [[ "$(tail -n 1 "$fixture/claude.log")" == 'claude 【自動要約の試行】監督を開始してください。'* ]] \
  && ok 'restart --compact-trial: 同じ terminal のまま、試行の印で始まる依頼文で起動し直す' \
  || ng "restart --compact-trial が違う: $(tail -n 1 "$fixture/claude.log") / $(<"$fixture/out")"
old_claude="$new_claude"
reset
"$launcher" restart --handoff-ready >"$fixture/out" 2>&1
new_claude="$(pgrep -P "$hc_claude_pid" || true)"
[[ -n "$new_claude" && "$new_claude" != "$old_claude" ]] \
  && [[ "$(tail -n 1 "$fixture/claude.log")" == 'claude 監督を開始してください。' ]] \
  && ok 'restart（--compact-trial なし）: 試行の後は通常の依頼文に戻る' \
  || ng "試行の後の restart が違う: $(tail -n 1 "$fixture/claude.log")"
kill "$new_claude" 2>/dev/null || true
wait "$hc_claude_pid" 2>/dev/null || true
[[ ! -e "$fixture/home/.local/state/hc-claude/t9.pid" ]] && ok 'hc-claude: claude が自分で終われば終わり、pid の印を消す' || ng 'pid の印が残った'
reset
"$launcher" restart --handoff-ready >"$fixture/out" 2>&1
[[ "$(cmds)" == 'ls kill wait rm run label ' ]] && grep -q '新しい監督役の子になりません' "$fixture/out" \
  && ok 'restart: 入れ替えられなければ作り直し、親子関係が切れることを知らせる' || ng "作り直しへの切り替えが違う: $(cmds) / $(<"$fixture/out")"
rm -f "$sup_handoff"
reset
"$launcher" restart --after-limit >"$fixture/out" 2>&1
[[ "$(cmds)" == 'ls kill wait rm run label ' && "$(runs)" == *'--label model=opus '*'claude-supervisor-opus 【上限で作り直し】'* ]] \
  && ok 'restart --after-limit: 入れ替えられなければ、引き継ぎなしで opus の監督役を作り直す' || ng "--after-limit の作り直しが違う: $(cmds) / $(runs) / $(<"$fixture/out")"
# terminal を作り直すと、Claude Code に届く文はテンプレートの本文で始まる。監督役のプロンプトは、上限の印を
# 「最初の依頼の頭」ではなく「最初の依頼の中」で探す決まりにしている。
supervisor_prompt="$repository_root/.config/herdr-core/claude/supervisor-prompt.md"
[[ "$(head -n 1 "$fixture/prompt")" == 'システムプロンプトの監督役の役割で動いてください。' ]] && grep -q '^【上限で作り直し】' "$fixture/prompt" \
  && grep -q '最初の依頼に `【上限で作り直し】` があるとき' "$supervisor_prompt" && ! grep -q '【上限で作り直し】` で始まる' "$supervisor_prompt" \
  && ok 'restart --after-limit: テンプレートの本文が前に付いて届いても、監督役のプロンプトの決まりが上限の印に当たる' \
  || ng "terminal を作り直したときの上限の印が決まりに当たらない: $(cat "$fixture/prompt" 2>/dev/null)"

# on-limit: StopFailure hook の入力（偽物）で、fable の監督役だけを opus で作り直す。
limit_input='{"session_id":"s","hook_event_name":"StopFailure","error":"rate_limit","last_assistant_message":"API Error: Rate limit reached"}'
on_limit() { printf '%s' "${2:-$limit_input}" | HC_CLAUDE_ROLE="${ROLE:-supervisor}" HC_TERMINAL_ID="${1:-t9}" "$launcher" on-limit >"$fixture/out" 2>&1; }
limit_runs() { runs | grep -c 'name supervisor-restart -- env bash -c .*restart\.log --after-limit' || true; }
echo live >"$fixture/live/supervisor"
rm -f "$home/restart.log"
for model in fable none; do
  # 偽の hc run は起動した名前を live に残すので、前の回の supervisor-restart を消しておく。
  rm -f "$fixture/live/supervisor-restart"
  if [[ "$model" == none ]]; then rm -f "$fixture/labels/supervisor"; else echo '{"model":"fable"}' >"$fixture/labels/supervisor"; fi
  reset
  on_limit
  [[ "$(limit_runs)" == 1 && "$(cmds)" == 'run ' ]] && grep -q 'on-limit: fable の監督役が使用上限（rate_limit）で止まったので opus で作り直します' "$home/restart.log" \
    && ok "on-limit（ラベル model: $model）: fable の監督役は、別の terminal で restart --after-limit を動かし、restart.log に残す" \
    || ng "on-limit（$model）の作り直しが違う: $(cmds) / $(runs) / $(cat "$home/restart.log" 2>/dev/null)"
done
rm -f "$fixture/live/supervisor-restart"
echo '{"model":"opus"}' >"$fixture/labels/supervisor"
reset
on_limit
[[ "$(limit_runs)" == 0 ]] && grep -q 'on-limit: opus の監督役が使用上限（rate_limit）で止まりました。切り替え先が無いので、作り直しません' "$home/restart.log" \
  && ok 'on-limit: opus の監督役は作り直さず、restart.log に 1 行残すだけ' || ng "opus の on-limit が違う: $(runs) / $(cat "$home/restart.log")"
echo '{"model":"fable"}' >"$fixture/labels/supervisor"
reset
ROLE=worker on_limit
[[ "$(limit_runs)" == 0 ]] && ok 'on-limit: ワーカー（HC_CLAUDE_ROLE=worker）では何もしない' || ng "ワーカーで作り直した: $(runs)"
reset
on_limit t5
[[ "$(limit_runs)" == 0 ]] && ok 'on-limit: 監督役でない terminal からは何もしない' || ng "別の terminal で作り直した: $(runs)"
reset
on_limit t9 '{"hook_event_name":"StopFailure","error":"server_error"}'
[[ "$(limit_runs)" == 0 ]] && ok 'on-limit: rate_limit 以外のエラーでは何もしない' || ng "rate_limit 以外で作り直した: $(runs)"
echo live >"$fixture/live/supervisor-restart"
reset
on_limit
[[ "$(limit_runs)" == 0 ]] && grep -q '作り直しの最中なので何もしません' "$home/restart.log" \
  && ok 'on-limit: 作り直しの最中（supervisor-restart が動いている）なら二重に作り直さない' || ng "作り直し中に二重に作り直した: $(runs)"
rm -f "$fixture/live/supervisor-restart" "$fixture/labels/supervisor"
grep -q '"matcher": "rate_limit"' "$repository_root/.config/herdr-core/claude/session-settings.json" \
  && grep -q 'hc-supervisor\\" on-limit' "$repository_root/.config/herdr-core/claude/session-settings.json" \
  && ok 'session-settings.json: StopFailure（rate_limit）の hook で hc-supervisor on-limit を呼ぶ' || ng 'session-settings.json に on-limit の hook が無い'

# 作り直しが途中で失敗して監督役がいないときだけ、人が見るボードの「あなたの対応待ち」に書く。
waiting_rows() { awk '/^## / { on = ($0 ~ /^## あなたの対応待ち/); next } on' "$home/board.md"; }
fresh_board() {
  mkdir -p "$home"
  printf '%s\n' '# 監督役ボード' '更新: 2026-12-06 07:00' '' '## あなたの対応待ち' '- 確認 A' >"$home/board.md"
  rm -f "$home/board.json"
  cp "$home/board.md" "$fixture/board-before"
}
board_untouched() { cmp -s "$home/board.md" "$fixture/board-before" && [[ ! -e "$home/board.json" ]]; }
fresh_board
echo live >"$fixture/live/supervisor"
rm -f "$fixture/live/supervisor-restart"
valid_handoff >"$sup_handoff"
reset
"$launcher" restart --handoff-ready >"$fixture/out" 2>&1 && [[ "$(cmds)" == 'ls kill wait rm run label ' ]] && board_untouched \
  && ok 'restart: 成功した作り直し（terminal を作り直す）は、ボードに何も書かない' || ng "成功した restart がボードを変えた: $(cmds) / $(cat "$home/board.md")"
echo '{"model":"fable"}' >"$fixture/labels/supervisor"
reset
on_limit
[[ "$(limit_runs)" == 1 ]] && board_untouched \
  && ok 'on-limit: 作り直しの terminal を起動できたら、ボードに何も書かない' || ng "成功した on-limit がボードを変えた: $(cat "$home/board.md")"
rm -f "$fixture/live/supervisor-restart" "$fixture/labels/supervisor"
reset
if MOCK_RUN_FAILS=1 "$launcher" restart --handoff-ready >"$fixture/out" 2>&1; then ng '起動できないのに restart が成功した'; fi
rows="$(waiting_rows)"
[[ "$rows" == *'- 監督役がいません（'*'作り直しが途中で失敗しました。監督役を起動できませんでした'* && "$rows" == *'- 確認 A'* ]] \
  && grep -q 'ボードの「あなたの対応待ち」にも書きました' "$fixture/out" \
  && ok 'restart: 古い監督役を止めた後に起動できなければ、ボードの「あなたの対応待ち」に理由を書く' \
  || ng "失敗した restart のボードが違う: $rows / $(<"$fixture/out")"
fresh_board
echo live >"$fixture/live/supervisor"
rm -f "$sup_handoff"
reset
if "$launcher" restart >/dev/null 2>&1; then ng '引き継ぎが書かれないのに restart が成功した'; fi
board_untouched && ok 'restart: 失敗しても監督役が動いたまま（引き継ぎが書かれない）なら、ボードに書かない' \
  || ng "監督役が動いているのにボードに書いた: $(cat "$home/board.md")"
fresh_board
echo '{"model":"fable"}' >"$fixture/labels/supervisor"
reset
MOCK_RUN_FAILS=1 on_limit
[[ "$(waiting_rows)" == *'- 監督役がいません（'*'使用上限で止まった fable の監督役を opus で作り直す terminal を起動できませんでした'* ]] \
  && grep -q '作り直しの terminal を起動できませんでした' "$home/restart.log" \
  && ok 'on-limit: 作り直しの terminal を起動できなければ、restart.log とボードの「あなたの対応待ち」に書く' \
  || ng "失敗した on-limit のボードが違う: $(waiting_rows)"
rm -f "$fixture/live/supervisor-restart"
echo live >"$fixture/live/supervisor"
valid_handoff >"$sup_handoff"
reset
if MOCK_RUN_FAILS=1 "$launcher" restart --handoff-ready >/dev/null 2>&1; then ng '起動できないのに restart が成功した'; fi
[[ "$(waiting_rows | grep -c '^- 監督役がいません（')" == 1 && "$(waiting_rows)" == *'監督役を起動できませんでした'* && "$(waiting_rows)" == *'- 確認 A'* ]] \
  && ok '失敗が続いても、ボードの「監督役がいません」の行は 1 行（新しい理由に置き換える）' || ng "失敗が続いたときのボードが違う: $(waiting_rows)"
# 監督役を止めた後に、作り直しが SIGTERM で止められた（切り離した terminal が消されたなど）。
fresh_board
echo live >"$fixture/live/supervisor"
valid_handoff >"$sup_handoff"
reset
MOCK_WAIT_SLEEP=2 "$launcher" restart --handoff-ready >"$fixture/out" 2>&1 &
restart_pid=$!
for _ in $(seq 50); do grep -q $'^kill\x1f' "$fixture/hc.log" && break; sleep 0.1; done
kill -TERM "$restart_pid"
term_rc=0
wait "$restart_pid" || term_rc=$?
[[ "$term_rc" == 143 && "$(waiting_rows)" == *'- 監督役がいません（'* ]] && ! grep -q $'^run\x1f' "$fixture/hc.log" \
  && ok 'restart: 監督役を止めた後に SIGTERM で止められたら、終了コード 143 で、ボードに書く' \
  || ng "SIGTERM で止められた restart が違う: rc=$term_rc / $(cmds) / $(waiting_rows)"
rm -f "$fixture/labels/supervisor" "$fixture/live/supervisor-restart" "$home/board.md" "$home/board.json" "$fixture/board-before" "$sup_handoff"

board_file="$home/board.md"
board_state="$home/board.json"
rm -f "$board_file" "$board_state"
echo admin >"$HC_CLAUDE_ROLE_FILE"
reset
out="$("$launcher" board 2>&1)" && [[ "$out" == *'進捗ボードはまだありません'* && -z "$(cmds)" ]] \
  && ok 'board: ボードが無ければそう表示し、hc を操作しない（admin でも使える）' || ng "ボードなしの board が違う: $out / $(cmds)"
mkdir -p "$home"
printf '# 監督役ボード\n更新: 2026-11-21 21:40\n' >"$board_file"
out="$("$launcher" board 2>&1)" && [[ "$out" == "$(<"$board_file")" ]] \
  && ok 'board: ボードの中身をそのまま表示する' || ng "board の表示が違う: $out"
printf '%s\n' '# 監督役ボード' '更新: 2026-11-21 21:40' '' '## あなたの対応待ち' '- 確認 A' '## 次にやること' '1. B' \
  '## 進行中' '- C' '## 完了（直近 5 件）' '- D' '## 要確認の判断' '- E' >"$board_file"
out="$("$launcher" board --brief 2>&1)" \
  && [[ "$out" == $'# 監督役ボード\n更新: 2026-11-21 21:40\n\n## あなたの対応待ち\n- 確認 A\n## 次にやること\n1. B\n## 進行中\n- C' ]] \
  && ok 'board --brief: 先頭と「あなたの対応待ち」「次にやること」「進行中」だけを出す' || ng "board --brief の表示が違う: $out"
if "$launcher" status --brief >/dev/null 2>&1; then ng 'board 以外の --brief を受け付けた'; else ok '--brief は board にだけ付けられる'; fi

# board set・add・line: 1 か所だけを書き換え、「更新:」を今の時刻にし、4 つの節だけを残す（hc は使わない）。
section_of() { awk -v h="## $1" 'index($0, h) == 1 { on = 1; next } /^## / { on = 0 } on' "$board_file"; }
stamp_re='^更新: [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}$'
rm -f "$board_file" "$board_state"
reset
"$launcher" board add 進行中 '- w1（t5）repo Issue #1: 実装中（{hm} 時点）' >"$fixture/out" 2>&1 \
  && [[ "$(sed -n 1p "$board_file")" == '# 監督役ボード' && "$(sed -n 2p "$board_file")" =~ $stamp_re ]] \
  && [[ "$(grep '^## ' "$board_file" | tr '\n' '|')" == '## あなたの対応待ち|## 次にやること|## 進行中|## 完了（直近 5 件）|' ]] \
  && [[ "$(section_of 進行中)" =~ ^'- w1（t5）repo Issue #1: 実装中（'[0-9]{2}:[0-9]{2}' 時点）'$ ]] \
  && [[ "$(section_of あなたの対応待ち)" == なし && -z "$(cmds)" ]] \
  && ok 'board add: ボードが無ければ 4 つの節のひな形から作り、節の先頭に足して {hm} を今の時刻にする（hc を使わない）' \
  || ng "board add が違う: $(<"$fixture/out") / $(cat "$board_file")"
"$launcher" board line '- w1（' '- w1（t5）repo Issue #1: PR を作った' >/dev/null \
  && [[ "$(section_of 進行中)" == '- w1（t5）repo Issue #1: PR を作った' ]] \
  && ok 'board line: 先頭で探した 1 行を置き換える' || ng "board line の置き換えが違う: $(cat "$board_file")"
"$launcher" board line '- w1（' >/dev/null && [[ "$(section_of 進行中)" == なし ]] \
  && ok 'board line: 新しい行が無ければ消し、空の節は「なし」にする' || ng "board line の削除が違う: $(cat "$board_file")"
for n in 1 2 3 4 5 6; do "$launcher" board add 完了 "- 作業 $n" >/dev/null; done
[[ "$(section_of 完了 | tr '\n' '|')" == '- 作業 6|- 作業 5|- 作業 4|- 作業 3|- 作業 2|' ]] \
  && ok 'board add: 「完了」は新しい順に 5 行まで残す' || ng "完了の上限が違う: $(section_of 完了)"
printf '1. A\n\n2. B\n' | "$launcher" board set 次に >/dev/null && [[ "$(section_of 次にやること)" == $'1. A\n2. B' ]] \
  && ok 'board set: 節の中身を標準入力の行で置き換える（空行は外す）' || ng "board set が違う: $(cat "$board_file")"
"$launcher" board add 次にやること '0. X' >/dev/null
"$launcher" board add 進行中 '1. Y' >/dev/null
before="$(cat "$board_file")"
if "$launcher" board line '1. ' x >"$fixture/out" 2>&1; then ng 'board line: 2 行に当たる先頭で書き換えた'
else [[ "$(cat "$board_file")" == "$before" ]] && grep -q '2 行あります' "$fixture/out" \
  && ok 'board line: 当たる行が 2 行以上なら書き換えずに失敗する' || ng "複数一致の扱いが違う: $(<"$fixture/out")"; fi
if "$launcher" board line '- 無い行' >"$fixture/out" 2>&1; then ng 'board line: 無い行で成功した'
else [[ "$(cat "$board_file")" == "$before" ]] && ok 'board line: 当たる行が無ければ書き換えずに失敗する' || ng '無い行で書き換えた'; fi
if "$launcher" board add 要確認の判断 '- x' >/dev/null 2>&1; then ng 'board add: 4 つ以外の節に書いた'
else ok 'board add: 4 つの節以外には書かない'; fi
# 前の形のボード（先頭の経緯の行、「要確認の判断」の節）は、最初に書いたときに 4 つの節だけにする。
rm -f "$board_state"
printf '%s\n' '# 監督役ボード' '更新: 2026-11-21 21:40' '（21:00: 作り直した）' '' '## あなたの対応待ち' '- 【確認】A' \
  '## 次にやること' '1. B' '## 進行中' '- w2（t6）repo [opus / Full]: C（21:00 時点）' '## 完了（直近 5 件）' '- D' \
  '## 要確認の判断' '- D-20261121-2100: E' >"$board_file"
"$launcher" board line '- 【確認】A' >"$fixture/out" \
  && [[ "$(sed 2d "$board_file")" == "$(printf '%s\n' '# 監督役ボード' '' '## あなたの対応待ち' 'なし' '## 次にやること' '1. B' \
    '## 進行中' '- w2（t6）repo [opus / Full]: C（21:00 時点）' '## 完了（直近 5 件）' '- D')" ]] \
  && grep -q '3 行・節を外しました' "$fixture/out" \
  && ok 'board: 前の形のボードも書き換えられ、経緯の行と 4 つ以外の節を外したことを知らせる' \
  || ng "前の形のボードの扱いが違う: $(<"$fixture/out") / $(cat "$board_file")"
HC_SUPERVISOR_BOARD_MAX_BYTES=100 "$launcher" board add 完了 '- F' >"$fixture/out" && grep -q '上限 100 バイトを超えています' "$fixture/out" \
  && ok 'board: 上限（HC_SUPERVISOR_BOARD_MAX_BYTES）を超えたら注意を出す（書くのは止めない）' || ng "上限の注意が無い: $(<"$fixture/out")"

# board.json: 状態は欄の決まった JSON に置き、board.md はそこから作る。
state_rows() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("\n".join(json.dumps(r, ensure_ascii=False, sort_keys=True) for r in d["sections"][sys.argv[2]]))' "$board_state" "$1"; }
rm -f "$board_file" "$board_state"
reset
"$launcher" board add 進行中 '- w1（t5）repo Issue #1: 実装中' --due 2030-01-02 >/dev/null \
  && [[ "$(state_rows 進行中)" =~ ^'{"due": "2030-01-02", "terminal": "t5", "text": "- w1（t5）repo Issue #1: 実装中", "worker": "w1", "written": "'[0-9]{4}-[0-9]{2}-[0-9]{2}' '[0-9]{2}:[0-9]{2}'"}'$ ]] \
  && [[ "$(section_of 進行中)" == '- w1（t5）repo Issue #1: 実装中（期限 2030-01-02）' && -z "$(cmds)" ]] \
  && ok 'board.json: 行ごとに text・written・due・worker・terminal を書き、board.md に期限を付けて出す' \
  || ng "board.json の行が違う: $(cat "$board_state") / $(cat "$board_file")"
"$launcher" board line '- w1（' --due 2030-02-03 >/dev/null && [[ "$(state_rows 進行中)" == *'"due": "2030-02-03"'* ]] \
  && "$launcher" board line '- w1（' '- w1（t5）repo Issue #1: PR を作った' >/dev/null && [[ "$(state_rows 進行中)" == *'"due": "2030-02-03"'* ]] \
  && "$launcher" board line '- w1（' --due none >/dev/null && [[ "$(state_rows 進行中)" == *'"due": null'* ]] \
  && [[ "$(section_of 進行中)" == '- w1（t5）repo Issue #1: PR を作った' ]] \
  && ok 'board line --due: 期限だけを変え、文を置き換えても期限を残し、none で外す' || ng "board line --due が違う: $(cat "$board_state")"
printf '%s\n' '## 手で足した節' '- 手で足した行' >>"$board_file"
"$launcher" board add 完了 '- G' >/dev/null && ! grep -q '手で足した' "$board_file" \
  && ok 'board.md: 書くたびに board.json から作り直す（board.md を直接書き換えた行は残らない）' || ng "board.md が board.json から作られていない: $(cat "$board_file")"
python3 - "$board_state" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["sections"]["次にやること"] = [{"text": "1. 同じ行", "written": "2020-01-01 00:00", "due": "2030-01-01", "worker": None, "terminal": None}]
json.dump(d, open(sys.argv[1], "w"), ensure_ascii=False)
PY
printf '1. 同じ行\n2. 新しい行\n' | "$launcher" board set 次にやること >/dev/null \
  && [[ "$(state_rows 次にやること | head -1)" == *'"written": "2020-01-01 00:00"'* && "$(state_rows 次にやること | sed -n 2p)" != *2020-01-01* ]] \
  && ok 'board set: 同じ文の行は書いた時刻と期限を残し、新しい行は今の時刻にする' || ng "board set の written が違う: $(cat "$board_state")"
before="$(cat "$board_file")"
echo '{"sections": 1}' >"$board_state"
if "$launcher" board add 完了 '- H' >"$fixture/out" 2>&1; then ng 'board: 壊れた board.json の上に書いた'
else [[ "$(cat "$board_file")" == "$before" ]] && grep -q 'board.json が読めません' "$fixture/out" \
  && ok 'board: board.json が読めなければ書かずに失敗する' || ng "壊れた board.json の扱いが違う: $(<"$fixture/out")"; fi
if "$launcher" board add 完了 '- H' --due 12/10 >/dev/null 2>&1; then ng 'board: 読めない --due で書いた'; else ok 'board: 読めない --due の日付は受け付けない'; fi

# board check: 古い行を種類ごとに 1 行ずつ出す。Issue #88 の例（進行中はなしなのに次にやることに「進行中の 3 本」）。
fresh="$(date '+%Y-%m-%d %H:%M')"
write_state() {
  python3 - "$board_state" "$fresh" "$@" <<'PY'
import json, sys
path, fresh, spec = sys.argv[1], sys.argv[2], sys.argv[3:]
secs = {k: [] for k in ["対応待ち", "次にやること", "進行中", "完了"]}
for item in spec:  # 節|文|書いた時刻（fresh なら今）|期限
    k, text, written, due = item.split("|")
    secs[k].append({"text": text, "written": fresh if written == "fresh" else written, "due": due or None})
json.dump({"version": 1, "updated": fresh, "sections": secs}, open(path, "w"), ensure_ascii=False)
PY
}
write_state '次にやること|1. 進行中の 3 本が終わったら X|fresh|' '次にやること|2. Y|fresh|'
cp "$board_state" "$fixture/state-before"
echo '{"terminals":[]}' >"$fixture/ls.json"
"$launcher" board check >"$fixture/out" 2>&1 && status=0 || status=$?
[[ "$status" == 1 && "$(grep -c '^古い行' "$fixture/out")" == 1 ]] \
  && grep -q '^古い行 \[進行中と食い違い\] 進行中は 0 本｜次にやること: 1. 進行中の 3 本' "$fixture/out" \
  && cmp -s "$board_state" "$fixture/state-before" \
  && ok 'board check: 進行中がなしなのに「進行中の 3 本」と書いた行を出し、終了コード 1 で、何も書かない' \
  || ng "進行中との食い違いを見つけない: $status / $(<"$fixture/out")"
write_state '対応待ち|- 期限切れの確認|fresh|2020-01-01' '対応待ち|- 古い確認|2020-01-01 00:00|' '対応待ち|- 新しい確認|fresh|' \
  '次にやること|1. 進行中の作業を待つ|fresh|' \
  '進行中|- w1（t5）repo Issue #1: 実装中|fresh|' '進行中|- w9（t99）repo Issue #9: 実装中|fresh|' '進行中|- 名前の無い行|fresh|' \
  '完了|- 古い完了|2020-01-01 00:00|'
printf '%s\n' '{"terminals":[{"address":"t5","name":"w1","state":"live","labels":{"role":"worker"}},' \
  '{"address":"t99","name":"w9","state":"finished","labels":{"role":"worker"}}]}' >"$fixture/ls.json"
reset
"$launcher" board check >"$fixture/out" 2>&1 && status=0 || status=$?
[[ "$status" == 1 && "$(grep -c '^古い行' "$fixture/out")" == 4 ]] \
  && grep -q '^古い行 \[期限切れ\] 期限 2020-01-01｜対応待ち: - 期限切れの確認$' "$fixture/out" \
  && grep -q '^古い行 \[3 日より前\] 書いた日 2020-01-01 00:00、期限なし｜対応待ち: - 古い確認$' "$fixture/out" \
  && grep -q '^古い行 \[ワーカーが動いていない\] hc ls に w9（t99） が無い｜進行中: - w9' "$fixture/out" \
  && grep -q '^古い行 \[ワーカー名なし\] .*｜進行中: - 名前の無い行$' "$fixture/out" \
  && ! grep -q '新しい確認\|w1（t5）\|古い完了\|進行中の作業を待つ' "$fixture/out" && [[ "$(cmds)" == 'ls ' ]] \
  && ok 'board check: 期限切れ・期限なしで古い・動いていないワーカー・ワーカー名なしの行を 1 行ずつ出す（完了と新しい行は出さない）' \
  || ng "board check の古い行が違う: $status / $(<"$fixture/out") / $(cmds)"
HC_SUPERVISOR_BOARD_STALE_DAYS=10000 "$launcher" board check >"$fixture/out" 2>&1 || true
! grep -q '古い確認' "$fixture/out" && ok 'board check: 古いとみなす日数を HC_SUPERVISOR_BOARD_STALE_DAYS で変えられる' || ng "日数の設定が効かない: $(<"$fixture/out")"
rm -f "$fixture/ls.json"
"$launcher" board check >"$fixture/out" 2>&1 || true
grep -q '^注意: hc ls --json が失敗しました' "$fixture/out" && ! grep -q 'ワーカーが動いていない' "$fixture/out" \
  && [[ "$(grep -c '^古い行' "$fixture/out")" == 3 ]] \
  && ok 'board check: hc ls が使えなければそう書き、ほかの種類だけを出す' || ng "hc ls が使えないときの check が違う: $(<"$fixture/out")"
reset
"$launcher" board add 完了 '- I' >"$fixture/out" 2>&1 \
  && grep -q '^古い行 \[期限切れ\]' "$fixture/out" && grep -q 'hc-supervisor board check' "$fixture/out" && [[ -z "$(cmds)" ]] \
  && ok 'board: 書くたびに古い行を出す（hc は使わない）' || ng "書いたときの古い行の表示が違う: $(<"$fixture/out") / $(cmds)"
rm -f "$board_state"
printf '%s\n' '# 監督役ボード' '更新: 2020-01-01 00:00' '' '## あなたの対応待ち' 'なし' '## 次にやること' '1. 進行中の 3 本' '## 進行中' 'なし' >"$board_file"
cp "$board_file" "$fixture/board-before"
"$launcher" board check >"$fixture/out" 2>&1 || true
[[ "$(grep -c '^古い行' "$fixture/out")" == 1 && ! -e "$board_state" ]] && cmp -s "$board_file" "$fixture/board-before" \
  && grep -q '進行中と食い違い.*3 日より前' "$fixture/out" \
  && ok 'board check: board.json が無ければ board.md を読んで調べ、どちらも書かない（前の形のボード）' \
  || ng "board.json なしの check が違う: $(<"$fixture/out")"
echo dev >"$HC_CLAUDE_ROLE_FILE"

# resume-worker: 引き継ぎを送ったワーカーを片付け、同じ worktree で新しいワーカーを handoff 付きで起動する。
repo="$fixture/repo"
git init -q "$repo"
export XDG_STATE_HOME="$fixture/state"
handoff_dir="$("$repository_root/.local/bin/agent-handoff-dir" -C "$repo" --create)"
[[ "$handoff_dir" == "$fixture/state/agent-handoffs/repo/repo" ]] \
  && ok 'agent-handoff-dir: origin が無ければ共通の git dir と worktree のディレクトリ名から、XDG_STATE_HOME の下を出す' \
  || ng "agent-handoff-dir の出力が違う: $handoff_dir"
legacy_dir="$(git -C "$repo" rev-parse --path-format=absolute --git-path codex-handoffs)"
mkdir -p "$legacy_dir"
worker_handoff="$handoff_dir/issue-31.md"
echo '# Handoff' >"$worker_handoff"
resume() { "$launcher" resume-worker "$@" >"$fixture/out" 2>"$fixture/err"; }
worker_ready() {
  rm -f "$fixture/live/"* "$fixture/labels/"* "$fixture/run-handoffs"
  echo live >"$fixture/live/w1"
  printf '%s\n' "${1:-{\"role\":\"worker\"\}}" >"$fixture/labels/w1"
  reset
}

worker_ready
if resume --from w1 --cwd "$repo" --handoff "$worker_handoff" '#31 を PR 作成まで進める'; then
  run_line="$(runs)"
  [[ "$(cmds)" == 'kill wait rm run ' ]] \
    && ok 'resume-worker: 前のワーカーを止めて片付けてから、新しいワーカーを起動する' || ng "resume-worker の順序が違う: $(cmds)"
  [[ "$run_line" == "run --bg --timeout 60 --outlive-parent --label role=worker --label handoffs=1 --label model=opus --name w1 --cwd $repo claude-worker 【再開】$worker_handoff"* ]] \
    && ok 'resume-worker: 同じ worktree・同じ名前で、依頼文の先頭に【再開】<handoff> を付けて起動する' || ng "resume-worker の hc run が違う: $run_line"
  [[ "$run_line" == *'#31 を PR 作成まで進める' ]] && ok 'resume-worker: 元の依頼文を添える' || ng "元の依頼文がない: $run_line"
  [[ "$(<"$fixture/run-handoffs")" == 1 ]] && ok 'resume-worker: 引き継ぎ回数（1 回目）を起動と同時にラベルに残す' || ng "引き継ぎ回数のラベルが違う: $run_line"
else
  ng "resume-worker が失敗した: $(<"$fixture/err")"
fi

# モデル: 既定は前のワーカーのラベル model（無い・不正なら opus）。--model で指定できる（#33）。
run_model() { runs | sed -E 's/.* --label model=([^ ]*) --name [^ ]* --cwd [^ ]* ([^ ]*) .*/\1 \2/'; }
worker_ready '{"role":"worker","model":"sonnet"}'
resume --from w1 --cwd "$repo" --handoff "$worker_handoff" '依頼' || true
[[ "$(run_model)" == 'sonnet claude-worker-sonnet' ]] \
  && ok 'resume-worker: 前のワーカーのラベル model=sonnet を引き継ぎ、claude-worker-sonnet で起動してラベルに残す' \
  || ng "モデルの引き継ぎが違う: $(runs) / $(<"$fixture/err")"
grep -q 'モデル sonnet' "$fixture/out" && ok 'resume-worker: 起動したモデルを表示する' || ng "モデルの表示がない: $(<"$fixture/out")"
worker_ready '{"role":"worker","model":"sonnet","route":"Compact"}'
resume --from w1 --cwd "$repo" --handoff "$worker_handoff" '依頼' || true
[[ "$(runs)" == *' --label model=sonnet --label route=Compact --name w1 '* ]] \
  && ok 'resume-worker: 前のワーカーのラベル route（経路の見立て）を新しいワーカーにも付ける' || ng "route の引き継ぎが違う: $(runs)"
worker_ready '{"role":"worker","model":"sonnet"}'
resume --from w1 --cwd "$repo" --handoff "$worker_handoff" --model opus '依頼' || true
[[ "$(run_model)" == 'opus claude-worker' ]] && ok 'resume-worker: --model opus で前のワーカーのモデルより明示指定を優先する' \
  || ng "--model opus の扱いが違う: $(runs) / $(<"$fixture/err")"
worker_ready
resume --from w1 --cwd "$repo" --handoff "$worker_handoff" --model sonnet '依頼' || true
[[ "$(run_model)" == 'sonnet claude-worker-sonnet' ]] && ok 'resume-worker: ラベル model のない前のワーカーでも --model sonnet で起動できる' \
  || ng "--model sonnet の扱いが違う: $(runs) / $(<"$fixture/err")"
worker_ready '{"role":"worker","model":"haiku"}'
resume --from w1 --cwd "$repo" --handoff "$worker_handoff" '依頼' || true
[[ "$(run_model)" == 'opus claude-worker' ]] && ok 'resume-worker: 前のワーカーのラベル model が許可外なら opus' \
  || ng "不正なラベル model の扱いが違う: $(runs) / $(<"$fixture/err")"
for bad in haiku Sonnet ''; do
  worker_ready
  if resume --from w1 --cwd "$repo" --handoff "$worker_handoff" --model "$bad" '依頼'; then ng "許可しない --model '$bad' を受け付けた"; continue; fi
  [[ -z "$(cmds)" && "$(grep -c $'^get' "$fixture/hc.log" || true)" == 0 ]] && grep -q -- '--model は' "$fixture/err" \
    && ok "resume-worker: 許可しない --model '$bad' は、前のワーカーを止めず hc に触れずに拒否" \
    || ng "許可しない --model '$bad' の扱いが違う: $(cmds) / $(<"$fixture/err")"
done

# effort（#53）: 前のワーカーのラベル effort を引き継ぎ、テンプレートでなく hc-claude worker --effort で起動する。
worker_ready '{"role":"worker","model":"opus","effort":"high","route":"Full"}'
resume --from w1 --cwd "$repo" --handoff "$worker_handoff" '依頼' || true
[[ "$(runs)" == *' --label model=opus --label effort=high --label route=Full --name w1 --cwd '"$repo"' -- hc-claude worker --model opus --effort high システムプロンプトのワーカーの役割で、次の依頼を進めてください。\n\n【再開】'"$worker_handoff"* ]] \
  && ok 'resume-worker: 前のワーカーのラベル effort を引き継ぎ、hc-claude worker --effort で起動してラベルに残す' \
  || ng "effort の引き継ぎが違う: $(runs) / $(<"$fixture/err")"
grep -q 'effort high' "$fixture/out" && ok 'resume-worker: 起動した effort を表示する' || ng "effort の表示がない: $(<"$fixture/out")"
template_line="$(sed -n '5p' "$repository_root/.config/herdr-core/templates/claude-worker.md")"
grep -qF "worker_template_line='$template_line'" "$launcher" \
  && ok 'resume-worker: テンプレートを使わないときの最初の一文は、テンプレート claude-worker の本文と同じ' \
  || ng "テンプレートの本文とずれた: $template_line"
worker_ready '{"role":"worker","model":"sonnet"}'
resume --from w1 --cwd "$repo" --handoff "$worker_handoff" --effort xhigh '依頼' || true
[[ "$(runs)" == *' --label effort=xhigh --name w1 '*' -- hc-claude worker --model sonnet --effort xhigh '* ]] \
  && ok 'resume-worker: --effort で指定できる' || ng "--effort の扱いが違う: $(runs) / $(<"$fixture/err")"
worker_ready '{"role":"worker","model":"opus","effort":"extreme"}'
resume --from w1 --cwd "$repo" --handoff "$worker_handoff" '依頼' || true
[[ "$(runs)" == *' --cwd '"$repo"' claude-worker 【再開】'* && "$(runs)" != *effort* ]] \
  && ok 'resume-worker: ラベル effort が無い・不正なら、今までどおりテンプレートで起動し effort のラベルを付けない' \
  || ng "不正なラベル effort の扱いが違う: $(runs)"
for bad in High 'medium high' ''; do
  worker_ready
  if resume --from w1 --cwd "$repo" --handoff "$worker_handoff" --effort "$bad" '依頼'; then ng "許可しない --effort '$bad' を受け付けた"; continue; fi
  [[ -z "$(cmds)" ]] && grep -q -- '--effort は' "$fixture/err" \
    && ok "resume-worker: 許可しない --effort '$bad' は、前のワーカーを止めずに拒否" \
    || ng "許可しない --effort '$bad' の扱いが違う: $(cmds) / $(<"$fixture/err")"
done

worker_ready '{"role":"worker","handoffs":"2"}'
resume --from w1 --cwd "$repo" --handoff "$worker_handoff" --name w1b '依頼' || true
[[ "$(<"$fixture/run-handoffs")" == 3 && "$(runs)" == *' --name w1b '* ]] \
  && ok 'resume-worker: 前の回数に 1 を足し、--name の名前で起動する' || ng "回数の加算・--name が違う: $(cmds) / $(runs) / $(<"$fixture/err")"

worker_ready '{"role":"worker","handoffs":"3"}'
if resume --from w1 --cwd "$repo" --handoff "$worker_handoff" '依頼'; then ng '上限（3 回）を超える引き継ぎで起動した'; fi
[[ -z "$(cmds)" ]] && grep -q 'ユーザーに報告' "$fixture/err" \
  && ok 'resume-worker: 引き継ぎが 3 回を超えるなら、前のワーカーを止めず起動もせず、ユーザーへの報告を促す' || ng "上限の扱いが違う: $(cmds) / $(<"$fixture/err")"
worker_ready '{"role":"worker","handoffs":"3"}'
HC_SUPERVISOR_MAX_WORKER_HANDOFFS=4 resume --from w1 --cwd "$repo" --handoff "$worker_handoff" '依頼' || true
[[ "$(cmds)" == 'kill wait rm run ' ]] && ok 'resume-worker: 上限は HC_SUPERVISOR_MAX_WORKER_HANDOFFS で変えられる' || ng "上限の上書きが違う: $(cmds)"

worker_ready
echo w1 >"$fixture/alias/t5"
resume --from t5 --cwd "$repo" --handoff "$worker_handoff" '依頼' || true
[[ "$(cmds)" == 'kill wait rm run ' && "$(runs)" == *' --name w1 '* ]] \
  && ok 'resume-worker: --from に tN を渡しても、前のワーカー自身を名前の衝突とみなさず、同じ名前で起動する' \
  || ng "--from tN の扱いが違う: $(cmds) / $(runs) / $(<"$fixture/err")"
rm -f "$fixture/alias/"*

worker_ready
echo live >"$fixture/live/other"
if resume --from w1 --cwd "$repo" --handoff "$worker_handoff" --name other '依頼'; then ng '既にある terminal の名前で起動した'; fi
[[ -z "$(cmds)" ]] && grep -q '既にあります' "$fixture/err" \
  && ok 'resume-worker: --name が既にある別の terminal と同じなら、前のワーカーを止めず起動もしない' || ng "名前の衝突の扱いが違う: $(cmds) / $(<"$fixture/err")"

worker_ready
if MOCK_AGENT_STATE=working resume --from w1 --cwd "$repo" --handoff "$worker_handoff" '依頼'; then ng '動いているワーカーの worktree で起動した'; fi
[[ -z "$(cmds)" ]] && grep -q 'まだ動いています' "$fixture/err" \
  && ok 'resume-worker: 前のワーカーが動いている（working）なら、止めず起動もしない' || ng "working の扱いが違う: $(cmds) / $(<"$fixture/err")"

worker_ready '{"role":"supervisor"}'
if resume --from w1 --cwd "$repo" --handoff "$worker_handoff" '依頼'; then ng 'role=worker でない terminal を止めた'; fi
[[ -z "$(cmds)" ]] && ok 'resume-worker: role=worker でない terminal は止めない' || ng "role の扱いが違う: $(cmds)"

worker_ready
rm -f "$fixture/live/w1"
if resume --from w1 --cwd "$repo" --handoff "$worker_handoff" '依頼'; then ng '前のワーカーが見つからないのに起動した'; fi
[[ -z "$(cmds)" ]] && grep -q '見つかりません' "$fixture/err" \
  && ok 'resume-worker: 前のワーカーが見つからなければ（回数が分からない）起動しない' || ng "前のワーカーなしの扱いが違う: $(cmds) / $(<"$fixture/err")"

echo '# other' >"$fixture/stray.md"
for bad in "$fixture/stray.md" "$handoff_dir/missing.md" "issue-31.md"; do
  worker_ready
  if resume --from w1 --cwd "$repo" --handoff "$bad" '依頼'; then ng "不正な handoff を受け付けた: $bad"; continue; fi
  [[ -z "$(cmds)" && "$(grep -c $'^get' "$fixture/hc.log" || true)" == 0 ]] \
    && ok "resume-worker: handoff が agent-handoff-dir の下の既存ファイル（絶対 path）でなければ、hc に触れず拒否: ${bad#"$fixture/"}" \
    || ng "不正な handoff で hc を操作した: $bad / $(cmds)"
done
echo '# Legacy handoff' >"$legacy_dir/issue-31.md"
worker_ready
if resume --from w1 --cwd "$repo" --handoff "$legacy_dir/issue-31.md" '依頼'; then
  [[ "$(runs)" == *"【再開】$legacy_dir/issue-31.md"* ]] \
    && ok 'resume-worker: 移行前の codex-handoffs の下の handoff も受け付ける' || ng "codex-handoffs の handoff の起動が違う: $(runs)"
else
  ng "codex-handoffs の handoff を拒否した: $(<"$fixture/err")"
fi
git -C "$repo" remote add origin 'git@github.com:owner/example-repo.git'
[[ "$("$repository_root/.local/bin/agent-handoff-dir" -C "$repo")" == "$fixture/state/agent-handoffs/example-repo/repo" ]] \
  && ok 'agent-handoff-dir: origin があれば、その URL の末尾（.git を除く）をリポジトリ名にする' \
  || ng "origin からのリポジトリ名が違う: $("$repository_root/.local/bin/agent-handoff-dir" -C "$repo")"
other_repo="$fixture/other/repo"
git init -q "$other_repo"
git -C "$other_repo" remote add origin 'https://github.com/owner/other-repo.git'
[[ "$("$repository_root/.local/bin/agent-handoff-dir" -C "$other_repo")" == "$fixture/state/agent-handoffs/other-repo/repo" ]] \
  && ok 'agent-handoff-dir: 別のリポジトリの同じ名前の worktree は、別の場所になる' \
  || ng "別のリポジトリの同名 worktree の場所が違う: $("$repository_root/.local/bin/agent-handoff-dir" -C "$other_repo")"
git -C "$repo" remote remove origin
worker_ready
if resume --from w1 --cwd "$fixture/home" --handoff "$worker_handoff" '依頼'; then ng 'git でない --cwd を受け付けた'; fi
[[ -z "$(cmds)" ]] && ok 'resume-worker: --cwd が git の worktree でなければ拒否' || ng "git でない --cwd の扱いが違う: $(cmds)"
worker_ready
if resume --from w1 --cwd "$repo" --handoff "$worker_handoff"; then ng '依頼文なしで起動した'; fi
[[ -z "$(cmds)" ]] && ok 'resume-worker: 依頼文がなければ拒否' || ng "依頼文なしの扱いが違う: $(cmds)"
echo admin >"$HC_CLAUDE_ROLE_FILE"
worker_ready
if resume --from w1 --cwd "$repo" --handoff "$worker_handoff" '依頼'; then ng 'admin でワーカーを起動した'; fi
[[ -z "$(cmds)" ]] && ok 'resume-worker: dev ディストリ以外では起動しない' || ng "admin での resume-worker が違う: $(cmds)"
echo dev >"$HC_CLAUDE_ROLE_FILE"
rm -f "$fixture/live/"* "$fixture/labels/"*

# capacity: 偽の /proc（HC_SUPERVISOR_PROC_DIR）と CPU 数（HC_SUPERVISOR_NPROC）と hc ls --json で、各制約が効く場合を確かめる。
proc="$fixture/proc"
# set_proc <MemTotal kB> <MemAvailable kB> <load1> [<PSI some avg10>]（PSI を省くとファイルを置かない）
set_proc() {
  rm -rf "$proc"
  mkdir -p "$proc/pressure"
  printf 'MemTotal:       %s kB\nMemFree:          100000 kB\nMemAvailable:   %s kB\n' "$1" "$2" >"$proc/meminfo"
  printf '%s 1.00 1.00 2/300 12345\n' "$3" >"$proc/loadavg"
  [[ -z "${4:-}" ]] || printf 'some avg10=%s avg60=0.00 avg300=0.00 total=1\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=1\n' "$4" >"$proc/pressure/memory"
}
# set_workers <role=worker の数>（ほかに監督役と、終了済みのワーカーを 1 つずつ置く。どちらも数えない）
set_workers() {
  python3 -c '
import json, sys
n = int(sys.argv[1])
items = [{"address": f"t{i + 10}", "state": "live", "labels": {"role": "worker"}} for i in range(n)]
items += [{"address": "t1", "state": "live", "labels": {"role": "supervisor"}},
          {"address": "t2", "state": "finished", "labels": {"role": "worker"}},
          {"address": "t3", "state": "live"}]
print(json.dumps(items))' "$1" >"$fixture/ls.json"
}
cap() { HC_SUPERVISOR_PROC_DIR="$proc" HC_SUPERVISOR_NPROC="${NPROC:-20}" "$launcher" capacity --json "$@" 2>"$fixture/err"; }
# cap_value <JSON> <python の式（d が JSON）>
# （式がタプルなら値を空白区切りで出す）
cap_value() { python3 -c 'import json, sys; d = json.loads(sys.argv[1]); v = eval(sys.argv[2]); print(*(v if isinstance(v, tuple) else (v,)))' "$1" "$2"; }
check_cap() {
  local label="$1" json="$2" slots="$3" limit="$4"
  if [[ "$(cap_value "$json" 'd["slots"]')" == "$slots" && "$(cap_value "$json" 'd["limit_by"]')" == "$limit" ]]; then
    ok "capacity: $label（slots=$slots、limit_by=$limit）"
  else
    ng "capacity: $label が違う（期待 slots=$slots limit_by=$limit）: $json / $(<"$fixture/err")"
  fi
}

# 10GiB の VM: 予約は max(1536MiB, 15% = 1536MiB)。MemAvailable 4GiB → (4096 − 1536) / 1536 = 1。
set_proc 10485760 4194304 2.00 0.50
set_workers 2
reset
json="$(cap)"
check_cap 'メモリが効く' "$json" 1 memory
[[ "$(cap_value "$json" 'd["constraints"]["cpu"]["slots"], d["constraints"]["max_workers"]["slots"], d["constraints"]["memory_pressure"]["slots"]')" == '14 6 None' ]] \
  && ok 'capacity: cpu = floor((20 × 0.8 − 2.0) / 1.0)、上限 = 8 − 動いている role=worker（監督役・終了済みは数えない）、PSI は閾値以下なら制約なし' \
  || ng "capacity の各制約の値が違う: $json"
[[ "$(cmds)" == 'ls ' ]] && ok 'capacity: hc は ls だけを呼ぶ（読み取りだけ）' || ng "capacity が hc を操作した: $(cmds)"
json="$(HC_SUPERVISOR_WORKER_MEM_MB=1024 cap)"
check_cap '1 ワーカーのメモリを HC_SUPERVISOR_WORKER_MEM_MB で変えられる' "$json" 2 memory
json="$(HC_SUPERVISOR_MEM_RESERVE_MB=512 HC_SUPERVISOR_MEM_RESERVE_PCT=5 cap)"
check_cap '予約を HC_SUPERVISOR_MEM_RESERVE_MB・_PCT で変えられる（(4096 − 512) / 1536）' "$json" 2 memory
json="$(HC_SUPERVISOR_WORKER_MEM_MB=abc cap)"
[[ "$(cap_value "$json" 'd["slots"], len(d["notes"])')" == '1 1' ]] \
  && ok 'capacity: 使えない環境変数の値は既定値にして注意を出す' || ng "不正な環境変数の扱いが違う: $json"

set_proc 10485760 1048576 2.00
json="$(cap)"
check_cap 'MemAvailable が予約より少なければ負ではなく 0' "$json" 0 memory

# 9GiB 空き → メモリ 5。nproc 4 × 0.8 − load1 1.2 = 2。
set_proc 10485760 9437184 1.20 0.00
json="$(NPROC=4 cap)"
check_cap 'CPU が効く' "$json" 2 cpu
json="$(NPROC=4 HC_SUPERVISOR_WORKER_CPU=0.5 HC_SUPERVISOR_CPU_TARGET=1.0 cap)"
check_cap 'CPU の見積もりを HC_SUPERVISOR_WORKER_CPU・_CPU_TARGET で変えられる（(4 − 1.2) / 0.5。同じ値の制約は limit_by に並べる）' "$json" 5 memory,cpu
set_proc 10485760 9437184 30.00 0.00
json="$(NPROC=4 cap)"
check_cap 'load1 が目標を超えていれば 0' "$json" 0 cpu

set_proc 10485760 9437184 1.00 25.00
json="$(cap)"
check_cap 'メモリの PSI（some avg10）が閾値を超えると 0' "$json" 0 memory_pressure
json="$(HC_SUPERVISOR_PSI_MEM_LIMIT=30 cap)"
check_cap 'PSI の閾値を HC_SUPERVISOR_PSI_MEM_LIMIT で変えられる' "$json" 5 memory
set_proc 10485760 9437184 1.00
json="$(cap)"
[[ "$(cap_value "$json" 'd["slots"], d["constraints"]["memory_pressure"]["slots"], "ignored" in d["constraints"]["memory_pressure"]')" == '5 None True' ]] \
  && ok 'capacity: /proc/pressure/memory が無ければ PSI は無視する' || ng "PSI なしの扱いが違う: $json"

set_proc 104857600 104857600 1.00 0.00
set_workers 7
json="$(cap)"
check_cap '上限（既定 8）から動いているワーカー数を引いた値が効く' "$json" 1 max_workers
json="$(HC_SUPERVISOR_MAX_WORKERS=4 cap)"
check_cap '上限を超えて動いていても負ではなく 0、上限は HC_SUPERVISOR_MAX_WORKERS で変えられる' "$json" 0 max_workers

# 値が取れない: /proc が無い・hc ls が失敗する → 安全側の 1、理由を出して終了コード 0。
rm -rf "$proc" "$fixture/ls.json"
if json="$(cap)"; then
  check_cap '値が読めなければ安全側の値で止まらない' "$json" 1 'memory,cpu,max_workers'
  [[ "$(cap_value "$json" '",".join(d["unknown"]), all("error" in d["constraints"][k] for k in d["unknown"])')" == 'memory,cpu,max_workers True' ]] \
    && ok 'capacity: 読めなかった制約と理由を出す' || ng "読めない制約の表示が違う: $json"
else
  ng "capacity が値を読めずに失敗した: $(<"$fixture/err")"
fi
json="$(HC_SUPERVISOR_FALLBACK_SLOTS=0 cap)"
check_cap '安全側の値は HC_SUPERVISOR_FALLBACK_SLOTS で変えられる' "$json" 0 'memory,cpu,max_workers'
echo '{"error":{"kind":"unavailable"}}' >"$fixture/ls.json"
set_proc 104857600 104857600 1.00
json="$(cap)"
check_cap 'hc ls --json の形が想定と違えば上限を安全側の値にする' "$json" 1 max_workers

set_proc 10485760 4194304 2.00 0.50
set_workers 2
echo admin >"$HC_CLAUDE_ROLE_FILE"
out="$(HC_SUPERVISOR_PROC_DIR="$proc" HC_SUPERVISOR_NPROC=20 "$launcher" capacity 2>&1)" \
  && [[ "$out" == 'slots: 1（limit_by: memory）'* && "$out" == *'memory: 1（MemAvailable 4.0GiB − 予約 1.5GiB'* && "$out" == *'max_workers: 6（上限 8 − 動いているワーカー 2）'* ]] \
  && ok 'capacity: --json なしでは slots・limit_by と根拠を 1 行ずつ出す（admin でも使える）' || ng "capacity の表示が違う: $out"
echo dev >"$HC_CLAUDE_ROLE_FILE"
if "$launcher" capacity --bogus >/dev/null 2>&1; then ng 'capacity の不明な引数を受け付けた'; else ok 'capacity: 不明な引数は拒否'; fi
rm -f "$fixture/ls.json"

if "$launcher" --cwd "$fixture/missing" >/dev/null 2>&1; then ng '存在しない --cwd を受け付けた'; else ok '存在しない --cwd は拒否'; fi
if "$launcher" bogus >/dev/null 2>&1; then ng '不明なサブコマンドを受け付けた'; else ok '不明なサブコマンドは拒否'; fi

exit "$failures"
