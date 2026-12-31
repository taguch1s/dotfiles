#!/usr/bin/env bash
# .local/bin/gh（`gh pr merge` でマージが済んだときだけ worktree-gc を呼ぶ）を、作り物の本物の gh・worktree-gc・
# systemd-run で確かめる。GitHub・本物の $HOME・systemd には触れない。
set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
fixture="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$fixture"' EXIT

failures=0
ng() { printf 'NG   %s\n' "$*" >&2; failures=1; }
ok() { printf 'OK   %s\n' "$*"; }

mkdir -p "$fixture/shim" "$fixture/copy" "$fixture/real" "$fixture/home"
ln -s "$repository_root/.local/bin/gh" "$fixture/shim/gh"
cp "$repository_root/.local/bin/gh" "$fixture/copy/gh" # 別の checkout にある写し
cat >"$fixture/real/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FIXTURE/gh.log"
if [[ "$1 $2" == 'pr view' ]]; then
  [[ -z "${VIEW_STATUS:-}" ]] || exit "$VIEW_STATUS"
  printf '%s\t%s\t%s\n' "${STATE:-MERGED}" "${BRANCH:-feature/x}" "${URL:-https://github.com/owner/repo/pull/5}"
  exit 0
fi
printf 'REAL-OUT\n'
printf 'REAL-ERR\n' >&2
[[ -z "${READ_STDIN:-}" ]] || cat
exit "${GH_STATUS:-0}"
EOF
cat >"$fixture/real/fake-gc" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FIXTURE/gc.log"
printf 'GC-OUT\n'
exit "${GC_STATUS:-0}"
EOF
cat >"$fixture/real/systemd-run" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FIXTURE/systemd.log"
exit 1
EOF
chmod +x "$fixture"/real/*

# run <環境変数=値>... -- <gh の引数>...: 結果を out・err・status と、gh_log・gc_log・systemd_log に入れる
run() {
  local vars=()
  while [[ "$1" != -- ]]; do vars+=("$1"); shift; done
  shift
  rm -f "$fixture"/*.log
  status=0
  (cd "${CWD:-$fixture}" && env -i PATH="$fixture/shim:$fixture/copy:$fixture/real:/usr/bin:/bin" HOME="$fixture/home" \
    FIXTURE="$fixture" WORKTREE_GC_BIN="$fixture/real/fake-gc" "${vars[@]}" gh "$@") \
    >"$fixture/out" 2>"$fixture/err" </dev/null || status=$?
  out="$(<"$fixture/out")"
  err="$(<"$fixture/err")"
  gh_log="$(cat "$fixture/gh.log" 2>/dev/null || true)"
  gc_log="$(cat "$fixture/gc.log" 2>/dev/null || true)"
  systemd_log="$(cat "$fixture/systemd.log" 2>/dev/null || true)"
}
view_args='--json state,headRefName,url --jq [.state, .headRefName, .url] | @tsv'
merged_gc='--repo-url https://github.com/owner/repo --merged-branch feature/x'

# 1. pr merge 以外と --help は、引数も終了コードもそのまま（本物を 1 回だけ呼ぶ）
passthrough() {
  run GH_STATUS=7 -- "$@"
  [[ "$gh_log" == "$*" && "$out" == REAL-OUT && "$err" == REAL-ERR && "$status" == 7 && -z "$gc_log" ]] \
    && ok "そのまま渡す: gh $*" || ng "gh $*: status=$status gh=[$gh_log] gc=[$gc_log] out=[$out] err=[$err]"
}
passthrough --version
passthrough pr
passthrough pr list --search 'pr merge'
passthrough api -X POST repos/o/r/pulls/5/merge
passthrough -R owner/repo pr view 5
passthrough issue merge pr
passthrough pr merge --help
passthrough pr merge 5 -h

# 2. マージできたら worktree-gc を呼ぶ。標準出力は gh の分だけ
run -- pr merge 5 --squash
[[ "$status" == 0 && "$out" == REAL-OUT && "$err" == $'REAL-ERR\nGC-OUT' && "$gc_log" == "$merged_gc" && -z "$systemd_log" \
  && "$gh_log" == $'pr merge 5 --squash\n'"pr view 5 $view_args" ]] \
  && ok 'マージの後に片付け、標準出力を汚さない' || ng "マージ: status=$status out=[$out] err=[$err] gh=[$gh_log] gc=[$gc_log]"

# 3. --auto などで、まだマージされていない・確かめられないときは呼ばない
for vars in STATE=OPEN STATE=CLOSED VIEW_STATUS=1 URL=; do
  [[ "$vars" != URL= ]] || vars='URL=broken'
  run "$vars" -- pr merge 5 --auto --squash
  [[ "$status" == 0 && "$out" == REAL-OUT && -z "$gc_log" ]] && ok "マージ未確認では呼ばない（$vars）" || ng "$vars: status=$status gc=[$gc_log]"
done

# 4. gh の失敗はそのままの終了コードで、確認もしない
run GH_STATUS=4 -- pr merge 5 --squash
[[ "$status" == 4 && "$gh_log" == 'pr merge 5 --squash' && -z "$gc_log" ]] && ok 'gh の失敗をそのまま返す' || ng "失敗: status=$status gh=[$gh_log]"

# 4b. --delete-branch はマージ後にローカルブランチを消せず失敗することがある。MERGED のときだけ片付け、終了コードは変えない
for flags in -sd --delete-branch; do
  run GH_STATUS=1 STATE=MERGED -- pr merge 5 "$flags"
  [[ "$status" == 1 && "$out" == REAL-OUT && "$gc_log" == "$merged_gc" ]] \
    && ok "ブランチを消せなくても、マージ済みなら片付ける（$flags）" || ng "$flags MERGED: status=$status out=[$out] gc=[$gc_log]"
  run GH_STATUS=1 STATE=OPEN -- pr merge 5 "$flags"
  [[ "$status" == 1 && "$out" == REAL-OUT && -z "$gc_log" ]] \
    && ok "マージされていなければ片付けない（$flags）" || ng "$flags OPEN: status=$status out=[$out] gc=[$gc_log]"
done
for vars in VIEW_STATUS=1 GC_STATUS=1 GC_STATUS=75 WORKTREE_GC_BIN="$fixture/none"; do
  run GH_STATUS=3 "$vars" -- pr merge 5 -sd
  [[ "$status" == 3 ]] && ok "片付けの結果で終了コードを変えない（${vars%%=*}）" || ng "-sd $vars: status=$status"
done
run GH_STATUS=1 -- pr merge 5 -bd  # d は -b の値
[[ "$status" == 1 && "$gh_log" == 'pr merge 5 -bd' && -z "$gc_log" ]] && ok '-b の値の d を -d と取り違えない' || ng "-bd: gh=[$gh_log]"

# 5. worktree-gc が失敗しても、無くても 0
run GC_STATUS=1 -- pr merge 5
[[ "$status" == 0 && -n "$gc_log" && -z "$systemd_log" ]] && ok 'worktree-gc の失敗でも 0' || ng "gc 失敗: status=$status systemd=[$systemd_log]"
run WORKTREE_GC_BIN="$fixture/none" -- pr merge 5
[[ "$status" == 0 && "$out" == REAL-OUT ]] && ok 'worktree-gc が無くても 0' || ng "gc なし: status=$status"

# 6. 使用中（75）なら 90 秒後の再試行を 1 回予約する。予約の失敗も無視する
run GC_STATUS=75 -- pr merge 5
[[ "$status" == 0 && "$systemd_log" == *'--on-active=90s'*"$fixture/real/fake-gc $merged_gc" && "$(wc -l <"$fixture/systemd.log")" == 1 ]] \
  && ok '使用中なら 90 秒後に再試行する' || ng "再試行: status=$status systemd=[$systemd_log]"

# 7. -R の書き方と、値を取るフラグの値を番号と取り違えないこと
selects() {  # selects <pr view に渡るはずの引数> <gh の引数>...
  local want="$1"
  shift
  run -- "$@"
  [[ "$(tail -n 1 "$fixture/gh.log")" == "pr view $want $view_args" && "$gc_log" == "$merged_gc" ]] \
    && ok "対象を読む: gh $*" || ng "gh $*: gh=[$gh_log] gc=[$gc_log]"
}
selects '5 --repo owner/repo' pr merge 5 -R owner/repo --squash
selects '5 --repo owner/repo' -R owner/repo pr merge 5
selects '5 --repo owner/repo' pr -Rowner/repo merge -sd 5
selects '5 --repo owner/repo' pr merge -sdR owner/repo 5
selects '5 --repo=owner/repo' pr merge --repo=owner/repo 5
selects '5' pr merge -t 'title 9' --body 8 -F 7 --match-head-commit abc -b6 5
selects 'https://github.com/owner/repo/pull/5' pr merge https://github.com/owner/repo/pull/5 -m

# 8. 番号を省いたときは、マージの前のブランチを使う（--delete-branch の後は main に切り替わる）
git init -q -b feature/x "$fixture/work"
cat >"$fixture/real/switching-gh" <<'EOF'
#!/usr/bin/env bash
[[ "$1 $2" != 'pr merge' ]] || git symbolic-ref HEAD refs/heads/main
exec "$FIXTURE/real/plain-gh" "$@"
EOF
mv "$fixture/real/gh" "$fixture/real/plain-gh"
mv "$fixture/real/switching-gh" "$fixture/real/gh"
chmod +x "$fixture/real/gh"
CWD="$fixture/work" selects 'feature/x' pr merge --squash --delete-branch
mv "$fixture/real/plain-gh" "$fixture/real/gh"

# 9. 標準入力は本物の gh に届く
printf 'body' | env -i PATH="$fixture/shim:$fixture/real:/usr/bin:/bin" HOME="$fixture/home" FIXTURE="$fixture" READ_STDIN=1 \
  WORKTREE_GC_BIN="$fixture/real/fake-gc" gh pr merge 5 -F - >"$fixture/out" 2>/dev/null
[[ "$(<"$fixture/out")" == $'REAL-OUT\nbody' ]] && ok '標準入力を渡す' || ng "標準入力: $(<"$fixture/out")"

# 10. 本物の gh が無ければ、自分を呼び続けずに失敗する
status=0
mkdir -p "$fixture/tools"
for tool in bash env grep; do ln -s "$(type -P "$tool")" "$fixture/tools/$tool"; done
env -i PATH="$fixture/shim:$fixture/copy:$fixture/tools" gh pr list >/dev/null 2>&1 || status=$?
[[ "$status" == 127 ]] && ok '本物の gh が無ければ 127' || ng "gh なし: status=$status"

# 11. 本物の worktree-gc と繋ぎ、別の場所から owner/repo で手元のリポジトリを見つけて片付ける
home="$fixture/home"
export GIT_CONFIG_GLOBAL="$fixture/gitconfig"
printf '[user]\nname = t\nemail = t@example.invalid\n[url "file://%s/"]\ninsteadOf = https://github.com/\n' "$fixture/hub" >"$GIT_CONFIG_GLOBAL"
cp "$GIT_CONFIG_GLOBAL" "$home/.gitconfig"
git init -q --bare -b main "$fixture/hub/owner/repo.git"
git init -q -b main "$home/local-name"
git -C "$home/local-name" remote add origin https://github.com/owner/repo.git
git -C "$home/local-name" commit -q --allow-empty -m seed
git -C "$home/local-name" push -q origin main
wt="$home/local-name-worktrees/x"
git -C "$home/local-name" worktree add -q -b feature/x "$wt" main
printf 'x\n' >"$wt/x.txt"
git -C "$wt" add x.txt
git -C "$wt" commit -q -m x
git -C "$wt" push -q origin feature/x:main
run WORKTREE_GC_BIN="$repository_root/.local/bin/worktree-gc" PYTHONDONTWRITEBYTECODE=1 -- pr merge 5 -R owner/repo --squash
[[ "$status" == 0 && "$out" == REAL-OUT && ! -e "$wt" && "$err" == *'ブランチ feature/x を消した'* ]] \
  && ok '別の場所から手元の worktree を片付ける' || ng "逆引き: status=$status out=[$out] err=[$err]"

((failures == 0)) || exit 1
echo 'gh shim tests passed'
