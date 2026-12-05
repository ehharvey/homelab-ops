#! /bin/bash
# Validates GH issue #361: `make fmt-check`, which CI's lint job runs, prints
# the diff `make fmt` would apply and fails when it isn't empty.
#
#   1. On a copy of the repo's tracked files (with their working-tree content),
#      `make fmt-check` exits 0: the tree as it stands is formatted.
#   2. With a misformatted Go file added, it exits non-zero, and its output is
#      the unified diff for that file: the `--- <file>.orig` header and the
#      gofmt'd line. The file itself is left as it was (the tree is mounted
#      read-only). A misformatted file under third_party/ (the upstream
#      submodule, excluded in .golangci.yml) is not in the diff.
#   3. CI's lint job runs `make fmt-check`, and runs it after a failed step
#      too (`if: ${{ !cancelled() }}`), so a formatting failure that
#      golangci-lint-action already reported still shows its diff.
#
# Runs in a mktemp copy, never in the checkout, so nothing it adds can land in
# a commit. The CI run itself (a throwaway PR with a misformatted file) is the
# operator's real-run check in #361's PR.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/validate/lib.sh
. "$ROOT_DIR/scripts/validate/lib.sh"

VALIDATE_PROVES="make fmt-check (CI's lint job) prints make fmt's diff and fails on a misformatted Go file, passes on the tree as it stands (#361)"
VALIDATE_GROUP="none"
VALIDATE_NEEDS="docker git make tar"
VALIDATE_DURATION="~30s-1m"
VALIDATE_SUPPORTED_OS="any"

validate_parse_args "$@"

require_cmd docker git make tar
check_prereqs

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT
TREE="$WORK_DIR/tree"
mkdir -p "$TREE"

# Tracked files only, so untracked build output and .claude/worktrees/ stay
# out; --no-recursion copies a submodule's gitlink as an empty directory.
git -C "$ROOT_DIR" ls-files -z --cached |
	(cd "$ROOT_DIR" && tar --null --no-recursion -T - -cf -) |
	tar -C "$TREE" -xf -

# 1. The tree as it stands.
clean_out="$WORK_DIR/clean.out"
make -C "$TREE" --no-print-directory fmt-check >"$clean_out" 2>&1
clean_rc=$?
check_eq "make fmt-check exits 0 on the tree as it stands" 0 "$clean_rc"
[ "$clean_rc" -eq 0 ] || tail -n 30 "$clean_out" >&2

# 2. A misformatted file, and one where formatting is excluded.
mkdir -p "$TREE/third_party/upstream"
printf 'package probe\nfunc  F( ) {\n}\n' >"$TREE/fmtprobe.go"
printf 'package upstream\nfunc  G( ) {\n}\n' >"$TREE/third_party/upstream/g.go"
cp "$TREE/fmtprobe.go" "$WORK_DIR/fmtprobe.go.before"

dirty_out="$WORK_DIR/dirty.out"
make -C "$TREE" --no-print-directory fmt-check >"$dirty_out" 2>&1
dirty_rc=$?
check "make fmt-check exits non-zero with a misformatted file" test "$dirty_rc" -ne 0
check "its output has the diff header for that file" grep -qxF -- '--- fmtprobe.go.orig' "$dirty_out"
check "its output has the gofmt'd line" grep -qxF -- '+func F() {' "$dirty_out"
check "the misformatted file is not rewritten" cmp -s "$WORK_DIR/fmtprobe.go.before" "$TREE/fmtprobe.go"
check "third_party/ is not in the diff" bash -c '! grep -q third_party "$1"' _ "$dirty_out"
if [ "$dirty_rc" -eq 0 ] || ! grep -qxF -- '+func F() {' "$dirty_out"; then
	tail -n 30 "$dirty_out" >&2
fi

# 3. CI's wiring: the lint job runs it, also after a failed step.
ci_lint_job() {
	sed -n '/^  lint:$/,/^  [a-z-]*:$/p' "$ROOT_DIR/.github/workflows/ci.yml"
}
check "CI's lint job runs make fmt-check" bash -c 'grep -qE "^ +run: make fmt-check$" <<<"$1"' _ "$(ci_lint_job)"
check "that step runs unless the job was cancelled" bash -c \
	'grep -B1 -E "^ +run: make fmt-check$" <<<"$1" | grep -qF "if: \${{ !cancelled() }}"' _ "$(ci_lint_job)"

summary
