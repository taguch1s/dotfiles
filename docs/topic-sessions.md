# 手動のトピックのセッションを、目標まで自分で作り直して進める

Issue #95 です。Herdr app で手で開いたトピックごとの Claude Code のセッションが、ユーザーが書いた目標（「ここまではやっておいてほしい」）までは、文脈の大きさで止まらずに進みます。監督役は関わりません。

## 使い方

1. Herdr app の「Claude Code」タブで、いつもどおりセッションを開く（タブのコマンドを `hc-claude topic` に切り替えた後。下の「切り替えと戻し方」）。
2. 目標を書く: `/topic <ここまではやっておいてほしいこと>`。書いた言葉がそのまま目標になり、Herdr app のラベル（`goal`）と監督役ボードの「トピック」に出ます。
3. あとはセッションが進めます。止まるのは次のときだけで、止まる前にスマホに知らせます（Claude Code の PushNotification）。
   - 目標に届いた（または届かないと判断された）
   - ユーザーにしか決められない判断（方針、お金、外部への操作）が要る
   - 作り直しが 3 回に達した後に、また文脈の閾値を超えた

目標を書かないセッションは、今までどおりです（権限・sandbox も `~/.claude/settings.json` のまま。bypassPermissions にはしません）。

### `/topic` と組み込みの `/goal`

- `/topic X` は skill（`.agents/skills/topic`）で、Claude が組み込みの目標を「X ＋ 止まる 1 文」で設定します。止まる 1 文は「ただし、ユーザーにしか決められない判断（方針、お金、外部への操作）が要るときは、そこでユーザーに聞いて止まる」です。
- Claude が目標を設定する道具は、無い環境があります（Claude Code 2.1.337 では設定 `modelProposedGoals` とサーバー側の提供で出し入れされ、既定の `auto` のままでも無いことがある。Issue #99）。そのときは、ユーザーは何も送らなくてよい（Issue #101）:
  1. hook が `/topic X` の依頼文を `<tN>.topic-request` に控える。
  2. skill は目標を作らずに「起動し直して目標を設定する」と書いてターンを終える。
  3. ターンの終わり（Stop）に、そのターンで目標が設定されていなければ、hook が `<tN>.restart`（`/goal X（ただし、…止まる）`）と `<tN>.restart-resume`（いまの session id）を書いて claude を止める。設定されたかは、`/topic` を送った後の transcript に、新しく設定した印（`sentinel`）付きか、空白・改行を詰めると条件が同じ `goal_status` があるかで見る（道具には改行を替えずに渡すため、文字列のままでは比べない）。
  4. `hc-claude topic` が同じタブで `claude --resume <id> "/goal …"` として起動し直す。会話は始めた場所ごとに保存されるので、transcript の置き場所に合う作業ディレクトリ（ターンを終えた場所とその親、タブの作業ディレクトリ）がタブの作業ディレクトリと違えば、hook が `<tN>.restart-cwd` に書き、その中で起動する。同じ会話のまま、最初の依頼文の `/goal` で組み込みの目標が設定され、道具で設定したときと同じ記録（transcript の `goal_status`）が残る。`--resume` で session id が替わることがあるが、記録はタブごと（`<tN>.goal`）なので、新しい id のセッションで目標が記録される（session id が替わる場合は unit test だけで確かめた）。確認の範囲（2026-12-08、Issue #103）: スクラッチのリポジトリで、hc のタブで `hc-claude topic` を対話の画面のまま動かし（Claude Code 2.1.339）、変更した hook を `--settings` で差し込んで（入っている hook は止めて）、打った `/topic` と、再開の依頼文と一緒に貼り付けた `/topic` の両方について、同じタブで起動し直し、目標が設定され、claude が動き続け、目標の記録（形 A・B）が書かれることを見た。`~/.claude/settings.json` の配線のままの確認ではない。
- `/topic X` を他の文（再開の依頼文など）と一緒に貼り付けたときも、`/topic X` と同じに扱います（Issue #103）。貼り付けた文は Claude Code が `<pasted_content id="…">` の印で囲むので skill は動きませんが、hook は印を外して先頭が `/topic` なら控え、Claude に「作業を始めずにターンを終える」よう知らせます。ターンの終わりに上の 3・4 と同じく、`/topic` の後の文全体（貼り付けた再開の依頼文を含む。印の外に打った文も入る。空白・改行は 1 つの空白に詰める）を目標にし、`/goal` を付けて同じ会話で起動し直します。Claude が知らせに従わずに作業を始めても、そのターンの終わりに起動し直します。
  - 貼り付けと見なすのは、依頼文が（先頭の空白を除いて）開き印で始まるときだけです。打った `/topic X` の X に貼り付けが混ざる形は skill が動くので、知らせは付けません。外す印は Claude Code 2.1.339 で見た id だけの形（`<pasted_content id="…">`）です。
  - `/goal <条件>` が 60000 バイトを超えるときは（Linux の 1 引数の上限 128 KiB に当たらないように）、`/topic` の行の 1 行目だけを目標にして起動し直します。貼り付けた文の全体は、起動し直した会話の中に残ります。
  - `/topic /topic X`（打った `/topic` の後に `/topic` から始まる文を貼り付けた）も `/topic X` と同じです。
- 起動し直せなかったとき（`hc-claude topic` の外など）だけ、skill が出す `/goal …` の 1 行を手で打って送ります。貼り付けると、長い文は「貼り付けた文」として扱われ、`/goal` のコマンドとして動きません（Issue #101 の発端。目標・記録・作り直しのどれも働かなかった）。
- 1 文を足すのは、組み込みの目標だけでは、ユーザーの選択が要る場面で止まれないためです（`claude -p`・haiku の実測: 条件だけでは 9 ターン止まらずに打ち切り、1 文を足すと 2 ターンでユーザーに聞いて止まった）。
- 組み込みの `/goal X` を直接書いても目標として扱います。そのときは 1 文が無いので、hook が「目標を一時停止してユーザーに聞いて止まる」よう知らせます（予備）。
- あとの確認で、組み込みの `/goal` だけでも確実に止まると分かったら、`/topic` は外してよい。

## 仕組み

| 部品 | 役目 |
| --- | --- |
| `hc-claude topic` | タブから起動する入口。hc の外では `claude` に置き換わる。hc の中では claude を子として動かし、`~/.local/state/hc-claude/topic/<tN>.restart` があれば同じタブのまま起動し直す（監督役と同じ仕組み。`<tN>.restart-resume` があれば `--resume <id>` で同じ会話を続ける）。権限・設定は手動のまま |
| `claude-topic-goal`（hook） | `hc-claude topic` の下のセッションだけで働く（環境変数 `HC_CLAUDE_TOPIC_PID`）。目標の記録、形の割り当て、文脈の閾値での知らせ、作り直し、止まるときの知らせ、目標の道具が無いときの `/topic` の起動し直し |
| `claude-context-guard` | トピックの目標が進行中のセッションでは、自分の知らせを出さない（`claude-topic-goal` が形に合った知らせを出す） |
| `.agents/skills/topic` | `/topic X` |
| 監督役ボード | `role=topic` のラベルのセッションを「トピック」に出す（目標・形・作り直しの回数・状態） |

### 作り直し（形 A）の流れ

1. 文脈が閾値（手動のセッションは 200k）を超えると、hook がセッションに知らせる: 進行中の作業単位を終え、`/session-handoff` で handoff を書き、最後の行に `TOPIC-HANDOFF: <handoff の絶対 path>` を書いてターンを終える。
2. ターンを終えるとき（Stop）、hook がその行と handoff のファイルを確かめ、`<tN>.restart`（`/goal <条件>`）と再開の知らせ（`<tN>.resume`）を書いて、claude を SIGTERM で止める。行が無ければ、一度だけ止まらせずに書くよう知らせる。
3. `hc-claude topic` が同じタブで claude を起動し直す。最初の依頼文の `/goal <条件>` で同じ目標が設定され、SessionStart で handoff の path と回数が知らされる。
4. 作り直しが 3 回に達していたら、起動し直さず、handoff を書いてスマホに知らせて止まる。そのあと同じセッションで話し続けても、回数は 0 に戻らない（同じ条件・同じセッションは新しい目標として数えない）。
5. claude を止める直前に、その pid の親がまだ `hc-claude topic` かを確かめる。止められなかったときは、作り直しの印と再開の知らせを消す。

`hc-claude topic` は起動時に、前の起動の目標（`<tN>.goal`）と再開の知らせ（`<tN>.resume`）、`/topic` の控え（`<tN>.topic-request`）を消す。文脈の知らせを `claude-context-guard` から `claude-topic-goal` に任せるのは、目標の記録にそのセッションが入っているときだけで、目標の無いセッションは今まで通り `claude-context-guard` が知らせる。

hook は sandbox の外で動くので、ユーザーの操作も権限の確認も要りません。

### Claude Code の worktree

`~/mlbot-dev` でセッションを開き、Claude Code の worktree（`.claude/worktrees/<名前>`）に入って作業していた場合、起動し直す claude はタブの作業ディレクトリ（`~/mlbot-dev`）で始まります。そこで hook は、ターンを終えたときの作業ディレクトリで入り直す先を決めます。

- タブの作業ディレクトリの `.claude/worktrees/<名前>` の中なら、`claude -w <名前>` で起動し直す。既存の worktree に入り直し、新しくは作らない（スクラッチのリポジトリで `claude -p` で確認、2026-12-07）。
- それ以外の場所の worktree なら、その中で claude を起動する（sandbox のまま `git commit` が通ることを同じく確認）。

## 試行（形 A と形 B）

- 新しい目標ごとに、形 A（文脈の閾値で handoff を書いて作り直す）と形 B（作り直さず、handoff も書かずに自動要約で続ける）を交互に割り当てます（`~/.local/state/hc-claude/topic/last-mode`）。ユーザーも Claude も選びません。同じ仕事を 2 回はしません。
- 形はラベル `topic-mode` とボードに出ます。
- 記録: `~/.local/state/hc-claude/topic/goals/<id>.json`（目標の言葉、形、作り直しの回数、状態、session と transcript の一覧）。

### 比べ方

```
python3 /home/issei/dotfiles-main/.bin/topic-trial-compare.py
python3 /home/issei/dotfiles-main/.bin/topic-trial-compare.py --weights cache_read=0.025
```

- 対象は終わった目標（届いた・届かない・上限で止まった）。進行中も見るなら `--include-active`。
- 形ごとに出す数字: 目標の数、届いた数、作り直しの回数、自動要約の回数、トークンの種類ごとの合計、費用、目標あたりの費用、止まった回数（ユーザーが打った行の数）。読み方は `.bin/compact-trial-compare.py` と同じ（`claude-token-metrics` の重複の除き方と重み）。
- ユーザーの訂正: スクリプトが出す「ユーザーの行」の一覧を、`docs/compact-trial.md` の「ユーザーの訂正の数え方」と同じ決まりで数える。
- 限界: transcript は目標を書く前の作業も含む。目標ごとに仕事の中身が違う。

## 切り替えと戻し方

この変更は、Herdr app のタブのコマンドを替えるまで何も変えません（hook は `hc-claude topic` の下のセッションでしか働かない）。

- 切り替え: `.config/herdr-app/programs.json`（`dotfiles.toml` で `~/.config/herdr-app/programs.json` へリンク）が、Herdr の組み込みのプログラムの表の `claude` の起動コマンドを `["/home/issei/.local/bin/hc-claude","topic"]` に上書きします（PATH に頼らない絶対パス。Herdr が入っているかを確かめるシェルの PATH は確かめていないため。ホームが `/home/issei` でないマシンでは書き替える）。`hc-claude topic` は dev ディストリかどうかを見ず、hc の外では `claude` に置き換わるので、`hc-claude` がリンクされていればどの環境でもタブは起動します。main に入ると `dotfiles-autosync`（`link --missing-only`）でリンクされ、Herdr app はこのファイルを開き直さずに読み直します（入っているかの確かめは最長 1 分の控えがある）。確かめ方: 新しい「Claude Code」タブで目標を設定すると、Herdr app のラベルに `goal` が出て、監督役ボードの「トピック」に載る（素の `claude` で起動したタブでは hook が働かず、出ない）。
- `~/.config/herdr-app/shared.json` の `new-menu.agents` は書き替えても効きません。`new-menu` の mod はメニューを開くたびに `knownAgents()`（組み込みの表 ＋ `programs.json`）で一覧を取り直して、そこへ書き戻すためです（Issue #99。#95 の最初の手順はここを書き替えていた）。
- 戻し方: `programs.json` から `claude` の項目を外す（またはリンクを外す）。進行中の目標の記録は `~/.local/state/hc-claude/topic/` に残るだけで、動きには影響しません。
- hook の登録（`.claude/settings.json`）は、main に入ると `make sync`（`dotfiles-autosync`）で `~/.claude/settings.json` に入ります。
