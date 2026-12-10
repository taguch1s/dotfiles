"""claude-token-metrics の集計（L0〜L2）、record / report、SessionEnd hook を検証する。

トランスクリプトは合成 fixture を一時ディレクトリに書き出して使う。
"""

import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
import random
import string
import subprocess
import sys
import tempfile
import time
import unittest
import unittest.mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / ".local" / "bin" / "claude-token-metrics"
LOADER = importlib.machinery.SourceFileLoader("claude_token_metrics", str(SCRIPT))
SPEC = importlib.util.spec_from_loader("claude_token_metrics", LOADER)
METRICS = importlib.util.module_from_spec(SPEC)
sys.modules["claude_token_metrics"] = METRICS
LOADER.exec_module(METRICS)

SESSION = "sess-1"
VERSION = "2.1.0"
# 圧縮しにくい 1000 バイトの文字列（同じ内容を 2 回返すツール出力に使う）。
_RANDOM = random.Random(18)
NOISE = "".join(_RANDOM.choice(string.ascii_letters) for _ in range(1000))


def usage(inp, cc, cr, out, *, cc5=None, cc1=None, thinking=None):
    value = {"input_tokens": inp, "cache_creation_input_tokens": cc,
             "cache_read_input_tokens": cr, "output_tokens": out}
    if cc5 is not None:
        value["cache_creation"] = {"ephemeral_5m_input_tokens": cc5, "ephemeral_1h_input_tokens": cc1}
    if thinking is not None:
        value["output_tokens_details"] = {"thinking_tokens": thinking}
    return value


def assistant(request, model, use, content, *, sidechain=False, minute=0):
    return {"type": "assistant", "requestId": request, "isSidechain": sidechain, "sessionId": SESSION,
            "version": VERSION, "timestamp": f"2026-11-14T01:{minute:02d}:00.000Z",
            "message": {"id": f"msg_{request}", "model": model, "role": "assistant",
                        "content": content, "usage": use}}


def tool_use(tool_id, name, tool_input):
    return {"type": "tool_use", "id": tool_id, "name": name, "input": tool_input}


def tool_result(tool_id, content, minute=0):
    return {"type": "user", "isSidechain": False, "sessionId": SESSION, "version": VERSION,
            "timestamp": f"2026-11-14T01:{minute:02d}:30.000Z",
            "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": tool_id,
                                                     "content": content}]}}


def main_lines():
    use_a = usage(10, 1000, 0, 50, cc5=400, cc1=600, thinking=20)
    return [
        {"type": "user", "sessionId": SESSION, "version": VERSION, "timestamp": "2026-11-14T01:00:00.000Z",
         "message": {"role": "user", "content": "調べて"}},
        # 1 リクエストが 2 行に分かれる（同じ requestId）。
        assistant("req_A", "m1", use_a, [{"type": "text", "text": "見ます"}], minute=1),
        assistant("req_A", "m1", use_a, [tool_use("toolu_1", "Bash", {"command": "git status"})], minute=1),
        tool_result("toolu_1", NOISE, minute=1),
        # cache_creation の内訳がない行は 5m として数える。
        assistant("req_B", "m1", usage(5, 200, 1000, 30),
                  [tool_use("toolu_2", "Bash", {"command": "FOO=1 /usr/bin/git status"})], minute=2),
        tool_result("toolu_2", [{"type": "text", "text": NOISE}], minute=2),
        assistant("req_C", "m2", usage(2, 0, 1200, 10),
                  [tool_use("toolu_3", "Read", {"file_path": "/x"})], minute=3),
        tool_result("toolu_3", "short", minute=3),
        "{not json",
        {"type": "assistant", "sessionId": SESSION, "version": VERSION, "timestamp": "2026-11-14T01:04:00.000Z",
         "message": {"model": "<synthetic>", "role": "assistant", "content": []}},
        # 中断などで Claude Code が作る合成メッセージは usage が 0 でもリクエストに数えない。
        {"type": "assistant", "sessionId": SESSION, "version": VERSION, "timestamp": "2026-11-14T01:04:10.000Z",
         "message": {"id": "msg_synthetic", "model": "<synthetic>", "role": "assistant",
                     "content": [{"type": "text", "text": "No response requested."}], "usage": usage(0, 0, 0, 0)}},
        assistant("req_S", "m1", usage(1, 100, 0, 5, cc5=100, cc1=0), [], sidechain=True, minute=4),
        # /clear や compact の後は文脈が急に小さくなる。
        assistant("req_D", "m1", usage(3, 50, 0, 8), [{"type": "text", "text": "完了"}], minute=5),
    ]


def subagent_lines():
    line = assistant("req_X", "m1", usage(4, 300, 500, 40, cc5=0, cc1=300), [], sidechain=True, minute=4)
    return [line, line]


def write_jsonl(path, lines):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w") as handle:
        for line in lines:
            handle.write((line if isinstance(line, str) else json.dumps(line)) + "\n")


class FixtureCase(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.transcript = self.root / "projects" / "-home-x" / f"{SESSION}.jsonl"
        write_jsonl(self.transcript, main_lines())
        write_jsonl(self.transcript.with_suffix("") / "subagents" / "agent-a1.jsonl", subagent_lines())
        self.env = dict(os.environ, XDG_DATA_HOME=str(self.root / "data"),
                        XDG_CONFIG_HOME=str(self.root / "config"), PYTHONDONTWRITEBYTECODE="1",
                        # hc 上で test を動かしても、本物の hc に問い合わせない
                        CLAUDE_TOKEN_METRICS_HC=str(self.root / "no-hc"))

    def tearDown(self):
        self.directory.cleanup()

    def run_cli(self, *args, stdin=""):
        return subprocess.run([sys.executable, str(SCRIPT), *args], input=stdin, capture_output=True,
                              text=True, env=self.env, timeout=60)


class SessionMetricsTest(FixtureCase):
    def setUp(self):
        super().setUp()
        result = self.run_cli("session", str(self.transcript))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(result.stdout.strip().splitlines()), 1)
        self.data = json.loads(result.stdout)

    def test_identity_and_skips(self):
        self.assertEqual(self.data["schema"], "claude-token-metrics/v1")
        self.assertEqual(self.data["session_id"], SESSION)
        self.assertEqual(self.data["version"], VERSION)
        self.assertEqual(self.data["started_at"], "2026-11-14T01:00:00.000Z")
        self.assertEqual(self.data["weights"], METRICS.DEFAULT_WEIGHTS)
        self.assertEqual(self.data["weights_source"], "default")
        self.assertEqual(self.data["skipped"], {"broken_lines": 1, "no_usage": 1, "synthetic": 1})

    def test_l0_main_dedupes_request_and_splits_cache_creation(self):
        l0 = self.data["main"]["L0"]
        self.assertEqual(l0["tokens"], {"input": 20, "cache_creation_5m": 650, "cache_creation_1h": 600,
                                        "cache_creation": 1250, "cache_read": 2200, "output": 98,
                                        "thinking": 20})
        self.assertAlmostEqual(l0["weighted_cost"], 2742.5)

    def test_l0_by_model(self):
        models = self.data["main"]["by_model"]
        self.assertEqual(sorted(models), ["m1", "m2"])
        self.assertEqual(models["m1"]["requests"], 3)
        self.assertEqual(models["m2"]["requests"], 1)
        self.assertAlmostEqual(models["m2"]["weighted_cost"], 2 + 120 + 50)

    def test_l1_context_rent_and_drop(self):
        l1 = self.data["main"]["L1"]
        self.assertEqual(l1["requests"], 4)
        self.assertEqual(l1["context"]["max"], 1205)
        self.assertEqual(l1["context"]["last"], 53)
        self.assertAlmostEqual(l1["context"]["mean"], 867.5)
        deciles = l1["context"]["deciles"]
        self.assertEqual(len(deciles), 10)
        self.assertEqual([value for value in deciles if value is not None], [1010, 1205, 1202, 53])
        self.assertAlmostEqual(l1["rent_rate"], 220 / 2742.5)
        self.assertAlmostEqual(l1["reread_ratio"], 2200 / 1270)
        self.assertEqual(l1["drops"], [{"request_index": 3, "from": 1202, "to": 53}])

    def test_sidechain_and_subagents_are_separate(self):
        side, sub = self.data["sidechain"], self.data["subagents"]
        self.assertEqual(side["L1"]["requests"], 1)
        self.assertAlmostEqual(side["L0"]["weighted_cost"], 1 + 125 + 25)
        self.assertEqual(sub["files"], 1)
        self.assertEqual(sub["L1"]["requests"], 1)
        self.assertEqual(sub["L0"]["tokens"]["cache_creation_1h"], 300)
        self.assertAlmostEqual(sub["L0"]["weighted_cost"], 4 + 600 + 50 + 200)
        total = self.data["total"]
        self.assertEqual(total["requests"], 6)
        self.assertAlmostEqual(total["weighted_cost"], 2742.5 + 151 + 854)
        self.assertAlmostEqual(total["rent_rate"], (220 + 50) / 3747.5)

    def test_l2_repeated_tool_output_has_low_new_information(self):
        l2 = self.data["main"]["L2"]
        self.assertEqual(l2["window_bytes"], 400_000)
        self.assertEqual(l2["min_bytes"], 200)
        self.assertEqual(l2["tool_results"], 2)
        self.assertEqual(l2["raw_bytes"], 2000)
        bash = l2["by_tool"]["Bash"]
        self.assertEqual(bash["count"], 2)
        self.assertNotIn("Read", l2["by_tool"])
        self.assertAlmostEqual(l2["new_info_rate"], l2["novel_bytes"] / 2000)
        self.assertEqual([(item["key"], item["count"], item["raw_bytes"]) for item in l2["low_new_info"]],
                         [("Bash:git", 1, 1000)])
        self.assertLess(l2["low_new_info"][0]["novel_bytes"], 50)
        self.assertGreater(l2["novel_bytes"], 500)


class NewInformationTest(unittest.TestCase):
    def test_second_identical_output_is_below_five_percent(self):
        history = METRICS.ToolHistory()
        first = history.novel_bytes(NOISE.encode())
        second = history.novel_bytes(NOISE.encode())
        self.assertGreater(first / 1000, 0.5)
        self.assertLess(second / 1000, 0.05)

    def test_window_keeps_only_recent_bytes(self):
        history = METRICS.ToolHistory(window=300)
        history.novel_bytes(b"a" * 1000)
        self.assertEqual(len(history.buffer), 300)

    def test_command_key(self):
        self.assertEqual(METRICS.command_key("Bash", {"command": "LANG=C sudo ls -la"}), "Bash:sudo")
        self.assertEqual(METRICS.command_key("Bash", {"command": "  /usr/bin/rg foo"}), "Bash:rg")
        self.assertEqual(METRICS.command_key("Read", {"file_path": "/x"}), "Read")


class WeightsTest(FixtureCase):
    def test_cli_weights_override(self):
        result = self.run_cli("session", "--weights", "output=1,cache_read=0", str(self.transcript))
        data = json.loads(result.stdout)
        self.assertEqual(data["weights_source"], "--weights")
        self.assertAlmostEqual(data["main"]["L0"]["weighted_cost"], 20 + 812.5 + 1200 + 0 + 98)
        self.assertEqual(data["main"]["L1"]["rent_rate"], 0)

    def test_config_file_then_cli_precedence(self):
        config = self.root / "config" / "claude-token-metrics" / "weights.json"
        config.parent.mkdir(parents=True)
        config.write_text(json.dumps({"weights": {"output": 2, "input": 3}, "note": "calibrate"}))
        data = json.loads(self.run_cli("session", str(self.transcript)).stdout)
        self.assertEqual(data["weights"]["output"], 2)
        self.assertEqual(data["weights_source"], str(config))
        data = json.loads(self.run_cli("session", "--weights", "output=4", str(self.transcript)).stdout)
        self.assertEqual((data["weights"]["output"], data["weights"]["input"]), (4, 3))

    def test_invalid_weights_are_rejected(self):
        for value in ("output", "unknown=1", "output=-1", "output=x"):
            with self.subTest(value=value):
                self.assertEqual(self.run_cli("session", "--weights", value, str(self.transcript)).returncode, 2)


class RecordReportTest(FixtureCase):
    def sessions_file(self):
        return self.root / "data" / "claude-token-metrics" / "sessions.jsonl"

    def hook_input(self, transcript=None):
        return json.dumps({"session_id": SESSION, "transcript_path": str(transcript or self.transcript),
                           "cwd": "/tmp", "hook_event_name": "SessionEnd", "reason": "clear"})

    def test_record_appends_and_report_uses_latest(self):
        for _ in range(2):
            result = self.run_cli("record", "--foreground", stdin=self.hook_input())
            self.assertEqual(result.returncode, 0, result.stderr)
        lines = self.sessions_file().read_text().splitlines()
        self.assertEqual(len(lines), 2)
        record = json.loads(lines[-1])
        self.assertEqual((record["session_id"], record["reason"]), (SESSION, "clear"))
        self.assertIn("recorded_at", record)

        rows = json.loads(self.run_cli("report", "--json").stdout)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["session_id"], SESSION)
        self.assertAlmostEqual(rows[0]["weighted_cost"], 3747.5)
        self.assertEqual(rows[0]["context_max"], 1205)
        self.assertEqual(rows[0]["low_new_info_top"], ["Bash:git"])

        table = self.run_cli("report", "--since", "2026-11-14")
        self.assertEqual(table.returncode, 0, table.stderr)
        self.assertIn(SESSION, table.stdout)
        self.assertEqual(json.loads(self.run_cli("report", "--since", "2026-11-15", "--json").stdout), [])
        self.assertEqual(self.run_cli("report", "--since", "11/14").returncode, 2)

    def test_record_never_fails_the_hook(self):
        for stdin in ("not json", self.hook_input(self.root / "missing.jsonl"), ""):
            with self.subTest(stdin=stdin):
                result = self.run_cli("record", "--foreground", stdin=stdin)
                self.assertEqual(result.returncode, 0)
        self.assertFalse(self.sessions_file().exists())

    def test_record_detaches_by_default(self):
        result = self.run_cli("record", stdin=self.hook_input())
        self.assertEqual(result.returncode, 0, result.stderr)
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline and not self.sessions_file().exists():
            time.sleep(0.1)
        self.assertTrue(self.sessions_file().exists())

    def test_report_skips_broken_records(self):
        self.sessions_file().parent.mkdir(parents=True)
        self.sessions_file().write_text("{broken\n")
        result = self.run_cli("report", "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), [])


class HookSettingsTest(unittest.TestCase):
    def test_session_end_records_metrics(self):
        settings = json.loads((ROOT / ".claude" / "settings.json").read_text())
        hooks = [hook for group in settings["hooks"]["SessionEnd"] for hook in group["hooks"]]
        matches = [hook for hook in hooks if "claude-token-metrics record" in hook["command"]]
        self.assertEqual(len(matches), 1)
        self.assertGreater(matches[0].get("timeout", 0), 0)


# ---- calibrate --------------------------------------------------------------

# 合成データの「真の」重み（input = 1 の相対値）。既定値と違う値にして、既定値を返していないことも確かめる。
TRUE_WEIGHTS = {"input": 1.0, "cache_creation_5m": 1.5, "cache_creation_1h": 2.5, "cache_read": 0.08, "output": 4.0}
PERCENT_PER_INPUT = 4e-6  # input 1 トークンあたりの使用率（%）
T0 = 1_750_000_000.0  # 2025-06-15。ファイルの mtime より十分前にする
WINDOW = 5 * 3600


def iso(epoch, *, z=False):
    text = METRICS.dt.datetime.fromtimestamp(epoch, METRICS.dt.timezone.utc).isoformat(timespec="milliseconds")
    return text.replace("+00:00", "Z") if z else text


def calibration_request(request_id, epoch, model, tokens):
    use = {"input_tokens": tokens["input"],
           "cache_creation_input_tokens": tokens["cache_creation_5m"] + tokens["cache_creation_1h"],
           "cache_creation": {"ephemeral_5m_input_tokens": tokens["cache_creation_5m"],
                              "ephemeral_1h_input_tokens": tokens["cache_creation_1h"]},
           "cache_read_input_tokens": tokens["cache_read"], "output_tokens": tokens["output"]}
    return {"type": "assistant", "requestId": request_id, "sessionId": "cal", "timestamp": iso(epoch, z=True),
            "message": {"id": f"msg_{request_id}", "model": model, "role": "assistant", "content": [], "usage": use}}


def ratelimit_record(epoch, percent, reset):
    return {"ts": iso(epoch), "session_id": "cal",
            "five_hour": {"used_percentage": percent, "resets_at": reset},
            "seven_day": {"used_percentage": 3, "resets_at": reset + 6 * 86_400}}


class Synthetic:
    """既知の重みから使用率を生成し、ratelimit.jsonl とトランスクリプト群を書き出す。"""

    def __init__(self, root, seed=20):
        self.random = random.Random(seed)
        self.projects = root / "projects"
        self.ratelimit = root / "data" / "claude-token-metrics" / "ratelimit.jsonl"
        self.files = [self.projects / "-home-a" / "s1.jsonl",
                      self.projects / "-home-a" / "s1" / "subagents" / "agent-1.jsonl",
                      self.projects / "-home-b" / "s2.jsonl"]
        self.lines = {file: [] for file in self.files}
        self.records = []
        self.count = 0
        self.clock = T0

    def tokens(self):
        r = self.random
        return {"input": r.randint(200, 6000), "cache_creation_5m": r.randint(0, 20000),
                "cache_creation_1h": r.randint(0, 20000), "cache_read": r.randint(10_000, 300_000),
                "output": r.randint(100, 5000)}

    def request(self, epoch, model, tokens=None):
        tokens = tokens or self.tokens()
        self.count += 1
        line = calibration_request(f"req_{self.count}", epoch, model, tokens)
        file = self.files[self.count % len(self.files)]
        self.lines[file].extend([line, line])  # 1 リクエストが 2 行に分かれる
        return tokens

    def window(self, intervals, *, model="claude-opus-4-1", scale=1.0, noise=0.01, start_percent=1.0):
        reset = self.clock + WINDOW
        percent = start_percent
        self.records.append(ratelimit_record(self.clock, percent, reset))
        for _ in range(intervals):
            delta = 0.0
            for step in range(self.random.randint(1, 3)):
                tokens = self.request(self.clock + 10 + step * 20, model)
                delta += PERCENT_PER_INPUT * scale * sum(TRUE_WEIGHTS[key] * tokens[key] for key in TRUE_WEIGHTS)
            percent += delta * (1 + noise * self.random.uniform(-1, 1))
            self.clock += 90
            self.records.append(ratelimit_record(self.clock, round(percent, 4), reset))
        # 枠の切り替わりの直前に大きなリクエストを置く。区間に入れると推定が崩れる。
        self.request(self.clock + 30, model, {key: 5_000_000 for key in TRUE_WEIGHTS})
        self.clock += 600
        return self

    def write(self):
        # 枠の外（最初の記録より前）のリクエストは数えない。
        self.request(T0 - 100, "claude-opus-4-1", {key: 9_000_000 for key in TRUE_WEIGHTS})
        for file, lines in self.lines.items():
            write_jsonl(file, lines)
        write_jsonl(self.ratelimit, [json.dumps(record) for record in self.records])
        return self


class CalibrateCase(FixtureCase):
    def calibrate(self, *args):
        result = self.run_cli("calibrate", "--projects", str(self.root / "projects"), *args)
        return result

    def calibrate_json(self, *args):
        result = self.calibrate("--json", *args)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def assert_recovers(self, weights):
        for key, expected in TRUE_WEIGHTS.items():
            with self.subTest(key=key):
                self.assertLessEqual(abs(weights[key] - expected) / expected, 0.10, weights)


class CalibrateTest(CalibrateCase):
    def test_recovers_known_weights_within_ten_percent(self):
        Synthetic(self.root).window(40).write()
        data = self.calibrate_json()
        self.assertEqual(data["status"], "ok")
        self.assertEqual(data["intervals"], 40)
        self.assertEqual(data["min_intervals"], 30)
        self.assertEqual(data["weights"]["input"], 1)
        self.assert_recovers(data["weights"])
        self.assertGreater(data["r2"], 0.95)
        self.assertAlmostEqual(data["percent_per_mtok"]["input"], PERCENT_PER_INPUT * 1e6, delta=0.4)

    def test_intervals_across_windows_and_reset_boundaries(self):
        Synthetic(self.root).window(20).window(20, start_percent=0.5).write()
        data = self.calibrate_json()
        self.assertEqual(data["intervals"], 40)
        self.assertEqual(data["skipped"]["window_change"], 1)
        self.assert_recovers(data["weights"])

    def test_insufficient_intervals_do_not_estimate(self):
        Synthetic(self.root).window(12).write()
        data = self.calibrate_json()
        self.assertEqual(data["status"], "insufficient_data")
        self.assertEqual(data["intervals"], 12)
        self.assertIsNone(data["weights"])
        text = self.calibrate()
        self.assertEqual(text.returncode, 0, text.stderr)
        self.assertIn("データ不足", text.stdout)
        self.assertIn("12", text.stdout)
        self.assertEqual(self.calibrate_json("--min-intervals", "10")["status"], "ok")

    def test_no_records(self):
        data = self.calibrate_json()
        self.assertEqual((data["status"], data["intervals"], data["records"]), ("insufficient_data", 0, 0))

    def test_since_filters_records(self):
        Synthetic(self.root).window(40).write()
        self.assertEqual(self.calibrate_json("--since", "2025-06-15")["intervals"], 40)
        self.assertEqual(self.calibrate_json("--since", "2025-06-16")["intervals"], 0)
        self.assertEqual(self.calibrate("--since", "6/16").returncode, 2)

    def test_text_output_shows_weights(self):
        Synthetic(self.root).window(40).write()
        result = self.calibrate()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("区間 40", result.stdout)
        self.assertIn("cache_read", result.stdout)
        self.assertIn("決定係数", result.stdout)

    def test_by_model_splits_only_with_enough_data(self):
        Synthetic(self.root).window(35, model="claude-opus-4-1").window(
            35, model="claude-sonnet-4-5", scale=0.2).window(5, model="claude-haiku-4-5", scale=0.05).write()
        data = self.calibrate_json()
        by_model = data["by_model"]
        self.assertEqual(sorted(by_model), ["haiku", "opus", "sonnet"])
        self.assertEqual((by_model["opus"]["status"], by_model["opus"]["intervals"]), ("ok", 35))
        self.assertEqual(by_model["sonnet"]["status"], "ok")
        self.assertEqual((by_model["haiku"]["status"], by_model["haiku"]["intervals"]), ("insufficient_data", 5))
        self.assertIsNone(by_model["haiku"]["weights"])
        self.assert_recovers(by_model["opus"]["weights"])
        self.assert_recovers(by_model["sonnet"]["weights"])
        ratio = by_model["sonnet"]["percent_per_mtok"]["output"] / by_model["opus"]["percent_per_mtok"]["output"]
        self.assertAlmostEqual(ratio, 0.2, delta=0.02)

    def test_duplicate_request_across_files_is_counted_once(self):
        synthetic = Synthetic(self.root).window(40)
        # 再開したセッションのように、同じ requestId の行が別ファイルにもある場合。
        copied = [line for line in synthetic.lines[synthetic.files[0]][:20]]
        synthetic.lines[self.root / "projects" / "-home-c" / "resumed.jsonl"] = copied
        synthetic.write()
        self.assert_recovers(self.calibrate_json()["weights"])


class IntervalTest(unittest.TestCase):
    @staticmethod
    def records(*items):
        return [{"ts": float(ts), "pct": pct, "reset": reset} for ts, pct, reset in items]

    def test_consecutive_records_in_same_window(self):
        records = self.records((0, 1, 100), (10, 2, 100), (20, 2, 130), (30, 1, 100), (40, 5, 9000), (50, 6, 9000))
        intervals, skipped = METRICS.build_intervals(records)
        # resets_at の 60 秒以内の揺れは同じ枠、減少と枠の切り替わりは区間にしない。
        self.assertEqual([(i["start"], i["end"], i["delta"]) for i in intervals],
                         [(0, 10, 1), (10, 20, 0), (40, 50, 1)])
        self.assertEqual(skipped, {"window_change": 1, "negative_delta": 1})

    def test_min_delta_merges_until_threshold(self):
        records = self.records((0, 1, 100), (10, 2, 100), (20, 3, 100), (30, 4, 100), (40, 5, 100),
                               (50, 6, 900), (60, 9, 900))
        intervals, _ = METRICS.build_intervals(records, min_delta=2)
        self.assertEqual([(i["start"], i["end"], i["delta"]) for i in intervals],
                         [(0, 20, 2), (20, 40, 2), (50, 60, 3)])

    def test_cli_rejects_negative_min_delta(self):
        with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
            METRICS.main(["calibrate", "--min-delta", "-1"])


class CalibrateWriteTest(CalibrateCase):
    def config(self):
        return self.root / "config" / "claude-token-metrics" / "weights.json"

    def test_does_not_write_by_default(self):
        Synthetic(self.root).window(40).write()
        self.calibrate_json()
        self.assertFalse(self.config().exists())

    def test_write_saves_weights_and_basis(self):
        Synthetic(self.root).window(40).write()
        self.config().parent.mkdir(parents=True)
        self.config().write_text(json.dumps({"weights": {"output": 9}, "memo": "keep"}))
        result = self.calibrate("--write")
        self.assertEqual(result.returncode, 0, result.stderr)
        saved = json.loads(self.config().read_text())
        self.assertEqual(saved["memo"], "keep")
        self.assertEqual(saved["weights"]["input"], 1)
        self.assert_recovers(saved["weights"])
        self.assertEqual(saved["calibration"]["intervals"], 40)
        self.assertIn("r2", saved["calibration"])
        weights, source = METRICS.load_weights(path=self.config())
        self.assertEqual(source, str(self.config()))
        self.assertEqual(weights, saved["weights"])

    def test_write_refuses_without_estimate(self):
        Synthetic(self.root).window(5).write()
        result = self.calibrate("--write")
        self.assertEqual(result.returncode, 1)
        self.assertIn("データ不足", result.stdout + result.stderr)
        self.assertFalse(self.config().exists())


class NnlsTest(unittest.TestCase):
    def test_exact_solution(self):
        columns = [[1, 0, 1, 2], [0, 1, 1, 1]]
        y = [2, 3, 5, 7]
        self.assertEqual([round(value, 9) for value in METRICS.nnls(columns, y)], [2, 3])

    def test_negative_coefficient_is_clamped_to_zero(self):
        # 制約なしの最小二乗では y = c1 - c2（2 列目が -1）になる。非負なら c2 = 0、c1 = 平均 2/3。
        columns = [[1, 1, 1], [1, 0, 0]]
        y = [0, 1, 1]
        solution = METRICS.nnls(columns, y)
        self.assertEqual(solution[1], 0)
        self.assertAlmostEqual(solution[0], 2 / 3)

    def test_all_zero_target(self):
        self.assertEqual(METRICS.nnls([[1, 2], [3, 4]], [0, 0]), [0, 0])


# ---- 無駄検出（waste） ------------------------------------------------------------

WASTE_CASES = ROOT / "tests" / "fixtures" / "claude-token-metrics" / "waste" / "cases.json"
WASTE_BASE = 1_763_082_000  # 2025-11-14T01:00:00Z


def waste_timestamp(seconds):
    return iso(WASTE_BASE + seconds, z=True)


def expand_events(events):
    """cases.json の events を transcript の行に展開する。"""
    lines, moment = [], -1
    for event in events:
        moment = event.get("t", moment + 1)
        common = {"isSidechain": bool(event.get("side")), "sessionId": SESSION, "version": VERSION,
                  "timestamp": waste_timestamp(moment)}
        if "user" in event:
            lines.append({"type": "user", **common, "message": {"role": "user", "content": event["user"]}})
        elif "req" in event:
            inp, cc, cr, out = event["u"]
            use = usage(inp, cc, cr, out, cc5=0 if event.get("h1") else cc, cc1=cc if event.get("h1") else 0)
            content = [tool_use(tool_id, name, tool_input) for tool_id, name, tool_input in event.get("tools", [])]
            lines.append({"type": "assistant", "requestId": event["req"], **common,
                          "message": {"id": f"msg_{event['req']}", "model": "m1", "role": "assistant",
                                      "content": content or [{"type": "text", "text": "ok"}], "usage": use}})
        elif "res" in event:
            if "lines" in event:
                start, end = event["lines"]
                text = "\n".join(f"{number}\t{event['fill'] * 20}" for number in range(start, end + 1))
            elif "fill" in event:
                text = event["fill"] * event["bytes"]
            else:
                text = event["text"]
            block = {"type": "tool_result", "tool_use_id": event["res"], "content": text}
            if event.get("err"):
                block["is_error"] = True
            lines.append({"type": "user", **common, "message": {"role": "user", "content": [block]}})
        elif event.get("compact"):
            lines.append({"type": "system", "subtype": "compact_boundary", **common, "content": "Conversation compacted"})
    return lines


def waste_options(overrides=None):
    config = json.loads(json.dumps(METRICS.DEFAULT_WASTE))
    config.update(overrides or {})
    return {"config": config, "source": "cli" if overrides else "default", "budget": None}


class WasteCasesTest(unittest.TestCase):
    """cases.json の各 fixture で、ルールごとの件数・トークン数が期待値と一致する。"""

    def test_cases(self):
        cases = json.loads(WASTE_CASES.read_text())["cases"]
        self.assertGreaterEqual(len(cases), 20)
        with tempfile.TemporaryDirectory() as directory:
            for case in cases:
                with self.subTest(case["name"]):
                    path = Path(directory) / case["name"] / f"{SESSION}.jsonl"
                    write_jsonl(path, expand_events(case["events"]))
                    waste = METRICS.session_waste(path, dict(METRICS.DEFAULT_WEIGHTS),
                                                  waste_options(case.get("config")))
                    self.assert_case(waste, case["expected"])

    def assert_case(self, waste, expected):
        for rule in METRICS.WASTE_RULES:
            count, tokens = expected["rules"].get(rule, [0, 0])
            self.assertEqual(waste["rules"][rule]["count"], count, rule)
            self.assertAlmostEqual(waste["rules"][rule]["tokens"], tokens, places=3, msg=rule)
        for cause in METRICS.CACHE_CAUSES:
            count, tokens = expected.get("causes", {}).get(cause, [0, 0])
            self.assertEqual(waste["cache_rewrite_by_cause"][cause]["count"], count, cause)
            self.assertAlmostEqual(waste["cache_rewrite_by_cause"][cause]["tokens"], tokens, places=3, msg=cause)
        if "streaks" in expected:
            self.assertEqual([[item["key"], item["count"]] for item in waste["hints"]["failure_streaks"]],
                             expected["streaks"])
        self.assertEqual(waste["hints"]["requests_after_budget"], expected.get("after_budget", 0))
        if "findings" in expected:
            actual = [[item["rule"], item["tool_use_id"] or item["request_index"], item["tokens"],
                       item["weighted_cost"], item["token_source"]] for item in waste["findings"]]
            self.assertEqual(len(actual), len(expected["findings"]))
            for got, want in zip(actual, expected["findings"]):
                self.assertEqual(got[:2] + got[4:], want[:2] + want[4:])
                self.assertAlmostEqual(got[2], want[2], places=3)
                self.assertAlmostEqual(got[3], want[3], places=3)
        total = sum(waste["rules"][rule]["weighted_cost"] for rule in METRICS.WASTE_RULES)
        self.assertAlmostEqual(waste["total"]["weighted_cost"], total, places=3)


class WasteHelpersTest(unittest.TestCase):
    def test_context_budget_default(self):
        # context_bloat の予算の既定値。CLAUDE_CTX_GUARD_TOKENS が無いとき（hc は Issue #105 から渡さない）に使う。
        self.assertEqual(METRICS.DEFAULT_WASTE["context_budget"], 200000)

    def test_overlap_uses_union_of_ranges(self):
        self.assertEqual(METRICS._overlap(1, 10, [(3, 5), (4, 8)]), 6)
        self.assertEqual(METRICS._overlap(1, 10, [(11, 20)]), 0)

    def test_read_range_counts_numbered_lines(self):
        data = "\n".join(f"{n}\tx" for n in range(5, 9)).encode() + b"\n\n<system-reminder>x</system-reminder>"
        self.assertEqual(METRICS._read_range({"offset": 5}, data), (5, 4))
        self.assertEqual(METRICS._read_range({}, "1→a\n2→b".encode()), (1, 2))

    def test_invalid_values_are_rejected(self):
        for key, value in (("oversized_bytes", -1), ("cache_miss_ratio", 0), ("failure_streak", 1),
                           ("exempt_keys", "Bash:git"), ("bytes_per_token", True), ("context_budget", 1.5)):
            with self.subTest(key), self.assertRaises(ValueError):
                METRICS._waste_value(key, value)


class WasteCliTest(FixtureCase):
    """session / waste / record の waste と設定の扱い。"""

    def setUp(self):
        super().setUp()
        case = next(case for case in json.loads(WASTE_CASES.read_text())["cases"]
                    if case["name"] == "precedence_failure_over_duplicate_and_oversized")
        self.waste_transcript = self.root / "projects" / "-home-w" / f"{SESSION}.jsonl"
        write_jsonl(self.waste_transcript, expand_events(case["events"]))
        self.waste_file = self.root / "config" / "claude-token-metrics" / "waste.json"

    def waste_json(self, *args):
        result = self.run_cli("waste", "--json", *args, str(self.waste_transcript))
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def write_config(self, path, overrides):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({"waste": overrides, "note": "読み飛ばす"}))

    def test_session_has_waste_and_same_result_twice(self):
        outputs = [self.run_cli("session", str(self.waste_transcript)) for _ in range(2)]
        for output in outputs:
            self.assertEqual(output.returncode, 0, output.stderr)
        first, second = (json.loads(output.stdout)["waste"] for output in outputs)
        self.assertEqual(first, second)
        self.assertEqual(first["schema"], "claude-token-metrics/waste/v1")
        self.assertEqual(first["config_source"], "default")
        self.assertEqual(first["rules"]["repeated_failure"]["count"], 1)
        self.assertEqual(first["rules"]["oversized_output"]["count"], 0)  # 既定の 20000 バイトは超えない
        data = json.loads(outputs[0].stdout)
        self.assertAlmostEqual(first["total"]["share"], first["total"]["weighted_cost"] / data["total"]["weighted_cost"],
                               places=5)
        self.assertEqual(self.waste_json(), first)

    def test_config_file_and_cli_change_result_and_hash(self):
        default = self.waste_json()
        self.write_config(self.waste_file, {"oversized_bytes": 300})
        from_file = self.waste_json()
        self.assertEqual(from_file["config_source"], "file")
        self.assertEqual(from_file["rules"]["oversized_output"]["count"], 1)
        self.assertNotEqual(from_file["config_hash"], default["config_hash"])
        cli_path = self.root / "cli.json"
        self.write_config(cli_path, {"oversized_bytes": 100000, "min_bytes": 100000})
        from_cli = self.waste_json("--waste-config", str(cli_path))
        self.assertEqual(from_cli["config_source"], "cli")
        self.assertEqual(from_cli["config"]["oversized_bytes"], 100000)
        self.assertEqual(from_cli["rules"]["oversized_output"]["count"], 0)
        self.assertNotIn(from_cli["config_hash"], (default["config_hash"], from_file["config_hash"]))

    def test_invalid_config_exits_2_and_unknown_key_warns(self):
        self.write_config(self.waste_file, {"oversized_bytes": "big"})
        self.assertEqual(self.run_cli("session", str(self.waste_transcript)).returncode, 2)
        self.assertEqual(self.run_cli("waste", str(self.waste_transcript)).returncode, 2)
        self.assertEqual(self.run_cli("waste", "--waste-config", str(self.root / "missing.json"),
                                      str(self.waste_transcript)).returncode, 2)
        self.write_config(self.waste_file, {"no_such_key": 1})
        result = self.run_cli("waste", str(self.waste_transcript))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("no_such_key", result.stderr)
        self.assertIn("repeated_failure", result.stdout)

    def test_record_uses_env_budget_and_defaults_on_invalid_config(self):
        self.write_config(self.waste_file, {"min_bytes": -1})
        env = dict(self.env, CLAUDE_CTX_GUARD_TOKENS="1200")
        payload = json.dumps({"session_id": SESSION, "transcript_path": str(self.waste_transcript)})
        result = subprocess.run([sys.executable, str(SCRIPT), "record", "--foreground"], input=payload,
                                capture_output=True, text=True, env=env, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("既定値で集計", result.stderr)
        record = json.loads((self.root / "data" / "claude-token-metrics" / "sessions.jsonl").read_text())
        waste = record["waste"]
        self.assertEqual(waste["config_source"], "default")
        self.assertEqual((waste["rules"]["context_bloat"]["budget"], waste["rules"]["context_bloat"]["budget_source"]),
                         (1200, "env"))
        # B は 1300 − 1200 = 100。C は 1600 − 1200 − 文脈に残る repeated_failure の 290 = 110
        self.assertEqual(waste["rules"]["context_bloat"]["count"], 2)
        self.assertAlmostEqual(waste["rules"]["context_bloat"]["tokens"], 210)
        self.assertEqual(waste["hints"]["requests_after_budget"], 1)



# ---- 委譲（delegation）・作り直し（restart）・over_delegation（#47） -----------------

DELEGATION_CASES = ROOT / "tests" / "fixtures" / "claude-token-metrics" / "delegation" / "cases.json"


def write_delegation_case(directory, case):
    """case の本体 events とサブエージェントのファイル・meta.json を書き、transcript の path を返す。"""
    path = Path(directory) / case["name"] / f"{SESSION}.jsonl"
    write_jsonl(path, expand_events(case["events"]))
    for name, sub in case.get("subagents", {}).items():
        folder = path.with_suffix("") / "subagents"
        write_jsonl(folder / f"{name}.jsonl", expand_events(sub["events"]))
        meta = sub["meta"]
        if meta is not None:
            (folder / f"{name}.meta.json").write_text(meta if isinstance(meta, str) else json.dumps(meta))
    return path


class DelegationCasesTest(unittest.TestCase):
    """cases.json の各 fixture で、delegation・restart・over_delegation が期待値と一致する。"""

    def test_cases(self):
        cases = json.loads(DELEGATION_CASES.read_text())["cases"]
        with tempfile.TemporaryDirectory() as directory:
            for case in cases:
                with self.subTest(case["name"]):
                    path = write_delegation_case(directory, case)
                    weights = dict(METRICS.DEFAULT_WEIGHTS)
                    options = waste_options(case.get("config"))
                    metrics = METRICS.session_metrics(path, weights, "default", options)
                    waste = METRICS.session_waste(path, weights, options)
                    self.assertEqual(waste["rules"], metrics["waste"]["rules"])
                    self.assert_case(metrics, case["expected"])

    def assert_case(self, metrics, expected):
        waste = metrics["waste"]
        if "delegation" in expected:
            self.assert_subset(metrics["delegation"], expected["delegation"])
        if "restart" in expected:
            self.assert_subset(metrics["restart"], expected["restart"])
        for rule in METRICS.WASTE_RULES:
            if rule == "over_delegation" or rule in expected["rules"]:
                count, tokens = expected["rules"].get(rule, [0, 0])
                self.assertEqual(waste["rules"][rule]["count"], count, rule)
                if tokens is not None:
                    self.assertAlmostEqual(waste["rules"][rule]["tokens"], tokens, places=3, msg=rule)
        if "over_delegation_cost" in expected:
            self.assertAlmostEqual(waste["rules"]["over_delegation"]["weighted_cost"],
                                   expected["over_delegation_cost"], places=3)
        for kind, count in expected.get("kinds", {}).items():
            self.assertEqual(waste["rules"]["over_delegation"]["by_kind"][kind]["count"], count, kind)
        for tool_id, first in expected.get("duplicate_of", {}).items():
            agent = next(item for item in metrics["delegation"]["agents"] if item["tool_use_id"] == tool_id)
            self.assertEqual(agent["duplicate_of"], first, tool_id)
        if "under_delegation" in expected:
            self.assertEqual(waste["hints"]["under_delegation"], expected["under_delegation"])
        total = sum(waste["rules"][rule]["weighted_cost"] for rule in METRICS.WASTE_RULES)
        self.assertAlmostEqual(waste["total"]["weighted_cost"], total, places=3)

    def assert_subset(self, actual, expected):
        for key, want in expected.items():
            got = actual[key]
            if key == "agents":
                self.assertEqual(len(got), len(want))
                for item, sub in zip(got, want):
                    self.assert_subset(item, sub)
            elif isinstance(want, float):
                self.assertAlmostEqual(got, want, places=4, msg=key)
            else:
                self.assertEqual(got, want, key)


class DelegationConfigTest(FixtureCase):
    def test_new_config_keys_are_validated_and_listed(self):
        for key, value in (("trivial_requests", -1), ("resume_window", 0), ("resume_markers", "x"),
                           ("exempt_agent_types", [1]), ("startup_cap", True)):
            with self.subTest(key), self.assertRaises(ValueError):
                METRICS._waste_value(key, value)
        self.assertEqual(METRICS.DEFAULT_WASTE["exempt_keys"], ["Edit", "MultiEdit", "NotebookEdit", "Write"])

    def test_session_cli_has_delegation_and_restart(self):
        result = self.run_cli("session", str(self.transcript))
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)
        self.assertEqual(data["delegation"]["unlinked"], 1)  # agent-a1.jsonl に meta.json がない
        self.assertEqual(data["restart"]["kind"], "fresh")
        self.assertIn("over_delegation", data["waste"]["rules"])

    def test_first_turn_end_context(self):
        """restart の first_turn_end_context は、2 回目の人の発言の前の最後のリクエストの文脈（#80）。"""
        human = lambda text, minute: {"type": "user", "sessionId": SESSION, "version": VERSION,
                                      "timestamp": f"2026-11-14T01:{minute:02d}:00.000Z",
                                      "message": {"role": "user", "content": text}}
        path = self.root / "projects" / "-home-y" / "turns.jsonl"
        write_jsonl(path, [
            human("監督を開始してください。", 0),
            assistant("r1", "m1", usage(1, 50000, 0, 5), [tool_use("t1", "Bash", {"command": "ls"})], minute=1),
            tool_result("t1", "a", minute=1),
            assistant("r2", "m1", usage(1, 8000, 50000, 5), [{"type": "text", "text": "済み"}], minute=2),
            human("次", 3),
            assistant("r3", "m1", usage(1, 100, 58000, 5), [{"type": "text", "text": "はい"}], minute=4),
        ])
        result = self.run_cli("session", str(path))
        self.assertEqual(result.returncode, 0, result.stderr)
        restart = json.loads(result.stdout)["restart"]
        self.assertEqual((restart["first_turn_requests"], restart["first_context"], restart["first_turn_end_context"]),
                         (2, 50001, 58001))


# ---- タスク単位の記録（#48） ------------------------------------------------

PATTERN = METRICS.DEFAULT_WASTE["task_branch_pattern"]


def task_record(session_id, branch, *, cost, started, repo="dotfiles", role="worker", restart=None,
                waste_cost=None, config_hash="aaa", subagent_cost=0, cwd="/w", models=("m1",)):
    record = {"session_id": session_id, "started_at": started, "cwd": cwd,
              "git": {"repo": repo, "branch": branch}, "hc": {"terminal": "t1", "role": role},
              "total": {"requests": 10, "weighted_cost": cost},
              "main": {"L1": {"context": {"max": int(cost / 10)}}, "by_model": {model: {} for model in models}},
              "subagents": {"L0": {"weighted_cost": subagent_cost}, "by_model": {}}}
    if restart is not None:
        record["restart"] = restart
    if waste_cost is not None:
        record["waste"] = {"config_hash": config_hash, "total": {"weighted_cost": waste_cost},
                           "rules": {"reread_file": {"weighted_cost": waste_cost * 0.75},
                                     "cache_rewrite": {"weighted_cost": waste_cost * 0.25},
                                     "oversized_output": {"weighted_cost": 0}}}
    return record


def transcript_lines(session_id, branch, cwd, first="始めて"):
    meta = {"sessionId": session_id, "version": VERSION, "gitBranch": branch, "cwd": cwd}
    return [{"type": "user", **meta, "timestamp": "2026-11-14T01:00:00.000Z",
             "message": {"role": "user", "content": first}},
            {**assistant("req_1", "m1", usage(10, 100, 0, 5), [{"type": "text", "text": "了解"}]), **meta}]


class TaskKeyTest(unittest.TestCase):
    def test_rules(self):
        cases = [
            ({"git": {"repo": "dotfiles", "branch": "feature/issue-12-x"}}, "dotfiles#12"),
            ({"git": {"repo": "mlbot-dev", "branch": "epic-201-summary"}}, "mlbot-dev#201"),
            ({"git": {"repo": "mlbot-dev", "branch": "docs/epic-201-summary"}}, "mlbot-dev#201"),
            ({"git": {"repo": "dotfiles", "branch": "fix/no-issue-y"}}, "dotfiles:fix/no-issue-y"),
            ({"git": {"repo": "dotfiles", "branch": "main"}, "cwd": "/x"}, "cwd:/x"),
            ({"git": {"repo": "dotfiles", "branch": "master"}, "cwd": "/x"}, "cwd:/x"),
            ({"git": {"repo": "dotfiles", "branch": "feature/issue-12-x"}, "hc": {"role": "supervisor"}},
             "supervisor"),
            ({"git": {"repo": None, "branch": None}, "cwd": "/x"}, "cwd:/x"),
            ({"cwd": "/x"}, "cwd:/x"),  # git の無い古い記録
            ({"git": {"repo": None, "branch": "feature/issue-7-y"}}, "?#7"),
            ({"git": {"repo": "dotfiles", "branch": "tissue-3"}}, "dotfiles:tissue-3"),
        ]
        for record, expected in cases:
            with self.subTest(record=record):
                self.assertEqual(METRICS.task_key(record, PATTERN), expected)

    def test_non_numeric_group_and_broken_fields_do_not_crash(self):
        record = {"git": {"repo": "r", "branch": "feature/issue-abc"}, "cwd": "/x"}
        self.assertEqual(METRICS.task_key(record, r"(issue-\w+)"), "r:feature/issue-abc")
        self.assertEqual(METRICS.task_key({"git": {"repo": "r", "branch": "epic"}}, r"issue-(\d+)|epic"), "r:epic")
        self.assertEqual(METRICS.task_key({"hc": "x", "git": "y", "cwd": "/x"}, PATTERN), "cwd:/x")

    def test_pattern_is_validated(self):
        for value in ("issue-\\d+", "(", 3):
            with self.subTest(value=value), self.assertRaises(ValueError):
                METRICS._waste_value("task_branch_pattern", value)
        self.assertEqual(METRICS._waste_value("task_branch_pattern", "gh-(\\d+)"), "gh-(\\d+)")
        record = {"git": {"repo": "r", "branch": "feature/gh-5"}}
        self.assertEqual(METRICS.task_key(record, "gh-(\\d+)"), "r#5")

    def test_cwd_fallback(self):
        """repo・branch の無い古い記録は cwd（<repo>-worktrees/<branch の / を - にした名前>）から読む（#53）。"""
        cases = [
            ({"cwd": "/home/u/mlbot-dev-worktrees/feature-issue-243-mde"}, "mlbot-dev#243"),
            ({"git": {"repo": None, "branch": None}, "cwd": "/home/u/dotfiles-worktrees/epic-9-x"}, "dotfiles#9"),
            ({"git": {"repo": "given", "branch": None}, "cwd": "/home/u/dotfiles-worktrees/issue-4"}, "given#4"),
            ({"cwd": "/home/u/dotfiles-worktrees/fix-tissue-3"}, "cwd:/home/u/dotfiles-worktrees/fix-tissue-3"),
            ({"cwd": "/home/u/work/feature-issue-5-x"}, "?#5"),  # 親が -worktrees でなければ repo は ?
            # repo は cwd から、番号はブランチから
            ({"git": {"repo": None, "branch": "feature/issue-7-y"}, "cwd": "/h/dotfiles-worktrees/feature-issue-7-y"},
             "dotfiles#7"),
            # ブランチがあれば cwd の番号は使わない
            ({"git": {"repo": "r", "branch": "fix/z"}, "cwd": "/h/r-worktrees/feature-issue-8"}, "r:fix/z"),
            ({"cwd": "/h/r-worktrees/feature-issue-8", "hc": {"role": "supervisor"}}, "supervisor"),
            ({"cwd": "/"}, "cwd:/"),
            ({"cwd": None}, "cwd:None"),
        ]
        for record, expected in cases:
            with self.subTest(record=record):
                self.assertEqual(METRICS.task_key(record, PATTERN), expected)
        record = {"cwd": "/h/r-worktrees/gh-12"}
        self.assertEqual(METRICS.task_key(record, PATTERN, r"gh-(\d+)"), "r#12")
        self.assertEqual(METRICS.task_key(record, PATTERN), "cwd:/h/r-worktrees/gh-12")

    def test_cwd_pattern_is_validated(self):
        for value in ("issue-\\d+", "(", 3):
            with self.subTest(value=value), self.assertRaises(ValueError):
                METRICS._waste_value("task_cwd_pattern", value)
        self.assertEqual(METRICS.DEFAULT_WASTE["task_cwd_pattern"], r"(?:^|-)(?:issue|epic)-(\d+)")


class TaskRecordTest(FixtureCase):
    def sessions_file(self):
        return self.root / "data" / "claude-token-metrics" / "sessions.jsonl"

    def git(self, *args):
        # pre-commit hook から実行されると GIT_DIR・GIT_INDEX_FILE などが入っているので、外して一時リポジトリだけを触る
        env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        subprocess.run(["git", *args], check=True, capture_output=True,
                       env=dict(env, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_SYSTEM="/dev/null"))

    def record(self, cwd, **env):
        hook = json.dumps({"session_id": SESSION, "transcript_path": str(self.transcript), "cwd": cwd,
                           "reason": "other"})
        environment = {key: value for key, value in self.env.items()
                       if key not in ("HC_TERMINAL_ID", "HC_CLAUDE_ROLE", "CLAUDE_CTX_GUARD_TOKENS")}
        result = subprocess.run([sys.executable, str(SCRIPT), "record", "--foreground"], input=hook, text=True,
                                capture_output=True, env={**environment, **env}, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(self.sessions_file().read_text().splitlines()[-1])

    def test_record_adds_git_hc_and_budget(self):
        repo, worktree = self.root / "myrepo", self.root / "wt" / "feature-issue-9-x"
        self.git("init", "-q", "-b", "main", str(repo))
        self.git("-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com",
                 "commit", "-q", "--allow-empty", "-m", "init")
        self.git("-C", str(repo), "worktree", "add", "-q", "-b", "feature/issue-9-x", str(worktree))
        fake_hc = self.root / "fake-hc"
        fake_hc.write_text('#!/bin/sh\n[ "$1 $2 $3" = "get t7 --json" ] || exit 1\n'
                           'echo \'{"name":"w","labels":{"role":"worker","model":"opus","effort":"high",'
                           '"route":"Full","handoffs":1}}\'\n')
        fake_hc.chmod(0o755)
        record = self.record(str(worktree), HC_TERMINAL_ID="t7", HC_CLAUDE_ROLE="worker",
                             CLAUDE_CTX_GUARD_TOKENS="180000", CLAUDE_TOKEN_METRICS_HC=str(fake_hc))
        self.assertEqual(record["git"], {"repo": "myrepo", "branch": "feature/issue-9-x", "branch_source": "git"})
        self.assertEqual(record["hc"], {"terminal": "t7", "role": "worker",
                                        "labels": {"role": "worker", "model": "opus", "effort": "high",
                                                   "route": "Full", "handoffs": "1"}})
        self.assertEqual(record["ctx_budget"], 180000)
        self.assertEqual(record["waste"]["rules"]["context_bloat"]["budget"], 180000)
        self.assertEqual(METRICS.task_key(record, PATTERN), "myrepo#9")

    def test_record_without_git_falls_back_to_transcript(self):
        write_jsonl(self.transcript, transcript_lines(SESSION, "feature/issue-5-y", "/gone")
                    + transcript_lines(SESSION, "HEAD", "/gone")[:1])
        record = self.record(str(self.root / "missing"))
        self.assertEqual(record["git"], {"repo": None, "branch": "feature/issue-5-y", "branch_source": "transcript"})
        self.assertEqual(record["hc"], {"terminal": None, "role": None, "labels": None})
        self.assertIsNone(record["ctx_budget"])
        self.assertEqual(METRICS.task_key(record, PATTERN), "?#5")

    def test_record_survives_hc_failure(self):
        for command in ("/nonexistent/hc", "/bin/false"):
            with self.subTest(command=command):
                record = self.record(str(self.root), HC_TERMINAL_ID="t7", HC_CLAUDE_ROLE="worker",
                                     CLAUDE_TOKEN_METRICS_HC=command)
                self.assertEqual(record["hc"], {"terminal": "t7", "role": "worker", "labels": None})

    def write_records(self, records):
        self.sessions_file().parent.mkdir(parents=True, exist_ok=True)
        self.sessions_file().write_text("".join(json.dumps(record) + "\n" for record in records))

    def test_report_by_task(self):
        branch = "feature/issue-48-task-records"
        self.write_records([
            task_record("s1", branch, cost=1000.0, started="2026-11-22T01:00:00Z",
                        restart={"kind": "fresh", "startup_cost": 50.0}, waste_cost=100.0, subagent_cost=200),
            task_record("s2", branch, cost=600.0, started="2026-11-22T02:00:00Z",
                        restart={"kind": "resume_worker", "startup_cost": 80.0}, waste_cost=60.0,
                        config_hash="bbb", models=("m2",)),
            task_record("s3", "feature/issue-50-z", cost=300.0, started="2026-11-22T03:00:00Z"),
            task_record("s4", "main", cost=10.0, started="2026-11-22T04:00:00Z", role="supervisor"),
            task_record("s0", "feature/issue-50-z", cost=1.0, started="2026-11-20T00:00:00Z"),
        ])
        result = self.run_cli("report", "--by", "task", "--since", "2026-11-21", "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = {row["task"]: row for row in json.loads(result.stdout)}
        self.assertEqual(list(rows), ["dotfiles#48", "dotfiles#50", "supervisor"])
        task = rows["dotfiles#48"]
        self.assertEqual((task["sessions"], task["resumed"], task["requests"]), (2, 1, 20))
        self.assertEqual(task["weighted_cost"], 1600.0)
        self.assertAlmostEqual(task["restart_ratio"], 80 / 1600)
        self.assertAlmostEqual(task["subagent_cost_share"], 200 / 1600)
        self.assertAlmostEqual(task["waste_share"], 160 / 1600)
        self.assertEqual(task["waste_top"], ["reread_file", "cache_rewrite"])
        self.assertEqual((task["context_max"], task["models"]), (100, ["m1", "m2"]))
        self.assertEqual((task["config_hashes"], task["sessions_without_waste"]), (["aaa", "bbb"], 0))
        other = rows["dotfiles#50"]
        self.assertEqual((other["sessions"], other["resumed"], other["restart_ratio"]), (1, None, None))
        self.assertEqual((other["waste_share"], other["waste_top"], other["sessions_without_waste"]), (None, [], 1))

        table = self.run_cli("report", "--by", "task", "--since", "2026-11-21")
        self.assertEqual(table.returncode, 0, table.stderr)
        lines = {line.split()[0]: line.split() for line in table.stdout.splitlines()}
        self.assertIn("10.0%*", lines["dotfiles#48"])  # config_hash が 2 つ
        self.assertEqual(lines["dotfiles#50"][2], "-")  # resumed（restart の無い記録）
        self.assertEqual(lines["dotfiles#50"][7], "-")  # waste
        self.assertIn("config_hash", table.stderr)

    def test_report_by_task_recomputes_cost_and_states_share_denominators(self):
        branch = "feature/issue-70-shares"
        tokened = task_record("r1", branch, cost=1000.0, started="2026-11-22T01:00:00Z",
                              restart={"kind": "fresh", "startup_cost": 50.0})
        tokened["total"]["tokens"] = {"input": 100, "output": 20}
        tokened["subagents"]["L0"]["tokens"] = {"output": 10}
        self.write_records([
            tokened,
            task_record("r2", branch, cost=600.0, started="2026-11-22T02:00:00Z",
                        restart={"kind": "resume_worker", "startup_cost": 80.0}, waste_cost=60.0, subagent_cost=30),
            task_record("r3", branch, cost=400.0, started="2026-11-22T03:00:00Z"),
        ])
        row = json.loads(self.run_cli("report", "--by", "task", "--json").stdout)[0]
        # r1 はトークン数から既定の重みで 100 + 20 * 5、r2・r3 は記録の値のまま
        self.assertEqual((row["weighted_cost"], row["recomputed"], row["sessions"]), (1200.0, 1, 3))
        self.assertAlmostEqual(row["subagent_cost_share"], (10 * 5 + 30) / 1200, places=6)
        # restart・waste は欄のある記録だけで割る（記録の時の重み）
        self.assertAlmostEqual(row["restart_ratio"], 80 / (1000 + 600), places=6)
        self.assertAlmostEqual(row["waste_share"], 60 / 600, places=6)
        self.assertEqual((row["sessions_without_restart"], row["sessions_without_waste"]), (1, 2))

        heavy = json.loads(self.run_cli("report", "--by", "task", "--weights", "output=10", "--json").stdout)[0]
        self.assertEqual(heavy["weighted_cost"], 100 + 20 * 10 + 600 + 400)
        self.assertAlmostEqual(heavy["subagent_cost_share"], (10 * 10 + 30) / 1300, places=6)
        self.assertAlmostEqual(heavy["restart_ratio"], 80 / 1600, places=6)  # 重みを変えても変わらない

        table = self.run_cli("report", "--by", "task")
        self.assertEqual(table.returncode, 0, table.stderr)
        header = table.stdout.splitlines()[0].split()
        self.assertEqual(header[header.index("no_waste") + 1], "no_restart")
        line = table.stdout.splitlines()[1].split()
        self.assertEqual((line[header.index("no_waste")], line[header.index("no_restart")]), ("2", "1"))

    def test_rescan_only_recent_and_inherits_hc(self):
        projects = self.root / "rescan-projects"
        recent, old = projects / "-p" / "new-session.jsonl", projects / "-p" / "old-session.jsonl"
        write_jsonl(recent, transcript_lines("new-session", "feature/issue-12-x", str(self.root / "gone")))
        write_jsonl(old, transcript_lines("old-session", "feature/issue-13-x", str(self.root / "gone")))
        os.utime(old, (1_700_000_000, 1_700_000_000))  # 2023-11
        self.write_records([{"session_id": "new-session", "reason": "clear", "cwd": "/orig",
                             "git": {"repo": "dotfiles", "branch": "x"},
                             "hc": {"terminal": "t9", "role": "worker"}, "ctx_budget": 1000}])
        result = self.run_cli("rescan", "--since", "2026-01-01", "--projects", str(projects))
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = [json.loads(line) for line in self.sessions_file().read_text().splitlines()]
        self.assertEqual([line["session_id"] for line in lines], ["new-session", "new-session"])
        record = lines[-1]
        self.assertEqual(record["hc"], {"terminal": "t9", "role": "worker"})
        self.assertEqual((record["ctx_budget"], record["reason"], record["cwd"]), (1000, "clear", "/orig"))
        self.assertEqual(record["waste"]["rules"]["context_bloat"]["budget"], 1000)
        self.assertEqual(record["git"], {"repo": "dotfiles", "branch": "feature/issue-12-x",
                                         "branch_source": "transcript"})
        self.assertTrue(record["rescanned"])
        rows = json.loads(self.run_cli("report", "--by", "task", "--json").stdout)
        self.assertEqual([(row["task"], row["sessions"]) for row in rows], [("dotfiles#12", 1)])
        self.assertEqual(self.run_cli("rescan", "--projects", str(projects)).returncode, 2)  # --since は必須


# ---- 過去の記録の役割・作り直しの判定（#53） ------------------------------------

def delegation_case(name):
    return next(case for case in json.loads(DELEGATION_CASES.read_text())["cases"] if case["name"] == name)


def supervisor_read_events(first):
    """最初の 5 リクエストの中で監督役の引き継ぎを読む transcript（resume_supervisor の fixture の最初の発言を差し替える）。"""
    events = json.loads(json.dumps(delegation_case("restart_resume_supervisor")["events"]))
    events[0]["user"] = first
    return expand_events(events)


class RoleHintTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)

    def tearDown(self):
        self.directory.cleanup()

    def metrics(self, folder, first, **kwargs):
        path = self.root / folder / f"{SESSION}.jsonl"
        write_jsonl(path, supervisor_read_events(first))
        return METRICS._session_metrics(path, dict(METRICS.DEFAULT_WEIGHTS), "default", waste_options(), **kwargs)[0]

    def test_supervisor_project_dir_follows_hc_supervisor(self):
        with unittest.mock.patch.dict(os.environ, {"XDG_DATA_HOME": "/home/u/.local/share"}):
            self.assertEqual(METRICS.supervisor_project_dir(), "-home-u--local-share-hc-supervisor")
        with unittest.mock.patch.dict(os.environ, {"XDG_DATA_HOME": "/d"}):
            self.assertEqual(METRICS.supervisor_project_dir(), "-d-hc-supervisor")

    def test_role_hint(self):
        with unittest.mock.patch.dict(os.environ, {"XDG_DATA_HOME": "/home/u/.local/share"}):
            cases = [
                ("-home-u--local-share-hc-supervisor", "起動", "supervisor"),
                ("-home-u--local-share-hc-supervisor", "【再開】h.md", "supervisor"),  # フォルダが優先
                ("-x-home-u--local-share-hc-supervisor", "起動", None),  # 末尾だけの一致は監督役にしない
                ("-home-u-dotfiles", "あなたはワーカーの役割です", "worker"),
                ("-home-u-dotfiles", "<hc from=\"s\">依頼</hc>\n  【再開】/x/h.md", "worker"),
                ("-home-u-dotfiles", "説明: 【再開】の印", None),  # 行の頭でなければ印とみなさない
                ("-home-u-dotfiles", "起動", None),
            ]
            for index, (folder, first, expected) in enumerate(cases):
                with self.subTest(folder=folder, first=first):
                    self.assertEqual(self.metrics(f"{index}/{folder}", first)["role_hint"], expected)

    def test_worker_role_never_resume_supervisor(self):
        cases = [
            ({}, "起動", "resume_supervisor"),
            ({"role": "supervisor"}, "起動", "resume_supervisor"),
            ({"role": "worker"}, "起動", "fresh"),
            # role が空なら rescan は role_hint を使う。record（hint_fallback なし）は使わない
            ({"hint_fallback": True}, "ワーカーの役割", "fresh"),
            ({}, "ワーカーの役割", "resume_supervisor"),
            ({"role": "supervisor", "hint_fallback": True}, "ワーカーの役割", "resume_supervisor"),
        ]
        for index, (kwargs, first, expected) in enumerate(cases):
            with self.subTest(kwargs=kwargs, first=first):
                self.assertEqual(self.metrics(f"{index}/-p", first, **kwargs)["restart"]["kind"], expected)


class BaselineCliTest(FixtureCase):
    def sessions_file(self):
        return self.root / "data" / "claude-token-metrics" / "sessions.jsonl"

    def test_record_uses_env_role_for_restart(self):
        write_jsonl(self.transcript, supervisor_read_events("起動"))
        hook = json.dumps({"session_id": SESSION, "transcript_path": str(self.transcript), "cwd": str(self.root)})
        environment = {key: value for key, value in self.env.items() if key not in ("HC_TERMINAL_ID", "HC_CLAUDE_ROLE")}
        kinds = []
        for role in ("worker", "supervisor"):
            result = subprocess.run([sys.executable, str(SCRIPT), "record", "--foreground"], input=hook, text=True,
                                    capture_output=True, env={**environment, "HC_CLAUDE_ROLE": role}, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr)
            record = json.loads(self.sessions_file().read_text().splitlines()[-1])
            kinds.append(record["restart"]["kind"])
            self.assertNotIn("role_source", record["hc"])
            self.assertIsNone(record["role_hint"])
        self.assertEqual(kinds, ["fresh", "resume_supervisor"])

    def test_rescan_dir_filter_sessions_copy_and_role_fill(self):
        projects = self.root / "rescan-projects"
        supervisor_dir = projects / METRICS.re.sub(r"[/.]", "-", str(self.root / "data" / "hc-supervisor"))
        worktree = "/h/dotfiles-worktrees/feature-issue-21-x"
        write_jsonl(supervisor_dir / "sup.jsonl", transcript_lines("sup", "main", "/s"))
        write_jsonl(projects / "-h-dotfiles-worktrees-feature-issue-21-x" / "w1.jsonl",
                    [{**line, "gitBranch": None} for line in transcript_lines("w1", None, worktree, first="ワーカーの役割")])
        write_jsonl(projects / "-h-dotfiles-worktrees-feature-issue-22-y" / f"{SESSION}.jsonl",
                    supervisor_read_events("起動"))  # 前の記録で worker → resume_supervisor にしない
        write_jsonl(projects / "-h-other" / "o.jsonl", transcript_lines("o", "feature/issue-99-z", "/o"))
        copy = self.root / "copy" / "sessions.jsonl"
        previous = [{"session_id": "sup", "hc": {"terminal": "t1", "role": None, "labels": None}},
                    {"session_id": SESSION, "cwd": "/h/dotfiles-worktrees/feature-issue-22-y",
                     "hc": {"terminal": "t2", "role": "worker", "labels": None}}]
        write_jsonl(copy, previous)
        result = self.run_cli("rescan", "--since", "2026-01-01", "--projects", str(projects),
                              "--dir", "hc-supervisor", "--dir", "dotfiles-worktrees", "--sessions", str(copy))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.sessions_file().exists())  # 既定の記録には書かない
        lines = [json.loads(line) for line in copy.read_text().splitlines()]
        added = {line["session_id"]: line for line in lines[len(previous):]}
        self.assertEqual(sorted(added), sorted(["sup", "w1", SESSION]))  # -h-other は読まない
        self.assertEqual(added["sup"]["hc"], {"terminal": "t1", "role": "supervisor", "labels": None,
                                              "role_source": "transcript"})
        self.assertEqual(added["w1"]["hc"], {"terminal": None, "role": "worker", "labels": None,
                                             "role_source": "transcript"})
        self.assertEqual(added[SESSION]["hc"], {"terminal": "t2", "role": "worker", "labels": None})
        self.assertEqual(added[SESSION]["restart"]["kind"], "fresh")
        report = self.run_cli("report", "--by", "task", "--json", "--sessions", str(copy))
        self.assertEqual(report.returncode, 0, report.stderr)
        tasks = sorted(row["task"] for row in json.loads(report.stdout))
        self.assertEqual(tasks, ["dotfiles#21", "dotfiles#22", "supervisor"])
        empty = self.run_cli("report", "--json")
        self.assertEqual((empty.returncode, json.loads(empty.stdout)), (0, []))


# ---- effort（#53） ------------------------------------------------------------

def api_request(effort, minute=0):
    params = {"model": "m1", "max_tokens": 1}
    if effort is not None:
        params["output_config"] = {"effort": effort}
    return {"type": "api-request", "sessionId": SESSION, "version": VERSION, "id": f"api-{minute}",
            "timestamp": f"2026-11-14T01:{minute:02d}:00.000Z", "params": params}


def with_effort(line, effort):
    return {**line, "effort": effort}


class EffortSessionTest(FixtureCase):
    def session(self, main, sub=None):
        write_jsonl(self.transcript, main)
        write_jsonl(self.transcript.with_suffix("") / "subagents" / "agent-a1.jsonl", sub or [])
        result = self.run_cli("session", str(self.transcript))
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def test_assistant_line_effort_counts_match(self):
        # 1 リクエストが 2 行に分かれても 1 件。api-request 行の数（2）と一致する。
        lines = [api_request("high", 1),
                 with_effort(assistant("req_A", "m1", usage(10, 0, 0, 50, thinking=30), [], minute=1), "high"),
                 with_effort(assistant("req_A", "m1", usage(10, 0, 0, 50, thinking=30), [], minute=1), "high"),
                 api_request("high", 2),
                 with_effort(assistant("req_B", "m1", usage(5, 0, 100, 10), [], minute=2), "high")]
        data = self.session(lines)
        self.assertEqual(sum(1 for line in lines if line["type"] == "api-request"),
                         data["main"]["by_effort"]["high"]["requests"])
        self.assertEqual(list(data["main"]["by_effort"]), ["high"])
        high = data["main"]["by_effort"]["high"]
        self.assertEqual((high["tokens"]["output"], high["tokens"]["thinking"]), (60, 30))
        self.assertAlmostEqual(high["weighted_cost"], data["main"]["L0"]["weighted_cost"])
        self.assertEqual(data["effort"], {"value": "high", "counts": {"high": 2}, "missing": 0})

    def test_api_request_is_the_fallback(self):
        data = self.session([api_request("xhigh", 1), assistant("req_A", "m1", usage(1, 0, 0, 1), [], minute=1),
                             api_request("max", 2), assistant("req_B", "m1", usage(1, 0, 0, 1), [], minute=2),
                             api_request("max", 3), assistant("req_C", "m1", usage(1, 0, 0, 1), [], minute=3)])
        self.assertEqual({key: value["requests"] for key, value in data["main"]["by_effort"].items()},
                         {"max": 2, "xhigh": 1})
        self.assertEqual(data["effort"]["value"], "max")

    def test_no_effort_is_empty_and_null(self):
        data = self.session(main_lines(), subagent_lines())  # effort の無い transcript（古い版）
        for scope in ("main", "sidechain", "subagents"):
            self.assertEqual(data[scope]["by_effort"], {})
        self.assertEqual(data["effort"], {"value": None, "counts": {}, "missing": 6})

    def test_mixed_values_take_the_most_common_main_value(self):
        main = [with_effort(assistant("req_A", "m1", usage(1, 0, 0, 1), [], minute=1), "medium"),
                with_effort(assistant("req_B", "m1", usage(1, 0, 0, 1), [], minute=2), "high"),
                with_effort(assistant("req_C", "m1", usage(1, 0, 0, 1), [], minute=3), "high"),
                assistant("req_D", "m1", usage(1, 0, 0, 1), [], minute=4)]
        sub = [with_effort(assistant(f"req_X{n}", "m1", usage(1, 0, 0, 1), [], minute=4), "medium")
               for n in range(3)]
        data = self.session(main, sub)
        self.assertEqual(data["effort"], {"value": "high", "counts": {"high": 2, "medium": 4}, "missing": 1})
        self.assertEqual(data["subagents"]["by_effort"]["medium"]["requests"], 3)


def effort_record(session_id, branch, *, effort, cost_tokens, started, role="worker", labels=None,
                  models=("m1",), restart=None):
    record = task_record(session_id, branch, cost=cost_tokens, started=started, role=role, models=models,
                         restart=restart)
    record["total"]["tokens"] = {"input": cost_tokens, "cache_creation_5m": 0, "cache_creation_1h": 0,
                                 "cache_creation": 0, "cache_read": 1000, "output": 10, "thinking": 4}
    record["hc"]["labels"] = labels
    if effort is not None:
        record["effort"] = {"value": effort, "counts": {effort: 10}, "missing": 0}
    return record


class EffortReportTest(FixtureCase):
    sessions_file = TaskRecordTest.sessions_file
    write_records = TaskRecordTest.write_records

    def setUp(self):
        super().setUp()
        full = {"route": "Full", "model": "opus"}
        self.write_records([
            effort_record("a1", "feature/issue-60-a", effort="medium", cost_tokens=100, started="2026-12-06T01:00:00Z",
                          labels=full),
            effort_record("a2", "feature/issue-60-a", effort="medium", cost_tokens=50, started="2026-12-06T02:00:00Z",
                          labels=full, restart={"kind": "resume_worker", "startup_cost": 1}),
            effort_record("b1", "feature/issue-61-b", effort="high", cost_tokens=300, started="2026-12-06T03:00:00Z",
                          labels={**full, "effort": "high"}),
            effort_record("c1", "feature/issue-62-c", effort="high", cost_tokens=500, started="2026-12-06T04:00:00Z",
                          labels={**full, "effort": "high"}),
            effort_record("d1", "feature/issue-63-d", effort="medium", cost_tokens=10, started="2026-12-06T05:00:00Z",
                          labels=full),
            effort_record("d2", "feature/issue-63-d", effort="high", cost_tokens=10, started="2026-12-06T06:00:00Z",
                          labels=full),
            # 同じ Issue を手で開いたセッション（role が無い）は数に出すだけで、ワーカーに混ぜない
            effort_record("m1", "feature/issue-61-b", effort="xhigh", cost_tokens=9999, started="2026-12-06T07:00:00Z",
                          role=None),
            effort_record("s1", "main", effort="high", cost_tokens=1, started="2026-12-06T08:00:00Z", role="supervisor"),
            # effort の無い古い記録
            effort_record("o1", "feature/issue-64-e", effort=None, cost_tokens=7, started="2026-12-06T09:00:00Z"),
            effort_record("z1", "fix/no-issue", effort="high", cost_tokens=1, started="2026-12-06T10:00:00Z"),
            effort_record("x1", "feature/issue-60-a", effort="medium", cost_tokens=1, started="2026-12-01T00:00:00Z"),
        ])

    def test_task_report_has_effort_column_and_json(self):
        rows = {row["task"]: row for row in json.loads(self.run_cli("report", "--by", "task", "--json").stdout)}
        self.assertEqual((rows["dotfiles#60"]["effort"], rows["dotfiles#60"]["efforts"]), ("medium", {"medium": 3}))
        self.assertEqual(rows["dotfiles#63"]["effort"], "high,medium")
        self.assertEqual((rows["dotfiles#64"]["effort"], rows["dotfiles#64"]["efforts"]), (None, {}))
        self.assertEqual((rows["dotfiles#61"]["output"], rows["dotfiles#61"]["thinking"]), (20, 8))
        self.assertEqual(rows["dotfiles#61"]["labels"], {"route": ["Full"], "model": ["opus"], "effort": ["high"]})
        table = self.run_cli("report", "--by", "task")
        self.assertEqual(table.returncode, 0, table.stderr)
        header = table.stdout.splitlines()[0].split()
        lines = {line.split()[0]: line.split() for line in table.stdout.splitlines()}
        self.assertEqual(lines["dotfiles#61"][header.index("effort")], "high,xhigh")
        self.assertEqual(lines["dotfiles#64"][header.index("effort")], "-")

    def test_effort_report_groups_worker_issues_with_one_weight_set(self):
        result = self.run_cli("report", "--by", "effort", "--since", "2026-12-05", "--weights", "cache_read=0",
                              "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)
        issues = {issue["task"]: issue for issue in data["issues"]}
        self.assertEqual(list(issues), ["dotfiles#60", "dotfiles#61", "dotfiles#62", "dotfiles#63", "dotfiles#64"])
        a = issues["dotfiles#60"]
        # cost は記録の weighted_cost ではなく、トークンに同じ重みを掛けて出し直す（cache_read=0）
        self.assertEqual((a["sessions"], a["resumed"], a["cost"]), (2, 1, 150 + 20 * 5))
        self.assertEqual(issues["dotfiles#61"]["other_sessions"], 1)
        self.assertEqual(issues["dotfiles#61"]["cost"], 300 + 10 * 5)
        self.assertFalse(issues["dotfiles#63"]["grouped"])
        self.assertFalse(issues["dotfiles#64"]["grouped"])
        self.assertEqual(data["excluded"], ["dotfiles#63", "dotfiles#64"])
        groups = {(group["effort"], group["labels"]["route"]): group for group in data["groups"]}
        self.assertEqual(sorted(groups), [("high", "Full"), ("medium", "Full")])
        high = groups[("high", "Full")]
        self.assertEqual((high["issues"], high["tasks"]), (2, ["dotfiles#61", "dotfiles#62"]))
        self.assertEqual(high["sum"]["cost"], 350 + 550)
        self.assertEqual((high["mean"]["cost"], high["median"]["cost"]), (450, 450))
        self.assertEqual(groups[("medium", "Full")]["mean"]["requests"], 20)

    def test_effort_report_rework_from_accepted_log_and_main_model(self):
        log = self.root / "data" / "hc-supervisor" / "accepted.log"
        log.parent.mkdir(parents=True, exist_ok=True)
        log.write_text(
            "d\t- dotfiles Issue #61 https://github.com/o/dotfiles/pull/8 [opus / Full、差し戻し 1]: 受理\n"
            "d\t- w1（t5）dotfiles Issue #61 https://github.com/o/dotfiles/pull/8 [opus / Full、差し戻し 2]: 書き直し\n"
            "d\t- Issue #61 の 2 回目（commit abc）[opus / Full、差し戻し 1]: 受理\n"
            "d\t- Issue #62 https://github.com/o/dotfiles/pull/9 [opus / Full、差し戻し 0]: 受理\n"
            "d\t- other Issue #60 [opus / Full、差し戻し 5]: 受理\n", encoding="utf-8")
        data = json.loads(self.run_cli("report", "--by", "effort", "--since", "2026-12-05", "--main-model",
                                       "--json").stdout)
        rework = {issue["task"]: issue["rework"] for issue in data["issues"]}
        self.assertEqual((rework["dotfiles#60"], rework["dotfiles#61"], rework["dotfiles#62"]), (None, 3, 0))
        groups = {group["effort"]: group["rework"] for group in data["groups"]}
        self.assertEqual(groups["high"], {"sum": 3, "issues": 2})
        # hc のラベル route が無い Issue は、完了の行の経路で組に入る。--accepted は繰り返せる
        more = self.root / "more.log"
        more.write_text("d\t- dotfiles Issue #64 [opus / Compact、差し戻し 4]: 受理\n", encoding="utf-8")
        data = json.loads(self.run_cli("report", "--by", "effort", "--since", "2026-12-05", "--accepted", str(log),
                                       "--accepted", str(more), "--json").stdout)
        issues = {issue["task"]: issue for issue in data["issues"]}
        self.assertEqual((issues["dotfiles#61"]["rework"], issues["dotfiles#64"]["rework"],
                          issues["dotfiles#64"]["labels"]["route"]), (3, 4, "Compact"))
        table = self.run_cli("report", "--by", "effort", "--since", "2026-12-05")
        self.assertIn("rework", table.stdout)

    def test_effort_report_extra_label_and_table(self):
        data = json.loads(self.run_cli("report", "--by", "effort", "--since", "2026-12-05", "--label", "route",
                                       "--label", "delegation", "--json").stdout)
        self.assertEqual(data["label_keys"], ["route", "delegation"])
        self.assertEqual({group["labels"]["delegation"] for group in data["groups"]}, {None})
        table = self.run_cli("report", "--by", "effort", "--since", "2026-12-05")
        self.assertEqual(table.returncode, 0, table.stderr)
        text = table.stdout
        self.assertLess(text.index("Issue ごと"), text.index("組ごと"))  # 生の数字が先
        self.assertIn("dotfiles#63*", text)
        self.assertEqual(self.run_cli("report", "--by", "effort", "--weights", "x=1").returncode, 2)


# ---- Unit 委譲の試行（#35）: unit_subagent・agents[].unit・report --by task の列 -----------

UNIT_PROMPT = "unit-subagent: on\nunit: U1\nattempt: {attempt}\nissue: https://example.invalid/1\n"


def unit_case(first, prompts, errors=()):
    """本体の最初の発言と、Agent の依頼文の一覧から case を作る（サブエージェントは各 1 リクエスト）。"""
    events, subagents = [{"user": first}], {}
    for number, prompt in enumerate(prompts, 1):
        tool_id = f"ag{number}"
        events.append({"req": f"M{number}", "u": [0, 100, 0, 1],
                       "tools": [[tool_id, "Agent", {"description": "d", "prompt": prompt,
                                                     "subagent_type": "general-purpose"}]]})
        events.append({"res": tool_id, "text": "done", "err": tool_id in errors})
        subagents[f"agent-z{number}"] = {"meta": {"toolUseId": tool_id, "agentType": "general-purpose",
                                                  "model": "m1"},
                                         "events": [{"req": "S1", "u": [10, 100, 0, 1]}]}
    return {"name": "unit", "events": events, "subagents": subagents}


class UnitSubagentTest(unittest.TestCase):
    def metrics(self, case):
        with tempfile.TemporaryDirectory() as directory:
            path = write_delegation_case(directory, case)
            return METRICS.session_metrics(path, dict(METRICS.DEFAULT_WEIGHTS), "default", waste_options())

    def test_request_marker_in_wrapped_first_message(self):
        last = self.metrics(unit_case('<hc from="t1 supervisor">依頼です。\r\nunit-subagent: on</hc>', []))
        self.assertEqual(last["unit_subagent"], "request")
        first = '<hc from="t1 supervisor">依頼です。\nIssue: #9\nunit-subagent: on\nTask: x</hc>'
        metrics = self.metrics(unit_case(first, [UNIT_PROMPT.format(attempt=1), "review this diff"]))
        self.assertEqual(metrics["unit_subagent"], "request")
        agents = metrics["delegation"]["agents"]
        self.assertEqual([(agent["unit"], agent["attempt"], agent["call_order"]) for agent in agents],
                         [("U1", 1, 0), (None, None, 1)])

    def test_agent_marker_only_and_quoted_lines_do_not_count(self):
        first = "【再開】/h.md\n  unit-subagent: on\n`unit-subagent: on`"
        metrics = self.metrics(unit_case(first, [UNIT_PROMPT.format(attempt=2)]))
        self.assertEqual(metrics["unit_subagent"], "agent")
        # 印だけで unit・attempt の無い依頼文（設計を引いた Review など）は数えない
        metrics = self.metrics(unit_case(first, ["unit-subagent: on\nreview the design"]))
        self.assertIsNone(metrics["unit_subagent"])
        self.assertEqual(metrics["delegation"]["agents"][0]["unit"], None)

    def test_no_marker(self):
        metrics = self.metrics(unit_case("go", ["unit: U1\nattempt: 1"]))
        self.assertIsNone(metrics["unit_subagent"])
        self.assertIsNone(metrics["delegation"]["agents"][0]["unit"])

    def test_call_error_is_recorded(self):
        metrics = self.metrics(unit_case("go", [UNIT_PROMPT.format(attempt=1)] * 2, errors=("ag1",)))
        self.assertEqual([agent["call_error"] for agent in metrics["delegation"]["agents"]], [True, False])


def unit_record(session_id, branch, started, *, unit=None, agents=(), role="worker", main_tokens=None):
    record = task_record(session_id, branch, cost=1000.0, started=started, role=role)
    record["main"]["L0"] = {"tokens": main_tokens or {"input": 10, "cache_read": 1000, "output": 2}}
    record["main"]["L1"] = {"requests": 8, "context": {"max": 100}}
    record["subagents"]["L0"]["tokens"] = {"cache_creation_1h": 50, "output": 4}
    record["subagents"]["L1"] = {"requests": 3}
    record["unit_subagent"] = unit
    record["delegation"] = {"unlinked": 1, "agents": [
        {"unit": name, "call_order": order, "call_error": error} for name, order, error in agents]}
    return record


class UnitTaskReportTest(TaskRecordTest):
    def test_report_by_task_unit_columns(self):
        branch = "feature/issue-60-x"
        self.write_records([
            # 呼び出しの順は call_order で決まる（agents の並びはファイル名の順）
            unit_record("u1", branch, "2026-12-06T01:00:00Z", unit="request",
                        agents=[("U2", 1, False), ("U1", 0, True), ("U1", 2, False), ("U1", 3, False)]),
            unit_record("u2", branch, "2026-12-06T02:00:00Z", agents=[("U2", 0, False), (None, 1, False)]),
            unit_record("b1", "feature/issue-61-y", "2026-12-05T01:00:00Z"),
            unit_record("i1", "feature/issue-62-z", "2026-12-05T02:00:00Z", role=None),
        ])
        result = self.run_cli("report", "--by", "task", "--role", "worker", "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1 件", result.stderr)
        rows = {row["task"]: row for row in json.loads(result.stdout)}
        self.assertEqual(list(rows), ["dotfiles#61", "dotfiles#60"])
        trial, base = rows["dotfiles#60"], rows["dotfiles#61"]
        # U1 は失敗した 1 回目を数えず、2 回目以降の 1 件。U2 は次のセッションでもう一度で 1 件
        self.assertEqual((trial["unit_sessions"], trial["unit_retry"], trial["unlinked"]), (1, 2, 2))
        self.assertEqual((trial["main_req"], trial["sub_req"]), (16, 6))
        self.assertEqual(trial["main_cost"], 2 * (10 + 100 + 10))  # 既定の重み
        self.assertEqual(trial["sub_cost"], 2 * (100 + 20))
        self.assertEqual((base["unit_sessions"], base["unit_retry"], base["weighted_cost"]), (0, 0, 1000.0))

        heavy = json.loads(self.run_cli("report", "--by", "task", "--weights", "cache_read=0.025",
                                        "--json").stdout)
        cost = {row["task"]: row["main_cost"] for row in heavy}
        self.assertEqual(cost["dotfiles#61"], 10 + 25 + 10)
        self.assertEqual(cost["dotfiles#62"], 10 + 25 + 10)  # --role なしなら hc.role の無い記録も入る

        table = self.run_cli("report", "--by", "task", "--role", "worker")
        lines = {line.split()[0]: line.split() for line in table.stdout.splitlines()}
        self.assertEqual(lines["dotfiles#60"][15:17], ["1/2", "2"])
        self.assertEqual(lines["dotfiles#61"][7], "-")  # 既存の waste 列の位置は変わらない
        self.assertEqual(self.run_cli("report", "--weights", "cache_read=0.025").returncode, 2)


if __name__ == "__main__":
    unittest.main()
