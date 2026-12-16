#! /bin/bash
# Validates GH issue #368: scripts/validate/locked.sh, the command a
# worktree-isolated agent runs a validate script under the shared validate lock
# with, still serialises worktrees and still has `flock -o` semantics (#301).
#
#   1. A locked run from worktree A takes validate.lock in the shared git dir:
#      the bare `flock … "$(git rev-parse --git-common-dir)/validate.lock"`
#      sees it held, so the two forms serialise against each other.
#   2. A second locked run from worktree B says it's waiting and doesn't start
#      until A's run ends; then it runs. Each run's exit code is its script's
#      (A's 3, a SKIP, stays 3).
#   3. A child that outlives its script doesn't keep the lock held (-o); as a
#      control, plain `flock` without -o would leave it held.
#   4. A bare script name resolves to that suite's script.
#   5. issue-worker.md § Verifying documents locked.sh, and its command names
#      neither git nor .git, which the worktree-isolation guard refuses.
#
# Everything runs in a throwaway repo with two worktrees under mktemp. The real
# check, that the guard lets an isolation: worktree issue-worker run it, is
# #368's PR.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/validate/lib.sh
. "$ROOT_DIR/scripts/validate/lib.sh"

VALIDATE_PROVES="locked.sh serialises validate runs across worktrees on the shared validate.lock, and an orphaned child doesn't hold it (#368, #301)"
VALIDATE_GROUP="none"
VALIDATE_NEEDS="git, flock"
VALIDATE_DURATION="~2s"
VALIDATE_SUPPORTED_OS="any"

validate_parse_args "$@"

require_cmd git
require_cmd flock
check_prereqs

WORK_DIR=$(mktemp -d)
PIDS=()
cleanup() {
	local p
	for p in "${PIDS[@]}" $(cat "$WORK_DIR"/*.pid 2>/dev/null); do
		kill "$p" 2>/dev/null
	done
	rm -rf "$WORK_DIR"
}
trap cleanup EXIT

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR

A="$WORK_DIR/a"
B="$WORK_DIR/b"
git init -q -b main "$A"
git_fixture_config "$A"
mkdir -p "$A/scripts/validate"
cp "$ROOT_DIR/scripts/validate/locked.sh" "$A/scripts/validate/"
printf '#! /bin/sh\ntouch "$1/probe.ran"\n' >"$A/scripts/validate/probe.sh"
chmod +x "$A/scripts/validate/probe.sh"
git -C "$A" add scripts
git -C "$A" commit -q -m "locked.sh and a probe"
git -C "$A" worktree add -q -b other "$B"
LOCK="$(git -C "$A" rev-parse --path-format=absolute --git-common-dir)/validate.lock"

# wait_for <cmd...>: up to 10s for cmd to succeed.
wait_for() {
	local i
	for i in $(seq 1 100); do
		"$@" && return 0
		sleep 0.1
	done
	return 1
}
gone() { ! kill -0 "$1" 2>/dev/null; }
lock_free() { flock -n "$LOCK" true; }
lock_held() { ! flock -n "$LOCK" true; }

# --- 1. A takes the shared lock ---------------------------------------------------
# shellcheck disable=SC2016 # $1 expands in the child sh, not here
"$A/scripts/validate/locked.sh" sh -c \
	'touch "$1/a.started"; until [ -e "$1/release" ]; do sleep 0.1; done; exit 3' _ "$WORK_DIR" \
	>"$WORK_DIR/a.log" 2>&1 &
PID_A=$!
PIDS+=("$PID_A")
check "a locked run from worktree A starts" wait_for test -e "$WORK_DIR/a.started"
check "it holds validate.lock in the shared git dir (the bare flock form sees it held)" lock_held

# --- 2. B waits for it ---------------------------------------------------------------
# shellcheck disable=SC2016
"$B/scripts/validate/locked.sh" sh -c 'touch "$1/b.started"' _ "$WORK_DIR" \
	>"$WORK_DIR/b.log" 2>&1 &
PID_B=$!
PIDS+=("$PID_B")
check "a locked run from worktree B says it's waiting" \
	wait_for grep -q 'waiting for another validate run' "$WORK_DIR/b.log"
sleep 1
check "  and hasn't started while A holds the lock" test ! -e "$WORK_DIR/b.started"

touch "$WORK_DIR/release"
check "A's run ends once released" wait_for gone "$PID_A"
wait "$PID_A"
check_eq "  with its script's exit code (a SKIP stays 3)" 3 "$?"
check "then B's run starts" wait_for test -e "$WORK_DIR/b.started"
check "  and ends" wait_for gone "$PID_B"
wait "$PID_B"
check_eq "  with its script's exit code" 0 "$?"

# --- 3. an orphaned child doesn't hold the lock -----------------------------------------
# shellcheck disable=SC2016
"$A/scripts/validate/locked.sh" sh -c 'sleep 30 >/dev/null 2>&1 & echo $! >"$1/orphan.pid"' _ "$WORK_DIR"
check "a child that outlives its locked script is still running" kill -0 "$(cat "$WORK_DIR/orphan.pid")"
check "  and doesn't hold the lock (-o, #301)" lock_free
kill "$(cat "$WORK_DIR/orphan.pid")" 2>/dev/null
# shellcheck disable=SC2016
flock "$LOCK" sh -c 'sleep 30 >/dev/null 2>&1 & echo $! >"$1/control.pid"' _ "$WORK_DIR"
check "control: under plain flock (no -o) the same orphan would hold it" lock_held
kill "$(cat "$WORK_DIR/control.pid")" 2>/dev/null
check "  until it exits" wait_for lock_free

# --- 4. a bare name resolves in the suite ------------------------------------------------
"$B/scripts/validate/locked.sh" probe.sh "$WORK_DIR" >/dev/null 2>&1
check "a bare script name runs that suite's script" test -e "$WORK_DIR/probe.ran"

# --- 5. the documented command is one the guard accepts ------------------------------------
cmd=$(sed -n '/^## Verifying/,/^## /p' "$ROOT_DIR/.claude/agents/issue-worker.md" |
	grep -o '`[^`]*scripts/validate/locked\.sh[^`]*`' | head -1)
check "issue-worker.md § Verifying documents a locked.sh command" test -n "$cmd"
names_no_git() { [[ $cmd != *git* ]]; }
check "  that names neither git nor .git" names_no_git

summary
