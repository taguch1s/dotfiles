# ワーカーの Unit 実装をサブエージェントへ渡す試行と、その比べ方

Issue #35。ユーザーの発言（2026-12-05）: 「53, 35 ha sekkei kara susumetekudasai」。設計は #35 の設計 Sub-issue にある。

この文書は、試行のやり方と、今の形（ワーカーの本体が Unit を実装する）との比べ方を、試行の数字が出る前に決めたものです（2026-12-05）。起動時には読みません。採るか採らないかの条件は書きません。結論（やる / やらない / 条件付き）は、試行の後に生の数字から出し、#35 に書きます。

## 試行のやり方

- 始め方: 監督役が、ワーカーへの依頼文に次の 1 行を行頭から書く（字下げしない、バッククォートで囲まない、最後の行にしない。`Issue:` の行のすぐ後に置く）。

  ```
  unit-subagent: on
  ```

- 何が変わるか: そのワーカーだけ、`issue-development-workflow` が `unit-delegation.md` を読み、Unit の実装と検証を実装サブエージェント（opus）へ渡す。本体は Issue・設計・進捗・Review の依頼と Judge・commit 以降を持つ。手順は `.agents/skills/issue-development-workflow/unit-delegation.md`。
- 変わらないもの: 行の無いワーカー、監督役、対話のセッション、Codex。監督役・ワーカーのプロンプトは変えない。
- 再開: ワーカーは handoff に行を書く。監督役は【再開】の依頼文にも行を入れる。入れ忘れても、本体が Unit 委譲の依頼を出せば記録で見分けられる（下の「どのセッションが試行か」）。
- effort の試行（Issue #53）とは別の項目で記録する。両方を同じワーカーに入れてもよいが、そのワーカーは下の比べ方で「両方」として別に並べる。
- 試行の Issue: 監督役が選ぶ。Full か Compact の経路で、Unit が 2 つ以上ある Issue を選ぶ（Unit が 1 つでは、渡す形と渡さない形の差が出にくい）。

## 比べ方（試行の前に決めた）

### 出すコマンド

```
claude-token-metrics rescan --since <基準の始まり>
claude-token-metrics report --by task --role worker --since <基準の始まり> --json
claude-token-metrics report --by task --role worker --since <基準の始まり> --weights cache_read=0.025 --json
```

- `<基準の始まり>` は、最初の試行のセッションが始まった日の 7 日前（UTC の日付）。
- `rescan` は、試行より前の記録に `unit_subagent`・`call_order` などの項目を入れるため（記録は追記で、古い行は残る）。transcript が消えたセッションは項目が入らず、`unit_sessions` は 0 になる。
- 表で見るときは `--json` を外す。列の定義は `docs/claude-token-metrics.md` の「`report --by task`」。
- 3 行目は料金表の重み（Fable 5.2 の cache 読み込み 0.025。Issue #87 と同じ）で出し直す物。どちらの行も、試行と基準に同じ重みを使う（`main_cost`・`side_cost`・`sub_cost` は記録のトークン数から計算し直す）。

### どのセッションが試行か

- 記録の `unit_subagent` が `request`（依頼文に行がある）か `agent`（依頼文に無いが、本体が Unit 委譲の依頼を出した）のセッション。
- Issue（`report --by task` の 1 行）ごとに分ける:
  - 試行: `unit_sessions` がセッションの数と同じ。
  - 混ざった: `unit_sessions` が 1 以上でセッションの数より少ない（再開で行が落ち、Unit 委譲の依頼も出さなかったセッションがあるなど）。どちらの群にも入れず、別に並べる。
  - 基準の候補: `unit_sessions` が 0。
- 限界: 依頼文に行があっても Agent を一度も呼ばなかったセッションは `request`、行が handoff だけにあって Agent を呼ばなかったセッションは null になる。後者は「混ざった」に入り、試行の数を減らす。

### 基準にする Issue

- `<基準の始まり>` から最初の試行のセッションの前までに始まった、hc のワーカーのタスク（`<repo>#<番号>` の行）で、`unit_sessions` が 0、本体のモデル（`models`）が試行と同じ物。
- 基準のワーカーが Review などで Agent を使った分（`subagent_cost_share`）は、そのまま並べ、除かない。
- effort（#53）が試行と基準の両方で記録されていれば、同じ effort の物に限る。片方でも記録が無ければ絞らず、報告に「effort 不明」と書く。
- 基準を指定し直したときは、報告にその理由を書く。

### Issue ごとに比べる物（生の数字を先に）

| 項目 | 出どころ |
|---|---|
| 費用（本体・サブエージェント別と合計） | `main_cost`・`side_cost`・`sub_cost`、`weighted_cost` |
| 要求の数（本体・サブエージェント別） | `main_req`・`sub_req` |
| 本体の文脈の最大 | `context_max` |
| 引き継ぎ（作り直しから再開したセッション）の数 | `resumed`、`sessions` |
| Unit の差し戻し | `unit_retry`（`unlinked` が 0 でなければ少なめ） |
| 完了（main にマージされたか） | 手で埋める（`git log` か `gh`） |
| 監督役が【完了】の後に返した回数 | 手で埋める（監督役の board.md と判断の記録） |
| Issue の大きさ（Unit の数、diff の行数） | 手で埋める（handoff の Unit の表、merge commit の `git show --stat`） |

### #35 に書く形

1. 試行・基準・混ざった・両方（effort と Unit 委譲の両方を入れた物）の順に、Issue ごとの生の数字の表（2 通りの重みで）。
2. 手で埋めた項目。
3. 読み方（Issue の大きさの違いを含めて）。
4. 結論（やる / やらない / 条件付き）と理由。

### 限界（数字を読む前に分かっている物）

- 試行は数件で、Issue の中身・大きさも違う。数字は傾向を見る材料にとどまる。
- 基準の期間には、ほかの変更（#31・#32・#53 など）も入る。
- 本体は commit の前に diff を読むので、本体の文脈の削減は diff の分だけ小さくなる。
- 試行の間にプロンプトや skill が変わると、基準と比べられなくなる。そのときは報告に書く。
- 過去の記録を基準に使うときに戻らない物は、[claude-token-metrics.md の「過去の記録を基準に使うときの限界」](claude-token-metrics.md#過去の記録を基準に使うときの限界)にある。報告にはこの限界を書く。
