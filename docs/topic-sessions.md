# 手動のトピックのセッションを、目標まで進め、目標の区切りで起動し直す

Issue #95 です。Herdr app で手で開いたトピックごとの Claude Code のセッションが、ユーザーが書いた目標（「ここまではやっておいてほしい」）までは、文脈の大きさで止まらずに進みます（目標の途中は自動 compact で同じセッションのまま続ける。Issue #105）。目標が済んだ後に新しい目標が来ると、同じタブのまま新しいセッションで起動し直します。監督役は関わりません。

## 使い方

1. Herdr app の「Claude Code」タブで、いつもどおりセッションを開く（タブのコマンドを `hc-claude topic` に切り替えた後。下の「切り替えと戻し方」）。
2. 目標を書く: `/topic <ここまではやっておいてほしいこと>`。書いた言葉がそのまま目標になり、Herdr app のラベル（`goal`）と監督役ボードの「トピック」に出ます。
3. あとはセッションが進めます。止まるのは次のときだけで、止まる前にスマホに知らせます（Claude Code の PushNotification）。
   - 目標に届いた（または届かないと判断された）
   - ユーザーにしか決められない判断（方針、お金、外部への操作）が要る
4. 目標が済んだ後に、続けて次の目標（`/topic Y`、続きの Issue など）を送ると、下の「作業の区切りでの起動し直し」のとおり、同じタブで新しいセッションが起動し、次の目標が設定されます。

目標を書かないセッションは、今までどおりです（権限・sandbox も `~/.claude/settings.json` のまま。bypassPermissions にはしません）。

### `/topic` と組み込みの `/goal`

- `/topic X` は skill（`.agents/skills/topic`）で、Claude が組み込みの目標を「X ＋ 止まる 1 文」で設定します。止まる 1 文は「ただし、ユーザーにしか決められない判断（方針、お金、外部への操作）が要るときは、そこでユーザーに聞いて止まる」です。
- Claude が目標を設定する道具は、無い環境があります（Claude Code 2.1.337 では設定 `modelProposedGoals` とサーバー側の提供で出し入れされ、既定の `auto` のままでも無いことがある。Issue #99）。そのときは、ユーザーは何も送らなくてよい（Issue #101）:
  1. hook が `/topic X` の依頼文を `<tN>.topic-request` に控える。
  2. skill は目標を作らずに「起動し直して目標を設定する」と書いてターンを終える。
  3. ターンの終わり（Stop）に、そのターンで目標が設定されていなければ、hook が `<tN>.restart`（`/goal X（ただし、…止まる）`）と `<tN>.restart-resume`（いまの session id）を書いて claude を止める。設定されたかは、`/topic` を送った後の transcript に、新しく設定した印（`sentinel`）付きか、空白・改行を詰めると条件が同じ `goal_status` があるかで見る（道具には改行を替えずに渡すため、文字列のままでは比べない）。
  4. `hc-claude topic` が同じタブで `claude --resume <id> "/goal …"` として起動し直す。会話は始めた場所ごとに保存されるので、transcript の置き場所に合う作業ディレクトリ（ターンを終えた場所とその親、タブの作業ディレクトリ）がタブの作業ディレクトリと違えば、hook が `<tN>.restart-cwd` に書き、その中で起動する。同じ会話のまま、最初の依頼文の `/goal` で組み込みの目標が設定され、道具で設定したときと同じ記録（transcript の `goal_status`）が残る。`--resume` で session id が替わることがあるが、記録はタブごと（`<tN>.goal`）なので、新しい id のセッションで目標が記録される（session id が替わる場合は unit test だけで確かめた）。確認の範囲（2026-12-08、Issue #103）: スクラッチのリポジトリで、hc のタブで `hc-claude topic` を対話の画面のまま動かし（Claude Code 2.1.339）、変更した hook を `--settings` で差し込んで（入っている hook は止めて）、打った `/topic` と、再開の依頼文と一緒に貼り付けた `/topic` の両方について、同じタブで起動し直し、目標が設定され、claude が動き続け、目標の記録が書かれることを見た。`~/.claude/settings.json` の配線のままの確認ではない。
- `/topic X` を他の文（再開の依頼文など）と一緒に貼り付けたときも、`/topic X` と同じに扱います（Issue #103）。貼り付けた文は Claude Code が `<pasted_content id="…">` の印で囲むので skill は動きませんが、hook は印を外して先頭が `/topic` なら控え、Claude に「作業を始めずにターンを終える」よう知らせます。ターンの終わりに上の 3・4 と同じく、`/topic` の後の文全体（貼り付けた再開の依頼文を含む。印の外に打った文も入る。空白・改行は 1 つの空白に詰める）を目標にし、`/goal` を付けて同じ会話で起動し直します。Claude が知らせに従わずに作業を始めても、そのターンの終わりに起動し直します。
  - 貼り付けと見なすのは、依頼文が（先頭の空白を除いて）開き印で始まるときだけです。打った `/topic X` の X に貼り付けが混ざる形は skill が動くので、知らせは付けません。外す印は Claude Code 2.1.339 で見た id だけの形（`<pasted_content id="…">`）です。
  - `/goal <条件>` が 60000 バイトを超えるときは（Linux の 1 引数の上限 128 KiB に当たらないように）、`/topic` の行の 1 行目だけを目標にして起動し直します。貼り付けた文の全体は、起動し直した会話の中に残ります。
  - `/topic /topic X`（打った `/topic` の後に `/topic` から始まる文を貼り付けた）も `/topic X` と同じです。
- 起動し直せなかったとき（`hc-claude topic` の外など）だけ、skill が出す `/goal …` の 1 行を手で打って送ります。貼り付けると、長い文は「貼り付けた文」として扱われ、`/goal` のコマンドとして動きません（Issue #101 の発端。目標も記録も働かなかった）。
- 1 文を足すのは、組み込みの目標だけでは、ユーザーの選択が要る場面で止まれないためです（`claude -p`・haiku の実測: 条件だけでは 9 ターン止まらずに打ち切り、1 文を足すと 2 ターンでユーザーに聞いて止まった）。
- 組み込みの `/goal X` を直接書いても目標として扱います。そのときは 1 文が無いので、hook が「目標を一時停止してユーザーに聞いて止まる」よう知らせます（予備）。
- あとの確認で、組み込みの `/goal` だけでも確実に止まると分かったら、`/topic` は外してよい。

## 仕組み

| 部品 | 役目 |
| --- | --- |
| `hc-claude topic` | タブから起動する入口。hc の外では `claude` に置き換わる。hc の中では claude を子として動かし、`~/.local/state/hc-claude/topic/<tN>.restart` があれば同じタブのまま起動し直す（監督役と同じ仕組み。`<tN>.restart-resume` があれば `--resume <id>` で同じ会話を続ける）。権限・設定は手動のまま |
| `claude-topic-goal`（hook） | `hc-claude topic` の下のセッションだけで働く（環境変数 `HC_CLAUDE_TOPIC_PID`）。目標の記録、作業の区切りでの起動し直し、止まるときの知らせ、目標の道具が無いときの `/topic` の起動し直し |
| `.agents/skills/topic` | `/topic X` |
| 監督役ボード | `role=topic` のラベルのセッションを「トピック」に出す（目標・状態） |

### 作業の区切りでの起動し直し

目標の途中は、文脈が大きくなっても handoff も起動し直しもしません。自動 compact で同じセッションのまま続けます（Issue #105）。起動し直すのは、目標が済んだ後に新しい目標が来たとき（作業の区切り）だけなので、1 つの目標につき多くて 1 回です。

1. このセッションの前の目標が済んでいる（届いた・届かないと判断された）ところへ、新しい目標（`/topic Y`・`/goal Y`）が来ると、hook（UserPromptSubmit）が新しい条件を `<tN>.boundary` に控え、セッションに知らせる: 新しい目標の作業を始めず、前の目標と関係がある作業（続きの Issue など）なら `/session-handoff` で handoff を書き、最後の行に `TOPIC-HANDOFF: <handoff の絶対 path>` を書いてターンを終える。関係がなければ handoff を書かずにターンを終える。`/goal clear` など目標を操作する 1 語は、新しい目標として扱わない。控えはそのターンだけ使い、ターンが中断されて次に別の発言が来たら消す（古い控えで起動し直さない）。
2. ターンを終えるとき（Stop）、hook が `<tN>.restart`（`/goal <新しい条件>`、`--resume` なし）を書き、`TOPIC-HANDOFF` の行と handoff のファイルがあれば再開の知らせ（`<tN>.resume`）に handoff の path を入れて、claude を SIGTERM で止める。
3. `hc-claude topic` が同じタブで新しいセッションを起動する。最初の依頼文の `/goal <新しい条件>` で新しい目標が設定され、handoff があれば SessionStart でその path が知らされる。
4. claude を止める直前に、その pid の親がまだ `hc-claude topic` かを確かめる。止められなかったときは、起動し直しの印と再開の知らせを消し、ユーザーに `/goal …` の 1 行を手で打つよう伝える。

`hc-claude topic` は起動時に、前の起動の目標（`<tN>.goal`）と再開の知らせ（`<tN>.resume`）、`/topic` の控え（`<tN>.topic-request`）、区切りの控え（`<tN>.boundary`）を消す。

hook は sandbox の外で動くので、ユーザーの操作も権限の確認も要りません。

### Claude Code の worktree

`~/mlbot-dev` でセッションを開き、Claude Code の worktree（`.claude/worktrees/<名前>`）に入って作業していた場合、起動し直す claude はタブの作業ディレクトリ（`~/mlbot-dev`）で始まります。そこで hook は、ターンを終えたときの作業ディレクトリで入り直す先を決めます。

- タブの作業ディレクトリの `.claude/worktrees/<名前>` の中なら、`claude -w <名前>` で起動し直す。既存の worktree に入り直し、新しくは作らない（スクラッチのリポジトリで `claude -p` で確認、2026-12-07）。
- それ以外の場所の worktree なら、その中で claude を起動する（sandbox のまま `git commit` が通ることを同じく確認）。

## 記録

- `~/.local/state/hc-claude/topic/goals/<id>.json`（目標の言葉、条件、状態、session と transcript の一覧）。
- 文脈の閾値で作り直す形（形 A）と自動 compact で続ける形（形 B）を交互に試した試行は、Issue #105 で終えました。形 B の目標 1 件が閾値を超えて作り直しなしで届いた結果と、監督役の自動 compact の試行の結果（https://github.com/taguch1s/dotfiles/issues/88#issuecomment-7501105966 ）が、自動 compact で続ける根拠です。Issue #105 より前の記録には、形（`mode`）と作り直しの回数（`rollovers`）が残っています。

## 切り替えと戻し方

この変更は、Herdr app のタブのコマンドを替えるまで何も変えません（hook は `hc-claude topic` の下のセッションでしか働かない）。

- 切り替え: `.config/herdr-app/programs.json`（`dotfiles.toml` で `~/.config/herdr-app/programs.json` へリンク）が、Herdr の組み込みのプログラムの表の `claude` の起動コマンドを `["/home/issei/.local/bin/hc-claude","topic"]` に上書きします（PATH に頼らない絶対パス。Herdr が入っているかを確かめるシェルの PATH は確かめていないため。ホームが `/home/issei` でないマシンでは書き替える）。`hc-claude topic` は dev ディストリかどうかを見ず、hc の外では `claude` に置き換わるので、`hc-claude` がリンクされていればどの環境でもタブは起動します。main に入ると `dotfiles-autosync`（`link --missing-only`）でリンクされ、Herdr app はこのファイルを開き直さずに読み直します（入っているかの確かめは最長 1 分の控えがある）。確かめ方: 新しい「Claude Code」タブで目標を設定すると、Herdr app のラベルに `goal` が出て、監督役ボードの「トピック」に載る（素の `claude` で起動したタブでは hook が働かず、出ない）。
- `~/.config/herdr-app/shared.json` の `new-menu.agents` は書き替えても効きません。`new-menu` の mod はメニューを開くたびに `knownAgents()`（組み込みの表 ＋ `programs.json`）で一覧を取り直して、そこへ書き戻すためです（Issue #99。#95 の最初の手順はここを書き替えていた）。
- 戻し方: `programs.json` から `claude` の項目を外す（またはリンクを外す）。進行中の目標の記録は `~/.local/state/hc-claude/topic/` に残るだけで、動きには影響しません。
- hook の登録（`.claude/settings.json`）は、main に入ると `make sync`（`dotfiles-autosync`）で `~/.claude/settings.json` に入ります。
