# Antigravity CLI（agy）を Google AI Pro で使う

Google AI Pro の契約で使える Google の CLI です。Claude Code の設定は変えずに、並べて使います。個人の Google AI Pro では、2026-06-18 から Gemini CLI が使えません（[Google の告知](https://developers.googleblog.com/en/an-important-update-transitioning-gemini-cli-to-antigravity-cli/)）。

確かめたのは 2026-12-12、agy 1.5.30、hc 0.1.23 です。ログインが要ることは確かめていません（下の「ログインの後に確かめること」）。

## 使い方

Herdr app か hc の terminal で、作業するリポジトリに移って `agy` と打ちます。

| したいこと | コマンド |
| --- | --- |
| 始める | `agy` |
| 前の会話の続き | `agy -c` |
| Herdr の再起動で空のシェルに戻ったタブの会話を戻す | `hc-tab-restore`（[hc-tab-restore.md](hc-tab-restore.md)） |
| ログインしているか | `agy login --status` |
| ログイン | `agy login --no-browser`（下の注意を読んでから） |
| ログアウト | `agy logout` |

最初の起動だけ、配色と利用規約の画面が出ます。利用規約の画面の「Google が Interactions data を集めて使うことに同意する」は、**最初からチェックが入っています**。送りたくなければ、Enter でチェックを外してから `[Done]` を選びます。

## ログイン

ログインはユーザーが自分で行います。エージェントには行わせません。

- **GCP の project を持たない Google アカウントを使ってください。** agy のログインは GCP 全体を操作できる範囲（`cloud-platform`）を含みます（[issue 592](https://github.com/google-antigravity/antigravity-cli/issues/592)）。GCP を持つアカウントで入ると、[gcp-sa-token.md](gcp-sa-token.md) で dev から無くした「期限の長い本人のログイン」が戻ります。
- 保存先は `~/.gemini/antigravity-cli/antigravity-oauth-token-unified` です（旧形式は `antigravity-oauth-token`）。この WSL には keyring（Secret Service）が無いので、agy はこのファイルを使います。中身は暗号化されていない JSON で、**dev のエージェントはどれも同じ Linux ユーザーで動くので、全部が読めます**。
- `wsl/dev/verify-dev-boundary.sh` は、このファイルを見つけて NG を出します。ログインしている間は NG のままです。
- `agy logout` はこのファイルを消します。Google の側の取り消しまでするかは確かめていないので、やめるときは [Google アカウントの接続](https://myaccount.google.com/connections) でも Antigravity を外します。

API キーは使いません。`settings.json` に `modelProvider` が無ければ、環境変数 `GEMINI_API_KEY` があっても Google のログインが使われます（[公式の説明](https://antigravity.google/docs/install/?tab=cli)）。

## 設定

| ファイル | 内容 | 置き方 |
| --- | --- | --- |
| `~/.gemini/GEMINI.md` | 全プロジェクト共通の指示 | dotfiles へのリンク |
| `~/.gemini/config/hooks.json` | グローバル hook（`hc-permission`・`dotfiles-autosync`・`hc-tab-restore`） | dotfiles へのリンク |
| `~/.gemini/antigravity-cli/settings.json` | 既定のモデル | 無いときだけコピー。agy が `/model` の選択や許可を書き足すので、後から上書きしない |

既定のモデルは `"model": "Gemini 4 Neon (Medium)"` です。`agy models` の右側の表示名でないと効きません。`gemini-4-neon`・`gemini-4-neon-medium`・`Gemini 4 Neon` と書くと、警告なしで別のモデル（API キーの経路では Gemini 3.1 Pro）で動きます。

### 許可の聞き方と sandbox（`gcloud`・`colab`・実験）

agy の既定のままにしています。個人のアカウントの既定は Auto で、作業フォルダの中の編集と、sandbox の中のコマンドは**聞かずに動きます**。sandbox の外のコマンドは agy が安全かを判定し、戻せないものや危ないものだけ聞きます（[公式の説明](https://antigravity.google/docs/cli/modes/)）。加えて `~/.gemini/config/hooks.json` で `hc-permission` が `run_command` に対する事故よけ hook として効きます。

毎回聞かせたいときは、`/config` の `Agent Mode` を `Default` にします（`Shift+Tab` でも切り替わる）。

#### 手動セッションの sandbox から `gcloud`・`colab`・実験を動かす設定

Linux の agy sandbox は明示許可していないパスと通信先をすべて遮断します。そのままでは `~/.local/bin/gcloud`・`~/.local/bin/colab` のリンク先（`~/dotfiles-main/.local/`）と `/run/gcp-sa-token/` が見えず、`gcloud`・`colab` が失敗します。

[gcp-sa-token.md](gcp-sa-token.md) の 1 時間 token の仕組みと合わせ、手動セッションでは **調査（`dev-infra-viewer`）と実験（`colab-user`・`mlbot-colab`）だけを許可し、本番デプロイ（`dev-deployer`）は sandbox 内に見せない**設定を `~/.gemini/antigravity-cli/settings.json` の `permissions.allow` に入れます（`copy-if-missing` なので既存端末には手で反映する）。

```json
"permissions": {
  "allow": [
    "read_file(/home/issei/dotfiles-main/.local)",
    "read_file(/home/issei/.local/share/uv/tools/google-colab-cli)",
    "read_file(/run/gcp-sa-token/dev-infra-viewer)",
    "read_file(/run/gcp-sa-token/colab-user)",
    "read_file(/run/gcp-sa-token/mlbot-colab)",
    "write_file(/home/issei/.config/colab-cli)",
    "read_url(googleapis.com)",
    "read_url(colab.research.google.com)",
    "read_url(googleusercontent.com)",
    "command(uv run mlbot-remote)",
    "command(mlbot-remote)"
  ]
}
```

実機で確認したこと（2026-12-13、agy 1.5.30、`--mode=auto`）:

- 上記設定で、sandbox 内から `gcloud run jobs list`（`dev-infra-viewer` の 1 時間 token）と `colab usage`（`colab-user` の 1 時間 token）がどちらも終了コード 0 で通る。
- `/run/gcp-sa-token/dev-deployer` は sandbox 内にマウントしない。また `command(gcloud)` は広く許可しない。
- Linux sandbox の PID 名前空間ではコマンド終了時に切り離した子プロセスが終了するため、`mlbot-remote run --detach`（常駐見張りを起動する）は sandbox 外で動かす必要がある。`command(uv run mlbot-remote)`・`command(mlbot-remote)` を許可しておくと確認なしで sandbox 外実行できる。
- `hc-agy`（監督役・ワーカー、`--dangerously-skip-permissions`）は sandbox なしで動くため、この設定なしでも `gcloud`・`colab`・`mlbot-remote` が動作する。

## hc と Herdr app の状態表示

agy が自分で状態を知らせるので（OSC 7501、agy 1.4.0 以降）、hook は作っていません。ログインの代わりに手元の偽のモデルにつないだ agy を hc の terminal で動かし、`hc get` の表示を確かめました。Herdr app の画面では確かめていません。

| agy の様子 | hc の状態 |
| --- | --- |
| 応答中・コマンドの実行中 | `working` |
| コマンドの許可待ち | `blocked`（permission、コマンドの内容つき） |
| 質問への回答待ち | `blocked`（question、質問の文つき） |
| 未ログイン | `blocked`（auth） |
| ターンの終わり | `done`（最後の返事の文つき） |
| 次の入力を始めた・Esc で中断した | `idle` |
| モデルの呼び出しの失敗 | `error`（エラーの文つき） |

区別できないもの:

- モデルの混雑（HTTP 429）で待って再試行している間は `working` のままです。
- 開発サーバーのような動かし続けるコマンドが残っていても `done` になります（agy の変更履歴による）。
- 会話の ID は hc に届きません。hc の作り直しで terminal が失われたときは、hook がタブごとに残した会話の ID から `hc-tab-restore` で戻します（[hc-tab-restore.md](hc-tab-restore.md)）。記録が無いときは `agy -c` で続けます。

## 入れ直しと更新

公式のインストーラーはダウンロードしたものをそのまま実行する形なので使わず、GitHub のリリースのファイルを確かめて置きました。

1. `gh release download 1.5.30 --repo google-antigravity/antigravity-cli --pattern agy_cli_linux_x64.tar.gz`
2. `sha512sum` の値を、公式のインストーラーが見る一覧 `https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/linux_amd64.json` の `sha512` と比べる。
3. 展開した `antigravity` を `install -m 0755 antigravity ~/.local/bin/agy` で置く。
4. `python3 .bin/manage-dotfiles-configs.py install` で、`settings.json` が無ければ置く。

agy は自分で新しい版に更新します。止めるときは環境変数 `AGY_CLI_DISABLE_AUTO_UPDATE=true` を設定します。

## 全部やめるとき

1. `agy logout` の後、[Google アカウントの接続](https://myaccount.google.com/connections) で Antigravity を外す。
2. `dotfiles.toml` の Antigravity 関連項目（`.gemini/`、`hc-agy`、`agy-worktree`、`agy-*.md`、`.config/herdr-core/agy/`）と対応ファイルを消し、`.config/herdr-app/programs.json` の `antigravity` 項目を外す（先に消さないと、自動同期がリンクを置き直す）。
3. `rm -f ~/.local/bin/agy ~/.local/bin/hc-agy ~/.local/bin/agy-worktree ~/.config/herdr-core/templates/agy-*.md` と `rm -rf ~/.gemini ~/.config/herdr-core/agy` を実行する（会話の記録も消えます）。

Claude Code の設定は変えていないので、戻すものはありません。

## ログインの後に確かめること

2026-12-13 に実機で確認済み:

- `ls -l ~/.gemini/antigravity-cli/antigravity-oauth-token-unified` が `-rw-------` になっている（確認済み）。
- `unshare --user --map-root-user true` が通り、WSL2 の dev で agy の Linux sandbox（`--mode=auto`）が動く（確認済み）。
- `Gemini 4 Neon` が応答し、`hc ls` / Herdr app で `working` 等の状態が出る（確認済み）。
- `verify-dev-boundary.sh` が `antigravity-oauth-token-unified` を NG として検知する（テスト・実装済み）。

## グローバル hook（`~/.gemini/config/hooks.json`）

`dotfiles.toml` でリンク管理している。

- `PreToolUse`（`run_command`）: `hc-permission hook` が Antigravity 形式（`toolCall.args.CommandLine` → `{"decision": "deny", "reason": ...}`）を自動判別して危険コマンドを止める。
- `SessionStart`: `dotfiles-autosync --agy-hook` が `dotfiles-main` の更新・リンク同期を行い、結果があれば `injectSteps` で知らせる。
- `SessionStart`・`Stop`: `hc-tab-restore record --agy` がタブごとに会話の ID と作業フォルダを残す（stdout は `{}` だけ。[hc-tab-restore.md](hc-tab-restore.md)）。

## worktree と herdr-core（`hc-agy`）

- worktree 起動: `agy-worktree [--start] <branch> [base-ref]`（`codex-worktree` の symlink）。
- Herdr app の「Antigravity」タブ: `.config/herdr-app/programs.json` で `hc-agy topic` から起動する。権限確認は agy の既定のままで、dev ディストリ以外でも動く。agy が正常に終わったときだけタブの会話の記録を閉じる（`hc-tab-restore` が戻さないように）。
- herdr-core の監督役・ワーカー: `hc-agy supervisor|worker [--model <モデル>] [--effort <effort>]`（dev ディストリ専用、`--dangerously-skip-permissions` で起動）。
  - テンプレート: `agy-supervisor`（Gemini 4 Neon High）、`agy-worker`（Gemini 4 Neon Medium）、`agy-worker-high`（Gemini 4 Neon High）。
  - プロンプト（`.config/herdr-core/agy/supervisor-prompt.md`・`worker-prompt.md`）は、Claude 用の肥大化したプロンプトをそのまま移植せず、境界・判断方針・報告形式だけに絞ったスリム版を使う。
