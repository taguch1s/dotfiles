#!/usr/bin/env python3
""".local/bin/worktree-gc を、作り物の $HOME・リモート・worktree で確かめる。本物の $HOME と uv には触れない。"""

import fcntl
import importlib.machinery
import importlib.util
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / ".local/bin/worktree-gc"
loader = importlib.machinery.SourceFileLoader("worktree_gc", str(SCRIPT))
spec = importlib.util.spec_from_loader("worktree_gc", loader)
assert spec is not None
GC = importlib.util.module_from_spec(spec)
sys.modules["worktree_gc"] = GC
loader.exec_module(GC)

DAY = 86400
ENV = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")} | {
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_AUTHOR_NAME": "t",
    "GIT_AUTHOR_EMAIL": "t@example.invalid",
    "GIT_COMMITTER_NAME": "t",
    "GIT_COMMITTER_EMAIL": "t@example.invalid",
}


def run_git(cwd: Path, *args: str) -> str:
    done = subprocess.run(["git", *args], cwd=cwd, env=ENV, capture_output=True, text=True)
    if done.returncode != 0:
        raise AssertionError(f"git {args}: {done.stderr}")
    return done.stdout.strip()


class Fixture(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="wtgc-")).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.remote = self.tmp / "remote/proj.git"
        self.remote.mkdir(parents=True)
        run_git(self.remote, "init", "-q", "--bare", "-b", "main")
        self.repo = self.home / "proj"
        run_git(self.home, "clone", "-q", str(self.remote), str(self.repo))
        run_git(self.repo, "checkout", "-q", "-B", "main")
        self.write(self.repo / ".gitignore", ".venv\nnode_modules\n__pycache__\n/runs\n/data\n/実験\n/.worktrees\n")
        self.write(self.repo / "a.txt", "1\n2\n3\n")
        self.write(self.repo / "tools/gsc/main.py", "print()\n")
        self.commit(self.repo, "seed")
        run_git(self.repo, "push", "-q", "-u", "origin", "main")
        run_git(self.repo, "remote", "set-head", "origin", "main")

    def write(self, path: Path, text: str) -> Path:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def commit(self, cwd: Path, message: str) -> str:
        run_git(cwd, "add", "-A")
        run_git(cwd, "commit", "-q", "-m", message)
        return run_git(cwd, "rev-parse", "HEAD")

    def worktree(self, name: str, branch: str | None = None, path: Path | None = None) -> Path:
        path = path or self.home / "proj-worktrees" / name
        run_git(self.repo, "worktree", "add", "-q", "-b", branch or name, str(path), "main")
        return path

    def venv(self, parent: Path) -> Path:
        self.write(parent / ".venv/lib/x.py", "x" * 100)
        return parent / ".venv"

    def squash_merge(self, branch: str) -> None:
        """GitHub の squash merge: ブランチの中身を 1 コミットで main に入れて push する。"""
        run_git(self.repo, "merge", "-q", "--squash", branch)
        self.commit(self.repo, f"squash {branch}")
        run_git(self.repo, "push", "-q", "origin", "main")

    def merged_worktree(self, name: str = "feat") -> Path:
        wt = self.worktree(name)
        self.write(wt / f"{name}.txt", "done\n")
        self.commit(wt, name)
        self.squash_merge(name)
        return wt

    def gc(self, *, repo: Path | None = None, later_days: float = 2, **opts: object) -> dict[str, "GC.Outcome"]:
        """later_days 日後に動かした結果を {worktree の名前: Outcome} で返す。"""
        git_dir = GC.common_dir(repo or self.repo)
        report = GC.collect(GC.open_repo(git_dir), GC.Options(home=self.home, **opts), now=time.time() + later_days * DAY)
        return {wt.path.name: outcome for wt, outcome in report}

    def assert_kept(self, wt: Path, *files: Path) -> None:
        self.assertTrue((wt / ".git").exists(), f"{wt} が消えた")
        for path in files:
            self.assertTrue(path.exists(), f"{path} が消えた")


class ProtectionTest(Fixture):
    def bare_with_linked_main(self) -> tuple[Path, Path]:
        """dotfiles と同じ形: ~/dot/.git が bare、~/dot-main が [main] の linked worktree。"""
        dot = self.home / "dot"
        dot.mkdir()
        run_git(dot, "clone", "-q", "--bare", str(self.remote), str(dot / ".git"))
        run_git(dot, "config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*")
        run_git(dot, "fetch", "-q", "origin")
        main = self.home / "dot-main"
        run_git(dot, "worktree", "add", "-q", str(main), "main")
        return dot, main

    def test_bare_repository_with_linked_main_checkout_is_never_touched(self) -> None:
        dot, main = self.bare_with_linked_main()
        # 置き場所の Allowlist に入っていても、保護ブランチだけで守られる
        inside = self.home / "dot-worktrees/trunk"
        run_git(dot, "worktree", "add", "-q", "-b", "trunk", str(inside), "main")
        venvs = [self.venv(main), self.venv(inside)]
        for opts in ({}, {"merged_branch": "main"}, {"merged_branch": "trunk"}):
            for days in (2, 400):
                report = self.gc(repo=main, later_days=days, **opts)
                self.assertTrue(all("保護ブランチ" in o.message for o in report.values()), report)
        self.assert_kept(main, venvs[0])
        self.assert_kept(inside, venvs[1])

    def test_containers_inside_a_protected_worktree_are_cleaned_but_not_the_worktree(self) -> None:
        dot, main = self.bare_with_linked_main()
        main_venv = self.venv(main)
        child = main / ".claude/worktrees/child"
        outside = main / "sub/other"  # 保護ブランチの worktree の中でも、置き場所の外なら触れない
        side = self.home / "dot-side"  # 保護ブランチでない worktree の中は、置き場所と認めない
        nested = side / ".claude/worktrees/nested"
        for path in (child, outside, side, nested):
            run_git(dot, "worktree", "add", "-q", "-b", path.name, str(path), "main")
        report = self.gc(repo=main, later_days=400)
        self.assertTrue(report["child"].changed, report)
        self.assertFalse(child.exists())
        self.assertEqual(run_git(dot, "branch", "--list", "child"), "")
        self.assertIn("保護ブランチ", report["dot-main"].message)
        self.assert_kept(main, main_venv, main / "a.txt")
        for path in (outside, side, nested):
            self.assertIn("置き場所の外", report[path.name].message)
            self.assert_kept(path)

    def test_default_branch_of_origin_is_protected(self) -> None:
        run_git(self.repo, "push", "-q", "origin", "main:release")
        run_git(self.repo, "fetch", "-q", "origin")
        run_git(self.repo, "remote", "set-head", "origin", "release")
        wt = self.worktree("release")
        self.assertIn("保護ブランチ", self.gc(later_days=400)["release"].message)
        self.assert_kept(wt)

    def test_primary_checkout_and_symlink_targets_survive(self) -> None:
        run_git(self.repo, "checkout", "-q", "-b", "side")  # primary が保護ブランチでなくても守る
        primary_venv = self.venv(self.repo)
        outside = self.tmp / "real_runs"
        self.write(outside / "exp.json", "{}")
        self.write(outside / ".venv/keep.py", "")
        self.write(outside / "__pycache__/keep.pyc", "")
        run_git(self.repo, "checkout", "-q", "main")
        body, caches_only = self.merged_worktree("body"), self.merged_worktree("caches")
        for wt in (body, caches_only):
            (wt / "runs").symlink_to(outside)
            (wt / "node_modules").symlink_to(outside)
            self.venv(wt)
        run_git(self.repo, "checkout", "-q", "side")
        self.write(caches_only / "wip.txt", "wip")
        # .gitignore の「/runs」は symlink にも当たる
        self.gc()
        self.gc(merged_branch="side", later_days=400)
        self.assertFalse(body.exists())
        self.assert_kept(caches_only, caches_only / "runs/exp.json", caches_only / "node_modules")
        self.assertFalse((caches_only / ".venv").exists())
        self.assertTrue(primary_venv.exists())
        self.assertEqual(
            sorted(str(p.relative_to(outside)) for p in outside.rglob("*") if p.is_file()),
            [".venv/keep.py", "__pycache__/keep.pyc", "exp.json"],
        )

    def test_worktree_outside_the_containers_is_not_touched(self) -> None:
        places = {
            "state": self.home / ".local/state/daily/checkout",
            "sibling": self.home / "proj-other",
            "container": self.home / "x-worktrees",  # 置き場所そのもの
            "elsewhere": self.tmp / "y-worktrees/child",
        }
        for name, path in places.items():
            self.venv(self.worktree(name, path=path))
        # 置き場所の名前の symlink で外を指しても、実際の場所で判断する
        (self.home / "z-worktrees").symlink_to(self.tmp / "y-worktrees")
        for opts in ({}, *({"merged_branch": name} for name in places)):
            for outcome in self.gc(later_days=400, **opts).values():
                self.assertIn("置き場所の外", outcome.message)
        for path in places.values():
            self.assert_kept(path, path / ".venv")

    def test_containers_inside_the_repository_are_cleaned(self) -> None:
        for number, container in enumerate((".worktrees", ".claude/worktrees", "tmp/worktrees")):
            self.worktree(f"w{number}", path=self.repo / container / f"w{number}")
        report = self.gc()
        self.assertEqual([o.message[:8] for o in report.values()], ["worktree"] * 3)

    def test_real_ignored_data_keeps_the_body_and_only_caches_go(self) -> None:
        wt = self.merged_worktree()
        exp = self.write(wt / "runs/exp.json", "{}")
        inner = self.write(wt / "runs/exp1/__pycache__/part.bin", "data")  # データの中の同じ名前には触れない
        japanese = self.write(wt / "実験/結果 1.csv", "1")
        venvs = [self.venv(wt), self.venv(wt / "tools/gsc")]
        for opts in ({"merged_branch": "feat", "later_days": 0}, {"later_days": 400}):
            for venv in venvs:
                self.write(venv / "again.py", "")
            message = self.gc(**opts)["feat"].message
            self.assertIn("キャッシュ 2 個", message)
            self.assertIn("ignored ファイルがある: runs, 実験", message)
            self.assert_kept(wt, exp, inner, japanese)
            self.assertFalse(any(v.exists() for v in venvs))

    def test_ignored_symlink_with_japanese_name_does_not_keep_the_body(self) -> None:
        wt = self.merged_worktree()
        (wt / "実験").symlink_to(self.tmp / "remote")
        self.gc()
        self.assertFalse(wt.exists())
        self.assertTrue(self.remote.exists())

    def test_cache_holding_a_repository_or_tracked_files_is_kept(self) -> None:
        wt = self.merged_worktree()
        editable = self.write(wt / ".venv/src/pkg/.git/HEAD", "ref")
        self.assertIn("別の git リポジトリ", self.gc()["feat"].message)
        self.assert_kept(wt, editable)
        tracked = self.worktree("tracked")
        vendored = self.write(tracked / "node_modules/lib/index.js", "x")
        run_git(tracked, "add", "-f", "node_modules")
        self.commit(tracked, "vendor")
        self.gc(later_days=400)
        self.assert_kept(tracked, vendored)

    def test_changes_git_status_hides_keep_the_body(self) -> None:
        for flag in ("--assume-unchanged", "--skip-worktree"):
            with self.subTest(flag):
                wt = self.merged_worktree(flag.strip("-"))
                run_git(wt, "update-index", flag, "a.txt")
                self.write(wt / "a.txt", "local edit")
                self.assertIn("git status に出ない", self.gc(later_days=400)[wt.name].message)
                self.assert_kept(wt)

    def test_uncommitted_and_unmerged_work_is_kept(self) -> None:
        dirty = self.merged_worktree("dirty")
        self.write(dirty / "new.txt", "wip")
        unmerged = self.worktree("unmerged")
        self.write(unmerged / "b.txt", "b")
        self.commit(unmerged, "b")
        venvs = [self.venv(dirty), self.venv(unmerged)]
        self.gc(merged_branch="unmerged", later_days=0)
        self.assert_kept(unmerged, venvs[1])  # マージ後に積んだコミットがあれば、何も消さない
        self.gc(later_days=2)
        self.assertFalse(venvs[0].exists())
        self.assert_kept(unmerged, venvs[1])  # 未マージは 7 日までキャッシュも残す
        self.gc(later_days=8)
        self.assertFalse(venvs[1].exists())
        self.assert_kept(dirty, dirty / "new.txt")
        self.assert_kept(unmerged, unmerged / "b.txt")


class ActiveTest(Fixture):
    def assert_busy(self, wt: Path) -> None:
        for opts in ({"merged_branch": "feat", "later_days": 0}, {"later_days": 400}):
            outcome = self.gc(**opts)["feat"]
            self.assertTrue(outcome.busy, outcome)
            self.assert_kept(wt, wt / ".venv")

    def spawn(self, *command: str, cwd: Path | None = None) -> None:
        process = subprocess.Popen(command, cwd=cwd, stdout=subprocess.DEVNULL)
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)

    def test_process_inside_or_naming_the_worktree_keeps_it(self) -> None:
        wt = self.merged_worktree()
        self.venv(wt)
        (wt / "tools").mkdir(exist_ok=True)
        cases = {
            "cwd": (["sleep", "60"], wt / "tools"),
            "引数": ([sys.executable, "-c", "import time; time.sleep(60)", f"--directory={wt}/tools"], self.home),
        }
        for how, (command, cwd) in cases.items():
            with self.subTest(how):
                process = subprocess.Popen(command, cwd=cwd)
                try:
                    self.assert_busy(wt)
                finally:
                    process.kill()
                    process.wait()

    def test_executable_inside_the_worktree_keeps_it(self) -> None:
        wt = self.merged_worktree()
        binary = self.venv(wt) / "sleep"
        shutil.copy(shutil.which("sleep") or "/bin/sleep", binary)
        process = subprocess.Popen(["renamed", "60"], executable=binary, cwd=self.home)
        try:
            self.assert_busy(wt)
        finally:
            process.kill()
            process.wait()

    def test_longer_sibling_name_is_not_a_match(self) -> None:
        wt = self.merged_worktree()
        self.spawn(sys.executable, "-c", "import time; time.sleep(60)", f"{wt}-2/x")
        self.assertFalse(self.gc(merged_branch="feat")["feat"].busy)
        self.assertFalse(wt.exists())

    def test_locks_keep_the_worktree(self) -> None:
        wt = self.merged_worktree()
        self.venv(wt)
        lock = self.write(wt.parent / ".codex-locks/feat.session.lock", "")
        with lock.open() as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)
            self.assert_busy(wt)
        run_git(self.repo, "worktree", "lock", str(wt))
        self.assertIn("lock 済み", self.gc(later_days=400)["feat"].message)
        self.assert_kept(wt, wt / ".venv")

    def test_recent_use_keeps_it_only_in_the_periodic_scan(self) -> None:
        wt = self.merged_worktree()
        self.venv(wt)
        self.assertIn("時間前に使われた", self.gc(later_days=0.5)["feat"].message)
        self.assert_kept(wt, wt / ".venv")
        self.gc(merged_branch="feat", later_days=0)
        self.assertFalse(wt.exists())


class ReflogTest(Fixture):
    def reviewed_worktree(self) -> Path:
        """初回コミット → 同じ行を直して amend → 進んだ main に rebase → squash merge。"""
        wt = self.worktree("feat")
        self.write(wt / "a.txt", "1\ndraft\n3\n")
        self.commit(wt, "first")
        self.write(wt / "a.txt", "1\nreviewed\n3\n")
        run_git(wt, "commit", "-q", "-a", "--amend", "-m", "reviewed")
        self.write(self.repo / "other.txt", "other")
        self.commit(self.repo, "other")
        run_git(wt, "rebase", "-q", "main")
        self.squash_merge("feat")
        self.venv(wt)
        return wt

    def test_merged_branch_removes_body_despite_old_drafts(self) -> None:
        wt = self.reviewed_worktree()
        outcome = self.gc(merged_branch="feat", later_days=0)["feat"]
        self.assertTrue(outcome.changed, outcome)
        self.assertFalse(wt.exists())
        self.assertEqual(run_git(self.repo, "branch", "--list", "feat"), "")

    def test_scan_removes_caches_first_and_body_after_the_grace_period(self) -> None:
        wt = self.reviewed_worktree()
        self.assertIn("猶予内", self.gc(later_days=2)["feat"].message)
        self.assertFalse((wt / ".venv").exists())
        self.assert_kept(wt)
        self.gc(later_days=13)
        self.assert_kept(wt)
        self.gc(later_days=15)
        self.assertFalse(wt.exists())

    def test_work_dropped_after_the_merged_head_keeps_the_body(self) -> None:
        wt = self.reviewed_worktree()
        head = run_git(wt, "rev-parse", "HEAD")
        self.write(wt / "later.txt", "later")
        self.commit(wt, "later")
        run_git(wt, "reset", "-q", "--hard", head)
        self.assertIn("より後に作った", self.gc(merged_branch="feat", later_days=0)["feat"].message)
        self.assert_kept(wt)

    def test_operation_in_progress_keeps_the_body(self) -> None:
        wt = self.merged_worktree()
        (Path(run_git(wt, "rev-parse", "--absolute-git-dir")) / "rebase-merge").mkdir()
        self.assertIn("途中", self.gc(later_days=400)["feat"].message)
        self.assert_kept(wt)


class CommandTest(Fixture):
    def setUp(self) -> None:
        super().setUp()
        self.uv_log = self.tmp / "uv.log"
        uv = self.write(self.tmp / "bin/uv", f'#!/bin/sh\necho "$*" >>"{self.uv_log}"\n')
        uv.chmod(0o755)

    def run_gc(self, *args: str) -> subprocess.CompletedProcess[str]:
        env = ENV | {"HOME": str(self.home), "PATH": f"{self.tmp / 'bin'}:/usr/bin:/bin"}
        return subprocess.run([sys.executable, "-B", SCRIPT, *args], cwd="/", env=env, capture_output=True, text=True)

    def test_dry_run_changes_nothing(self) -> None:
        wt = self.merged_worktree()
        self.venv(wt)
        done = self.run_gc("--scan-home", "--dry-run", "--min-age-hours", "0")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("消す予定", done.stdout)
        self.assert_kept(wt, wt / ".venv")
        self.assertFalse(self.uv_log.exists())

    def test_scan_home_visits_each_repository_and_prunes_uv_without_force(self) -> None:
        wt = self.merged_worktree()
        hidden = self.home / ".nvm"
        run_git(self.home, "clone", "-q", str(self.remote), str(hidden))
        self.assertEqual(GC.home_repos(self.home), [self.repo / ".git"])
        done = self.run_gc("--scan-home", "--min-age-hours", "0")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertFalse(wt.exists())
        self.assertEqual(self.uv_log.read_text(), "cache prune\n")

    def test_merged_branch_fetches_reports_busy_and_does_not_prune_uv(self) -> None:
        wt = self.worktree("feat")
        self.write(wt / "feat.txt", "x")
        self.commit(wt, "feat")
        other = self.tmp / "github"  # 手元の origin/main がまだ知らないマージ
        run_git(self.tmp, "clone", "-q", str(self.remote), str(other))
        self.write(other / "feat.txt", "x")
        self.commit(other, "squash")
        run_git(other, "push", "-q", "origin", "main")
        args = ("--repo-url", f"file://{self.remote}", "--merged-branch", "feat")
        run_git(self.repo, "remote", "set-url", "origin", f"file://{self.remote}")
        process = subprocess.Popen(["sleep", "60"], cwd=wt)
        try:
            self.assertEqual(self.run_gc(*args).returncode, GC.EXIT_BUSY)
        finally:
            process.kill()
            process.wait()
        self.assert_kept(wt)
        self.assertEqual(self.run_gc(*args).returncode, 0)
        self.assertFalse(wt.exists())
        self.assertFalse(self.uv_log.exists())

    def test_url_forms_are_the_same_repository(self) -> None:
        urls = [
            "https://github.com/Owner/Repo",
            "https://user@github.com/owner/repo.git",
            "git@github.com:owner/repo.git",
            "ssh://git@github.com:22/owner/repo.git/",
        ]
        self.assertEqual({GC.normalize_url(u) for u in urls}, {"github.com/owner/repo"})


if __name__ == "__main__":
    unittest.main()
