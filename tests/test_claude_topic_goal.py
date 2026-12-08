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
        self.assertIn("PushNotification", out["hookSpecificOutput"]["additionalContext"])
        self.assertNotIn("一時停止", out["hookSpecificOutput"]["additionalContext"])
        self.assertEqual(self.labels[-1]["goal"], "Issue #12 の PR を作る")
        self.assertIsNone(self.call("PostToolUse", "s1", path))

    def test_builtin_goal_without_stop_sentence_gets_fallback_rule(self):
        path = self.transcript("s", [goal_status("テストを通す"), assistant(1000)])
        out = self.call("UserPromptSubmit", "s1", path)
        self.assertFalse(self.record()["stop_rule"])
        self.assertIn("一時停止", out["hookSpecificOutput"]["additionalContext"])

    def test_record_and_labels_have_no_mode_or_rollovers(self):
        # 形 A / B の交互の割り当てと作り直しの回数は無い（Issue #105）。
        path = self.transcript("s", [goal_status("目標"), assistant(1000)])
        self.call("PostToolUse", "s1", path)
        record = self.record()
        for key in ("mode", "rollovers", "warned", "pending"):
            self.assertNotIn(key, record)
        self.assertFalse((self.root / "state" / "topic" / "last-mode").exists())
        captured = []
        original = TOPIC.subprocess.run
        TOPIC.subprocess.run = lambda args, **kwargs: captured.append(args)
        try:
            self.saved[0]("t9", record)
        finally:
            TOPIC.subprocess.run = original
        self.assertEqual(captured[0][:4], ["hc", "label", "t9", "role=topic"])
        self.assertFalse([a for a in captured[0] if a.startswith(("topic-mode", "topic-rollovers"))])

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

    def test_worktree_outside_home_restarts_in_cwd(self):
        self.assertEqual(TOPIC.restart_place("/r", "/r/.claude/worktrees/x"), ("x", None))
        self.assertEqual(TOPIC.restart_place("/r", "/other/wt"), (None, "/other/wt"))
        self.assertEqual(TOPIC.restart_place("/r", "/r"), (None, None))

    def test_goal_met_asks_for_notification_once(self):
        path = self.transcript("s", [goal_status("目標"), assistant(1000)])
        self.call("PostToolUse", "s1", path)
        path = self.transcript("s", [goal_status("目標"), assistant(1000), goal_status("目標", met=True)])
        out = self.call("Stop", "s1", path)
        self.assertEqual(out["decision"], "block")
        self.assertIn("PushNotification", out["reason"])
        self.assertEqual(self.record()["status"], "reached")
        self.assertIsNone(self.call("Stop", "s1", path))

    # 作業の区切り（Issue #105）: 目標の途中は文脈の大きさで区切らず、前の目標が済んだ後の新しい目標で起動し直す。

    def test_large_context_gives_no_handoff_or_restart_notice(self):
        condition = "PR を作る" + TOPIC.STOP_SENTENCE
        path = self.transcript("s", [goal_status(condition, sentinel=True), assistant(250_000)])
        first = self.call("PostToolUse", "s1", path)["hookSpecificOutput"]["additionalContext"]
        self.assertNotIn(TOPIC.HANDOFF_PREFIX, first)
        self.assertNotIn("閾値", first)
        self.assertNotIn("/session-handoff", first)
        self.assertIsNone(self.call("PostToolUse", "s1", path))
        self.assertIsNone(self.call("UserPromptSubmit", "s1", path, prompt="続けて"))
        self.assertIsNone(self.call("Stop", "s1", path))
        self.assertEqual(self.stopped, [])
        self.assertEqual(sorted(p.name for p in (self.root / "state" / "topic").iterdir()), ["goals", "t9.goal"])

    def met_session(self, session="s1"):
        """前の目標に届いたセッションの transcript（goal_status が met）を作り、そのセッションを記録に入れる。"""
        before = [goal_status("前の目標" + TOPIC.STOP_SENTENCE, sentinel=True), assistant(1000)]
        path = self.transcript(session, before)
        self.call("PostToolUse", session, path)
        met = before + [goal_status("前の目標" + TOPIC.STOP_SENTENCE, met=True)]
        return self.transcript(session, met)

    def test_new_goal_after_met_restarts_with_handoff(self):
        path = self.met_session()
        notice = self.call("UserPromptSubmit", "s1", path, prompt="/topic 次の Issue #13")
        text = notice["hookSpecificOutput"]["additionalContext"]
        self.assertIn(TOPIC.HANDOFF_PREFIX, text)
        self.assertIn("/session-handoff", text)
        self.assertEqual(self.record()["status"], "reached")
        base = self.root / "state" / "topic" / "t9"
        self.assertFalse(Path(f"{base}.topic-request").exists())
        done = self.call("Stop", "s1", path, cwd=self.home + "/.claude/worktrees/topic-a/sub",
                         last_assistant_message=f"書きました。\n{TOPIC.HANDOFF_PREFIX} {self.handoff}")
        self.assertFalse(done["continue"])
        self.assertEqual(self.stopped, [True])
        self.assertEqual(Path(f"{base}.restart").read_text(), "/goal 次の Issue #13" + TOPIC.STOP_SENTENCE)
        self.assertEqual(Path(f"{base}.restart-worktree").read_text(), "topic-a")
        self.assertFalse(Path(f"{base}.restart-resume").exists())  # 新しいセッション（--resume なし）
        self.assertFalse(Path(f"{base}.boundary").exists())
        self.assertIn(str(self.handoff), Path(f"{base}.resume").read_text())
        # 新しいセッション: SessionStart で handoff の path を受け取る（一度だけ）。
        start = self.call("SessionStart", "s2", "", source="startup")
        self.assertIn(str(self.handoff), start["hookSpecificOutput"]["additionalContext"])
        self.assertIsNone(self.call("SessionStart", "s2", "", source="startup"))
        # 新しいセッションの最初の依頼（/goal）は区切りにならない。
        path2 = self.transcript("s2", [])
        self.assertIsNone(self.call("UserPromptSubmit", "s2", path2, prompt="/goal 次の Issue #13" + TOPIC.STOP_SENTENCE))
        self.assertFalse(Path(f"{base}.boundary").exists())

    def test_new_goal_without_handoff_line_writes_restart_only(self):
        path = self.met_session()
        self.assertIsNotNone(self.call("UserPromptSubmit", "s1", path, prompt="/goal 別の話題を調べる"))
        done = self.call("Stop", "s1", path, cwd=self.home, last_assistant_message="新しいセッションで始めます")
        self.assertFalse(done["continue"])
        base = self.root / "state" / "topic" / "t9"
        self.assertEqual(Path(f"{base}.restart").read_text(), "/goal 別の話題を調べる")
        for suffix in (".resume", ".restart-resume", ".restart-cwd", ".restart-worktree", ".boundary"):
            self.assertFalse(Path(f"{base}{suffix}").exists(), suffix)

    def test_new_goal_while_goal_active_does_not_restart(self):
        path = self.transcript("s", [goal_status("目標"), assistant(1000)])
        self.call("PostToolUse", "s1", path)
        out = self.call("UserPromptSubmit", "s1", path, prompt="/goal 別の目標")
        self.assertNotIn(TOPIC.HANDOFF_PREFIX, json.dumps(out, ensure_ascii=False))
        self.assertIsNone(self.call("Stop", "s1", path, last_assistant_message=f"{TOPIC.HANDOFF_PREFIX} {self.handoff}"))
        self.assertEqual(self.stopped, [])
        base = self.root / "state" / "topic" / "t9"
        for suffix in (".restart", ".resume", ".boundary"):
            self.assertFalse(Path(f"{base}{suffix}").exists(), suffix)

    def test_boundary_needs_a_new_goal_in_the_same_session(self):
        path = self.met_session()
        # 目標でない依頼、目標を操作する 1 語、別のセッションでは区切りにしない。
        self.assertIsNone(self.call("UserPromptSubmit", "s1", path, prompt="ありがとう"))
        self.assertIsNone(self.call("UserPromptSubmit", "s1", path, prompt="/goal clear"))
        self.assertIsNone(self.call("UserPromptSubmit", "s-other", self.transcript("o", []), prompt="/goal 次"))
        self.assertFalse((self.root / "state" / "topic" / "t9.boundary").exists())

    def test_interrupted_boundary_is_dropped_by_the_next_prompt(self):
        # 区切りのターンが Stop の前に中断され（Esc）、次に別の依頼が来たら、古い控えで起動し直さない。
        path = self.met_session()
        self.assertIsNotNone(self.call("UserPromptSubmit", "s1", path, prompt="/topic 次の Issue"))
        base = self.root / "state" / "topic" / "t9"
        self.assertTrue(Path(f"{base}.boundary").exists())
        self.assertIsNone(self.call("UserPromptSubmit", "s1", path, prompt="やっぱり前の続きをして"))
        self.assertFalse(Path(f"{base}.boundary").exists())
        out = self.call("Stop", "s1", path, last_assistant_message=f"{TOPIC.HANDOFF_PREFIX} {self.handoff}")
        self.assertNotEqual((out or {}).get("continue"), False)  # 起動し直しで止めない（届いた知らせは出てよい）
        self.assertEqual(self.stopped, [])
        self.assertFalse(Path(f"{base}.restart").exists())

    def test_failed_boundary_restart_clears_files_and_asks_user(self):
        TOPIC.stop_claude = lambda env: False
        path = self.met_session()
        self.call("UserPromptSubmit", "s1", path, prompt="/topic 次")
        out = self.call("Stop", "s1", path, cwd="/elsewhere", last_assistant_message=f"{TOPIC.HANDOFF_PREFIX} {self.handoff}")
        self.assertEqual(out["decision"], "block")
        self.assertIn("/goal 次" + TOPIC.STOP_SENTENCE, out["reason"])
        base = self.root / "state" / "topic" / "t9"
        for suffix in (".restart", ".restart-cwd", ".resume", ".boundary"):
            self.assertFalse(Path(f"{base}{suffix}").exists(), suffix)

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
