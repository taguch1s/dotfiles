"""wsl/dev/gcp-sa-token/gcp-sa-token-refresh を、その場で作った RSA の鍵と、手元の作り物の token の窓口で確かめる（Issue #107）。

窓口は JWT の署名を openssl で検証し、claims（iss・scope・aud・iat・exp）を確かめてから token を返す。
"""

import base64
import grp
import http.server
import json
import os
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "wsl/dev/gcp-sa-token/gcp-sa-token-refresh"
OPENSSL = "/usr/bin/openssl"
GROUP = grp.getgrgid(os.getgid()).gr_name


def unb64(text: str) -> bytes:
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


class TokenEndpoint(http.server.BaseHTTPRequestHandler):
    public_key = ""
    calls: list[dict] = []
    fail_with = 0

    def log_message(self, *args):  # 標準エラーを汚さない
        pass

    def do_POST(self):
        body = urllib.parse.parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
        assertion = body["assertion"][0]
        header, claims, signature = assertion.split(".")
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "pub.pem").write_text(self.public_key)
            Path(tmp, "sig").write_bytes(unb64(signature))
            verified = subprocess.run(
                [OPENSSL, "dgst", "-sha256", "-verify", f"{tmp}/pub.pem", "-signature", f"{tmp}/sig"],
                input=f"{header}.{claims}".encode(), capture_output=True, check=False,
            ).returncode == 0
        call = {"grant_type": body["grant_type"][0], "header": json.loads(unb64(header)),
                "claims": json.loads(unb64(claims)), "verified": verified}
        TokenEndpoint.calls.append(call)
        if TokenEndpoint.fail_with:
            self.send_response(TokenEndpoint.fail_with)
            payload = {"error": "invalid_grant", "error_description": "Invalid JWT Signature."}
        else:
            self.send_response(200)
            payload = {"access_token": f"ya29.fake-{len(TokenEndpoint.calls)}", "expires_in": 3599, "token_type": "Bearer"}
        data = json.dumps(payload).encode()
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


class RefreshTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        try:
            cls.server = http.server.HTTPServer(("127.0.0.1", 0), TokenEndpoint)
        except PermissionError as error:  # sandbox の中では待ち受けられない
            raise unittest.SkipTest(f"127.0.0.1 で待ち受けられない: {error}")
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.token_uri = f"http://127.0.0.1:{cls.server.server_port}/token"

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.keys = self.dir / "keys"
        self.out = self.dir / "out"
        self.keys.mkdir(mode=0o700)
        TokenEndpoint.calls = []
        TokenEndpoint.fail_with = 0

    def tearDown(self):
        self.tmp.cleanup()

    def add_key(self, name: str, **override) -> None:
        pem = self.dir / f"{name}.pem"
        subprocess.run([OPENSSL, "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", str(pem)],
                       check=True, capture_output=True)
        TokenEndpoint.public_key = subprocess.run([OPENSSL, "pkey", "-in", str(pem), "-pubout"],
                                                  check=True, capture_output=True, text=True).stdout
        key = {"type": "service_account", "project_id": "p", "private_key_id": f"kid-{name}",
               "private_key": pem.read_text(), "client_email": f"{name}@p.iam.gserviceaccount.com",
               "token_uri": self.token_uri, **override}
        path = self.keys / f"{name}.json"
        path.write_text(json.dumps(key))
        path.chmod(0o600)
        pem.unlink()

    def refresh(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, "-I", str(SCRIPT), "--keys-dir", str(self.keys), "--out-dir", str(self.out),
             "--group", GROUP, *args],
            capture_output=True, text=True, timeout=60,
        )

    def test_mints_a_one_hour_token_signed_by_the_key(self):
        self.add_key("dev-infra-viewer")
        before = int(time.time())
        done = self.refresh()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertRegex(done.stdout.strip().splitlines()[-1], r"^ok dev-infra-viewer=359\d$")
        (call,) = TokenEndpoint.calls
        self.assertTrue(call["verified"], "JWT の署名が鍵の公開鍵で検証できない")
        self.assertEqual(call["grant_type"], "urn:ietf:params:oauth:grant-type:jwt-bearer")
        self.assertEqual(call["header"], {"alg": "RS256", "typ": "JWT", "kid": "kid-dev-infra-viewer"})
        claims = call["claims"]
        self.assertEqual(claims["iss"], "dev-infra-viewer@p.iam.gserviceaccount.com")
        self.assertEqual(claims["aud"], self.token_uri)
        self.assertEqual(claims["scope"], "https://www.googleapis.com/auth/cloud-platform")
        self.assertEqual(claims["exp"] - claims["iat"], 3600)
        target = self.out / "dev-infra-viewer"
        self.assertEqual((target / "token").read_text(), "ya29.fake-1")  # 改行なし（gcloud は中身をそのまま使う）
        expiry = int((target / "expiry").read_text())
        self.assertTrue(before + 3599 <= expiry <= int(time.time()) + 3599)
        self.assertEqual(int((target / "key_mtime").read_text()), int((self.keys / "dev-infra-viewer.json").stat().st_mtime))
        for path, mode in ((self.out, 0o750), (target, 0o750), (target / "token", 0o640), (target / "expiry", 0o640)):
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), mode, path)
            self.assertEqual(path.stat().st_gid, os.getgid(), path)

    def test_keeps_a_token_with_enough_time_left_and_force_remints(self):
        self.add_key("dev-deployer")
        self.assertEqual(self.refresh().returncode, 0)
        done = self.refresh()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(len(TokenEndpoint.calls), 1, "残りが十分な token を作り直した")
        self.assertEqual((self.out / "dev-deployer/token").read_text(), "ya29.fake-1")
        self.assertEqual(self.refresh("--min-remaining", "3600").returncode, 0)
        self.assertEqual(len(TokenEndpoint.calls), 2, "残りが短い token を作り直さなかった")
        self.assertEqual(self.refresh("--force").returncode, 0)
        self.assertEqual((self.out / "dev-deployer/token").read_text(), "ya29.fake-3")

    def test_failure_reports_without_secrets_and_keeps_others(self):
        self.add_key("dev-deployer")
        TokenEndpoint.fail_with = 400
        done = self.refresh()
        self.assertEqual(done.returncode, 1)
        self.assertEqual(done.stdout.strip().splitlines()[-1], "failed dev-deployer")
        self.assertIn("HTTP 400", done.stderr)
        self.assertIn("invalid_grant", done.stderr)
        for text in (done.stdout, done.stderr):
            self.assertNotIn("PRIVATE" + " KEY", text)
            self.assertNotIn("eyJ", text)  # JWT（assertion）を出さない
        self.assertFalse((self.out / "dev-deployer/token").exists())

    def test_reads_a_key_with_a_bom(self):
        self.add_key("dev-deployer")  # Windows の PowerShell を通した鍵は先頭に BOM が付くことがある
        path = self.keys / "dev-deployer.json"
        path.write_bytes(b"\xef\xbb\xbf" + path.read_bytes())
        done = self.refresh()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertTrue(TokenEndpoint.calls[0]["verified"])

    def test_rejects_a_key_that_is_not_a_service_account(self):
        self.add_key("dev-deployer", type="authorized_user")
        done = self.refresh()
        self.assertEqual(done.returncode, 1)
        self.assertIn("service_account ではない", done.stderr)
        self.assertEqual(TokenEndpoint.calls, [])

    def test_removes_the_token_of_a_removed_key(self):
        self.add_key("dev-deployer")
        self.assertEqual(self.refresh().returncode, 0)
        (self.keys / "dev-deployer.json").unlink()
        done = self.refresh()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.strip(), "ok")
        self.assertFalse((self.out / "dev-deployer").exists())


if __name__ == "__main__":
    unittest.main(verbosity=1)
