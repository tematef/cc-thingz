# wrapup skill: ship one patch and clean up

## Overview
- New `workflow:wrapup` skill: turn the current tree's work into a single patch (new commit, amend, or squash), rebase it onto `origin/<default>`, push it to the default branch, then remove the session's own feature branch and worktree.
- Problem: `exec` worktree mode ends with "review and merge" and nothing in the suite lands the work or cleans up `.worktrees/<name>` and its branch. Doing it by hand is repetitive and error-prone (pushing before amending, deleting a branch whose commits are not on `origin`).
- Workflow constraint: one patch per change; amend instead of stacking commits. wrapup never rewrites `origin/<default>`, so pushes are plain fast-forwards (never `--force`).
- Safe alongside parallel `exec` runs in other worktrees: the remote's fast-forward check is the only serialization point; from a worktree wrapup never writes the local `<default>` ref or the main tree's checkout, and it acts only on the tree of its own working directory.
- Success criteria:
  - one wrapup run takes a worktree with uncommitted work to "patch on `origin/<default>`, worktree and branch gone"
  - any stop (declined push, conflict, rejected push, blocked cleanup) can be resumed by running wrapup again
  - two worktrees of the same clone wrapping up in parallel both land, linearly, with no lost commits

## Context (from discovery)
- files/components involved:
  - `plugins/workflow/` (plugin `cc-thingz-workflow`; skills `backlog`, `clarify`, `learn`, `wrong`)
  - `plugins/planning/skills/exec/SKILL.md` Step 2 (worktree isolation: `git worktree add .worktrees/<name> -b worktree-<name>`), Step 13 (completion)
  - `plugins/planning/skills/exec/scripts/detect-vcs.sh`, `detect-branch.sh`, `append-progress.sh`, `init-progress.sh`
  - `plugins/planning/scripts/autonomous-exec-hook.py` (`DANGEROUS_PATTERNS` force_ask list; `ACTIVE_WINDOW_SECONDS = 6h`; `CC_THINGZ_AUTONOMOUS_MARKER` test override)
  - `plugins/planning/references/usage.md`, `README.md` (workflow table)
  - tests: `tests/test-planning-workflow.sh` (exec SKILL assertions), `tests/test-exec-vcs-dispatch.sh` (hermetic git env), `tests/test-resolve-project-dir.sh` (byte-identical copies), `tests/test-headless-fallback.sh`, `tests/test-plugin-layout.sh`
- related patterns found:
  - scripts shared across plugins ship byte-identical; pinned with `cmp -s` over a `COPIES=(...)` list
  - shell tests: `assert_output name expected actual`, temp-dir guard, `results: N passed, M failed`; hermetic git via `export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null`
  - interactive skills (with `ask_question`) carry the byte-identical `## When no one can answer` section as the first `## ` heading
  - exec progress file `/tmp/progress-<plan>.txt`: header lines `Plan: <abs plan path>`, `Branch: <branch>`; completion line `[YYYY-MM-DD HH:MM:SS] completed` (via `append-progress.sh`)
- dependencies identified: bash, git ≥ 2.31 (`rev-parse --path-format=absolute`, `git switch`), coreutils; no `jq`; network only to `origin`

## Development Approach
- **testing approach**: TDD — write the `tests/test-wrapup.sh` scenarios for a phase first, watch them fail, then implement the phase in `wrapup.sh`
- complete each task fully before moving to the next
- make small, focused changes
- **CRITICAL: every task MUST include new/updated tests** for code changes in that task
  - tests are not optional - they are a required part of the checklist
  - write tests for new and modified behavior, success and error scenarios
- **CRITICAL: all tests must pass before starting next task** - no exceptions
- **CRITICAL: update this plan file when scope changes during implementation**
- run tests after each change
- maintain backward compatibility (exec behavior unchanged except the two documented tweaks)

## Testing Strategy
- **unit tests**: `tests/test-wrapup.sh` — throwaway repos per case under `mktemp -d`: a bare `origin.git` (`git init -b master --bare`), clones, `.worktrees/<name>` linked worktrees; no network, no model calls
- **hermetic**: `export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null`, fixed `GIT_AUTHOR_*`/`GIT_COMMITTER_*`, `WRAPUP_PROGRESS_GLOB` pointed into the test's temp dir (never the real `/tmp/progress-*`)
- **hook**: embedded `python3 plugins/planning/scripts/autonomous-exec-hook.py --test` and `tests/test-autonomous-exec-hook.sh`
- **exec text**: `tests/test-planning-workflow.sh`
- repo-wide gates: `for t in tests/test-*.sh; do bash "$t" || echo "FAIL: $t"; done` and `python3 .github/scripts/check-frontmatter.py .`
- no e2e/UI tests in this project

## Progress Tracking
- mark completed items with `[x]` immediately when done
- add newly discovered tasks with ➕ prefix
- document issues/blockers with ⚠️ prefix
- update plan if implementation deviates from original scope
- keep plan in sync with actual work done

## Solution Overview
- **Skill + helper split**: `SKILL.md` is the playbook and owns the judgment work (writing or refreshing the commit message, resolving clear rebase conflicts, asking before the push). `scripts/wrapup.sh <phase>` performs every git mutation in fixed, testable phases. Each phase recomputes state from git, so any phase can be re-run after a stop.
- **Phases**: `preflight` → `commit --message-file F` → `ship` → `cleanup`. `preflight` reports `status: ready | landed`; `landed` (branch tip already in `origin/<default>`) sends the skill straight to `cleanup`, which is the resume path after a blocked cleanup.
- **Patch rule**: the patch is `origin/<default>..HEAD`. ahead=0 → new commit; ahead=1 → amend; ahead>1 → squash to one (`reset --soft $(merge-base HEAD origin/<default>)` + commit). `preflight` lists the ahead commits so the skill shows them before squashing (catches unpushed local `<default>` commits an in-place branch inherited).
- **Concurrency model**:
  - landing = `git push --porcelain origin HEAD:refs/heads/<default>`; the server rejects non-fast-forwards atomically (compare-and-swap); on a non-fast-forward or remote ref-lock rejection: fetch, rebase, retry (max 3)
  - every fetch goes through one `fetch_default` helper that retries on `cannot lock ref` (sibling worktrees share `refs/remotes/origin/*`)
  - from a worktree, the local `<default>` ref and the main tree's checkout are never touched; the report says how far local `<default>` is behind `origin`
  - wrapup only acts on the tree of its own working directory — it takes no path or branch argument and never lists or cleans other worktrees
  - branch deletion is checked: `git update-ref -d refs/heads/<branch> <verified-sha>` deletes only if the ref still points at the commit verified to be in `origin/<default>`
  - worktree removal uses plain `git worktree remove` (no `--force`): dirty or untracked files block it; ignored files (e.g. `.revmux/tasks/`, `.env`, venvs) are deleted and reported beforehand
  - refuses while an exec run on this branch in this repo is in progress (recent progress file without its completion line)
- **Push confirmation, two layers**: `SKILL.md` asks via `ask_question` before `ship` (headless/subagent sessions stop after `commit`), and the autonomous-exec hook gets a `DANGEROUS_PATTERNS` entry for `wrapup.sh … ship`, so the push is force-asked even in Tier 2 (subagents, active exec marker).
- **Out of scope**: feature branches that were themselves pushed to `origin/<branch>` (the remote branch is left alone; `preflight` reports `remote_branch: true` so the report can mention it); bare-repo setups; hg.

## Technical Details
- **Location**: `plugins/workflow/skills/wrapup/scripts/wrapup.sh`; copies `detect-vcs.sh`, `detect-branch.sh` byte-identical to `plugins/planning/skills/exec/scripts/`.
- **Output**: every phase prints one JSON object on stdout (hand-built with a small `json_escape` helper; no `jq`); every non-zero exit includes `"reason"`; diagnostics on stderr.
- **Exit codes**: `0` ok · `1` usage/internal error · `2` refused (precondition failed) · `3` rebase conflict (rebase left in progress; JSON lists `files`) · `4` push rejected for a non-retryable reason or retries exhausted · `5` commit hook failed (tree and HEAD unchanged).
- **Helpers**:
  - `fetch_default`: `git fetch origin <default>`; on `cannot lock ref`, sleep 1 and retry (max 3)
  - `exec_running <branch>`: any file matching `${WRAPUP_PROGRESS_GLOB:-/tmp/progress-*.txt}` with mtime < 6h whose header has `Branch: <branch>`, whose `Plan:` path lies under this repo's `main_tree` or `worktree_path`, and that has no line matching `^(\[[^]]*\] )?completed$` or `^Completed:`; prints the blocking file path
- **`preflight`** JSON: `{"status":"ready|landed","vcs","place":"worktree|feature|default","branch","default","main_tree","worktree_path","ahead","ahead_log":[…subjects],"behind","dirty","head_subject","remote_branch"}` (note: `exec_running` and `progress_file` omitted on success since an active exec run refuses earlier)
  - paths: `git rev-parse --path-format=absolute --git-dir --git-common-dir --show-toplevel`; place = `worktree` when git-dir ≠ common-dir, else `default` when `branch == default`, else `feature`; `main_tree` = first entry of `git worktree list --porcelain`
  - `fetch_default` first; `ahead`/`behind` against `origin/<default>`
  - `status=landed` when `ahead=0`, clean, `place≠default`, and `git merge-base --is-ancestor HEAD origin/<default>`
  - refusals (exit 2): `vcs != git`; detached HEAD; rebase/merge/cherry-pick in progress (`rebase-merge`, `rebase-apply`, `MERGE_HEAD`, `CHERRY_PICK_HEAD` in git-dir); no `origin` remote; bare main repo (first `worktree list` entry is `bare`); nothing to ship (`ahead=0`, clean, `place=default`); `exec_running` (reason names the progress file and says to delete it if the run is dead)
- **`commit --message-file F`**:
  - lint `F`: non-empty header ≤ 72 chars; blank line 2 when a body exists; body lines ≤ 72 chars except trailer lines (`^[A-Za-z-]+: `) and lines that are only a URL (exit 2 with offending line numbers)
  - `git add -A`; ahead=0 → `git commit -F F`; ahead=1 → `git commit --amend -F F` (message-only amend allowed on a clean tree); ahead>1 → `orig=$(git rev-parse HEAD)`, `git reset --soft $(git merge-base HEAD origin/<default>)`, `git commit -F F`; on commit failure `git reset --soft "$orig"` (no commits lost) and exit 5
  - never `--no-verify`
  - JSON: `{"status":"committed","mode":"new|amend|squash","sha","squashed":N}`
- **`ship`**:
  - refuse unless `ahead == 1` and clean
  - loop up to 3 attempts:
    1. `fetch_default`; `git rebase origin/<default>` (conflict → exit 3, rebase left in progress)
    2. after rebase `ahead == 0` (identical change already upstream) → `{"status":"already-landed"}`, exit 0
    3. `git push --porcelain origin HEAD:refs/heads/<default>`; classify the status line with fixed-string matches (`grep -F`): retry on `[rejected]` with `fetch first` / `non-fast-forward`, and on `[remote rejected]` with `cannot lock ref` / `failed to update ref` / `incorrect old value`
    4. any other failure: `fetch_default`; if `git merge-base --is-ancestor HEAD origin/<default>` the push landed (client-side error only) → success; else exit 4
  - success JSON: `{"status":"shipped","sha","attempts","local_default_behind":N}` (`N` = `rev-list --count <default>..origin/<default>` when local `<default>` exists)
- **`cleanup`**:
  - `place=default` → `{"status":"nothing-to-clean"}`, exit 0
  - refuse if `exec_running`; `fetch_default`; `sha=$(git rev-parse <branch>)`; refuse unless `git merge-base --is-ancestor "$sha" origin/<default>`
  - worktree: list ignored files that will be deleted (`git -C "$worktree_path" status --porcelain --ignored`, `!!` lines) into the JSON; `cd "$main_tree"`; `git -C "$main_tree" worktree remove "$worktree_path"` (no `--force`; on failure exit 2 with the worktree's `status --porcelain`, e.g. untracked files or submodules)
  - feature in main tree: refuse if dirty; refuse if `<default>` is checked out in another worktree; `git switch <default>` (the local `<default>` may be behind; reported)
  - then `git update-ref -d refs/heads/<branch> "$sha"`; `git config --remove-section branch.<branch>` (errors ignored)
  - JSON: `{"status":"cleaned","removed_worktree","deleted_branch","deleted_ignored":[…],"cwd":"<main_tree>","local_default_behind":N}`
- **Hook pattern**: add to `DANGEROUS_PATTERNS` in `autonomous-exec-hook.py`: `re.compile(r"\bwrapup\.sh\b[^\n;&|]*\bship\b")`.
- **SKILL.md flow**:
  1. `preflight`; on `landed` go to step 5
  2. if dirty or `ahead≠1`: show `ahead_log`, write the message to `<artifact-dir>/scratch/wrapup-msg.txt`, run `commit`
  3. show subject + `git show --stat HEAD`; `ask_question` "Push <sha> to origin/<default>?" (headless: stop here)
  4. `ship`; on exit 3 resolve clear conflicts, `git add`, `GIT_EDITOR=true git rebase --continue`, re-run `ship`; otherwise `git rebase --abort` and stop
  5. `cleanup`; report (sha, mode, attempts, removed items, deleted ignored files, local `<default>` behind count, leftover `origin/<branch>` if any)
- **Message rules (SKILL.md)**: follow an installed commit-message skill (e.g. `commit-author`) when present, else Conventional Commits + `writing-style`; amend keeps the subject when the new diff fits its scope, rewrites subject/body when it adds a different concern; squash starts from the first commit's subject, merges bodies, unions trailers without duplicates; never drop `Change-Id:`/`Link:` trailers.

## What Goes Where
- **Implementation Steps** (`[ ]` checkboxes): script, tests, hook pattern, SKILL.md, exec tweaks, docs — all in this repo
- **Post-Completion** (no checkboxes): first real wrapup runs on live exec worktrees

## Implementation Steps

### Task 1: Scaffold wrapup skill, shared helpers and hermetic test harness

**Files:**
- Create: `plugins/workflow/skills/wrapup/scripts/wrapup.sh`
- Create: `plugins/workflow/skills/wrapup/scripts/detect-vcs.sh` (copy)
- Create: `plugins/workflow/skills/wrapup/scripts/detect-branch.sh` (copy)
- Create: `tests/test-wrapup.sh`

- [x] write `tests/test-wrapup.sh` harness: hermetic env (`GIT_CONFIG_GLOBAL=/dev/null`, `GIT_CONFIG_SYSTEM=/dev/null`, fixed author/committer, `WRAPUP_PROGRESS_GLOB` under the temp dir), `assert_output`, temp-dir guard, `make_origin` (`git init -b master --bare` + seed commit), `make_clone`, `make_worktree <clone> <name>`, cleanup trap, `results:` summary
- [x] write drift test: wrapup copies of `detect-vcs.sh`/`detect-branch.sh` are `cmp -s` identical to `plugins/planning/skills/exec/scripts/` (fails first)
- [x] write usage test: no/unknown phase → exit 1 with usage on stderr (fails first)
- [x] copy the two helpers byte-identical; create `wrapup.sh` skeleton (phase dispatch, `json_escape`, exit-code constants, usage)
- [x] run `bash tests/test-wrapup.sh` and `bash tests/test-plugin-layout.sh` - must pass before task 2

### Task 2: preflight phase with fetch and exec-running helpers

**Files:**
- Modify: `plugins/workflow/skills/wrapup/scripts/wrapup.sh`
- Modify: `tests/test-wrapup.sh`

- [x] write tests for place detection — `default`, `feature`, `worktree` — each also run **from a subdirectory**, asserting `place`, `main_tree`, `worktree_path`, `ahead`, `ahead_log`, `behind`, `dirty`; `status=landed` for a worktree whose tip is already in `origin/master`
- [x] write tests for refusals (exit 2 + `reason`): hg repo (skip when `hg` missing), detached HEAD, rebase in progress, no `origin`, bare main repo, nothing to ship on `master`
- [x] write `exec_running` tests: matching progress file blocks (reason names it); not blocked once `[ts] completed` is appended; not blocked when `Plan:` points to another repo; not blocked when mtime is older than 6h (`touch -d`)
- [x] implement `fetch_default`, `exec_running` and `preflight` per Technical Details
- [x] run `bash tests/test-wrapup.sh` - must pass before task 3

### Task 3: commit phase (new / amend / squash)

**Files:**
- Modify: `plugins/workflow/skills/wrapup/scripts/wrapup.sh`
- Modify: `tests/test-wrapup.sh`

- [x] write tests: ahead=0 dirty → 1 new commit; ahead=1 dirty → still 1 ahead, content amended, `mode=amend`; ahead=1 clean → message-only amend; ahead=3 → squashed to 1, `squashed=3`, tree equals the pre-squash tree; untracked files included
- [x] write lint tests: header > 72, body line > 72, missing blank line → exit 2, no commit; long `Link:` trailer and URL-only line accepted
- [x] write hook-failure test: failing pre-commit hook on squash → exit 5, HEAD restored to the original sha, all 3 commits still reachable from the branch
- [x] implement `commit` per Technical Details
- [x] run `bash tests/test-wrapup.sh` - must pass before task 4

### Task 4: ship phase — rebase, push and verify

**Files:**
- Modify: `plugins/workflow/skills/wrapup/scripts/wrapup.sh`
- Modify: `tests/test-wrapup.sh`

- [x] write tests: plain fast-forward from a worktree → origin `master` == HEAD; origin moved ahead (push from another clone) → rebased and shipped, **local `master` sha and main-tree checkout unchanged**, `local_default_behind` reported; identical change already upstream → `already-landed`; refuses when ahead≠1 or dirty
- [x] write conflict test: conflicting change on origin → exit 3, rebase in progress, conflicted file listed; after resolving + `GIT_EDITOR=true git rebase --continue` a re-run ships; separately, after `git rebase --abort` HEAD equals the pre-ship sha
- [x] write rejection test: server `pre-receive` hook exits 1 → exit 4, local commit intact
- [x] implement `ship` (single attempt path + `--porcelain` classification + ancestor check before exit 4) per Technical Details
- [x] run `bash tests/test-wrapup.sh` - must pass before task 5

### Task 5: ship retry under concurrent pushes

**Files:**
- Modify: `plugins/workflow/skills/wrapup/scripts/wrapup.sh`
- Modify: `tests/test-wrapup.sh`

- [x] write test (a): one-shot `pre-push` hook pushes from another clone → first push rejected as non-fast-forward, `attempts=2`, shipped (⚠️ git reports this race as `[remote rejected] (incorrect old value provided)`, not non-fast-forward: pre-push runs after the ref advertisement; both are retried. ➕ also added an always-racing hook test: retries exhausted → exit 4, `attempts=3`, commit intact, re-run ships)
- [x] write test (b): **two worktrees of the same clone** run `ship` in parallel (`&` + `wait`) → both patches on origin, linear history, nothing lost; repeat 5 times to catch ref-lock races
- [x] write test (c): two clones run `ship` in parallel → both land
- [x] implement the retry loop (max 3) with remote ref-lock rejections retried and `fetch_default` used for every fetch
- [x] run `bash tests/test-wrapup.sh` - must pass before task 6

### Task 6: cleanup phase (own tree only)

**Files:**
- Modify: `plugins/workflow/skills/wrapup/scripts/wrapup.sh`
- Modify: `tests/test-wrapup.sh`

- [x] write tests: shipped worktree → `.worktrees/x` gone, branch ref and `branch.x.*` config gone, `cwd` = main tree, main-tree checkout and local `master` untouched, ignored files listed in `deleted_ignored`; feature branch in main tree → switched to `master`, branch deleted; `place=default` → `nothing-to-clean`
- [x] write refusal tests: untracked file in the worktree → exit 2, worktree and branch kept; branch not in `origin/master` → exit 2; exec running → exit 2; feature cleanup while `master` is checked out in another worktree → exit 2 (➕ also: modified tracked file in a worktree, and uncommitted tracked changes on a main-tree feature branch → exit 2)
- [x] write resume test: ship OK → cleanup refused (untracked) → remove the file → `preflight` says `landed` → `cleanup` → cleaned
- [x] implement `cleanup` per Technical Details (checked `update-ref -d` with the verified sha; no test-only seams) (refusals that list blocking files carry them in a `files` array; for a main-tree feature branch only tracked changes count as dirty — untracked files survive `git switch`, which itself refuses to overwrite one)
- [x] run `bash tests/test-wrapup.sh` - must pass before task 7
- ⚠️ found outside this task: `.worktrees/` is not gitignored, so in a main tree that has exec worktrees, `preflight`/`ship` see `?? .worktrees/` as dirty, and `commit` (`git add -A`) would stage each linked worktree as an embedded-repo gitlink. Affects only `place=feature|default`; worktree mode is fine. Needs a fix (e.g. exclude `.worktrees/` in the commit/dirty checks, or have exec add it to `.git/info/exclude`) → fixed in Task 6a

### Task 6a: ➕ exclude linked worktrees from dirty checks and staging

**Files:**
- Modify: `plugins/workflow/skills/wrapup/scripts/wrapup.sh`
- Modify: `tests/test-wrapup.sh`

- [x] write tests (repo where `.worktrees/` is NOT ignored, with a sibling linked worktree under `.worktrees/x`): on `place=default` and `place=feature`, `preflight` reports `dirty=false` when the only untracked entry is `.worktrees/`; `commit` does not stage any gitlink for `.worktrees/x` (assert `git ls-tree -r HEAD` has no mode 160000 entry, and `git diff --cached` is empty after commit); `ship` and `cleanup` dirty checks ignore it too
- [x] write a test that a linked worktree placed elsewhere inside the tree (e.g. `tmpwt/`) is also excluded, since exclusion is derived from `git worktree list --porcelain`, not a hard-coded name
- [x] implement: one helper (e.g. `worktree_excludes`) that lists every linked worktree path from `git worktree list --porcelain` lying under the current `--show-toplevel` (excluding the current tree itself) as `:(exclude)<relpath>` pathspecs; use it in every `git status --porcelain` dirty check and in `git add -A` (`git add -A -- . <excludes>`) (done as `worktree_excludes` plus a `tree_git` wrapper that appends `:/ :(top,exclude,literal)<relpath>…`; `top` keeps it right from a subdirectory, `literal` guards glob characters; a stray file under `.worktrees/` still counts as dirty)
- [x] keep behaviour unchanged in worktree mode and when no nested worktrees exist
- [x] run `bash tests/test-wrapup.sh` - must pass before task 7

### Task 7: force-ask wrapup ship in the autonomous-exec hook

**Files:**
- Modify: `plugins/planning/scripts/autonomous-exec-hook.py`
- Modify: `tests/test-autonomous-exec-hook.sh` (only if it enumerates patterns — it does not; unchanged)

- [x] write embedded `--test` cases: `bash ~/.gemini/config/plugins/workflow/skills/wrapup/scripts/wrapup.sh ship` → force_ask in Tier 2 (inside `.worktrees/`); `wrapup.sh preflight`, `wrapup.sh commit --message-file f`, `wrapup.sh cleanup` → not force-asked
- [x] add `re.compile(r"\bwrapup\.sh\b[^\n;&|]*\bship\b")` to `DANGEROUS_PATTERNS` (keep Python 3.9 compatible)
- [x] run `python3 plugins/planning/scripts/autonomous-exec-hook.py --test` and `bash tests/test-autonomous-exec-hook.sh` - must pass before task 8

### Task 8: wrapup SKILL.md playbook

**Files:**
- Create: `plugins/workflow/skills/wrapup/SKILL.md`
- Modify: `tests/test-wrapup.sh`

- [x] write SKILL.md: frontmatter (`name: wrapup`, description with triggers "wrapup", "wrap up", "ship it", "land this", "finish the branch"; `allowed-tools` incl. `run_command`, `write_to_file`, `view_file`, `ask_question`), byte-identical `## When no one can answer` section first, the 5-step flow and message rules from Technical Details, explicit push confirmation before `ship`, `landed` → cleanup resume path
- [x] add hard rules: own tree only; never `--force`, `--no-verify`, `branch -D`, `worktree remove --force`; push only via `wrapup.sh ship`; `GIT_EDITOR=true` for `rebase --continue`; on headless stop after `commit`; warn that ignored files in the worktree are deleted
- [x] add tests in `tests/test-wrapup.sh`: every `wrapup.sh <phase>` named in SKILL.md is implemented; the script path in SKILL.md resolves to the shipped file
- [x] run `bash tests/test-headless-fallback.sh`, `python3 .github/scripts/check-frontmatter.py .`, `bash tests/test-wrapup.sh` - must pass before task 9

### Task 9: exec integration tweaks

**Files:**
- Modify: `plugins/planning/skills/exec/SKILL.md`
- Modify: `tests/test-planning-workflow.sh`

- [x] Step 2 Case A ("Worktree (isolated)"): `git fetch origin <default>` then `git worktree add --no-track .worktrees/<name> -b worktree-<name> origin/<default>`; fall back to the current HEAD when there is no `origin` or the fetch fails. Case B ("Move to worktree") unchanged
- [x] Step 13: after the final report line, suggest "run wrapup to ship the patch and clean up" (worktree mode and in-place feature branch)
- [x] add tests in `tests/test-planning-workflow.sh`: Case A command contains `--no-track` and `origin/<default>`; Step 13 mentions `wrapup`
- [x] run `bash tests/test-planning-workflow.sh` and `bash tests/test-headless-fallback.sh` - must pass before task 10

### Task 10: Verify acceptance criteria
- [x] verify all requirements from Overview are implemented (patch rule, no force, local default untouched from worktrees, own tree only, checked deletion, two-layer push confirmation) (➕ covered in `tests/test-wrapup.sh` "acceptance" sections: end-to-end run with a sibling worktree kept, no path/branch arguments, a behavioral checked-deletion test via a `post-checkout` hook that moves the branch, static no-force / push-refspec / `update-ref -d <sha>` invariants, SKILL.md asks before `ship` and stops headless, and the hook force-asks exactly the SKILL.md `ship` command)
- [x] verify every resume path: decline push → re-run skips `commit`; conflict → continue → re-run `ship`; cleanup blocked → fix → re-run → `landed` → cleaned (decline push: "acceptance" re-run preflight `ready`/`ahead=1`/`dirty=false` + SKILL.md skip rule; conflict: "ship: rebase conflict"; cleanup: "cleanup: resume")
- [x] run full test suite: `for t in tests/test-*.sh; do bash "$t" || echo "FAIL: $t"; done`
- [x] run embedded hook tests: `python3 plugins/planning/scripts/autonomous-exec-hook.py --test`
- [x] run `python3 .github/scripts/check-frontmatter.py .`

### Task 11: [Final] Update documentation
- [x] README.md: add `wrapup` row to the workflow table and a short note on the model (one patch, own tree only, local `<default>` untouched from worktrees, no force, ignored files deleted on cleanup); mention the new hook pattern in the Hooks section
- [x] `plugins/planning/references/usage.md`: worktrees now branch from `origin/<default>` with `--no-track`; completion suggests `wrapup`
- [x] update `.agents/AGENTS.md` only if a new convention emerged (no new convention: wrapup rules are skill-specific and live in its SKILL.md; AGENTS.md unchanged)
- [ ] move this plan to the `completed/` directory next to it (⚠️ deferred: the exec harness moves it at completion)

## Post-Completion
*Items requiring manual intervention or external systems - no checkboxes, informational only*

**Manual verification**:
- run wrapup at the end of a real `exec` worktree session on `tematef/cc-thingz` and confirm the worktree, branch and push result
- run two exec worktrees in parallel and wrap both up back-to-back; confirm linear history on `origin/master`
- headless check: `jet -p "wrapup"` in a dirty worktree stops after `commit` without pushing
