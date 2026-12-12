"""hc-supervisor resources（この PC・Modal・Colab の資源の表）を、偽の /proc・nvidia-smi・hc-remote・colab で確かめる。

どれかが失敗・時間切れ・想定外の形でも、0 や「未使用」と書かずに「取得できない（理由）」と書くことが要点。
"""

import json
import os
import shutil
import subprocess
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LAUNCHER = ROOT / ".local/bin/hc-supervisor"

# 偽のコマンド: $FAKES/<名前>.out を出し、.rc があればその終了コード、.sleep があればその秒数だけ待つ。呼び出しを log に残す。
FAKE = """#!/usr/bin/env bash
key="$(basename "$0")"
for a in "$@"; do case "$a" in sessions|usage|apps) key="$key-$a" ;; esac; done
echo "$key $*" >>"$FAKES/log"
[[ ! -f "$FAKES/$key.sleep" ]] || sleep "$(<"$FAKES/$key.sleep")"
[[ ! -f "$FAKES/$key.err" ]] || cat "$FAKES/$key.err" >&2
[[ ! -f "$FAKES/$key.out" ]] || cat "$FAKES/$key.out"
[[ ! -f "$FAKES/$key.rc" ]] || exit "$(<"$FAKES/$key.rc")"
"""

JOB = "20261212T045807Z-020b01c-5bf6"
SESSIONS = (
    "[?] m-hm-1 | Hardware: CPU | Shape: High-RAM | Variant: DEFAULT\n"
    "[?] m-s-2 | Hardware: T4 | Shape: Standard | Variant: GPU\n"
)
USAGE = "Current balance: 1,054.86 compute units\nUsage rate: 0.60/hr\nActive assignments: {}\n"
BILL = {"month": "2026-12", "used_usd": 26.2481, "limit_usd": 27.0, "limit_text": "無料枠 $30.00 − 余裕 $3.00", "left_usd": 0.7519}


class ResourcesTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.home, self.fakes, self.proc = self.tmp / "home", self.tmp / "fakes", self.tmp / "proc"
        for d in (self.home / ".config/colab-cli", self.fakes, self.proc, self.tmp / "bin"):
            d.mkdir(parents=True)
        for name in ("nvidia-smi", "hc-remote", "colab"):
            path = self.tmp / "bin" / name
            path.write_text(FAKE)
            path.chmod(0o755)
        self.memory(total=10180608, free=532480, available=7374848)
        (self.proc / "loadavg").write_text("5.19 5.07 4.38 2/851 1603711\n")
        self.fake("nvidia-smi", "NVIDIA GeForce RTX 3060 Ti, 851, 8192, 35\n")
        self.fake("hc-remote-apps", json.dumps({"apps": [], "app": "hc-remote", "jobs": []}))
        self.fake("hc-remote-usage", json.dumps(BILL))
        self.fake("colab-sessions", SESSIONS)
        self.fake("colab-usage", USAGE.format(2))
        self.names({"mlbot-" + JOB.lower() + "-a2": "m-hm-1", "my-notebook": "m-s-2"})

    def fake(self, key, out="", rc=0, err="", sleep=0):
        for suffix, value in (("out", out), ("rc", rc), ("err", err), ("sleep", sleep)):
            path = self.fakes / f"{key}.{suffix}"
            path.unlink(missing_ok=True)
            if value:
                path.write_text(str(value))

    def memory(self, total, free, available):
        (self.proc / "meminfo").write_text(f"MemTotal: {total} kB\nMemFree: {free} kB\nMemAvailable: {available} kB\nCached: 1 kB\n")

    def names(self, sessions):
        self.sessions_file = self.home / ".config/colab-cli/sessions.json"
        self.sessions_file.write_text(json.dumps({n: {"name": n, "endpoint": e, "token": "SECRET"} for n, e in sessions.items()}))

    def process(self, pid, rss_mb, cwd, *argv, ppid=1):
        d = self.proc / str(pid)
        d.mkdir()
        pages = rss_mb * 1048576 // os.sysconf("SC_PAGE_SIZE")
        # comm に空白と括弧が入っていても読める
        (d / "stat").write_text(f"{pid} (a b) c) S {ppid} " + "0 " * 9 + "10 5 " + "0 " * 8 + f"{pages} 0\n")
        (d / "cmdline").write_text("\0".join(argv) + "\0")
        (d / "cwd").symlink_to(cwd)

    def checkout(self, path, branch):
        (path / ".git").mkdir(parents=True)
        (path / ".git/HEAD").write_text(f"ref: refs/heads/{branch}\n")
        return path

    def run_cli(self, *args, **env):
        full = {k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "HC_", "XDG_"))}
        full.update(HOME=str(self.home), FAKES=str(self.fakes), PATH=f"{self.tmp / 'bin'}:/usr/bin:/bin",
                    HC_SUPERVISOR_PROC_DIR=str(self.proc), HC_SUPERVISOR_NPROC="20",
                    HC_SUPERVISOR_REMOTE_BIN=str(self.tmp / "bin/hc-remote"), **env)
        return subprocess.run([str(LAUNCHER), "resources", *args], capture_output=True, text=True, env=full, timeout=60)

    def rows(self, *args, **env):
        p = self.run_cli("--json", *args, **env)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stderr, "")
        self.assertNotIn("SECRET", p.stdout)
        return {r["key"]: r for r in json.loads(p.stdout)["rows"]}

    def calls(self, key):
        log = self.fakes / "log"
        return [l for l in log.read_text().splitlines() if l.split()[0] == key] if log.exists() else []

    def expire(self, key, seconds):
        """取っておいた値を、seconds 秒だけ古くする。"""
        path = self.home / f".cache/hc-supervisor/resources/{key}.json"
        data = json.loads(path.read_text())
        for k in ("at", "error_at"):
            if k in data:
                data[k] -= seconds
        path.write_text(json.dumps(data))

    # ---- この PC

    def test_pc_splits_memory_into_used_and_file_cache(self):
        r = self.rows("--only", "pc")["pc"]
        self.assertEqual(r["usage"], "メモリ 2.7 / 9.7 GB＋ファイルの控え 6.5 GB（Windows からは両方が使用中に見える）")
        m = r["values"]["memory"]
        self.assertAlmostEqual(m["used_mb"] + m["cache_mb"] + m["free_mb"], m["total_mb"], delta=2)
        self.assertEqual(r["running"], "CPU 5.2 / 20 コア・GPU 0.8 / 8.0 GB・35%")
        self.assertEqual(r["state"], "idle")
        self.assertEqual(self.calls("colab-sessions") + self.calls("hc-remote-apps"), [])

    def test_pc_names_heavy_programs_with_their_checkout(self):
        repo = self.checkout(self.tmp / "my-worktree", "feature/x")
        (repo / "sub").mkdir()
        self.process(101, 1500, repo / "sub", "/usr/bin/python3.12", "-u", "/x/train.py", "--lr", "1")
        self.process(102, 700, self.home, "claude", "--model", "opus")
        self.process(103, 700, repo, "claude")
        self.process(104, 10, repo, "small")
        r = self.rows("--only", "pc")["pc"]
        self.assertEqual(r["state"], "busy")
        self.assertIn("train.py（my-worktree） 1.5 GB、claude ×2 1.4 GB", r["running"])
        self.assertNotIn("small", r["running"])
        self.assertEqual((r["jobs"][0]["checkout"], r["jobs"][0]["branch"]), ("my-worktree", "feature/x"))

    def test_pc_reports_each_unreadable_value_alone(self):
        self.fake("nvidia-smi", rc=9, err="NVIDIA-SMI has failed\n")
        (self.proc / "meminfo").unlink()
        r = self.rows("--only", "pc")["pc"]
        self.assertTrue(r["usage"].startswith("メモリは取得できない（FileNotFoundError"), r["usage"])
        self.assertIn("CPU 5.2 / 20 コア・GPU は取得できない（nvidia-smi: NVIDIA-SMI has failed）", r["running"])
        self.assertEqual(set(r["errors"]), {"memory", "gpu"})

    # ---- Modal

    def test_modal_idle_with_month_usage(self):
        r = self.rows("--only", "modal")["modal"]
        self.assertEqual((r["state"], r["usage"], r["running"]), ("idle", "今月 $26.25 / $27.00・残り $0.75", "動いているものはない"))

    def test_modal_names_running_apps_from_the_records(self):
        repo = self.checkout(self.tmp / "gpu-work", "feature/gpu")
        record = self.home / "mlbot-dev/runs/remote/20261212T050000Z-abc-1234/record.json"
        record.parent.mkdir(parents=True)
        record.write_text(json.dumps({"backend": "modal", "options": {}, "job": {"id": "20261212T050000Z-abc-1234", "out": "runs/wf_2026", "command": []}}))
        self.fake("hc-remote-apps", json.dumps({
            "app": "hc-remote",
            "jobs": [{"id": "old", "cmd": "bash old.sh", "root": str(repo), "created_at": "2026-12-12T01:00:00+00:00"},
                     {"id": "j1", "cmd": "A=1 bash deploy/fit.sh runs/x", "root": str(repo), "created_at": "2026-12-12T04:59:30+00:00"}],
            "apps": [{"app_id": "ap-1", "name": "hc-remote", "state": "ephemeral (detached)", "containers": 1, "created_at": "2026-12-12 14:00:00+09:00"},
                     {"app_id": "ap-2", "name": "mlbot-remote", "state": "ephemeral (detached)", "containers": 1, "created_at": "2026-12-12 14:00:40+09:00"},
                     {"app_id": "ap-3", "name": "someone-else", "state": "deployed", "containers": 2, "created_at": None}]}))
        r = self.rows("--only", "modal")["modal"]
        self.assertEqual(r["state"], "busy")
        self.assertEqual(sorted(j["name"] for j in r["jobs"]), ["fit.sh", "someone-else", "wf_2026"])
        self.assertTrue(r["running"].startswith("3 件: "))
        self.assertIn("fit.sh（gpu-work）", r["running"])

    def test_modal_failure_is_not_shown_as_idle_or_zero(self):
        self.fake("hc-remote-apps", rc=2, err="hc-remote: modal app list が失敗した: Token missing\n")
        r = self.rows("--only", "modal")["modal"]
        self.assertEqual(r["state"], "unknown")
        self.assertEqual(r["running"], "取得できない（hc-remote: modal app list が失敗した: Token missing）")
        self.assertEqual(r["usage"], "今月 $26.25 / $27.00・残り $0.75")

    def test_modal_billing_failure_keeps_the_last_value_with_its_time(self):
        self.rows("--only", "modal")
        self.expire("modal_usage", 301)
        self.expire("modal_apps", 61)
        self.fake("hc-remote-usage", "not json")
        r = self.rows("--only", "modal")["modal"]
        self.assertRegex(r["usage"], r"^使用額は取得できない（.*想定と違う）・\d\d:\d\d の時点では 今月 \$26\.25")
        self.assertEqual(r["state"], "idle")

    # ---- Colab

    def test_colab_lists_runtimes_and_units(self):
        record = self.home / f"mlbot-dev/runs/remote/{JOB}/record.json"
        record.parent.mkdir(parents=True)
        record.write_text(json.dumps({"backend": "colab", "job": {"id": JOB, "out": "runs/token_check", "command": ["bash", "x.sh"]}}))
        before = self.sessions_file.read_text()
        r = self.rows("--only", "colab")["colab"]
        self.assertEqual(r["state"], "busy")
        self.assertEqual(r["usage"], "残り 1054.86 ユニット・毎時 0.60")
        self.assertEqual(r["running"], "2 台（High-RAM ×1、T4 Standard ×1）: token_check、my-notebook")
        # 本物の sessions.json は書き換えず、colab には別の場所を渡す
        self.assertEqual(self.sessions_file.read_text(), before)
        self.assertIn("--config", self.calls("colab-sessions")[0])
        self.assertNotIn(str(self.home), self.calls("colab-sessions")[0])

    def test_colab_branch_is_named_only_when_one_branch_has_the_commit(self):
        repo = self.home / "mlbot-dev"
        repo.mkdir()
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}

        def git(*args):
            return subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", *args],
                                  check=True, capture_output=True, text=True, env=env).stdout.strip()

        git("init", "-q", "-b", "main")
        git("commit", "-q", "--allow-empty", "-m", "a")
        git("checkout", "-q", "-b", "feature/issue-1-x")
        git("commit", "-q", "--allow-empty", "-m", "b")
        record = repo / f"runs/remote/{JOB}/record.json"
        record.parent.mkdir(parents=True)
        worktrees = self.home / "mlbot-dev-worktrees/other"  # runs は本体へのリンク
        worktrees.mkdir(parents=True)
        (worktrees / "runs").symlink_to(repo / "runs")
        for commit, name in ((git("rev-parse", "HEAD"), "out1（issue-1-x）"), (git("rev-parse", "main"), "out1、")):
            record.write_text(json.dumps({"backend": "colab", "job": {"id": JOB, "out": "runs/out1", "commit": commit}}))
            self.assertIn(name, self.rows("--only", "colab")["colab"]["running"])
            self.expire("colab", 61)

    def test_colab_idle_needs_the_usage_to_agree(self):
        self.fake("colab-sessions", "[colab] No active sessions found on server.\n")
        self.fake("colab-usage", USAGE.format(0))
        r = self.rows("--only", "colab")["colab"]
        self.assertEqual((r["state"], r["running"]), ("idle", "動いているものはない"))
        # ログインの失敗でも colab sessions は「動いているものはない」と終了コード 0 で返る
        self.expire("colab", 61)
        self.fake("colab-usage", rc=1, err="token の期限が切れている\n")
        r = self.rows("--only", "colab")["colab"]
        self.assertEqual(r["state"], "unknown")
        self.assertEqual(r["usage"], "取得できない（colab: token の期限が切れている）")
        self.assertRegex(r["running"], r"^\d\d:\d\d の時点では 動いているものはない$")

    def test_colab_count_comes_from_usage_when_the_list_fails(self):
        self.fake("colab-sessions", "something new\n")
        self.fake("colab-usage", USAGE.format(3))
        r = self.rows("--only", "colab")["colab"]
        self.assertEqual((r["state"], r["running"]), ("busy", "3 台（名前は取得できない）"))

    def test_colab_units_failure_keeps_the_runtimes(self):
        self.fake("colab-usage", rc=1, err="boom\n")
        r = self.rows("--only", "colab")["colab"]
        self.assertEqual((r["state"], r["usage"]), ("busy", "残りは取得できない（colab: boom）"))

    # ---- 時間切れ・取っておく値・引数

    def test_timeout_of_one_source_does_not_hide_the_others(self):
        self.fake("colab-sessions", SESSIONS, sleep=30)
        self.fake("colab-usage", USAGE.format(2), sleep=30)
        start = time.monotonic()
        rows = self.rows(HC_SUPERVISOR_RESOURCES_TIMEOUT="2")
        self.assertLess(time.monotonic() - start, 10)
        self.assertEqual(rows["colab"]["usage"], "取得できない（colab が 2 秒で時間切れ）")
        self.assertEqual(rows["colab"]["running"], "動いているかどうかは分からない")
        self.assertEqual((rows["colab"]["state"], rows["modal"]["state"], rows["pc"]["state"]), ("unknown", "idle", "idle"))

    def test_remote_values_are_cached_and_shared_by_parallel_callers(self):
        self.fake("colab-sessions", SESSIONS, sleep=1)
        with ThreadPoolExecutor() as pool:
            results = list(pool.map(lambda _: self.rows(), range(4)))
        self.assertEqual({r["colab"]["running"] for r in results}, {"2 台（High-RAM ×1、T4 Standard ×1）: mlbot-20261212t045807z-020b01c-…、my-notebook"})
        self.assertEqual([len(self.calls(k)) for k in ("colab-sessions", "colab-usage", "hc-remote-apps", "hc-remote-usage")], [1, 1, 1, 1])
        for key in ("colab", "modal_apps", "modal_usage"):
            self.expire(key, 61)
        self.rows()
        self.assertEqual([len(self.calls(k)) for k in ("colab-sessions", "hc-remote-apps", "hc-remote-usage")], [2, 2, 1])

    def test_a_failure_is_retried_after_30_seconds(self):
        self.fake("hc-remote-usage", rc=1, err="x\n")
        self.rows("--only", "modal")
        self.rows("--only", "modal")
        self.assertEqual(len(self.calls("hc-remote-usage")), 1)
        self.expire("modal_usage", 31)
        self.fake("hc-remote-usage", json.dumps(BILL))
        self.assertEqual(self.rows("--only", "modal")["modal"]["usage"], "今月 $26.25 / $27.00・残り $0.75")

    def test_text_output_and_arguments(self):
        p = self.run_cli()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertRegex(p.stdout, r"(?m)^この PC: 未使用（\d\d:\d\d の値）$")
        self.assertRegex(p.stdout, r"(?m)^Colab: 使用中")
        for args in (["--only", "gcp"], ["--only"], ["--bogus"]):
            self.assertNotEqual(self.run_cli(*args).returncode, 0)


if __name__ == "__main__":
    unittest.main()
