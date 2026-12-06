#! /bin/bash
# Validates GH issue #362: a third_party/incus-os checkout made the way
# .gitmodules documents holds every upstream IncusOS path that docs/ and
# internal/ cite, so a citation such as
# incus-osd/internal/network/networkd_validate.go or doc/reference/seed.md can
# be checked at the pinned commit.
#
#   1. The extractor finds citations in each form this repo writes them
#      (third_party/incus-os/<path>, a bare incus-osd/<path>, a
#      github.com/lxc/incus-os blob/tree URL), and the existence test reports
#      a fabricated path as missing, so check 3 can fail.
#   2. A fresh clone of the submodule's .gitmodules URL, at the commit the
#      superproject's index pins, takes the `sparse-checkout` commands from
#      .gitmodules' comment, run as written there.
#   3. Every cited path exists in that checkout, one PASS/FAIL per path.
#
# The clone is a throwaway one under mktemp (--filter=blob:none, so only the
# sparse set's blobs are fetched); this checkout's own submodule is never
# touched. It needs network access to the .gitmodules URL: when the clone
# fails, the checks that need it skip, tagged `network`.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/validate/lib.sh
. "$ROOT_DIR/scripts/validate/lib.sh"

VALIDATE_PROVES="the .gitmodules sparse checkout of third_party/incus-os holds every upstream path docs/ and internal/ cite (#362)"
VALIDATE_GROUP="none"
VALIDATE_NEEDS="git, network access to the submodule URL (github.com/lxc/incus-os)"
VALIDATE_DURATION="~15s"
VALIDATE_SUPPORTED_OS="any"

validate_parse_args "$@"

require_cmd git
check_prereqs

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

SUB="third_party/incus-os"
CLONE="$WORK_DIR/incus-os"

# cited_paths: reads text on stdin, prints each upstream IncusOS path it
# cites, relative to the incus-os repo root, sorted and unique. Trailing
# dots and slashes (sentence ends, `.../`) are dropped.
cited_paths() {
	grep -oE '(third_party/incus-os/|lxc/incus-os/(blob|tree)/[^/[:space:]]+/|incus-osd/)[A-Za-z0-9_./-]+' |
		sed -E 's#^third_party/incus-os/##; s#^lxc/incus-os/(blob|tree)/[^/]+/##; s#[./]+$##' |
		grep -v '^$' | sort -u
}

# missing_paths <checkout> — reads paths on stdin, prints those absent from
# <checkout>.
missing_paths() {
	local p
	while IFS= read -r p; do
		[ -e "$1/$p" ] || echo "$p"
	done
}

# --- 1. the extractor and the existence test ------------------------------

fixture='see third_party/incus-os/COPYING.
IncusOS (`incus-osd/internal/seed/seed.go`) and the `incus-osd/internal/...` tree
[seed](https://github.com/lxc/incus-os/blob/main/doc/reference/seed.md)
go install github.com/lxc/incus-os/incus-osd/cmd/flasher-tool'
want='COPYING
doc/reference/seed.md
incus-osd/cmd/flasher-tool
incus-osd/internal
incus-osd/internal/seed/seed.go'
check_eq "extractor finds third_party/, bare incus-osd/ and blob-URL citations" \
	"$want" "$(printf '%s\n' "$fixture" | cited_paths)"

mkdir -p "$WORK_DIR/fake/incus-osd/internal"
check_eq "existence test reports a fabricated path as missing" \
	"incus-osd/internal/does-not-exist.go" \
	"$(printf '%s\n' incus-osd/internal incus-osd/internal/does-not-exist.go | missing_paths "$WORK_DIR/fake")"

CITED=$(cd "$ROOT_DIR" && grep -rhI . docs internal | cited_paths)
n_cited=$(printf '%s\n' "$CITED" | grep -c .)
check "docs/ and internal/ cite at least one upstream path ($n_cited found)" \
	test "$n_cited" -gt 0

# --- 2. a checkout made the documented way --------------------------------

URL=$(git -C "$ROOT_DIR" config -f .gitmodules --get "submodule.$SUB.url")
PIN=$(git -C "$ROOT_DIR" ls-files -s -- "$SUB" | awk '$1 == "160000" { print $2 }')
check "the superproject pins $SUB to a commit" test -n "$PIN"

# The commands .gitmodules documents, minus the `git -C third_party/incus-os`
# prefix, one per line.
SPARSE_CMDS=$(sed -nE "s@^[[:space:]]*#[[:space:]]+git -C $SUB (sparse-checkout .*)\$@\1@p" "$ROOT_DIR/.gitmodules")
check ".gitmodules documents a \`sparse-checkout set\`" \
	grep -q '^sparse-checkout set ' <<<"$SPARSE_CMDS"

clone_err="$WORK_DIR/clone.err"
if ! git clone -q --no-checkout --filter=blob:none "$URL" "$CLONE" 2>"$clone_err"; then
	skip_check "the cited paths exist in the documented checkout" network \
		"could not clone $URL: $(tail -1 "$clone_err")"
	summary
fi

sparse_ok=1
while IFS= read -r line; do
	[ -n "$line" ] || continue
	read -ra args <<<"$line"
	if ! git -C "$CLONE" "${args[@]}" >/dev/null 2>"$WORK_DIR/sparse.err"; then
		record_fail "run .gitmodules' \`git -C $SUB $line\`" "$(tail -1 "$WORK_DIR/sparse.err")"
		sparse_ok=0
	fi
done <<<"$SPARSE_CMDS"
[ "$sparse_ok" = 1 ] && record_pass "ran .gitmodules' sparse-checkout commands in the clone"

check "check out the pinned commit $PIN" git -C "$CLONE" -c advice.detachedHead=false checkout -q "$PIN"
check "the clone is sparse (not a full checkout)" \
	test "$(git -C "$CLONE" config --bool core.sparseCheckout)" = true

# --- 3. every cited path is there -----------------------------------------

MISSING=$(printf '%s\n' "$CITED" | missing_paths "$CLONE")
while IFS= read -r p; do
	[ -n "$p" ] || continue
	if grep -qxF -- "$p" <<<"$MISSING"; then
		record_fail "cited path exists in the checkout: $p" \
			"absent at $PIN; widen .gitmodules' sparse-checkout set or fix the citation"
	else
		record_pass "cited path exists in the checkout: $p"
	fi
done <<<"$CITED"

summary
