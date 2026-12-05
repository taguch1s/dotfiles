"""claude-context-guard（文脈サイズの超過を hook で知らせる）を検証する。"""

import importlib.machinery
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / ".local" / "bin" / "claude-context-guard"
LOADER = importlib.machinery.SourceFileLoader("claude_context_guard", str(SCRIPT))
SPEC = importlib.util.spec_from_loader("claude_context_guard", LOADER)
GUARD = importlib.util.module_from_spec(SPEC)
sys.modules["claude_context_guard"] = GUARD
LOADER.exec_module(GUARD)


def assistant_line(input_tokens, cache_creation=0, cache_read=0, **extra):
    entry = {
        "type": "assistant",
        "message": {
            "model": "claude-opus",
            "usage": {
                "input_tokens": input_tokens,
                "cache_creation_input_tokens": cache_creation,
                "cache_read_input_tokens": cache_read,
                "output_tokens": 123,
            },
        },
    }
    entry.update(extra)
    return json.dumps(entry)


class GuardProcessTest(unittest.TestCase):
    """hook と同じく stdin に JSON を渡してスクリプトを実行する。"""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        root = Path(self.directory.name)
        self.state_dir = root / "state"
        self.transcript = root / "session.jsonl"
        self.env = {
            key: value for key, value in os.environ.items()
            if not key.startswith("CLAUDE_CTX_GUARD_")
        }
        self.env["CLAUDE_CTX_GUARD_STATE_DIR"] = str(self.state_dir)

    def tearDown(self):
        self.directory.cleanup()

    def write_transcript(self, *lines):
        self.transcript.write_text("\n".join(lines) + "\n", encoding="utf-8")

    def write_context(self, tokens):
        # 文脈 = input + cache 作成 + cache 読み込み。3 種類すべてが合算されることも確かめる。
        self.write_transcript(
            json.dumps({"type": "user", "message": {"role": "user", "content": "hi"}}),
            assistant_line(1, tokens - 101, 100),
        )

    def run_hook(self, event="UserPromptSubmit", session_id="session-1", payload=None, env=None):
        if payload is None:
            payload = {
                "session_id": session_id,
                "transcript_path": str(self.transcript),
                "hook_event_name": event,
            }
        stdin = payload if isinstance(payload, str) else json.dumps(payload)
        return subprocess.run(
            [sys.executable, str(SCRIPT)],
            input=stdin,
            capture_output=True,
            text=True,
            env={**self.env, **(env or {})},
            check=False,
        )

    def assert_silent(self, result):
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.stderr, "")

    def assert_warning(self, result, event, tokens, level="threshold"):
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stderr, "")
        output = json.loads(result.stdout)
        specific = output["hookSpecificOutput"]
        self.assertEqual(specific["hookEventName"], event)
        text = specific["additionalContext"]
        self.assertIn(f"{tokens:,}", text)
        self.assertIn("/session-handoff", text)
        if level == "limit":
            self.assertIn("残りの作業量にかかわらず", text)
        else:
            self.assertIn("進行中の作業単位を終え", text)
            self.assertIn("関連作業が続くときだけ `/session-handoff`", text)
            self.assertNotIn("残りの作業量にかかわらず", text)
        return text

    def test_defaults(self):
        self.assertEqual(GUARD.DEFAULT_THRESHOLD, 200_000)
        self.assertEqual(GUARD.DEFAULT_LIMIT, 225_000)
        self.assertEqual(GUARD.DEFAULT_INTERVAL, 50_000)

    def test_below_threshold_is_silent(self):
        self.write_context(199_999)
        self.assert_silent(self.run_hook())

    def test_exactly_threshold_is_silent(self):
        self.write_context(200_000)
        self.assert_silent(self.run_hook())

    def test_over_threshold_warns_once(self):
        self.write_context(200_001)
        text = self.assert_warning(self.run_hook(), "UserPromptSubmit", 200_001)
        self.assertIn("閾値 200,000", text)
        self.assertIn("上限 225,000", text)
        self.assert_silent(self.run_hook())

    def test_rewarns_only_after_interval(self):
        env = {"CLAUDE_CTX_GUARD_LIMIT_TOKENS": "900000"}
        self.write_context(200_001)
        self.assert_warning(self.run_hook(env=env), "UserPromptSubmit", 200_001)
        self.write_context(210_000)
        self.assert_silent(self.run_hook(event="PostToolUse", env=env))
        self.write_context(250_000)
        self.assert_silent(self.run_hook(event="PostToolUse", env=env))
        self.write_context(250_001)
        self.assert_warning(self.run_hook(event="PostToolUse", env=env), "PostToolUse", 250_001)
        self.assert_silent(self.run_hook(event="PostToolUse", env=env))

    def test_limit_warns_on_first_crossing_regardless_of_interval(self):
        # 閾値の警告から 50k 増えていなくても、上限を超えた最初の 1 回は必ず上限の警告を出す。
        self.write_context(220_000)
        self.assert_warning(self.run_hook(), "UserPromptSubmit", 220_000)
        self.write_context(225_000)
        self.assert_silent(self.run_hook(event="PostToolUse"))
        self.write_context(225_001)
        self.assert_warning(self.run_hook(event="PostToolUse"), "PostToolUse", 225_001, level="limit")
        self.write_context(230_000)
        self.assert_silent(self.run_hook(event="PostToolUse"))
        self.write_context(275_001)
        self.assert_warning(self.run_hook(event="PostToolUse"), "PostToolUse", 275_001, level="limit")

    def test_first_warning_over_limit_is_limit_warning(self):
        self.write_context(240_000)
        self.assert_warning(self.run_hook(), "UserPromptSubmit", 240_000, level="limit")
        self.assert_silent(self.run_hook())

    def test_limit_below_threshold_acts_as_threshold(self):
        env = {"CLAUDE_CTX_GUARD_TOKENS": "200000", "CLAUDE_CTX_GUARD_LIMIT_TOKENS": "150000"}
        self.write_context(150_000)
        self.assert_silent(self.run_hook(env=env))
        self.write_context(150_001)
        self.assert_warning(self.run_hook(env=env), "UserPromptSubmit", 150_001, level="limit")

    def test_sessions_are_tracked_separately(self):
        self.write_context(200_001)
        self.assert_warning(self.run_hook(session_id="session-a"), "UserPromptSubmit", 200_001)
        self.assert_warning(self.run_hook(session_id="session-b"), "UserPromptSubmit", 200_001)

    def test_drop_below_threshold_resets_state(self):
        # /compact などで文脈が閾値を下回ったら、次に超えたときにまた知らせる。
        self.write_context(200_001)
        self.assert_warning(self.run_hook(), "UserPromptSubmit", 200_001)
        self.write_context(40_000)
        self.assert_silent(self.run_hook())
        self.write_context(200_002)
        self.assert_warning(self.run_hook(), "UserPromptSubmit", 200_002)

    def test_drop_above_threshold_lowers_baseline(self):
        env = {"CLAUDE_CTX_GUARD_LIMIT_TOKENS": "900000"}
        self.write_context(350_000)
        self.assert_warning(self.run_hook(env=env), "UserPromptSubmit", 350_000)
        self.write_context(230_000)
        self.assert_silent(self.run_hook(env=env))
        self.write_context(280_000)
        self.assert_warning(self.run_hook(env=env), "UserPromptSubmit", 280_000)

    def test_threshold_limit_and_interval_can_be_overridden(self):
        env = {"CLAUDE_CTX_GUARD_TOKENS": "1000", "CLAUDE_CTX_GUARD_LIMIT_TOKENS": "2000",
               "CLAUDE_CTX_GUARD_INTERVAL": "10"}
        self.write_context(1_001)
        self.assert_warning(self.run_hook(env=env), "UserPromptSubmit", 1_001)
        self.write_context(1_011)
        self.assert_warning(self.run_hook(env=env), "UserPromptSubmit", 1_011)
        self.write_context(2_001)
        self.assert_warning(self.run_hook(env=env), "UserPromptSubmit", 2_001, level="limit")

    def test_invalid_threshold_and_limit_fall_back_to_default(self):
        self.write_context(199_999)
        self.assert_silent(self.run_hook(env={"CLAUDE_CTX_GUARD_TOKENS": "abc"}))
        self.assert_silent(self.run_hook(env={"CLAUDE_CTX_GUARD_TOKENS": "-5"}))
        self.assert_silent(self.run_hook(env={"CLAUDE_CTX_GUARD_LIMIT_TOKENS": "abc"}))
        self.write_context(220_000)
        self.assert_warning(self.run_hook(env={"CLAUDE_CTX_GUARD_LIMIT_TOKENS": "0"}), "UserPromptSubmit", 220_000)

    def test_uses_last_assistant_usage(self):
        self.write_transcript(
            assistant_line(300_000),
            json.dumps({"type": "user", "message": {"role": "user", "content": "tool result"}}),
            assistant_line(10, 0, 100_000),
            json.dumps({"type": "system", "content": "note"}),
        )
        self.assert_silent(self.run_hook())

    def test_skips_sidechain_and_zero_usage_entries(self):
        self.write_transcript(
            assistant_line(1, 0, 210_000),
            assistant_line(1, 0, 900_000, isSidechain=True),
            assistant_line(0, 0, 0),
        )
        self.assert_warning(self.run_hook(), "UserPromptSubmit", 210_001)

    def test_ignores_truncated_last_line(self):
        self.transcript.write_text(assistant_line(1, 0, 210_000) + "\n" + '{"type": "assist', encoding="utf-8")
        self.assert_warning(self.run_hook(), "UserPromptSubmit", 210_001)

    def test_reads_large_transcript_from_the_end(self):
        filler = json.dumps({"type": "user", "message": {"content": "x" * 1000}})
        lines = [assistant_line(1, 0, 10)] + [filler] * 2000 + [assistant_line(1, 0, 210_000)]
        self.write_transcript(*lines)
        self.assert_warning(self.run_hook(), "UserPromptSubmit", 210_001)

    def test_missing_transcript_is_silent(self):
        self.assert_silent(self.run_hook())

    def test_broken_transcript_is_silent(self):
        self.transcript.write_text("not json\n{]\n\x00\x01\n", encoding="utf-8")
        self.assert_silent(self.run_hook())

    def test_transcript_without_usage_is_silent(self):
        self.write_transcript(
            json.dumps({"type": "user", "message": {"content": "hi"}}),
            json.dumps({"type": "assistant", "message": {"content": "no usage"}}),
            json.dumps({"type": "assistant", "message": {"usage": "broken"}}),
        )
        self.assert_silent(self.run_hook())

    def test_invalid_stdin_is_silent(self):
        self.assert_silent(self.run_hook(payload="not json"))
        self.assert_silent(self.run_hook(payload="[]"))
        self.assert_silent(self.run_hook(payload={"hook_event_name": "UserPromptSubmit"}))

    def test_unsupported_event_is_silent(self):
        self.write_context(210_000)
        self.assert_silent(self.run_hook(event="Stop"))

    def test_subagent_hook_is_silent(self):
        # サブエージェント内の PostToolUse では、親セッションの handoff を促さない。
        self.write_context(210_000)
        payload = {
            "session_id": "session-1",
            "transcript_path": str(self.transcript),
            "hook_event_name": "PostToolUse",
            "agent_id": "agent-1",
        }
        self.assert_silent(self.run_hook(payload=payload))

    # ---- 自動要約の試行（監督役で、最初の人の発言が試行の印で始まる transcript。Issue #88 作業 3） ----

    SUPERVISOR = {"HC_CLAUDE_ROLE": "supervisor"}

    def write_trial_context(self, tokens, first="【自動要約の試行】監督を開始してください。"):
        self.write_transcript(
            json.dumps({"type": "user", "isMeta": True, "message": {"role": "user", "content": "<meta>"}}),
            json.dumps({"type": "user", "message": {"role": "user", "content": first}}),
            assistant_line(1, tokens - 101, 100),
        )

    def compact_payload(self, source="compact", session_id="session-1"):
        return {"session_id": session_id, "transcript_path": str(self.transcript),
                "hook_event_name": "SessionStart", "source": source}

    def trial_text(self, result, event):
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stderr, "")
        specific = json.loads(result.stdout)["hookSpecificOutput"]
        self.assertEqual(specific["hookEventName"], event)
        text = specific["additionalContext"]
        # 試行中の知らせは、作り直し・handoff を促す通常の文を含まない。
        self.assertNotIn("/session-handoff", text)
        self.assertNotIn("進行中の作業単位を終え", text)
        return text

    def test_trial_threshold_and_limit_do_not_ask_for_restart(self):
        self.write_trial_context(210_000)
        text = self.trial_text(self.run_hook(env=self.SUPERVISOR), "UserPromptSubmit")
        self.assertIn("210,000", text)
        self.assertIn("作り直さず", text)
        self.write_trial_context(230_000)
        text = self.trial_text(self.run_hook(event="PostToolUse", env=self.SUPERVISOR), "PostToolUse")
        self.assertIn("230,000", text)
        self.assertIn("作り直さず", text)

    def test_trial_counts_compactions_and_ends_after_two(self):
        self.write_trial_context(30_000)
        first = self.trial_text(self.run_hook(payload=self.compact_payload(), env=self.SUPERVISOR), "SessionStart")
        self.assertIn("1 回目", first)
        self.assertIn("作り直さず", first)
        second = self.trial_text(self.run_hook(payload=self.compact_payload(), env=self.SUPERVISOR), "SessionStart")
        self.assertIn("2 回目", second)
        self.assertIn("試行は終わり", second)
        self.assertIn("--compact-trial を付けない hc-supervisor restart", second)
        # 終わった後の閾値の知らせも、試行の終わりを知らせ続ける。
        self.write_trial_context(210_000)
        after = self.trial_text(self.run_hook(env=self.SUPERVISOR), "UserPromptSubmit")
        self.assertIn("試行は終わり", after)

    def test_trial_ignores_other_session_starts(self):
        self.write_trial_context(30_000)
        self.assert_silent(self.run_hook(payload=self.compact_payload(source="startup"), env=self.SUPERVISOR))
        self.assertFalse((self.state_dir / "session-1.compactions").exists())

    def test_trial_after_template_preamble(self):
        # hc run でテンプレート claude-supervisor を起動すると、テンプレートの本文が空行を挟んで依頼文の前に付く
        # （実機の transcript、2026-12-05）。その形でも試行と見分ける。
        root = Path(__file__).resolve().parents[1] / ".config" / "herdr-core" / "templates"
        for name in ("claude-supervisor.md", "claude-supervisor-opus.md"):
            with self.subTest(template=name):
                body = (root / name).read_text(encoding="utf-8").split("---\n", 2)[2].strip()
                self.state_dir.joinpath("session-1").unlink(missing_ok=True)
                self.write_trial_context(210_000, first=f"{body}\n\n【自動要約の試行】監督を開始してください。")
                text = self.trial_text(self.run_hook(env=self.SUPERVISOR), "UserPromptSubmit")
                self.assertIn("作り直さず", text)

    def test_marker_inside_a_sentence_is_not_trial(self):
        self.write_trial_context(210_000, first="ユーザー: 【自動要約の試行】の結果はどうなった？")
        self.assert_warning(self.run_hook(env=self.SUPERVISOR), "UserPromptSubmit", 210_000)

    def test_not_trial_without_marker_or_outside_supervisor(self):
        # 通常の監督役（印の無い依頼文）と、印があってもワーカーは試行にしない: 通常の警告、SessionStart は黙る。
        cases = [("監督を開始してください。", self.SUPERVISOR),
                 ("【自動要約の試行】監督を開始してください。", {"HC_CLAUDE_ROLE": "worker"})]
        for first, env in cases:
            with self.subTest(first=first, env=env):
                self.state_dir.joinpath("session-1").unlink(missing_ok=True)
                self.write_trial_context(210_000, first=first)
                self.assert_warning(self.run_hook(env=env), "UserPromptSubmit", 210_000)
                self.assert_silent(self.run_hook(payload=self.compact_payload(), env=env))
                self.assertFalse((self.state_dir / "session-1.compactions").exists())

    def test_unsafe_session_id_is_silent(self):
        self.write_context(210_000)
        self.assert_silent(self.run_hook(session_id="../escape"))
        self.assertFalse((self.state_dir.parent / "escape").exists())

    def test_unwritable_state_dir_is_silent(self):
        # 状態を保存できないと毎回警告してしまうので、警告しない。
        blocker = Path(self.directory.name) / "blocker"
        blocker.write_text("file", encoding="utf-8")
        self.write_context(210_000)
        self.assert_silent(self.run_hook(env={"CLAUDE_CTX_GUARD_STATE_DIR": str(blocker / "state")}))


class ContextTokensTest(unittest.TestCase):
    def test_sums_input_and_cache_tokens(self):
        usage = {
            "input_tokens": 3,
            "cache_creation_input_tokens": 20,
            "cache_read_input_tokens": 100,
            "output_tokens": 9999,
        }
        self.assertEqual(GUARD.context_tokens(usage), 123)

    def test_rejects_invalid_usage(self):
        for usage in (None, "x", {}, {"output_tokens": 5}, {"input_tokens": "3"},
                      {"input_tokens": -1}, {"input_tokens": True}):
            with self.subTest(usage=usage):
                self.assertIsNone(GUARD.context_tokens(usage))


if __name__ == "__main__":
    unittest.main()
