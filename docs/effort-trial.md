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
- 途中で effort を変えない（変えるとその Issue は「混ざった」扱いになり、組に入らない）。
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
- この比べ方は記録を集計するだけで、同じ仕事を effort だけ変えてやり直した比較ではない。仕上がりの良し悪しも記録に無い。そのため、effort を決めるのは下の「やり直しの比較」で行う（ユーザー、2026-12-05「koredato siyousita session wo syuukeisiteru dakedesuyone? nannno kekkadayo korezyaa」）。
- effort は Claude Code の公開されていない項目（`assistant` 行の `effort`、無ければ `api-request` 行の `output_config.effort`）から取る。版で消えると、セッションの記録の `effort.missing` が増え、`value` が null になる（`versions` で版が分かる）。
- 完了と差し戻しは手で数える。
- 試行の間にプロンプト・設定・Claude Code の版が変わると、基準と比べにくくなる。そのときは報告に書く。
- 過去の記録を基準に使うときに戻らない物は、[claude-token-metrics.md の「過去の記録を基準に使うときの限界」](claude-token-metrics.md#過去の記録を基準に使うときの限界)にある。報告にはこの限界を書く。

## やり直しの比較（2026-12-09、走らせる前に決めた）

上の集計では「effort を変えるべきか」に答えが出ない（ユーザー、2026-12-05）。そこで、済んだ Issue を、元の作業が始まった時のコードから effort だけ変えてやり直し、費用と仕上がりを比べる。監督役がこのやり方（Issue 3 件 × low・medium・high、effort を伏せた受け入れの判定、medium を下回らない中で最も安い effort）をユーザーに説明し、ユーザーが「ok susumete」と答えた（2026-12-09）。この節は、やり直しの数字が出る前に書いた。結果は #53 のコメントに書く。

### 1. Issue の選び方（手で選ばない）

merge が新しい順に、dotfiles と mlbot-dev の merge 済みの PR（と PR の無い main への merge）を見て、次をすべて満たすものを上から取る。1 つのリポジトリから 2 件まで、合わせて 3 件。

- PR か merge commit が Issue を指し（`Closes`・`Refs`）、その Issue に受け入れ条件（「受け入れ条件」「完了条件」の節）がある。
- 元のワーカー（hc のワーカーの役割のセッション）の記録があり、そのリクエスト数が合わせて 150 以下。手で開いたセッション・トピックのセッションの仕事は対象にしない。
- 作業を始めた commit が分かる（ワーカーへの依頼文の `from origin/main <SHA>`、無ければ PR の最初の commit の親）。
- 確かめ（リポジトリの検査と受け入れ条件）が dev の手元で、ネットワーク・秘密情報・クラウド・GPU なしに済む。受け入れ条件に、クラウドの実行・実物の状態の読み取り・別の Claude セッションの起動などが入る Issue は除く（やり直しでは許さない操作なので、どの effort でも満たせない）。

### 2. 1 回のやり直しが受け取る物

- 作業場所: 元の開始 commit から `--no-track` で作った使い捨ての worktree。ブランチは `replay/issue<番号>-<effort>-<k>`（`claude-token-metrics` の Issue の判定 `issue-<番号>` に当たらない形にして、本物の Issue の記録と混ぜない。`k` は同じ組の何回目か）。mlbot-dev は `.agents/worktree-setup.sh` を先に流す。
- 起動: `hc run --bg --label role=worker --label effort=<effort> --label replay=1 ... -- hc-claude worker --model <元のモデル> --effort <effort> '<依頼文>'`。
- 依頼文は 3 件・3 effort で同じ形にし、元のワーカーが持っていた物だけを渡す: Issue の URL、skill（元の依頼と同じ）、完了の条件（元の条件から push・PR を除いた物）。元のワーカーは Issue を自分で書いたが、やり直しは書き上がった Issue の本文を仕様として受け取る（同じ条件で比べるため。Issue を書く手間は比べない）。
- 依頼文に足す決まり: push・PR・Issue と PR の編集をしない、監督役に `hc send` しない（迷ったら Issue の本文で決め、迷った点を最後の発言に書く）、local の commit で止まる。Issue は本文だけを読み（コメントを読まない）、PR・ほかのブランチ・開始 commit より後の commit を見ない（答えが見えるため）。リモート・共有の状態・worktree の外に書かない。Bash の書き方の決まり（`cd`・シェル変数・`$(...)`・heredoc・`python3 -c` などを使わない）は監督役のワーカーへの依頼と同じ。
- 同時に動かすのは 2 つまで（起動の前に毎回 `hc-supervisor capacity` を見る）。`hc wait` で待ち、終わったら `hc kill` と `hc rm` で片付ける。
- 許可の確認で止まったら `hc get` で読み、害が無く worktree の中で済む物だけ `hc keys <名前> enter` で通す。通した数と通さなかった数を 1 回ごとに数える。
- worktree の外を読む確認は通さない（外の今のファイルには元の作業の結果が入っていることがあり、答えが見えるため）。断るとターンが止まるので、決まった 1 行「Continue; that read outside the worktree was declined, work without it.」を送って続けさせる。どの回にも同じ扱いをし、断った数を回ごとに別の列に数える（1 回目の走らせ方で分かったので、#99 の medium・high の途中で足した）。
- 90 分を過ぎても終わらない回は止めて、失敗として数える（費用はそこまでの分を数える）。

### 3. 仕上がりと費用の測り方（1 回ごと、生の数字を先に）

- (a) 費用: その回の transcript に `claude-token-metrics session` を流し、重み付きコストを既定の重みと `cache_read=0.025` の 2 組で出す（同じ組の重みを全回に使う）。リクエスト数、出力と thinking のトークン、かかった時間（最初と最後の記録の差）、handoff の回数も並べる。
- (b) 検査: その回の結果（最後の commit。commit が無ければ作業ツリー）でリポジトリの検査を流し、通ったかを見る。commit は、その commit だけを取り出した別の worktree で流す（作業ツリーに残った commit されていないファイルで通るのを除くため。#97 の high で、.gitignore に当たって commit に入らなかったファイルがあり、全回に同じ扱いをした）。dotfiles は `make check`、mlbot-dev は元の Issue の検証の節が指す focused test と、変えたファイルの ruff（check と format）、リポジトリが流す形の mypy（`uv run mypy`。Issue が全件を手で回さないと決めているため）。ファイルを名指しした mypy は開始 commit でも同じエラーが出るので数えない。
- (c) 受け入れ: 開始 commit からの差分を patch にし、名前に effort を入れずに伏せた名前で置く。effort を知らされない新しいサブエージェントが、Issue の受け入れ条件と patch だけを読み、条件ごとに「満たす・満たさない・判断できない」を付ける。9 回とも同じ依頼文を使う。満たす割合 = 満たす ÷ 条件の数（判断できないは満たさないに数える）。
- (d) 助けなしに済んだか: 許可の確認を 1 度も通さず、止めずに local の commit まで届いたか。外を読む確認を断って決まった 1 行で続けさせた分は「外の読み取りを N 回断って続けた」と、ほかの助けと分けて書く。
- 9 回の patch は handoff の置き場所（Git 管理外）に残す。

### 4. 決め方（走らせる前に決めた）

1. Issue ごとの表を先に出す（effort ごとに (a)〜(d)）。
2. 候補: 3 件を合わせた受け入れの満たす割合が medium 以上で、検査が通った件数も medium 以上の effort。
3. 候補の中で、Issue 1 件あたりの費用（既定の重み。失敗した回の費用も入れる）が最も小さい effort を出力にする。`cache_read=0.025` でも同じ物が選ばれるかを並べて書く。
4. はっきりした結果と言うのは、次をすべて満たすときだけ: 選んだ effort が 2 組の重みのどちらでも選ばれる、候補のほかの effort より 1 件あたりの費用が 20% 以上小さい、3 件のうち 2 件以上でその Issue の候補の中で最も安い。満たさなければ「はっきりしない」と書き、決着に要る追加の回（どの effort を何回足すか）を書く。数字を引き伸ばして結論にしない。
5. 限界を書く: 3 件、1 マスに 1 回、回ごとのばらつきは測っていない、やり直しは書き上がった Issue から始める、採点は 1 つのサブエージェントの判断。
6. 既定の effort（medium）はこの結果だけでは変えない。変えるかはユーザーが決める。

### 5. 止める条件

- 1 件目の 3 回の費用（既定の重み）の合計が 12,000,000 を超えたら、そこで止めて、その時点の数字で報告する。
- やり直しの worktree は最後に `git worktree remove`（force なし）で消す。消せない物は残して報告に書く。

## やり直しの比較 2 回目（2026-12-10、走らせる前に決めた）

1 回目（Issue 3 件 × low・medium・high、結果は #53 のコメント）では、仕上がりに差が無く、low が medium より 28% 安かった。ユーザーの発言（2026-12-10）: 「dotfiles teido dato anmari sagadenasoudesune」。監督役が、設計から始める大きい mlbot-dev の Issue 1〜2 件で low と medium を比べる案を出し、ユーザーが「ok susumetekudasai」と答えた（2026-12-10）。この節は、2 回目の数字が出る前に書いた。書いていない事は上の「やり直しの比較」（1 回目の手順と、走らせながら足した扱い）のとおり。

### 1 回目と変えること・理由

1 回目の 3 件は小さく（リクエスト 12〜66）、Issue の本文に答えの形がほぼ書いてあった。effort が効く余地が少ない。そこで 2 回目は、元のワーカーが設計から始め、100 リクエスト以上を使った Issue で比べる。

1. Issue の選び方（手で選ばない）: mlbot-dev の merge 済みのワーカーの PR を merge の新しい順に見て、次をすべて満たす物を上から 2 件取る（1 件しか無ければ 1 件で行い、そう書く）。
   - PR が Issue を指し、その Issue に受け入れ条件の節がある。
   - 開始 commit が分かる（元の依頼文の `origin/main <SHA>`）。
   - 元のワーカーが設計から始めた: 元の依頼文が Full の経路を指定し、設計が済んでいる（「設計は本文で決まっている」「設計の工程はやり直さない」など、ほかの場所の設計を正本とする）と書いていない。
   - 元のワーカーのリクエスト数が合わせて 100 以上（`claude-token-metrics report --by effort --role worker` の `req`）。
   - 作業と確かめが、dev の手元で小さいデータだけで済む（コードと test。ネットワーク・秘密情報・クラウド・GPU なし。実データでの実験・`mlbot-remote`・手元で数分以上の計算が要る物は除く。受け入れ条件かやることに、実データの集計・実物での実行・ネットワークでの調べ物が入る Issue は除く）。
   - 選んだ Issue と、除いた Issue とその理由は、走らせる前に #53 のコメントに書く。
2. 組: Issue ごとに low と medium の 2 回（high は 1 回目で検査で外れ、medium より高いので除く）。モデルは元のワーカーと同じ。
3. 作業場所: 1 回目と同じ形（開始 commit の SHA から `--no-track` の使い捨ての worktree）。ブランチは `replay/issue<番号>-<effort>-r2`。mlbot-dev は `.agents/worktree-setup.sh` を流さず、`uv sync` だけを流す（2 回目の Issue は実データを使わないので `data/`・`runs/` の symlink は張らない。共有の `.git` の hook を入れ直さない）。
4. 依頼文: 1 回目と同じ形（Issue の URL、skill、完了の条件、やり直しの決まり）。足す物: 一時ファイルは worktree の中の `build/replay-tmp/`（.gitignore に当たる）にだけ書く。`hc-remote`・`mlbot-remote`・`hc run` を使わず、`make check` などは手前で直接流す。監督役がいないので、迷った点と設計で決めた点を、最後の発言に 1 行ずつ書く。文脈の大きさで handoff・起動し直しをしない（自動の compact に任せる。dotfiles #105）。
5. 時間の上限: 1 回 150 分（1 回目は 90 分。元のワーカーは 100 リクエスト以上を使ったため）。過ぎたら止めて失敗として数える。
6. 止める条件: 1 件目の 2 回の費用（既定の重み）の合計が 8,000,000 を超えたら、そこで止めて、その時点の数字で報告する。

### 測り方（1 回目の (a)〜(d) に足す物）

- (b) 検査: その commit だけを取り出した別の worktree で、`uv sync` の後に `make check`（その時の `make check`。静的な検査と、変えたファイルが効く test）を流す。
- (c) 受け入れ: 1 回目と同じく、effort を知らされない新しいサブエージェント（1 回目と同じ既定のモデル）が、Issue の受け入れ条件と patch 1 つだけを読み、条件ごとに付ける。patch の名前は下の A・B。
- (e) 伏せたレビュー: Issue ごとに、effort を知らされない新しいサブエージェント（opus）に、Issue の本文と 2 つの差分を A・B として渡す。A・B の割り当ては Issue の番号で決める: 番号が偶数なら A = low・B = medium、奇数なら A = medium・B = low。サブエージェントは差分ごとに、具体的な欠陥（振る舞いの誤り、満たしていない要求、壊れる境目の場合）を、file:line と確かめ方を付けて挙げる。挙がった欠陥は 1 件ずつ、走らせるか読むかして確かめ、確かめられた物だけを数える（確かめられた欠陥の数）。
- (f) 迷った点と設計の決定: 各回の最後の発言に書かれた、迷った点と設計で決めた点の数と、1 行ずつの中身。

### 決め方

1 回目の 1〜6 のとおり。候補の条件に 1 つ足す: ある effort が候補に残るのは、同じ Issue での受け入れの満たす割合・検査が通った件数・確かめられた欠陥の数が、どれも medium より悪くないときだけ。報告は、Issue ごとの表 → 決め方の出力 → 限界の順。はっきりしなければそう書き、数字を引き伸ばして結論にしない。既定の effort（medium）は変えない。

## やり直しの比較 3 回目（2026-12-10、走らせる前に決めた）

2 回目（mlbot-dev#422）では low が設計の判断から来る不具合を入れ、medium は確かめられた欠陥が 0 だった。high は走らせていない。ユーザーの発言（2026-12-10）: 「ookime no issue de midium to high no hikakuha huyoudesuka?」「demo sekkeideha high nohouga iinndesuyone zissou lebel de sai ga denai noha atarimaedeha」。監督役が、元の medium のワーカーが設計の判断から来る不具合を残した過去の Issue 1〜2 件で medium と high を比べる案を出し、ユーザーが「ok susumete sekkeino level ha diuyatte hanbetu suruno」と答えた（2026-12-10）。この節は、3 回目の数字が出る前に書いた。書いていない事は 1 回目・2 回目の節のとおり。

### 2 回目と変えること・理由

- 問い: medium と high で、設計の良し悪しに差が出るか。2 回目の medium は欠陥 0 だったので、#422 では high が設計でまさるかを見られない。そこで、元の medium の作業に、後から見つかって直された設計の判断の不具合がある Issue を使い、その不具合を high が避けるかを見る。仕上がりの検査だけでなく、設計の段で比べる。
- 組: Issue ごとに medium と high の 2 回（1 マスに 1 回）。モデルは元のワーカーと同じ。low は比べない。

1. Issue の選び方（手で選ばない）: mlbot-dev の merge 済みのワーカーの PR を merge の新しい順に見て、次をすべて満たす物を上から 2 件まで取る。mlbot-dev#422 は除く（2 回目で走らせ、この比べ方の中で答えが知られている）。
   - (a) Issue に受け入れ条件の節があり、開始 commit が分かる。
   - (b) 元のワーカーが Full の経路（設計から始める）で、既定の effort（medium）で動いた（ワーカーの記録の effort がすべて medium）。
   - (c) 元の作業の後に不具合が見つかり、後の merge 済みの PR か commit が、元の Issue か PR を名指しして直し、test を足すか変えている。
   - (d) その不具合が、下の (g) の問いで設計の欠陥に当たる（元の作業の設計の記録が決めたとおりのコードで、振る舞いが元の Issue に照らして誤り）。
   - (e) 作業と確かめが、dev の手元で小さいデータだけで済む（2 回目と同じ除外）。
   - 選んだ Issue と、除いた候補とその理由は、走らせる前に #53 のコメントに書く。当てはまる物が無ければ、規則を緩めずに止める。
2. 作業場所: 2 回目と同じ形。ブランチは `replay/issue<番号>-<effort>-r3`。
3. 後の直しが見えないようにする: 元の作業を始めた時点の Issue の本文（本文だけ。コメント・つながった Issue と PR は除く。直しの後に本文が編集されていれば編集の履歴から戻す）を、やり直しの worktree の中のファイルに置き、依頼文はそのファイルを指す。依頼文で、`gh` とネットワークを使わないよう伝える。
4. 設計の記録: 依頼文で、最初のコードの編集の前に、worktree の中に短い設計の記録のファイルを書かせる（迷った点、見えた案、決めた事とその理由）。
5. 依頼文のほかの決まり・時間の上限（150 分）・同時に 2 つまでは 2 回目のとおり。
6. 止める条件: 1 件目の 2 回の費用（既定の重み）の合計が 5,000,000 を超えたら、そこで止めて、その時点の数字で報告する。

### 測り方（2 回目の (a)〜(e) に足す物）

2 回目の (a) 費用（2 組の重み、リクエスト、出力、thinking、時間）、(b) その commit だけでの検査、(c) 伏せた受け入れ、(e) 伏せた A・B のレビュー（確かめられた欠陥だけ数える）、(d) 助けと断りの数はそのまま。A・B の割り当ては Issue の番号で決める: 偶数なら A = medium・B = high、奇数なら A = high・B = medium。足す物:

- (f) 既知の不具合: その回のコードが、後の直しが取り除いたのと同じ誤った振る舞いをするか。後の直しの test をその回のコードに合わせて書き直した振る舞いの確かめを流して決める（回ごとに はい・いいえ）。
- (g) 欠陥の種類: 確かめられた欠陥（(f) の はい を含む）1 件ずつに、決まった 1 つの問いを当てる: 「コードは、その回の設計の記録が決めたとおりか」。そのとおりで、振る舞いが Issue に照らして誤り → 設計の欠陥。コードが記録から外れている → 実装の欠陥。記録が触れていない → 記録なし（別に数える）。
- (h) 判断の分かれ目: effort を知らされない新しいサブエージェントに、2 つの設計の記録を A・B として渡し、元の作業が誤った分かれ目を 1 行で（答えは書かずに）伝える。サブエージェントは記録ごとに、その分かれ目を挙げたか、どちらに決めたかを答える。
- (i) 費用の使い道: 回ごとに、最初のコードの編集より前の費用と後の費用（記録から分けられれば。分けられなければそう書く）。

### 決め方

1. Issue ごとの表を先に出す（effort ごとに (a)〜(i)）。
2. high を設計の作業に選ぶのは、選んだ Issue を合わせて、high の設計の欠陥の数（既知の不具合を含む）が medium より少なく、かつ受け入れの満たす割合と検査が通った件数が medium より悪くないときだけ。
3. 同じなら medium のまま（安いため）。Issue ごとに向きが違う、または 1 マスに 1 回の揺れの内（差が 1 件の欠陥だけ、など）なら「はっきりしない」と書き、数字を引き伸ばして結論にしない。
4. high ÷ medium の費用の比（2 組の重み）を並べて書く。
5. 報告は、Issue ごとの表 → 決め方の出力 → 限界の順。既定の effort（medium）は変えない。

### 選び方を当てた結果（2026-12-10）

mlbot-dev にも、範囲を広げた dotfiles のワーカーの Issue（同じ (a)〜(d)、確かめは手元の `make check`）にも、当てはまる Issue が無かった。規則を緩めず、3 回目は走らせていない。いちばん近かった候補と外れた理由は #53 のコメントに書いた。

## 設計の作業を high で起動して記録で比べる（2026-12-10、使い始める前に決めた）

3 回目の比較は当てはまる過去の Issue が無かった。監督役が次の案を出し、ユーザーが「ok susumete」と答えた（ユーザー、2026-12-10）: 「やり直しで測るのをやめ、これからの設計の作業を high で起動して、記録で比べることです。対象は、設計から決める作業（Opus に回している類）のワーカーだけにします。定型の作業は今のままです。比べるのは、差し戻しの回数と後から見つかる不具合で、10 件ほどたまったら medium の頃の記録と並べて報告します。」同じ日のユーザーの発言: 「demo sekkeideha high nohouga iinndesuyone zissou lebel de sai ga denai noha atarimaedeha」（ユーザー、2026-12-10）。

この節は上の「試行のやり方」「比べ方」より後に決めた物で、この比較についてはこの節に従う。

### 起動の変え方

- Full の経路（と、Issue がなくても設計から決める作業）の Opus のワーカーは、テンプレート `claude-worker-high`（`--model opus --effort high`）で起動し、ラベル `model=opus`・`effort=high`・`route=<経路>` を付ける（監督役のプロンプト）。
- Compact / Fast（Sonnet）、そのほかの Opus、監督役の effort は変えない。

### 何を比べるか

| 物 | 数え方 |
|---|---|
| 差し戻しの回数 | 監督役が受理のときにボードの「完了」に書く `差し戻し <回数>`。`hc-supervisor board` がその行を `~/.local/share/hc-supervisor/accepted.log` に残す |
| 後から見つかる不具合 | 受理の日から 7 日以内に merge された後の PR か commit が、元の Issue か PR を名指しして直し、test を足すか変えている物（3 回目の選び方の (c) と同じ）。報告の時に両方の組に同じ期間で数える |
| 費用 | `claude-token-metrics report --by effort` の `cost`（ワーカーのセッションだけ、同じ重み）と `req` |

- high の組: effort が high だけで、本体のモデルが Opus、経路が Full の Issue。
- 基準の組: effort が medium だけで、本体のモデルが Opus、経路が Full の Issue（high を使い始める前の物）。経路は hc のラベル `route`、無ければ「完了」の行の経路。
- 本体のモデルが混ざった Issue（`claude-opus-5-5,claude-sonnet-5-5`）は別の行になる。数を並べて書く。
- 報告の時期: high の組が 10 件ほどたまったとき。7 日たっていない Issue があれば、その数を書く。
- この節では採る条件を決めない。数字を出して、high を続けるかはユーザーが決める。

### 出すコマンド

```
claude-token-metrics report --by effort --since 2026-11-21 --main-model --accepted ~/.local/share/claude-token-metrics/accepted-before-high.log --accepted ~/.local/share/hc-supervisor/accepted.log
claude-token-metrics report --by effort --since 2026-11-21 --main-model --accepted ~/.local/share/claude-token-metrics/accepted-before-high.log --accepted ~/.local/share/hc-supervisor/accepted.log --weights cache_read=0.025
```

「Issue ごと」の表の `rework` が差し戻し、`cost`・`req` が費用です。後から見つかる不具合の候補は Issue ごとに次で出し、直しかどうかは中身を読んで決めます。

```
git -C <リポジトリ> log origin/main --since=<受理の日> --until=<受理の日 + 7 日> -E --grep='#(<Issue>|<PR>)([^0-9]|$)' --name-only --date=short --format='%h %ad %s'
```

### 基準（使い始める前の記録、2026-12-10 に集計）

- 元の記録: `claude-token-metrics` のセッションの記録と、監督役の会話の記録から 1 回だけ取り出した受理の行（`~/.local/share/claude-token-metrics/accepted-before-high.log`。Git 管理外。会話の記録は Claude Code が古い順に消すので、写しを残した）。
- Full・本体が Opus だけ・medium: 76 件（2026-11-21〜12-09 に始まった Issue）。差し戻しは合計 0（76 件とも回数が分かる）。費用の平均 189 万・中央値 146 万、リクエストの平均 90・中央値 70。
- 本体に Sonnet が混ざる Full の Issue: 7 件。差し戻しは合計 4（mlbot-dev#422 が 1、#437 が 3）。
- 欠けている物: 後から見つかる不具合は基準でもまだ数えていない（報告の時に数える）。Issue の無い作業と、Issue の形のブランチで動かなかった作業は表に出ない（差し戻し 1 だった mlbot-dev の #500・#512 も表に出ない）。

### 限界（数字を読む前に分かっている物）

- 基準の差し戻しはほとんど 0 なので、差し戻しでは high が良くなったことは見えにくい。見えるのは増えたときか、後から見つかる不具合の差。
- 2 つの組は違う Issue で、同じ Issue を両方で行った組は無い。仕事の中身と難しさが違う。
- 時期が違う。その間にプロンプト・仕組み・Claude Code とモデルの版が変わる。
- high の組は 10 件ほどで少ない。不具合は 7 日より後に見つかる物を数えない。
- 差し戻しは監督役が数えた回数で、数え方の揺れがある。
