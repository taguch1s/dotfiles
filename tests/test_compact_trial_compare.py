"""compact-trial-compare（監督役の自動要約の試行と作り直しの形を比べる数字）を、作った transcript で検証する。"""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / ".bin" / "compact-trial-compare.py"


def human(text, ts):
    return {"type": "user", "timestamp": ts, "sessionId": "s", "message": {"role": "user", "content": text}}


def assistant(request_id, ts, model, cache_read, output=10, cache_1h=0):
    return {"type": "assistant", "timestamp": ts, "requestId": request_id, "sessionId": "s",
            "message": {"model": model, "content": [{"type": "text", "text": "x"}],
                        "usage": {"input_tokens": 1, "cache_creation_input_tokens": cache_1h,
                                  "cache_creation": {"ephemeral_1h_input_tokens": cache_1h},
                                  "cache_read_input_tokens": cache_read, "output_tokens": output}}}


def compact(ts, pre, post):
    return {"type": "system", "subtype": "compact_boundary", "timestamp": ts,
            "compactMetadata": {"trigger": "auto", "preTokens": pre, "postTokens": post}}


class CompareTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        root = Path(self.directory.name)
        self.projects = root / "projects"
        self.projects.mkdir()
        self.env = {**os.environ, "XDG_CONFIG_HOME": str(root / "config"), "HOME": str(root / "home")}

    def tearDown(self):
        self.directory.cleanup()

    def write(self, name, lines):
        path = self.projects / f"{name}.jsonl"
        path.write_text("\n".join(json.dumps(line, ensure_ascii=False) for line in lines) + "\n", encoding="utf-8")
        return path

    def run_compare(self, *args):
        result = subprocess.run([sys.executable, str(SCRIPT), "--projects", str(self.projects), *args],
                                capture_output=True, text=True, env=self.env, check=False)
        return result

    def fixtures(self):
        fable = "claude-fable-5-2"
        # 試行: 起動 2 要求 → 5 分空く → 仕事 3 要求。途中で自動要約 1 回、訂正 1 行。
        self.write("trial", [
            human("【自動要約の試行】監督を開始してください。", "2026-12-06T10:00:00Z"),
            assistant("t1", "2026-12-06T10:00:10Z", fable, 1000, cache_1h=500),
            assistant("t2", "2026-12-06T10:00:20Z", fable, 2000),
            human('<hc from="t1 w">【完了】w: Issue #1', "2026-12-06T10:05:00Z"),
            assistant("t3", "2026-12-06T10:05:10Z", fable, 3000),
            compact("2026-12-06T10:06:00Z", 240000, 20000),
            human("soreha kieta?", "2026-12-06T10:07:00Z"),
            assistant("t4", "2026-12-06T10:07:10Z", fable, 4000),
            assistant("t5", "2026-12-06T10:07:20Z", fable, 5000),
        ])
        # 基準: 前日の作り直しの形（同じモデル）。
        self.write("base", [
            human("監督を開始してください。", "2026-12-05T10:00:00Z"),
            assistant("b1", "2026-12-05T10:00:10Z", fable, 1000),
            human("ok desu", "2026-12-05T10:10:00Z"),
            assistant("b2", "2026-12-05T10:10:10Z", fable, 2000),
        ])
        # 対象外: 8 日前、モデル違い。
        self.write("old", [human("監督を開始してください。", "2026-11-28T10:00:00Z"),
                           assistant("o1", "2026-11-28T10:00:10Z", fable, 1000)])
        self.write("opus", [human("監督を開始してください。", "2026-12-05T11:00:00Z"),
                            assistant("p1", "2026-12-05T11:00:10Z", "claude-opus-5-5", 1000)])

    def section(self, out, title):
        lines = out.split(f"== {title}")[1].split("\n\n")[0].splitlines()[1:]
        header = lines[0].split("\t")
        return {row.split("\t")[0]: dict(zip(header, row.split("\t"))) for row in lines[1:]}

    def test_finds_trial_started_from_template(self):
        # start --compact-trial はテンプレートから起動するので、テンプレートの本文が前に付いて届く。
        fable = "claude-fable-5-2"
        self.write("trial", [
            human("システムプロンプトの監督役の役割で動いてください。\n\n【自動要約の試行】監督を開始してください。",
                  "2026-12-06T10:00:00Z"),
            assistant("t1", "2026-12-06T10:00:10Z", fable, 1000),
        ])
        self.write("base", [human("システムプロンプトの監督役の役割で動いてください。\n\n監督を開始してください。",
                                  "2026-12-05T10:00:00Z"),
                            assistant("b1", "2026-12-05T10:00:10Z", fable, 1000)])
        result = self.run_compare()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("trial.jsonl", result.stdout)
        self.assertIn("基準: 1 セッション", result.stdout)

    def test_finds_trial_and_baseline_and_prints_raw_numbers_first(self):
        self.fixtures()
        result = self.run_compare("--weights", "cache_read=0.1,output=5")
        self.assertEqual(result.returncode, 0, result.stderr)
        out = result.stdout
        self.assertIn("基準: 1 セッション", out)
        self.assertLess(out.index("== 生の数字"), out.index("== 同じ重みでの費用"))
        raw = self.section(out, "生の数字")
        self.assertEqual(raw["trial"]["requests"], "5")
        self.assertEqual(raw["trial"]["startup_requests"], "2")
        self.assertEqual(raw["trial"]["work_requests"], "3")
        self.assertEqual(raw["trial"]["compactions"], "1")
        self.assertEqual(raw["trial"]["compact_pre_tokens"], "240000")
        self.assertEqual(raw["trial"]["cache_read"], "15000")
        self.assertEqual(raw["trial"]["inputs"], "2")  # 起動の依頼は数えない
        self.assertEqual(raw["baseline"]["sessions"], "1")
        self.assertEqual(raw["baseline"]["work_requests"], "1")
        cost = self.section(out, "同じ重みでの費用")
        # 試行: input 5 + cache_read 15000*0.1 + output 50*5 + 1h 500*2 = 2755、仕事 3 要求。
        self.assertEqual(cost["trial"]["weighted_cost"], "2,755")
        self.assertEqual(cost["trial"]["per_work_request"], "918")
        # 自動要約の見積もり: 240000*0.1 + 20000*5 = 124000（別の列）。
        self.assertEqual(cost["trial"]["compact_estimate"], "124,000")
        self.assertIn("* 2026-12-06T10:07 ", out)
        self.assertIn("「soreha kieta?」", out)
        self.assertIn("「ok desu」", out)
        self.assertIn("-- trial: ユーザーの行 1、目印に当たった行 1", out)

    def test_any_model_and_explicit_baseline(self):
        self.fixtures()
        self.assertIn("基準: 2 セッション", self.run_compare("--any-model").stdout)
        result = self.run_compare("--trial", str(self.projects / "trial.jsonl"),
                                  "--baseline", str(self.projects / "old.jsonl"))
        self.assertIn("基準: 1 セッション（--baseline で指定）", result.stdout)

    def test_no_trial_session(self):
        self.write("base", [human("監督を開始してください。", "2026-12-05T10:00:00Z")])
        result = self.run_compare()
        self.assertEqual(result.returncode, 1)
        self.assertIn("試行のセッションが見つかりません", result.stderr)


if __name__ == "__main__":
    unittest.main()
