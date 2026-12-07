"""topic-trial-compare（トピックのセッションの形 A と形 B を比べる数字、Issue #95）を、作った記録と transcript で検証する。"""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / ".bin" / "topic-trial-compare.py"


def human(text, ts):
    return {"type": "user", "timestamp": ts, "sessionId": "s", "message": {"role": "user", "content": text}}


def assistant(request_id, ts, cache_read):
    return {"type": "assistant", "timestamp": ts, "requestId": request_id, "sessionId": "s",
            "message": {"model": "claude-opus-5-5", "content": [{"type": "text", "text": "x"}],
                        "usage": {"input_tokens": 1, "cache_creation_input_tokens": 0,
                                  "cache_read_input_tokens": cache_read, "output_tokens": 10}}}


class TopicCompareTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.state = self.root / "topic"
        (self.state / "goals").mkdir(parents=True)
        self.env = {**os.environ, "XDG_CONFIG_HOME": str(self.root / "config"), "HOME": str(self.root / "home")}

    def tearDown(self):
        self.directory.cleanup()

    def transcript(self, name, lines):
        path = self.root / f"{name}.jsonl"
        path.write_text("\n".join(json.dumps(line, ensure_ascii=False) for line in lines) + "\n", encoding="utf-8")
        return str(path)

    def record(self, goal_id, mode, status, transcripts, rollovers=0):
        record = {"id": goal_id, "goal": f"目標 {goal_id}", "mode": mode, "status": status,
                  "rollovers": rollovers, "transcripts": transcripts}
        (self.state / "goals" / f"{goal_id}.json").write_text(json.dumps(record, ensure_ascii=False), encoding="utf-8")

    def run_compare(self, *args):
        return subprocess.run([sys.executable, str(SCRIPT), "--state", str(self.state), *args],
                              capture_output=True, text=True, env=self.env, check=False)

    def test_splits_by_mode(self):
        a1 = self.transcript("a1", [human("<command-name>/topic</command-name>", "2026-12-07T10:00:00Z"),
                                    assistant("r1", "2026-12-07T10:00:10Z", 1000),
                                    human("それは違う、前に言った", "2026-12-07T10:10:00Z"),
                                    assistant("r2", "2026-12-07T10:10:10Z", 2000)])
        a2 = self.transcript("a2", [human("/goal 目標 a", "2026-12-07T11:00:00Z"),
                                    assistant("r3", "2026-12-07T11:00:10Z", 500)])
        b1 = self.transcript("b1", [human("<command-name>/topic</command-name>", "2026-12-07T12:00:00Z"),
                                    assistant("r4", "2026-12-07T12:00:10Z", 4000)])
        self.record("a", "A", "reached", [a1, a2], rollovers=1)
        self.record("b", "B", "capped", [b1])
        self.record("c", "A", "active", [b1])
        result = self.run_compare()
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = [line for line in result.stdout.splitlines() if line.startswith("| 形 A") or line.startswith("| 形 B")]
        self.assertEqual(len(rows), 2)
        a_cells = [c.strip() for c in rows[0].split("|")[1:-1]]
        b_cells = [c.strip() for c in rows[1].split("|")[1:-1]]
        # 目標、届いた、届かない、上限、作り直し、自動要約、セッション、要求
        self.assertEqual(a_cells[1:9], ["1", "1", "0", "0", "1", "0", "2", "3"])
        self.assertEqual(b_cells[1:9], ["1", "0", "0", "1", "0", "0", "1", "1"])
        self.assertEqual(a_cells[-1], "1")  # 止まった回数（ユーザーの行）
        self.assertIn("* A a", result.stdout)
        self.assertIn("それは違う", result.stdout)
        self.assertIn("| A | 目標 a |", self.run_compare("--include-active").stdout)

    def test_no_records(self):
        result = self.run_compare()
        self.assertEqual(result.returncode, 1)
        self.assertIn("ありません", result.stderr)


if __name__ == "__main__":
    unittest.main()
