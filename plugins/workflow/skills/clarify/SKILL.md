---
name: clarify
description: Resolves misalignment between expected and actual system behavior, untangles configuration precedence or caching semantics, and distinguishes intended design from real bugs with code-backed evidence.
allowed-tools: view_file, write_to_file, replace_file_content, find_by_name, grep_search, run_command, invoke_subagent, ask_question
---

# Clarify: Behavior & Precedence Discrepancy Analysis

Verify user expectations against actual implementation, explain the governing rules with file/line evidence, and separate intended behavior from real bugs.

## When no one can answer

If the `ask_question` tool is missing, or you run as a subagent or a headless (`-p`) session where the user cannot reply, do not ask in plain text and stop. Wherever this skill says to ask, pick the option marked recommended (otherwise the first option, or the answer the context makes most likely), state the choice and the reason in one line, and carry on to the deliverable. If that option would delete, push, or discard work, pick the safer option instead.

## Workflow

### 1. Map Expectation vs. Actual Implementation
- Read the relevant code, config loaders, and tests using `view_file` and `grep_search`.
- Trace the exact execution order, precedence hierarchy, or cache/state lifecycle.

### 2. Classify Each Observed Behavior
Build an explicit **Expected vs. Bug Discrepancy Table** classifying each behavior into:
- **Intended / By-Design Behavior**: Working as specified (e.g., documented precedence order, TTL/cache window semantics). Cite exact functions and lines.
- **Configuration / Documentation Gap**: Code supports the goal, but config or docs disagree.
- **Genuine Bug / Regression**: Code violates its own contract or corrupts state across callers.

### 3. Deliver Explanation & Actionable Resolution
- Write the requested diagnostic report or fix:
  - **What was expected** vs. **What actually happens** (with exact file/line references and trace walkthrough).
  - **Precedence / Lifecycle Rules**: Ranked order of overrides or state transitions.
  - **Bug Fix / Verification**: When a genuine bug is present and the task asks for a fix or remediation, apply the minimal fix (or provide the exact patch/plan) and verify with `run_command`.
