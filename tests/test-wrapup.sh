#!/bin/bash
# automated tests for the workflow:wrapup helper (plugins/workflow/skills/wrapup)
# every case builds throwaway repos under one mktemp root: a bare origin.git
# (`git init -b master --bare` + seed commit), clones of it, and linked
# worktrees under <clone>/.worktrees/<name>. no network, no model calls.
# hermetic: global/system git config disabled, fixed author/committer, and
# WRAPUP_PROGRESS_GLOB pointed into the temp root (never the real /tmp/progress-*)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
WRAPUP_DIR="$REPO_ROOT/plugins/workflow/skills/wrapup"
WRAPUP="$WRAPUP_DIR/scripts/wrapup.sh"
EXEC_SCRIPTS_DIR="$REPO_ROOT/plugins/planning/skills/exec/scripts"

# helpers shipped byte-identical in both plugins
SHARED_HELPERS=(detect-vcs.sh detect-branch.sh)

passed=0
failed=0

# safety: verify dirs are under a recognised temp base before allowing any rm operations
assert_temp_dir() {
    local dir="$1"
    local tmpbase="${TMPDIR:-/tmp}"
    tmpbase="${tmpbase%/}"
    case "$dir" in
    "$tmpbase"/*) ;;
    /tmp/*) ;;
    /private/tmp/*) ;;
    /private/var/*) ;;
    /var/folders/*) ;;
    *)
        echo "FATAL: $dir is not under a recognised temp base, refusing to proceed" >&2
        exit 1
        ;;
    esac
}

# every scratch dir lives under one root: mk_tmp runs inside command
# substitutions, so a dir recorded in an array there would not survive the
# subshell and cleanup would miss it
TMP_ROOT="$(mktemp -d)"
assert_temp_dir "$TMP_ROOT"

mk_tmp() {
    mktemp -d "$TMP_ROOT/scratch-XXXXXX"
}

cleanup() {
    rm -rf "$TMP_ROOT"
    return 0
}
trap cleanup EXIT

# hermetic git and progress-file environment
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_SYSTEM=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME="Test"
export GIT_AUTHOR_EMAIL="test@example.com"
export GIT_COMMITTER_NAME="Test"
export GIT_COMMITTER_EMAIL="test@example.com"
export GIT_TERMINAL_PROMPT=0
export HGRCPATH=/dev/null
export HGUSER="Test <test@example.com>"
mkdir -p "$TMP_ROOT/progress"
export WRAPUP_PROGRESS_GLOB="$TMP_ROOT/progress/progress-*.txt"

assert_output() {
    local test_name="$1"
    local expected="$2"
    local actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "  PASS: $test_name"
        passed=$((passed + 1))
    else
        echo "  FAIL: $test_name"
        echo "    expected: $(printf '%q' "$expected")"
        echo "    actual:   $(printf '%q' "$actual")"
        failed=$((failed + 1))
    fi
}

assert_contains() {
    local test_name="$1"
    local haystack="$2"
    local needle="$3"
    case "$haystack" in
    *"$needle"*)
        echo "  PASS: $test_name"
        passed=$((passed + 1))
        ;;
    *)
        echo "  FAIL: $test_name"
        echo "    expected to contain: $(printf '%q' "$needle")"
        echo "    actual:              $(printf '%q' "$haystack")"
        failed=$((failed + 1))
        ;;
    esac
}

# run wrapup.sh with args from the current dir; sets OUT, ERR, RC
run_wrapup() {
    local out_file err_file
    out_file="$(mktemp "$TMP_ROOT/out-XXXXXX")"
    err_file="$(mktemp "$TMP_ROOT/err-XXXXXX")"
    RC=0
    bash "$WRAPUP" "$@" >"$out_file" 2>"$err_file" || RC=$?
    OUT="$(cat "$out_file")"
    ERR="$(cat "$err_file")"
}

# make_origin: create a bare origin with one seed commit on master; prints its path
make_origin() {
    local base origin seed
    base="$(mk_tmp)"
    origin="$base/origin.git"
    seed="$base/seed"
    git init -q -b master --bare "$origin"
    git init -q -b master "$seed"
    echo "seed" >"$seed/README.md"
    git -C "$seed" add README.md
    git -C "$seed" commit -q -m "seed"
    git -C "$seed" remote add origin "$origin"
    git -C "$seed" push -q origin master
    rm -rf "$seed"
    echo "$origin"
}

# make_clone <origin>: clone origin into a fresh dir; prints the clone path
make_clone() {
    local origin="$1" dir
    dir="$(mk_tmp)/clone"
    git clone -q "$origin" "$dir"
    echo "$dir"
}

# make_worktree <clone> <name>: add .worktrees/<name> on branch worktree-<name>
# from origin/master; prints the worktree path
make_worktree() {
    local clone="$1" name="$2" path
    path="$clone/.worktrees/$name"
    git -C "$clone" worktree add -q --no-track "$path" -b "worktree-$name" origin/master
    echo "$path"
}

# commit_file <repo> <relpath> <content> <subject>: write a file and commit it
commit_file() {
    local repo="$1" rel="$2" content="$3" subject="$4"
    mkdir -p "$(dirname "$repo/$rel")"
    printf '%s\n' "$content" >"$repo/$rel"
    git -C "$repo" add -- "$rel"
    git -C "$repo" commit -q -m "$subject"
}

# real <dir>: physical path (git reports symlink-resolved paths)
real() {
    (cd "$1" && pwd -P)
}

# json_get <json> <key>: print one field; booleans as true/false, arrays joined
# with "|", missing keys as <missing>, unparsable input as <invalid-json>
json_get() {
    python3 - "$1" "$2" <<'PY'
import json
import sys

try:
    obj = json.loads(sys.argv[1])
except ValueError:
    print("<invalid-json>")
    sys.exit(0)
if not isinstance(obj, dict):
    print("<invalid-json>")
    sys.exit(0)
v = obj.get(sys.argv[2], "<missing>")
if isinstance(v, bool):
    print("true" if v else "false")
elif isinstance(v, list):
    print("|".join(str(x) for x in v))
else:
    print(v)
PY
}

# check_fields <label> key=value...: assert fields of the last $OUT
check_fields() {
    local label="$1" pair
    shift
    for pair in "$@"; do
        assert_output "$label: ${pair%%=*}" "${pair#*=}" "$(json_get "$OUT" "${pair%%=*}")"
    done
}

# preflight_in <dir>: run `wrapup.sh preflight` from dir; sets OUT, ERR, RC
preflight_in() {
    local here="$PWD"
    cd "$1"
    run_wrapup preflight
    cd "$here"
}

# expect_refusal <label> <reason-substring>: last run refused with exit 2
expect_refusal() {
    local label="$1" needle="$2"
    assert_output "$label: exit 2" "2" "$RC"
    assert_output "$label: status refused" "refused" "$(json_get "$OUT" status)"
    assert_contains "$label: reason" "$(json_get "$OUT" reason)" "$needle"
}

# write_progress <file> <plan> <branch>: exec progress header (init-progress.sh format)
write_progress() {
    printf '# progress\nPlan: %s\nBranch: %s\nStarted: 2026-01-01 00:00:00\n---\n' "$2" "$3" >"$1"
}

# touch_hours_ago <hours> <file>: set mtime in the past (GNU, then BSD touch)
touch_hours_ago() {
    touch -d "$1 hours ago" "$2" 2>/dev/null || touch -t "$(date -v-"$1"H +%Y%m%d%H%M)" "$2"
}

# run_fetch_default <repo>: source wrapup.sh and run fetch_default master in repo
run_fetch_default() {
    local err_file
    err_file="$(mktemp "$TMP_ROOT/err-XXXXXX")"
    RC=0
    (cd "$1" && source "$WRAPUP" && fetch_default master) >/dev/null 2>"$err_file" || RC=$?
    ERR="$(cat "$err_file")"
}
echo "======================="

# --- harness self-check ---
echo ""
echo "harness"
ORIGIN="$(make_origin)"
CLONE="$(make_clone "$ORIGIN")"
WT="$(make_worktree "$CLONE" x)"
assert_output "harness: origin is bare" "true" "$(git --git-dir="$ORIGIN" rev-parse --is-bare-repository)"
assert_output "harness: clone tracks origin/master" "seed" "$(git -C "$CLONE" log -1 --format=%s origin/master)"
assert_output "harness: worktree branch" "worktree-x" "$(git -C "$WT" rev-parse --abbrev-ref HEAD)"
assert_output "harness: worktree is linked" "$(git -C "$CLONE" rev-parse --path-format=absolute --git-common-dir)" \
    "$(git -C "$WT" rev-parse --path-format=absolute --git-common-dir)"
assert_output "harness: progress glob under temp root" "$TMP_ROOT/progress/progress-*.txt" "$WRAPUP_PROGRESS_GLOB"
assert_output "harness: global git config disabled" "" "$(git config --global --list 2>/dev/null || true)"

# --- drift: shared helpers byte-identical with exec ---
echo ""
echo "drift"
for helper in "${SHARED_HELPERS[@]}"; do
    if [ -f "$WRAPUP_DIR/scripts/$helper" ] && cmp -s "$EXEC_SCRIPTS_DIR/$helper" "$WRAPUP_DIR/scripts/$helper"; then
        same="identical"
    else
        same="drifted"
    fi
    assert_output "drift: wrapup $helper matches exec copy" "identical" "$same"
done

# --- usage ---
echo ""
echo "usage"
cd "$CLONE"
run_wrapup
assert_output "usage: no phase exits 1" "1" "$RC"
assert_contains "usage: no phase prints usage on stderr" "$ERR" "usage:"
assert_output "usage: no phase prints nothing on stdout" "" "$OUT"

run_wrapup bogus
assert_output "usage: unknown phase exits 1" "1" "$RC"
assert_contains "usage: unknown phase prints usage on stderr" "$ERR" "usage:"
assert_contains "usage: unknown phase is named" "$ERR" "bogus"

run_wrapup --help
assert_output "usage: --help exits 0" "0" "$RC"
assert_contains "usage: --help prints usage" "$OUT$ERR" "usage:"
cd "$REPO_ROOT"

# --- json_escape (script is sourceable: main runs only when executed) ---
echo ""
echo "json_escape"
esc() { (source "$WRAPUP" && json_escape "$1"); }
assert_output "json_escape: plain" 'abc 123' "$(esc 'abc 123')"
assert_output "json_escape: quote and backslash" 'a\"b\\c' "$(esc 'a"b\c')"
assert_output "json_escape: newline and tab" 'a\nb\tc' "$(esc $'a\nb\tc')"
assert_output "json_escape: other control char" 'a\u0001b' "$(esc $'a\001b')"
assert_output "json_escape: utf-8 passes through" 'feat: → ü' "$(esc 'feat: → ü')"
assert_output "json_escape: sourcing does not run main" "" "$( (source "$WRAPUP") 2>&1)"

# --- preflight: place detection (each also run from a subdirectory) ---
echo ""
echo "preflight: place"
ORIGIN="$(make_origin)"
OTHER="$(make_clone "$ORIGIN")"

# default: one local commit on master, origin one commit ahead (pushed from another clone)
CLONE_D="$(make_clone "$ORIGIN")"
commit_file "$OTHER" up.txt up "upstream one"
git -C "$OTHER" push -q origin master
commit_file "$CLONE_D" sub/a.txt a "local on master"
for dir in "$CLONE_D" "$CLONE_D/sub"; do
    label="default from $(basename "$dir")"
    preflight_in "$dir"
    assert_output "$label: exit 0" "0" "$RC"
    check_fields "$label" status=ready vcs=git place=default branch=master default=master \
        "main_tree=$(real "$CLONE_D")" worktree_path= ahead=1 "ahead_log=local on master" behind=1 \
        dirty=false "head_subject=local on master" remote_branch=false
done

# feature: two commits on a feature branch in the main tree, plus an untracked file
CLONE_F="$(make_clone "$ORIGIN")"
git -C "$CLONE_F" switch -q -c feat
commit_file "$CLONE_F" sub/f1.txt 1 "f1"
commit_file "$CLONE_F" sub/f2.txt 2 "f2"
echo "new" >"$CLONE_F/untracked.txt"
for dir in "$CLONE_F" "$CLONE_F/sub"; do
    label="feature from $(basename "$dir")"
    preflight_in "$dir"
    assert_output "$label: exit 0" "0" "$RC"
    check_fields "$label" status=ready place=feature branch=feat default=master \
        "main_tree=$(real "$CLONE_F")" worktree_path= ahead=2 "ahead_log=f1|f2" behind=0 \
        dirty=true head_subject=f2 remote_branch=false
done
git -C "$CLONE_F" push -q origin feat
preflight_in "$CLONE_F"
check_fields "feature pushed to origin/feat" remote_branch=true

# worktree: one commit in .worktrees/x
CLONE_W="$(make_clone "$ORIGIN")"
WT_X="$(make_worktree "$CLONE_W" x)"
commit_file "$WT_X" sub/w.txt w "w1"
for dir in "$WT_X" "$WT_X/sub"; do
    label="worktree from $(basename "$dir")"
    preflight_in "$dir"
    assert_output "$label: exit 0" "0" "$RC"
    check_fields "$label" status=ready place=worktree branch=worktree-x default=master \
        "main_tree=$(real "$CLONE_W")" "worktree_path=$(real "$WT_X")" ahead=1 ahead_log=w1 \
        behind=0 dirty=false head_subject=w1 remote_branch=false
done

# landed: worktree tip already in origin/master
WT_Y="$(make_worktree "$CLONE_W" y)"
commit_file "$WT_Y" sub/y.txt y "y1"
git -C "$WT_Y" push -q origin HEAD:refs/heads/master
for dir in "$WT_Y" "$WT_Y/sub"; do
    label="landed from $(basename "$dir")"
    preflight_in "$dir"
    assert_output "$label: exit 0" "0" "$RC"
    check_fields "$label" status=landed place=worktree branch=worktree-y \
        "worktree_path=$(real "$WT_Y")" ahead=0 ahead_log= behind=0 dirty=false head_subject=y1
done

# a fresh worktree with only uncommitted work is ready, not landed
WT_Z="$(make_worktree "$CLONE_W" z)"
echo "wip" >"$WT_Z/wip.txt"
preflight_in "$WT_Z"
check_fields "fresh dirty worktree" status=ready ahead=0 dirty=true

# --- preflight: refusals ---
echo ""
echo "preflight: refusals"
if command -v hg >/dev/null 2>&1; then
    HG_DIR="$(mk_tmp)/hgrepo"
    hg init "$HG_DIR" >/dev/null
    preflight_in "$HG_DIR"
    expect_refusal "refuse: hg repo" "git only"
else
    echo "  SKIP: refuse: hg repo (hg not available)"
fi

CLONE_R="$(make_clone "$ORIGIN")"
git -C "$CLONE_R" switch -q --detach
preflight_in "$CLONE_R"
expect_refusal "refuse: detached HEAD" "detached"
git -C "$CLONE_R" switch -q master

git -C "$CLONE_R" switch -q -c conflict
commit_file "$CLONE_R" README.md feature "feature edit"
git -C "$CLONE_R" switch -q master
commit_file "$CLONE_R" README.md master "master edit"
git -C "$CLONE_R" switch -q conflict
git -C "$CLONE_R" rebase -q master >/dev/null 2>&1 || true
assert_output "refuse: rebase fixture left a rebase in progress" "yes" \
    "$([ -d "$CLONE_R/.git/rebase-merge" ] && echo yes || echo no)"
preflight_in "$CLONE_R"
expect_refusal "refuse: rebase in progress" "rebase is in progress"
git -C "$CLONE_R" rebase --abort

# MERGE_HEAD, CHERRY_PICK_HEAD, REVERT_HEAD refusals
git -C "$CLONE_R" switch -q master
git -C "$CLONE_R" merge --no-commit --no-ff conflict >/dev/null 2>&1 || true
preflight_in "$CLONE_R"
expect_refusal "refuse: merge in progress" "merge is in progress"
git -C "$CLONE_R" merge --abort

conflict_sha="$(git -C "$CLONE_R" rev-parse conflict)"
git -C "$CLONE_R" cherry-pick "$conflict_sha" >/dev/null 2>&1 || true
preflight_in "$CLONE_R"
expect_refusal "refuse: cherry-pick in progress" "cherry-pick is in progress"
git -C "$CLONE_R" cherry-pick --abort

git -C "$CLONE_R" revert "$(git -C "$CLONE_R" rev-parse HEAD)" >/dev/null 2>&1 || true
touch "$CLONE_R/.git/REVERT_HEAD"
preflight_in "$CLONE_R"
expect_refusal "refuse: revert in progress" "revert is in progress"
rm -f "$CLONE_R/.git/REVERT_HEAD"

# linked worktree with default branch checked out must be refused (never mutate/delete default from worktree)
CLONE_DW="$(make_clone "$ORIGIN")"
git -C "$CLONE_DW" switch -q -c other
WT_DW="$CLONE_DW/.worktrees/dw"
git -C "$CLONE_DW" worktree add -q "$WT_DW" master
preflight_in "$WT_DW"
expect_refusal "refuse: linked worktree on default branch (preflight)" "linked worktree has default branch"
(cd "$WT_DW" && run_wrapup cleanup)
expect_refusal "refuse: linked worktree on default branch (cleanup)" "linked worktree has default branch"
assert_output "refuse: linked worktree on default branch kept master ref" "yes" "$(git -C "$CLONE_DW" show-ref --verify --quiet refs/heads/master && echo yes || echo no)"

# fetch failure in preflight
CLONE_FF="$(make_clone "$ORIGIN")"
git -C "$CLONE_FF" remote set-url origin "$TMP_ROOT/missing-origin.git"
preflight_in "$CLONE_FF"
expect_refusal "refuse: fetch failure in preflight" "git fetch origin master failed"

NO_ORIGIN="$(mk_tmp)/noorigin"
git init -q -b master "$NO_ORIGIN"
commit_file "$NO_ORIGIN" a.txt a "init"
preflight_in "$NO_ORIGIN"
expect_refusal "refuse: no origin" "no origin remote"

BARE_BASE="$(mk_tmp)"
git clone -q --bare "$ORIGIN" "$BARE_BASE/main.git"
git -C "$BARE_BASE/main.git" worktree add -q "$BARE_BASE/wt" -b bare-feat 2>/dev/null
preflight_in "$BARE_BASE/wt"
expect_refusal "refuse: bare main repo" "bare"

CLONE_N="$(make_clone "$ORIGIN")"
preflight_in "$CLONE_N"
expect_refusal "refuse: nothing to ship on master" "nothing to ship"

# --- preflight: exec_running ---
echo ""
echo "preflight: exec_running"
CLONE_E="$(make_clone "$ORIGIN")"
WT_E="$(make_worktree "$CLONE_E" e)"
commit_file "$WT_E" e.txt e "e1"
PROG="$TMP_ROOT/progress/progress-20260101-e.txt"

write_progress "$PROG" "$WT_E/docs/plans/20260101-e.md" worktree-e
preflight_in "$WT_E"
expect_refusal "exec_running: matching progress file blocks" "$PROG"
assert_contains "exec_running: reason says to delete a dead run's file" "$(json_get "$OUT" reason)" "delete"

echo "[2026-01-01 00:10:00] completed" >>"$PROG"
preflight_in "$WT_E"
assert_output "exec_running: not blocked after [ts] completed" "0" "$RC"
check_fields "exec_running: completed run" status=ready

write_progress "$PROG" "$WT_E/docs/plans/20260101-e.md" worktree-e
echo "Completed: 2026-01-01 00:10:00" >>"$PROG"
preflight_in "$WT_E"
assert_output "exec_running: not blocked after Completed:" "0" "$RC"

write_progress "$PROG" "$CLONE_E/docs/plans/20260101-e.md" worktree-e
preflight_in "$WT_E"
expect_refusal "exec_running: plan in the main tree of this repo blocks" "$PROG"

write_progress "$PROG" "$OTHER/docs/plans/20260101-e.md" worktree-e
preflight_in "$WT_E"
assert_output "exec_running: not blocked when Plan: is in another repo" "0" "$RC"

write_progress "$PROG" "$WT_E/docs/plans/20260101-e.md" worktree-other
preflight_in "$WT_E"
assert_output "exec_running: not blocked for another branch" "0" "$RC"

write_progress "$PROG" "$WT_E/docs/plans/20260101-e.md" worktree-e
touch_hours_ago 5 "$PROG"
preflight_in "$WT_E"
expect_refusal "exec_running: still blocked at 5h (< 6h window)" "$PROG"

touch_hours_ago 7 "$PROG"
preflight_in "$WT_E"
assert_output "exec_running: not blocked when mtime is older than 6h" "0" "$RC"
rm -f "$PROG"

# place=feature exec_running (WORKTREE_PATH empty, matches main_tree)
CLONE_EF="$(make_clone "$ORIGIN")"
git -C "$CLONE_EF" switch -q -c feat
commit_file "$CLONE_EF" ef.txt ef "ef"
PROG_EF="$TMP_ROOT/progress/progress-20260101-ef.txt"
write_progress "$PROG_EF" "$CLONE_EF/docs/plans/20260101-ef.md" feat
preflight_in "$CLONE_EF"
expect_refusal "exec_running: place=feature blocks" "$PROG_EF"
rm -f "$PROG_EF"

# --- fetch_default: retries while origin/<default> is locked ---
echo ""
echo "fetch_default"
CLONE_L="$(make_clone "$ORIGIN")"
PUSHER="$(make_clone "$ORIGIN")"
if [ "$(git -C "$CLONE_L" rev-parse --show-ref-format 2>/dev/null || echo files)" = "files" ]; then
    LOCK="$CLONE_L/.git/refs/remotes/origin/master.lock"
    mkdir -p "$(dirname "$LOCK")"

    commit_file "$PUSHER" lock1.txt l "upstream two"
    git -C "$PUSHER" push -q origin master
    : >"$LOCK"
    (
        sleep 1.5
        rm -f "$LOCK"
    ) &
    lock_pid=$!
    run_fetch_default "$CLONE_L"
    wait "$lock_pid" || true
    assert_output "fetch_default: succeeds once the lock is released" "0" "$RC"
    assert_contains "fetch_default: retry is reported on stderr" "$ERR" "retrying"
    assert_output "fetch_default: origin/master updated" "$(git --git-dir="$ORIGIN" rev-parse master)" \
        "$(git -C "$CLONE_L" rev-parse origin/master)"

    commit_file "$PUSHER" lock2.txt l "upstream three"
    git -C "$PUSHER" push -q origin master
    : >"$LOCK"
    run_fetch_default "$CLONE_L"
    rm -f "$LOCK"
    assert_output "fetch_default: gives up while the lock persists" "1" "$RC"
    assert_contains "fetch_default: git error passed to stderr" "$ERR" "cannot lock ref"
else
    echo "  SKIP: fetch_default lock retry (ref storage is not files)"
fi

# commit_in <dir> <message-file>: run `wrapup.sh commit --message-file F` from dir
commit_in() {
    local here="$PWD"
    cd "$1"
    run_wrapup commit --message-file "$2"
    cd "$here"
}

# msg_file <name> <content>: write a commit message file under the temp root; prints its path
msg_file() {
    local f="$TMP_ROOT/msg-$1.txt"
    printf '%s\n' "$2" >"$f"
    echo "$f"
}

# ahead_of <repo>: commits on HEAD not in origin/master
ahead_of() {
    git -C "$1" rev-list --count origin/master..HEAD
}

LONG73="$(printf 'x%.0s' $(seq 1 73))"
LONG72="feat: $(printf 'y%.0s' $(seq 1 66))"
MSG_OK="$(msg_file ok $'feat: add the thing\n\nWhy it is needed.\n\nChange-Id: I1234')"

# --- commit: new / amend / squash ---
echo ""
echo "commit: modes"
ORIGIN="$(make_origin)"
CLONE_C="$(make_clone "$ORIGIN")"

# ahead=0, dirty (modified tracked file + untracked file) -> one new commit
WT_C0="$(make_worktree "$CLONE_C" c0)"
echo "changed" >"$WT_C0/README.md"
mkdir -p "$WT_C0/sub"
echo "brand new" >"$WT_C0/sub/untracked.txt"
commit_in "$WT_C0/sub" "$MSG_OK"
assert_output "new: exit 0" "0" "$RC"
check_fields "new" status=committed mode=new squashed=0 "sha=$(git -C "$WT_C0" rev-parse HEAD)"
assert_output "new: one commit ahead" "1" "$(ahead_of "$WT_C0")"
assert_output "new: tree clean" "" "$(git -C "$WT_C0" status --porcelain)"
assert_output "new: untracked file included" "brand new" "$(git -C "$WT_C0" show HEAD:sub/untracked.txt)"
assert_output "new: message used" "feat: add the thing" "$(git -C "$WT_C0" log -1 --format=%s)"
assert_contains "new: trailer kept" "$(git -C "$WT_C0" log -1 --format=%B)" "Change-Id: I1234"

# ahead=1, dirty -> amended, still one ahead
WT_C1="$(make_worktree "$CLONE_C" c1)"
commit_file "$WT_C1" a.txt a1 "first take"
first_sha="$(git -C "$WT_C1" rev-parse HEAD)"
echo "a2" >"$WT_C1/a.txt"
echo "b" >"$WT_C1/b.txt"
MSG_AMEND="$(msg_file amend $'feat: first take, refined')"
commit_in "$WT_C1" "$MSG_AMEND"
assert_output "amend: exit 0" "0" "$RC"
check_fields "amend" status=committed mode=amend squashed=1
assert_output "amend: still one commit ahead" "1" "$(ahead_of "$WT_C1")"
assert_output "amend: content amended" "a2" "$(git -C "$WT_C1" show HEAD:a.txt)"
assert_output "amend: untracked file included" "b" "$(git -C "$WT_C1" show HEAD:b.txt)"
assert_output "amend: new sha" "different" \
    "$([ "$(git -C "$WT_C1" rev-parse HEAD)" != "$first_sha" ] && echo different || echo same)"
assert_output "amend: message replaced" "feat: first take, refined" "$(git -C "$WT_C1" log -1 --format=%s)"

# ahead=1, clean -> message-only amend
tree_before="$(git -C "$WT_C1" rev-parse 'HEAD^{tree}')"
MSG_REWORD="$(msg_file reword $'fix: reworded subject\n\nBody line.')"
commit_in "$WT_C1" "$MSG_REWORD"
assert_output "message-only amend: exit 0" "0" "$RC"
check_fields "message-only amend" mode=amend squashed=1
assert_output "message-only amend: subject" "fix: reworded subject" "$(git -C "$WT_C1" log -1 --format=%s)"
assert_output "message-only amend: tree unchanged" "$tree_before" "$(git -C "$WT_C1" rev-parse 'HEAD^{tree}')"
assert_output "message-only amend: one ahead" "1" "$(ahead_of "$WT_C1")"

# ahead=3 -> squashed into one, tree equal to the pre-squash tree
WT_C3="$(make_worktree "$CLONE_C" c3)"
commit_file "$WT_C3" s1.txt 1 "s1"
commit_file "$WT_C3" s2.txt 2 "s2"
commit_file "$WT_C3" s1.txt 1b "s3"
tree_before="$(git -C "$WT_C3" rev-parse 'HEAD^{tree}')"
MSG_SQUASH="$(msg_file squash $'feat: s1 and s2\n\nMerged bodies.')"
commit_in "$WT_C3" "$MSG_SQUASH"
assert_output "squash: exit 0" "0" "$RC"
check_fields "squash" status=committed mode=squash squashed=3 "sha=$(git -C "$WT_C3" rev-parse HEAD)"
assert_output "squash: one commit ahead" "1" "$(ahead_of "$WT_C3")"
assert_output "squash: tree equals pre-squash tree" "$tree_before" "$(git -C "$WT_C3" rev-parse 'HEAD^{tree}')"
assert_output "squash: parent is origin/master" "$(git -C "$WT_C3" rev-parse origin/master)" \
    "$(git -C "$WT_C3" rev-parse HEAD~1)"

# ahead=2 plus uncommitted work -> squash includes it
WT_C2="$(make_worktree "$CLONE_C" c2)"
commit_file "$WT_C2" t1.txt 1 "t1"
commit_file "$WT_C2" t2.txt 2 "t2"
echo "wip" >"$WT_C2/wip.txt"
commit_in "$WT_C2" "$MSG_OK"
check_fields "squash with dirty tree" mode=squash squashed=2
assert_output "squash with dirty tree: wip included" "wip" "$(git -C "$WT_C2" show HEAD:wip.txt)"
assert_output "squash with dirty tree: clean afterwards" "" "$(git -C "$WT_C2" status --porcelain)"

# --message-file=F form
WT_CEQ="$(make_worktree "$CLONE_C" ceq)"
echo "eq" >"$WT_CEQ/eq.txt"
cd "$WT_CEQ"
run_wrapup commit "--message-file=$MSG_OK"
cd "$REPO_ROOT"
assert_output "commit --message-file=F: exit 0" "0" "$RC"
check_fields "commit --message-file=F" status=committed mode=new

# ahead=1 where that single commit is a merge commit -> squash (not amend into merge!)
ORIGIN_CM="$(make_origin)"
CLONE_CM="$(make_clone "$ORIGIN_CM")"
PUSHER_CM="$(make_clone "$ORIGIN_CM")"
commit_file "$PUSHER_CM" up.txt up "upstream"
git -C "$PUSHER_CM" push -q origin master
git -C "$CLONE_CM" switch -q -c mergefeat
git -C "$CLONE_CM" fetch -q origin master
git -C "$CLONE_CM" merge --no-ff -q -m "merge origin" origin/master
assert_output "merge commit fixture: ahead=1" "1" "$(ahead_of "$CLONE_CM")"
echo "work" >"$CLONE_CM/mwork.txt"
commit_in "$CLONE_CM" "$MSG_OK"
assert_output "merge commit ahead=1: exit 0" "0" "$RC"
check_fields "merge commit ahead=1" status=committed mode=squash squashed=1
assert_output "merge commit ahead=1: no second parent" "no" \
    "$(git -C "$CLONE_CM" rev-parse -q --verify HEAD^2 >/dev/null 2>&1 && echo yes || echo no)"
assert_output "merge commit ahead=1: work in commit" "work" "$(git -C "$CLONE_CM" show HEAD:mwork.txt)"

# message file inside the repository is refused (not staged)
WT_CIN="$(make_worktree "$CLONE_C" cin)"
echo "work" >"$WT_CIN/w.txt"
cp "$MSG_OK" "$WT_CIN/wrapup-msg.txt"
commit_in "$WT_CIN" "$WT_CIN/wrapup-msg.txt"
expect_refusal "commit: message file inside repo refused" "inside the repository"
rm -f "$WT_CIN/wrapup-msg.txt"

# unknown origin/<default> tracking ref refused
WT_CU="$(make_worktree "$CLONE_C" cu)"
echo "u" >"$WT_CU/u.txt"
git -C "$WT_CU" update-ref -d refs/remotes/origin/master
commit_in "$WT_CU" "$MSG_OK"
expect_refusal "commit: unknown origin/master refused" "run wrapup.sh preflight first"
git -C "$WT_CU" fetch -q origin master

# nothing to commit
WT_CN="$(make_worktree "$CLONE_C" cn)"
commit_in "$WT_CN" "$MSG_OK"
expect_refusal "nothing to commit" "nothing to commit"

# usage errors
cd "$WT_CN"
run_wrapup commit
assert_output "commit: missing --message-file exits 1" "1" "$RC"
assert_contains "commit: missing --message-file reason" "$(json_get "$OUT" reason)" "--message-file"
run_wrapup commit --message-file "$TMP_ROOT/does-not-exist.txt"
assert_output "commit: missing message file exits 1" "1" "$RC"
assert_contains "commit: missing message file reason" "$(json_get "$OUT" reason)" "not found"
cd "$REPO_ROOT"

# --- commit: message lint ---
echo ""
echo "commit: lint"
WT_L="$(make_worktree "$CLONE_C" lint)"
echo "dirty" >"$WT_L/l.txt"
lint_head="$(git -C "$WT_L" rev-parse HEAD)"

# expect_lint_refusal <label> <file> <lines>: refused, nothing committed or staged
expect_lint_refusal() {
    commit_in "$WT_L" "$2"
    expect_refusal "$1" "lint"
    check_fields "$1" "lines=$3"
    assert_output "$1: no commit" "$lint_head" "$(git -C "$WT_L" rev-parse HEAD)"
    assert_output "$1: nothing staged" "?? l.txt" "$(git -C "$WT_L" status --porcelain)"
}

expect_lint_refusal "lint: header > 72" "$(msg_file l1 "feat: $LONG73")" "1"
expect_lint_refusal "lint: body line > 72" "$(msg_file l2 $'feat: ok\n\nshort\n'"$LONG73")" "4"
expect_lint_refusal "lint: missing blank line" "$(msg_file l3 $'feat: ok\nbody right away')" "2"
expect_lint_refusal "lint: empty message" "$(msg_file l4 '')" "1"
expect_lint_refusal "lint: several problems" "$(msg_file l5 "feat: $LONG73"$'\nbody\n'"$LONG73")" "1|2|3"
expect_lint_refusal "lint: long prose starting with 'Note: ' before trailers" \
    "$(msg_file l_note "feat: ok"$'\n\n'"Note: prose $LONG73"$'\n\nChange-Id: I1234')" "3"
expect_lint_refusal "lint: long prose starting with 'Note: ' alone" \
    "$(msg_file l_note2 "feat: ok"$'\n\n'"Note: prose $LONG73")" "3"

MSG_LONG_OK="$(msg_file l6 "$LONG72"$'\n\nSee the design.\n\n'"https://example.com/$LONG73"$'\n\nLink: https://example.com/'"$LONG73"$'\nChange-Id: I'"$LONG73"$'\n\n')"
commit_in "$WT_L" "$MSG_LONG_OK"
assert_output "lint: 72-char header, URL-only line and long trailers accepted" "0" "$RC"
check_fields "lint: accepted" status=committed mode=new
assert_contains "lint: Link trailer kept" "$(git -C "$WT_L" log -1 --format=%B)" "Link: https://example.com/"

MSG_UTF8="$(msg_file l7 "feat: $(printf '→%.0s' $(seq 1 66))")"
echo "more" >"$WT_L/m.txt"
commit_in "$WT_L" "$MSG_UTF8"
assert_output "lint: header length counted in characters, not bytes" "0" "$RC"

# CRLF message file and whitespace-only line 2
MSG_CRLF="$TMP_ROOT/msg-crlf.txt"
printf 'feat: crlf ok\r\n   \r\nBody line.\r\n' >"$MSG_CRLF"
echo "crlf" >"$WT_L/crlf.txt"
commit_in "$WT_L" "$MSG_CRLF"
assert_output "lint: CRLF and whitespace-only blank line accepted" "0" "$RC"

# --- commit: hook failure keeps every commit ---
echo ""
echo "commit: hook failure"
WT_H="$(make_worktree "$CLONE_C" hook)"
commit_file "$WT_H" h1.txt 1 "h1"
commit_file "$WT_H" h2.txt 2 "h2"
commit_file "$WT_H" h3.txt 3 "h3"
echo "wip" >"$WT_H/wip.txt"
hook_orig="$(git -C "$WT_H" rev-parse HEAD)"
# a second worktree for the amend case, committed before the hook is installed
WT_HA="$(make_worktree "$CLONE_C" hooka)"
commit_file "$WT_HA" ha.txt 1 "ha"
ha_orig="$(git -C "$WT_HA" rev-parse HEAD)"
echo "2" >"$WT_HA/ha.txt"
# a third worktree for the new (ahead=0) case
WT_HN="$(make_worktree "$CLONE_C" hookn)"
hn_orig="$(git -C "$WT_HN" rev-parse HEAD)"
echo "new" >"$WT_HN/new.txt"
HOOKS_DIR="$(git -C "$WT_H" rev-parse --path-format=absolute --git-common-dir)/hooks"
mkdir -p "$HOOKS_DIR"
printf '#!/bin/sh\necho "pre-commit: blocked by test" >&2\nexit 1\n' >"$HOOKS_DIR/pre-commit"
chmod +x "$HOOKS_DIR/pre-commit"
commit_in "$WT_H" "$MSG_OK"
assert_output "hook failure: exit 5" "5" "$RC"
assert_output "hook failure: status error" "error" "$(json_get "$OUT" status)"
assert_contains "hook failure: hook output in reason" "$(json_get "$OUT" reason)" "blocked by test"
assert_output "hook failure: HEAD restored" "$hook_orig" "$(git -C "$WT_H" rev-parse HEAD)"
assert_output "hook failure: branch still points at the original sha" "$hook_orig" \
    "$(git -C "$WT_H" rev-parse refs/heads/worktree-hook)"
assert_output "hook failure: all 3 commits reachable" "h1|h2|h3" \
    "$(git -C "$WT_H" log --reverse --format=%s origin/master..worktree-hook | paste -sd '|' -)"
assert_output "hook failure: wip still in the working tree" "wip" "$(cat "$WT_H/wip.txt")"
assert_output "hook failure: index restored (wip untracked)" "?? wip.txt" "$(git -C "$WT_H" status --porcelain)"

# amend with the hook failing leaves HEAD, working tree, and index as they were
commit_in "$WT_HA" "$MSG_OK"
assert_output "hook failure on amend: exit 5" "5" "$RC"
assert_output "hook failure on amend: HEAD unchanged" "$ha_orig" "$(git -C "$WT_HA" rev-parse HEAD)"
assert_output "hook failure on amend: edit still in tree" "2" "$(cat "$WT_HA/ha.txt")"
assert_output "hook failure on amend: index restored" "" "$(git -C "$WT_HA" diff --cached --name-only)"

# new (ahead=0) with the hook failing leaves HEAD, working tree, and index as they were
commit_in "$WT_HN" "$MSG_OK"
assert_output "hook failure on new: exit 5" "5" "$RC"
assert_output "hook failure on new: HEAD unchanged" "$hn_orig" "$(git -C "$WT_HN" rev-parse HEAD)"
assert_output "hook failure on new: file still in tree" "new" "$(cat "$WT_HN/new.txt")"
assert_output "hook failure on new: index restored (still untracked)" "?? new.txt" "$(git -C "$WT_HN" status --porcelain)"
rm -f "$HOOKS_DIR/pre-commit"

# partial staging before `tree_git add -A` fails must restore the original index
WT_AF="$(make_worktree "$CLONE_C" addfail)"
echo "staged-before" >"$WT_AF/keep.txt"
git -C "$WT_AF" add keep.txt
echo "unstaged-extra" >"$WT_AF/extra.txt"
af_out="$TMP_ROOT/af-out.txt"
af_err="$TMP_ROOT/af-err.txt"
RC=0
(
    cd "$WT_AF"
    source "$WRAPUP"
    tree_git() {
        if [ "$1" = "add" ]; then
            command git add extra.txt
            echo "simulated add failure"
            return 1
        fi
        command git "$@"
    }
    phase_commit --message-file "$MSG_OK"
) >"$af_out" 2>"$af_err" || RC=$?
OUT="$(cat "$af_out")"
assert_output "add failure: exit 1" "1" "$RC"
assert_output "add failure: status error" "error" "$(json_get "$OUT" status)"
assert_contains "add failure: reason mentions git add -A failed" "$(json_get "$OUT" reason)" "git add -A failed"
assert_output "add failure: index restored to pre-commit state" "keep.txt" "$(git -C "$WT_AF" diff --cached --name-only)"
assert_output "add failure: extra.txt remains untracked" "?? extra.txt" "$(git -C "$WT_AF" status --porcelain -- extra.txt)"

# ship_in <dir>: run `wrapup.sh ship` from dir; sets OUT, ERR, RC
ship_in() {
    local here="$PWD"
    cd "$1"
    run_wrapup ship
    cd "$here"
}

# origin_master <origin>: sha of master on the bare origin
origin_master() {
    git --git-dir="$1" rev-parse master
}

# --- ship: fast-forward, rebase onto a moved origin, already landed ---
echo ""
echo "ship: push"
ORIGIN="$(make_origin)"
CLONE_S="$(make_clone "$ORIGIN")"
PUSHER_S="$(make_clone "$ORIGIN")"
main_master="$(git -C "$CLONE_S" rev-parse master)"

# plain fast-forward from a worktree
WT_S1="$(make_worktree "$CLONE_S" s1)"
commit_file "$WT_S1" sub/s1.txt s1 "feat: s1"
ship_in "$WT_S1/sub"
assert_output "fast-forward: exit 0" "0" "$RC"
check_fields "fast-forward" status=shipped attempts=1 "sha=$(git -C "$WT_S1" rev-parse HEAD)" local_default_behind=1
assert_output "fast-forward: origin master == HEAD" "$(git -C "$WT_S1" rev-parse HEAD)" "$(origin_master "$ORIGIN")"
assert_output "fast-forward: origin/master tracking ref updated" "$(origin_master "$ORIGIN")" \
    "$(git -C "$WT_S1" rev-parse origin/master)"
assert_output "fast-forward: local master untouched" "$main_master" "$(git -C "$CLONE_S" rev-parse master)"

# origin moved ahead (pushed from another clone) -> rebased and shipped
WT_S2="$(make_worktree "$CLONE_S" s2)"
commit_file "$WT_S2" s2.txt s2 "feat: s2"
s2_before="$(git -C "$WT_S2" rev-parse HEAD)"
git -C "$PUSHER_S" pull -q --ff-only
commit_file "$PUSHER_S" other.txt other "upstream: other"
git -C "$PUSHER_S" push -q origin master
main_head_before="$(git -C "$CLONE_S" rev-parse HEAD)"
main_status_before="$(git -C "$CLONE_S" status --porcelain)"
ship_in "$WT_S2"
assert_output "moved origin: exit 0" "0" "$RC"
check_fields "moved origin" status=shipped attempts=1 local_default_behind=3
assert_output "moved origin: origin master == HEAD" "$(git -C "$WT_S2" rev-parse HEAD)" "$(origin_master "$ORIGIN")"
assert_output "moved origin: rebased (new sha)" "different" \
    "$([ "$(git -C "$WT_S2" rev-parse HEAD)" != "$s2_before" ] && echo different || echo same)"
assert_output "moved origin: parent is the upstream commit" "upstream: other" "$(git -C "$WT_S2" log -1 --format=%s HEAD~1)"
assert_output "moved origin: linear history on origin" "feat: s2|upstream: other|feat: s1|seed" \
    "$(git --git-dir="$ORIGIN" log --format=%s master | paste -sd '|' -)"
assert_output "moved origin: local master sha unchanged" "$main_master" "$(git -C "$CLONE_S" rev-parse master)"
assert_output "moved origin: main-tree HEAD unchanged" "$main_head_before" "$(git -C "$CLONE_S" rev-parse HEAD)"
assert_output "moved origin: main-tree checkout unchanged" "$main_status_before" "$(git -C "$CLONE_S" status --porcelain)"
assert_output "moved origin: main-tree files unchanged" "no" "$([ -e "$CLONE_S/s2.txt" ] && echo yes || echo no)"

# identical change already upstream -> already-landed
WT_S3="$(make_worktree "$CLONE_S" s3)"
commit_file "$WT_S3" same.txt same "feat: same change"
git -C "$PUSHER_S" pull -q --ff-only
commit_file "$PUSHER_S" same.txt same "feat: same change (pushed elsewhere)"
git -C "$PUSHER_S" push -q origin master
origin_before="$(origin_master "$ORIGIN")"
ship_in "$WT_S3"
assert_output "already-landed: exit 0" "0" "$RC"
check_fields "already-landed" status=already-landed
assert_output "already-landed: origin unchanged" "$origin_before" "$(origin_master "$ORIGIN")"
assert_output "already-landed: HEAD at origin/master" "$origin_before" "$(git -C "$WT_S3" rev-parse HEAD)"

# --- ship: refusals ---
echo ""
echo "ship: refusals"
WT_SR0="$(make_worktree "$CLONE_S" sr0)"
ship_in "$WT_SR0"
expect_refusal "ship refuses ahead=0" "exactly one commit"
echo "wip" >"$WT_SR0/wip.txt"
ship_in "$WT_SR0"
expect_refusal "ship refuses dirty (ahead=0)" "dirty"

WT_SR2="$(make_worktree "$CLONE_S" sr2)"
commit_file "$WT_SR2" r1.txt 1 "r1"
commit_file "$WT_SR2" r2.txt 2 "r2"
origin_before="$(origin_master "$ORIGIN")"
ship_in "$WT_SR2"
expect_refusal "ship refuses ahead=2" "found 2"
assert_output "ship refuses ahead=2: origin unchanged" "$origin_before" "$(origin_master "$ORIGIN")"

WT_SRD="$(make_worktree "$CLONE_S" srd)"
commit_file "$WT_SRD" d.txt 1 "d"
echo "2" >"$WT_SRD/d.txt"
ship_in "$WT_SRD"
expect_refusal "ship refuses dirty (ahead=1)" "dirty"
assert_output "ship refuses dirty: origin unchanged" "$origin_before" "$(origin_master "$ORIGIN")"

# ship refuses when origin/master is unknown
WT_SU="$(make_worktree "$CLONE_S" su)"
commit_file "$WT_SU" su.txt 1 "su"
git -C "$WT_SU" update-ref -d refs/remotes/origin/master
ship_in "$WT_SU"
expect_refusal "ship refuses unknown origin/master" "run wrapup.sh preflight first"
git -C "$WT_SU" fetch -q origin master

# ship refuses on fetch failure and leaves HEAD intact
CLONE_SF="$(make_clone "$ORIGIN")"
commit_file "$CLONE_SF" sf.txt 1 "sf"
sf_head="$(git -C "$CLONE_SF" rev-parse HEAD)"
git -C "$CLONE_SF" remote set-url origin "$TMP_ROOT/missing-origin.git"
ship_in "$CLONE_SF"
expect_refusal "ship refuses fetch failure" "git fetch origin master failed"
assert_output "ship fetch failure: HEAD intact" "$sf_head" "$(git -C "$CLONE_SF" rev-parse HEAD)"

cd "$WT_SRD"
run_wrapup ship extra
assert_output "ship: extra argument exits 1" "1" "$RC"
cd "$REPO_ROOT"

# --- ship: rebase conflict ---
echo ""
echo "ship: conflict"
WT_SC="$(make_worktree "$CLONE_S" sc)"
commit_file "$WT_SC" README.md "ours" "feat: edit readme"
sc_before="$(git -C "$WT_SC" rev-parse HEAD)"
git -C "$PUSHER_S" pull -q --ff-only
commit_file "$PUSHER_S" README.md "theirs" "upstream: edit readme"
git -C "$PUSHER_S" push -q origin master
origin_before="$(origin_master "$ORIGIN")"
ship_in "$WT_SC"
assert_output "conflict: exit 3" "3" "$RC"
check_fields "conflict" status=conflict files=README.md
assert_contains "conflict: reason explains how to continue" "$(json_get "$OUT" reason)" "rebase --continue"
sc_git_dir="$(git -C "$WT_SC" rev-parse --path-format=absolute --git-dir)"
assert_output "conflict: rebase left in progress" "yes" \
    "$([ -d "$sc_git_dir/rebase-merge" ] || [ -d "$sc_git_dir/rebase-apply" ] && echo yes || echo no)"
assert_output "conflict: origin unchanged" "$origin_before" "$(origin_master "$ORIGIN")"

# linked worktree rebase-in-progress check (must inspect GIT_DIR_ABS, not COMMON_DIR_ABS)
preflight_in "$WT_SC"
expect_refusal "conflict: preflight in linked worktree sees rebase in progress" "rebase is in progress"

# abort -> HEAD back on the pre-ship sha
git -C "$WT_SC" rebase --abort
assert_output "conflict abort: HEAD equals pre-ship sha" "$sc_before" "$(git -C "$WT_SC" rev-parse HEAD)"

# re-run, resolve, continue, re-run ship -> shipped
ship_in "$WT_SC"
assert_output "conflict again: exit 3" "3" "$RC"
printf 'ours and theirs\n' >"$WT_SC/README.md"
git -C "$WT_SC" add README.md
(cd "$WT_SC" && GIT_EDITOR=true git rebase --continue >/dev/null 2>&1)
ship_in "$WT_SC"
assert_output "conflict resolved: exit 0" "0" "$RC"
check_fields "conflict resolved" status=shipped
assert_output "conflict resolved: origin master == HEAD" "$(git -C "$WT_SC" rev-parse HEAD)" "$(origin_master "$ORIGIN")"
assert_output "conflict resolved: resolution on origin" "ours and theirs" "$(git --git-dir="$ORIGIN" show master:README.md)"

# --- ship: rejected by the server & landed-despite-client-error ---
echo ""
echo "ship: rejected"
WT_SJ="$(make_worktree "$CLONE_S" sj)"
commit_file "$WT_SJ" j.txt j "feat: rejected"
sj_before="$(git -C "$WT_SJ" rev-parse HEAD)"
origin_before="$(origin_master "$ORIGIN")"
printf '#!/bin/sh\necho "pre-receive: rejected by test" >&2\nexit 1\n' >"$ORIGIN/hooks/pre-receive"
chmod +x "$ORIGIN/hooks/pre-receive"
ship_in "$WT_SJ"
rm -f "$ORIGIN/hooks/pre-receive"
assert_output "rejected: exit 4" "4" "$RC"
check_fields "rejected" status=rejected attempts=1
assert_contains "rejected: reason" "$(json_get "$OUT" reason)" "rejected"
assert_contains "rejected: push output reported" "$(json_get "$OUT" output)" "pre-receive"
assert_output "rejected: origin unchanged" "$origin_before" "$(origin_master "$ORIGIN")"
assert_output "rejected: local commit intact" "$sj_before" "$(git -C "$WT_SJ" rev-parse HEAD)"
assert_output "rejected: still one ahead" "1" "$(ahead_of "$WT_SJ")"

# push landed despite a client-side error -> ancestor check succeeds -> shipped
WT_SL="$(make_worktree "$CLONE_S" sl)"
commit_file "$WT_SL" l.txt l "feat: client error after landing"
sl_hook="$(git -C "$CLONE_S" rev-parse --path-format=absolute --git-common-dir)/hooks/pre-push"
{
    printf '#!/bin/sh\ncat >/dev/null\nrm -f "$0"\n'
    printf 'unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX\n'
    printf 'git -C %q push -q origin HEAD:refs/heads/master\n' "$WT_SL"
    printf 'echo "simulated client error after push" >&2\nexit 1\n'
} >"$sl_hook"
chmod +x "$sl_hook"
ship_in "$WT_SL"
rm -f "$sl_hook"
assert_output "landed despite client error: exit 0" "0" "$RC"
check_fields "landed despite client error" status=shipped attempts=1
assert_output "landed despite client error: origin master == HEAD" "$(git -C "$WT_SL" rev-parse HEAD)" "$(origin_master "$ORIGIN")"

# --- ship: retry under concurrent pushes ---
echo ""
echo "ship: retry"

# write_race_hook <clone> <pusher> <one-shot|always>: pre-push hook in clone
# (shared by its worktrees) that lands a commit on origin from pusher right
# before every push of clone, so that push loses the race. one-shot removes
# itself after the first run
write_race_hook() {
    local clone="$1" pusher="$2" mode="$3" hook
    hook="$(git -C "$clone" rev-parse --path-format=absolute --git-common-dir)/hooks/pre-push"
    {
        printf '#!/bin/sh\ncat >/dev/null\n'
        printf 'unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX\n'
        [ "$mode" = "one-shot" ] && printf 'rm -f "$0"\n'
        printf 'cd %q || exit 1\n' "$pusher"
        printf 'n=$(cat .git/race-count 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" >.git/race-count\n'
        printf 'git pull -q --ff-only && echo "$n" >"race-$n.txt" && git add "race-$n.txt" &&\n'
        printf '    git commit -q -m "upstream: race $n" && git push -q origin master >/dev/null 2>&1\n'
        printf 'exit 0\n'
    } >"$hook"
    chmod +x "$hook"
}

# ship_bg <dir> <prefix>: run `wrapup.sh ship` from dir in the background;
# stdout, stderr and the exit code land in <prefix>.out/.err/.rc
ship_bg() {
    (
        cd "$1" || exit 0
        rc=0
        bash "$WRAPUP" ship >"$2.out" 2>"$2.err" || rc=$?
        echo "$rc" >"$2.rc"
    ) &
}

# origin_subjects <origin>: subjects on origin master, newest first, joined with "|"
origin_subjects() {
    git --git-dir="$1" log --format=%s master | paste -sd '|' -
}

# origin_merges <origin>: number of merge commits on origin master
origin_merges() {
    git --git-dir="$1" rev-list --merges --count master
}

ORIGIN_R="$(make_origin)"
CLONE_R="$(make_clone "$ORIGIN_R")"
PUSHER_R="$(make_clone "$ORIGIN_R")"

# (a) the first push loses the race to another clone -> fetch, rebase, retry
WT_RA="$(make_worktree "$CLONE_R" ra)"
commit_file "$WT_RA" ra.txt ra "feat: ra"
write_race_hook "$CLONE_R" "$PUSHER_R" one-shot
ship_in "$WT_RA"
assert_output "race once: exit 0" "0" "$RC"
check_fields "race once" status=shipped attempts=2
assert_output "race once: one-shot hook ran" "no" \
    "$([ -e "$CLONE_R/.git/hooks/pre-push" ] && echo yes || echo no)"
assert_contains "race once: first push rejected, then retried" "$ERR" "retrying (1/3)"
assert_output "race once: origin master == HEAD" "$(git -C "$WT_RA" rev-parse HEAD)" "$(origin_master "$ORIGIN_R")"
assert_output "race once: linear history, nothing lost" "feat: ra|upstream: race 1|seed" "$(origin_subjects "$ORIGIN_R")"

# every attempt loses the race -> retries exhausted, exit 4, commit intact
WT_RX="$(make_worktree "$CLONE_R" rx)"
commit_file "$WT_RX" rx.txt rx "feat: rx"
write_race_hook "$CLONE_R" "$PUSHER_R" always
ship_in "$WT_RX"
rm -f "$CLONE_R/.git/hooks/pre-push"
assert_output "race always: exit 4" "4" "$RC"
check_fields "race always" status=rejected attempts=3
assert_contains "race always: reason says retries ran out" "$(json_get "$OUT" reason)" "rejected 3 times"
assert_output "race always: still one ahead" "1" "$(ahead_of "$WT_RX")"
assert_output "race always: patch not on origin" "no" \
    "$(git --git-dir="$ORIGIN_R" log --format=%s master | grep -qxF 'feat: rx' && echo yes || echo no)"
# a re-run once the race is over lands it
ship_in "$WT_RX"
assert_output "race always, re-run: exit 0" "0" "$RC"
check_fields "race always, re-run" status=shipped attempts=1

# (b) two worktrees of the same clone ship in parallel, 5 rounds: sibling
# worktrees share refs/remotes/origin/*, so this also exercises ref-lock races
wt_retries=0
for round in 1 2 3 4 5; do
    wt_a="$(make_worktree "$CLONE_R" "pa$round")"
    wt_b="$(make_worktree "$CLONE_R" "pb$round")"
    commit_file "$wt_a" "pa$round.txt" a "feat: pa$round"
    commit_file "$wt_b" "pb$round.txt" b "feat: pb$round"
    before="$(git --git-dir="$ORIGIN_R" rev-list --count master)"
    ship_bg "$wt_a" "$TMP_ROOT/pa$round"
    ship_bg "$wt_b" "$TMP_ROOT/pb$round"
    wait
    for side in a b; do
        p="$TMP_ROOT/p$side$round"
        OUT="$(cat "$p.out")"
        assert_output "worktrees round $round ($side): exit 0" "0" "$(cat "$p.rc")"
        assert_output "worktrees round $round ($side): shipped" "shipped" "$(json_get "$OUT" status)"
        att="$(json_get "$OUT" attempts)"
        assert_output "worktrees round $round ($side): attempts >= 1" "yes" "$([ "$att" -ge 1 ] && echo yes || echo no)"
        if [ "$att" -gt 1 ]; then
            wt_retries=$((wt_retries + att - 1))
            assert_contains "worktrees round $round ($side): retry logged" "$(cat "$p.err")" "retrying"
        fi
        assert_output "worktrees round $round ($side): patch on origin" "1" \
            "$(git --git-dir="$ORIGIN_R" log --format=%s master | grep -cxF "feat: p$side$round" || true)"
    done
    assert_output "worktrees round $round: both patches added, nothing lost" "$((before + 2))" \
        "$(git --git-dir="$ORIGIN_R" rev-list --count master)"
    assert_output "worktrees round $round: linear history" "0" "$(origin_merges "$ORIGIN_R")"
done
echo "  info: parallel worktree rounds observed $wt_retries retries"
assert_output "worktrees: every earlier commit still on origin" "yes" \
    "$(git --git-dir="$ORIGIN_R" merge-base --is-ancestor "$(git -C "$WT_RA" rev-parse HEAD)" master && echo yes || echo no)"
assert_output "worktrees: local master untouched" "$(git --git-dir="$ORIGIN_R" rev-list --max-parents=0 master)" \
    "$(git -C "$CLONE_R" rev-parse master)"

# (c) two clones ship in parallel -> both land
CLONE_R2="$(make_clone "$ORIGIN_R")"
clone_retries=0
for round in 1 2 3; do
    wt_a="$(make_worktree "$CLONE_R" "ca$round")"
    wt_b="$(make_worktree "$CLONE_R2" "cb$round")"
    commit_file "$wt_a" "ca$round.txt" a "feat: ca$round"
    commit_file "$wt_b" "cb$round.txt" b "feat: cb$round"
    before="$(git --git-dir="$ORIGIN_R" rev-list --count master)"
    ship_bg "$wt_a" "$TMP_ROOT/ca$round"
    ship_bg "$wt_b" "$TMP_ROOT/cb$round"
    wait
    for side in a b; do
        p="$TMP_ROOT/c$side$round"
        OUT="$(cat "$p.out")"
        assert_output "clones round $round ($side): exit 0" "0" "$(cat "$p.rc")"
        assert_output "clones round $round ($side): shipped" "shipped" "$(json_get "$OUT" status)"
        att="$(json_get "$OUT" attempts)"
        assert_output "clones round $round ($side): attempts >= 1" "yes" "$([ "$att" -ge 1 ] && echo yes || echo no)"
        if [ "$att" -gt 1 ]; then
            clone_retries=$((clone_retries + att - 1))
            assert_contains "clones round $round ($side): retry logged" "$(cat "$p.err")" "retrying"
        fi
    done
    assert_output "clones round $round: both patches added, nothing lost" "$((before + 2))" \
        "$(git --git-dir="$ORIGIN_R" rev-list --count master)"
    assert_output "clones round $round: linear history" "0" "$(origin_merges "$ORIGIN_R")"
done
echo "  info: parallel clone rounds observed $clone_retries retries"

# --- classify_push ---
echo ""
echo "classify_push"
cls() { (source "$WRAPUP" && classify_push "$1"); }
assert_output "classify: fetch first" "retry" "$(cls $'To o\n!\tHEAD:refs/heads/master\t[rejected] (fetch first)\nDone')"
assert_output "classify: non-fast-forward" "retry" "$(cls $'!\tHEAD:refs/heads/master\t[rejected] (non-fast-forward)')"
assert_output "classify: remote cannot lock ref" "retry" \
    "$(cls $'!\tHEAD:refs/heads/master\t[remote rejected] (cannot lock ref \'refs/heads/master\': is at x but expected y)')"
assert_output "classify: remote failed to update ref" "retry" "$(cls $'!\tHEAD:refs/heads/master\t[remote rejected] (failed to update ref)')"
assert_output "classify: remote incorrect old value" "retry" "$(cls $'!\tHEAD:refs/heads/master\t[remote rejected] (incorrect old value provided)')"
assert_output "classify: pre-receive declined" "fail" "$(cls $'!\tHEAD:refs/heads/master\t[remote rejected] (pre-receive hook declined)')"
assert_output "classify: network error" "fail" "$(cls 'fatal: unable to access origin')"
assert_output "classify: reason text outside the status line is ignored" "fail" "$(cls $'remote: non-fast-forward\n!\tHEAD:refs/heads/master\t[remote rejected] (hook declined)')"

# cleanup_in <dir>: run `wrapup.sh cleanup` from dir; sets OUT, ERR, RC
cleanup_in() {
    local here="$PWD"
    cd "$1"
    run_wrapup cleanup
    cd "$here"
}

# exists <path>: "yes" when the path exists, else "no"
exists() {
    if [ -e "$1" ]; then echo yes; else echo no; fi
}

# has_ref <repo> <ref>: "yes" when the ref exists, else "no"
has_ref() {
    if git -C "$1" show-ref --verify --quiet "$2"; then echo yes; else echo no; fi
}

# branch_config <repo> <branch>: the branch.<branch>.* config entries, joined with "|"
branch_config() {
    git -C "$1" config --get-regexp "^branch\.$2\." 2>/dev/null | paste -sd '|' - || true
}

# --- cleanup: shipped worktree, feature branch, default ---
echo ""
echo "cleanup: cleaned"
ORIGIN_K="$(make_origin)"
CLONE_K="$(make_clone "$ORIGIN_K")"
# ignored files: info/exclude lives in the common dir, so it applies to every worktree
printf '.env\nvenv/\n' >>"$CLONE_K/.git/info/exclude"
k_master="$(git -C "$CLONE_K" rev-parse master)"
k_head="$(git -C "$CLONE_K" rev-parse HEAD)"

WT_K="$(make_worktree "$CLONE_K" x)"
WT_K_REAL="$(real "$WT_K")"
commit_file "$WT_K" sub/k.txt k "feat: k"
ship_in "$WT_K"
assert_output "worktree: shipped first" "shipped" "$(json_get "$OUT" status)"
git -C "$WT_K" config branch.worktree-x.remote origin
git -C "$WT_K" config branch.worktree-x.merge refs/heads/master
echo "SECRET=1" >"$WT_K/.env"
mkdir -p "$WT_K/venv/bin"
echo "py" >"$WT_K/venv/bin/python"
k_status_before="$(git -C "$CLONE_K" status --porcelain --untracked-files=no)"
cleanup_in "$WT_K/sub"
assert_output "worktree: exit 0" "0" "$RC"
check_fields "worktree" status=cleaned "removed_worktree=$WT_K_REAL" deleted_branch=worktree-x \
    "deleted_ignored=.env|venv/" "cwd=$(real "$CLONE_K")" local_default_behind=1
assert_output "worktree: .worktrees/x gone" "no" "$(exists "$WT_K")"
assert_output "worktree: not listed by git worktree list" "no" \
    "$(git -C "$CLONE_K" worktree list --porcelain | grep -qxF "worktree $WT_K_REAL" && echo yes || echo no)"
assert_output "worktree: branch ref gone" "no" "$(has_ref "$CLONE_K" refs/heads/worktree-x)"
assert_output "worktree: branch config gone" "" "$(branch_config "$CLONE_K" worktree-x)"
assert_output "worktree: local master untouched" "$k_master" "$(git -C "$CLONE_K" rev-parse master)"
assert_output "worktree: main-tree HEAD untouched" "$k_head" "$(git -C "$CLONE_K" rev-parse HEAD)"
assert_output "worktree: main-tree branch untouched" "master" "$(git -C "$CLONE_K" rev-parse --abbrev-ref HEAD)"
assert_output "worktree: main-tree checkout untouched" "$k_status_before" \
    "$(git -C "$CLONE_K" status --porcelain --untracked-files=no)"
assert_output "worktree: patch still on origin" "feat: k" "$(git --git-dir="$ORIGIN_K" log -1 --format=%s master)"

# feature branch in the main tree -> switched to master, branch deleted
CLONE_KF="$(make_clone "$ORIGIN_K")"
kf_master="$(git -C "$CLONE_KF" rev-parse master)"
git -C "$CLONE_KF" switch -q -c feat
git -C "$CLONE_KF" config branch.feat.remote origin
commit_file "$CLONE_KF" sub/f.txt f "feat: f"
ship_in "$CLONE_KF"
assert_output "feature: shipped first" "shipped" "$(json_get "$OUT" status)"
echo "keep" >"$CLONE_KF/notes.txt"
cleanup_in "$CLONE_KF/sub"
assert_output "feature: exit 0" "0" "$RC"
check_fields "feature" status=cleaned removed_worktree= deleted_branch=feat deleted_ignored= \
    "cwd=$(real "$CLONE_KF")" local_default_behind=1
assert_output "feature: switched to master" "master" "$(git -C "$CLONE_KF" rev-parse --abbrev-ref HEAD)"
assert_output "feature: local master not moved" "$kf_master" "$(git -C "$CLONE_KF" rev-parse master)"
assert_output "feature: branch deleted" "no" "$(has_ref "$CLONE_KF" refs/heads/feat)"
assert_output "feature: branch config gone" "" "$(branch_config "$CLONE_KF" feat)"
assert_output "feature: untracked file kept" "keep" "$(cat "$CLONE_KF/notes.txt")"

# feature cleanup when local master does not exist -> local_default_behind=0, DWIM-creates master
CLONE_KNM="$(make_clone "$ORIGIN_K")"
git -C "$CLONE_KNM" switch -q -c feat-nomaster
git -C "$CLONE_KNM" branch -D master >/dev/null
commit_file "$CLONE_KNM" nm.txt nm "feat: nm"
ship_in "$CLONE_KNM"
check_fields "ship without local master" status=shipped local_default_behind=0
cleanup_in "$CLONE_KNM"
assert_output "cleanup without local master: exit 0" "0" "$RC"
check_fields "cleanup without local master" status=cleaned deleted_branch=feat-nomaster local_default_behind=0
assert_output "cleanup without local master: switched to DWIM master" "master" \
    "$(git -C "$CLONE_KNM" rev-parse --abbrev-ref HEAD)"

# place=default -> nothing-to-clean
CLONE_KD="$(make_clone "$ORIGIN_K")"
cleanup_in "$CLONE_KD"
assert_output "default: exit 0" "0" "$RC"
check_fields "default" status=nothing-to-clean branch=master
assert_output "default: still on master" "master" "$(git -C "$CLONE_KD" rev-parse --abbrev-ref HEAD)"

cd "$CLONE_KD"
run_wrapup cleanup extra
assert_output "cleanup: extra argument exits 1" "1" "$RC"
cd "$REPO_ROOT"

# --- cleanup: refusals ---
echo ""
echo "cleanup: refusals"

# locked worktree -> git worktree remove fails, exit 2, worktree and branch kept
WT_KL="$(make_worktree "$CLONE_K" kl)"
commit_file "$WT_KL" kl.txt kl "feat: kl"
ship_in "$WT_KL"
git -C "$CLONE_K" worktree lock "$WT_KL"
cleanup_in "$WT_KL"
expect_refusal "refuse: locked worktree (worktree remove failed)" "worktree remove"
assert_output "refuse: locked worktree kept" "yes" "$(exists "$WT_KL/kl.txt")"
assert_output "refuse: locked worktree branch kept" "yes" "$(has_ref "$CLONE_K" refs/heads/worktree-kl)"
git -C "$CLONE_K" worktree unlock "$WT_KL"

# cleanup fetch failure -> exit 2, branch kept
CLONE_KFF="$(make_clone "$ORIGIN_K")"
git -C "$CLONE_KFF" switch -q -c feat
commit_file "$CLONE_KFF" kff.txt kff "feat: kff"
ship_in "$CLONE_KFF"
git -C "$CLONE_KFF" remote set-url origin "$TMP_ROOT/missing-origin.git"
cleanup_in "$CLONE_KFF"
expect_refusal "refuse: cleanup fetch failure" "git fetch origin master failed"
assert_output "refuse: cleanup fetch failure keeps branch" "yes" "$(has_ref "$CLONE_KFF" refs/heads/feat)"

# feature-cleanup git switch failure (untracked file in main tree that master tracks)
CLONE_KSW="$(make_clone "$ORIGIN_K")"
git -C "$CLONE_KSW" switch -q -c feat
git -C "$CLONE_KSW" rm -q README.md
git -C "$CLONE_KSW" commit -q -m "feat: drop readme"
ship_in "$CLONE_KSW"
echo "conflict-untracked" >"$CLONE_KSW/README.md"
cleanup_in "$CLONE_KSW"
expect_refusal "refuse: feature switch failure" "git switch master failed"
assert_output "refuse: feature switch failure stays on feat" "feat" "$(git -C "$CLONE_KSW" rev-parse --abbrev-ref HEAD)"
assert_output "refuse: feature switch failure keeps branch" "yes" "$(has_ref "$CLONE_KSW" refs/heads/feat)"

# untracked file in a shipped worktree -> worktree and branch kept
WT_KU="$(make_worktree "$CLONE_K" ku)"
commit_file "$WT_KU" ku.txt ku "feat: ku"
ship_in "$WT_KU"
echo "junk" >"$WT_KU/junk.txt"
cleanup_in "$WT_KU"
expect_refusal "refuse: untracked file" "untracked"
check_fields "refuse: untracked file" "files=?? junk.txt"
assert_output "refuse: untracked file: worktree kept" "yes" "$(exists "$WT_KU/junk.txt")"
assert_output "refuse: untracked file: branch kept" "yes" "$(has_ref "$CLONE_K" refs/heads/worktree-ku)"

# modified tracked file in a shipped worktree -> refused too
WT_KM="$(make_worktree "$CLONE_K" km)"
echo "edited" >"$WT_KM/README.md"
cleanup_in "$WT_KM"
expect_refusal "refuse: modified file" "uncommitted"
assert_output "refuse: modified file: edit kept" "edited" "$(cat "$WT_KM/README.md")"

# branch not in origin/master
WT_KN="$(make_worktree "$CLONE_K" kn)"
commit_file "$WT_KN" kn.txt kn "feat: kn (not shipped)"
cleanup_in "$WT_KN"
expect_refusal "refuse: branch not in origin/master" "not in origin/master"
assert_output "refuse: not shipped: worktree kept" "yes" "$(exists "$WT_KN/kn.txt")"
assert_output "refuse: not shipped: branch kept" "yes" "$(has_ref "$CLONE_K" refs/heads/worktree-kn)"

# exec running on this branch
WT_KE="$(make_worktree "$CLONE_K" ke)"
commit_file "$WT_KE" ke.txt ke "feat: ke"
ship_in "$WT_KE"
PROG_K="$TMP_ROOT/progress/progress-20260101-ke.txt"
write_progress "$PROG_K" "$WT_KE/docs/plans/20260101-ke.md" worktree-ke
cleanup_in "$WT_KE"
expect_refusal "refuse: exec running" "$PROG_K"
assert_output "refuse: exec running: worktree kept" "yes" "$(exists "$WT_KE/ke.txt")"
rm -f "$PROG_K"

# feature cleanup while master is checked out in another worktree
CLONE_KO="$(make_clone "$ORIGIN_K")"
git -C "$CLONE_KO" switch -q -c feat
# outside the clone, so the main tree stays clean for ship
git -C "$CLONE_KO" worktree add -q "$(mk_tmp)/m" master
commit_file "$CLONE_KO" o.txt o "feat: o"
ship_in "$CLONE_KO"
assert_output "refuse: master elsewhere: shipped first" "shipped" "$(json_get "$OUT" status)"
cleanup_in "$CLONE_KO"
expect_refusal "refuse: master checked out in another worktree" "checked out in another worktree"
assert_output "refuse: master elsewhere: still on feat" "feat" "$(git -C "$CLONE_KO" rev-parse --abbrev-ref HEAD)"
assert_output "refuse: master elsewhere: branch kept" "yes" "$(has_ref "$CLONE_KO" refs/heads/feat)"

# feature cleanup with a modified tracked file
CLONE_KT="$(make_clone "$ORIGIN_K")"
git -C "$CLONE_KT" switch -q -c feat
commit_file "$CLONE_KT" t.txt t "feat: t"
ship_in "$CLONE_KT"
echo "edited" >"$CLONE_KT/t.txt"
cleanup_in "$CLONE_KT"
expect_refusal "refuse: feature with uncommitted changes" "uncommitted"
check_fields "refuse: feature with uncommitted changes" "files= M t.txt"
assert_output "refuse: feature dirty: still on feat" "feat" "$(git -C "$CLONE_KT" rev-parse --abbrev-ref HEAD)"

# --- cleanup: resume after a blocked cleanup ---
echo ""
echo "cleanup: resume"
WT_KR="$(make_worktree "$CLONE_K" kr)"
commit_file "$WT_KR" kr.txt kr "feat: kr"
ship_in "$WT_KR"
assert_output "resume: ship ok" "shipped" "$(json_get "$OUT" status)"
echo "stray" >"$WT_KR/stray.txt"
cleanup_in "$WT_KR"
assert_output "resume: cleanup refused (untracked)" "2" "$RC"
rm -f "$WT_KR/stray.txt"
preflight_in "$WT_KR"
assert_output "resume: preflight exit 0" "0" "$RC"
check_fields "resume: preflight" status=landed ahead=0 dirty=false
cleanup_in "$WT_KR"
assert_output "resume: cleanup exit 0" "0" "$RC"
check_fields "resume: cleanup" status=cleaned deleted_branch=worktree-kr
assert_output "resume: worktree gone" "no" "$(exists "$WT_KR")"
assert_output "resume: branch gone" "no" "$(has_ref "$CLONE_K" refs/heads/worktree-kr)"

# --- nested linked worktrees are not part of the main tree's patch ---
# .worktrees/ is NOT ignored here: raw `git status` shows "?? .worktrees/" and a
# plain `git add -A` would stage .worktrees/x as an embedded-repo gitlink
echo ""
echo "nested worktrees"

# gitlinks <repo>: number of gitlink (mode 160000) entries in HEAD
gitlinks() {
    git -C "$1" ls-tree -r HEAD | awk '$1 == "160000"' | wc -l | tr -d ' '
}

ORIGIN_N="$(make_origin)"

# place=default: ahead=0 with only the nested worktree untracked -> nothing to ship
CLONE_ND="$(make_clone "$ORIGIN_N")"
make_worktree "$CLONE_ND" x >/dev/null
assert_output "nested default: raw status sees .worktrees/" "?? .worktrees/" "$(git -C "$CLONE_ND" status --porcelain)"
preflight_in "$CLONE_ND"
expect_refusal "nested default: clean tree" "nothing to ship"

# place=default: ahead=1, nested worktree only -> dirty=false, commit/ship skip it
commit_file "$CLONE_ND" d.txt d "feat: d"
preflight_in "$CLONE_ND"
assert_output "nested default: preflight exit 0" "0" "$RC"
check_fields "nested default" place=default ahead=1 dirty=false
echo "d2" >"$CLONE_ND/d.txt"
mkdir -p "$CLONE_ND/sub"
preflight_in "$CLONE_ND/sub"
check_fields "nested default dirty" dirty=true
commit_in "$CLONE_ND/sub" "$(msg_file nd $'feat: d refined')"
assert_output "nested default: commit exit 0" "0" "$RC"
check_fields "nested default: commit" status=committed mode=amend
assert_output "nested default: no gitlink committed" "0" "$(gitlinks "$CLONE_ND")"
assert_output "nested default: nothing left staged" "" "$(git -C "$CLONE_ND" diff --cached --name-only)"
assert_output "nested default: change committed" "d2" "$(git -C "$CLONE_ND" show HEAD:d.txt)"
assert_output "nested default: worktree still untracked" "?? .worktrees/" "$(git -C "$CLONE_ND" status --porcelain)"
ship_in "$CLONE_ND"
assert_output "nested default: ship exit 0" "0" "$RC"
check_fields "nested default: ship" status=shipped
assert_output "nested default: origin has no gitlink" "0" \
    "$(git --git-dir="$ORIGIN_N" ls-tree -r master | awk '$1 == "160000"' | wc -l | tr -d ' ')"
cleanup_in "$CLONE_ND"
check_fields "nested default: cleanup" status=nothing-to-clean

# place=feature: new commit with the nested worktree present
CLONE_NF="$(make_clone "$ORIGIN_N")"
make_worktree "$CLONE_NF" x >/dev/null
git -C "$CLONE_NF" switch -q -c feat
echo "f" >"$CLONE_NF/f.txt"
preflight_in "$CLONE_NF"
check_fields "nested feature: dirty work" place=feature ahead=0 dirty=true
commit_in "$CLONE_NF" "$(msg_file nf $'feat: f')"
assert_output "nested feature: commit exit 0" "0" "$RC"
check_fields "nested feature: commit" status=committed mode=new
assert_output "nested feature: no gitlink committed" "0" "$(gitlinks "$CLONE_NF")"
assert_output "nested feature: nothing left staged" "" "$(git -C "$CLONE_NF" diff --cached --name-only)"
assert_output "nested feature: only f.txt in the patch" "f.txt" "$(git -C "$CLONE_NF" diff --name-only origin/master HEAD)"
preflight_in "$CLONE_NF"
check_fields "nested feature: after commit" ahead=1 dirty=false
ship_in "$CLONE_NF"
assert_output "nested feature: ship exit 0" "0" "$RC"
check_fields "nested feature: ship" status=shipped
preflight_in "$CLONE_NF"
check_fields "nested feature: landed" status=landed dirty=false
cleanup_in "$CLONE_NF"
assert_output "nested feature: cleanup exit 0" "0" "$RC"
check_fields "nested feature: cleanup" status=cleaned deleted_branch=feat
assert_output "nested feature: sibling worktree kept" "yes" "$(exists "$CLONE_NF/.worktrees/x/README.md")"

# a stray file next to the worktrees is real work, not excluded
echo "stray" >"$CLONE_NF/.worktrees/stray.txt"
git -C "$CLONE_NF" switch -q -c feat2
preflight_in "$CLONE_NF"
check_fields "nested stray file" dirty=true
rm -f "$CLONE_NF/.worktrees/stray.txt"

# a linked worktree elsewhere in the tree is excluded too (not a hard-coded name)
CLONE_NT="$(make_clone "$ORIGIN_N")"
git -C "$CLONE_NT" worktree add -q --no-track "$CLONE_NT/tmpwt" -b tmpwt origin/master
git -C "$CLONE_NT" switch -q -c feat
assert_output "nested tmpwt: raw status sees tmpwt/" "?? tmpwt/" "$(git -C "$CLONE_NT" status --porcelain)"
commit_file "$CLONE_NT" t.txt t "feat: t"
preflight_in "$CLONE_NT"
check_fields "nested tmpwt" place=feature ahead=1 dirty=false
echo "t2" >"$CLONE_NT/t.txt"
commit_in "$CLONE_NT" "$(msg_file nt $'feat: t refined')"
assert_output "nested tmpwt: commit exit 0" "0" "$RC"
assert_output "nested tmpwt: no gitlink committed" "0" "$(gitlinks "$CLONE_NT")"
assert_output "nested tmpwt: nothing left staged" "" "$(git -C "$CLONE_NT" diff --cached --name-only)"
ship_in "$CLONE_NT"
check_fields "nested tmpwt: ship" status=shipped

# worktree mode: the main tree is not nested inside the linked worktree -> unchanged
WT_NW="$(make_worktree "$CLONE_NT" w)"
echo "w" >"$WT_NW/w.txt"
commit_in "$WT_NW" "$(msg_file nw $'feat: w')"
assert_output "nested: worktree mode commit" "0" "$RC"
assert_output "nested: worktree mode patch" "w.txt" "$(git -C "$WT_NW" diff --name-only origin/master HEAD)"

# worktree_excludes lists only worktrees under the current tree, as top-level literal excludes
excl() { (cd "$1" && source "$WRAPUP" && TOPLEVEL="$(canon_path "$(git rev-parse --show-toplevel)")" && worktree_excludes); }
assert_output "worktree_excludes: main tree" ":(top,exclude,literal).worktrees/w|:(top,exclude,literal)tmpwt" \
    "$(excl "$CLONE_NT" | LC_ALL=C sort | paste -sd '|' -)"
assert_output "worktree_excludes: from a linked worktree" "" "$(excl "$WT_NW")"
assert_output "worktree_excludes: none" "" "$(excl "$(make_clone "$ORIGIN_N")")"

echo ""
echo "--- SKILL.md playbook ---"

SKILL_MD="$WRAPUP_DIR/SKILL.md"
assert_output "SKILL.md exists" "yes" "$(exists "$SKILL_MD")"
assert_output "SKILL.md frontmatter name" "name: wrapup" "$(sed -n 2p "$SKILL_MD")"

# every script path the skill runs resolves to a file shipped in this repo:
# ~/.gemini/config/plugins/<plugin>/<rest> -> plugins/<plugin>/<rest>
skill_paths="$(grep -oE '~/\.gemini/config/plugins/[A-Za-z0-9_./-]+\.sh' "$SKILL_MD" | sort -u)"
assert_contains "SKILL.md names the wrapup.sh path" "$skill_paths" \
    "~/.gemini/config/plugins/workflow/skills/wrapup/scripts/wrapup.sh"
while IFS= read -r p; do
    [ -n "$p" ] || continue
    assert_output "SKILL.md path resolves: $p" "yes" "$(exists "$REPO_ROOT/plugins/${p#\~/.gemini/config/plugins/}")"
done <<<"$skill_paths"

# every `wrapup.sh <phase>` the skill names is a phase the script implements;
# the phases run in an empty dir outside any repo, so they refuse without side effects
skill_phases="$(grep -oE 'wrapup\.sh [a-z][a-z-]*' "$SKILL_MD" | awk '{print $2}' | sort -u)"
for want in preflight commit ship cleanup; do
    assert_output "SKILL.md names phase $want" "yes" "$(grep -qxF "$want" <<<"$skill_phases" && echo yes || echo no)"
done
NOREPO="$(mk_tmp)"
while IFS= read -r ph; do
    [ -n "$ph" ] || continue
    assert_output "phase '$ph' is dispatched in wrapup.sh" "yes" \
        "$(grep -qE "^    $ph\) phase_" "$WRAPUP" && echo yes || echo no)"
    (cd "$NOREPO" && GIT_CEILING_DIRECTORIES="$TMP_ROOT" run_wrapup "$ph" && printf '%s' "$ERR" >"$NOREPO/err-$ph")
    case "$(cat "$NOREPO/err-$ph")" in
    *"unknown phase"*) assert_output "phase '$ph' is accepted by wrapup.sh" "accepted" "unknown" ;;
    *) assert_output "phase '$ph' is accepted by wrapup.sh" "accepted" "accepted" ;;
    esac
done <<<"$skill_phases"

# --- acceptance: one full run, declined push, own tree only ---
# the end-to-end path of the skill: preflight -> commit -> (push declined) ->
# re-run preflight skips commit -> ship -> cleanup; a sibling worktree survives
echo ""
echo "--- acceptance ---"
ORIGIN_A="$(make_origin)"
CLONE_A="$(make_clone "$ORIGIN_A")"
a_master="$(git -C "$CLONE_A" rev-parse master)"
WT_A="$(make_worktree "$CLONE_A" a)"
WT_AS="$(make_worktree "$CLONE_A" sibling)"
echo "sibling wip" >"$WT_AS/wip.txt"
echo "work" >"$WT_A/a.txt"

preflight_in "$WT_A"
check_fields "accept: first preflight" status=ready ahead=0 dirty=true
commit_in "$WT_A" "$(msg_file accept $'feat: a')"
check_fields "accept: commit" status=committed mode=new
a_sha="$(json_get "$OUT" sha)"
a_origin_before="$(origin_master "$ORIGIN_A")"

# push declined: nothing ran after commit; re-running wrapup resumes at the question
preflight_in "$WT_A"
assert_output "declined push: re-run preflight exit 0" "0" "$RC"
check_fields "declined push: re-run preflight" status=ready ahead=1 dirty=false
assert_output "declined push: origin untouched" "$a_origin_before" "$(origin_master "$ORIGIN_A")"
assert_contains "declined push: SKILL.md skips commit when ahead=1 and clean" "$(cat "$SKILL_MD")" \
    'If `ahead` is 1 and `dirty` is false, the patch already exists'

ship_in "$WT_A"
check_fields "accept: ship" status=shipped attempts=1 local_default_behind=1
assert_output "accept: the committed patch is what landed" "$a_sha" "$(origin_master "$ORIGIN_A")"
cleanup_in "$WT_A"
check_fields "accept: cleanup" status=cleaned deleted_branch=worktree-a
assert_output "accept: worktree gone" "no" "$(exists "$WT_A")"
assert_output "accept: branch gone" "no" "$(has_ref "$CLONE_A" refs/heads/worktree-a)"
assert_output "accept: local master untouched" "$a_master" "$(git -C "$CLONE_A" rev-parse master)"
assert_output "own tree: sibling worktree kept" "sibling wip" "$(cat "$WT_AS/wip.txt")"
assert_output "own tree: sibling branch kept" "yes" "$(has_ref "$CLONE_A" refs/heads/worktree-sibling)"
assert_output "own tree: sibling still listed" "yes" \
    "$(git -C "$CLONE_A" worktree list --porcelain | grep -qxF "worktree $(real "$WT_AS")" && echo yes || echo no)"

# no phase takes a path or branch argument
cd "$WT_AS"
run_wrapup preflight "$CLONE_A"
assert_output "own tree: preflight with a path argument exits 1" "1" "$RC"
run_wrapup commit --message-file "$(msg_file accept2 'feat: x')" worktree-a
assert_output "own tree: commit with a branch argument exits 1" "1" "$RC"
cd "$REPO_ROOT"

# --- acceptance: checked branch deletion ---
# a post-checkout hook moves the feature branch to an unshipped commit right after
# cleanup's `git switch`: the checked `update-ref -d <verified-sha>` must refuse
echo ""
echo "--- acceptance: checked deletion ---"
CLONE_AD="$(make_clone "$ORIGIN_A")"
git -C "$CLONE_AD" switch -q -c feat
commit_file "$CLONE_AD" d.txt d "feat: d"
ship_in "$CLONE_AD"
assert_output "checked deletion: shipped first" "shipped" "$(json_get "$OUT" status)"
ad_moved="$(git -C "$CLONE_AD" commit-tree -p HEAD -m "unshipped" "$(git -C "$CLONE_AD" rev-parse 'HEAD^{tree}')")"
mkdir -p "$CLONE_AD/.git/hooks"
printf '#!/bin/sh\ngit update-ref refs/heads/feat %s\n' "$ad_moved" >"$CLONE_AD/.git/hooks/post-checkout"
chmod +x "$CLONE_AD/.git/hooks/post-checkout"
cleanup_in "$CLONE_AD"
expect_refusal "checked deletion: branch moved after verification" "moved after it was verified"
assert_output "checked deletion: moved branch kept" "$ad_moved" "$(git -C "$CLONE_AD" rev-parse refs/heads/feat)"

# --- acceptance: end-to-end on a `main` default branch (not `master`) ---
echo ""
echo "--- acceptance: default branch main ---"
BASE_M="$(mk_tmp)"
ORIGIN_M="$BASE_M/origin.git"
SEED_M="$BASE_M/seed"
git init -q -b main --bare "$ORIGIN_M"
git init -q -b main "$SEED_M"
echo "seed" >"$SEED_M/README.md"
git -C "$SEED_M" add README.md
git -C "$SEED_M" commit -q -m "seed"
git -C "$SEED_M" remote add origin "$ORIGIN_M"
git -C "$SEED_M" push -q origin main
CLONE_M="$(make_clone "$ORIGIN_M")"
WT_M="$CLONE_M/.worktrees/m1"
git -C "$CLONE_M" worktree add -q --no-track "$WT_M" -b worktree-m1 origin/main
echo "m" >"$WT_M/m.txt"
preflight_in "$WT_M"
check_fields "main preflight" status=ready default=main branch=worktree-m1
commit_in "$WT_M" "$(msg_file m1 $'feat: on main')"
check_fields "main commit" status=committed mode=new
m_sha="$(json_get "$OUT" sha)"
ship_in "$WT_M"
check_fields "main ship" status=shipped attempts=1 local_default_behind=1
assert_output "main ship: origin main == committed sha" "$m_sha" "$(git --git-dir="$ORIGIN_M" rev-parse main)"
cleanup_in "$WT_M"
check_fields "main cleanup" status=cleaned deleted_branch=worktree-m1
assert_output "main cleanup: worktree gone" "no" "$(exists "$WT_M")"

# --- acceptance: static invariants of the helper and the playbook ---
echo ""
echo "--- acceptance: invariants ---"
# no force of any kind, no hook bypass; a `+` refspec is only legitimate in
# fetch_default (updates refs/remotes/origin/*)
wrapup_code="$(grep -vE '^[[:space:]]*#' "$WRAPUP")"
for bad in '--force' '--no-verify' 'branch -D' 'push -f'; do
    assert_output "no force: wrapup.sh never uses '$bad'" "no" \
        "$(grep -qF -- "$bad" <<<"$wrapup_code" && echo yes || echo no)"
done
assert_output "no force: '+' refspecs only in git fetch" "" \
    "$(grep -E '\+(refs/|HEAD)' <<<"$wrapup_code" | grep -vF 'git fetch' || true)"
assert_contains "SKILL.md hard rule: no force" "$(cat "$SKILL_MD")" \
    '**Never** use `--force` (of any kind), `--no-verify`, `git branch -D`, or `git worktree remove --force`.'
assert_contains "SKILL.md landed path asks before cleanup" "$(cat "$SKILL_MD")" \
    'Run step 5 (`cleanup`) only if confirmed'

# push confirmation, layer 1: the playbook asks before `ship` and stops after commit when headless
ask_line="$(grep -nF 'Then `ask_question`' "$SKILL_MD" | head -1 | cut -d: -f1)"
ship_line="$(grep -nxF 'Run `wrapup.sh ship`.' "$SKILL_MD" | cut -d: -f1)"
assert_output "push confirmation: ask_question comes before running ship" "yes" \
    "$([ -n "$ask_line" ] && [ -n "$ship_line" ] && [ "$ask_line" -lt "$ship_line" ] && echo yes || echo no)"
assert_contains "push confirmation: headless stops after commit" "$(cat "$SKILL_MD")" \
    '**Headless or subagent session: stop after `commit`.**'
# layer 2: the autonomous-exec hook force-asks the SKILL.md helper's `ship` phase
# (non-ship and argument boundary cases live in autonomous-exec-hook.py --test)
HOOK_PY="$REPO_ROOT/plugins/planning/scripts/autonomous-exec-hook.py"
skill_helper="$(grep -oE '~/\.gemini/config/plugins/[A-Za-z0-9_./-]+/wrapup\.sh' "$SKILL_MD" | head -1)"
hook_says_ship="$(python3 - "$HOOK_PY" "bash $skill_helper ship" <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("hook", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
print("dangerous" if mod.is_dangerous_command(sys.argv[2]) else "plain")
PY
)"
assert_output "push confirmation: hook force-asks SKILL.md's 'wrapup.sh ship'" "dangerous" "$hook_says_ship"

# summary
echo ""
echo "======================================"
echo "results: $passed passed, $failed failed"

if [ "$failed" -gt 0 ]; then
    exit 1
fi
