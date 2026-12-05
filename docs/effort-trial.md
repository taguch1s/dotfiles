# ワーカーの effort を変える試行と、その比べ方

Issue #53 の手順書です（設計は #91）。ユーザーの発言（2026-12-05）: 「53, 35 ha sekkei kara susumetekudasai」。#53 の問い: ワーカーの effort（今は medium に固定）を変えた方が、Issue 1 件あたりの費用と仕上がりがよくなるか。

この文書は、試行のやり方と比べ方を、試行の数字が出る前に決めたものです（2026-12-05）。起動時には読みません。採るか採らないかの条件（どれだけ差があれば effort を変えるか）は書きません。結論は試行の後に、下の生の数字から出します。

## 試行のやり方

- 始め方: 監督役が、ふだんの Issue のワーカーを、effort を指定して起動する。テンプレートは使わず、`hc run` の `--` の後に `hc-claude worker` を書き、ラベル `effort=<値>` を付ける。依頼文の先頭は、テンプレート `claude-worker` の本文と同じ一文にする（テンプレートを使わないと、この一文が入らないため）。

  ```
  hc run --bg --timeout 60 --outlive-parent --label role=worker --label model=opus --label effort=high --label route=Full --name <名前> --cwd <worktree> -- hc-claude worker --model opus --effort high 'システムプロンプトのワーカーの役割で、次の依頼を進めてください。

  <依頼文>'
  ```

- 選べる値: `low` `medium` `high` `xhigh` `max`（`claude --effort` が受け付けるもの全部。Claude Code 2.1.337 の `claude --help`）。モデル（`--model opus|sonnet`）・経路（`route`）の組み合わせも狭めない。ラベル `effort` と `--effort` の値は同じにする（記録はラベルと transcript の両方に残り、食い違えば下の表で分かる）。
- 引き継ぎ: `hc-supervisor resume-worker` は前のワーカーのラベル `effort` を引き継ぎ、同じ形（`hc-claude worker --model <model> --effort <effort>`）で起動する。途中で effort を変えない（変えるとその Issue は「混ざった」扱いになり、組に入らない）。
- 変わらないもの: `--effort` を付けない起動（テンプレート `claude-worker` / `claude-worker-sonnet`、`hc-claude worker`）は medium のまま。監督役は high のまま。監督役・ワーカーのプロンプトに試行の決まりは足さない。
- どの Issue を試行にするか、いくつ試すかは、監督役がユーザーと決める（この文書では決めない）。どれを選んでも、比べ方は下のとおり。

## 比べ方（試行の前に決めた）

### 出すコマンド

```
claude-token-metrics report --by effort --since <試行を始めた日>
claude-token-metrics report --by effort --since <試行を始めた日> --weights cache_read=0.025
claude-token-metrics report --by effort --since <試行を始めた日> --label route --label <委譲のやり方のラベル>
claude-token-metrics report --by effort --since <試行を始めた日> --json
```

- 1 行目が基本。2 行目は、料金表の重み（Fable 5.2 の cache 読み込み 0.025。Issue #87 の「測った事実」と同じ）で出し直す物。どの行・どの組にも同じ重みを使う（記録の時の重みではなく、トークンの合計に 1 組の重みを掛けて出し直す）。
- 3 行目は、#35（Unit の委譲の試行）と同じ期間に動かしたときに使う。#35 が委譲のやり方を hc のラベルで付ければ、組が effort・モデル・route・委譲のやり方で分かれ、効果をどちらの試行のものか別々に見られる。ラベル以外の印になったときは、#35 の側で記録に足す。
- `--since` はセッションの開始（UTC）の日。試行の前の記録（すべて medium）は、試行より前の時期の仕事と比べることになるので、基準は同じ期間から取る（下）。

### 何を比べるか（Issue 1 件ごと）

`report --by effort` の「Issue ごと」の表に出る物:

| 列 | 中身 |
|---|---|
| `effort` | その Issue のワーカーのセッションの effort（transcript から。本体のリクエストで最も多い値） |
| `models`、`route` など | 使ったモデル、hc のラベル（既定は `route`。`--label` で足す） |
| `sess`、`resumed` | ワーカーのセッション数、そのうち引き継ぎで起動し直した数 |
| `req` | リクエスト数（本体・sidechain・サブエージェントの合計） |
| `cost` | 上の 1 組の重みで出し直した重み付きコスト |
| `output`、`thinking` | 出力トークンと、そのうち thinking の量 |
| `subagent` | サブエージェントのコストの割合 |
| `other_sess` | 同じ Issue のブランチで、ワーカー以外（手で開いたセッションなど）が動いた数。その分は数字に入れない |

表に出ない物は、ボードと PR から手で数える（#33 と同じ）:

- 完了したか: 監督役のボードの「完了」に入ったか、main に入ったか（PR があればマージされたか）。
- 差し戻しの回数: ボードの「完了」の行の `差し戻し <回数>`。

### どの組を比べるか

- 試行の組: その Issue のワーカーのセッションが、すべて同じ medium 以外の effort の Issue。
- 基準の組: 同じ `--since` の期間に動いた、ワーカーのセッションがすべて medium で、モデルと route（`--label` を足したらその値も）が同じ Issue のすべて。手で選ばない。表の「組ごと」の行がそれぞれの組になる。
- 組に入れない物: effort が混ざった Issue（表の task に `*`）と、effort が分からない Issue（記録に `effort` の無い古い記録だけの Issue。transcript が残っていれば `claude-token-metrics rescan --since <日>` で集計し直すと入る）。行には出るので、報告に数と理由を書く。
- Issue の行だけを使う: ブランチが `feature/issue-<n>-…` などの Issue の形でない作業は、表に出ない。

### 報告の順番

1. 生の数字: 「Issue ごと」の表を全部（組に入れなかった行も）。完了と差し戻しの回数を Issue ごとに並べる。
2. 組ごとの数字: Issue 数、Issue 1 件あたりの平均と中央値（`cost`・`req`・`output`・`thinking`・`sess`・`resumed`）。合計は `--json` の `sum`。
3. 読み方: 1・2 を見て、その後に書く。採るか採らないかは、ユーザーが生の数字を見て決める。

### 限界（数字を読む前に分かっている物）

- 件数が少なく、Issue ごとに仕事の中身が違う。差は傾向として見る。
- effort は Claude Code の公開されていない項目（`assistant` 行の `effort`、無ければ `api-request` 行の `output_config.effort`）から取る。版で消えると、セッションの記録の `effort.missing` が増え、`value` が null になる（`versions` で版が分かる）。
- 完了と差し戻しは手で数える。
- 試行の間にプロンプト・設定・Claude Code の版が変わると、基準と比べにくくなる。そのときは報告に書く。
- 過去の記録を基準に使うときに戻らない物は、[claude-token-metrics.md の「過去の記録を基準に使うときの限界」](claude-token-metrics.md#過去の記録を基準に使うときの限界)にある。報告にはこの限界を書く。
