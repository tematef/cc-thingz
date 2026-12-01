# Planning Plugin Usage

The planning plugin has three components: make-plan (plan creation skill), exec (autonomous execution skill), and plan-review (quality review agent).

Upstream ships plan creation as the Claude Code slash command `/planning:make` (`commands/make.md`). AGY plugins do not load a `commands/` directory, so this fork ports it to the `make-plan` skill.

## Make — `make-plan` skill

### Triggers
- "make a plan for <description>", "create a plan", "plan this feature", "/planning:make <description>" — create an implementation plan
- activated by brainstorm when user picks "Write plan"
- not AGY's built-in `/plan` mode, which writes the conversation artifact `implementation_plan.md` instead; exec can run either file

### Workflow
1. **Step 0** — parses intent (feature, bug fix, refactor, migration) and explores codebase for context
2. **Step 1** — asks focused questions one at a time: goal, scope, constraints, testing approach, title
3. **Step 1.5** — proposes 2-3 implementation approaches with trade-offs (skipped if obvious)
4. **Step 2** — creates plan file at `<plans-dir>/yyyymmdd-<task-name>.md` (see [Where plans live](#where-plans-live))
5. **Step 3** — offers next steps: interactive review, auto review, implement, or done

### Examples
```
make a plan to add user authentication
make a plan to fix the race condition in the connection pool
make a plan to refactor the middleware stack
add my Go testing rules to user-level planning rules
```

### Plan File Structure
- Overview, Context, Development Approach, Testing Strategy
- Implementation Steps with `### Task N:` sections
- Each task has `**Files:**` block and `[ ]` checkboxes
- Progress tracking with `[x]`, `➕`, `⚠️` markers

## Exec — `/planning:exec`

### Triggers
- `/planning:exec [plan-file]` — execute a plan autonomously
- "exec", "execute plan", "run plan"

### Workflow
1. Resolves plan file (from argument or picks from `<plans-dir>`)
2. Asks about worktree isolation (worktree vs current directory)
3. Creates a feature branch
4. Executes tasks sequentially — one subagent per task, commits after each
5. Runs multi-phase review: comprehensive (iteration 1) then critical re-check loop → code smells → external review → critical-only
6. Optional finalize: rebase and squash commits
7. Stats summary: aggregate per-phase tokens/duration + git diff stats and report
8. Completion: moves the plan to `completed/` and, when the work sits on a feature branch (worktree mode, or in-place on a feature branch), suggests running `wrapup` to ship the patch and clean up. exec never runs wrapup or pushes itself.

### Worktree mode
- **Worktree (isolated)** — started from the default branch: exec runs `git fetch origin <default>` and checks `git rev-list --count origin/<default>..HEAD`. When local `<default>` has no unpushed commits, it runs `git worktree add --no-track .worktrees/<name> -b worktree-<name> origin/<default>`, so the branch starts from what is actually on `origin` (reviews and stats then diff against `origin/<default>`). `--no-track` keeps the branch from tracking `origin/<default>`, so a plain `git push` cannot land it by accident. When local `<default>` has unpushed commits (such as a plan just committed by `make-plan`), or when there is no `origin` remote or the fetch fails, the worktree branches from the current `HEAD` instead.
- **Move to worktree** — started from a feature branch: the worktree copies that branch as-is (current HEAD, no fetch).
- The main working directory is never touched. When the run is done, `wrapup` (workflow plugin) squashes the branch into one patch, pushes it to `origin/<default>` after confirmation, and removes the worktree and branch.

### Configuration
Set via `userConfig` in plugin.json (prompted at install):

| Key | Default | Description |
|-----|---------|-------------|
| `external_review_cmd` | *(empty — falls back to llm)* | external review tool command; prompt appended as final argv, findings on stdout |
| `task_retries` | `1` | retries for failed tasks |
| `review_iterations` | `5` | max fix-and-recheck cycles |
| `external_review_iterations` | `10` | max external review iterations |
| `finalize_enabled` | `true` | run rebase + squash phase |

### Where plans live
`scripts/resolve-project-dir.sh docs/plans` is the single source for the plans directory; make-plan, exec and plan-review all call it from the workspace directory. The backlog skill ships a byte-identical copy and resolves `docs/backlog` the same way.

- **Project root** — the nearest directory, walking up from the working directory and never past the VCS root, that holds `AGENTS.md`, `GEMINI.md`, `.agents/` or an existing plans directory. No match: the VCS root. Outside a VCS: the working directory.
- **Plans** — `<project-root>/docs/plans/`. There is no setting to move it.
- **Completed plans** — `completed/` next to the plan (`move-plan.sh`), so they follow the same root.

A monorepo sub-project with its own rules (`<repo>/<sub-project>/AGENTS.md`) started in its own folder gets `<repo>/<sub-project>/docs/plans/` and `<repo>/<sub-project>/docs/plans/completed/`; a plain repository gets `<repo>/docs/plans/` from anywhere inside it. In worktree mode exec re-roots the resolved plan path into the worktree.

#### ralphex plans

The external ralphex tool's `ralphex-planner` skill always saves to `.ralphex/plans/`, and ralphex archives a finished plan into a `completed/` folder next to the plan file. The `ralphex-plans-link` `PreInvocation` hook (`scripts/ralphex-plans-link-hook.py`) routes both into `<project-root>/docs/plans/` without changing ralphex:

- for each workspace, it takes the nearest existing `.ralphex/` at or above the project root (never past the VCS root) and makes `.ralphex/plans` a relative symlink to `<project-root>/docs/plans`;
- new ralphex plans therefore land in `docs/plans/`, and finished ones in `docs/plans/completed/`.

It never creates `.ralphex/`, never re-points an existing symlink, and never touches a `.ralphex/plans/` directory that already holds files — existing plans stay where they are, and the link appears once that directory is empty or gone. Because the link is never re-pointed, a `.ralphex/` shared by several projects (one at the repo root above sub-projects that have their own `AGENTS.md`) stays linked to the first project whose session reached it; ralphex plans from the other projects land there too. Give each sub-project its own `.ralphex/`, or remove the link to re-route it. The hook is silent (always `{}`, details on stderr).

ralphex's own "move completed plan" commit is refused by git for a path through a symlink (`beyond a symbolic link`), so the archived plan is left uncommitted for you to commit with your change — the same outcome as a gitignored `.ralphex/`.

### Customization
Prompts and agent definitions use a three-layer override chain:
1. Project: `.agents/exec-plan/prompts/` and `.agents/exec-plan/agents/`
2. User: `~/.gemini/config/plugins_data/cc-thingz/prompts/` and `~/.gemini/config/plugins_data/cc-thingz/agents/` (or `~/.gemini/config/plugins_data/cc-thingz/`)
3. Bundled defaults

Nothing is copied anywhere automatically. Installs before planning 3.10.0 did seed `~/.gemini/config/plugins_data/cc-thingz` with
copies of every bundled prompt and agent — those copies still shadow the bundled defaults and no longer track
upgrades, so check that directory and delete anything you did not deliberately edit.

To customize a file, copy it into an override path first with the `customize-file.sh` helper. The runnable commands,
and what an override commits you to, are in the **Customization** paragraph of the project README:
https://github.com/umputun/cc-thingz#planning — kept there because both plugin paths have to be spelled out
literally, and only the README carries that form. That paragraph is authoritative; do not restate it here.

### Customization patterns

- *Route review fanout to named specialists.* Override `prompts/review.md` to launch named subagents (`qa-expert`, `code-quality`, `go-test-expert`, `implementation-reviewer`, `documentation`) instead of `general-purpose`.
- *Delegate to an existing skill.* Override a prompt or agent file to read another skill's `SKILL.md` and follow it inline. Examples: `agents/smells.txt` → `/smells` skill; `prompts/finalizer.md` → `/rebase-commits` skill.

### Subagent constraint

Subagents in current Antigravity do not have the invoke_subagent tool — they cannot spawn other subagents. `prompts/review.md` is therefore read by the main session orchestrator (as a playbook), not given to a subagent. The 5-specialist fanout runs directly from the main session. Leaf-work prompts (`task.md`, `fixer.md`, `finalizer.md`, `external-review.md`, `agents/smells.txt`) can be subagent prompts because they don't need to spawn further. Any custom override needing parallel fanout must follow the same playbook pattern.

## Plan-Review — agent

### Triggers
- launched by make-plan's "Auto review" option (the skill passes `agents/plan-review.md` as the subagent prompt, so it works whether or not AGY registered the agent)
- registered as the AGY subagent type `plan-review` (markdown agent in `agents/plan-review.md`): ask "review this plan with the plan-review agent"
- accepts a `docs/plans/*.md` plan or an AGY `implementation_plan.md` artifact

### What It Checks
- problem definition and solution correctness
- scope creep and over-engineering
- testing requirements and coverage
- task granularity and ordering
- convention adherence (via GEMINI.md / AGENTS.md and custom rules)

### Output
Structured report with severity-rated findings:
- Critical Issues, Important Issues, Minor Issues
- Over-Engineering Concerns
- Testing Coverage Assessment
- Verdict: APPROVE or NEEDS REVISION

## Interactive Review

After creating a plan, make-plan offers interactive review via:
- **revdiff** (if installed) — TUI with syntax highlighting and line-level annotations
- **plan-annotate.py** (fallback) — opens plan in `$EDITOR` via terminal overlay

Both loop until the user quits without annotations.
