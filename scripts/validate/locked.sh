#! /bin/bash
# locked.sh <script> [args...]: run a validate script (or run.sh) under the
# validate lock every worktree of this repo shares (#368), so only one of them
# has a stack up at a time.
#
#   ./scripts/validate/locked.sh ./scripts/validate/<script>.sh
#   ./scripts/validate/locked.sh <script>.sh        # a bare name: this suite's
#
# The lock is validate.lock in the shared git dir, the same file the bare
# `flock -o "$(git rev-parse --path-format=absolute --git-common-dir)/validate.lock" …`
# takes, so the two serialise against each other. It exists as a script because
# a worktree-isolated agent can't run that command line: its guard refuses any
# command that names git or the shared .git path. This one resolves the path
# itself, from the checkout it lives in, so the caller's command names neither.
#
# Like `make lint`'s lock (#282, Makefile), the first try doesn't block: when
# the lock is held it says so, then waits. -o closes the lock fd before running
# the script (#301), so only flock holds the lock: a child that outlives the
# script can't keep it held. The exit code is the script's, so SKIP (3) stays
# SKIP. No flock (macOS) or no git checkout: it warns and runs unlocked.
set -uo pipefail

if [ "$#" -eq 0 ] || [ "$1" = -h ] || [ "$1" = --help ]; then
	sed -n '2,7p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
	[ "$#" -eq 0 ] && exit 2
	exit 0
fi

SUITE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# A bare name is one of this suite's scripts, so the caller needn't spell the path.
if [[ $1 != */* ]] && [ -f "$SUITE_DIR/$1" ]; then
	set -- "$SUITE_DIR/$1" "${@:2}"
fi

common=$(git -C "$SUITE_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
if [ -z "$common" ] || ! command -v flock >/dev/null 2>&1; then
	echo "locked.sh: no flock or no git checkout; running $1 unlocked" >&2
	exec "$@"
fi
LOCK="$common/validate.lock"

# 75 (EX_TEMPFAIL) only when the lock is held; anything else is the script's.
flock -n -E 75 -o "$LOCK" "$@"
rc=$?
[ "$rc" -eq 75 ] || exit "$rc"
echo "locked.sh: waiting for another validate run to release $LOCK" >&2
exec flock -o "$LOCK" "$@"
