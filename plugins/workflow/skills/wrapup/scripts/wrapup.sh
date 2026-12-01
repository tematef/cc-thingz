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
#   5 commit hook failed (tree and HEAD unchanged)

set -euo pipefail

readonly EXIT_OK=0
readonly EXIT_USAGE=1
readonly EXIT_REFUSED=2
readonly EXIT_CONFLICT=3
readonly EXIT_PUSH=4
readonly EXIT_HOOK=5

# ship: fetch → rebase → push attempts before giving up with exit 4
readonly SHIP_MAX_ATTEMPTS=3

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
        $'\b') out+='\b' ;;
        $'\f') out+='\f' ;;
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

# die <exit-code> <reason>: print {"status":"error|refused",...,"reason"} and exit
die() {
    local rc="$1" reason="$2" status="error"
    [ "$rc" -eq "$EXIT_REFUSED" ] && status="refused"
    printf '{"status":%s,"reason":%s}\n' "$(json_str "$status")" "$(json_str "$reason")"
    echo "wrapup: $reason" >&2
    exit "$rc"
}

# json_bool <true|false>: print a JSON boolean
json_bool() {
    if [ "$1" = "true" ]; then printf 'true'; else printf 'false'; fi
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
# on "cannot lock ref" (sleep 1, max 3 retries). on failure FETCH_ERROR holds
# git's stderr
FETCH_ERROR=""
fetch_default() {
    local default="$1" attempt err=""
    FETCH_ERROR=""
    for attempt in 1 2 3 4; do
        if err="$(git fetch -q origin "+refs/heads/$default:refs/remotes/origin/$default" 2>&1 >/dev/null)"; then
            return 0
        fi
        case "$err" in
        *"cannot lock ref"*)
            if [ "$attempt" -lt 4 ]; then
                echo "wrapup: fetch: origin/$default is locked, retrying ($attempt/3)" >&2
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

# exec_running <branch> <main_tree> <worktree_path>: print the progress file
# of an exec run on this branch in this repo that is still in progress — mtime
# under 6h, header "Branch: <branch>", "Plan:" path under main_tree or
# worktree_path, and no completion line. returns 1 when there is none
exec_running() {
    local branch="$1" main_tree="$2" wt="$3"
    local glob="${WRAPUP_PROGRESS_GLOB:-/tmp/progress-*.txt}" f plan
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        [ -n "$(find "$f" -prune -mmin -360 2>/dev/null)" ] || continue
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

# load_state: refuse unsupported trees and set the shared state globals:
# VCS GIT_DIR_ABS COMMON_DIR_ABS TOPLEVEL MAIN_TREE WORKTREE_PATH PLACE BRANCH DEFAULT
load_state() {
    local paths first_entry marker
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
    first_entry="$(git worktree list --porcelain)"
    first_entry="$(sed '/^$/q' <<<"$first_entry")"
    if grep -qx 'bare' <<<"$first_entry"; then
        die "$EXIT_REFUSED" "the main repository is bare; wrapup needs a main working tree"
    fi
    MAIN_TREE="$(canon_path "$(sed -n 's/^worktree //p' <<<"$first_entry")")"
    if ! TOPLEVEL="$(git rev-parse --show-toplevel 2>/dev/null)" || [ -z "$TOPLEVEL" ]; then
        die "$EXIT_REFUSED" "not inside a working tree"
    fi
    TOPLEVEL="$(canon_path "$TOPLEVEL")"

    for marker in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD; do
        if [ -e "$GIT_DIR_ABS/$marker" ]; then
            case "$marker" in
            rebase-*) die "$EXIT_REFUSED" "a rebase is in progress; finish it (git rebase --continue) or abort it first" ;;
            MERGE_HEAD) die "$EXIT_REFUSED" "a merge is in progress; finish or abort it first" ;;
            CHERRY_PICK_HEAD) die "$EXIT_REFUSED" "a cherry-pick is in progress; finish or abort it first" ;;
            *) die "$EXIT_REFUSED" "a revert is in progress; finish or abort it first" ;;
            esac
        fi
    done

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

    if [ "$GIT_DIR_ABS" != "$COMMON_DIR_ABS" ]; then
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

    local progress_file
    if progress_file="$(exec_running "$BRANCH" "$MAIN_TREE" "$WORKTREE_PATH")"; then
        die "$EXIT_REFUSED" "an exec run on branch $BRANCH is in progress ($progress_file); let it finish, or delete that file if the run is dead"
    fi

    if ! fetch_default "$DEFAULT"; then
        die "$EXIT_REFUSED" "git fetch origin $DEFAULT failed: $FETCH_ERROR"
    fi
    local upstream="origin/$DEFAULT"
    local ahead behind dirty="false" head_subject remote_branch="false" status="ready"
    ahead="$(git rev-list --count "$upstream..HEAD")"
    behind="$(git rev-list --count "HEAD..$upstream")"
    [ -z "$(tree_git status --porcelain)" ] || dirty="true"
    head_subject="$(git log -1 --format=%s HEAD)"
    if [ "$BRANCH" != "$DEFAULT" ] && git show-ref --verify --quiet "refs/remotes/origin/$BRANCH"; then
        remote_branch="true"
    fi

    if [ "$ahead" -eq 0 ] && [ "$dirty" = "false" ]; then
        if [ "$PLACE" = "default" ]; then
            die "$EXIT_REFUSED" "nothing to ship: $BRANCH is clean and has no commits ahead of $upstream"
        fi
        if git merge-base --is-ancestor HEAD "$upstream"; then
            status="landed"
        fi
    fi

    local ahead_log="[" sep="" subject
    while IFS= read -r subject; do
        ahead_log+="$sep$(json_str "$subject")"
        sep=","
    done < <(git log --reverse --format=%s "$upstream..HEAD")
    ahead_log+="]"

    printf '{"status":%s,"vcs":%s,"place":%s,"branch":%s,"default":%s,"main_tree":%s,"worktree_path":%s,"ahead":%s,"ahead_log":%s,"behind":%s,"dirty":%s,"head_subject":%s,"remote_branch":%s,"exec_running":%s,"progress_file":%s}\n' \
        "$(json_str "$status")" "$(json_str "$VCS")" "$(json_str "$PLACE")" "$(json_str "$BRANCH")" \
        "$(json_str "$DEFAULT")" "$(json_str "$MAIN_TREE")" "$(json_str "$WORKTREE_PATH")" \
        "$ahead" "$ahead_log" "$behind" "$(json_bool "$dirty")" "$(json_str "$head_subject")" \
        "$(json_bool "$remote_branch")" "$(json_bool false)" "$(json_str "")"
}

# char_len <string>: length in characters (UTF-8 code points), independent of
# the locale: count the bytes that are not UTF-8 continuation bytes
char_len() {
    printf '%s' "$1" | LC_ALL=C tr -d '\200-\277' | wc -c | tr -d ' '
}

# lint_message <file>: check the commit message layout. prints one problem per
# line as "<line-no>: <problem>"; returns 1 when there is any problem.
# header non-empty and <= 72 chars; blank line 2 when a body exists; body lines
# <= 72 chars except trailers ("Key: value") and lines that are only a URL.
# trailing blank lines are ignored (git strips them)
lint_message() {
    local file="$1" n=0 last=0 line len problems=""
    local -a lines=()
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        lines+=("$line")
        n=$((n + 1))
        [[ "$line" =~ [^[:space:]] ]] && last=$n
    done <"$file"

    if [ "$last" -eq 0 ]; then
        printf '1: message is empty\n'
        return 1
    fi
    local header="${lines[0]}"
    if ! [[ "$header" =~ [^[:space:]] ]]; then
        problems+="1: header is empty"$'\n'
    else
        len="$(char_len "$header")"
        [ "$len" -le 72 ] || problems+="1: header is $len chars (max 72)"$'\n'
    fi
    if [ "$last" -ge 2 ] && [[ "${lines[1]}" =~ [^[:space:]] ]]; then
        problems+="2: line 2 must be blank when a body follows"$'\n'
    fi
    local i
    for ((i = 2; i <= last; i++)); do
        line="${lines[i - 1]}"
        len="$(char_len "$line")"
        [ "$len" -le 72 ] && continue
        [[ "$line" =~ ^[A-Za-z-]+:\  ]] && continue
        [[ "$line" =~ ^[[:space:]]*\<?[A-Za-z][A-Za-z0-9+.-]*://[^[:space:]]+\>?[[:space:]]*$ ]] && continue
        problems+="$i: body line is $len chars (max 72)"$'\n'
    done
    if [ -n "$problems" ]; then
        printf '%s' "$problems"
        return 1
    fi
    return 0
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
    local upstream="origin/$DEFAULT"
    if ! git rev-parse -q --verify "refs/remotes/$upstream" >/dev/null; then
        die "$EXIT_REFUSED" "$upstream is unknown; run wrapup.sh preflight first"
    fi

    # lint before touching the index, so a bad message changes nothing
    local problems
    if ! problems="$(lint_message "$msg_file")"; then
        local nums="[" sep="" num
        while IFS= read -r num; do
            nums+="$sep${num%%:*}"
            sep=","
        done <<<"$problems"
        nums+="]"
        printf '{"status":"refused","reason":%s,"lines":%s}\n' \
            "$(json_str "commit message lint failed: ${problems//$'\n'/; }")" "$nums"
        printf 'wrapup: commit message lint failed:\n%s\n' "$problems" >&2
        exit "$EXIT_REFUSED"
    fi

    local ahead dirty="false"
    ahead="$(git rev-list --count "$upstream..HEAD")"
    [ -z "$(tree_git status --porcelain)" ] || dirty="true"
    if [ "$ahead" -eq 0 ] && [ "$dirty" = "false" ]; then
        die "$EXIT_REFUSED" "nothing to commit: the tree is clean and $BRANCH has no commits ahead of $upstream"
    fi

    local orig mode out base
    orig="$(git rev-parse HEAD)"
    tree_git add -A
    if [ "$ahead" -eq 0 ]; then
        mode="new"
        if ! out="$(git commit -q -F "$msg_file" 2>&1)"; then
            commit_failed "$orig" "$out"
        fi
    elif [ "$ahead" -eq 1 ]; then
        mode="amend"
        if ! out="$(git commit -q --amend -F "$msg_file" 2>&1)"; then
            commit_failed "$orig" "$out"
        fi
    else
        mode="squash"
        base="$(git merge-base HEAD "$upstream")"
        git reset -q --soft "$base"
        if ! out="$(git commit -q -F "$msg_file" 2>&1)"; then
            commit_failed "$orig" "$out"
        fi
    fi
    [ -z "$out" ] || printf '%s\n' "$out" >&2

    printf '{"status":"committed","mode":%s,"sha":%s,"squashed":%s}\n' \
        "$(json_str "$mode")" "$(json_str "$(git rev-parse HEAD)")" "$ahead"
}

# commit_failed <orig-sha> <git-output>: put HEAD back on the original commit
# (a no-op unless a squash had moved it; the working tree is never touched),
# report the hook/commit failure and exit 5
commit_failed() {
    local orig="$1" out="$2"
    git reset -q --soft "$orig" || true
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    die "$EXIT_HOOK" "git commit failed (HEAD restored to $orig, no commits lost): $out"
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
    local out="$1" status
    status="$(grep -E '^!' <<<"$out" || true)"
    if grep -qF '[rejected]' <<<"$status"; then
        if grep -qF 'fetch first' <<<"$status" || grep -qF 'non-fast-forward' <<<"$status"; then
            printf 'retry'
            return 0
        fi
    fi
    if grep -qF '[remote rejected]' <<<"$status"; then
        if grep -qF 'cannot lock ref' <<<"$status" || grep -qF 'failed to update ref' <<<"$status" ||
            grep -qF 'incorrect old value' <<<"$status"; then
            printf 'retry'
            return 0
        fi
    fi
    printf 'fail'
}

# push_failed <attempts> <reason> <git-output>: report a rejected push and exit 4
push_failed() {
    local attempts="$1" reason="$2" out="$3"
    printf '{"status":"rejected","reason":%s,"attempts":%s,"output":%s}\n' \
        "$(json_str "$reason")" "$attempts" "$(json_str "$out")"
    printf '%s\n' "$out" >&2
    echo "wrapup: $reason" >&2
    exit "$EXIT_PUSH"
}

# ship_success <attempts>: print the shipped JSON
ship_success() {
    printf '{"status":"shipped","sha":%s,"attempts":%s,"local_default_behind":%s}\n' \
        "$(json_str "$(git rev-parse HEAD)")" "$1" "$(local_default_behind "$DEFAULT")"
}

phase_ship() {
    [ $# -eq 0 ] || die "$EXIT_USAGE" "ship takes no arguments"
    load_state
    local upstream="origin/$DEFAULT"
    if ! git rev-parse -q --verify "refs/remotes/$upstream" >/dev/null; then
        die "$EXIT_REFUSED" "$upstream is unknown; run wrapup.sh preflight first"
    fi

    local ahead
    ahead="$(git rev-list --count "$upstream..HEAD")"
    if [ -n "$(tree_git status --porcelain)" ]; then
        die "$EXIT_REFUSED" "the tree is dirty; run wrapup.sh commit first"
    fi
    if [ "$ahead" -ne 1 ]; then
        die "$EXIT_REFUSED" "ship needs exactly one commit ahead of $upstream (found $ahead); run wrapup.sh commit first"
    fi

    # the remote's fast-forward check is the only serialization point: when a
    # concurrent push (another clone, or a sibling worktree) wins the race, the
    # push is rejected atomically — fetch, rebase onto the new tip and try again
    local attempts out
    for ((attempts = 1; attempts <= SHIP_MAX_ATTEMPTS; attempts++)); do
        ship_rebase "$upstream"

        # the identical change is already upstream: rebase dropped the commit
        if [ "$(git rev-list --count "$upstream..HEAD")" -eq 0 ]; then
            printf '{"status":"already-landed","sha":%s,"attempts":%s,"local_default_behind":%s}\n' \
                "$(json_str "$(git rev-parse HEAD)")" "$attempts" "$(local_default_behind "$DEFAULT")"
            return 0
        fi

        if out="$(git push --porcelain origin "HEAD:refs/heads/$DEFAULT" 2>&1)"; then
            ship_success "$attempts"
            return 0
        fi

        if [ "$(classify_push "$out")" != "retry" ]; then
            # the push may have landed despite a client-side error: check origin itself
            if fetch_default "$DEFAULT" && git merge-base --is-ancestor HEAD "$upstream"; then
                ship_success "$attempts"
                return 0
            fi
            push_failed "$attempts" "push to $upstream was rejected" "$out"
        fi
        if [ "$attempts" -ge "$SHIP_MAX_ATTEMPTS" ]; then
            push_failed "$attempts" "push to $upstream was rejected $attempts times: origin kept moving or its ref stayed locked; re-run ship" "$out"
        fi
        printf '%s\n' "$out" >&2
        echo "wrapup: push rejected (origin moved or its ref was locked), retrying ($attempts/$SHIP_MAX_ATTEMPTS)" >&2
        # a remote ref lock means another push is still in flight: give it a moment
        if grep -qF '[remote rejected]' <<<"$out"; then
            sleep 1
        fi
    done
}

# ship_rebase <upstream>: fetch origin/<default> and rebase HEAD onto it.
# a fetch failure refuses (exit 2); a conflict leaves the rebase in progress
# and exits 3 with the conflicted files
ship_rebase() {
    local upstream="$1" out files
    if ! fetch_default "$DEFAULT"; then
        die "$EXIT_REFUSED" "git fetch origin $DEFAULT failed: $FETCH_ERROR"
    fi
    if out="$(git rebase -q "$upstream" 2>&1)"; then
        return 0
    fi
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    if [ -d "$GIT_DIR_ABS/rebase-merge" ] || [ -d "$GIT_DIR_ABS/rebase-apply" ]; then
        files="$(git diff --name-only --diff-filter=U)"
        printf '{"status":"conflict","reason":%s,"files":%s}\n' \
            "$(json_str "rebase onto $upstream stopped on conflicts; resolve them, git add, GIT_EDITOR=true git rebase --continue, then re-run ship (or git rebase --abort)")" \
            "$(json_lines "$files")"
        echo "wrapup: rebase conflict in: ${files//$'\n'/ }" >&2
        exit "$EXIT_CONFLICT"
    fi
    die "$EXIT_USAGE" "git rebase $upstream failed: $out"
}

# cleanup_refused <reason> <status-porcelain>: refuse cleanup (exit 2) and list
# the files that block it
cleanup_refused() {
    local reason="$1" files="$2"
    printf '{"status":"refused","reason":%s,"files":%s}\n' "$(json_str "$reason")" "$(json_lines "$files")"
    echo "wrapup: $reason" >&2
    [ -z "$files" ] || printf '%s\n' "$files" >&2
    exit "$EXIT_REFUSED"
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

    local progress_file
    if progress_file="$(exec_running "$BRANCH" "$MAIN_TREE" "$WORKTREE_PATH")"; then
        die "$EXIT_REFUSED" "an exec run on branch $BRANCH is in progress ($progress_file); let it finish, or delete that file if the run is dead"
    fi
    if ! fetch_default "$DEFAULT"; then
        die "$EXIT_REFUSED" "git fetch origin $DEFAULT failed: $FETCH_ERROR"
    fi

    # the branch may only go once its tip is on origin: remember the verified
    # sha, so the deletion below fails if the branch moves in the meantime
    local upstream="origin/$DEFAULT" sha
    sha="$(git rev-parse -q --verify "refs/heads/$BRANCH^{commit}")" ||
        die "$EXIT_USAGE" "cannot resolve branch $BRANCH"
    if ! git merge-base --is-ancestor "$sha" "refs/remotes/$upstream"; then
        die "$EXIT_REFUSED" "branch $BRANCH (${sha:0:12}) is not in $upstream yet; run wrapup.sh ship first"
    fi

    local removed_worktree="" deleted_ignored="[]" status_out ignored out other
    if [ "$PLACE" = "worktree" ]; then
        # dirty or untracked files block the removal; ignored files go with the worktree
        status_out="$(tree_git status --porcelain)"
        if [ -n "$status_out" ]; then
            cleanup_refused "the worktree $WORKTREE_PATH has uncommitted or untracked files; commit, move or delete them, then re-run cleanup" "$status_out"
        fi
        ignored="$(git -C "$WORKTREE_PATH" status --porcelain --ignored | sed -n 's/^!! //p')"
        deleted_ignored="$(json_lines "$ignored")"
        cd "$MAIN_TREE"
        if ! out="$(git -C "$MAIN_TREE" worktree remove "$WORKTREE_PATH" 2>&1)"; then
            cleanup_refused "git worktree remove $WORKTREE_PATH failed: $out" \
                "$(git -C "$WORKTREE_PATH" status --porcelain 2>/dev/null || true)"
        fi
        removed_worktree="$WORKTREE_PATH"
    else
        # feature branch in the main tree: go back to <default>. untracked files
        # survive a switch (git refuses if one would be overwritten), tracked
        # changes would be carried over silently, so they block
        status_out="$(tree_git status --porcelain --untracked-files=no)"
        if [ -n "$status_out" ]; then
            cleanup_refused "the tree has uncommitted changes; commit or stash them, then re-run cleanup" "$status_out"
        fi
        if other="$(worktree_with_branch "$DEFAULT")"; then
            die "$EXIT_REFUSED" "$DEFAULT is checked out in another worktree ($other); cannot switch this tree to it"
        fi
        cd "$MAIN_TREE"
        if ! out="$(git switch -q "$DEFAULT" 2>&1)"; then
            die "$EXIT_REFUSED" "git switch $DEFAULT failed: $out"
        fi
    fi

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
