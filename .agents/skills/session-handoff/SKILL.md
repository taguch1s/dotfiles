---
name: session-handoff
description: 作業状態を Git 管理外のhandoffへ圧縮し、別セッションが会話履歴なしで安全に再開できる状態を残す。
---

# Session Handoff

handoff は要求・設計の正本ではない。親 Issue、Accepted design artifact、PR、Git diff、remote state を優先し、矛盾は `Open questions / blockers` に記録する。

## 100,000 input-token 運用閾値（Codex）

この節の閾値は Codex（Herdr status の `input_tokens`）向けである。Claude Code では、閾値・上限・超過時の分岐は `CLAUDE.md` の「セッションの引き継ぎ」（`claude-context-guard` hook）に従い、この節の 100k は使わない。

これはプラットフォームの自動 compact 閾値を変更する設定ではない。Herdr status が報告する最新の `input_tokens` に基づく安全な handoff 規約である。

- Unit 完了の直前、長時間の test / build / 調査 / 外部操作の直前、commit・push・PR 操作の直前に最新値を確認する。
- `input_tokens >= 100_000` のとき handoff を開始する。値が取れない、欠けている、数値でないときは閾値未満として扱い、推測で handoff や session 切替を行わない。
- 到達後は新しい作業 Unit を始めない。進行中の atomic operation は安全に完結させ、完結できなければ実行状態、結果、次の安全な action を handoff に記録する。
- handoff 保存は tab / pane 作成・終了や session 切替を許可しない。fresh continuation は対象 task についてユーザーが明示許可した場合だけ、repository の Herdr 規約に従って起動・照合する。

開始時に `AGENTS.md`、対象 Issue / PR、既存 handoff を読み、次を再取得する。

```bash
pwd
git status -sb
git worktree list
git branch --show-current
git diff --stat
```

保存先は `agent-handoff-dir --create` が出す directory（`${XDG_STATE_HOME:-$HOME/.local/state}/agent-handoffs/<repo 名>/<worktree の directory 名>`、どの repository の外）配下の `<task-slug>.md` とする。worktree 隔離の sandbox では `.git` 配下に書けないため、`git rev-parse --git-path codex-handoffs` には新しく書かない（移行前の handoff は読むだけ。`agent-handoff-dir --legacy` がその場所を出す）。tracked `docs/` や session ごとの新規ファイルは使わず、1 file 50 KiB 未満を目安に同じ handoff を更新する。

## workflow-progress/v1

Issue 起点の作業では、同じ handoff に `workflow-progress/v1` の JSON block をちょうど一つ置く。これは handoff を正本へ昇格させず、現在の Unit、local review evidence、次の安全な action、remote sync の pending を再開時に判別できるようにする進捗証跡である。

````markdown
<!-- workflow-progress/v1:start -->
```json
{
  "version": "workflow-progress/v1",
  "issue": {"repository": "OWNER/REPO", "number": 123, "url": "https://github.com/OWNER/REPO/issues/123"},
  "git": {"branch": "feature/issue-123-example", "head": "<40-lowercase-hex-sha>"},
  "current_unit": {"id": "U1", "status": "in_progress", "next_action": "…"},
  "units": [{"id": "U1", "status": "in_progress", "required_for_delivery": true, "review": {"kind": "light", "outcome": "pending", "independence": "fresh", "degraded_reason": null, "reviewed_head": null, "evidence": []}}],
  "final_review": {"kind": "full", "outcome": "pending", "independence": "fresh", "reviewed_head": null, "evidence": []},
  "remote_sync": {"status": "pending", "pending_actions": ["…"]},
  "delivery": {"intent": "none", "state": "not_requested", "pr_url": null, "read_back_evidence": [], "pause_reason": null},
  "continuation": "manual"
}
```
<!-- workflow-progress/v1:end -->
````

Required invariants are a nonempty unique `units` array; exactly one Unit whose `id` equals `current_unit.id` and whose status equals `current_unit.status`; and at least one Unit with `required_for_delivery=true`. `status` is `planned|in_progress|blocked|accepted`; review `outcome` is `pass|fail|pending`; `independence` is `fresh|degraded`; `remote_sync.status` is `pending|posted|not_applicable`; `delivery.intent` is `none|commit|pr` with `delivery.state` in `not_requested|in_progress|pr_read_back_pass|blocked|paused`; and `continuation` is `manual|auto`. A degraded review records a nonblank `degraded_reason`.

Each passing required Unit review has `kind=light`, `outcome=pass`, `reviewed_head` equal to the reviewed Git HEAD, and exactly one evidence item. Each passing final review has `kind=full`, `outcome=pass`, `independence=fresh`, `reviewed_head` equal to delivery HEAD, and exactly one evidence item. Evidence is a same-handoff locator, not a URL or arbitrary file path:

For `delivery.intent=pr`, pre-PR `state=in_progress` is valid so the local review gate can run before creation. Terminal states are exactly `pr_read_back_pass|blocked|paused`, and every terminal state requires an empty `current_unit.next_action`. Only `pr_read_back_pass` requires a nonempty `pr_url` and exactly one `read_back_evidence` item resolving to a same-handoff `kind=delivery` marker immediately followed by `### PR read-back evidence: …`; `paused` requires `pause_reason=user_instruction`. These delivery fields record evidence and do not authorize a new review, pane, tab, or agent.

`continuation=manual` is the default except PR delivery: `delivery.intent=pr` records `continuation=auto`, and the validator rejects another value. At the context threshold (Codex: `input_tokens >= 100_000`; Claude Code: `CLAUDE.md` "セッションの引き継ぎ"), start no new Unit; finish only the current atomic operation and update this handoff. Auto-continuation is permitted only for PR delivery with `continuation=auto` and no external manual/human gate, unresolved specification decision, or safety blocker. It never grants DB, Scheduler, Cloud Run, Bluesky, Issue/PR merge, or other external authority. Run the existing Herdr preflight, then invoke only `env -u HERDR_CODEX_ORCHESTRATED herdr-codex-orchestrate --new-top-level --cwd <worktree> <handoff prompt>`; retain all other required Herdr context. Read back the new tab and main `agent_session.value`, confirm it is nonempty and differs from the old session, and only then may the parent conditionally reclaim the old tab. Never mark an intermediate state `done`: retain it until PR URL/read-back evidence or actual blocker evidence is recorded. If the user prohibits pane/tab/agent creation, record the handoff and wait rather than invoke continuation.

````markdown
<!-- workflow-review-section/v1 id="workflow-review-unit-U1" unit="U1" kind="light" reviewed_head="<40-lowercase-hex-sha>" -->
### Review evidence: Unit U1

<!-- workflow-review-section/v1 id="workflow-review-final" kind="full" reviewed_head="<40-lowercase-hex-sha>" -->
### Review evidence: Final delivery
````

The Unit evidence item is `{"locator":"workflow-review-unit-U1","summary":"…"}`; its unique marker must name that Unit, `kind=light`, matching head, and be immediately followed by `### Review evidence: Unit U1`. The final item uses only `workflow-review-final`, with no `unit`, `kind=full`, matching head, and immediately followed by `### Review evidence: Final delivery`. Invalid, duplicated, unrelated, wrong-kind, wrong-Unit, or wrong-head locators are not review evidence.

Update this one handoff at session start, after every Unit commit/review, before long-running work, and before push/PR. Keep `remote_sync.status=pending` with an explicit next action until an authorized post-push Issue/PR marker and concise summary have been posted; remote sync never becomes a local-gate prerequisite.

```markdown
# Handoff: <task title>

- Repository / worktree:
- Branch:
- Parent Issue / design artifact / PR:

## Goal / Done / Non-goals
## Canonical references
## Completed units / commits / checks
## Confirmed decisions / rejected proposals
## Worktree / branch / current diff
## Current unit and exact next action
## Open questions / blockers / residual risks
## Next-session prompt
```

## Style

The handoff is read by agents, not people, so write it to save tokens (dotfiles `AGENTS.md`「エージェント間の文書」, Issue #83):

- English. Quote the user's words verbatim in the original language.
- One `key: value` line per fact under the fixed headings above. No preamble, politeness, restated reasons, or closing summary.
- Point, don't copy: cite Issue/PR URLs, file paths, commit SHAs, decision IDs, and log paths instead of pasting their text. When updating, replace stale lines with the current state instead of appending history.
- Keep a reader able to act after one read: no invented abbreviations or symbols.

## 権限と制約の書き方

handoff は commit・merge・push・PR などの可否を決める正本ではない。可否はリポジトリの `AGENTS.md`（と、その回のユーザーの明示指示）で決まる。

- 恒久的な可否（例: 「main へマージしてよい」）をユーザーから聞いたら、handoff だけに書かず、先にリポジトリの `AGENTS.md` へ保存する。handoff には「`AGENTS.md` の『commit と main への反映』に従う」と参照だけを書く。
- 制約（「commit しない」「merge しない」など）を handoff に書くときは、出典（ユーザーの発言、日付、範囲）と解除条件を必ず添える。出典のない制約を書かない。エージェントの推測や慎重さから来る方針は、制約ではなく `Open questions` に「確認事項」として書く。
- `Next-session prompt` に停止条件を書く場合も同じ。出典のない「commit はまだしない」のような禁止を prompt に入れない。
- 再開時は、handoff の制約とリポジトリの `AGENTS.md` を突き合わせる。食い違えば `AGENTS.md` を優先し、handoff を直す。

生ログ、長い diff、secret、token、個人情報は残さない。次セッション用 prompt には絶対 worktree path、handoff path、親 Issue / PR、最初に読む正本、最初の状態確認 command、現在 Unit の exact next action、停止条件を含める。保存後に path、Issue / PR、branch、commit、check 結果を実データと照合する。
