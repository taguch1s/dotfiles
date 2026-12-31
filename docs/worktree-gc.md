# worktree とキャッシュの自動掃除（worktree-gc）

マージ済みで使われていない一時 worktree と、その `.venv`・`node_modules` などを、全リポジトリ共通で自動的に消します。

## いつ動くか

| きっかけ | 呼ばれ方 | 範囲 |
| --- | --- | --- |
| `gh pr merge` が済んだ直後 | `~/.local/bin/gh`（ラッパー）→ `worktree-gc --repo-url … --merged-branch …` | マージしたブランチの worktree だけ。使用中なら 90 秒後に 1 回だけ再試行 |
| 毎週日曜 03:00 JST | `worktree-gc.timer` → `worktree-gc --scan-home` | `$HOME` 直下の全リポジトリ。最後に `uv cache prune` |
| `codex-worktree`・`claude-worktree`・`agy-worktree` での作成時 | `worktree-gc --repo …`（リポジトリに `CLEANUP_SCRIPT` が無いとき） | そのリポジトリ |

`--delete-branch`（`-d`）を付けた `gh pr merge` は、worktree が使っているローカルブランチを消せないと、マージが済んでいても
0 以外で終わります。このときも GitHub で `MERGED` と確かめられれば、直後に片付けます。終了コードは本物の `gh` のままです。

GitHub の画面でマージしたもの、`--delete-branch` なしの `gh pr merge` が 0 以外で終わったもの、`MERGED` と確かめられなかった
もの（`--auto` など）は、週次の実行が片付けます。

## 何を消すか

- キャッシュだけ: マージ済み、または 7 日以上使われていない worktree の `.venv`・`node_modules`・`__pycache__`・
  `.pytest_cache`・`.mypy_cache`・`.ruff_cache`・`.hypothesis`。
- worktree 本体とローカルブランチ: 中身がすべて origin の既定ブランチにあり、次のどれも無いもの。
  - 未コミットの変更（`assume-unchanged`・`skip-worktree` で隠れた変更を含む）、rebase などの途中
  - キャッシュ・symlink 以外の ignored ファイル（`runs/`・`data/`・`.env` など）、中にある別の git リポジトリ
  - reflog からしか辿れないコミット。定期実行では、最後のものから 14 日たてば消す。マージ直後は、マージしたコミットより
    後に作ったものがあるときだけ残す（それより前の rebase・amend 前の下書きは、マージした PR の旧版とみなす）

定期実行は、24 時間以内に使われた worktree には触れません。git が失敗するなど、判断できないものは残します。

## 本体にもキャッシュにも絶対に触れないもの

1. `main`・`master`・`trunk`・`develop` と、`origin/HEAD` の指すブランチの worktree。
   `/home/issei/dotfiles-main` は bare リポジトリ `/home/issei/dotfiles` の linked worktree で、消すと `$HOME` のリンクがすべて切れます。
2. primary checkout。
3. 一時 worktree の置き場所（`<repo>/.worktrees/`・`<repo>/.claude/worktrees/`・`<repo>/tmp/worktrees/`・`~/<名前>-worktrees/`）の外にあるもの。
   `<repo>` は primary checkout と、保護ブランチの worktree（`dotfiles-main/.claude/worktrees/` など）です。
4. 使用中のもの: `git worktree lock` 済み、起動 script の session lock、cwd・実行ファイル・引数のどれかがその worktree を指すプロセス。
5. symlink の先。`uv cache prune` には `--force` を付けません。

残したい worktree は `git worktree lock <path>` で守れます。

## 確かめ方と導入

```bash
worktree-gc --scan-home --dry-run   # 消すものと、残すものの理由を全部出す（何も変えない）
make link
systemctl --user daemon-reload
systemctl --user enable --now worktree-gc.timer
systemctl --user list-timers worktree-gc.timer
journalctl --user -u worktree-gc.service   # 週次の結果
```

`gh` のラッパーは `~/.local/bin` が `/usr/bin` より前にあるときだけ効きます。`hc-claude`・`hc-agy` が起動時に、
`~/.config/environment.d/99-local-bin.conf` が systemd user のサービスに、この順を保証します。`environment.d` はファイル名の順に
読まれ、`99-environment.conf`（`/etc/environment`）が `PATH` を丸ごと置き換えるので、それより後の名前が要ります
（`10-local-bin.conf` では効かないことを確かめた）。

止めるときは `systemctl --user disable --now worktree-gc.timer` と `rm ~/.local/bin/gh`。
