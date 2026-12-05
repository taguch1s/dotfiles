"""check-prompt-rules.py の検査と指紋の書き直しを確かめる。"""
import contextlib
import importlib.util
import io
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("check_prompt_rules", ROOT / ".bin/check-prompt-rules.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


class PromptRulesTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        (self.root / ".config/herdr-core/claude").mkdir(parents=True)
        (self.root / "docs").mkdir()
        self.sup = self.root / ".config/herdr-core/claude/supervisor-prompt.md"
        self.wrk = self.root / ".config/herdr-core/claude/worker-prompt.md"
        self.sup.write_text("supervisor\n", encoding="utf-8")
        self.wrk.write_text("worker\n", encoding="utf-8")
        self.ledger = self.root / "docs/prompt-rules.md"
        self.ledger.write_text(
            "# 台帳\n\n```\nsupervisor-prompt.md sha256=PENDING\nworker-prompt.md sha256=PENDING\n```\n\n| 行 |\n",
            encoding="utf-8",
        )

    def tearDown(self):
        self.tmp.cleanup()

    def run_main(self, *args):
        err = io.StringIO()
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(err):
            code = mod.main(["--root", str(self.root), *args])
        return code, err.getvalue()

    def test_pending_fails_and_prints_update_command(self):
        code, err = self.run_main()
        self.assertEqual(code, 1)
        self.assertIn("python3 .bin/check-prompt-rules.py --update", err)
        self.assertIn("台帳の行を足すか外し", err)

    def test_update_then_pass(self):
        self.assertEqual(self.run_main("--update")[0], 0)
        self.assertEqual(self.run_main()[0], 0)
        self.assertIn("| 行 |", self.ledger.read_text(encoding="utf-8"))

    def test_prompt_change_without_ledger_fails(self):
        self.run_main("--update")
        self.wrk.write_text("worker changed\n", encoding="utf-8")
        code, err = self.run_main()
        self.assertEqual(code, 1)
        self.assertIn("worker-prompt.md", err)
        self.assertNotIn("supervisor-prompt.md", err)

    def test_update_refuses_missing_line(self):
        self.ledger.write_text("supervisor-prompt.md sha256=x\n", encoding="utf-8")
        with self.assertRaises(SystemExit):
            self.run_main("--update")

    def test_repository_ledger_matches(self):
        self.assertEqual(mod.check(ROOT), [], "python3 .bin/check-prompt-rules.py --update")


if __name__ == "__main__":
    unittest.main()
