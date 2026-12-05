# dotfiles リポジトリの作業規約

このファイルは、このリポジトリで作業するエージェント（Claude Code、Codex）向けの正本です。`.claude/CLAUDE.md` と `.codex/AGENTS.md` は全リポジトリ共通の規約として `~` に配置するもので、このリポジトリ固有の規約はここに書きます。

## commit と main への反映

- 個人用のリポジトリです。`make check`（`.bin/check-dotfiles.sh`）が通った変更は、ユーザーに確認せずに commit し、main へマージして `origin` へ push してよい。PR は不要です（作りたい場合だけ作る）。
- main へのマージは、main を checkout している worktree（`/home/issei/dotfiles-main`）で fast-forward または merge commit で行う。force push はしない。
- `make check` が通らない、他の task の変更が混ざっている、実機確認が必要な変更でユーザーが「確認してから」と言った、のいずれかに当たる場合は、マージせずに止めて報告する。
- その回の依頼で「commit しない」「マージしない」と明示された場合は、その依頼の範囲ではそれに従う。handoff に残すときは、誰がいつ言った制約か、いつ解除されるかを書く。

## エージェント間の文書

- 人が読まない文書（監督役・ワーカーの引き継ぎ書、ワーカーへの依頼文、相談・報告）は、トークンを節約する形式で書く: 要る行だけ読む、写さず path・URL・ID で指す、決まった見出しと「key: value」の 1 行、前置き・言い換えなし、英語（ユーザーの発言の引用は原文）、独自の略語は作らない。人も読む物（board.md、decisions.md、GitHub の Issue・PR・コメント、ユーザーへの返事・【確認】）は日本語のまま（ユーザー、2026-12-03。Issue #83）。
- 例外として、ワーカーの完了・中断の報告の `result:` の行は日本語で書く。監督役がその文を言い直さず、そのままユーザーに引用するため（Issue #88 作業 1。ユーザーが実装を選んだ、2026-12-05）。

## 監督役・ワーカーのプロンプトの決まり

- `.config/herdr-core/claude/supervisor-prompt.md`・`worker-prompt.md` の決まりを足す・外すときは、`docs/prompt-rules.md` の台帳と手順に従う（`make check` が台帳の直し忘れを止める。Issue #88 作業 5）。

## handoff

- handoff は作業状態の記録であり、規約の正本ではない。commit・マージ・push の可否は、handoff の記述ではなくこのファイルで判断する。
