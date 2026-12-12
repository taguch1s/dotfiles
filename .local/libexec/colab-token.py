"""dev: Colab CLI（google-colab-cli）の `--auth adc` を、root が作る 1 時間の token で動かす（dotfiles Issue #110）。

.local/bin/colab が、Colab CLI の Python（uv tool の venv）で `python -I` として起動する。
Colab CLI の ADC の読み込み（colab_cli.auth._get_adc_credentials）だけを、/run/gcp-sa-token/colab-user/token を読む
google.oauth2 の Credentials に差し替え、あとは Colab CLI の main をそのまま動かす。refresh token は読まない。
token の期限が近づくと、Credentials の refresh_handler がファイルを読み直す（足りなければ root に作り直しを頼む）。
設計と手順は docs/gcp-sa-token.md の「Colab のログイン」。
"""

import datetime
import os
import socket
import sys
import time

TOKEN_DIR = os.environ.get("COLAB_TOKEN_DIR", "/run/gcp-sa-token/colab-user")
SOCKET = os.environ.get("GCP_SA_TOKEN_SOCKET", "/run/gcp-sa-token-refresh.sock")
WAIT_S = float(os.environ.get("GCP_SA_TOKEN_WAIT", "30"))
MIN_REMAINING_S = 600  # 1 回の colab の呼び出し（mlbot-remote は最大 600 秒で打ち切る）の間は切れないように


def say(message: str) -> None:
    print(f"colab（dotfiles の colab-token）: {message}", file=sys.stderr)


def read_token() -> tuple[str, int]:
    """(token, 期限の UNIX 時刻)。読めなければ ("", -1)。"""
    try:
        with open(os.path.join(TOKEN_DIR, "token")) as handle:
            token = handle.read().strip()
        with open(os.path.join(TOKEN_DIR, "expiry")) as handle:
            expiry = int(handle.read().strip())
    except (OSError, ValueError):
        return "", -1
    return token, expiry


def request_refresh() -> str:
    """root の作り直しを socket で頼み、返事の最後の行を返す。"""
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(WAIT_S)
            conn.connect(SOCKET)
            conn.shutdown(socket.SHUT_WR)
            reply = b""
            while chunk := conn.recv(4096):
                reply += chunk
    except OSError as error:
        return f"socket {SOCKET} に繋げなかった（{error}）"
    lines = reply.decode(errors="replace").strip().splitlines()
    return lines[-1] if lines else "返事がなかった"


def fresh_token(min_remaining: int) -> tuple[str, datetime.datetime]:
    """残りが min_remaining 秒以上の token と、その期限（google-auth の形: naive な UTC）。無ければ終了コード 1 で止まる。"""
    token, expiry = read_token()
    if not token or expiry - time.time() < min_remaining:
        reply = request_refresh()
        token, expiry = read_token()
        left = int(expiry - time.time())
        if not token or left < 60:
            say(f"token の期限が切れていて、作り直せなかった: {TOKEN_DIR}/token（{reply}）")
            say("dev の root で wsl/dev/setup-gcp-sa-token.sh を入れたか、journalctl -u 'gcp-sa-token-refresh*' を確かめる"
                "（docs/gcp-sa-token.md）")
            sys.exit(1)
        if left < min_remaining:
            say(f"token の残りが {left} 秒のまま動かす（作り直しの結果: {reply}）")
    when = datetime.datetime.fromtimestamp(expiry, datetime.timezone.utc).replace(tzinfo=None)
    return token, when


def main() -> int:
    import colab_cli.auth as colab_auth
    from google.oauth2.credentials import Credentials

    if not callable(getattr(colab_auth, "_get_adc_credentials", None)):
        say("この版の Colab CLI には colab_cli.auth._get_adc_credentials が無い。.local/libexec/colab-token.py を直す")
        return 1

    def refresh_handler(request, scopes=None):  # google-auth が期限の近い token を作り直すときに呼ぶ
        return fresh_token(min_remaining=300)  # google-auth は期限の 3 分 45 秒前から作り直す

    def token_credentials():
        token, expiry = fresh_token(MIN_REMAINING_S)
        return Credentials(token=token, expiry=expiry, refresh_handler=refresh_handler)

    def refuse_login(*args, **kwargs):  # .local/bin/colab が --auth を adc にするので、ここには来ないはず（最後の守り）
        say("新しい Google のログインは始めない。--auth を外して実行する（docs/gcp-sa-token.md の「Colab のログイン」）")
        sys.exit(2)

    colab_auth._get_adc_credentials = token_credentials
    colab_auth._get_google_auth_credentials = refuse_login
    from colab_cli.cli import main as colab_main
    sys.argv[0] = "colab"  # Colab CLI の使い方の表示に出る名前
    colab_main()  # typer が終了コードで抜ける
    return 0


if __name__ == "__main__":
    sys.exit(main())
