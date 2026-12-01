#!/bin/bash
# wrapup.sh — git mutations for the workflow:wrapup skill, in fixed phases
#
# usage: wrapup.sh <phase> [args]
#   preflight                  inspect this tree, report status ready|landed
#   commit --message-file F    turn the work into one patch (new|amend|squash)
#   ship                       rebase onto origin/<default> and push (fast-forward only)
#   cleanup                    remove this tree's own worktree and feature branch
#
# every phase prints one JSON object on stdout; diagnostics go to stderr.
# each phase recomputes its state from git, so any phase can be re-run after a stop.
# acts only on the tree of the current working directory; takes no path or branch argument.
#
# exit codes:
#   0 ok
#   1 usage or internal error
#   2 refused (a precondition failed)
#   3 rebase conflict (rebase left in progress; JSON lists files)
#   4 push rejected for a non-retryable reason, or retries exhausted
#   5 commit hook failed (tree, index, and HEAD unchanged)

set -euo pipefail

readonly EXIT_OK=0
readonly EXIT_USAGE=1
readonly EXIT_REFUSED=2
readonly EXIT_CONFLICT=3
readonly EXIT_PUSH=4
readonly EXIT_HOOK=5

# fetch / ship retry limits, active exec window, and commit message line limit
readonly FETCH_MAX_RETRIES=3
readonly SHIP_MAX_ATTEMPTS=3
readonly EXEC_ACTIVE_MINUTES=360
readonly MSG_MAX_LINE_LEN=72

WRAPUP_SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly WRAPUP_SCRIPTS_DIR

usage() {
    cat <<'EOF'
usage: wrapup.sh <phase> [args]

phases:
  preflight                  inspect this tree, report status ready|landed
  commit --message-file F    turn the work into one patch (new|amend|squash)
  ship                       rebase onto origin/<default> and push (fast-forward only)
  cleanup                    remove this tree's own worktree and feature branch

exit codes: 0 ok, 1 usage/internal error, 2 refused, 3 rebase conflict,
            4 push rejected, 5 commit hook failed
EOF
}

# json_escape <string>: print the string as a JSON string body (no surrounding quotes)
json_escape() {
    local s="$1" out="" c i code
    local LC_ALL=C
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        case "$c" in
        '"') out+='\"' ;;
        '\') out+='\\' ;;
        $'\n') out+='\n' ;;
        $'\r') out+='\r' ;;
        $'\t') out+='\t' ;;
        *)
            printf -v code '%d' "'$c"
            if [ "$code" -ge 0 ] && [ "$code" -lt 32 ]; then
                printf -v c '\\u%04x' "$code"
            fi
            out+="$c"
            ;;
        esac
    done
    printf '%s' "$out"
}

# json_str <string>: print a quoted JSON string
json_str() {
    printf '"%s"' "$(json_escape "$1")"
}

# die <exit-code> <reason> [extra-json] [extra-stderr]: print status JSON and exit
die() {
    local rc="$1" reason="$2" extra="${3:-}" detail="${4:-}" status="error"
    case "$rc" in
    "$EXIT_REFUSED") status="refused" ;;
    "$EXIT_CONFLICT") status="conflict" ;;
    "$EXIT_PUSH") status="rejected" ;;
    esac
    printf '{"status":%s,"reason":%s%s}\n' "$(json_str "$status")" "$(json_str "$reason")" "$extra"
    echo "wrapup: $reason" >&2
    [ -z "$detail" ] || printf '%s\n' "$detail" >&2
    exit "$rc"
}

# canon_path <path>: resolve symlinks in the deepest existing ancestor of path
# (the path itself may not exist, e.g. a plan file moved to completed/)
canon_path() {
    local p="$1" rest="" base
    while [ -n "$p" ] && [ ! -d "$p" ]; do
        rest="/$(basename "$p")$rest"
        p="$(dirname "$p")"
    done
    base="$(cd "$p" 2>/dev/null && pwd -P)" || base="$p"
    printf '%s%s' "${base%/}" "$rest"
}

# path_under <path> <dir>: true when path lies inside dir
path_under() {
    [ -n "$2" ] || return 1
    case "$1" in
    "$2"/*) return 0 ;;
    esac
    return 1
}

# fetch_default <default>: update origin/<default>; sibling worktrees share
# refs/remotes/origin/*, so a concurrent fetch can hold the ref lock — retry
# on "cannot lock ref" (sleep 1, max FETCH_MAX_RETRIES retries). on failure
# FETCH_ERROR holds git's stderr
FETCH_ERROR=""
fetch_default() {
    local default="$1" attempt err=""
    local max_attempts=$((FETCH_MAX_RETRIES + 1))
    FETCH_ERROR=""
    for ((attempt = 1; attempt <= max_attempts; attempt++)); do
        if err="$(git fetch -q origin "+refs/heads/$default:refs/remotes/origin/$default" 2>&1 >/dev/null)"; then
            return 0
        fi
        case "$err" in
        *"cannot lock ref"*)
            if [ "$attempt" -le "$FETCH_MAX_RETRIES" ]; then
                echo "wrapup: fetch: origin/$default is locked, retrying ($attempt/$FETCH_MAX_RETRIES)" >&2
                sleep 1
            fi
            ;;
        *) break ;;
        esac
    done
    FETCH_ERROR="$err"
    printf '%s\n' "$err" >&2
    return 1
}

# fetch_or_refuse: fetch origin/$DEFAULT or exit 2 with git's stderr
fetch_or_refuse() {
    fetch_default "$DEFAULT" || die "$EXIT_REFUSED" "git fetch origin $DEFAULT failed: $FETCH_ERROR"
}

# exec_running <branch> <main_tree> <worktree_path>: print the progress file
# of an exec run on this branch in this repo that is still in progress — mtime
# under 6h, header "Branch: <branch>", "Plan:" path under main_tree or
# worktree_path, and no completion line. returns 1 when there is none
exec_running() {
    local branch="$1" main_tree="$2" wt="$3"
    local glob="${WRAPUP_PROGRESS_GLOB:-/tmp/progress-*.txt}" f plan
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        [ -n "$(find "$f" -prune -mmin "-$EXEC_ACTIVE_MINUTES" 2>/dev/null)" ] || continue
        grep -qxF "Branch: $branch" "$f" 2>/dev/null || continue
        plan="$(sed -n '/^Plan: /{s/^Plan: //p;q;}' "$f" 2>/dev/null)" || continue
        [ -n "$plan" ] || continue
        plan="$(canon_path "$plan")"
        if ! path_under "$plan" "$main_tree" && ! path_under "$plan" "$wt"; then
            continue
        fi
        if grep -qE '^(\[[^]]*\] )?completed$|^Completed:' "$f" 2>/dev/null; then
            continue
        fi
        printf '%s\n' "$f"
        return 0
    done < <(compgen -G "$glob" || true)
    return 1
}

# refuse_if_exec_running: refuse when an exec run on this branch is active
refuse_if_exec_running() {
    local progress_file
    if progress_file="$(exec_running "$BRANCH" "$MAIN_TREE" "$WORKTREE_PATH")"; then
        die "$EXIT_REFUSED" "an exec run on branch $BRANCH is in progress ($progress_file); let it finish, or delete that file if the run is dead"
    fi
}

# require_upstream: ensure origin/$DEFAULT tracking ref is known locally
require_upstream() {
    if ! git rev-parse -q --verify "refs/remotes/$UPSTREAM" >/dev/null; then
        die "$EXIT_REFUSED" "$UPSTREAM is unknown; run wrapup.sh preflight first"
    fi
}

# load_state: refuse unsupported trees and set the shared state globals:
# VCS GIT_DIR_ABS COMMON_DIR_ABS TOPLEVEL MAIN_TREE WORKTREE_PATH PLACE BRANCH DEFAULT UPSTREAM
load_state() {
    local paths first_entry
    if ! VCS="$(bash "$WRAPUP_SCRIPTS_DIR/detect-vcs.sh" 2>/dev/null)"; then
        die "$EXIT_REFUSED" "not a git or mercurial repository"
    fi
    if [ "$VCS" != "git" ]; then
        die "$EXIT_REFUSED" "this is a $VCS repository; wrapup supports git only"
    fi

    if ! paths="$(git rev-parse --path-format=absolute --git-dir --git-common-dir 2>/dev/null)"; then
        die "$EXIT_USAGE" "git rev-parse failed (git >= 2.31 is required)"
    fi
    GIT_DIR_ABS="$(sed -n 1p <<<"$paths")"
    COMMON_DIR_ABS="$(sed -n 2p <<<"$paths")"

    # first `worktree list` entry is the main tree; a bare main repo has no checkout to return to
    first_entry="$(git worktree list --porcelain)" || die "$EXIT_USAGE" "git worktree list failed"
    first_entry="$(sed '/^$/q' <<<"$first_entry")"
    if grep -qx 'bare' <<<"$first_entry"; then
        die "$EXIT_REFUSED" "the main repository is bare; wrapup needs a main working tree"
    fi
    MAIN_TREE="$(canon_path "$(sed -n 's/^worktree //p' <<<"$first_entry")")"
    if ! TOPLEVEL="$(git rev-parse --show-toplevel 2>/dev/null)" || [ -z "$TOPLEVEL" ]; then
        die "$EXIT_REFUSED" "not inside a working tree"
    fi
    TOPLEVEL="$(canon_path "$TOPLEVEL")"

    if [ -e "$GIT_DIR_ABS/rebase-merge" ] || [ -e "$GIT_DIR_ABS/rebase-apply" ]; then
        die "$EXIT_REFUSED" "a rebase is in progress; finish it (git rebase --continue) or abort it first"
    fi
    [ -e "$GIT_DIR_ABS/MERGE_HEAD" ] && die "$EXIT_REFUSED" "a merge is in progress; finish or abort it first"
    [ -e "$GIT_DIR_ABS/CHERRY_PICK_HEAD" ] && die "$EXIT_REFUSED" "a cherry-pick is in progress; finish or abort it first"
    [ -e "$GIT_DIR_ABS/REVERT_HEAD" ] && die "$EXIT_REFUSED" "a revert is in progress; finish or abort it first"

    if ! BRANCH="$(git symbolic-ref -q --short HEAD)"; then
        die "$EXIT_REFUSED" "HEAD is detached; check out a branch first"
    fi
    if ! git rev-parse -q --verify HEAD >/dev/null; then
        die "$EXIT_REFUSED" "branch $BRANCH has no commits"
    fi
    if ! git remote get-url origin >/dev/null 2>&1; then
        die "$EXIT_REFUSED" "no origin remote; wrapup ships to origin/<default>"
    fi
    DEFAULT="$(bash "$WRAPUP_SCRIPTS_DIR/detect-branch.sh" 2>/dev/null)" || DEFAULT=""
    [ -n "$DEFAULT" ] || die "$EXIT_USAGE" "cannot detect the default branch"
    UPSTREAM="origin/$DEFAULT"

    if [ "$GIT_DIR_ABS" != "$COMMON_DIR_ABS" ]; then
        if [ "$BRANCH" = "$DEFAULT" ]; then
            die "$EXIT_REFUSED" "linked worktree has default branch $DEFAULT checked out; wrapup never modifies $DEFAULT from a worktree — use a feature branch"
        fi
        PLACE="worktree"
        WORKTREE_PATH="$TOPLEVEL"
    elif [ "$BRANCH" = "$DEFAULT" ]; then
        PLACE="default"
        WORKTREE_PATH=""
    else
        PLACE="feature"
        WORKTREE_PATH=""
    fi
}

# worktree_excludes: print one exclude pathspec per line for every linked
# worktree nested inside this tree (e.g. exec's .worktrees/<name> seen from the
# main tree). derived from `git worktree list --porcelain`, so it covers any
# location, ignored or not. needs TOPLEVEL (load_state)
worktree_excludes() {
    local line path
    while IFS= read -r line; do
        case "$line" in
        "worktree "*)
            path="$(canon_path "${line#worktree }")"
            [ "$path" != "$TOPLEVEL" ] || continue
            path_under "$path" "$TOPLEVEL" || continue
            printf ':(top,exclude,literal)%s\n' "${path#"$TOPLEVEL"/}"
            ;;
        esac
    done < <(git worktree list --porcelain)
}

# tree_git <git-subcommand-and-args...>: run git with the pathspec "the whole
# tree minus nested linked worktrees" appended; without nested worktrees the
# command runs unchanged. an untracked nested worktree would otherwise show up
# as "?? .worktrees/" and `git add -A` would stage it as an embedded-repo gitlink
tree_git() {
    local -a excludes=()
    local spec
    while IFS= read -r spec; do
        excludes+=("$spec")
    done < <(worktree_excludes)
    if [ "${#excludes[@]}" -gt 0 ]; then
        git "$@" -- ':/' "${excludes[@]}"
    else
        git "$@"
    fi
}

phase_preflight() {
    [ $# -eq 0 ] || die "$EXIT_USAGE" "preflight takes no arguments"
    load_state
    refuse_if_exec_running
    fetch_or_refuse

    local ahead behind dirty="false" head_subject remote_branch="false" status="ready"
    ahead="$(git rev-list --count "$UPSTREAM..HEAD")" || die "$EXIT_USAGE" "git rev-list failed"
    behind="$(git rev-list --count "HEAD..$UPSTREAM")" || die "$EXIT_USAGE" "git rev-list failed"
    [ -z "$(tree_git status --porcelain)" ] || dirty="true"
    head_subject="$(git log -1 --format=%s HEAD)" || die "$EXIT_USAGE" "git log failed"
    if [ "$BRANCH" != "$DEFAULT" ] && git show-ref --verify --quiet "refs/remotes/origin/$BRANCH"; then
        remote_branch="true"
    fi

    if [ "$ahead" -eq 0 ] && [ "$dirty" = "false" ]; then
        if [ "$PLACE" = "default" ]; then
            die "$EXIT_REFUSED" "nothing to ship: $BRANCH is clean and has no commits ahead of $UPSTREAM"
        fi
        status="landed"
    fi

    local ahead_log="[" sep="" subject
    while IFS= read -r subject; do
        ahead_log+="$sep$(json_str "$subject")"
        sep=","
    done < <(git log --reverse --format=%s "$UPSTREAM..HEAD")
    ahead_log+="]"

    printf '{"status":%s,"vcs":%s,"place":%s,"branch":%s,"default":%s,"main_tree":%s,"worktree_path":%s,"ahead":%s,"ahead_log":%s,"behind":%s,"dirty":%s,"head_subject":%s,"remote_branch":%s}\n' \
        "$(json_str "$status")" "$(json_str "$VCS")" "$(json_str "$PLACE")" "$(json_str "$BRANCH")" \
        "$(json_str "$DEFAULT")" "$(json_str "$MAIN_TREE")" "$(json_str "$WORKTREE_PATH")" \
        "$ahead" "$ahead_log" "$behind" "$dirty" "$(json_str "$head_subject")" \
        "$remote_branch"
}

# char_len <string>: length in characters (UTF-8 code points), independent of
# the locale: count the bytes that are not UTF-8 continuation bytes
char_len() {
    printf '%s' "$1" | LC_ALL=C tr -d '\200-\277' | wc -c | tr -d ' '
}

# lint_message <file>: check the commit message layout. sets LINT_PROBLEMS and
# LINT_LINES_JSON, prints one problem per line as "<line-no>: <problem>", and
# returns 1 when there is any problem.
# header non-empty and <= 72 chars; blank line 2 when a body exists; body lines
# <= 72 chars except trailers in the final trailer paragraph and URL-only lines.
# trailing blank lines are ignored (git strips them)
lint_message() {
    local file="$1" n=0 last=0 line len
    local -a lines=() nums=()
    LINT_PROBLEMS=""
    LINT_LINES_JSON="[]"
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        lines+=("$line")
        n=$((n + 1))
        [[ "$line" =~ [^[:space:]] ]] && last=$n
    done <"$file"

    if [ "$last" -eq 0 ]; then
        LINT_PROBLEMS="1: message is empty"$'\n'
        LINT_LINES_JSON="[1]"
        printf '%s' "$LINT_PROBLEMS"
        return 1
    fi
    local header="${lines[0]}"
    if ! [[ "$header" =~ [^[:space:]] ]]; then
        LINT_PROBLEMS+="1: header is empty"$'\n'
        nums+=(1)
    else
        len="$(char_len "$header")"
        if [ "$len" -gt "$MSG_MAX_LINE_LEN" ]; then
            LINT_PROBLEMS+="1: header is $len chars (max $MSG_MAX_LINE_LEN)"$'\n'
            nums+=(1)
        fi
    fi
    if [ "$last" -ge 2 ] && [[ "${lines[1]}" =~ [^[:space:]] ]]; then
        LINT_PROBLEMS+="2: line 2 must be blank when a body follows"$'\n'
        nums+=(2)
    fi

    # trailers are exempted only in the final non-empty paragraph when every
    # line in it matches "Key: value" (hyphenated key or single-token value)
    local i trailer_from=$((last + 1)) para_start=2 all_trailers="true"
    for ((i = last; i >= 2; i--)); do
        if ! [[ "${lines[i - 1]}" =~ [^[:space:]] ]]; then
            para_start=$((i + 1))
            break
        fi
    done
    if [ "$para_start" -ge 3 ]; then
        for ((i = para_start; i <= last; i++)); do
            if ! [[ "${lines[i - 1]}" =~ ^[A-Za-z]+-[A-Za-z0-9-]+:\  || "${lines[i - 1]}" =~ ^[A-Za-z][A-Za-z0-9-]*:\ [^[:space:]]+$ ]]; then
                all_trailers="false"
                break
            fi
        done
        [ "$all_trailers" = "true" ] && trailer_from=$para_start
    fi

    for ((i = 2; i <= last; i++)); do
        line="${lines[i - 1]}"
        len="$(char_len "$line")"
        [ "$len" -le "$MSG_MAX_LINE_LEN" ] && continue
        [ "$i" -ge "$trailer_from" ] && continue
        [[ "$line" =~ ^[[:space:]]*\<?[A-Za-z][A-Za-z0-9+.-]*://[^[:space:]]+\>?[[:space:]]*$ ]] && continue
        LINT_PROBLEMS+="$i: body line is $len chars (max $MSG_MAX_LINE_LEN)"$'\n'
        nums+=("$i")
    done
    if [ -n "$LINT_PROBLEMS" ]; then
        local sep="" num
        LINT_LINES_JSON="["
        for num in "${nums[@]}"; do
            LINT_LINES_JSON+="$sep$num"
            sep=","
        done
        LINT_LINES_JSON+="]"
        printf '%s' "$LINT_PROBLEMS"
        return 1
    fi
    return 0
}

# commit_failed <orig-sha> <orig-index-tree> <git-output>: restore HEAD and
# index to their pre-commit state (working tree is untouched), report and exit 5
commit_failed() {
    local orig="$1" orig_index="$2" out="$3"
    git reset -q --soft "$orig" || true
    git read-tree "$orig_index" >/dev/null 2>&1 || true
    die "$EXIT_HOOK" "git commit failed (HEAD restored to $orig, no commits lost): $out" "" "$out"
}

phase_commit() {
    local msg_file=""
    while [ $# -gt 0 ]; do
        case "$1" in
        --message-file)
            [ $# -ge 2 ] || die "$EXIT_USAGE" "--message-file needs a file argument"
            msg_file="$2"
            shift 2
            ;;
        --message-file=*)
            msg_file="${1#--message-file=}"
            shift
            ;;
        *) die "$EXIT_USAGE" "commit: unknown argument: $1" ;;
        esac
    done
    [ -n "$msg_file" ] || die "$EXIT_USAGE" "commit needs --message-file F"
    [ -f "$msg_file" ] && [ -r "$msg_file" ] || die "$EXIT_USAGE" "message file not found or unreadable: $msg_file"

    load_state
    require_upstream

    local msg_real
    msg_real="$(canon_path "$msg_file")"
    if path_under "$msg_real" "$TOPLEVEL" && ! git check-ignore -q -- "$msg_real" 2>/dev/null; then
        die "$EXIT_REFUSED" "message file ($msg_file) is inside the repository; put it outside the tree (e.g. the artifact scratch directory) so git add -A does not stage it"
    fi

    # lint before touching the index, so a bad message changes nothing
    if ! lint_message "$msg_file" >/dev/null; then
        die "$EXIT_REFUSED" "commit message lint failed: ${LINT_PROBLEMS//$'\n'/; }" \
            ",\"lines\":$LINT_LINES_JSON" "$LINT_PROBLEMS"
    fi

    local ahead dirty="false"
    ahead="$(git rev-list --count "$UPSTREAM..HEAD")" || die "$EXIT_USAGE" "git rev-list failed"
    [ -z "$(tree_git status --porcelain)" ] || dirty="true"
    if [ "$ahead" -eq 0 ] && [ "$dirty" = "false" ]; then
        die "$EXIT_REFUSED" "nothing to commit: the tree is clean and $BRANCH has no commits ahead of $UPSTREAM"
    fi

    local orig orig_index mode out base
    local -a args=(-q -F "$msg_file")
    orig="$(git rev-parse HEAD)" || die "$EXIT_USAGE" "git rev-parse HEAD failed"
    orig_index="$(git write-tree)" || die "$EXIT_USAGE" "git write-tree failed"
    if ! out="$(tree_git add -A 2>&1)"; then
        git read-tree "$orig_index" >/dev/null 2>&1 || true
        die "$EXIT_USAGE" "git add -A failed: $out"
    fi
    if [ "$ahead" -eq 0 ]; then
        mode="new"
    elif [ "$ahead" -eq 1 ] && ! git rev-parse -q --verify HEAD^2 >/dev/null 2>&1; then
        mode="amend"
        args+=(--amend)
    else
        mode="squash"
        base="$(git merge-base HEAD "$UPSTREAM")" || commit_failed "$orig" "$orig_index" "git merge-base failed"
        if ! out="$(git reset -q --soft "$base" 2>&1)"; then
            commit_failed "$orig" "$orig_index" "$out"
        fi
    fi
    if ! out="$(git commit "${args[@]}" 2>&1)"; then
        commit_failed "$orig" "$orig_index" "$out"
    fi
    [ -z "$out" ] || printf '%s\n' "$out" >&2

    printf '{"status":"committed","mode":%s,"sha":%s,"squashed":%s}\n' \
        "$(json_str "$mode")" "$(json_str "$(git rev-parse HEAD)")" "$ahead"
}

# json_lines <text>: print the non-empty lines of text as a JSON array of strings
json_lines() {
    local out="[" sep="" line
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        out+="$sep$(json_str "$line")"
        sep=","
    done <<<"$1"
    printf '%s]' "$out"
}

# local_default_behind <default>: commits origin/<default> has that the local
# <default> branch lacks; 0 when there is no local <default>
local_default_behind() {
    local default="$1"
    if git show-ref --verify --quiet "refs/heads/$default" &&
        git rev-parse -q --verify "refs/remotes/origin/$default" >/dev/null; then
        git rev-list --count "refs/heads/$default..refs/remotes/origin/$default"
    else
        printf '0'
    fi
}

# classify_push <porcelain-output>: print "retry" when the push was rejected
# because origin moved (non-fast-forward) or the remote ref was locked by a
# concurrent push, "fail" for any other rejection or error
classify_push() {
    local out="$1" line
    while IFS= read -r line; do
        case "$line" in
        !*)
            case "$line" in
            *'[rejected]'*'fetch first'* | *'[rejected]'*'non-fast-forward'* | \
                *'[remote rejected]'*'cannot lock ref'* | *'[remote rejected]'*'failed to update ref'* | \
                *'[remote rejected]'*'incorrect old value'*)
                printf 'retry'
                return 0
                ;;
            esac
            ;;
        esac
    done <<<"$out"
    printf 'fail'
}

# ship_success <status> <attempts>: print the shipped / already-landed JSON
ship_success() {
    printf '{"status":%s,"sha":%s,"attempts":%s,"local_default_behind":%s}\n' \
        "$(json_str "$1")" "$(json_str "$(git rev-parse HEAD)")" "$2" "$(local_default_behind "$DEFAULT")"
}

# ship_rebase <upstream>: fetch origin/<default> and rebase HEAD onto it.
# a fetch failure refuses (exit 2); a conflict leaves the rebase in progress
# and exits 3 with the conflicted files
ship_rebase() {
    local upstream="$1" out files
    fetch_or_refuse
    if out="$(git rebase -q "$upstream" 2>&1)"; then
        return 0
    fi
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    if [ -d "$GIT_DIR_ABS/rebase-merge" ] || [ -d "$GIT_DIR_ABS/rebase-apply" ]; then
        files="$(git diff --name-only --diff-filter=U)"
        die "$EXIT_CONFLICT" \
            "rebase onto $upstream stopped on conflicts; resolve them, git add, GIT_EDITOR=true git rebase --continue, then re-run ship (or git rebase --abort)" \
            ",\"files\":$(json_lines "$files")"
    fi
    die "$EXIT_USAGE" "git rebase $upstream failed: $out"
}

phase_ship() {
    [ $# -eq 0 ] || die "$EXIT_USAGE" "ship takes no arguments"
    load_state
    require_upstream

    local ahead
    ahead="$(git rev-list --count "$UPSTREAM..HEAD")" || die "$EXIT_USAGE" "git rev-list failed"
    if [ -n "$(tree_git status --porcelain)" ]; then
        die "$EXIT_REFUSED" "the tree is dirty; run wrapup.sh commit first"
    fi
    if [ "$ahead" -ne 1 ]; then
        die "$EXIT_REFUSED" "ship needs exactly one commit ahead of $UPSTREAM (found $ahead); run wrapup.sh commit first"
    fi

    # the remote's fast-forward check is the only serialization point: when a
    # concurrent push (another clone, or a sibling worktree) wins the race, the
    # push is rejected atomically — fetch, rebase onto the new tip and try again
    local attempts out
    for ((attempts = 1; attempts <= SHIP_MAX_ATTEMPTS; attempts++)); do
        ship_rebase "$UPSTREAM"

        # the identical change is already upstream: rebase dropped the commit
        if [ "$(git rev-list --count "$UPSTREAM..HEAD")" -eq 0 ]; then
            ship_success "already-landed" "$attempts"
            return 0
        fi

        if out="$(git push --porcelain origin "HEAD:refs/heads/$DEFAULT" 2>&1)"; then
            ship_success "shipped" "$attempts"
            return 0
        fi

        if [ "$(classify_push "$out")" != "retry" ]; then
            # the push may have landed despite a client-side error: check origin itself
            if fetch_default "$DEFAULT" && git merge-base --is-ancestor HEAD "$UPSTREAM"; then
                ship_success "shipped" "$attempts"
                return 0
            fi
            die "$EXIT_PUSH" "push to $UPSTREAM was rejected" \
                ",\"attempts\":$attempts,\"output\":$(json_str "$out")" "$out"
        fi
        if [ "$attempts" -ge "$SHIP_MAX_ATTEMPTS" ]; then
            die "$EXIT_PUSH" "push to $UPSTREAM was rejected $attempts times: origin kept moving or its ref stayed locked; re-run ship" \
                ",\"attempts\":$attempts,\"output\":$(json_str "$out")" "$out"
        fi
        printf '%s\n' "$out" >&2
        echo "wrapup: push rejected (origin moved or its ref was locked), retrying ($attempts/$SHIP_MAX_ATTEMPTS)" >&2
        # a remote ref lock means another push is still in flight: give it a moment
        if grep -qF '[remote rejected]' <<<"$out"; then
            sleep 1
        fi
    done
}

# worktree_with_branch <branch>: print the path of the worktree that has
# refs/heads/<branch> checked out; returns 1 when there is none
worktree_with_branch() {
    local want="refs/heads/$1" line path=""
    while IFS= read -r line; do
        case "$line" in
        "worktree "*) path="${line#worktree }" ;;
        "branch $want")
            printf '%s\n' "$path"
            return 0
            ;;
        esac
    done < <(git worktree list --porcelain)
    return 1
}

phase_cleanup() {
    [ $# -eq 0 ] || die "$EXIT_USAGE" "cleanup takes no arguments"
    load_state

    if [ "$PLACE" = "default" ]; then
        printf '{"status":"nothing-to-clean","branch":%s}\n' "$(json_str "$BRANCH")"
        return 0
    fi

    refuse_if_exec_running
    fetch_or_refuse

    # the branch may only go once its tip is on origin: remember the verified
    # sha, so the deletion below fails if the branch moves in the meantime
    local sha
    sha="$(git rev-parse -q --verify "refs/heads/$BRANCH^{commit}")" ||
        die "$EXIT_USAGE" "cannot resolve branch $BRANCH"
    if ! git merge-base --is-ancestor "$sha" "refs/remotes/$UPSTREAM"; then
        die "$EXIT_REFUSED" "branch $BRANCH (${sha:0:12}) is not in $UPSTREAM yet; run wrapup.sh ship first"
    fi

    local removed_worktree="" deleted_ignored="[]" status_out ignored out other
    if [ "$PLACE" = "worktree" ]; then
        # dirty or untracked files block the removal; ignored files go with the worktree
        status_out="$(tree_git status --porcelain)"
        if [ -n "$status_out" ]; then
            die "$EXIT_REFUSED" "the worktree $WORKTREE_PATH has uncommitted or untracked files; commit, move or delete them, then re-run cleanup" \
                ",\"files\":$(json_lines "$status_out")" "$status_out"
        fi
        ignored="$(git -C "$WORKTREE_PATH" status --porcelain --ignored | sed -n 's/^!! //p')"
        deleted_ignored="$(json_lines "$ignored")"
        cd "$MAIN_TREE"
        if ! out="$(git worktree remove "$WORKTREE_PATH" 2>&1)"; then
            local rem_files
            rem_files="$(git -C "$WORKTREE_PATH" status --porcelain 2>/dev/null || true)"
            die "$EXIT_REFUSED" "git worktree remove $WORKTREE_PATH failed: $out" \
                ",\"files\":$(json_lines "$rem_files")" "$rem_files"
        fi
        removed_worktree="$WORKTREE_PATH"
    else
        # feature branch in the main tree: go back to <default>. untracked files
        # survive a switch (git refuses if one would be overwritten), tracked
        # changes would be carried over silently, so they block
        status_out="$(tree_git status --porcelain --untracked-files=no)"
        if [ -n "$status_out" ]; then
            die "$EXIT_REFUSED" "the tree has uncommitted changes; commit or stash them, then re-run cleanup" \
                ",\"files\":$(json_lines "$status_out")" "$status_out"
        fi
        if other="$(worktree_with_branch "$DEFAULT")"; then
            die "$EXIT_REFUSED" "$DEFAULT is checked out in another worktree ($other); cannot switch this tree to it"
        fi
        cd "$MAIN_TREE"
        if ! out="$(git switch -q "$DEFAULT" 2>&1)"; then
            die "$EXIT_REFUSED" "git switch $DEFAULT failed: $out"
        fi
    fi

    [ "$BRANCH" != "$DEFAULT" ] || die "$EXIT_REFUSED" "refusing to delete default branch $DEFAULT"
    if ! out="$(git update-ref -d "refs/heads/$BRANCH" "$sha" 2>&1)"; then
        die "$EXIT_REFUSED" "branch $BRANCH moved after it was verified at $sha; it was left in place: $out"
    fi
    git config --remove-section "branch.$BRANCH" >/dev/null 2>&1 || true

    printf '{"status":"cleaned","removed_worktree":%s,"deleted_branch":%s,"deleted_ignored":%s,"cwd":%s,"local_default_behind":%s}\n' \
        "$(json_str "$removed_worktree")" "$(json_str "$BRANCH")" "$deleted_ignored" \
        "$(json_str "$MAIN_TREE")" "$(local_default_behind "$DEFAULT")"
}

main() {
    if [ $# -eq 0 ]; then
        echo "wrapup: missing phase" >&2
        usage >&2
        exit "$EXIT_USAGE"
    fi
    local phase="$1"
    shift
    case "$phase" in
    preflight) phase_preflight "$@" ;;
    commit) phase_commit "$@" ;;
    ship) phase_ship "$@" ;;
    cleanup) phase_cleanup "$@" ;;
    -h | --help | help)
        usage
        exit "$EXIT_OK"
        ;;
    *)
        echo "wrapup: unknown phase: $phase" >&2
        usage >&2
        exit "$EXIT_USAGE"
        ;;
    esac
}

# run only when executed, so tests can source the helpers
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
