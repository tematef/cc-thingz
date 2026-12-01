#!/bin/bash
# exercise the review and completion commands documented by the exec skill

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

python3 - "$REPO_ROOT" <<'PY'
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(sys.argv.pop())
EXEC = ROOT / "plugins/planning/skills/exec"
SKILL = (EXEC / "SKILL.md").read_text()


class ExecWorkflowTests(unittest.TestCase):
    def test_each_fixer_reports_uncommitted_paths(self):
        for step in (7, 8, 9):
            with self.subTest(step=step):
                section = SKILL.split(f"### Step {step}.", 1)[1].split("\n### Step ", 1)[0]
                spawn = section.index("**Spawn a fixer agent**")
                after = re.search(
                    r"^\d+\. \*\*(?:After fixer returns|Report fixer results to user)\*\*[^\n]*",
                    section, re.MULTILINE,
                )
                self.assertIsNotNone(after, "No post-fixer step found")
                self.assertGreater(after.start(), spawn)
                instruction = after.group()
                for expected in (
                    "vcs=$(bash ~/.gemini/config/plugins/planning/skills/exec/scripts/detect-vcs.sh)",
                    "`git status --porcelain` for `git`",
                    "`hg status` for `hg`",
                    "If output is non-empty",
                    "every reported path",
                    "uncommitted changes are absent from the committed branch diff",
                    "report-only: do not retry, abort, or commit leftovers",
                ):
                    self.assertIn(expected, instruction)

    def test_external_review_includes_committed_fixes(self):
        with tempfile.TemporaryDirectory() as work:
            env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")

            def git(*args):
                return subprocess.run(
                    ["git", *args], cwd=work, env=env, check=True,
                    capture_output=True, text=True,
                ).stdout

            git("init", "-q", "-b", "main")
            git("config", "user.name", "Test")
            git("config", "user.email", "test@example.com")
            source = Path(work) / "code.txt"
            source.write_text("before\n")
            git("add", "code.txt")
            git("commit", "-qm", "Initial")
            git("switch", "-qc", "task")
            source.write_text("fixed\n")
            git("commit", "-qam", "Fix review finding")
            self.assertEqual(git("status", "--porcelain"), "")

            instruction = next(
                line for line in SKILL.splitlines()
                if line.startswith("1. **Resolve the review prompt**")
            )
            prompt = (EXEC / "references/prompts/external-review.md").read_text()
            for name, text in (("exec skill", instruction), ("review prompt", prompt)):
                commands = re.findall(r"`(git diff[^`]*)`", text)
                self.assertTrue(commands, f"No review command found in {name}")
                for command in commands:
                    with self.subTest(source=name, command=command):
                        args = shlex.split(command.replace("DEFAULT_BRANCH", "main"))
                        self.assertIn("+fixed\n", git(*args[1:]))

    def test_completion_collects_timestamped_and_plain_decisions(self):
        with tempfile.TemporaryDirectory() as work:
            progress = Path(work) / "progress.txt"
            append = ["bash", str(EXEC / "scripts/append-progress.sh"), str(progress)]
            subprocess.run([*append, "task 1: completed"], check=True)
            for marker in ("decision", "deviation"):
                subprocess.run([*append, f"[{marker}] task 1: timestamped"], check=True)
            subprocess.run(
                append,
                input=(
                    "[decision] task 2: plain\n[deviation] task 2: plain\n"
                    "Review finding: quoted [decision] and [deviation] markers.\n"
                ),
                text=True, check=True,
            )
            expression = re.search(r"grep -E '([^']*decision[^']*)'", SKILL)
            self.assertIsNotNone(expression, "No completion collector found")
            result = subprocess.run(
                ["grep", "-E", expression.group(1), str(progress)],
                capture_output=True, text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            entries = [
                re.sub(r"^\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\] ", "", line)
                for line in result.stdout.splitlines()
            ]
            self.assertEqual(entries, [
                "[decision] task 1: timestamped",
                "[deviation] task 1: timestamped",
                "[decision] task 2: plain",
                "[deviation] task 2: plain",
            ])

    def step(self, number):
        return SKILL.split(f"### Step {number}.", 1)[1].split("\n### Step ", 1)[0]

    def test_isolated_worktree_branches_from_origin_default(self):
        section = self.step(2)
        case_a = re.search(r'^\s*- \*\*"Worktree \(isolated\)" \(Case A\)\*\*[^\n]*', section, re.MULTILINE)
        self.assertIsNotNone(case_a, "No Case A worktree instruction found")
        line = case_a.group()
        self.assertIn("`git fetch origin <default>`", line)
        self.assertIn("git rev-list --count origin/<default>..HEAD", line)
        self.assertIn("DIFF_BASE = origin/<default>", line)
        commands = re.findall(r"`(git worktree add[^`]*)`", line)
        self.assertTrue(commands, "No git worktree add command in Case A")
        primary = commands[0]
        self.assertIn("--no-track", primary)
        self.assertTrue(primary.endswith(" origin/<default>"), primary)
        self.assertIn("-b worktree-<name>", primary)
        # fallback to the current HEAD when local <default> is ahead, no origin, or fetch fails
        self.assertIn("fall back to the current `HEAD`", line)
        self.assertIn("`git worktree add .worktrees/<name> -b worktree-<name>`", line)
        for step_num in (7, 9, 12):
            self.assertIn("DIFF_BASE", self.step(step_num))
        self.assertIn("run wrapup to land it", section)

    def test_move_to_worktree_unchanged(self):
        section = self.step(2)
        case_b = re.search(r'^\s*- \*\*"Move to worktree" \(Case B\)\*\*[^\n]*', section, re.MULTILINE)
        self.assertIsNotNone(case_b, "No Case B worktree instruction found")
        line = case_b.group()
        self.assertIn("`git worktree add .worktrees/<name> -b worktree-<name>`", line)
        self.assertNotIn("origin/<default>", line)
        self.assertNotIn("--no-track", line)

    def test_isolated_worktree_command_runs(self):
        with tempfile.TemporaryDirectory() as work:
            env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
                       GIT_AUTHOR_NAME="T", GIT_AUTHOR_EMAIL="t@example.com",
                       GIT_COMMITTER_NAME="T", GIT_COMMITTER_EMAIL="t@example.com")

            def git(cwd, *args):
                return subprocess.run(
                    ["git", *args], cwd=cwd, env=env, check=True,
                    capture_output=True, text=True,
                ).stdout.strip()

            origin = Path(work) / "origin.git"
            seed = Path(work) / "seed"
            clone = Path(work) / "clone"
            git(work, "init", "-q", "--bare", "-b", "master", str(origin))
            git(work, "clone", "-q", str(origin), str(seed))
            (seed / "a.txt").write_text("a\n")
            git(seed, "add", "a.txt")
            git(seed, "commit", "-qm", "base")
            git(seed, "push", "-q", "origin", "master")
            git(work, "clone", "-q", str(origin), str(clone))
            # origin moves ahead of the clone's local master
            (seed / "b.txt").write_text("b\n")
            git(seed, "add", "b.txt")
            git(seed, "commit", "-qm", "ahead")
            git(seed, "push", "-q", "origin", "master")
            ahead = git(seed, "rev-parse", "HEAD")

            line = re.search(r'^\s*- \*\*"Worktree \(isolated\)" \(Case A\)\*\*[^\n]*',
                             self.step(2), re.MULTILINE).group()
            fetch, add = re.findall(r"`(git (?:fetch|worktree add)[^`]*)`", line)[:2]
            for command in (fetch, add):
                args = shlex.split(command.replace("<default>", "master").replace("<name>", "x"))
                git(clone, *args[1:])
            worktree = clone / ".worktrees/x"
            self.assertEqual(git(worktree, "rev-parse", "HEAD"), ahead)
            self.assertEqual(git(worktree, "branch", "--show-current"), "worktree-x")
            upstream = subprocess.run(
                ["git", "rev-parse", "--abbrev-ref", "@{upstream}"], cwd=worktree, env=env,
                capture_output=True, text=True,
            )
            self.assertNotEqual(upstream.returncode, 0, "worktree branch must not track")
            self.assertEqual(git(clone, "branch", "--show-current"), "master")
            self.assertNotEqual(git(clone, "rev-parse", "master"), ahead)

            # DIFF_BASE = origin/master excludes unrelated upstream commit b.txt from branch diff
            (worktree / "feat.txt").write_text("f\n")
            git(worktree, "add", "feat.txt")
            git(worktree, "commit", "-qm", "feature change")
            self.assertEqual(git(worktree, "diff", "--name-only", "origin/master...HEAD"), "feat.txt")
            self.assertIn("b.txt", git(worktree, "diff", "--name-only", "master...HEAD"))

            # fallback 1: local <default> has an unpushed plan commit (make-plan -> exec)
            local_plan_clone = Path(work) / "local-plan"
            git(work, "clone", "-q", str(origin), str(local_plan_clone))
            plans_dir = local_plan_clone / "docs/plans"
            plans_dir.mkdir(parents=True)
            (plans_dir / "20260101-p.md").write_text("# Plan\n")
            git(local_plan_clone, "add", "docs/plans/20260101-p.md")
            git(local_plan_clone, "commit", "-qm", "docs: add p implementation plan")
            ahead_count = int(git(local_plan_clone, "rev-list", "--count", "origin/master..HEAD"))
            self.assertGreater(ahead_count, 0)
            fallback_cmd = re.findall(r"`(git worktree add[^`]*)`", line)[-1]
            fb_args = shlex.split(fallback_cmd.replace("<name>", "plan"))
            git(local_plan_clone, *fb_args[1:])
            self.assertTrue((local_plan_clone / ".worktrees/plan/docs/plans/20260101-p.md").is_file())

            # fallback 2: clone with no origin remote branches from current HEAD
            no_origin = Path(work) / "no-origin"
            git(work, "init", "-q", "-b", "master", str(no_origin))
            (no_origin / "x.txt").write_text("x\n")
            git(no_origin, "add", "x.txt")
            git(no_origin, "commit", "-qm", "init")
            head_sha = git(no_origin, "rev-parse", "HEAD")
            fb_args2 = shlex.split(fallback_cmd.replace("<name>", "local"))
            git(no_origin, *fb_args2[1:])
            self.assertEqual(git(no_origin / ".worktrees/local", "rev-parse", "HEAD"), head_sha)

    def test_completion_suggests_wrapup(self):
        section = self.step(13)
        lines = [l for l in section.splitlines() if l.startswith("- ")]
        final = next(i for i, l in enumerate(lines) if "Report the final line" in l)
        later = "\n".join(lines[final + 1:])
        self.assertIn("run wrapup to ship the patch and clean up", later)
        self.assertIn("worktree mode", later)
        self.assertIn("in-place mode on a feature branch", later)


unittest.main(verbosity=2)
PY
