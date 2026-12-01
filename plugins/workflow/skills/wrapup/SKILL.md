---
name: wrapup
description: Ship the current tree's work as one patch and clean up after it. Turns uncommitted work and any commits ahead of origin/<default> into a single commit (new, amend or squash), rebases it onto origin/<default>, pushes it to the default branch as a plain fast-forward after an explicit confirmation, then removes this session's own worktree and feature branch. Use when the user says "wrapup", "wrap up", "ship it", "land this", "finish the branch", or when an exec worktree run is done and its patch should land. Acts only on the tree it runs in.
allowed-tools: view_file, write_to_file, replace_file_content, run_command, ask_question
---

# Wrapup

One change, one patch: wrapup lands the work of the tree it runs in on `origin/<default>` and then removes that
tree's own feature branch and worktree. The judgment work — the commit message, clear rebase conflicts, the push
confirmation — is yours; every git mutation goes through the helper script, in fixed phases.

## When no one can answer

If the `ask_question` tool is missing, or you run as a subagent or a headless (`-p`) session where the user cannot reply, do not ask in plain text and stop. Wherever this skill says to ask, pick the option marked recommended (otherwise the first option, or the answer the context makes most likely), state the choice and the reason in one line, and carry on to the deliverable. If that option would delete, push, or discard work, pick the safer option instead.

## Headless sessions

For wrapup the safer option is fixed: **in a headless or subagent session, stop after step 2 (`commit`)**. Do not
run `ship` or `cleanup`, even when preflight reports `landed`; report the commit (or the landed state) and tell the
user to run wrapup interactively to push and clean up.

## The helper

```bash
bash ~/.gemini/config/plugins/workflow/skills/wrapup/scripts/wrapup.sh <phase> [args]
```

Run it with `run_command` from the tree being wrapped up (the session's workspace directory). It takes no path or
branch argument: it acts only on the tree of its working directory and never lists or touches other worktrees, so
it is safe while other `exec` runs work in sibling worktrees.

Every phase prints one JSON object on stdout (read it; diagnostics go to stderr) and recomputes its state from git,
so any phase can be re-run after a stop.

| Phase | Does | Success JSON `status` |
| :---- | :--- | :-------------------- |
| `wrapup.sh preflight` | fetches `origin/<default>`, inspects the tree | `ready` or `landed` |
| `wrapup.sh commit --message-file F` | turns the work into one patch: ahead 0 → new commit, ahead 1 → amend, ahead > 1 → squash | `committed` (`mode`: `new` / `amend` / `squash`, `sha`, `squashed`) |
| `wrapup.sh ship` | rebases onto `origin/<default>` and pushes `HEAD:refs/heads/<default>`; retries up to 3 times when a concurrent push wins | `shipped` (`sha`, `attempts`, `local_default_behind`) or `already-landed` |
| `wrapup.sh cleanup` | removes this tree's worktree (or switches a main-tree feature branch back to `<default>`) and deletes the branch, only once its tip is in `origin/<default>` | `cleaned` (`removed_worktree`, `deleted_branch`, `deleted_ignored`, `cwd`, `local_default_behind`) or `nothing-to-clean` |

`preflight` fields: `status`, `vcs`, `place` (`worktree` / `feature` / `default`), `branch`, `default`,
`main_tree`, `worktree_path`, `ahead`, `ahead_log` (subjects of the commits ahead, oldest first), `behind`, `dirty`,
`head_subject`, `remote_branch`.

Exit codes:

| Code | Meaning | What to do |
| :--- | :------ | :--------- |
| 0 | ok | next step |
| 1 | usage or internal error | report `reason` and stop |
| 2 | refused — a precondition failed (`status: refused`, `reason`; `files` lists blocking files when there are any; a lint refusal lists `lines`) | act on `reason` (see the flow), otherwise report it and stop |
| 3 | rebase conflict (`status: conflict`, `files`); the rebase is left in progress | step 4 |
| 4 | push rejected for a non-retryable reason, or retries exhausted (`status: rejected`, `reason`, `attempts`, `output`); the local commit is intact | report `reason` and `output` and stop; re-running wrapup later resumes at `ship` |
| 5 | a commit hook failed (`reason` carries the hook output); tree, index, and HEAD are restored, no commits lost | fix what the hook reports, re-run `commit`; never `--no-verify` |

## Flow

### 1. Preflight

Run `wrapup.sh preflight`.

- `status: landed` — the branch tip is already in `origin/<default>` (either a previous run shipped it and cleanup was
  blocked/skipped, or the branch has no commits of its own). In a headless or subagent session, report it and stop
  (see **Headless sessions**). Otherwise, confirm before deleting:
  - If `place` is `worktree`: run `git status --porcelain --ignored` and list any `!!` ignored files that will be
    deleted with the worktree, then `ask_question` ("Remove worktree `<worktree_path>` and delete branch `<branch>`?";
    options: `"Clean up (Recommended)"`, `"Keep worktree — stop here"`).
  - If `place` is `feature`: `ask_question` ("Switch back to `<default>` and delete branch `<branch>`?"; options:
    `"Clean up (Recommended)"`, `"Keep branch — stop here"`).
  - Run step 5 (`cleanup`) only if confirmed; otherwise stop.
- exit 2 — report `reason` and stop. Typical: not git, detached HEAD, a rebase/merge/cherry-pick in progress, no
  `origin`, a bare main repository, linked worktree with `<default>` checked out, nothing to ship on `<default>`, or an
  `exec` run on this branch still in progress (the reason names its progress file; delete that file only if the user
  confirms the run is dead).
- `status: ready` — continue. When `ahead` ≥ 1, review `ahead_log`: if any commit ahead is not this session's work
  (e.g. unpushed local `<default>` commits an in-place branch inherited), stop and tell the user instead of amending,
  squashing, or shipping them. If `ahead` is 1 and `dirty` is false, the patch already exists (e.g. a previous run
  stopped at the push question): inspect `git log -1 --format=%B` — if it meets **Message rules**, stop and report
  the commit in a headless or subagent session (see **Headless sessions**) or skip to step 3 interactively;
  otherwise go to step 2 to reword it.

### 2. Commit

Needed when `dirty` is true, `ahead` ≠ 1, or an `ahead` = 1 message needs rewording.

1. When `ahead` > 1, show the `ahead_log` subjects so the user sees what will be squashed into one commit.
2. Write the commit message (see **Message rules**) with `write_to_file` to
   `<artifact-dir>/scratch/wrapup-msg.txt` — your artifact directory, never inside the repository (`commit` stages
   everything in the tree with `git add -A` and refuses a message file inside the tree).
3. Run `wrapup.sh commit --message-file <artifact-dir>/scratch/wrapup-msg.txt`.
   - exit 2 with `lines` — the message failed the lint (header ≤ 72 chars, blank line 2 before a body, body lines
     ≤ 72 chars except trailers in the final paragraph and URL-only lines); fix those lines and re-run.
   - exit 5 — a commit hook failed; fix what it reports in the tree and re-run `commit`.

Headless or subagent session: stop here and report the commit (`mode`, `sha`, subject) — see **Headless sessions**.

### 3. Confirm the push

Headless or subagent session: stop before `ask_question` and `ship` even when step 2 was skipped — see **Headless
sessions**.

Show the commit subject and `git show --stat HEAD`. When `place` is `worktree`, also run
`git status --porcelain --ignored` and list its `!!` entries: those ignored files are deleted with the worktree at
cleanup. Then `ask_question`:

- question: "Push `<short-sha>` to origin/`<default>`?"
- options: "Push and clean up (Recommended)", "Don't push — stop here"

On "Don't push", stop and report: the commit stays local, and running wrapup again resumes at this question. Never
run `ship` without this confirmation; when the `planning` plugin is installed, its `autonomous-exec-hook` also
force-asks `wrapup.sh ship`.

### 4. Ship

Run `wrapup.sh ship`.

- `status: shipped` — go to step 5.
- `status: already-landed` — the identical change was already on `origin/<default>`; go to step 5.
- exit 3 (conflict) — open the files in `files`. If the resolution is clear (both sides' intent is evident and
  compatible), resolve the markers, `git add` the files, run `GIT_EDITOR=true git rebase --continue`, then re-run
  `wrapup.sh ship`. If it is not clear, run `git rebase --abort` (HEAD returns to the pre-ship commit), report the
  conflicting files and stop.
- exit 2 — if `reason` says the tree is dirty or not exactly one commit ahead, go back to step 2; otherwise (e.g.
  `git fetch` failed) report `reason` and stop.
- exit 4 — report `reason` and `output` and stop (e.g. a server hook rejected the push).

### 5. Cleanup

Run `wrapup.sh cleanup`.

- `status: cleaned` — in worktree mode the worktree directory is gone: run any further command from the `cwd` in
  the JSON (the main tree). The local `<default>` ref and the main tree's checkout were not touched.
- `status: nothing-to-clean` — the work was on `<default>` itself; nothing to remove.
- exit 2 — report `reason` and `files` and stop. Typical: untracked or modified files in the worktree, uncommitted
  tracked changes on a main-tree feature branch, `<default>` checked out in another worktree, or the branch not in
  `origin/<default>` yet. Once the user has dealt with them, running wrapup again finds `status: landed` and
  resumes here.

Then report in a few lines:

- the shipped `sha` and subject, the commit `mode`, the push `attempts`
- the removed worktree and the deleted branch
- `deleted_ignored`: ignored files that went with the worktree, if any
- `local_default_behind`: when > 0, the local `<default>` is that many commits behind `origin/<default>`
  (wrapup never moves it from a worktree or a feature branch; `git -C <main_tree> pull --ff-only` updates it)
- when preflight reported `remote_branch: true`: `origin/<branch>` still exists and was left alone

## Message rules

- If a commit-message skill is installed (e.g. `commit-author`), follow it. Otherwise write a Conventional Commits
  message (`type(scope): subject`) in the direct, brief `writing-style`: the body says why, not what.
- **new** (`ahead` 0): describe the whole change.
- **amend** (`ahead` 1): start from the existing message (`git log -1 --format=%B`). Keep the subject when the new
  diff fits its scope; rewrite subject and body when it adds a different concern.
- **squash** (`ahead` > 1): start from the first commit's subject, merge the bodies, and union the trailers without
  duplicates.
- Never drop `Change-Id:` or `Link:` trailers, nor any other trailer the existing commits carry.

## Hard rules

- **Own tree only.** Run the helper from this session's tree; never point it at, list, or clean other worktrees or
  branches.
- **Push only through `wrapup.sh ship`**, and only after the step 3 confirmation. No direct `git push`.
- **Never** use `--force` (of any kind), `--no-verify`, `git branch -D`, or `git worktree remove --force`. A
  refusal is the answer; report it.
- **Rebase continues non-interactively**: `GIT_EDITOR=true git rebase --continue`.
- **Headless or subagent session: stop after `commit`.**
- **Ignored files are deleted with the worktree.** `cleanup` lists them in `deleted_ignored` (e.g. `.env`,
  virtualenvs, `.revmux/tasks/`); list them in the push confirmation (step 3) and again in the report.
