# herdr-core で Claude Code を監督する

Herdr app（GUI）とスマホアプリの実行基盤である herdr-core（`hc`）に、監督役（supervisor）の Claude Code を 1 つ常駐させ、ワーカーの Claude Code を複数動かす構成です。人が張り付かなくても、ワーカーは commit・push・PR 作成まで止まらずに進みます。

TUI 版 `herdr` と herdr-core は別の実行基盤です。TUI で起動したエージェントは Herdr app にもスマホにも表示されません。既存の `herdr-codex-orchestrate`（TUI 用）はそのまま残しています。

経緯と判断の記録: Issue #26（#21・#25 を置き換え）。

## 考え方: 境界は WSL ディストリ

権限の境界を、Claude Code の sandbox（コマンドごと）ではなく WSL のディストリビューション単位に置きます。

- **dev**: エージェントと日常の開発用。Windows のドライブは見えず（VS Code 用の 2 ディレクトリだけ読み取り専用）、Windows のプログラムは起動できず、作業ユーザーは root になれません。作り方は [wsl-dev-distro.md](wsl-dev-distro.md)。
- **admin**（今の `Ubuntu-24.04`）: 秘密情報と dev の境界設定を管理します。エージェントは動かしません。

境界の内側では権限確認をしません。hc 上の監督役・ワーカーは、sandbox なし・`bypassPermissions` で動きます。そのうえで、取り返しのつかない操作だけを 2 か所で止めます。

| 層 | 担当 | 内容 |
| --- | --- | --- |
| 1 | dev ディストリ | Windows・root・admin のファイルに届かない（境界） |
| 2 | `PreToolUse` hook（[hc-permission](../.local/bin/hc-permission) `hook`） | 事故よけ。少数の危険操作を理由付きで deny する。allow・ask は返さず、判断を auto mode や監督役に回さない |
| 3 | GitHub の ruleset | force push をサーバー側で禁止する（下記「GitHub ruleset」） |

監督役は権限確認を代行しません。仕事は、判断と記録（仕様・設計を含めて 1 つに決めて `hc send` で返し、判断記録に残す）・ワーカーの起動・受理の 3 つです（[supervisor-prompt.md](../.config/herdr-core/claude/supervisor-prompt.md)）。

### 判断は監督役が決め、ユーザーは後から直す

権限確認がなくなったので、作業が止まるのは判断待ちのときだけです。そこでユーザーに事前承認を求めず、監督役が決めて進めさせ、決めたことを記録してユーザーが後から確かめて直す形にしています。

- ワーカーは仕様・設計の判断もユーザーに聞かず、`hc send supervisor` で相談します（skill の「ユーザーに確認する」も監督役への相談に読み替える）。
- ワーカーの監督役は、ワーカーを起動した親のセッションです。`hc-claude worker`・`hc-agy worker` が起動時に `hc ls --json` で親を調べ、親の名前が `supervisor` なら `supervisor`、それ以外（手動のセッションなど）なら親の address（例: `t1s8`）を `HC_SUPERVISOR_TARGET` に入れ、後者ではプロンプトに「`hc send supervisor` を `hc send t1s8` と読み替える」と足します。親が無い・もう居ない・調べられないときは `supervisor` です。`hc-permission` の案内文も同じ送り先を出します。
- 監督役は 1 つに決め、`~/.local/share/hc-supervisor/decisions.md` に `D-YYYYMMDD-HHMM` の ID で記録してから返します。記録は、普通の判断なら相手と「決定。理由」の 2 行です（ID・日時・判断者は `rec.py` が付ける）。取り消しにくい判断と、Issue の要求・Non-goals から外れる判断だけ、退けた案と影響と直し方を足します。
  - こうした理由: 2026-11-28〜12-05 の監督役の出力 2.79M トークンのうち、判断記録の追記が 23%・ボードの書き換えが 14% だった。直近 3 日の実測で、1 件 834 字の記録のうち相談・退けた案・影響と直し方が 37%。ユーザーの訂正は 616 件に 16 行。調査の提案「記録をモデルに書かせない。…判断記録は 1〜2 行にします」を、ユーザーが 2026-12-05 に「1-4 を subagent opus で進めてください」と承認した。
- 監督役が決めるのは作り方（設計、実装、データ形式、PR の分け方、頼まれた作業の中の順番）です。方針（何を目指すか、採否の基準、金や 1 回しか読めないデータの使い方）の根拠にできるのはユーザーが言ったことだけで、監督役やワーカーが Issue・docs に書いた方針は、ユーザーの発言と明記されていなければ根拠にしません。前の Issue・実験でエージェントが置いた条件も、次の Issue の根拠にしません。条件を守るための新しい仕組み・資源・手順も足さず、今ある物に足すいちばん単純な形を先に選びます。
- 監督役は、1 日の終わりかユーザーが区切りを言ったときに、3 行で報告します（地図の出口の条件に近づいたこと、近づかなかった作業とその理由、次の 1 手）。
- 方針がユーザーの発言から決まらないときも、監督役は止まらず、方針を仮定しません。候補・データ・先の長さ・執行の形・読む日・試す数を減らす条件は、ユーザーの発言（日付つき）を引けるものだけ書き、引けなければ書かずに広いほうで進めます。ユーザーへの質問は増やしません。
- 測り方の細目（計算の仕方、欠けの扱い、乱数の種など）は「こう測った」と書くだけです。対象リポジトリの文書・Issue には「監督役の仮定」「監督役の判断」と判断 ID を書きません。ID を書くのは判断記録・ボード・hc の通信・PR 本文の「監督役の判断」の節だけです。
- Issue を作る前に、別の agent（`/adversarial-review`）が本文を対象リポジトリの `AGENTS.md` と地図のユーザーの印の付いた行と照らし、ユーザーの発言を引けない狭める条件を外してから出します。ユーザーには聞きません。
  - こうした理由: 仮定に「要確認: あり」を付けてユーザーが後から直す形（2026-11-30 から）では、ユーザーの発言（2026-12-05）が「後から「これは違う」と言っても「そうですね」で終わり、生産性がない」だった。ID の付いた仮定が次の Issue で決まった事として引かれ、方針を縛っていた（mlbot-dev #522）。
- 監督役は、Issue を作る前・ワーカーを起動する前に、対象リポジトリの `AGENTS.md` と、それが指す道筋の地図（例: `docs/roadmap.md`）を読み、そこに書かれた作業の入口の決まりに従います。監督役は `~/.local/share/hc-supervisor` で動くので、対象リポジトリの `AGENTS.md` は自動では読み込まれません。
- ワーカーは PR 本文の「監督役の判断」の節に ID と決定を書きます。監督役は判断の件数を進捗ボードの「完了」の行に書き、ユーザーへの返事には判断 ID・記録やボードに書いたこと・返事待ちの一覧を入れません（ユーザーが求めたときと【確認】を除く）。返事は聞かれた 1 つに数行で、1 文目に成果が出たかを書きます。
  - こうした理由: ユーザーの発言（2026-12-05）「hentouga youryou wo enai kotoga huetekimasita」。12-03〜12-05 の返事は 1 回 500〜3,400 字で、答えのほかに判断の ID・記録やボードに書いた内容・返事待ちの一覧が毎回入っていた（Issue #88 の 6）。
- 直したいときは、監督役に「D-… は ○○ に直して」と頼みます。監督役は記録に訂正を追記し、動いているワーカーに伝えるか、直しのワーカーを起動します。訂正が方針に当たるときは、対象リポジトリの `AGENTS.md` の規約か地図にも 1 行で残します（同じ種類の判断が次に出たときに読めるように。判断記録への追記だけでは、次の判断に効かない）。
- ユーザーに回るのは、取り消しにくい外部操作（本番への deploy（監督役が【確認】に何が変わるか・戻し方を出し、ユーザーが chat で OK と言ったものをワーカーが dev から行う。[deploy.md](deploy.md)）、SA・IAM・API の変更（ユーザーが admin で行う。[infra-approval.md](infra-approval.md)）、課金が発生する操作、ユーザー以外の人に通知が飛ぶ操作など）と、事故よけ hook に止められた操作が必要なものだけです。自分のリポジトリでの Issue・PR の作成、頼まれた作業の再開や順番は監督役が決めます。

### なぜ sandbox をやめたか

- sandbox は「1 セッション・1 作業ディレクトリ」を前提にコマンドごとに境界を張る。複数セッションの運用では、hc の socket、共通の認証情報、`.claude/settings.json`・`.git/config` への書き込みなど、境界をまたぐことが本来の仕事なので、例外が増え続けた（`excludedCommands` はパイプでつなぐと効かない、`~/.gitconfig` と gh 認証が見えず commit・push が通らない、`.claude/settings.json` が読み取り専用で bind mount され merge が `Device or resource busy` で止まる）。
- それで守れていたのは「作業ディレクトリの外をうっかり壊さない」ことだけで、秘密情報の持ち出し経路は開いていた。
- 権限確認のグレーゾーンを監督役に回す設計では、監督役の文脈が積み上がり、結局ユーザーに判断を丸投げした。
- Claude Code 公式も、無人実行ではプロセス全体を container / VM で囲うこと、auto mode は境界ではないことを示している（https://code.claude.com/docs/en/sandbox-environments）。

### 採らなかった案

- フック → auto mode → ユーザーの 3 段（旧方針）: 段 1 を除外形式にすると auto mode に何も回らず、絞ると auto mode の確認が大量に出る。
- ホワイトリスト方式のフック: sandbox の例外を足し続けたのと同じ保守になる。
- srt（sandbox-runtime）: dotfiles が管理する `.bashrc` などを無条件に書き込み禁止にし、Linux では AF_UNIX ソケットの作成を一律に禁止して hc が止まる。beta。
- 別 Linux ユーザー: egress を制限できず、主流でもない。
- ワーカーごとのコンテナ: hc の socket、worktree の絶対パスの mount、認証の受け渡しが重い（次点）。

### 残るリスク（受け入れる）

- 同一 VM・同一カーネル。悪意ある脱出は対象外。
- egress は無制限。gh トークンのスコープも当面は限定しない（`repo`・`gist` を含む）ため、持ち出しや他リポジトリへの書き込みは技術的には可能。
- 境界の内側にある Claude の認証情報と、作業に必要な gh 認証はエージェントから見える。
- 同じ境界の中なので、ワーカーは hc 経由で他のセッションに干渉できる（プロンプトで禁じているだけ）。
- WSL2 のディストリは同じ VM でネットワークを共有するため、admin の `127.0.0.1` のサービスに dev から届く。admin には localhost のサービスを置かない。
- hook はコマンド文字列の検査なので、スクリプト経由などの回避は防げない（事故よけであり防御線ではない）。force push は ruleset でも止める（ブランチ削除は hook だけ）。
- 秘密情報の扱いは対象外（境界の外に置き、操作だけを中継する仕組みを別に用意する）。

## 構成

```
あなた（PC の Herdr app / スマホの Herdr アプリ / ssh + hc attach）
  │ 依頼・質問への回答
  ▼
supervisor（dev、role=supervisor、親なし）
  │ hc run … claude-worker[-sonnet]（--outlive-parent）  ▲ hc send supervisor（相談・報告）
  ▼                                                      │
ワーカー（dev、role=worker）── commit・push・PR まで止まらない
```

| ファイル | 内容 |
| --- | --- |
| [hc-claude](../.local/bin/hc-claude) | 監督役・ワーカーの起動ラッパー。`/etc/dotfiles-role` が `dev` のときだけ `claude --model <fable|opus|sonnet> --effort <high|medium> --permission-mode bypassPermissions --settings session-settings.json --disallowed-tools <役割が使わない道具> --append-system-prompt-file <role>-prompt.md` を exec し（外す道具は下記「使わない道具と skill を外す」）（effort は監督役 high・ワーカー medium。ワーカーは `hc-claude worker --effort <low|medium|high|xhigh|max>` で替えられる。下記「ワーカーの effort」。モデルは、監督役の既定が opus で `hc-claude supervisor --model fable` で fable、ワーカーの既定が opus で `hc-claude worker --model sonnet` で sonnet を選べる。下記「監督役のモデル」「ワーカーのモデル」）、それ以外（admin）では起動を拒否する |
| [hc-supervisor](../.local/bin/hc-supervisor) | 監督役の起動・状態表示・停止・作り直し。dev でだけ起動する |
| [hc-permission](../.local/bin/hc-permission) | 事故よけの deny リスト（`hook` / `check`） |
| [templates/claude-supervisor.md](../.config/herdr-core/templates/claude-supervisor.md) / [claude-worker.md](../.config/herdr-core/templates/claude-worker.md) / [claude-worker-high.md](../.config/herdr-core/templates/claude-worker-high.md) / [claude-worker-sonnet.md](../.config/herdr-core/templates/claude-worker-sonnet.md) | `hc run` のテンプレート（`command: hc-claude supervisor|worker`、Sonnet のワーカーは `hc-claude worker --model sonnet`、effort high は `--model opus --effort high`） |
| [claude/session-settings.json](../.config/herdr-core/claude/session-settings.json) | hc 上のセッションの設定（`defaultMode: bypassPermissions`、`additionalDirectories`（計測の記録。下記「作業ディレクトリの外の読み取り」）、`sandbox.enabled: false`、`PreToolUse` Bash → `hc-permission hook`、`SessionEnd` → `claude-token-metrics record`） |
| [claude/supervisor-prompt.md](../.config/herdr-core/claude/supervisor-prompt.md) / [worker-prompt.md](../.config/herdr-core/claude/worker-prompt.md) | 役割のシステムプロンプト |
| [herdr-app/mods/supervisor-board](../.config/herdr-app/mods/supervisor-board/main.js) / [layouts/board.json](../.config/herdr-app/layouts/board.json) | Herdr app の監督役ボード。`board` レイアウト（main の複製）で Changes パネルの中身をこの mod に替える |

- bypassPermissions・sandbox なしは **hc-claude で起動したセッション（監督役・ワーカー）だけ**です。Herdr app で手動で開いたセッションや VS Code の Claude Code は、各ディストリの `~/.claude/settings.json` のまま動きます。
- `--settings` は user / project の設定より上、managed より下で効きます。`skipDangerousModePermissionPrompt`（bypassPermissions の初回確認を出さない）は `--settings` からは効かないため、dev の `~/.claude/settings.json` に `setup-dev-distro.sh` が入れます。
- `permissions.blockReadsOutsideWorkingDirectories: true` を `~/.claude/settings.json` に入れている場合、どの scope からも外せません。ファイルツール（Read など）は作業ディレクトリの外で拒否され、Bash も `bypassPermissions` のまま許可の確認で止まることがあります。hc のセッションでの扱いは下の「作業ディレクトリの外の読み取り」。
- 報告先は名前の `supervisor` に固定しています。監督役を作り直しても、ワーカーの報告は新しい監督役に届きます。

### 作業ディレクトリの外の読み取り

`~/.claude/settings.json` の `permissions.blockReadsOutsideWorkingDirectories: true` は、手動のセッションで作業ディレクトリの外を読ませないための設定です。hc のセッションも同じファイルを読むので、`bypassPermissions` でも次のように止まります（Issue #44。#17 の実機確認ではワーカーが約 10 回止まり、そのたびに監督役が `hc keys` で答えた）。

- ファイルツール（Read・Grep・Glob）: 作業ディレクトリの外は拒否。
- Bash（sandbox なしの hc のセッション）: 作業ディレクトリの外の path を引数・リダイレクト先に書いたコマンド、実行時に決まる path（シェル変数、`$(…)`、`xargs`）、インタープリタへのその場のコード（`python3 -c`、`python3 -` とヒアドキュメント、`bash -c` など）、解析器が追えないコマンド（`cd` を何度もする、サブシェル）、安全と分からない環境変数の前置き、許可リストにない `sed` のスクリプトは、許可の確認（ask）になる。この確認は auto mode の分類器でも通せず、sandbox がこの block を強制しているときだけ出ない。hc のセッションは sandbox なし（上記「なぜ sandbox をやめたか」）なので出る。

hc のセッションでの扱い:

| 方法 | 採否 | 根拠 |
| --- | --- | --- |
| `session-settings.json` で `blockReadsOutsideWorkingDirectories: false` | 採らない（効かない） | settings reference の Scope: "A `true` in any file applies"、`false` は "the same as unset; the block still applies if another file sets `true`"。settings の "Exceptions to managed settings precedence" でも `true` from any scope（v2.1.257 以降） |
| `session-settings.json` の `permissions.additionalDirectories` で計測の記録を足す | 採る | settings の "Lists merge instead of overriding"（リストは設定ファイルの間で足し合わされる。ユーザー設定の `additionalDirectories` は消えない）。`--settings` は user・project・local より上、managed より下。block の対象外になる作業ディレクトリから除かれるのは、リポジトリの設定（`.claude/settings.json` と追跡された `.claude/settings.local.json`）が足したものだけ |
| `hc-claude` の引数に `--add-dir` | 採らない | 対話セッションで信頼されていないフォルダを足すと、先に信頼の確認を出す（permissions の Working directories の注、v2.1.326 以降）。ワーカーが起動時に止まりうる。足したフォルダの `.claude/skills` なども読み込む |
| hc のセッションで sandbox を有効にする | 採らない | #26 の判断（上記「なぜ sandbox をやめたか」）と逆になる |

足したのは `~/.claude/projects`（transcript）、`~/.local/share/claude-token-metrics`（トークン記録）、`~/.local/share/hc-supervisor`（監督役の判断・ボード・handoff）、`~/.local/state/agent-handoffs`（ワーカーの handoff。`agent-handoff-dir` の保存先、#97。`XDG_STATE_HOME` を既定から変えた環境では追従しないので、その場所を足し直す）の 4 つです。ユーザー設定（リポジトリ版 `.claude/settings.json`）は変えないので、手動で開いたセッションの読み取りの制限は弱まりません。`tests/test_hc_claude.sh` が、`session-settings.json` の `additionalDirectories` がこの 4 つだけであること、ユーザー設定の block が `true` のままであることを検査します（`hc-claude` が `--add-dir` を渡さないことは、起動引数の完全一致の検査で確かめています）。

`additionalDirectories` では、実行時に決まる path・その場のコード・解析器が追えないコマンドの確認は消えません。ワーカーには [worker-prompt.md](../.config/herdr-core/claude/worker-prompt.md) の「作業ディレクトリの外を読む」で、集計を scratchpad のスクリプト 1 本にして変数も `cd` もない 1 コマンドで実行する、`sed -i` ではなく Edit ツールを使う、などの書き方を指示しています。スクリプトで読むのも作業ディレクトリと上の 3 つだけにし、それ以外の外を読む必要があるときは監督役に相談させます。

根拠（2026-11-22 に確認、Claude Code 2.1.330）: [settings](https://code.claude.com/docs/en/settings)（"Lists merge instead of overriding"、"Exceptions to managed settings precedence"、`--settings` の位置）、[settings reference](https://code.claude.com/docs/en/settings-reference)（`permissions.additionalDirectories`、`permissions.blockReadsOutsideWorkingDirectories`、"Let one directory through the read or write block"）、[permissions](https://code.claude.com/docs/en/permissions)（"Working directories"、"Block file-tool reads and writes outside the working directories"）。Bash の確認の種類は、インストール済みの 2.1.330 のメッセージ（"names a path that is computed at run time"、"runs inline code"、"a command the shell parser cannot analyze asks the person"）で確かめました。

### 事故よけの deny リスト

`hc-permission check '<コマンド>'` で判定を確かめられます。ルールを変えるときは `hc-permission` を編集し、`tests/test_hc_permission.py` に例を足します。

- 止めるもの: `sudo` / `su`（パスワード待ちで止まるため）、force push、リモートのブランチ・tag の削除と mirror push、`git reset --hard`、`git clean -f`、`git branch -D`、`git stash drop|clear`、`filter-branch` などの履歴書き換え、`git config --global|--system`、`gh repo delete|archive|rename|edit`、`gh release delete`、`gh secret|variable|ssh-key|gpg-key`、`gh auth logout|refresh|switch|token|setup-git`、`gh api` の DELETE と ruleset・ブランチ保護の変更、パッケージ・イメージの公開、`tofu` / `terraform` の直接の `apply`・`destroy`・`import`・`refresh`・`taint`・`untaint`・`force-unlock`・`state rm|mv|push|replace-provider`・`workspace delete`（`~/gcp-infra/bin/iac-plan` で plan を出し、ユーザー確認後に `iac-apply` を使う。`plan -destroy` や `state list` など適用しないものは通す）、`rm` での `/`・`~`・`$HOME`（`"$HOME"`・`"${HOME}"` の引用符付きも。引用符の中の `~` と `'$HOME'` はシェルが展開しないので止めない）・`.`・`..`・`*`、`curl … | sh`、システム操作、`dd of=/dev`、`crontab -r`、`chmod 777`。
- シェルだけの terminal への `hc send`（2026-12-06）: コマンドに `hc send <送り先>` があるときだけ、`hc get <送り先> --json` で送り先を調べ（全体で 2 秒まで）、エージェントの状態が無く前面が引数なしのシェル（`hc-supervisor` の `bare_shell` と同じ判定）なら、文面にかかわらず止めます。文面がシェルにコマンドとして実行されるためです。理由には、監督役に送れないときの決まり（[worker-prompt.md](../.config/herdr-core/claude/worker-prompt.md)：送ろうとした報告をそのまま最後の発言として画面に書き、ターンを終える）を添えます。調べられない（`hc` が無い・失敗・時間切れ）ときや、状態は無いがシェルだけではない（起動の途中など）ときは通します。
- 止めないと決めたもの（ユーザー、2026-12-06）: `git restore .`、`git checkout -- .`、`git worktree remove --force`。
- 止めないもの: main への直接 push（dotfiles は main へ push する規約）、`gh pr merge`（ruleset で守る）、秘密情報のパターン（境界の外の話）、`hc keys` / `hc send --force`（同じ境界の中の干渉は許容）。
- 照合しない文字（2026-12-06）: 実行されない文字の中の語には反応しない。空白を含む引用符の中、heredoc の本文、コメント、`echo`・`printf`・`grep`・`rg` の引数、`hc send` の文面です。ただし、コマンドの中に文字を実行しうる物（シェル・インタープリタ・`uv run`・`hc run`/`keys` などの一覧にないコマンド、パスで呼ぶコマンド、引用符の中や区切りが引用符なしの heredoc の中のコマンド置換、`git -c`・`--upload-pack`・`rg --pre` など）が 1 つでもあれば、今までどおり文字列全体で照合します。`hc send` の文面を照合しない代わりに、送り先がシェルだけの terminal なら送信そのものを止めます（上記）。

拒否されたセッションにはエラーが返るだけで、止まりません。ワーカーは別の方法を取るか、監督役に相談します。

### 使わない道具と skill を外す（開始時の固定部分）

道具の定義と skill の一覧は、要求のたびに文脈の先頭に入ります。hc 上のセッションでは使わない物を外して、この固定部分を減らします（2026-12-06）。手動で開くセッション（`~/.claude/settings.json`）は変えません。

- 道具: `hc-claude` が役割ごとに `--disallowed-tools` を渡します。ワーカーは `AskUserQuestion`（ユーザーに質問しない）、予約（`Cron*`・`ScheduleWakeup`・`RemoteTrigger`）、通知・フィードバック、plan mode、worktree の出入り、`ListAgents`、成果物・文書の MCP（`mcp__claude-artifacts`・`mcp__claude_ai_Claude_Docs`）などを外します。監督役は `SendFeedback`・`ScheduleWakeup`・`Artifact`・`DesignSync` と、成果物・文書の MCP だけを外します（`AskUserQuestion`・`CronCreate` などは使うので残す）。一覧は `hc-claude` と `tests/test_hc_claude.sh` にあります。`--disallowed-tools` は値を複数取り、後ろの依頼文まで道具名として読むので、別のオプションの前に置きます。
- skill: `session-settings.json` の `skillOverrides` で、両方の役割から `anthropic-skills:*`、成果物・デザイン・設定変更・予約などの skill を `off` にします。`~/.claude/skills` の skill（`git-commit`・`pr-description`・`session-handoff` など）と `code-review`・`simplify`・`verify`・`debug` は残します。

測った数字（新しい対話セッションの最初の要求の `input_tokens` + `cache_creation_input_tokens` + `cache_read_input_tokens`。`tmux` で `claude` を起動し「ok とだけ返す」依頼を 1 回送った値。前は main の設定、後はこの変更の `hc-claude`）:

| 役割 | 前 | 後 |
| --- | --- | --- |
| ワーカー（opus） | 44,784・49,203 | 27,050・27,514 |
| 監督役（fable） | 63,275・63,284 | 41,691・42,155 |

`claude -p` では道具の一覧が対話と違う（`AskUserQuestion`・成果物の MCP などが無い）ので、対話セッションで測ります。

### トークン記録と文脈の扱い

hc 上の監督役・ワーカーでは、`session-settings.json` の hook でトークン記録が動きます（Issue #30）。`~/.claude/settings.json` に同じ hook が入っているかどうかに関係なく動きます。

| 何を | hook | 結果 |
| --- | --- | --- |
| トークン記録 | `SessionEnd` → [claude-token-metrics](../.local/bin/claude-token-metrics) `record` | セッションの終了時に `~/.local/share/claude-token-metrics/sessions.jsonl` へ 1 行追記する（`cwd` はそのセッションの作業ディレクトリ。`git.repo`・`git.branch`・`hc.terminal`・`hc.role`（`hc-claude` が export する `HC_CLAUDE_ROLE`）も入る）。`claude-token-metrics report` で一覧、`report --by task` で Issue ごとにまとめて見られる。詳しくは [claude-token-metrics.md](claude-token-metrics.md) |

- 文脈の大きさでは、handoff も監督役の作り直しもワーカーの引き継ぎもしません。作業の途中は Claude Code の自動 compact に任せ、handoff は作業の区切り（ワーカーは `【完了】` / `【中断】`、監督役はユーザーが頼んだ依頼の区切り）でだけ行います（ユーザー、2026-12-09。Issue #105。規約の正本は `.claude/CLAUDE.md` の「セッションの引き継ぎ」）。
- それまで使っていた文脈の閾値と上限の警告 hook、ワーカーの引き継ぎ（文脈の区切りで新しいワーカーに続きをさせる仕組み）、監督役の自動要約の試行は、Issue #105 で外しました。閾値の決め方の実測は Issue #61、自動要約の試行の結果は https://github.com/taguch1s/dotfiles/issues/88#issuecomment-7501105966 にあります（仕事の要求 1 つあたりの費用は、作り直す形より自動 compact で続ける形が低かった）。
- hook は失敗してもセッションを止めません（record は `|| true`）。

#### ユーザー設定と同じ hook を置いている理由

リポジトリ版 `.claude/settings.json`（`~/.claude/settings.json` の元）にも同じ hook があります。hc のセッションでは `~/.claude/settings.json` と `--settings` の両方が読まれますが、Claude Code は同じ hook（同じ command 文字列）を複数の設定ファイルに書いても 1 回だけ実行します（公式ドキュメント hooks の "If you define the same handler in more than one settings file, it runs once."。project 設定と `--settings` の組み合わせでは 1 回だけ動くことを実機で確認済み）。そのため command 文字列をユーザー設定と 1 文字も違わないように揃えています（`~/.local/bin/x` と `"$HOME/.local/bin/x"` は別の hook として両方動く）。`tests/test_hc_claude.sh` が両方のファイルの command 文字列が一致することを検査します。

両方に置くのは、`~/.claude/settings.json` が古いまま（同期前）の端末でも hc のセッションでは確実に動かすためです。もし二重に動いても、`sessions.jsonl` に同じ `session_id` の行が 2 行増えるだけです（`report` は後の行を採用する）。

#### 実機で確かめる（dev）

タスク単位の記録（#48）は、Issue のワーカーを 1 件動かして確かめます。

```bash
# ワーカーの SessionEnd の後（監督役がワーカーの terminal を閉じた後）
tail -n 1 ~/.local/share/claude-token-metrics/sessions.jsonl | python3 -c 'import json,sys; r=json.load(sys.stdin); print(r["git"], r["hc"])'
# git.repo・git.branch（feature/issue-<n>-…）、hc.role = worker、hc.terminal（tN）が入る
claude-token-metrics report --by task --since "$(date +%F)"   # <repo>#<n> の行が出る（監督役は supervisor の行）
```

`make link` で `~/.local/bin/claude-token-metrics` がリンクされている必要があります。

### handoff の置き場所

- ワーカーは依頼の完了・中断で報告して終わり、次の依頼は監督役が新しいワーカーで起動します。途中で引き継ぎはしません。
- handoff（監督役が依頼の区切りで書く物を除く）は `issue-development-workflow` / `session-handoff` の形式（`workflow-progress/v1`）のまま、worktree で `agent-handoff-dir --create` が出す場所（`${XDG_STATE_HOME:-~/.local/state}/agent-handoffs/<リポジトリ名>/<worktree のディレクトリ名>`、Git 管理外）に置きます（#97。それまでの `git rev-parse --git-path codex-handoffs` は、Claude Code の worktree 隔離で書けなかった）。

### 監督役のモデル

- 監督役のモデルは Opus（既定）か Fable で、起動のときに選びます（ユーザーの判断、2026-12-12。2026-11-27 から fable だったのを戻した）。
- `hc-supervisor start --model <opus|fable>` で選びます。opus はテンプレート `claude-supervisor`、fable は `claude-supervisor-fable`（`hc-claude supervisor --model fable`）で起動し、terminal のラベル `model` に残します。`hc-claude` は、許可しない名前を警告して opus で起動します。
- 監督役が fable のとき、`hc-claude` は `--fallback-model opus` を足します。過負荷やモデルが使えないときは、そのターンだけ Opus に切り替わります。[docs の Fallback model chains](https://code.claude.com/docs/en/model-config) は rate-limit・billing のエラーでは切り替わらないとしているので、使用上限では切り替わらない見込みです。opus の監督役とワーカーには足しません。この変更より前に起動した監督役には、`hc-claude` を起動し直す（`hc-supervisor stop` → `start`）まで効きません。
- 監督役が fable で使用上限に当たって止まると、Claude Code の `StopFailure` hook（`session-settings.json`、matcher `rate_limit`）が `hc-supervisor on-limit` を呼び、引き継ぎを頼まずに opus で作り直します（`restart --after-limit`。同じ terminal のまま、最初の依頼は `【上限で作り直し】`）。opus の監督役とワーカーでは作り直しません。どちらも `~/.local/share/hc-supervisor/restart.log` に `on-limit:` の行を残します。Fable に戻すのは自動にしないので、上限が戻ったら手で `hc-supervisor restart --model fable` を実行します（#82）。
- `hc-supervisor restart --model <opus|fable>` は、同じ terminal のままモデルも替えます（`<状態>/<tN>.model` に名前を書き、`hc-claude` が起動し直す claude に渡す）。`--model` を付けなければ、いまのモデルのままです。terminal を作り直す場合は、ラベル `model`（無い・不正なら opus）で起動します。
- モデルを選べるようになる前に起動した監督役は、同じ terminal のままではモデルを替えられません（古い `hc-claude` が動いているため）。`hc-supervisor stop` → `hc-supervisor start --model ...` で起動し直します。

### ワーカーのモデル

監督役は、ワーカーを起動するたびにモデル（Opus / Sonnet）を選びます（Issue #33）。既知パターンの局所変更を単価の安い Sonnet に回し、1 セッションあたりの使用量を下げるためです。監督役自身は判断の質を優先して Opus のままです。

- 選び方の正本は [supervisor-prompt.md](../.config/herdr-core/claude/supervisor-prompt.md) の「モデルの選び方」です。`issue-development-workflow` の経路の見立てで、Full → Opus、Compact / Fast → Sonnet、迷ったら Opus。Sonnet で同じ作業が 2 回うまくいかなければ（失敗・ブロック・差し戻し）、Sonnet で続けずユーザーに報告し、Opus で起動し直すことを推奨します。
- 起動: Full の経路の Opus は `claude-worker-high`（effort high、ラベル `effort=high` も付ける。[effort-trial.md](effort-trial.md)）、ほかの Opus は従来どおり `claude-worker`、Sonnet は `claude-worker-sonnet` テンプレート（`command: hc-claude worker --model sonnet`）で起動し、どちらもラベル `model=<opus|sonnet>` と、経路の見立ての `route=<Fast|Compact|Full|->` を付けます。`hc run` は呼び出し元の環境変数を terminal に渡さないので、モデルは環境変数ではなくテンプレート（= `hc-claude` の引数）で渡します。
- `hc-claude worker --model <名前>`: 役割の直後に置きます。許可は `opus` と `sonnet` だけで（Claude Code の `--model` が受け付ける別名。`claude --help` で確認）、それ以外は警告して opus で起動します（起動は止めない）。`--model` を付けなければ opus で、従来の挙動と同じです。監督役（`hc-claude supervisor`）への `--model` は警告して無視します。
- 比べ方: 動いているワーカーのモデル・経路はボードがラベルから出し、監督役は「完了」に `[<モデル> / <経路>、差し戻し <回数>]` を書き、ワーカーは PR 本文に `ワーカー: <モデル>（監督役の見立て: <経路>）` を書きます。Issue 1 件あたりのコストは `claude-token-metrics report` の `by_model` で、完了率と差し戻しの回数は PR とボードで、Opus の作業と比べます。単価・使用率の換算は推測で決めず、#20 の calibrate（`by_model`）の実データで確かめます。

### ワーカーの effort

ワーカーの effort は既定で medium です（`hc-claude` が `--effort medium` を渡す）。effort を変えた方がよいかを数字で確かめるため（Issue #53）、ワーカーだけ起動時に effort を指定できます。試行のやり方と比べ方は [effort-trial.md](effort-trial.md) にあり、起動時には読みません。

- `hc-claude worker --effort <値>`: 役割の直後に置きます（`--model` とはどちらの順でもよく、`--effort=<値>` も可）。許可は `claude --effort` が受け付ける `low` `medium` `high` `xhigh` `max` で、それ以外は警告して medium で起動します。付けなければ medium で、今までと同じです。監督役（`hc-claude supervisor`）への `--effort` は警告して無視します（high のまま）。
- 起動: effort ごとのテンプレートは作りません。指定するときは `hc run` の `--` の後に `hc-claude worker --model <opus|sonnet> --effort <値>` を書き、ラベル `effort=<値>` を付け、依頼文の先頭にテンプレートの本文の一文を入れます（例は effort-trial.md）。
- 記録: `claude-token-metrics` が、リクエストごとの effort（`by_effort`）、セッションの `effort`、hc のラベル（`hc.labels`）を残します。比べる表は `claude-token-metrics report --by effort`（[claude-token-metrics.md](claude-token-metrics.md)）。

### ワーカーの同時数

監督役が同時に動かすワーカーの数は、固定の上限ではなく、起動の直前のホストの資源から決めます（Issue #54）。以前は監督役のプロンプトに「既定で 3 つまで」とあるだけでしたが、3 つ動かしても CPU は 25% 程度で、メモリが 90% 程度まで使われていました。dev と admin は同じ WSL2 VM（[`windows/.wslconfig`](../windows/.wslconfig): memory 10GB、swap 4GB、論理 CPU 20）を共有し、`/proc/meminfo` は VM 全体の値なので、admin の Docker なども差し引かれた空きで決まります。

`hc-supervisor capacity [--json]`（読み取りだけ。admin でも使える）が、今あと何個ワーカーを起動してよいか（`slots`）と、効いている制約（`limit_by`）、根拠の値を出します。

| 制約（`limit_by` の名前） | 式 | 入力 |
| --- | --- | --- |
| `memory` | `floor((MemAvailable − reserve) / worker_mem)`、`reserve = max(reserve_min, MemTotal × reserve_pct)` | `/proc/meminfo` |
| `memory_pressure` | `some avg10 > psi_limit` なら 0、それ以外は制約なし | `/proc/pressure/memory`（無ければ無視） |
| `cpu` | `floor((nproc × cpu_target − load1) / worker_cpu)` | `/proc/loadavg`、`nproc`（CPU affinity の数） |
| `max_workers` | `max_workers − 動いている role=worker の数` | `hc ls --json`（`state` が `finished` のものは数えない） |

`slots = max(0, min(各制約))`。`limit_by` は最小の値を出した制約で、同じ値の制約が複数あればカンマで並べます。

| 値 | 既定 | 環境変数（監督役の環境） |
| --- | --- | --- |
| `worker_mem`（1 ワーカーのメモリの見積もり） | 1536 MiB | `HC_SUPERVISOR_WORKER_MEM_MB` |
| `reserve_min`（予約の下限） | 1536 MiB | `HC_SUPERVISOR_MEM_RESERVE_MB` |
| `reserve_pct`（予約の MemTotal に対する割合） | 15 | `HC_SUPERVISOR_MEM_RESERVE_PCT` |
| `worker_cpu`（1 ワーカーの CPU の見積もり） | 1.0 | `HC_SUPERVISOR_WORKER_CPU` |
| `cpu_target`（使ってよい CPU の割合） | 0.8 | `HC_SUPERVISOR_CPU_TARGET` |
| `psi_limit`（メモリの PSI の閾値） | 10 | `HC_SUPERVISOR_PSI_MEM_LIMIT` |
| `max_workers`（資源に関係ない上限） | 8 | `HC_SUPERVISOR_MAX_WORKERS` |
| 値が読めない制約の slots | 1 | `HC_SUPERVISOR_FALLBACK_SLOTS` |

- 値が読めないとき（`/proc` が読めない、`hc ls --json` が失敗する・形が違う）は、その制約を安全側の値（既定 1）にし、`unknown` と理由を出して終了コード 0 で終わります。使えない環境変数の値（数でない、負）は既定値にして `notes` に出します。
- 既定値の根拠: Claude Code 1 セッションは常駐で 0.5〜1GB、テストや `uv sync` の間はさらに増えるので、1 ワーカー 1.5GiB と見積もります。10GB の VM では MemTotal が約 9.7GiB で、予約は 1.5GiB（15% の 1.46GiB より下限が大きい）です。空きが 5.2GiB なら `memory` は 2、3 ワーカーでメモリ 90% 程度（空き約 1GiB）なら 0 になります。CPU は 20 × 0.8 = 16 から load1 を引くので、普段は効きません。
- 変え方: capacity は監督役が Bash ツールで実行するので、上の環境変数は Bash ツールが読み込むシェルの設定（dev の `~/.zshrc` など）に `export` で書き、`hc-supervisor restart` で監督役を作り直して反映します（`hc run` は呼び出し元の環境変数を terminal に渡しません）。試すだけなら `HC_SUPERVISOR_WORKER_MEM_MB=1024 hc-supervisor capacity` のように前に付けます。重い処理を遠隔に回して 1 ワーカーあたりの使用量が下がったら、`HC_SUPERVISOR_WORKER_MEM_MB` を下げます。
- 監督役の使い方（[supervisor-prompt.md](../.config/herdr-core/claude/supervisor-prompt.md) の「同時に動かす数」）: 起動の前に capacity を 1 回測り、`slots` 個まで続けて起動します。起動直後のワーカーはまだメモリを使っていないので、続けて起動する間は測り直しません。足りない分は進捗ボードの「次にやること」に `待機（<limit_by>）` で並べ、ワーカーが終わって `hc wait --children any` から戻ったときに測り直します。空きを待つポーリングはしません。ワーカーの自動停止・自動起動はしません（判断は監督役）。
- 検証用: `HC_SUPERVISOR_PROC_DIR`（`/proc` の代わり）と `HC_SUPERVISOR_NPROC`（CPU の数）で入力を差し替えられます。`tests/test_hc_supervisor.sh` が、偽の `/proc` と偽の `hc ls --json` で各制約が効く場合と値が読めない場合を確かめます。

### 報告・相談の形と受理の確認

監督役は、メッセージが届くたびに自分の文脈（実測で平均 80k〜109k）を読み直します。監督役のコストは、ほぼ「リクエスト数 × 平均文脈」なので、ワーカーからのメッセージの数と長さ、受理での確認の回数を減らします（Issue #34）。相談の禁止や回数の上限は設けません（判断の質を下げないため）。

- ワーカー（[worker-prompt.md](../.config/herdr-core/claude/worker-prompt.md) の「報告と相談の形」）: 監督役に送るのは `【相談】`・`【完了】`・`【中断】` だけで（文脈の区切りの引き継ぎは Issue #105 で外した）、途中経過は送りません。相談は同じ Unit の論点を番号付きで 1 通にまとめ、回答に左右されない作業は待たずに進めます。完了・中断の報告は `PR:`・`checks:`・`open:`・`decisions:`・`details:` の各 1 行で、長い内容はファイルに書いて `details:` に path を書きます。相談・報告・依頼文・引き継ぎ書は人が読まないので、英語の `key: value` で書きます（合図の語 `【…】` は日本語のまま。Issue #83）。
- 監督役（[supervisor-prompt.md](../.config/herdr-core/claude/supervisor-prompt.md) の「待ち方」「受理時の確認の型」）: 待つのは `hc wait --children any --timeout 580`（Bash の timeout 600000）だけで、`reason: timeout` では何も読まずに待ち直します。既定の 180 秒では何も起きずに戻る回が多かった（11-28〜12-05 の監督役の `hc wait` 507 回のうち 371 回）ため、Bash の上限 10 分の手前まで延ばしました。報告・相談と `blocked`・`error`・終了の知らせは待たなくても入力として届きますが、報告なしでターンが終わったことは `hc wait` でしか分からないので、ターンを終えて待つ形にはしていません（Issue #87）。受理では、`gh pr view --json state,isDraft,mergeable,headRefOid,body,statusCheckRollup` と `git -C <worktree> status`・`log` を 1 回の Bash 呼び出しで出し、要る値だけを確かめます（実測は省きません）。`hc read` で画面を読むのは、報告が欠けたときだけです。複数の論点がある相談には、論点ごとに判断記録を残して 1 通で返します。

### フォルダ信頼（trust）

trust は git リポジトリのルートに付き、worktree はメイン checkout のルートを使います。リポジトリごとに 1 回 trust すれば、そのリポジトリの worktree では出ません。dev は admin の `~/.claude.json` を複製するので、既存のリポジトリは trust 済みです。新しいリポジトリで出たら、Herdr app かスマホで「Yes, I trust this folder」を選びます（既定は「No, exit」）。`$HOME` で起動したときの trust は保存されません。

## 導入（dev で行う）

前提: [wsl-dev-distro.md](wsl-dev-distro.md) の手順で dev を作り、`verify-dev-boundary.sh` がすべて OK であること。

```bash
make link          # hc-claude・hc-supervisor・hc-permission・テンプレート・役割ファイルをリンク
hc templates       # claude-supervisor / claude-worker / claude-worker-high / claude-worker-sonnet が出ることを確認
hc-supervisor      # 監督役を起動。Herdr app のタブから実行すると、そのスペースに「supervisor」タブが出る
hc-supervisor status
hc-supervisor resources  # この PC・Modal・Colab の資源（ボードの「資源」の表と同じ）
hc-supervisor board  # 進捗ボードを表示（どのセッションからでも）。--brief で「あなたの対応待ち」「次にやること」「進行中」だけ
hc-supervisor board line '<先頭>' ['<行>'] [--due 日付] | board add <節> '<行>' [--due 日付] | board set <節> < 行  # 監督役がボードの 1 か所だけを書き換える
hc-supervisor board check  # 古い行だけを理由付きで 1 行ずつ出す（書かない）
hc-supervisor check-handoff  # 監督役の引き継ぎがひな形（見出し・順番・6 KB 以下、ワーカーの一覧を入れない）どおりか確かめる
hc-supervisor stop # 止める（ワーカーは止まらない）
hc-supervisor restart  # 引き継ぎを書かせてから、同じ terminal の中で Claude Code を起動し直す（プロンプトや設定の変更を反映する）
hc attach supervisor   # 端末から見る場合。Ctrl+\ で離れる（止まらない）
```

初回は監督役の cwd（既定は `~/.local/share/hc-supervisor`）で trust のダイアログが出ます。↓ で「Yes, I trust this folder」を選んでから Enter を押してください。

Herdr app の端末での貼り付けは **Ctrl+Shift+V**（または右クリック）です。Ctrl+V は zsh で「次のキーを文字として入れる」になり、続けて Enter を押すと `command not found: ^M` になります。

### 旧構成（#21・#25）からの移行

1. 各ディストリ（admin・dev）の `~/.claude/settings.json` の `hooks.PermissionRequest` から、`hc-permission hook-worker` を呼ぶエントリを消す。旧 hook 名は何もしない（no-op）ので、消し忘れても動作は壊れません。
   ```bash
   python3 -m json.tool ~/.claude/settings.json >/dev/null && echo OK
   ```
2. 古いリンクを消す（`make link` は消えたファイルのリンクを片付けません）。
   ```bash
   rm -f ~/.local/bin/hc-supervisor-watch \
     ~/.config/herdr-core/claude/worker-settings.json \
     ~/.config/herdr-core/claude/supervisor-settings.json
   ```
3. admin で動いている監督役と watcher を止める（admin の端末で `hc kill supervisor-watch; hc kill supervisor`）。この変更を pull した後は、admin の `hc-supervisor` とテンプレートは起動を拒否します（`/etc/dotfiles-role` がないため）。動いている監督役はそのまま動き続けますが、権限代行の仕組み（watcher・`hc-permission show` / `approve`）はなくなっています。
4. `~/.local/state/hc-supervisor/`（旧構成の保留要求・監査ログ）は不要です。中身を見て消してかまいません。

## 使い方

- ワーカーを頼む: Herdr app かスマホで `supervisor` を開き、「~/mlbot-dev の Issue #12 と #13 を /issue-development-workflow で PR 作成まで進めて」のように頼みます。監督役はワーカーを `--outlive-parent` で起動し、結果を実測で確かめて報告します。
- ワーカーの文脈が大きくなっても、引き継ぎはしません。作業の途中は自動 compact で続け、依頼の完了・中断で報告して終わります（Issue #105）。
- ワーカーが判断に迷うと `hc send supervisor` で相談が届き、監督役が仕様・設計を含めて 1 つに決めて返し、`~/.local/share/hc-supervisor/decisions.md` に記録します。後から見るときは監督役に「判断記録を見せて」と頼むか、ファイルを直接開きます。取り消しにくい外部操作と hook に止められた操作が必要なものだけ、監督役のタブに「【確認】…」として質問が出ます。本番への deploy の【確認】に chat で OK と返すと、ワーカーが dev から deploy し、監督役が結果を報告します（[deploy.md](deploy.md)）。SA・IAM・API の変更の【確認】には admin で貼って実行する手順があります（[infra-approval.md](infra-approval.md)）。
- 手動セッション: Herdr app で新しいタブを開いて使えます。権限確認は `~/.claude/settings.json` のとおりで、監督役は関与しません（相談したいときは `hc send supervisor`）。タブのコマンドを `hc-claude topic` にすると、`/topic <ここまで>` で書いた目標までは自動 compact で進み、目標が済んだ後に新しい目標が来ると、同じタブで新しいセッションに起動し直します（[topic-sessions.md](topic-sessions.md)、Issue #95、#105）。
- 監督役の作り直し（`hc-supervisor restart`）: プロンプトや設定を変えたときは、監督役に「再起動して」と頼むか、端末で `hc-supervisor restart` を実行します。ワーカーとのやり取りを止めずに入れ替わります。
  1. 動いている監督役が、回答待ちの相談・未回答の質問・次にすること・状態を `~/.local/share/hc-supervisor/handoff.md` に書く（端末から実行したときは `【再起動の準備】` の依頼が届き、書き終えるまで最大 10 分待つ）。書かれなければ何も止めずに終わる。引き継ぎは決まった見出しの 6 KB までのひな形で毎回まっさらから書き（前の物を写さない。どの回でも同じ使い方・注意はプロンプトの「道具と hc の要点」にある）、`hc-supervisor check-handoff` で確かめる。崩れていれば、監督役自身の実行では作り直さず理由を出し、端末からの実行では作り直して警告を出す（#80）。
     - モデルに書かせずに分かることは、`hc-supervisor restart` が作り直す直前に `~/.local/share/hc-supervisor/handoff-auto.md` に書く（Issue #87。引き継ぎを 38 KB から 3.5 KB に縮めた後、作り直しで、ユーザーが直前の会話で出した案が失われたため）。中身は、ワーカーの一覧（`hc ls --json` の `role=worker` の名前・tN・cwd・ラベル `model`・`route`・状態）、直近 24 時間の判断（`decisions.md` の ID と「決定」の行。新しい 20 件、1 件 200 字まで）、ユーザーとの直近の会話（ユーザーが打った直近 5 件の発言と、それぞれへの監督役の最後のテキストの返答を原文のまま。古い順）。会話は監督役の起動フォルダ（hc の `cwd`）の `~/.claude/projects/<フォルダ>/` のいちばん新しい `.jsonl`（作り直す直前の監督役の物）から取り、5 件に足りなければ前の監督役の `.jsonl` からも足す。`<hc …>` で届いた他のセッションの文とそれへの返答、hook と system-reminder の文、tool の結果、`hc-supervisor` が送る依頼文（「監督を開始してください。」「【再起動の準備】」「【上限で作り直し】」）は入れない。読めない部分（hc が使えない、transcript・`decisions.md` が無い）は理由を書いて残りを書き、ファイル自体を書けなくても警告を出して作り直しは続ける。件数は `HC_SUPERVISOR_HANDOFF_AUTO_MESSAGES` で変えられる。使用上限で作り直すとき（`--after-limit`）も書く。
     - 件数と大きさの根拠（監督役の session 60 個、2026-11-27〜12-05 の実測）: ユーザーが打った発言は 1 session あたり中央値 2 件・90% 点 7 件・最大 14 件で、作り直しの前の会話は 5 件でほぼ収まる。1 件の大きさは中央値 89 バイト・90% 点 1,884 バイト（大きい物は端末の出力の貼り付けで、最大 29,675 バイト）、監督役の最後の返答は中央値 1,253 バイト・90% 点 2,579 バイト・最大 4,240 バイト。そこで発言は 2,000 バイト（90% がそのまま入る）、返答は 4,000 バイト（97%）を超えたら中ほどを省き、省いたことを書く。5 件をこの上限で切ったときの合計は中央値 3.0 KB・90% 点 11.1 KB・最大 15.4 KB なので、会話の節は 16 KB を超えたら古い発言から外す。いまの実データで書くと全体は約 14 KB（判断 20 件で約 7 KB）。
  2. 監督役の terminal は消さず、その中の Claude Code だけを止めて起動し直す（最初の依頼文は起動時と同じ「監督を開始してください。」）。terminal のアドレス（tN）・名前・Herdr app のタブはそのままなので、監督役が起動したワーカーは新しい監督役の子のまま（`hc get <ワーカー>` の `parent` が変わらず、`hc wait --children` で待てる）。監督役が自分で実行したときは、親のない別の terminal（`supervisor-restart`）に切り離して行い、結果を `~/.local/share/hc-supervisor/restart.log` に残す。
     - 仕組み: 監督役の `hc-claude supervisor` は claude を `exec` せず子として動かし、`~/.local/state/hc-claude/<tN>.pid` に自分の pid を書く。`hc-supervisor restart` は `<tN>.restart` に依頼文を書いてから claude を SIGTERM で止め（15 秒で止まらなければ SIGKILL）、`hc-claude` が依頼文で claude を起動し直す。claude が自分で終わったとき（`/exit` など）は `.restart` が無いので、そのまま終わる。
     - 入れ替えられないとき（この仕組みより前の `hc-claude` で起動した監督役など、`<tN>.pid` が無い）は、従来どおり terminal を消して同じ名前・同じタブで作り直し、「新しい監督役の子になりません」と知らせる。この場合、それまでのワーカーの `parent` は消えた terminal を指したままになる。
  3. 新しい監督役は handoff と `handoff-auto.md` と `hc-supervisor board --brief` だけを読み（読み終えたら `handoff.md.done`・`handoff-auto.md.done` に改名する）（`hc --skill` とボードの全体は読まない）、`role=worker` の terminal の画面を確かめて、入れ替わりの間に届かなかった報告・相談を拾う。ワーカーは `--outlive-parent` なので動き続け、報告先は名前の `supervisor` なので新しい監督役に届く。入れ替わりの数秒に `hc send supervisor` が失敗したワーカーは、報告を画面に書いてターンを終える。
  ユーザーが頼んだ依頼の区切り（その依頼のワーカーを全部受理し、動いているワーカーが無く、回答待ちの相談もユーザーへの未回答の質問も無いとき）でも、監督役が同じ手順で自分を作り直します。文脈の大きさでは作り直しません（Issue #105）。
- `hc-supervisor` は監督役を `--keep` で起動します。herdr-core の再起動後やシグナルで Claude Code が失われると、監督役の terminal はシェルになります。そのまま `hc-supervisor` を実行してください。エージェントの状態が無く前面が引数なしのシェルなら、そう出してその terminal を止め、同じモデル・同じタブで起動し直します（シェルに引き継ぎの依頼を打ち込まないよう、`restart` は使いません）。状態が無くシェルでもない（起動の途中など）ときは、何も止めずに理由を出すので、`hc read supervisor` で確かめ、必要なら `hc-supervisor stop` の後に `hc-supervisor` で起動し直してください。
  - シェルだけの間は、ワーカーの `hc send supervisor "…"` の文がシェルにコマンドとして実行されます（実機 2026-12-06、別の HC_SESSION で確かめた。`hc send` は終了コード 0 で、文の中のバッククォートの中身も、単独の行のコマンドも実行された）。hc 上のセッションの `hc send` は事故よけの hook が止めます（上記「事故よけの deny リスト」。hook を通らない送信は止まりません）。気づいたらすぐ `hc-supervisor` で起動し直してください。
- 作り直し（`restart`・使用上限の作り直し）が失敗して監督役がいなくなったとき（監督役を止めた後の失敗、監督役の terminal が無いときの起動の失敗、シグナルで止められたとき、使用上限で止まった監督役の作り直しの失敗）は、`restart.log` に加えて、ボードの「あなたの対応待ち」に「監督役がいません（時刻）: …」の 1 行を書きます（失敗が続いても 1 行に置き換える。成功したときは書かない）。切り離した作り直しの `restart.log` の行には日時が付き、開始と終了コードの行が残ります。起動の案内（フォルダ信頼など）は、監督役を新しく起動したときだけ出ます。
- herdr-core は、最初に `hc` を呼んだプロセスの環境変数で起動し、terminal はその環境を引き継ぎます。`hc-supervisor` が `first message NOT sent: it exited before it was ready` で失敗し、その terminal の画面（`hc read <tN>`）が `sh: 1: hc-claude: not found` なら、core の PATH に `~/.local/bin` がありません（実機 2026-11-28。PC の再起動直後に systemd の `awake-keeper` が `hc ls` で core を起動していた。いまの `awake-keeper` は core が動いていなければ `hc` を呼ばない）。対話シェルで `hc server stop` の後に `hc server start` を実行して core を起動し直してから、`hc-supervisor` を実行してください。動いている terminal のプログラムは止まります（`--keep` の terminal はシェルになります）。

## 進捗ボード

監督役の画面に出た質問は、その後の出力で流れて見えなくなります。そこで、監督役は今の状態を 1 つのファイルにまとめ直し続けます。経緯の記録ではありません（経緯は判断記録と監督役の会話に残る）。

- ファイル: `~/.local/share/hc-supervisor/board.md`（Git 管理外。書くのは監督役だけ）。節は「あなたの対応待ち」「次にやること」「進行中」「完了（直近 5 件）」の 4 つだけで、1 項目 1 行、8 KB 以下。ユーザーに回した質問は、答えるまで「あなたの対応待ち」に残ります。書き方は [supervisor-prompt.md](../.config/herdr-core/claude/supervisor-prompt.md) の「進捗ボード」。
- 状態: 事実は `~/.local/share/hc-supervisor/board.json`（Git 管理外）に、節ごとの行の配列として置きます。行の欄は `text`（行の文）・`written`（書いた時刻）・`due`（期限、無ければ null）・`worker`・`terminal`（行の先頭の `<名前>（tN）` から取る）です。監督役が変えられるのは `text` と `due` だけで、ほかの欄と `updated` はコマンドが入れます。書き換えコマンドだけがこのファイルを書き、書くたびに `board.md` をそこから作り直します（`board.md` を直接直しても、次に書いたときに `board.json` の内容に戻る）。`board.json` が無ければ、最初に書いたときに `board.md` の 4 つの節から作ります（書いた時刻は `board.md` の「更新:」）。
  - こうした理由: Issue #88 の 4。モデルが自由に書き直す Markdown 1 枚だと古い行が残る（「進行中」はなしなのに「次にやること」に「進行中の 3 本」）。欄を決めた JSON にして変えてよい欄を限ると書き換えられにくい（Anthropic 2025-11）。`board.md` と照らす検査より、作り直す方が持つ物が 1 つで済む。
- 古い行: `hc-supervisor board check` が、古い行だけを理由付きで 1 行ずつ出します（書かない。古い行があれば終了コード 1）。種類は、進行中の本数と食い違う行（進行中がなしなのに「進行中」と書いた行、「進行中の N 本」の N が違う行）、ワーカー名の無い進行中の行、`hc ls` に動いていないワーカーの進行中の行、期限を過ぎた行、期限が無く `HC_SUPERVISOR_BOARD_STALE_DAYS`（既定 3）日より前に書いた行です（「完了」は見ない）。書き換えコマンドも、書いた後に同じ検査を出します（`hc` を使わないので、ワーカーが動いているかは見ない）。定期的に動く物は足していません。
- 書く: 監督役は `hc-supervisor board line` / `add` / `set` で 1 か所だけを書き換えます（「更新:」の時刻と、行の中の `{hm}` はコマンドが入れる。「完了」は 5 行まで。`add` と `line` の `--due YYYY-MM-DD` で期限を付け、`line '<先頭>' --due none` で外す。`set` は同じ文の行の書いた時刻と期限を残す）。書くたびに 4 つの節だけの形に整え、前の形の先頭の経緯の行や「要確認の判断」の節は外します。上限（`HC_SUPERVISOR_BOARD_MAX_BYTES`、既定 8192）を超えると注意を出します。書くのは、ユーザーがすることか次に起きることが変わったとき（質問・回答、ワーカーの起動・受理・失敗、次の予定の変更）だけです。
  - こうした理由: 直近 3 日（2026-12-02〜05、19 セッション）の実測で、ボードの書き換え 146 回の出力のうち 33% が毎回書く python（ファイルの読み書きと時刻）、44% が行の本文。相談への回答・ワーカーの引き継ぎ・監督役の作り直しのときの書き換えが 63 回あり、先頭に作り直しの経緯の行がたまって 38 KB になっていた。
- 読む: どのセッションからでも `hc-supervisor board`（または `cat` で直接）。
- Herdr app: `board` レイアウトに切り替えると、タブバーの **Changes** ボタンが監督役ボードを開きます。上に hc の状態から自動で出す「あなたの対応待ち」（権限の確認などで止まっているセッション。手動セッションも含む）と「ワーカー」の一覧（ラベルの `model`・`route` も出す）、下に `board.md` を表示します。「進行中」の表のモデル・経路も、行に無ければラベルから出します。行を押すとそのセッションへ移ります（ペインがなければ覗き窓で開く）。ワーカーが作業中なのに `board.md` が 30 分以上更新されていなければ、更新時刻を警告色で出します。表の文字はマウスのドラッグで選んでコピーできます（長い文は、ドラッグした直後は開閉せず、ただ押したときだけ開閉します）。
- 資源の表: `board.md` の表示のいちばん上（あなたの対応待ちのすぐ上）に、この PC・Modal・Colab の 3 行を出します。1 行目が使用量と上限、2 行目が動いているもの（ジョブの名前と、分かるときは作業フォルダかブランチ）で、幅に入らない分はマウスを載せると読めます。中身は `hc-supervisor resources [--json] [--only pc|modal|colab]`（読み取りだけ）で、端末でも同じ物を見られます。
  - 更新: ボードを開いている間、この PC は 10 秒ごと、Modal と Colab は 30 秒ごとに読み直します。サービスに問い合わせるのは Colab と Modal の動いているものが 60 秒、Modal の使用額が 5 分に 1 回までです（`~/.cache/hc-supervisor/resources` に取っておく。常に動く物は足していない）。新しい値が取れていなければ「状態」の下に値の時刻を出します。表の文字を選んでいる間は、選択が消えないように表示を変えません。
  - 取れないとき: 0 や「未使用」にせず、状態を「不明」、値を「取得できない（理由）」にし、前に取れた値があれば時刻を付けて添えます。調べる先ごとに時間切れ（`HC_SUPERVISOR_RESOURCES_TIMEOUT`、既定 20 秒）があり、1 つが遅くてもほかの行は出ます。
  - この PC のメモリ: WSL2 は Linux に割り当てた分（`windows/.wslconfig` の `memory`）の中で動きます。「使用」はプログラムが使っている分（合計 − MemAvailable）、「ファイルの控え」は一度読んだファイルを Linux が覚えている分（MemAvailable − MemFree。足りなくなれば自動で空く）です。Windows のタスク マネージャーは控えも含めて使用中と数えるので、`ps` の合計や「使用」より大きく見えます。Windows 全体の使用量は dev からは分からないので出しません。動いているものは、dev の中で CPU を 0.5 コア以上かメモリを 1 GB 以上使うプログラムです（admin の物は見えない。合計のメモリと CPU には入る）。
  - Modal: 動いているものは `hc-remote modal apps`（Modal の `modal app list`）から取るので、`mlbot-remote` など `hc-remote` 以外が起動した分も入ります。アプリの名前はどのジョブでも同じなので、アプリができた時刻の直前（15 分以内）の記録からジョブの名前を付けます（推定。当たる記録が無ければアプリの名前）。残りは枠（無料枠 − 余裕）− 使用額で、`hc-remote budget` の残りと違い、実行中のジョブの最大見積額は引きません。
  - Colab: `colab sessions` と `colab usage` から取ります。`colab sessions` は手元の `~/.config/colab-cli/sessions.json` を書き換えるので、空の一時ファイルを `--config` で渡し、runtime の名前だけをそのファイルから読みます。ログインの失敗でも「動いているものはない」と成功で返ることがあるので、`colab usage` の台数と合うときだけ「未使用」にします。
  - ジョブの名前: `mlbot-remote` の記録（`runs/remote/<id>/record.json`）の出力先の名前です。`runs` は多くの worktree で本体へのリンクなので、記録の場所ではなく、記録の commit を含むブランチが 1 本だけのときにそのブランチを出します。

導入（`make link` の後、Herdr app を開いた状態で）:

```bash
herdr-app check ~/.config/herdr-app/mods/supervisor-board   # mod が読み込めるか
herdr-app do layout.switch '{"name":"board"}'               # board レイアウトにする（ctrl-shift-l でも切り替わる）
```

- レイアウトは main の複製です。Herdr app の更新で main が変わっても board には入りません。必要なら main を複製し直し、`changes` ブロックの `content` を `{"mod": "supervisor-board"}` に替えてください。
- mod はファイルごとにリンクしています（フォルダごとだと Herdr app が書く `jsconfig.json` と `*.d.ts` がリポジトリに入るため）。dotfiles 側を編集しても表示が変わらなければ、Herdr app を開き直してください。
- dev の WSLg で動かす Herdr app を前提にしています（`board.md` を Herdr app と同じマシンから読む）。Windows 版 Herdr app から dev を見る構成には対応していません。

## GitHub ruleset（ユーザーが設定する）

force push を GitHub 側で禁止します。dotfiles（taguch1s/dotfiles）と mlbot-dev（taguch1s/mlbot-dev）の両方に、ruleset `block-force-push`（全ブランチ、Active、ルールは `non_fast_forward` だけ）をユーザーが設定済みです（2026-12-12）。

- ブランチの削除は禁止していません。リモートのブランチ削除は hook が止め、既定ブランチの削除は GitHub が拒否し、mlbot-dev はマージ済みブランチを自動で削除します。
- 確認: `gh ruleset list -R taguch1s/dotfiles`（mlbot-dev も同様）。
- hook は ruleset の変更（`gh api` の ruleset 操作）を拒否するので、変更が要るときはユーザーが admin か Web UI（Settings → Rules → Rulesets）で行います。

## 外出先から操作する

herdr-core の terminal は、どのクライアント（Herdr app、スマホアプリ、`hc attach`）からつないでも同じものを操作できます。

```
スマホ（Herdr アプリ）──Tailscale SSH──> dev（tailscaled）──> herdr-core ──> supervisor / ワーカー
```

1. dev で `tailscale up --ssh --hostname dev` 済みであること（[wsl-dev-distro.md](wsl-dev-distro.md) の手順 4、root 作業は `wsl -d dev -u root`）
2. スマホにも Tailscale を入れ、同じ tailnet に参加する
3. Herdr アプリで `dev` のマシンを追加する

スマホアプリが使えない場合は、Tailscale SSH で dev に入り、`hc attach supervisor` で操作できます（Ctrl+\ で離れる）。

Windows 版 Herdr app から見る場合は、dev をマシンとして追加します（`hc machine add --via 'wsl.exe -d dev -e sh -c' --name dev`）。dev の WSLg で Herdr app を起動する場合は不要です。

### 動かし続けるための条件

- PC がスリープすると止まります。awake-keeper（[remote-access.md](remote-access.md)）は Windows の `powershell.exe` を呼ぶため、Windows のドライブと interop がない dev では動きません。dev で長い作業を任せるときは、Windows の電源設定でスリープを止めておいてください（dev から抑止する仕組みは未対応）。
- WSL がアイドル停止しないよう、dev でも `loginctl enable-linger` を有効にしておきます（admin から複製されていれば有効のまま）。
- herdr-core は PC の再起動後に未完了の作業を再開しません。

## 確認状況

- テスト（`make check` で実行）: 事故よけのルールと hook の入出力は `tests/test_hc_permission.py`、起動ラッパーの role 判定・引数・ワーカーのモデル（`--model` の検査とテンプレート）・ワーカーの effort（`--effort` の検査）と、`session-settings.json` の hook・読める範囲（`additionalDirectories`）は `tests/test_hc_claude.sh`、`hc-supervisor`（外したコマンド・option の拒否、`capacity` の各制約と値が読めない場合、作り直しの `handoff-auto.md` を合成した transcript で書く場合と読めない場合を含む）は `tests/test_hc_supervisor.sh`（偽の `hc` を使用）、資源の表（`resources`。失敗・時間切れ・想定外の出力を含む）は `tests/test_hc_supervisor_resources.py`。
- 実機で確認済み（hc 0.1.21、2026-11-14、旧構成で確認したもの）: `hc get --json` の形、Herdr app のラベル `herdr.space` / `herdr.tab` による配置、trust ダイアログ中は `hc run` の最初の依頼文が届かない（`first_message.sent: false`）こと。
- dev の境界（sbx-test、2026-11-14）: [wsl-dev-distro.md](wsl-dev-distro.md) の「確認済みのこと」。
- dev での実機確認が必要なもの（#26 の最後の受け入れ条件）:
  - ワーカーが commit・push・PR まで止まらずに進む（bypassPermissions の初回確認が出ない、テンプレートの依頼文が `hc-claude` の引数として claude に渡る）
  - `.claude/settings.json` を含む merge が通る
  - 事故よけの hook が効く（例: ワーカーで `git push --force` が理由付きで拒否される）
  - 仕様・設計の判断依頼に監督役が自分で回答し、`~/.local/share/hc-supervisor/decisions.md` に記録する
  - スマホ（Tailscale SSH）から dev の hc に届く
- dev での実機確認が必要なもの（#30）: 上の「実機で確かめる」の手順で、ワーカーに guard の警告が入ること、終了後に `sessions.jsonl` に 1 行増え `cwd` がその worktree になること。
- dev での実機確認が必要なもの（Issue #87）: `handoff-auto.md` は偽の `hc` と合成した transcript でしか確かめていません。実機の `hc ls --json`・`hc get --json` の `cwd` と、作り直しの直前に監督役の transcript がいちばん新しい `.jsonl` であること（監督役の起動フォルダで別の Claude Code を開いていないこと）は、導入後の最初の作り直しで `handoff-auto.md` を開いて確かめます。
- dev での実機確認が必要なもの: `hc run --timeout` の振る舞いは偽の `hc` でしか確かめていません。
- 導入後の計測が必要なもの（#32）: [worker-prompt.md](../.config/herdr-core/claude/worker-prompt.md) の「ツール出力を絞る」。導入後のワーカー数件で、`claude-token-metrics session` / `report` の L2（`by_tool` の Bash の `raw_bytes` 中央値、`new_info_rate`）と 1 リクエストあたりの文脈増分を導入前（#32 の本文の値）と比べます。下がらなければ、hook で出力を切り詰める対策を別 Issue にします。
- dev での実機確認と導入後の計測が必要なもの（#33）: 監督役が `claude-worker-sonnet` で起動したワーカーの transcript の model が Sonnet になること、`claude-worker` では Opus のままであること（hc のテンプレートの `command` に `--model sonnet` を足しても引数として渡ることは、偽の `hc` でしか確かめていません）。導入後、Sonnet で実行した Issue の PR までの完了率・差し戻しの回数と Issue 1 件あたりのコスト（`by_model`）を、Opus の場合と比べます。
- dev での実機確認が必要なもの（#48）: 上の「実機で確かめる」のタスク単位の記録。ワーカーの SessionEnd の行に `git.*`・`hc.role` = worker・`hc.terminal` が入り、`report --by task` にその Issue の行が出ること。過去の transcript での確認（2026-11-22、一時の `XDG_DATA_HOME` で `rescan --since 2026-11-21` → `report --by task`）: 28 セッションを 19 タスクにまとめ、`mlbot-dev#238`・`dotfiles#48` などが Issue ごとの行になり、`restart.kind` は fresh 15・resume_worker 8・resume_supervisor 5、`cache_rewrite_by_cause` は idle 4・tool_wait 5 でした。#48 より前の記録には `hc` が無いので、監督役のセッションは `supervisor` ではなく `cwd:~/.local/share/hc-supervisor` の行になり、merge 後に worktree を消した #46・#47 は `git.repo` が取れず `?#46`・`?#47` になります。
- dev での実機確認が必要なもの（#44）: cwd が dotfiles の worktree のワーカーで、`~/.claude/projects` の transcript と `~/.local/share/claude-token-metrics/sessions.jsonl` を読む集計（Read ツールと、scratchpad のスクリプトを `python3 <絶対 path>` で実行する Bash の両方）が許可の確認なしで通ること。`--settings` の `additionalDirectories` が block の対象外になることは公式ドキュメントの記述（リストの足し合わせと、除かれるのはリポジトリの設定だけ）とインストール済みの 2.1.330 のコードの読解からの判断で、hc のワーカーではまだ確かめていません。`~/` で書いた entry が展開されることも同時に確かめます（ユーザー設定の `additionalDirectories` は `~/` の entry で効いている）。通らなければ `hc-claude` で `--add-dir` を渡す案（信頼の確認が出ないか確かめる）に切り替えます。
- dev での実機確認が必要なもの（#54）: `hc-supervisor capacity` が使う `hc ls --json` の形（配列か `{"terminals": [...]}` か、各 terminal に `labels.role`・`state` があるか）は、この sandbox で core を起動できず偽の `hc` でしか確かめていません。形が違うと `max_workers` が安全側の 1 になり（`unknown` に出る）、`slots` が 1 に抑えられます。dev で `hc-supervisor capacity --json` の `unknown` が空で `running_workers` が `hc ls` のワーカー数と合うことを確かめます。既定の見積もり（1 ワーカー 1.5GiB）は、導入後に複数ワーカーを動かしたときの MemAvailable の減り方で見直します。
- 導入後の計測が必要なもの（#34）: 上の「報告・相談の形と受理の確認」。導入後の監督役で、`claude-token-metrics report` の受理 1 件あたりのリクエスト数と平均文脈を、導入前（#34 の本文の値: 103 リクエスト・平均文脈 109k、31 リクエスト・平均 80k）と比べます。受理の確認の `gh pr view --jq` は、CI の無い PR（このリポジトリ）と CI のある公開リポジトリの PR（成功・失敗・実行中・StatusContext の `PENDING`）で出力を確かめました。
