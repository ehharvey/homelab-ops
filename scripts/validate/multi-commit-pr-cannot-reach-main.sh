#! /bin/bash
# Validates GH issue #119 ("Better PR processes"). The done-when criterion is
# that a multi-commit PR *cannot reach main* — which `make test` cannot prove,
# because every moving part lives on GitHub's side: a workflow, a ruleset, and
# a merge attempt. So this drives the real repo end to end:
#
#   1. .githooks/pre-push refuses a 2-commit push locally.
#   2. The `one-commit` check fails on the resulting PR.
#   3. `gh pr merge` is REFUSED while that check is red — this is the step
#      that proves the required_status_checks ruleset rule is real, rather
#      than merely proving the workflow ran and went red advisorily.
#   4. Squashing to 1 commit flips the check green and the PR mergeable.
#
# It also asserts strict_required_status_checks_policy is true (#264): PRs must
# have passed CI against current main. That coexists with one-commit only
# because .github/workflows/auto-rebase.yml rebases BEHIND PRs rather than
# merge-updating them (see docs/Development Conventions.md "Linting & CI").
#
# The required contexts it asserts include `validate/hardware` (#666), which the
# hardware queue posts (scripts/validate/README.md "The hardware queue"). The
# throwaway PR is one the queue accepts, so it may pick its head up; closing
# the PR stops that run, which the queue marks `error` "superseded". Step 4
# waits for `one-commit` only, never for the ~48-minute hardware run.
#
# The throwaway PR is always closed, never merged. Its branch is prefixed
# `validate-119/` so a leaked one is obvious. All work happens in a temporary
# worktree, so the caller's checkout is never switched (#280); the last check
# asserts that its branch, HEAD and status are unchanged.
#
# BASE_REF selects what the throwaway branch forks from; it must be a ref that
# already carries .github/workflows/pr-shape.yml, since for pull_request events
# GitHub runs the workflow as defined on the PR *head*. Defaults to
# origin/main, i.e. run this after #119 lands. To validate before merging, set
# BASE_REF to the #119 branch itself.
#
# The ruleset is found by name (RULESET_NAME), not by a hard-coded id, so a
# recreated ruleset or a fork doesn't 404 (#330). A missing gh, jq or git is a
# SKIP (exit 3) reported before anything contacts GitHub (#330).
#
# It writes to the real repository, so it is opt-in: without
# VALIDATE_GITHUB_WRITES=1, or under CI, it skips (tag opt-in, exit 3) before
# any gh call (require_github_writes, #311). A run that stops on a
# precondition writes nothing, its cleanup included (#358).
#
# Step 1 tests the pre-push hook committed at this checkout's HEAD, whatever
# the shared core.hooksPath points at (#369): it copies HEAD's .githooks into
# the temporary worktree, unstaged, and pushes with core.hooksPath set to that
# copy. A branch whose hook lets a 2-commit push through FAILs step 1. Only the
# hook comes from HEAD: the scripts/check-commit-identity.sh it calls (#451) is
# $BASE_REF's, and goes untested here. The hook never runs it on these pushes
# anyway: it refuses the 2-commit push before the identity check, and skips
# that check for validate-*/ refs such as step 4's 1-commit push.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/validate/lib.sh
. "$ROOT_DIR/scripts/validate/lib.sh"

VALIDATE_PROVES="a multi-commit PR cannot reach main: hook, check, and ruleset all hold (#119)"
VALIDATE_GROUP="github"
VALIDATE_NEEDS="VALIDATE_GITHUB_WRITES=1 (opt-in: pushes a validate-119/* branch, opens and closes a real PR), gh authenticated with repo admin (reads rulesets); jq; git"
VALIDATE_DURATION="~3m"
VALIDATE_SUPPORTED_OS="any"

validate_parse_args "$@"

# Opt-in, before anything reaches GitHub (lib.sh, #311).
require_github_writes "pushes a throwaway validate-119/* branch and opens and closes a real PR that runs pr-shape.yml"

# A missing tool means the check can't run, not that enforcement is broken, so
# it's a SKIP naming the tool (exit 3), never a FAIL. This runs before the first
# gh call and before the EXIT trap, so nothing contacts GitHub (#330).
missing_tool=""
for tool in gh jq git; do
	if ! have_cmd "$tool"; then
		skip_check "a multi-commit PR cannot reach main" "$tool" "$tool not installed"
		missing_tool=1
	fi
done
[ -z "$missing_tool" ] || summary

BASE_REF="${BASE_REF:-origin/main}"
BRANCH="validate-119/$(date +%s)"
RULESET_NAME="main" # the ruleset guarding main; resolved to an id below
REPO=$(gh repo view --json nameWithOwner --jq .nameWithOwner)
WORK_DIR=$(mktemp -d)
WT="$WORK_DIR/branch" # the throwaway branch's worktree; steps 1-4 run here

# This script is deliberately fail-fast, unlike the rest of the suite: it drives
# one real PR through GitHub and every step depends on the last (open the PR →
# watch one-commit go red → confirm merge is refused → squash → watch it go
# green). There is nothing meaningful to accumulate after a failure, so `fail`
# still aborts. It uses the shared recorders purely so the output and exit codes
# match everything else.
pass() { record_pass "$*"; }
fail() {
	record_fail "$*"
	summary
}

# Cleanup undoes only what the run did (#358): a run that stops on a
# precondition has pushed nothing and created no worktree, so it writes nothing
# on the way out either. Each flag is set just BEFORE the step it guards, so a
# step that half-succeeds (a hook that wrongly lets the push through, a
# worktree add that fails after creating the branch) is still undone.
PUSHED=""
WT_ADDED=""
PR_OPEN=""

# shellcheck disable=SC2329 # run by the EXIT trap
cleanup() {
	set +e
	if [ -n "$PR_OPEN" ]; then
		echo "--- teardown: closing PR and deleting $BRANCH"
		gh pr close "$BRANCH" --delete-branch >/dev/null 2>&1
	fi
	cd "$ROOT_DIR" || return
	[ -z "$PUSHED" ] || git push -q --no-verify origin --delete "$BRANCH" >/dev/null 2>&1
	if [ -n "$WT_ADDED" ]; then
		git worktree remove -f "$WT" 2>/dev/null
		git branch -qD "$BRANCH" 2>/dev/null
	fi
	rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# The caller's checkout as it was. Nothing here touches it, and the last check
# proves that. A dirty tree is fine, since no branch is switched under it.
caller_state() {
	git -C "$ROOT_DIR" symbolic-ref -q HEAD || echo "detached"
	git -C "$ROOT_DIR" rev-parse HEAD
	git -C "$ROOT_DIR" status --porcelain
}
CALLER_BEFORE=$(caller_state)

# --- Preconditions ---------------------------------------------------------
# Read the ruleset BEFORE opening anything. If required_status_checks isn't
# configured, step 3's `gh pr merge` would succeed and land a junk commit on
# main — so refuse to run at all rather than risk it.
echo "=== looking up ruleset '$RULESET_NAME'"
rulesets=$(gh api "repos/$REPO/rulesets?per_page=100")
matches=$(echo "$rulesets" | jq -r --arg n "$RULESET_NAME" '.[] | select(.name == $n) | .id')
if [ "$(echo "$matches" | grep -c .)" -ne 1 ]; then
	found=$(echo "$rulesets" | jq -r '[.[] | "\"\(.name)\""] | join(", ")')
	fail "want exactly one ruleset named \"$RULESET_NAME\" on $REPO; found: ${found:-none}"
fi
RULESET_ID=$matches

echo "=== checking ruleset '$RULESET_NAME' ($RULESET_ID)"
rules=$(gh api "repos/$REPO/rulesets/$RULESET_ID")

echo "$rules" | jq -e '.rules[] | select(.type=="required_status_checks")' >/dev/null \
	|| fail "no required_status_checks rule on main — nothing would block a bad merge. Configure it first."

for ctx in one-commit build-test lint docker-smoke validate/hardware; do
	echo "$rules" | jq -e --arg c "$ctx" \
		'.rules[] | select(.type=="required_status_checks")
		 | .parameters.required_status_checks[] | select(.context==$c)' >/dev/null \
		|| fail "'$ctx' is not a required status check"
done
pass "build-test, lint, docker-smoke, one-commit, validate/hardware are all required"

strict=$(echo "$rules" | jq -r '.rules[] | select(.type=="required_status_checks")
	| .parameters.strict_required_status_checks_policy')
[ "$strict" = "true" ] \
	|| fail "strict_required_status_checks_policy is $strict; must be true so PRs pass CI against current main (auto-rebase.yml keeps them up to date)"
pass "strict_required_status_checks_policy is true"

echo "$rules" | jq -e '.rules[] | select(.type=="required_linear_history")' >/dev/null \
	|| fail "required_linear_history is not set"
echo "$rules" | jq -e '.rules[] | select(.type=="pull_request")
	| select(.parameters.allowed_merge_methods == ["rebase"])' >/dev/null \
	|| fail "allowed_merge_methods is not exactly [rebase]"
pass "linear history required; rebase is the only merge method"

# Step 1 tests the pre-push hook of the branch under test: this checkout's HEAD
# (#369). Not whichever copy the shared core.hooksPath starts, which Claude
# Code's worktree setup points at the main checkout (#279), and not $BASE_REF's,
# which that copy hands off to from the temporary worktree. Uncommitted hook
# changes aren't under test, as nothing uncommitted is.
UNDER_TEST=$(git -C "$ROOT_DIR" rev-parse HEAD)
[ "$(git -C "$ROOT_DIR" ls-tree "$UNDER_TEST" -- .githooks/pre-push | cut -d' ' -f1)" = 100755 ] \
	|| fail "HEAD (${UNDER_TEST:0:8}) has no executable .githooks/pre-push to test"
git -C "$ROOT_DIR" diff --quiet HEAD -- .githooks \
	|| echo "NOTE: this checkout's .githooks has uncommitted changes; step 1 tests HEAD's copy, so commit them to test them"

# The throwaway branch forks from $BASE_REF, which must carry pr-shape.yml.
git fetch -q origin
git rev-parse -q --verify "$BASE_REF^{commit}" >/dev/null \
	|| fail "BASE_REF=$BASE_REF is not a commit"
git cat-file -e "$BASE_REF:.github/workflows/pr-shape.yml" 2>/dev/null \
	|| fail "BASE_REF=$BASE_REF has no .github/workflows/pr-shape.yml, so the PR would get no one-commit check"

# --- 1. pre-push hook refuses 2 commits ------------------------------------
echo "=== building a deliberately 2-commit branch off $BASE_REF in a temporary worktree"
WT_ADDED=1
git worktree add -q --no-track -b "$BRANCH" "$WT" "$BASE_REF"
cd "$WT" # the rest of the script, step 4's reset included, runs in $WT

# Put the branch under test's .githooks into the worktree, unstaged (only
# .validate-119-scratch is ever added, so it is never committed), and have git
# start that copy directly. Its #279 hand-off then finds itself and carries on,
# whatever the shared core.hooksPath holds, relative or absolute.
rm -rf .githooks
git -C "$ROOT_DIR" archive "$UNDER_TEST" .githooks | tar -x -C "$WT" \
	|| fail "could not put ${UNDER_TEST:0:8}'s .githooks into the temporary worktree"
HOOKS="$WT/.githooks"
started=$(git -c core.hooksPath="$HOOKS" rev-parse --path-format=absolute --git-path hooks/pre-push)
if [ "$started" != "$HOOKS/pre-push" ] || ! cmp -s "$started" <(git -C "$ROOT_DIR" show "$UNDER_TEST:.githooks/pre-push"); then
	fail "the push would start $started, not ${UNDER_TEST:0:8}'s .githooks/pre-push"
fi
echo "=== step 1 tests ${UNDER_TEST:0:8}'s .githooks/pre-push"

for n in 1 2; do
	echo "validate-119 commit $n" >> .validate-119-scratch
	git add .validate-119-scratch
	git commit -qm "chore: validate-119 throwaway commit $n"
done

# PUSHED before the attempt: a hook that wrongly lets it through has pushed.
PUSHED=1
if git -c core.hooksPath="$HOOKS" push -q -u origin "$BRANCH" 2>/dev/null; then
	fail "pre-push hook allowed a 2-commit push"
fi
pass "pre-push hook refused the 2-commit push"

# --no-verify to get the malformed branch to the server on purpose — the
# server-side check is what's actually under test from here on.
git push -q --no-verify -u origin "$BRANCH"

# --- 2. one-commit check fails on the PR -----------------------------------
gh pr create --head "$BRANCH" --base main \
	--title "DO NOT MERGE: validate #119" \
	--body "Throwaway PR opened by scripts/validate/multi-commit-pr-cannot-reach-main.sh. Closed automatically." >/dev/null
PR_OPEN=1
echo "=== opened throwaway PR, waiting for one-commit to report"

# Polls the check run for a SPECIFIC head SHA, not the PR.
#
# `gh pr checks` is PR-level, and right after a force-push it still reports the
# previous run's terminal state — the run for the new head hasn't registered
# yet. Reading that stale FAILURE as authoritative is what made this script
# fail on a branch that was in fact correctly green (#122). Anchoring to the
# SHA makes "no run yet" distinguishable from "run finished", which is the
# whole difference.
await_check() {
	local sha=$1 want=$2 line status conclusion
	for _ in $(seq 1 60); do
		line=$(gh api "repos/$REPO/commits/$sha/check-runs" \
			--jq '.check_runs[] | select(.name=="one-commit") | "\(.status) \(.conclusion)"' \
			2>/dev/null | head -1)
		status=${line%% *}
		conclusion=${line##* }

		if [ "$status" = "completed" ]; then
			[ "$conclusion" = "$want" ] && return 0
			fail "one-commit on ${sha:0:8} concluded '$conclusion', wanted '$want'"
		fi
		sleep 5
	done
	fail "timed out waiting for one-commit on ${sha:0:8} (last: ${line:-no run yet})"
}

await_check "$(git rev-parse HEAD)" failure
pass "one-commit went red on the 2-commit PR"

# --- 3. the merge is actually blocked --------------------------------------
# The load-bearing assertion: a red advisory check would still merge here.
if gh pr merge "$BRANCH" --rebase 2>/dev/null; then
	fail "PR MERGED WITH A FAILING REQUIRED CHECK — revert it immediately"
fi
pass "gh pr merge was refused while one-commit was red"

# --- 4. squashing to 1 commit clears it ------------------------------------
echo "=== squashing to 1 commit and force-pushing"
git reset -q --soft "$BASE_REF"
# The message carries what one-commit's message step needs (#405): the
# sections, and a Closes, since the validate-119/ branch names no issue.
git commit -qm "chore: validate-119 throwaway (squashed)" \
	-m "## Plan" -m "Throwaway commit; the PR is closed automatically." \
	-m "## Test plan" -m "- [x] one-commit goes green" -m "Closes #0"
git -c core.hooksPath="$HOOKS" push -q --force-with-lease origin "$BRANCH"

await_check "$(git rev-parse HEAD)" success
pass "one-commit went green after the squash"

[ "$(caller_state)" = "$CALLER_BEFORE" ] \
	|| fail "the caller's checkout changed: branch, HEAD or status differ from before the run"
pass "the caller's checkout is unchanged (branch, HEAD, status)"

echo
echo "#119's enforcement is real end to end."
summary
