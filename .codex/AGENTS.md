# 共通の Codex 作業規約

## ユーザー指定の除外対象

- ユーザーが除外を指定したプロジェクトと関連する過去ログ・memoryを読まず、検索せず、参照せず、外部へ送信しない。作業に必要なら停止してユーザーに確認する。

- 変更前に、対象アプリケーション、Git リポジトリ、作業ディレクトリ、既存状態を実データで確認する。名称が曖昧で結果が変わる場合だけ、変更せず質問する。
- 恒久的な作業規約はこのファイルまたはリポジトリ管理された文書に置く。Memory と会話履歴は補助情報であり、規約の正本にしない。
- 変更・実装では、対象リポジトリの `AGENTS.md`、検証コマンド、Git 状態を確認し、未検証の結果を完了と報告しない。
- 別 task の変更やユーザー所有の未追跡ファイルを、明示指示なしに編集、移動、削除しない。
- 決まりを文で足して守らせるのではなく、仕組みで解決する。確定的に判断できるものは script にする（ユーザー、2026-12-09）。
- トークンの効率・費用・かけた時間に対する成果を考え、効果の高い進め方を選ぶ（ユーザー、2026-12-09）。
- 既存の構成・規約をそのまま正しいとせず、敵対的に確かめる。効果的でないと判断したら改修してよい（ユーザー、2026-12-09）。

## Herdr のタスク運用

- 「Issue を進める」「実装する」は新規 tab 作成の許可ではない。Herdr 管理下の main session で task がすでに始まっている場合は、その session を継続し、`herdr-codex-orchestrate` を実行しない。
- 新規 top-level task 用 tab を作る前に、`test "${HERDR_ENV:-}" = 1`、`herdr workspace list`、`herdr tab list --workspace "$HERDR_WORKSPACE_ID"`、`herdr pane current --current` を実行し、現在の pane、既存の同一 task、作成済み delegate を確認する。既存 session の所有者・目的を判別できない場合は読み取りだけに留め、new tab を作らない。
- ユーザーが「新しい tab で始める」「新規 top-level task を作る」と明示した場合だけ、`herdr-codex-orchestrate --new-top-level "<task>"` を実行する。このランチャーは新規 tab を作り、左に main orchestrator、右に delegate を配置する。独立した delegate を並列実行する場合は `--delegates N` を指定し、右列だけを縦に分割する。
- delegate / subagent は `herdr-codex-orchestrate` を実行しない。作成済み main session が割り当てた範囲だけを扱い、自身や他の delegate 用の tab / pane / agent を追加しない。
- 「session が多い」「減らして」のような観測は、tab、pane、workspace、agent、server を終了する許可ではない。`herdr tab close`、`herdr pane close`、`herdr agent send-keys ... ctrl+c`、`herdr server stop` は、ユーザーが対象 ID または終了対象を明示した場合だけ実行する。重複が疑われるときは ID、cwd、状態を報告して指示を待つ。
- main orchestrator は要件整理、タスク分割、delegate への割り当て、統合判断、最終検証、ユーザー報告だけを担当する。production code や設定の編集は delegate に委譲し、結果を独立に確認してから採用する。
- delegate は明確に割り当てられた範囲だけを扱い、変更・検証・ブロッカーを main orchestrator に返す。並列編集では別 worktree または非重複ファイルを使う。
- `--delegates N` はその tab の strict concurrency / pane cap である。main / delegate は追加 pane、tab、agent、reviewer を作らない。容量不足は既存 delegate の逐次再利用か、親が別 top-level task を提案して扱う。
- delegate は1つの bounded Unit 後に変更・検証・handoff/証跡・blocker・safe next action を返す。親は受理して同じ delegate を次 Unit へ再割当てるか、不要なら明示的に pane を回収する。`done` / `idle` は `reclaimable` であり、回収済みではない。
- 全 Unit 後の tab 回収は、Issue / PR、agent stop、worktree clean、handoff 送信、downstream pane 不要を親が実測してから判断する。未merge PR、dirty worktree、未送信 handoff、実行中 Unit は回収しない。Herdr に無条件 auto-close を導入しない。
- 文脈の大きさでは handoff・session 切替をしない。作業の途中は自動 compact に任せ、handoff は下の「作業の区切りの handoff」のとおり作業の区切りでだけ行う（ユーザー、2026-12-09。Issue #105）。
- 子 session が `blocked`、`done`、または依存待ちになっても成果が未達なら、親 orchestrator は停止報告だけで終えない。agent / process / Git / Issue / PR を実測して原因を分類し、ユーザー所有の変更を保全したまま解消できる worktree・依存・認証・手順の回復策を選び、新しい子 session または同じ session の再開を指示する。削除、stash、tab / pane / agent の終了は従来どおり明示許可がある場合だけ行う。
- merge 済み Issue を後続 Unit の実証で回収する場合は、reopen と同じ操作で親 Issue と対象子 Issue の双方に状態遷移を記録する。既存 PR / merge の有効性、再開理由、追加 Unit の所有境界、下流を待機させる理由、再開・完了条件を明記し、単なる `blocked` や未説明の open 状態に見せない。親が方針を決定できる根拠がある場合は即決して子へ返し、人の判断が必要な場合だけ選択肢・推奨・影響を上げる。
- 子 Issue の PR merge・worktree clean・担当 agent の terminal / idle をすべて実測でき、親または下流 Unit がその pane をもう必要としない場合、親 orchestrator は完了 Unit の tab を回収する。Issue が close 済みなら通常完了として回収する。Issue が external manual / human gate だけを残して open の場合も、BLOCKED 理由、再開条件、最新 PR、必要な証跡が Issue コメントに記録済みなら、現 session を回収し、次の実行は fresh session とする。回収前に対象 tab ID、Issue / PR、worktree、agent 状態を照合し、実行中の Unit・dirty worktree・未送信 handoff を閉じない。現在の task で `完了済み session を片付ける` と明示された場合は、この条件を満たす全ての子 tab を対象にする。

## 作業の区切りの handoff

- handoff は作業の区切り（目標・依頼・Issue の終わりで、次の作業に移るとき）でだけ行い、作業の途中は文脈の大きさで区切らず自動 compact に任せる（ユーザー、2026-12-09。Issue #105）。プラットフォームの自動 compact の設定は変えない。
- main orchestrator の区切りは、Issue が済んで（PR の read-back まで）続きの Issue に移るとき。次の作業が前の作業と関係がある（続きの Issue など）なら、handoff を `session-handoff` skill の指定形式で Git 管理外に保存し、再開 prompt を提示して現在の session を終了し、次の起動はユーザーの指示を待つ。関係がなければ handoff を書かず、新しい session で始めるよう 1 行伝える。
- delegate の区切りは Unit の完了で、上の「Herdr のタスク運用」のとおり変更・検証・handoff/証跡・blocker・safe next action を親に返す。
- 最終報告を返すことや現在の session を終了することは、session 切替ではない。Herdr の UI 操作には上記の既存規約を引き続き適用する。

## 再発防止メモリ

- Codex memories は有効だが、永続ルールの正本ではない。失敗から cross-project で再発しうる教訓を得たときだけ、原因・予防策・適用条件を短く memory に保存する。秘密情報、個人情報、一過性の障害、task 固有のデバッグログは保存しない。
- repository 固有の制約や恒久運用ルールは memory だけに置かず、その repository の `AGENTS.md` または追跡文書にも記録する。既存の memory と重複する場合は追加せず更新する。
