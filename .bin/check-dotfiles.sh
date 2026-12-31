#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# sandbox の中では unix ソケットを作れない（PermissionError）。そのときだけ、ソケットが要る検査を SKIP にする。
# PermissionError 以外の失敗は traceback を出して検査全体を止める。dev ディストリでは空になり、全部実行する。
unix_socket_denied="$(python3 -c '
import socket
try:
    socket.socket(socket.AF_UNIX).close()
except PermissionError as error:
    print(error)
')"
socket_test() {  # socket_test <tests の下の bash の検査>
  if [[ -n "$unix_socket_denied" ]]; then
    printf 'SKIP  %s: unix ソケットを作れない（PermissionError: %s）。sandbox の外で実行してください\n' "$1" "$unix_socket_denied"
    return
  fi
  bash "$root/tests/$1"
}
# commit 前の hook から呼ばれると GIT_DIR・GIT_INDEX_FILE などが入っている。fixture の git に引き継がない。
without_git_env() { (unset $(compgen -e | grep '^GIT_' || true); "$@"); }

"$root/.bin/doctor-agent-terminal.sh" --worktree-safe
bash "$root/tests/test_herdr_codex_orchestrate.sh"
bash "$root/tests/test_hc_claude.sh"
bash "$root/tests/test_hc_agy.sh"
socket_test test_hc_supervisor.sh
PYTHONDONTWRITEBYTECODE=1 python3 "$root/tests/test_hc_supervisor_resources.py"
socket_test test_awake_keeper.sh
without_git_env bash "$root/tests/test_workflow_pre_push.sh"
without_git_env bash "$root/tests/test_codex_worktree.sh"
PYTHONDONTWRITEBYTECODE=1 without_git_env python3 "$root/tests/test_worktree_gc.py"
without_git_env bash "$root/tests/test_gh_shim.sh"
PYTHONDONTWRITEBYTECODE=1 python3 "$root/tests/test_workflow_progress_validator.py"
bash "$root/tests/test_setup_hc_remote_gcp.sh"
bash "$root/tests/test_setup_dev_infra_viewer_gcp.sh"
bash "$root/tests/test_setup_dev_deployer_gcp.sh"
bash "$root/tests/test_verify_dev_boundary.sh"
bash "$root/tests/test_setup_gcp_sa_token.sh"
bash "$root/tests/test_rotate_dev_keys.sh"
socket_test test_gcloud_shim.sh
PYTHONDONTWRITEBYTECODE=1 python3 "$root/tests/test_gcp_sa_token_refresh.py"
if [[ -n "$unix_socket_denied" ]]; then
  printf 'SKIP  test_colab_token.py: unix ソケットを作れない（PermissionError: %s）。sandbox の外で実行してください\n' "$unix_socket_denied"
else
  PYTHONDONTWRITEBYTECODE=1 python3 "$root/tests/test_colab_token.py"
fi
PYTHONDONTWRITEBYTECODE=1 python3 "$root/tests/test_hc_permission.py"
PYTHONDONTWRITEBYTECODE=1 python3 "$root/tests/test_claude_topic_goal.py"
PYTHONDONTWRITEBYTECODE=1 python3 "$root/tests/test_hc_tab_restore.py"
PYTHONDONTWRITEBYTECODE=1 python3 "$root/tests/test_claude_token_metrics.py"
PYTHONDONTWRITEBYTECODE=1 python3 "$root/tests/test_claude_statusline.py"
PYTHONDONTWRITEBYTECODE=1 python3 "$root/tests/test_manage_dotfiles_configs.py"
PYTHONDONTWRITEBYTECODE=1 python3 "$root/tests/test_dotfiles_autosync.py"
PYTHONDONTWRITEBYTECODE=1 python3 "$root/tests/test_hc_remote.py"
PYTHONDONTWRITEBYTECODE=1 python3 "$root/.bin/test-herdr-codex-status.py"
PYTHONDONTWRITEBYTECODE=1 python3 "$root/.bin/check-prompt-rules.py" --root "$root"
PYTHONDONTWRITEBYTECODE=1 python3 "$root/tests/test_prompt_rules.py"
git -C "$root" diff --check

# 既知の認証情報形式を管理対象ファイルから検出する。検出時はコミットを止める。
if git -C "$root" grep -nEI \
  '(-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----|github_pat_[A-Za-z0-9_]{20,}|gh[pousr]_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9]{20,})' -- . \
  ':!docs/**'; then
  echo 'NG    認証情報らしき値を検出しました。リポジトリ外のローカル設定へ移してください。' >&2
  exit 1
fi

echo 'OK    管理対象と秘密情報の検査'
