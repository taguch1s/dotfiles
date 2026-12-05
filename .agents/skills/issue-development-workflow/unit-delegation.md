# Unit 委譲（試行。Issue #35）

Unit の実装と検証をサブエージェントへ渡し、本体は Issue・設計・進捗・Review の依頼と Judge・commit 以降を持つ形を試すための手順。比べ方は `docs/unit-delegation-trial.md`（dotfiles リポジトリ）。

## 使う条件

- 依頼文に、行頭から書いた `unit-subagent: on` の 1 行があり、Claude Code の Agent ツールが使えるときだけ使う。どちらかが欠けたら使わず、`SKILL.md` の通常の手順で進める。
- Codex では、行があっても使わない（通常の手順で進める）。
- handoff を書くときは `unit-subagent: on` の行を入れる。再開した本体は、依頼文か handoff のどちらかに行があれば続ける。

## 役割

- 本体: Issue、設計（`$issue-design-cycle` を含む）、Unit の分け方、進捗と handoff、Review の依頼と Judge、commit・push・マージ・PR、報告、監督役・ユーザーへの相談。
- 実装サブエージェント（`model: "opus"`）: 1 回に 1 Unit。`$issue-tdd-implement` の Red → Green → Refactor と focused check。commit・push・Issue / PR の更新・`hc send`・Agent 呼び出しはしない。仕様の疑問は推測せず `questions:` で返す（本体が判断するか相談する）。

## 不変条件（同じファイルの並行編集をしない）

- 実装サブエージェントは同時に 1 本だけ。返るまで次を出さず、その間、本体は worktree のファイルを編集しない（読むのはよい）。`isolation: "worktree"` は使わない。
- 依頼の前と後に、本体が `git status --short` と `git diff --stat` を取り、増えた変更が `files:` の中だけか確かめる。外の変更があれば同じ Unit を差し戻す（本体が直さない）。編集して元に戻した変更と worktree の外への書き込みはこの確認で見えないので、`rules:` で禁じる。
- 読み取りだけのサブエージェント（Explore、web-fetch、Review）は並べてよい。

## 依頼の形（英語、key: value。最初の 3 行は計測が読むので、行頭から書き、変えない）

```
unit-subagent: on
unit: <Unit ID>
attempt: <n>
issue: <Issue URL>
design: <accepted design URL or path>
goal: <one line>
done: <observable condition>
scope: <what to change>
non-scope: <what not to change>
files: <paths allowed to edit, comma-separated>
checks: <focused check commands>
previous: <path to previous summary and findings | none>
rules: edit only files, never outside the worktree, do not edit then revert; no commit, push, Issue/PR update, hc send, Agent; absolute paths only, no cd, no shell variables, no $(...), no for/xargs, no heredocs, no python3 -c, no sed -i; read files with the Read tool and edit with Edit/Write; long output to <scratchpad>/<name>.log and read only what you need; ask via questions instead of guessing
return (at most 15 lines): status: done|blocked; changed: <files>; checks: <command pass|fail>; notes: <=3 lines; questions: <none|list>
```

- 同じ Unit をやり直すときは、同じ `unit:` で `attempt:` を 1 つ増やし、新しいサブエージェントに出す。前の要約と finding はファイルに書いて `previous:` に path を書く。
- Review・調査の依頼には最初の 3 行を入れない。

## Review と Judge

- Review は実装サブエージェントとは別の新しいサブエージェント（`$adversarial-review`）に、Goal / Done、Unit の範囲、diff、実行したコマンドと結果だけを渡す。実装サブエージェントの会話や理由づけは渡さない。
- Judge・Unit の受け入れ・commit は本体が `SKILL.md` の分類で行う。Blocking は同じ Unit の次の attempt として差し戻す。3 attempt で収束しなければ `SKILL.md` と同じく止める。
- その他（Review の回数、handoff、delivery）は `SKILL.md` のまま。
