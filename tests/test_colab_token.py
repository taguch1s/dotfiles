""".local/bin/colab と .local/libexec/colab-token.py（Colab CLI の `--auth adc` を root が作る 1 時間の token で動かす。
Issue #110）を、作り物の Colab CLI（colab_cli）と google.oauth2 で確かめる。

- token のディレクトリがあれば包む形で動き、無ければ本物の colab をそのまま動かす
- Colab CLI の ADC の読み込みだけを、token のファイルを読む Credentials に差し替える（refresh token は使わない）
- 期限が近ければ作り直しを socket で頼み、refresh_handler はファイルを読み直す
- token が無く作り直せなければ、理由を出して終了コード 1（Colab CLI を動かさない）
- 新しい Google のログインを始めない（--auth が無ければ adc、adc 以外は断る。Issue #107）
"""

import os
import socket
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WRAPPER = ROOT / ".local/bin/colab"
LIBEXEC = ROOT / ".local/libexec/colab-token.py"

FAKE_AUTH = """
def _get_adc_credentials():
    raise SystemExit("本物の ADC を読んだ")

def _get_google_auth_credentials(config_path):
    raise SystemExit("新しいログインを始めた")
"""
# 作り物の Colab CLI: ADC の資格情報を受け取り、token・期限を表示し、refresh_handler を 1 回呼ぶ
FAKE_CLI = """
import sys
from colab_cli import auth

def main():
    if "login" in sys.argv:
        auth._get_google_auth_credentials(None)
    creds = auth._get_adc_credentials()
    print("argv0", sys.argv[0], "args", " ".join(sys.argv[1:]))
    print("token", creds.token, "expiry", creds.expiry.isoformat())
    token, expiry = creds.refresh_handler(None, scopes=None)
    print("refreshed", token)
    sys.exit(0)
"""
FAKE_CREDENTIALS = """
class Credentials:
    def __init__(self, token=None, expiry=None, refresh_handler=None, **kwargs):
        assert not kwargs, kwargs
        self.token, self.expiry, self.refresh_handler = token, expiry, refresh_handler
"""


class ColabTokenTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.lib = self.dir / "lib"
        for path, text in (("colab_cli/__init__.py", ""), ("colab_cli/auth.py", FAKE_AUTH), ("colab_cli/cli.py", FAKE_CLI),
                           ("google/__init__.py", ""), ("google/oauth2/__init__.py", ""),
                           ("google/oauth2/credentials.py", FAKE_CREDENTIALS)):
            (self.lib / path).parent.mkdir(parents=True, exist_ok=True)
            (self.lib / path).write_text(textwrap.dedent(text))
        self.tokens = self.dir / "run/colab-user"
        self.socket = str(self.dir / "refresh.sock")
        self.server = None

    def tearDown(self):
        if self.server:
            self.server.close()
        self.tmp.cleanup()

    def write_token(self, token: str, left: int) -> None:
        self.tokens.mkdir(parents=True, exist_ok=True)
        (self.tokens / "token").write_text(token)
        (self.tokens / "expiry").write_text(f"{int(time.time()) + left}\n")

    def serve_refresh(self, token: str) -> list:
        """root の作り直しの socket の作り物: 繋がれたら token を作り直して ok を返す。"""
        calls = []
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(self.socket)
        self.server.listen(4)

        def loop():
            while True:
                try:
                    conn, _ = self.server.accept()
                except OSError:
                    return
                calls.append(1)
                self.write_token(token, 3599)
                conn.sendall(b"ok colab-user=3599\n")
                conn.close()

        threading.Thread(target=loop, daemon=True).start()
        return calls

    def run_libexec(self, *args: str) -> subprocess.CompletedProcess:
        env = {"PATH": "/usr/bin:/bin", "PYTHONPATH": str(self.lib), "COLAB_TOKEN_DIR": str(self.tokens),
               "GCP_SA_TOKEN_SOCKET": self.socket, "GCP_SA_TOKEN_WAIT": "3"}
        return subprocess.run([sys.executable, str(LIBEXEC), *args], env=env, capture_output=True, text=True, timeout=60)

    def test_uses_the_token_file_instead_of_adc(self):
        self.write_token("ya29.colab", 3000)
        done = self.run_libexec("--auth", "adc", "usage")
        self.assertEqual(done.returncode, 0, done.stderr)
        lines = done.stdout.splitlines()
        self.assertEqual(lines[0], "argv0 colab args --auth adc usage")
        self.assertTrue(lines[1].startswith("token ya29.colab expiry "), lines[1])
        self.assertEqual(lines[2], "refreshed ya29.colab")  # refresh_handler はファイルを読み直す
        self.assertNotIn("本物の ADC", done.stdout + done.stderr)

    def test_requests_a_refresh_when_the_token_is_short(self):
        self.write_token("ya29.old", 100)
        calls = self.serve_refresh("ya29.new")
        done = self.run_libexec("sessions")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("token ya29.new expiry", done.stdout)
        self.assertGreaterEqual(len(calls), 1)

    def test_stops_when_there_is_no_token_and_no_refresh(self):
        done = self.run_libexec("usage")
        self.assertEqual(done.returncode, 1)
        self.assertIn("作り直せなかった", done.stderr)
        self.assertNotIn("Traceback", done.stderr)
        self.assertNotIn("argv0", done.stdout)  # Colab CLI のコマンドを動かさない

    def test_stops_when_colab_cli_changed(self):
        (self.lib / "colab_cli/auth.py").write_text("")
        self.write_token("ya29.colab", 3000)
        done = self.run_libexec("usage")
        self.assertEqual(done.returncode, 1)
        self.assertIn("_get_adc_credentials が無い", done.stderr)

    def make_tool(self) -> Path:
        """uv tool の venv の作り物: bin/python は作り物の lib で Python を動かし、bin/colab は本物の colab の代わり。"""
        tool = self.dir / "tool"
        (tool / "bin").mkdir(parents=True)
        # 本物の venv は -I でも自分の site-packages を読む。作り物は -I を外して PYTHONPATH で読ませる（-I が付くことは確かめる）
        (tool / "bin/python").write_text(
            f'#!/bin/sh\n[ "$1" = -I ] || {{ echo "no -I" >&2; exit 9; }}\nshift\n'
            f'PYTHONPATH="{self.lib}" exec "{sys.executable}" "$@"\n')
        (tool / "bin/colab").write_text('#!/bin/sh\necho "REAL colab $*"\n')
        for name in ("python", "colab"):
            (tool / "bin" / name).chmod(0o755)
        return tool

    def run_wrapper(self, tool: Path, *args: str) -> subprocess.CompletedProcess:
        env = {"PATH": "/usr/bin:/bin", "HOME": str(self.dir), "COLAB_TOOL_DIR": str(tool),
               "COLAB_TOKEN_DIR": str(self.tokens), "GCP_SA_TOKEN_SOCKET": self.socket}
        return subprocess.run(["bash", str(WRAPPER), *args], env=env, capture_output=True, text=True, timeout=60)

    def test_wrapper_runs_the_real_colab_before_install(self):
        done = self.run_wrapper(self.make_tool(), "--auth", "adc", "usage")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.strip(), "REAL colab --auth adc usage")

    def test_wrapper_uses_the_token_after_install(self):
        tool = self.make_tool()
        self.write_token("ya29.colab", 3000)
        done = self.run_wrapper(tool, "--auth", "adc", "sessions")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("argv0 colab args --auth adc sessions", done.stdout)
        self.assertIn("token ya29.colab", done.stdout)

    def test_wrapper_never_starts_a_login(self):
        tool = self.make_tool()
        for installed in (False, True):  # token のディレクトリが無い間（起動の直後など）も同じ
            if installed:
                self.write_token("ya29.colab", 3000)
            prefix = "argv0 colab args" if installed else "REAL colab"
            for args, expected in (
                (("sessions",), "--auth adc sessions"),
                (("--auth=ADC", "sessions"), "--auth=ADC sessions"),
                (("--config", "s.json", "sessions"), "--auth adc --config s.json sessions"),
                (("run", "x.py", "--auth", "oauth2"), "--auth adc run x.py --auth oauth2"),  # スクリプトの引数
            ):
                with self.subTest(installed=installed, args=args):
                    done = self.run_wrapper(tool, *args)
                    self.assertEqual(done.returncode, 0, done.stderr)
                    self.assertEqual(done.stdout.splitlines()[0], f"{prefix} {expected}")
            for args in (("--auth", "oauth2", "sessions"), ("--auth=oauth2", "sessions"), ("--auth",),
                         ("-c", "adc", "--auth", "oauth2", "usage"), ("--auth", "adc", "--auth", "oauth2", "usage")):
                with self.subTest(installed=installed, refused=args):
                    done = self.run_wrapper(tool, *args)
                    self.assertEqual(done.returncode, 2)
                    self.assertIn("使えない", done.stderr)
                    self.assertEqual(done.stdout, "")

    def test_wrapper_without_arguments_shows_the_usage(self):
        done = self.run_wrapper(self.make_tool())
        self.assertEqual(done.stdout.strip(), "REAL colab")

    def test_libexec_refuses_the_login_function(self):
        self.write_token("ya29.colab", 3000)
        done = self.run_libexec("login")
        self.assertEqual(done.returncode, 2)
        self.assertIn("ログインは始めない", done.stderr)
        self.assertNotIn("新しいログインを始めた", done.stdout + done.stderr)

    def test_wrapper_without_colab_cli(self):
        self.write_token("ya29.colab", 3000)
        done = self.run_wrapper(self.dir / "no-tool", "usage")
        self.assertEqual(done.returncode, 127)
        self.assertIn("Colab CLI がない", done.stderr)


if __name__ == "__main__":
    os.environ.pop("PYTHONPATH", None)
    unittest.main(verbosity=1)
