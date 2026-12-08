"""claude-topic-goal（手動のトピックのセッションの目標と作り直し、Issue #95）を検証する。"""

import importlib.machinery
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / ".local" / "bin" / "claude-topic-goal"
LOADER = importlib.machinery.SourceFileLoader("claude_topic_goal", str(SCRIPT))
SPEC = importlib.util.spec_from_loader("claude_topic_goal", LOADER)
TOPIC = importlib.util.module_from_spec(SPEC)
sys.modules["claude_topic_goal"] = TOPIC
LOADER.exec_module(TOPIC)

GUARD_SCRIPT = ROOT / ".local" / "bin" / "claude-context-guard"
GUARD_LOADER = importlib.machinery.SourceFileLoader("claude_context_guard_for_topic", str(GUARD_SCRIPT))
GUARD_SPEC = importlib.util.spec_from_loader("claude_context_guard_for_topic", GUARD_LOADER)
GUARD = importlib.util.module_from_spec(GUARD_SPEC)
GUARD_LOADER.exec_module(GUARD)

SKILL = ROOT / ".agents" / "skills" / "topic" / "SKILL.md"


def assistant(tokens, text="作業中"):
    return {"type": "assistant", "message": {"content": [{"type": "text", "text": text}], "usage": {
        "input_tokens": tokens, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0, "output_tokens": 1}}}


def goal_status(condition, **extra):
    return {"type": "attachment", "attachment": {"type": "goal_status", "condition": condition, "met": False, **extra}}


class TopicGoalTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.home = str(self.root / "repo")
        self.env = {"HC_CLAUDE_TOPIC_PID": "4242", "HC_TERMINAL_ID": "t9", "HC_CLAUDE_STATE_DIR": str(self.root / "state"),
                    "HC_CLAUDE_TOPIC_HOME": self.home}
        self.labels = []
        self.stopped = []
        self.saved = (TOPIC.set_labels, TOPIC.stop_claude)
        TOPIC.set_labels = lambda terminal, record: self.labels.append(dict(record))
        TOPIC.stop_claude = lambda env: self.stopped.append(True) or True
        self.handoff = self.root / "handoff.md"
        self.handoff.write_text("handoff\n")

    def tearDown(self):
        TOPIC.set_labels, TOPIC.stop_claude = self.saved
        self.directory.cleanup()

    def transcript(self, name, entries):
        path = self.root / f"{name}.jsonl"
        path.write_text("".join(json.dumps(e, ensure_ascii=False) + "\n" for e in entries), encoding="utf-8")
        return str(path)

    def call(self, event, session, transcript, env=None, **extra):
        payload = {"hook_event_name": event, "session_id": session, "transcript_path": transcript, **extra}
        output = TOPIC.run(json.dumps(payload), self.env if env is None else env)
        return json.loads(output) if output else None

    def record(self):
        return TOPIC.current_record(self.env, "t9")

    def test_outside_topic_sessions_does_nothing(self):
        path = self.transcript("s", [goal_status("x"), assistant(300_000)])
        for env in ({}, {"HC_TERMINAL_ID": "t9"}, {"HC_CLAUDE_TOPIC_PID": "1"}):
            self.assertIsNone(self.call("PostToolUse", "s1", path, env=env))
        self.assertFalse((self.root / "state").exists())

    def test_no_goal_does_nothing(self):
        path = self.transcript("s", [assistant(300_000)])
        self.assertIsNone(self.call("PostToolUse", "s1", path))
        self.assertIsNone(self.call("Stop", "s1", path))
        self.assertIsNone(self.record())

    def test_topic_goal_is_recorded_verbatim_and_rules_sent_once(self):
        path = self.transcript("s", [goal_status("Issue #12 の PR を作る" + TOPIC.STOP_SENTENCE, sentinel=True), assistant(1000)])
        out = self.call("PostToolUse", "s1", path)
        record = self.record()
        self.assertEqual(record["goal"], "Issue #12 の PR を作る")
        self.assertTrue(record["stop_rule"])
        self.assertEqual(record["mode"], "A")
        self.assertIn("PushNotification", out["hookSpecificOutput"]["additionalContext"])
        self.assertNotIn("一時停止", out["hookSpecificOutput"]["additionalContext"])
        self.assertEqual(self.labels[-1]["goal"], "Issue #12 の PR を作る")
        self.assertIsNone(self.call("PostToolUse", "s1", path))

    def test_builtin_goal_without_stop_sentence_gets_fallback_rule(self):
        path = self.transcript("s", [goal_status("テストを通す"), assistant(1000)])
        out = self.call("UserPromptSubmit", "s1", path)
        self.assertFalse(self.record()["stop_rule"])
        self.assertIn("一時停止", out["hookSpecificOutput"]["additionalContext"])

    def test_modes_alternate_per_new_goal(self):
        modes = []
        for index in range(3):
            path = self.transcript(f"s{index}", [goal_status(f"目標 {index}"), assistant(1000)])
            self.call("PostToolUse", f"s{index}", path)
            modes.append(self.record()["mode"])
        self.assertEqual(modes, ["A", "B", "A"])

    def test_skill_sentence_matches_hook(self):
        self.assertIn(TOPIC.STOP_SENTENCE, SKILL.read_text(encoding="utf-8"))

    def test_skill_gives_goal_line_without_tool(self):
        # 目標の道具が無い環境では、起動し直しを知らせ、最後の手段として手で打つ /goal の 1 行を出す（Issue #99・#101）。
        text = SKILL.read_text(encoding="utf-8")
        # 条件の 1 文は 1 か所だけにあり、/goal の行はその 1 文を空白なしで ARGUMENTS の直後に置く。
        self.assertEqual(text.count(TOPIC.STOP_SENTENCE), 1)
        self.assertRegex(text, r"(?m)^\s*/goal <ARGUMENTS><上の 1 文>$")
        self.assertIn("一覧に無い", text)
        self.assertIn("同じ会話のまま Claude Code を起動し直して", text)
        self.assertIn("手で打って", text)

    def topic_turn(self, prompt, entries, session="s1", before=(), path=None, **stop_extra):
        """`prompt` を送ったターン: before までの transcript で UserPromptSubmit を呼び、entries を足して
        Stop を呼び、Stop の出力を返す。"""
        path = path or str(self.root / f"{session}.jsonl")
        Path(path).parent.mkdir(parents=True, exist_ok=True)
        Path(path).write_text("".join(json.dumps(e, ensure_ascii=False) + "\n" for e in before), encoding="utf-8")
        self.call("UserPromptSubmit", session, path, prompt=prompt)
        with open(path, "a", encoding="utf-8") as stream:
            stream.write("".join(json.dumps(e, ensure_ascii=False) + "\n" for e in entries))
        return self.call("Stop", session, path, **stop_extra)

    def test_topic_condition(self):
        sentence = TOPIC.STOP_SENTENCE
        self.assertEqual(TOPIC.topic_condition("/topic PR を作る"), "PR を作る" + sentence)
        self.assertEqual(TOPIC.topic_condition("/topic  1 行目\n2 行目 "), "1 行目 2 行目" + sentence)
        # 他の文と一緒に貼り付けた /topic（貼り付けの印で囲まれる）と、/topic を 2 回書いたもの。
        pasted = '\n\n<pasted_content id="8d33">\n/topic 1 行目\n---\n2 行目\n</pasted_content id="8d33">\n'
        self.assertEqual(TOPIC.topic_condition(pasted), "1 行目 --- 2 行目" + sentence)
        self.assertEqual(TOPIC.topic_condition("/topic /topic PR を作る"), "PR を作る" + sentence)
        self.assertEqual(TOPIC.topic_condition("/topic PR を作る /topic"), "PR を作る /topic" + sentence)
        # 空白・改行（CRLF も）は 1 つの空白に詰める（レビュー Finding 4）。
        self.assertEqual(TOPIC.topic_condition("/topic a\r\nb\t c"), "a b c" + sentence)
        # 貼り付けと見なすのは、先頭（空白を除く）が開き印のときだけ（レビュー Finding 1）。
        self.assertTrue(TOPIC.is_pasted(pasted))
        typed_with_paste = '/topic 目標 <pasted_content id="1">長い文</pasted_content id="1">'
        self.assertEqual(TOPIC.topic_condition(typed_with_paste), "目標 長い文" + sentence)
        self.assertFalse(TOPIC.is_pasted(typed_with_paste))
        for prompt in ("/topic", "/topic   ", "/topics x", "PR を作る", "/goal x", None, "/topic /topic",
                       '<pasted_content id="1">\nPR を作る /topic x\n</pasted_content id="1">',
                       'はい\n<pasted_content id="1">\n/topic x\n</pasted_content id="1">',
                       '<pasted_content id="1">\n/topics x\n</pasted_content id="1">'):
            self.assertIsNone(TOPIC.topic_condition(prompt), prompt)

    def test_pasted_topic_ends_turn_and_restarts_with_goal(self):
        # 貼り付けた /topic は skill が動かないので、作業を始めずにターンを終えるよう知らせ、Stop で /goal を付けて
        # 同じ会話を起動し直す。打った /topic には知らせない（skill が動く）。
        prompt = '\n\n<pasted_content id="8d33">\n/topic hello.txt を書く\n再開の文\n</pasted_content id="8d33">\n'
        path = self.transcript("s1", [assistant(1000)])
        out = self.call("UserPromptSubmit", "s1", path, prompt=prompt)
        self.assertIn("作業を始めず", out["hookSpecificOutput"]["additionalContext"])
        self.assertIsNone(self.call("UserPromptSubmit", "s1", path, prompt="/topic hello.txt を書く"))
        typed_with_paste = '/topic hello.txt を書く <pasted_content id="1">長い文</pasted_content id="1">'
        self.assertIsNone(self.call("UserPromptSubmit", "s1", path, prompt=typed_with_paste))
        self.call("UserPromptSubmit", "s1", path, prompt=prompt)
        out = self.call("Stop", "s1", path)
        self.assertFalse(out["continue"])
        self.assertEqual(self.stopped, [True])
        base = self.root / "state" / "topic" / "t9"
        self.assertEqual(Path(f"{base}.restart").read_text(), "/goal hello.txt を書く 再開の文" + TOPIC.STOP_SENTENCE)
        self.assertEqual(Path(f"{base}.restart-resume").read_text(), "s1")
        # 起動し直すと --resume で session id が替わる。記録はタブごとなので、新しい id で目標が記録される。
        path = self.transcript("s2", [goal_status("hello.txt を書く 再開の文" + TOPIC.STOP_SENTENCE, sentinel=True),
                                      assistant(1000)])
        self.call("PostToolUse", "s2", path)
        self.assertEqual(self.record()["goal"], "hello.txt を書く 再開の文")
        self.assertEqual(self.record()["sessions"], ["s2"])

    def test_long_pasted_topic_restarts_with_first_line_goal(self):
        # 起動し直しの引数が MAX_GOAL_BYTES を超えるなら、1 行目だけを目標にして起動し直す（レビュー Finding 2）。
        body = "再開の文。" * 5000  # 約 75000 バイト
        prompt = f'\n\n<pasted_content id="9">\n/topic 学習経路の結論まで進める\nhandoff は以下\n---\n{body}\n</pasted_content id="9">\n'
        out = self.topic_turn(prompt, [assistant(1000)])
        self.assertFalse(out["continue"])
        base = self.root / "state" / "topic" / "t9"
        request = Path(f"{base}.restart").read_text()
        self.assertEqual(request, "/goal 学習経路の結論まで進める" + TOPIC.STOP_SENTENCE)
        # 1 行目も長すぎれば、上限に収まるよう切り詰める。
        out = self.topic_turn("/topic " + "長" * 30000, [assistant(1000)], session="s2")
        request = Path(f"{base}.restart").read_text()
        self.assertLessEqual(len(request.encode()), TOPIC.MAX_GOAL_BYTES)
        self.assertTrue(request.startswith("/goal 長長") and request.endswith(TOPIC.STOP_SENTENCE))

    def test_topic_without_goal_tool_restarts_with_goal_in_same_session(self):
        # 道具が無く目標が設定されないまま /topic のターンが終わったら、同じ会話を /goal 付きで起動し直す（Issue #101）。
        out = self.topic_turn("/topic Issue #12 の PR を作る", [assistant(1000, "起動し直して目標を設定します。")])
        self.assertFalse(out["continue"])
        self.assertEqual(self.stopped, [True])
        base = self.root / "state" / "topic" / "t9"
        self.assertEqual(Path(f"{base}.restart").read_text(), "/goal Issue #12 の PR を作る" + TOPIC.STOP_SENTENCE)
        self.assertEqual(Path(f"{base}.restart-resume").read_text(), "s1")
        self.assertFalse(Path(f"{base}.topic-request").exists())
        self.assertFalse(Path(f"{base}.restart-worktree").exists())
        # 起動し直した会話（同じ session）で /goal が goal_status を残すと、ユーザーの言葉で記録する。
        path = self.transcript("s1", [assistant(1000), goal_status("Issue #12 の PR を作る" + TOPIC.STOP_SENTENCE,
                                                                   sentinel=True), assistant(1000)])
        self.call("UserPromptSubmit", "s1", path, prompt="/goal Issue #12 の PR を作る" + TOPIC.STOP_SENTENCE)
        self.assertEqual(self.record()["goal"], "Issue #12 の PR を作る")
        self.assertEqual(self.record()["sessions"], ["s1"])
        # 同じ控えで起動し直しを繰り返さない。
        self.assertIsNone(self.call("Stop", "s1", path))
        self.assertEqual(self.stopped, [True])

    def test_topic_with_goal_tool_does_not_restart(self):
        condition = "PR を作る" + TOPIC.STOP_SENTENCE
        out = self.topic_turn("/topic PR を作る", [goal_status(condition, sentinel=True), assistant(1000)])
        self.assertIsNone(out)
        self.assertEqual(self.stopped, [])
        self.assertEqual(self.record()["goal"], "PR を作る")
        self.assertFalse((self.root / "state" / "topic" / "t9.restart").exists())
        self.assertFalse((self.root / "state" / "topic" / "t9.topic-request").exists())

    def test_topic_with_goal_tool_multiline_does_not_restart(self):
        # 道具には改行を替えずに渡す。hook の条件（改行を空白に）と文字列が違っても、設定できたと分かる（レビュー F1）。
        out = self.topic_turn("/topic 1 行目\n2 行目", [goal_status("1 行目\n2 行目" + TOPIC.STOP_SENTENCE), assistant(1000)])
        self.assertIsNone(out)
        self.assertEqual(self.stopped, [])
        self.assertEqual(self.record()["goal"], "1 行目\n2 行目")
        # 印（sentinel）付きなら、条件の言い回しが変わっていても設定できたとみなす。
        out = self.topic_turn("/topic 別の目標", [goal_status("別の目標です" + TOPIC.STOP_SENTENCE, sentinel=True),
                                                   assistant(1000)], session="s2")
        self.assertIsNone(out)
        self.assertEqual(self.stopped, [])

    def test_earlier_goal_evaluation_does_not_count_as_set(self):
        # 前からの目標の評価（印なし・別の条件）がターンの中にあっても、/topic の目標は設定されていない。
        old = goal_status("前の目標")
        out = self.topic_turn("/topic 新しい目標", [old, assistant(1000)], before=[old, assistant(1000)])
        self.assertFalse(out["continue"])
        self.assertEqual(self.stopped, [True])
        # /topic の前に同じ条件の目標があっても、このターンの物ではないので数えない。
        same = goal_status("目標" + TOPIC.STOP_SENTENCE, sentinel=True)
        out = self.topic_turn("/topic 目標", [assistant(1000)], session="s3", before=[same, assistant(1000)])
        self.assertFalse(out["continue"])

    def test_topic_restart_resumes_where_the_session_is_stored(self):
        # 会話は始めた場所ごとに保存されるので、transcript の置き場所に合う作業ディレクトリで --resume する（レビュー F2）。
        worktree = self.home + "/.claude/worktrees/wt-a"
        os.makedirs(worktree)
        path = str(self.root / "projects" / TOPIC.project_key(worktree) / "s1.jsonl")
        out = self.topic_turn("/topic PR を作る", [assistant(1000)], path=path, cwd=worktree + "/sub")
        self.assertFalse(out["continue"])
        base = self.root / "state" / "topic" / "t9"
        self.assertEqual(Path(f"{base}.restart-cwd").read_text(), worktree)
        # タブの作業ディレクトリで始めた会話なら、worktree に入っていてもタブの作業ディレクトリで続ける。
        Path(f"{base}.restart-cwd").unlink()
        path = str(self.root / "projects" / TOPIC.project_key(self.home) / "s2.jsonl")
        self.topic_turn("/topic PR を作る", [assistant(1000)], session="s2", path=path, cwd=worktree)
        self.assertFalse(Path(f"{base}.restart-cwd").exists())
        self.assertEqual(Path(f"{base}.restart-resume").read_text(), "s2")

    def test_topic_request_is_for_that_turn_only(self):
        path = self.transcript("s1", [assistant(1000)])
        self.call("UserPromptSubmit", "s1", path, prompt="/topic PR を作る")
        self.call("UserPromptSubmit", "s1", path, prompt="やっぱりやめて")
        self.assertIsNone(self.call("Stop", "s1", path))
        # 別のセッションの控えでは起動し直さない。
        self.call("UserPromptSubmit", "s1", path, prompt="/topic PR を作る")
        self.assertIsNone(self.call("Stop", "s2", self.transcript("s2", [assistant(1000)])))
        self.assertEqual(self.stopped, [])

    def test_topic_restart_failure_asks_user_to_type_goal(self):
        TOPIC.stop_claude = lambda env: False
        out = self.topic_turn("/topic PR を作る", [assistant(1000)])
        self.assertEqual(out["decision"], "block")
        self.assertIn("/goal PR を作る" + TOPIC.STOP_SENTENCE, out["reason"])
        self.assertIn("手で打って", out["reason"])
        base = self.root / "state" / "topic" / "t9"
        for suffix in (".restart", ".restart-resume", ".restart-cwd", ".topic-request"):
            self.assertFalse(Path(f"{base}{suffix}").exists(), suffix)
        self.assertIsNone(self.call("Stop", "s1", self.transcript("s1", [assistant(1000)]), stop_hook_active=True))

    def test_herdr_tab_runs_hc_claude_topic(self):
        # Herdr の新しいタブの「Claude Code」は programs.json の run で起動する（Issue #99）。
        programs = json.loads((ROOT / ".config" / "herdr-app" / "programs.json").read_text(encoding="utf-8"))
        run = programs["programs"]["claude"]["run"]
        self.assertEqual(run[-1], "topic")
        self.assertTrue(run[0].endswith("/.local/bin/hc-claude"))
        manifest = tomllib.loads((ROOT / "dotfiles.toml").read_text(encoding="utf-8"))
        entries = [c for c in manifest["config"] if c.get("source") == ".config/herdr-app/programs.json"]
        self.assertEqual([(c["target"], c["mode"]) for c in entries], [(".config/herdr-app/programs.json", "link")])

    def test_typed_goal_with_sentence_records_user_words(self):
        # ユーザーが打った /goal は sentinel 付きの goal_status を残す（claude -p で確認、2026-12-08）。
        path = self.transcript("s", [goal_status("#618 から始めて、実験の結果が出るまで" + TOPIC.STOP_SENTENCE, sentinel=True),
                                     assistant(1000)])
        self.call("UserPromptSubmit", "s1", path)
        record = self.record()
        self.assertEqual(record["goal"], "#618 から始めて、実験の結果が出るまで")
        self.assertTrue(record["stop_rule"])

    def test_mode_a_rolls_over_with_handoff(self):
        condition = "PR を作る" + TOPIC.STOP_SENTENCE
        path = self.transcript("s", [goal_status(condition, sentinel=True), assistant(1000)])
        self.call("PostToolUse", "s1", path)
        path = self.transcript("s", [goal_status(condition, sentinel=True), assistant(210_000)])
        out = self.call("PostToolUse", "s1", path)
        self.assertIn(TOPIC.HANDOFF_PREFIX, out["hookSpecificOutput"]["additionalContext"])
        self.assertEqual(self.record()["pending"], "s1")
        # handoff の行が無ければ、一度だけ止まらせない。
        blocked = self.call("Stop", "s1", path)
        self.assertEqual(blocked["decision"], "block")
        self.assertIsNone(self.call("Stop", "s1", path, stop_hook_active=True))
        self.assertEqual(self.stopped, [])
        done = self.call("Stop", "s1", path, cwd=self.home + "/.claude/worktrees/topic-a/sub",
                         last_assistant_message=f"書きました。\n{TOPIC.HANDOFF_PREFIX} {self.handoff}")
        self.assertFalse(done["continue"])
        self.assertEqual(self.stopped, [True])
        base = self.root / "state" / "topic" / "t9"
        self.assertEqual(Path(f"{base}.restart").read_text(), "/goal " + condition)
        self.assertEqual(Path(f"{base}.restart-worktree").read_text(), "topic-a")
        self.assertFalse(Path(f"{base}.restart-cwd").exists())
        self.assertEqual(self.record()["rollovers"], 1)
        # 起動し直した claude: SessionStart で handoff を知らせ、同じ目標の記録に session を足す。
        start = self.call("SessionStart", "s2", "", source="startup")
        self.assertIn(str(self.handoff), start["hookSpecificOutput"]["additionalContext"])
        self.assertIsNone(self.call("SessionStart", "s2", "", source="startup"))
        path2 = self.transcript("s2", [goal_status(condition, sentinel=True), assistant(1000)])
        self.call("PostToolUse", "s2", path2)
        self.assertEqual(self.record()["sessions"], ["s1", "s2"])
        self.assertEqual(self.record()["mode"], "A")

    def test_worktree_outside_home_restarts_in_cwd(self):
        self.assertEqual(TOPIC.restart_place("/r", "/r/.claude/worktrees/x"), ("x", None))
        self.assertEqual(TOPIC.restart_place("/r", "/other/wt"), (None, "/other/wt"))
        self.assertEqual(TOPIC.restart_place("/r", "/r"), (None, None))

    def test_rollover_cap_stops_without_restart(self):
        path = self.transcript("s", [goal_status("目標"), assistant(1000)])
        self.call("PostToolUse", "s1", path)
        record = self.record()
        record["rollovers"] = TOPIC.MAX_ROLLOVERS
        TOPIC.save_record(self.env, record)
        path = self.transcript("s", [goal_status("目標"), assistant(210_000)])
        out = self.call("PostToolUse", "s1", path)
        self.assertIn("上限", out["hookSpecificOutput"]["additionalContext"])
        done = self.call("Stop", "s1", path, last_assistant_message=f"{TOPIC.HANDOFF_PREFIX} {self.handoff}")
        self.assertFalse(done["continue"])
        self.assertEqual(self.stopped, [])
        self.assertEqual(self.record()["status"], "capped")
        self.assertFalse((self.root / "state" / "topic" / "t9.restart").exists())

    def test_mode_b_keeps_going(self):
        self.call("PostToolUse", "s0", self.transcript("s0", [goal_status("最初"), assistant(1000)]))
        path = self.transcript("s", [goal_status("目標"), assistant(1000)])
        self.call("PostToolUse", "s1", path)
        self.assertEqual(self.record()["mode"], "B")
        path = self.transcript("s", [goal_status("目標"), assistant(210_000)])
        out = self.call("PostToolUse", "s1", path)
        self.assertIn("handoff も書かずに", out["hookSpecificOutput"]["additionalContext"])
        self.assertIsNone(self.record()["pending"])
        self.assertIsNone(self.call("Stop", "s1", path))

    def test_goal_met_asks_for_notification_once(self):
        path = self.transcript("s", [goal_status("目標"), assistant(1000)])
        self.call("PostToolUse", "s1", path)
        path = self.transcript("s", [goal_status("目標"), assistant(1000), goal_status("目標", met=True)])
        out = self.call("Stop", "s1", path)
        self.assertEqual(out["decision"], "block")
        self.assertIn("PushNotification", out["reason"])
        self.assertEqual(self.record()["status"], "reached")
        self.assertIsNone(self.call("Stop", "s1", path))

    def test_context_guard_defers_to_topic_while_goal_active(self):
        path = self.transcript("s", [goal_status("目標"), assistant(1000)])
        self.call("PostToolUse", "s1", path)
        self.assertTrue(GUARD.topic_goal_active(self.env, "s1"))
        self.assertFalse(GUARD.topic_goal_active({**self.env, "HC_CLAUDE_TOPIC_PID": ""}, "s1"))
        # 目標を捨てて開き直した、目標の無いセッションには今まで通り知らせる。
        self.assertFalse(GUARD.topic_goal_active(self.env, "s-other"))
        record = self.record()
        record["status"] = "reached"
        TOPIC.save_record(self.env, record)
        self.assertFalse(GUARD.topic_goal_active(self.env, "s1"))

    def test_capped_goal_is_not_restarted_in_same_session(self):
        path = self.transcript("s", [goal_status("目標"), assistant(1000)])
        self.call("PostToolUse", "s1", path)
        record = self.record()
        record["status"] = "capped"
        record["rollovers"] = TOPIC.MAX_ROLLOVERS
        TOPIC.save_record(self.env, record)
        self.call("PostToolUse", "s1", path)
        after = self.record()
        self.assertEqual((after["id"], after["status"], after["rollovers"]),
                         (record["id"], "capped", TOPIC.MAX_ROLLOVERS))

    def test_failed_stop_clears_restart_and_resume(self):
        TOPIC.stop_claude = lambda env: False
        condition = "PR を作る"
        path = self.transcript("s", [goal_status(condition), assistant(1000)])
        self.call("PostToolUse", "s1", path)
        path = self.transcript("s", [goal_status(condition), assistant(210_000)])
        self.call("PostToolUse", "s1", path)
        self.assertIsNone(self.call("Stop", "s1", path, cwd="/elsewhere",
                                    last_assistant_message=f"{TOPIC.HANDOFF_PREFIX} {self.handoff}"))
        base = self.root / "state" / "topic" / "t9"
        for suffix in (".restart", ".restart-cwd", ".resume"):
            self.assertFalse(Path(f"{base}{suffix}").exists(), suffix)

    def test_guard_is_not_loaded_outside_topic_sessions(self):
        script = (f"import importlib.machinery,importlib.util,json\n"
                  f"l=importlib.machinery.SourceFileLoader('t',{str(SCRIPT)!r})\n"
                  f"m=importlib.util.module_from_spec(importlib.util.spec_from_loader('t',l)); l.exec_module(m)\n"
                  f"m.GUARD_PATH='/nonexistent'\n"
                  f"print(repr(m.run(json.dumps({{'hook_event_name':'PostToolUse','session_id':'s'}}), {{}})), m.GUARD)\n")
        helper = self.root / "helper.py"
        helper.write_text(script)
        out = subprocess.run([sys.executable, str(helper)], capture_output=True, text=True, check=True).stdout
        self.assertEqual(out.strip(), "'' None")

    def test_stop_claude_kills_the_child_of_the_wrapper(self):
        # 実 process で: この test（wrapper）→ sh（claude の代わり）→ python（hook）。hook が sh を止める。
        helper = self.root / "stop.py"
        helper.write_text(
            "import importlib.machinery,importlib.util,os,sys\n"
            f"l=importlib.machinery.SourceFileLoader('t',{str(SCRIPT)!r})\n"
            "m=importlib.util.module_from_spec(importlib.util.spec_from_loader('t',l)); l.exec_module(m)\n"
            "print(m.claude_pid(os.environ), m.stop_claude(os.environ), flush=True)\n")
        env = {**os.environ, "HC_CLAUDE_TOPIC_PID": str(os.getpid())}
        child = subprocess.Popen(["sh", "-c", f"{sys.executable} {helper}; sleep 30"], env=env,
                                 stdout=subprocess.PIPE, text=True)
        try:
            line = child.stdout.readline().split()
            self.assertEqual(line, [str(child.pid), "True"])
            self.assertEqual(child.wait(timeout=10), -15)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
            child.stdout.close()


if __name__ == "__main__":
    unittest.main()
