"""hc-tab-restore（Herdr の再起動後にタブの Claude Code・agy の会話を戻す、Issue #119）を検証する。"""

import json
import os
import stat
import subprocess
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / ".local" / "bin" / "hc-tab-restore"

# hc ls / hc get の応答を HC_FAKE_DIR の JSON から返し、呼び出しを calls.jsonl に残す偽の hc。
FAKE_HC = """#!/usr/bin/env python3
import json, os, sys
directory = os.environ["HC_FAKE_DIR"]
with open(os.path.join(directory, "calls.jsonl"), "a") as handle:
    handle.write(json.dumps({"argv": sys.argv[1:], "terminal": os.environ.get("HC_TERMINAL_ID")}) + "\\n")
args = [a for a in sys.argv[1:] if a != "--json"]
if args[0] == "ls":
    print(open(os.path.join(directory, "ls.json")).read())
elif args[0] == "get":
    path = os.path.join(directory, "get-" + args[1] + ".json")
    if not os.path.exists(path):
        print("not_found", file=sys.stderr)
        sys.exit(1)
    print(open(path).read())
elif args[0] == "send":
    sys.exit(int(os.environ.get("HC_FAKE_SEND_STATUS", "0")))
"""


class Base(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.state = self.root / "state"
        self.env = {"PATH": os.environ.get("PATH", ""), "HOME": str(self.root / "home"),
                    "HC_TAB_RESTORE_STATE_DIR": str(self.state)}

    def tearDown(self):
        self.directory.cleanup()

    def run_script(self, args, env, stdin=""):
        return subprocess.run([sys.executable, str(SCRIPT), *args], env=env, input=stdin, capture_output=True,
                              text=True, timeout=30, check=False)

    def record_file(self, terminal):
        return self.state / f"{terminal}.json"

    def read_record(self, terminal):
        return json.loads(self.record_file(terminal).read_text(encoding="utf-8"))


class RecordTest(Base):
    def claude(self, event, session="s-1", cwd="/work/repo", env=None, **extra):
        payload = {"hook_event_name": event, "session_id": session, "cwd": cwd, **extra}
        return self.run_script(["record", "--claude"], env or self.env, json.dumps(payload))

    def agy(self, event, conversation="c-1", cwd="/work/agy", env=None):
        payload = {"hookEventName": event, "conversationId": conversation, "cwd": cwd, "workspacePaths": [cwd]}
        return self.run_script(["record", "--agy"], env or self.env, json.dumps(payload))

    def test_claude_session_start_and_end(self):
        # AC-1: topic のセッションは hc-claude-topic として active で残り、手での終了で closed になる。
        env = {**self.env, "HC_TERMINAL_ID": "t100", "HC_CLAUDE_ROLE": "topic"}
        result = self.claude("SessionStart", env=env)
        self.assertEqual((result.returncode, result.stdout), (0, ""))
        record = self.read_record("t100")
        self.assertEqual({k: record[k] for k in ("terminal", "agent", "launcher", "session_id", "cwd", "status")},
                         {"terminal": "t100", "agent": "claude", "launcher": "hc-claude-topic", "session_id": "s-1",
                          "cwd": "/work/repo", "status": "active"})
        self.assertTrue(record["updated_at"])
        self.assertEqual([p.name for p in self.state.iterdir()], ["t100.json"])  # 一時ファイルが残らない
        self.claude("SessionEnd", env=env, reason="prompt_input_exit")
        self.assertEqual(self.read_record("t100")["status"], "closed")

    def test_claude_end_by_kill_keeps_active(self):
        # D-20261215-2322: terminal ごと止まったセッションは reason=other で終わる。戻せるよう active のまま。
        env = {**self.env, "HC_TERMINAL_ID": "t100"}
        self.claude("SessionStart", env=env)
        self.assertEqual(self.read_record("t100")["launcher"], "claude")
        self.claude("SessionEnd", env=env, reason="other")
        self.assertEqual(self.read_record("t100")["status"], "active")

    def test_claude_end_of_other_session_is_ignored(self):
        # /clear の後など、記録と違う会話の SessionEnd では記録を変えない。
        env = {**self.env, "HC_TERMINAL_ID": "t100"}
        self.claude("SessionStart", session="new", env=env)
        self.claude("SessionEnd", session="old", env=env, reason="clear")
        self.assertEqual(self.read_record("t100")["status"], "active")
        self.claude("SessionStart", session="newer", env=env)
        self.assertEqual(self.read_record("t100")["session_id"], "newer")

    def test_agy_session_start_and_stop(self):
        # AC-2: stdout は agy が読める {} だけ（D-20261215-2322-2）。Stop でも会話を上書きする。
        env = {**self.env, "HC_TERMINAL_ID": "t101"}
        result = self.agy("SessionStart", env=env)
        self.assertEqual((result.returncode, result.stdout.strip()), (0, "{}"))
        record = self.read_record("t101")
        self.assertEqual((record["agent"], record["launcher"], record["session_id"], record["cwd"], record["status"]),
                         ("agy", "agy", "c-1", "/work/agy", "active"))
        self.agy("Stop", conversation="c-2", env={**env, "HC_AGY_ROLE": "topic"})
        record = self.read_record("t101")
        self.assertEqual((record["session_id"], record["launcher"]), ("c-2", "hc-agy-topic"))
        self.agy("PreInvocation", conversation="c-3", env=env)
        self.assertEqual(self.read_record("t101")["session_id"], "c-2")

    def test_close_agy(self):
        env = {**self.env, "HC_TERMINAL_ID": "t101", "HC_AGY_ROLE": "topic"}
        self.agy("SessionStart", env=env)
        result = self.run_script(["close", "--agy"], env)
        self.assertEqual((result.returncode, result.stdout), (0, ""))
        self.assertEqual(self.read_record("t101")["status"], "closed")
        # Claude の記録は agy の close で閉じない。
        self.claude("SessionStart", env=env)
        self.run_script(["close", "--agy"], env)
        self.assertEqual(self.read_record("t101")["status"], "active")

    def test_guards_do_not_record(self):
        # AC-4: hc の外、監督役・ワーカーでは記録しない。安全でない ID・相対パスも記録しない。
        cases = [({}, "s-1", "/w"), ({"HC_TERMINAL_ID": "t1", "HC_CLAUDE_ROLE": "supervisor"}, "s-1", "/w"),
                 ({"HC_TERMINAL_ID": "t1", "HC_CLAUDE_ROLE": "worker"}, "s-1", "/w"),
                 ({"HC_TERMINAL_ID": "t1", "HC_AGY_ROLE": "supervisor"}, "s-1", "/w"),
                 ({"HC_TERMINAL_ID": "t1", "HC_AGY_ROLE": "worker"}, "s-1", "/w"),
                 ({"HC_TERMINAL_ID": "../x"}, "s-1", "/w"),
                 ({"HC_TERMINAL_ID": "t1"}, "a;rm -rf /", "/w"), ({"HC_TERMINAL_ID": "t1"}, "", "/w"),
                 ({"HC_TERMINAL_ID": "t1"}, "s-1", "relative")]
        for extra, session, cwd in cases:
            with self.subTest(extra=extra, session=session, cwd=cwd):
                env = {**self.env, **extra}
                self.assertEqual(self.claude("SessionStart", session=session, cwd=cwd, env=env).returncode, 0)
                result = self.agy("SessionStart", conversation=session, cwd=cwd, env=env)
                self.assertEqual((result.returncode, result.stdout.strip()), (0, "{}"))
                self.assertEqual(self.run_script(["close", "--agy"], env).returncode, 0)
        self.assertFalse(self.state.exists())

    def test_broken_input_and_unwritable_state(self):
        # AC-5: 壊れた JSON・空の入力・書けない状態フォルダでも exit 0。agy の stdout は {} のまま。
        env = {**self.env, "HC_TERMINAL_ID": "t1"}
        for stdin in ("{broken", "", "[]", "null"):
            with self.subTest(stdin=stdin):
                for agent in ("--claude", "--agy"):
                    result = self.run_script(["record", agent], env, stdin)
                    self.assertEqual(result.returncode, 0)
                    self.assertEqual(result.stdout.strip(), "{}" if agent == "--agy" else "")
        self.assertFalse(self.state.exists())
        blocker = self.root / "file"
        blocker.write_text("x")
        env["HC_TAB_RESTORE_STATE_DIR"] = str(blocker / "state")  # ファイルの下にはフォルダを作れない
        self.assertEqual(self.claude("SessionStart", env=env).returncode, 0)
        result = self.agy("SessionStart", env=env)
        self.assertEqual((result.returncode, result.stdout.strip()), (0, "{}"))
        self.assertEqual(self.run_script(["record"], env).returncode, 0)
        self.assertEqual(self.run_script(["record", "--agy", "--claude"], env).stdout.strip(), "{}")

    def test_default_state_dir_uses_xdg(self):
        env = {k: v for k, v in self.env.items() if k != "HC_TAB_RESTORE_STATE_DIR"}
        env.update(HC_TERMINAL_ID="t7", XDG_STATE_HOME=str(self.root / "xdg"))
        self.claude("SessionStart", env=env)
        self.assertTrue((self.root / "xdg" / "hc-tab-restore" / "t7.json").is_file())
        del env["XDG_STATE_HOME"]
        self.claude("SessionStart", env=env)
        self.assertTrue((self.root / "home" / ".local" / "state" / "hc-tab-restore" / "t7.json").is_file())


class RestoreTest(Base):
    def setUp(self):
        super().setUp()
        self.fake = self.root / "fake"
        self.fake.mkdir()
        hc = self.root / "hc"
        hc.write_text(FAKE_HC)
        hc.chmod(hc.stat().st_mode | stat.S_IXUSR)
        self.env.update(HC_TAB_RESTORE_HC=str(hc), HC_FAKE_DIR=str(self.fake), HC_TERMINAL_ID="t0")
        self.workdir = self.root / "my repo"
        self.workdir.mkdir()
        self.live = []

    def tab(self, terminal, launcher, foreground="zsh", status="active", cwd=None, keep=True, tab=True,
            session=None, record=True):
        agent = "agy" if "agy" in launcher else "claude"
        if record:
            self.state.mkdir(exist_ok=True)
            self.record_file(terminal).write_text(json.dumps({
                "terminal": terminal, "agent": agent, "launcher": launcher, "session_id": session or f"id-{terminal}",
                "cwd": str(cwd or self.workdir), "status": status, "updated_at": "2026-12-15T00:00:00Z"}))
        labels = {"herdr.space": "sp1", **({"herdr.tab": f"tb-{terminal}"} if tab else {})}
        (self.fake / f"get-{terminal}.json").write_text(json.dumps({
            "address": terminal, "state": "live", "keep": keep, "labels": labels,
            "foreground": {"name": foreground, "argv": [foreground], "cwd": "/home", "pid": 1}}))
        self.live.append(terminal)

    def restore(self, *args):
        (self.fake / "ls.json").write_text(json.dumps({"hidden_finished": 0, "terminals": [
            {"address": t, "agent": "zsh", "cwd": "/", "state": "live", "turn": 0, "where": "s / 1"}
            for t in self.live]}))
        result = self.run_script(list(args), self.env)
        calls_path = self.fake / "calls.jsonl"
        calls = [json.loads(line) for line in calls_path.read_text().splitlines()] if calls_path.exists() else []
        return result, calls

    def sends(self, calls):
        return [c["argv"][1:] for c in calls if c["argv"][0] == "send"]

    def test_restores_each_launcher_and_skips_with_reasons(self):
        # AC-6: 空のシェルに戻ったタブには再開のコマンドを送り、それ以外は理由を出して飛ばす。
        quoted = "'" + str(self.workdir) + "'"
        self.tab("t1", "hc-claude-topic")
        self.tab("t2", "claude", foreground="bash")
        self.tab("t3", "hc-agy-topic", foreground="fish")
        self.tab("t4", "agy", foreground="sh")
        self.tab("t5", "hc-claude-topic", foreground="claude")
        self.tab("t6", "agy", foreground="agy")
        self.tab("t7", "claude", status="closed")
        self.tab("t8", "claude", cwd=self.root / "removed-worktree")
        self.tab("t9", "claude", keep=False)
        self.tab("t10", "claude", tab=False)
        self.tab("t11", "claude", record=False)
        self.record_file("t12").parent.mkdir(exist_ok=True)
        self.record_file("t12").write_text(json.dumps({"launcher": "claude", "session_id": "x", "cwd": "/",
                                                       "status": "active"}))  # 動いていないタブの古い記録
        result, calls = self.restore()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.sends(calls), [
            ["t1", f"cd {quoted} && hc-claude topic --resume id-t1"],
            ["t2", f"cd {quoted} && claude --resume id-t2"],
            ["t3", f"cd {quoted} && hc-agy topic --resume id-t3"],
            ["t4", f"cd {quoted} && agy --resume id-t4"],
        ])
        # hc send に送り主のタブの ID を渡さない（<hc from=…> の印でシェルのコマンドが壊れないように）。
        self.assertTrue(all(c["terminal"] is None for c in calls))
        out = result.stdout
        self.assertIn("スキップ  t5: シェル以外が動いています（claude）", out)
        self.assertIn("スキップ  t6: シェル以外が動いています（agy）", out)
        self.assertIn("スキップ  t7: 手で終了した記録です", out)
        self.assertIn("スキップ  t8: 作業フォルダがありません", out)
        self.assertIn("スキップ  t9: keep のないタブです", out)
        self.assertIn("スキップ  t10: Herdr app のタブではありません", out)
        self.assertNotIn("t11", out)  # 記録のないタブは対象にしない
        self.assertNotIn("t12", out)

    def test_dry_run_does_not_send(self):
        self.tab("t1", "claude")
        self.tab("t5", "claude", foreground="claude")
        result, calls = self.restore("--dry-run")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.sends(calls), [])
        self.assertIn("予定      t1: cd ", result.stdout)
        self.assertIn("スキップ  t5: シェル以外が動いています", result.stdout)

    def test_all_includes_closed_and_explicit_terminals(self):
        self.tab("t7", "claude", status="closed")
        self.tab("t10", "agy", tab=False)
        self.tab("t11", "claude", record=False)
        result, calls = self.restore("restore", "--all", "t7", "t10", "t11", "t99")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([s[0] for s in self.sends(calls)], ["t7", "t10"])
        self.assertIn("スキップ  t11: 記録がありません", result.stdout)
        self.assertIn("スキップ  t99: 動いているタブにありません", result.stdout)

    def test_own_terminal_is_not_sent(self):
        self.tab("t0", "claude")
        result, calls = self.restore()
        self.assertEqual(self.sends(calls), [])
        self.assertIn("スキップ  t0: このコマンドを動かしているタブです（終わった後に手で実行: cd ", result.stdout)

    def test_send_failure_exit_code(self):
        self.tab("t1", "claude")
        self.env["HC_FAKE_SEND_STATUS"] = "1"
        result, _ = self.restore()
        self.assertEqual(result.returncode, 1)
        self.assertIn("失敗      t1", result.stdout)

    def test_hc_ls_failure(self):
        self.env["HC_TAB_RESTORE_HC"] = str(self.root / "missing-hc")
        result, _ = self.restore()
        self.assertEqual(result.returncode, 1)
        self.assertIn("hc-tab-restore:", result.stderr)

    def test_nothing_to_restore(self):
        result, calls = self.restore()
        self.assertEqual((result.returncode, self.sends(calls)), (0, []))
        self.assertIn("戻す対象のタブはありません", result.stdout)


class ConfigTest(unittest.TestCase):
    def test_hooks_programs_and_link(self):
        settings = json.loads((ROOT / ".claude" / "settings.json").read_text(encoding="utf-8"))
        command = "~/.local/bin/hc-tab-restore record --claude || true"
        for event in ("SessionStart", "SessionEnd"):
            commands = [h["command"] for group in settings["hooks"][event] for h in group["hooks"]]
            self.assertIn(command, commands, event)
        manifest = tomllib.loads((ROOT / "dotfiles.toml").read_text(encoding="utf-8"))
        merged = [c for c in manifest["config"] if c.get("source") == ".claude/settings.json"]
        self.assertIn(command, merged[0]["hook_commands"])
        links = [c for c in manifest["config"] if c.get("source") == ".local/bin/hc-tab-restore"]
        self.assertEqual([(c["target"], c["mode"], c.get("executable")) for c in links],
                         [(".local/bin/hc-tab-restore", "link", True)])
        hooks = json.loads((ROOT / ".gemini" / "config" / "hooks.json").read_text(encoding="utf-8"))
        for event in ("SessionStart", "Stop"):
            self.assertEqual([h["command"] for h in hooks["hc-tab-restore"][event]],
                             ["~/.local/bin/hc-tab-restore record --agy"])
        programs = json.loads((ROOT / ".config" / "herdr-app" / "programs.json").read_text(encoding="utf-8"))
        self.assertEqual(programs["programs"]["antigravity"]["run"], ["/home/issei/.local/bin/hc-agy", "topic"])


if __name__ == "__main__":
    unittest.main()
