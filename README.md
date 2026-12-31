# dotfiles
環境設定用のファイル群

## 導入手順

参考: https://github.com/melanmeg/dotfiles/blob/7b105ea84a3bb9165d836375bb34b4858fbb5502/README.md

- 対象環境: Ubuntu 24.04 AMD x64

```bash
git clone https://github.com/taguch1s/dotfiles.git
./dotfiles/.bin/dotfiles --backup --gitconfig-shared
```

```bash
git config --global user.email "you@example.com"
git config --global user.name "Your Name"
git config --global credential.helper store
```

- dotsrepl の導入: https://github.com/melanmeg/dotsrepl

```bash
$ dotsrepl -h
Rust CLI for Dotfiles.

Usage: dotsrepl [OPTIONS] --path <PATH>

Options:
  -p, --path <PATH>       Path to dotfiles
  -f, --force             Force overwrite
  -b, --backup            Backup dotfiles
  -l, --link              Link to homedir
  -g, --gitconfig-shared  git config (.gitconfig_shared)
  -h, --help              Print help
  -V, --version           Print version
```

```bash
$ ./.bin/dotsrepl -p . -bg
```

- mise
```bash
$ mise self-update
$ mise plugin up
$ mise up
$ mise cache c
$ mise cache p
$ mise prune
```

## フォント
- 0xProto: https://github.com/0xType/0xProto/blob/main/fonts/0xProto-Regular.ttf
- source-han-code-jp: https://github.com/adobe-fonts/source-han-code-jp/releases/download/2.012R/SourceHanCodeJP.ttc

## エージェント用端末 / WSL

このリポジトリでは、移植可能な Herdr・Ghostty・Codex・WSL の設定を管理します。
認証情報、セッション状態、キャッシュ、ログ、生成された連携ファイルは含めません。

Herdr、Ghostty、独自スクリプトはシンボリックリンクで配置します。Codex は通常利用時に
マシン固有のフック状態を `~/.codex/config.toml` へ追加するため、設定全体は上書きしません。
既存設定がない場合はポータブルな既定値をコピーし、既存設定には管理対象 feature だけを
安全に追加します。競合する feature 値は上書きせず停止します。

```bash
./.bin/bootstrap-agent-terminal.sh # 必要なら make を導入してから bootstrap を実行
# make 導入後は以下だけで実行できます。
make bootstrap  # 未導入の gh/Herdr/herdr-core/Codex を導入し、設定リンクと Herdr↔Codex 連携を行う
make wsl        # /etc/wsl.conf と Windows 側 ~/.wslconfig を書き込むため、意図的に分離
make wsl-slim   # Docker を必要時起動にし、Ubuntu Pro・snapd など常駐不要なサービスを止める（sudo）
make dev-mode   # スタートメニューに「Dev Mode」「Normal Mode」を作る
make remote-access # スマホから遠隔操作中のスリープ抑止サービスを有効化する（docs/remote-access.md）
# Herdr app / スマホの Claude Code を監督役が見張る構成（hc-supervisor）は docs/herdr-core-orchestration.md
# セッションごとのトークン効率指標（claude-token-metrics と SessionEnd hook）、statusline と使用率からの重み推定は docs/claude-token-metrics.md
# 重い処理を Modal に回す hc-remote（1 ジョブの上限と月の無料枠の確認）は docs/hc-remote.md
make sync       # ~/.claude/settings.json の dotfiles 管理の hook・statusLine と Codex の feature だけを同期
# Herdr の再起動で空のシェルに戻ったタブへ Claude Code・agy の会話を戻す hc-tab-restore は docs/hc-tab-restore.md
# Google AI Pro で Antigravity CLI（agy）を使う手順（ログイン・既定のモデル・状態表示・やめ方）は docs/antigravity-cli.md
# Claude Code のセッション開始時に dotfiles-main の fast-forward・新しいリンク・make sync を自動で行う（docs/dotfiles-autosync.md）
# マージ済みの worktree と .venv などを自動で消す worktree-gc（gh pr merge の直後と週次）は docs/worktree-gc.md
make doctor     # コマンド、リンク、ステータススクリプトを検証
make diff       # コピー・同期管理の設定とローカル設定の差分を表示
make check      # PR・コミット前の検査（bootstrap 後は commit 時にも自動実行）
```

`make doctor` は、実際にホームディレクトリへリンクを配置した checkout でリンク先まで検証します。`make check` は linked worktree でも commit 前検査を行えるよう、ホームリンクを所有する checkout では同じ完全検証、それ以外では管理対象 source・構文・test・差分・秘密情報を検証する worktree-safe static mode を自動選択します。リンクの張替えは行いません。`~/.claude/settings.json` の管理対象 hook・キーも同様に、完全検証では端末の設定に欠けや古さがあれば NG（`make sync` で解消）、static mode では宣言と source だけを検証します。

Ghostty が Ubuntu の標準リポジトリから導入できるのは十分に新しいバージョンだけです。
Ubuntu 24.04 では、bootstrap はコミュニティパッケージを暗黙には導入せず、対応方法だけを
表示します。そのパッケージを利用する場合は、明示的に次を指定してください。

```bash
GHOSTTY_INSTALL=community-deb make bootstrap
```

新規セットアップ後は、`gh auth login` と `codex login` を個別に実行してください。

### 設定を追加・変更する運用

`dotfiles.toml` が設定管理の一覧です。人が編集する設定は原則として `mode = "link"` にします。
一度 `make link` を実行すれば、`~/.config/...` を直接編集しても実体はこのリポジトリ内なので、
以後の変更は `git status` で確認できます。修正ごとに `make link` を実行する必要はありません。

アプリが端末固有の状態を書き足す設定は `mode = "copy-if-missing"` または管理対象キーだけを
同期する `mode = "merge-toml-features"`（Codex の `[features]`）/ `mode = "merge-json-managed"`
（`~/.claude/settings.json` の `hook_commands` に宣言した hook と `keys`）とし、`make diff` で確認して
`make sync` で反映します（main への merge 後は、次の Claude Code セッションの開始時に `dotfiles-autosync` が
checkout の fast-forward・新しいリンクの配置・`make sync` を自動で行います。docs/dotfiles-autosync.md）。`merge-json-managed` は管理外の hook・キーを残し、変更前のファイルを
`<file>.dotfiles-backup-<時刻>` に退避し、JSON を解析できない場合は書き込みません。
認証情報・トークンは `mode = "ignore"`、sudo や Windows を必要とする設定は `mode = "manual"` として
明示的に分離します。新しい設定は、秘密情報を除外したうえで `dotfiles.toml` に追加してから `make link` と
`make check` を実行してください。

### Codex の Herdr オーケストレーション

新しい作業は Herdr 内で次のように始めます。新規タブの左半分にオーケストレーター、右半分に
delegate が表示されます。独立した delegate を複数走らせる場合は `--delegates` を指定すると、
右側だけを縦に分割します。

```bash
herdr-codex-orchestrate "依頼内容"
herdr-codex-orchestrate --delegates 3 "並列に調査と実装を進める依頼"
```

このランチャーは Herdr 管理下の pane でのみ動作し、`codex` と `herdr` が利用可能であることを
確認してから tab と agent を作成します。Codex のグローバル `AGENTS.md` は、main を
orchestrator 専任にし、delegate の結果を検証して統合するよう指示します。

Codex memories は既に有効です。ただし失敗の自動保存は期待せず、再発しうる教訓だけを原因・予防策・
適用条件つきで memory に保存します。repository 固有の恒久ルールは `AGENTS.md` または追跡文書を
正本にします。
