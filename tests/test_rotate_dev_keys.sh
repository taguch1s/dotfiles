#!/usr/bin/env bash
# wsl/admin/rotate-dev-keys.sh（dev の SA の鍵の作り直し）を、作り物の gcloud と wsl.exe（dev の root）で確かめる（Issue #107）。
# - dry-run は変更を全部表示し、鍵を作らず・渡さず・無効にしない
# - --apply は、新しい鍵で dev の読み取りが通った後にだけ古い鍵を無効にし、admin の鍵のファイルを消す。鍵は消さない（delete しない）
# - 途中で止まったら古い鍵は有効なままで、実行し直すと続きから行う。終わった後の実行は何も変えない
# - 鍵の中身を表示しない
set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
rotate="$repository_root/wsl/admin/rotate-dev-keys.sh"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

failures=0
ng() { printf 'NG   %s\n' "$*" >&2; failures=1; }
ok() { printf 'OK   %s\n' "$*"; }
check() { local description="$1"; shift; if "$@"; then ok "$description"; else ng "$description"; fi; }

project=first-impression-490413
search_sa=1072791952545-compute@developer.gserviceaccount.com
search_key=8a1e4dfe31d4bbb3b783ecdc7eb8396a6f8d0951
fakes="$fixture/bin"
mkdir -p "$fakes"
# gcloud の作り物: $FAKE/keys に「SA ID 作成時刻 on|off」を 1 行ずつ持つ。SYSTEM_MANAGED の鍵は --managed-by=user が外す前提
cat >"$fakes/gcloud" <<'EOF'
#!/usr/bin/env bash
printf 'gcloud %s\n' "$*" >>"$FAKE/log"
[[ "$1 $2 $3" == 'iam service-accounts keys' ]] || exit 9
for arg in "$@"; do case "$arg" in --iam-account=*) sa="${arg#*=}" ;; esac; done
case "$4" in
  list)
    [[ " $* " == *' --managed-by=user '* ]] || exit 9
    [[ ! -e "$FAKE/list-fails" ]] || { echo 'reauth required' >&2; exit 1; }
    awk -v sa="$sa" '$1 == sa { printf "%s\t%s\t%s\n", $2, $3, ($4 == "off" ? "True" : "") }' "$FAKE/keys" ;;
  create)
    [[ ! -e "$FAKE/create-fails" ]] || { echo 'PERMISSION_DENIED' >&2; exit 1; }
    n=$(($(cat "$FAKE/count" 2>/dev/null || echo 0) + 1)); echo "$n" >"$FAKE/count"
    printf '{"type": "service_account", "client_email": "%s", "private_key_id": "new%s", "private_key": "SECRET-BODY"}\n' "$sa" "$n" >"$5"
    stat -c %a "$5" >>"$FAKE/modes"
    echo "$sa new$n $(date -u +%Y-%m-%dT%H:%M:%SZ) on" >>"$FAKE/keys" ;;
  disable)
    [[ ! -e "$FAKE/disable-fails" ]] || { echo 'UNAVAILABLE' >&2; exit 1; }
    sed -i "s/^\($sa $5 .*\) on$/\1 off/" "$FAKE/keys" ;;
  *) exit 9 ;;
esac
EOF
# wsl.exe の作り物: dev の root の鍵は $FAKE/dev/<名前>.json
cat >"$fakes/wsl.exe" <<'EOF'
#!/usr/bin/env bash
[[ "$1 $2 $3 $4 $5 $6 $7 $8" == '--cd / -d dev -u root --exec bash' ]] || { echo "wsl: $*"; exit 9; }
[[ "$9" == /home/issei/dotfiles-main/wsl/dev/setup-gcp-sa-token.sh ]] || exit 9
shift 9
printf 'dev %s\n' "$*" >>"$FAKE/log"
name="$2" key="$FAKE/dev/$2.json"
id() { sed 's/.*"private_key_id": "\([^"]*\)".*/\1/' "$1"; }
case "$1" in
  --key-status)
    [[ ! -e "$FAKE/old-script" ]] || { echo 'Usage: setup-gcp-sa-token.sh'; exit 2; }
    printf 'key_id\t%s\r\n' "$([[ ! -f "$key" ]] || id "$key")"
    [[ ! -e "$FAKE/from-user-$name" ]] || printf 'from_user\t%s\r\n' "$(id "$key")"
    [[ ! -e "$FAKE/wait-$name" ]] || printf 'wait\t古い鍵を持っているかもしれない\033[31m runtime\r\n'
    [[ -e "$FAKE/cut" ]] || printf 'end\r\n' ;;
  --install-key)
    [[ "$3" == --apply ]] || exit 9
    cat >"$FAKE/incoming"
    if [[ -e "$FAKE/install-broken" ]]; then echo 'setup-gcp-sa-token: 標準入力が SA の鍵ではない'; exit 1; fi
    left="$(cat "$FAKE/not-ready" 2>/dev/null || echo 0)"
    if ((left > 0)); then echo $((left - 1)) >"$FAKE/not-ready"; echo 'setup-gcp-sa-token: 新しい鍵で token を作れなかった'; exit 1; fi
    mv "$FAKE/incoming" "$key" ;;
  --verify-key)
    [[ ! -e "$FAKE/verify-fails-$name" ]] || { echo '403 denied'; exit 1; }
    echo "OK   $name: 鍵 $(id "$key") で作った token で gcloud が通った" ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$fakes"/*

key_json() {  # key_json <SA の名前> <ID> <path>
  mkdir -p "$(dirname "$3")"
  printf '{"type": "service_account", "client_email": "%s@%s.iam.gserviceaccount.com", "private_key_id": "%s", "private_key": "SECRET-BODY"}\n' "$1" "$project" "$2" >"$3"
}
names=(mlbot-colab dev-deployer dev-infra-viewer)
case_no=0
new_case() {  # 今の状態: SA ごとに作業ユーザーが読めた鍵が 1 つずつ有効で、admin に鍵のファイルがある
  case_no=$((case_no + 1))
  FAKE="$fixture/case$case_no/fake" home="$fixture/case$case_no/home"
  export FAKE
  mkdir -p "$FAKE/dev" "$home"
  : >"$FAKE/log"
  local name
  for name in "${names[@]}"; do
    key_json "$name" "old-$name" "$FAKE/dev/$name.json"
    echo "$name@$project.iam.gserviceaccount.com old-$name 2026-11-29T17:19:17Z on" >>"$FAKE/keys"
  done
  echo "$search_sa $search_key 2026-07-12T12:13:56Z on" >>"$FAKE/keys"
  key_json dev-deployer old-dev-deployer "$home/.config/dev-deployer/gcp-deployer-key.json"
  key_json dev-infra-viewer old-dev-infra-viewer "$home/.config/dev-infra/gcp-viewer-key.json"
  key_json mlbot-colab old-mlbot-colab "$home/.config/mlbot/colab-sa.json"
}
run() {  # run <引数...>: 出力を $out、終了コードを $status に
  status=0
  out="$(PATH="$fakes:$PATH" HOME="$home" DOTFILES_ROLE_FILE="${role_file:-$fixture/none}" ROTATE_WSL="$fakes/wsl.exe" ROTATE_RETRY_SECONDS=0 \
    bash "$rotate" "$@" 2>&1)" || status=$?
}
changes() { grep -E 'keys (create|disable|enable|delete)|--install-key' "$FAKE/log" || true; }
state() { awk -v id="$1" '$2 == id { print $4 }' "$FAKE/keys"; }
has() { grep -qF -- "$1" <<<"$out"; }
snapshot() { find "$home" "$FAKE/dev" "$FAKE/keys" -type f -exec sha256sum {} + | sort; find "$home" | sort; }

# 1. dry-run
new_case
before="$(snapshot)"
run
check 'dry-run は終了コード 0 で、何も変えない' test "$status:$(changes):$(snapshot)" = "0::$before"
for name in "${names[@]}"; do
  sa="$name@$project.iam.gserviceaccount.com"
  check "dry-run: $name の鍵を作る・渡す・確かめる・無効にする・消すを表示する" bash -c '
    grep -qF "(dry-run) gcloud iam service-accounts keys create" <<<"$1" && grep -qF -- "--install-key $2 --apply" <<<"$1" \
    && grep -qF "(dry-run) dev で、$2 の今の鍵の token" <<<"$1" && grep -qF "(dry-run) gcloud iam service-accounts keys disable old-$2 --iam-account=$3" <<<"$1" \
    && grep -qF "gcloud iam service-accounts keys enable old-$2 --iam-account=$3" <<<"$1"' _ "$out" "$name" "$sa"
done
check 'dry-run: Search Console 用の鍵を無効にすることを表示する' has "(dry-run) gcloud iam service-accounts keys disable $search_key --iam-account=$search_sa"
check 'dry-run: 消すファイルを表示する' has "(dry-run) rm $home/.config/mlbot/colab-sa.json"

# 2. --apply
run --apply
check '--apply は終了コード 0' test "$status" = 0 || printf '%s\n' "$out" >&2
for name in "${names[@]}"; do
  check "$name: dev の鍵が新しくなり、古い鍵は無効、新しい鍵は有効" \
    bash -c '! grep -q "old-" "$1" && [[ "$2" == off ]]' _ "$FAKE/dev/$name.json" "$(state "old-$name")"
done
check '新しい鍵は 3 つで、どれも有効' test "$(grep -c ' new[0-9]* .* on$' "$FAKE/keys")" = 3
check 'Search Console 用の鍵も無効' test "$(state "$search_key")" = off
check '鍵は消さない・有効に戻さない' bash -c '! grep -qE "keys (delete|enable)" "$1"' _ "$FAKE/log"
check '一時の鍵は 0600 で作る' test "$(sort -u "$FAKE/modes")" = 600
check 'admin に鍵のファイルを残さない' test -z "$(find "$home" -name '*.json*')"
check '鍵の中身を表示しない' bash -c '! grep -q SECRET-BODY <<<"$1"' _ "$out"
check '戻す 1 行を出す' has "wsl -d Ubuntu-24.04 -- gcloud iam service-accounts keys enable old-mlbot-colab --iam-account=mlbot-colab@$project.iam.gserviceaccount.com"
check '確かめが無効化より先' bash -c '
  v="$(grep -n -- "--verify-key mlbot-colab" "$1" | head -n1 | cut -d: -f1)"; d="$(grep -n "keys disable old-mlbot-colab" "$1" | cut -d: -f1)"; ((v < d))' _ "$FAKE/log"
: >"$FAKE/log"; before="$(snapshot)"
run --apply
check '2 回目の --apply は何も変えない' test "$status:$(changes):$(snapshot)" = "0::$before"
check '2 回目も戻す 1 行を出す' has "keys enable old-dev-deployer"

# 3. 確かめが通らない SA は、何も無効にせずに止まる。ほかの SA は進む。実行し直すと続きから行う
new_case; touch "$FAKE/verify-fails-dev-deployer"
run --apply
check '確かめが通らなければ終了コード 1' test "$status" = 1
check '確かめが通らない SA の古い鍵は有効なまま' test "$(state old-dev-deployer)" = on
check 'ほかの SA は終わる' test "$(state old-dev-infra-viewer):$(state old-mlbot-colab)" = off:off
check 'admin の古い鍵のファイルも残す' test -f "$home/.config/dev-deployer/gcp-deployer-key.json"
rm "$FAKE/verify-fails-dev-deployer"; created="$(cat "$FAKE/count")"
run --apply
check '実行し直すと、作った鍵で続けて終わる' test "$status:$(state old-dev-deployer):$(cat "$FAKE/count")" = "0:off:$created"
check '続きの後も admin に鍵のファイルを残さない' test -z "$(find "$home" -name '*.json*')"

# 4. 作ったばかりの鍵がまだ使えない間は渡し直す。使えるようにならなければ、古い鍵のまま止まる
new_case; echo 3 >"$FAKE/not-ready"
run --apply --skip dev-deployer --skip dev-infra-viewer --skip search-console
check '使えるようになるまで渡し直す' test "$status:$(state old-mlbot-colab)" = 0:off
check '--skip したものは変えない' test "$(state old-dev-deployer):$(state "$search_key")" = on:on
new_case; echo 99 >"$FAKE/not-ready"
run --apply --skip dev-deployer --skip dev-infra-viewer --skip search-console
check '使えるようにならなければ、古い鍵を無効にせずに止まる' bash -c '[[ "$1" == 1 && "$2" == on ]] && grep -q old-mlbot-colab "$3"' _ "$status" "$(state old-mlbot-colab)" "$FAKE/dev/mlbot-colab.json"
new_case; touch "$FAKE/install-broken"
run --apply --skip dev-deployer --skip dev-infra-viewer --skip search-console
check 'ほかの理由で渡せなければ、渡し直さずに止まる' test "$status:$(grep -c -- '--install-key' "$FAKE/log"):$(state old-mlbot-colab)" = 1:1:on

# 5. 待つ理由（移していない・古い runtime）があれば、その SA は何も変えない
new_case; touch "$FAKE/wait-mlbot-colab"
run
check 'dry-run が待つ理由を出す（制御文字は落とす）' bash -c '[[ "$1" == *"! 古い鍵を持っているかもしれない[31m runtime"* && "$1" != *$'"'\\033'"'* ]]' _ "$out"
check 'dry-run も待つ SA があれば終了コード 1' test "$status" = 1
run --apply
check '待つ SA は鍵も作らない' bash -c '! grep -qE "keys create .*mlbot-colab|install-key mlbot-colab" "$1" && [[ "$2" == on ]]' _ "$FAKE/log" "$(state old-mlbot-colab)"
check '待つ SA があれば終了コード 1、ほかは終わる' test "$status:$(state old-dev-deployer)" = 1:off

# 6. 前の実行が途中で切れた状態
new_case; echo "mlbot-colab@$project.iam.gserviceaccount.com orphan 2026-12-13T00:00:00Z on" >>"$FAKE/keys"  # 作ったがファイルが残らなかった鍵
run --apply
check 'ファイルの残らなかった鍵も無効にする' test "$status:$(state orphan)" = 0:off
new_case; touch "$FAKE/disable-fails"
run --apply
check '無効にできなければ終了コード 1 で、admin のファイルを残す' bash -c '[[ "$1" == 1 && -f "$2" ]]' _ "$status" "$home/.config/mlbot/colab-sa.json"
rm "$FAKE/disable-fails"; created="$(cat "$FAKE/count")"
run --apply
check '無効にし直すだけで終わる（鍵は作らない）' test "$status:$(cat "$FAKE/count"):$(state old-mlbot-colab)" = "0:$created:off"

# 7. 作り直した鍵が無効・90 日より古いときは、また作り直す
sed -i 's/^\(dev-deployer.* new[0-9]* [^ ]*\) on$/\1 off/; s/^\(dev-infra-viewer.* new[0-9]*\) [^ ]* on$/\1 2026-01-01T00:00:00Z on/' "$FAKE/keys"
run --apply
check '無効・古い鍵は作り直す' test "$status:$(cat "$FAKE/count")" = "0:$((created + 2))"

# 作り直した後でも、--uninstall で作業ユーザーの側に戻してから移し直した鍵は、作り直す
created="$(cat "$FAKE/count")"; touch "$FAKE/from-user-mlbot-colab"
run
check 'dry-run: 作業ユーザーの側から移した鍵は、新しくても作り直す' has "(dry-run) gcloud iam service-accounts keys create $home/.config/gcp-key-rotation/mlbot-colab.json"
rm "$FAKE/from-user-mlbot-colab"
# 使えなくなった作りかけの鍵・途中のファイルは残さない
key_json mlbot-colab dead "$home/.config/gcp-key-rotation/mlbot-colab.json"; touch "$home/.config/gcp-key-rotation/x.partial"
run --apply
check '使えない作りかけの鍵と .partial を消し、鍵は作らない' test "$status:$(cat "$FAKE/count"):$(find "$home/.config/gcp-key-rotation" -type f ! -name .lock)" = "0:$created:"

# 8. 何も変えずに止まる場合
new_case; touch "$FAKE/list-fails"; run --apply
check '鍵の一覧を読めなければ何も変えない' test "$status:$(changes)" = "1:"
new_case; touch "$FAKE/old-script"; run --apply
check 'dev のスクリプトが古ければ SA の鍵は変えず、pull の行を出す' bash -c '[[ "$1" == 1 && "$2" == *"pull --ff-only"* ]] && ! grep -q "keys create" "$3"' _ "$status" "$out" "$FAKE/log"
new_case; touch "$FAKE/cut"; run --apply
check 'dev の返事が途中で切れていれば SA の鍵は変えない' bash -c '[[ "$1" == 1 ]] && ! grep -q "keys create" "$2"' _ "$status" "$FAKE/log"
new_case; touch "$FAKE/create-fails"; run --apply
check '鍵を作れなければ古い鍵は有効なまま' test "$status:$(state old-mlbot-colab)" = 1:on
new_case; key_json other x "$home/.config/mlbot/colab-sa.old.json"; run --apply
check '別の SA の鍵のファイルは消さない' test -f "$home/.config/mlbot/colab-sa.old.json"
new_case; echo dev >"$fixture/role"; role_file="$fixture/role" run
check 'dev では動かさない' bash -c '[[ "$1" == 1 && "$2" == *"admin"* && ! -s "$3" ]]' _ "$status" "$out" "$FAKE/log"
run --skip typo
check '知らない名前の --skip は断る' test "$status" = 2

exit "$failures"
