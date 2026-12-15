# Herdr の再起動の後に、タブの Claude Code・agy の会話を戻す（`hc-tab-restore`）

PC・WSL の再起動などで herdr-core の保持役が止まると、Herdr app は `keep` のタブ（タブの枠・分割・`HC_TERMINAL_ID`・最後のフォルダ）を戻しますが、中で動いていたコマンドは起動し直さず、空のシェルに戻します。`hc-tab-restore` は、そのタブで前に動いていた Claude Code・Antigravity CLI（agy）の会話を、同じタブ・同じ作業フォルダで再開します（Issue #119）。

## 使い方

Herdr app が戻ったら、どれか 1 つのタブで次を打ちます。

| したいこと | コマンド |
| --- | --- |
| 何をするかだけ見る | `hc-tab-restore --dry-run` |
| 戻す | `hc-tab-restore` |
| 手で終了した会話も戻す | `hc-tab-restore --all` |
| タブを選んで戻す | `hc-tab-restore t7 t9`（Herdr app のタブでない terminal も対象になる） |

出力は 1 タブ 1 行で、`送信`（再開のコマンドを送った）・`予定`（`--dry-run`）・`スキップ`（理由つき）・`失敗` のどれかです。送るコマンドは次のとおりです（作業フォルダと ID はシェル用に引用する）。

| 記録した起動の仕方 | 送るコマンド |
| --- | --- |
| Herdr app の「Claude Code」タブ（`hc-claude topic`） | `cd <フォルダ> && hc-claude topic --resume <session id>` |
| `claude` を手で起動 | `cd <フォルダ> && claude --resume <session id>` |
| Herdr app の「Antigravity」タブ（`hc-agy topic`） | `cd <フォルダ> && hc-agy topic --resume <会話の ID>` |
| `agy` を手で起動 | `cd <フォルダ> && agy --resume <会話の ID>` |

送らずに飛ばすタブ:

- シェル（`zsh`・`bash`・`fish`・`sh`）以外が前で動いているタブ（もう Claude Code・agy などが動いている）
- 手で終了した記録のタブ（`--all` で対象にする）
- 記録の作業フォルダが無いタブ（削除した worktree など）
- `keep` でないタブ、Herdr app のタブでない terminal（引数で指定したときは対象にする）
- `hc-tab-restore` を動かしているタブ自身（そのタブで打つコマンドを出すので、終わった後に手で打つ）

シェルの起動時に自動では戻しません。間違ったタブに送らないよう、手で 1 回打つ形にしています。

## 記録の仕方

hook がタブ（`HC_TERMINAL_ID`）ごとに `~/.local/state/hc-tab-restore/<tN>.json`（`XDG_STATE_HOME` があればその下、`HC_TAB_RESTORE_STATE_DIR` で変えられる）へ、会話の ID・作業フォルダ・起動の仕方・状態（`active` / `closed`）を書きます。書くときは一時ファイルから置き換えます。

| 誰が | いつ | 何をする |
| --- | --- | --- |
| Claude Code の hook（`~/.claude/settings.json`） | `SessionStart` | `active` で記録する |
| 同上 | `SessionEnd` | 記録と同じ会話で、終わり方（`reason`）が `other` 以外なら `closed` にする |
| agy の hook（`~/.gemini/config/hooks.json`） | `SessionStart`・`Stop` | `active` で記録する（stdout には `{}` だけを出す） |
| `hc-agy topic` | agy が終了コード 0 で終わった後 | `closed` にする |

- 記録しないとき: hc の外（`HC_TERMINAL_ID` が無い）、監督役・ワーカー（`HC_CLAUDE_ROLE` / `HC_AGY_ROLE` が `supervisor` / `worker`。`hc-supervisor` が別に扱う）、ID が英数字・`-`・`_` 以外を含むとき。
- hook は何があっても終了コード 0 で終わり、会話を止めません（壊れた入力、書けない状態フォルダでも）。
- Claude Code の `reason` が `other` のときに `closed` にしないのは、terminal ごと止められたセッションが `other` で終わるためです（`claude-token-metrics` の記録で、ワーカーの 682 件、トピックの 23 件が `other`、手で `/exit` したものは `prompt_input_exit`）。Herdr・WSL の停止で `closed` になると、既定では戻せなくなります。そのため、`other` で終わった会話は、タブがシェルに戻っていれば `hc-tab-restore` の対象になります（`--dry-run` で確かめられる）。
- agy の `Stop` でも記録するのは、agy の中で会話を切り替えたときに `SessionStart` が来るかを確かめていないためです（agy に入っている hook の説明は「新しいセッションの始めに 1 回」）。
- agy には `SessionEnd` が無いので、手での終了は `hc-agy topic`（Herdr app の「Antigravity」タブの起動コマンド。`.config/herdr-app/programs.json`）が見ます。terminal ごと止まったとき（SIGHUP など）は `hc-agy topic` も止まるので、`active` のまま残ります。

## 確かめていないこと

- 実機の Herdr の再起動の後に、タブで会話が再開されること（unit test は偽の `hc` で確かめた）。
- `hc send` を Herdr app のタブから動かしたときに、送った文に `<hc from=…>` の印が付かないこと。`hc-tab-restore` は送るときに `HC_TERMINAL_ID` を外していますが、hc がほかの方法で送り主を見分けるかは確かめていません。付いた場合は、シェルがその行を実行できずに終わるだけです。
- agy のサブエージェントの `Stop` が、サブエージェントの会話の ID で記録を上書きしないこと。
