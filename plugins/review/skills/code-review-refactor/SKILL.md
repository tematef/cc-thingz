---
name: code-review-refactor
description: Executes behavior-preserving code refactorings (extracting helpers, deduplicating logic, replacing magic numbers, flattening nested conditionals) and performs structured refactoring reviews while preserving all public APIs and test contracts.
---

# Code Review & Behavior-Preserving Refactoring

Use this skill both when executing hands-on refactorings and when reviewing code for structural improvements without changing external behavior.

## Mode Selection

- **Execution Mode (Default when asked to refactor/clean up code)**: Apply the **4-Step Safe Refactoring Workflow** below.
- **Advisory Mode (When asked only for findings/recommendations)**: Report prioritized findings using the **Advisory Output Format**.

## 4-Step Safe Refactoring Workflow (Execution Mode)

1. **Verify Baseline & Lock Contracts**:
   - Inspect target files with `view_file` and locate callers with `grep_search`.
   - Run existing tests via `run_command` to observe baseline behavior.
   - Preserve all public function/class signatures, return dictionary keys, exception types/messages, and module exports (`__all__`).
2. **Eliminate Smells Surgically**:
   - **Duplicated Logic**: Extract shared parsing, validation, or calculation steps into focused helper functions.
   - **Magic Values**: Lift hardcoded numbers, thresholds, and status strings into named module-level constants or lookup tables.
   - **Deep Nesting (Arrow Code)**: Flatten nested conditionals using guard clauses, early returns, or strategy dispatch tables.
   - **Coupled Responsibilities**: Separate I/O, validation, and domain computation into composable functions.
3. **Apply Edits Cleanly**:
   - Use `replace_file_content` or `write_to_file` using standard library primitives only.
4. **Verify & Test Extracted Helpers**:
   - Add unit tests covering extracted helpers and boundary conditions.
   - Run the test suite with `run_command` and remove any temporary files or `__pycache__` artifacts before finishing.

## Advisory Output Format

1. **High Impact Refactorings**: Duplication, cyclic coupling, or high-complexity functions.
2. **Medium / Low Impact**: Magic constants, naming clarity, and guard-clause simplifications.
3. **Before / After Snippet & Verification Plan**: Concrete diff preview and required regression tests.
