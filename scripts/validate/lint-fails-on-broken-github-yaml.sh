#! /bin/bash
# Validates GH issue #376: `make lint` parses the YAML GitHub reads from
# .github/ (issue templates and workflows), failing with the file named when
# one is broken, rather than letting it surface only on GitHub.
#
#   1. `make lint-yaml` passes on the tree's own templates and workflows, and
#      checks every tracked one.
#   2. A copy of a real issue template with one key over-indented fails it,
#      naming that copy and not the good file checked beside it.
#   3. Likewise a copy of a real workflow.
#   4. `make lint` itself, given the broken template, fails naming it, before
#      golangci-lint starts (lint-yaml is its prerequisite; lint-sh runs
#      first, which is why this needs Docker).
#
# The broken files are copies in a temp dir, passed in through
# LINT_YAML_FILES, so no tracked file is edited.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT_DIR" || exit 1
# shellcheck source=scripts/validate/lib.sh
. "$ROOT_DIR/scripts/validate/lib.sh"

VALIDATE_PROVES="make lint fails naming the file when an issue template or workflow is invalid YAML, and passes on the tree's own (#376)"
VALIDATE_GROUP="none"
VALIDATE_NEEDS="go make docker"
VALIDATE_DURATION="~15s"
VALIDATE_SUPPORTED_OS="any"

validate_parse_args "$@"
require_cmd go
require_cmd make
require_cmd docker
check_prereqs

WORK_DIR="$(mktemp -d)"
# shellcheck disable=SC2329 # run by the EXIT trap
cleanup() {
	rm -rf "$WORK_DIR"
}
trap cleanup EXIT

TEMPLATE=.github/ISSUE_TEMPLATE/roadmap_task.yml
WORKFLOW=.github/workflows/ci.yml

# break_copy <src> <dst>: copies src with its second top-level key indented
# two spaces under the first, which no YAML parser accepts after a scalar.
break_copy() {
	awk 'BEGIN{n=0} /^[a-z]/{n++; if (n==2) {print "  " $0; next}} {print}' "$1" >"$2"
}

echo "== 1. The tree's own templates and workflows pass =="
OUT=$(make --no-print-directory lint-yaml 2>&1)
RC=$?
check_eq "make lint-yaml on the tree: exit 0" 0 "$RC"
want=$(git ls-files '.github/ISSUE_TEMPLATE/*.yml' '.github/ISSUE_TEMPLATE/*.yaml' '.github/workflows/*.yml' '.github/workflows/*.yaml' | wc -l)
check_eq "  it checks all $want tracked templates and workflows" "lint-yaml: $want files ok" "$(tail -1 <<<"$OUT")"

echo
echo "== 2. A broken issue template fails, named =="
BAD_TEMPLATE="$WORK_DIR/bad_template.yml"
break_copy "$TEMPLATE" "$BAD_TEMPLATE"
check "  the broken copy differs from $TEMPLATE" bash -c '! cmp -s "$1" "$2"' _ "$TEMPLATE" "$BAD_TEMPLATE"
OUT=$(make --no-print-directory lint-yaml LINT_YAML_FILES="$TEMPLATE $BAD_TEMPLATE" 2>&1)
RC=$?
check_eq "make lint-yaml on a broken template: exit 2 (make's failure)" 2 "$RC"
check "  names the broken file with yaml's reason" grep -qE "^$BAD_TEMPLATE: yaml: line [0-9]+:" <<<"$OUT"
check "  doesn't name the good file" bash -c '! grep -q "^$1:" <<<"$2"' _ "$TEMPLATE" "$OUT"

echo
echo "== 3. A broken workflow fails, named =="
BAD_WORKFLOW="$WORK_DIR/bad_workflow.yml"
break_copy "$WORKFLOW" "$BAD_WORKFLOW"
OUT=$(make --no-print-directory lint-yaml LINT_YAML_FILES="$BAD_WORKFLOW" 2>&1)
RC=$?
check_eq "make lint-yaml on a broken workflow: exit 2 (make's failure)" 2 "$RC"
check "  names the broken file with yaml's reason" grep -qE "^$BAD_WORKFLOW: yaml: line [0-9]+:" <<<"$OUT"

echo
echo "== 4. make lint itself fails on it, before golangci-lint =="
OUT=$(make --no-print-directory lint LINT_YAML_FILES="$BAD_TEMPLATE" 2>&1)
RC=$?
check_eq "make lint on a broken template: exit 2 (make's failure)" 2 "$RC"
check "  names the broken file" grep -qE "^$BAD_TEMPLATE: yaml: line [0-9]+:" <<<"$OUT"
check "  golangci-lint never started" bash -c '! grep -q "golangci-lint run" <<<"$1"' _ "$OUT"

summary
