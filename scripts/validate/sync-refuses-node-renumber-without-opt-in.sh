#! /bin/bash
# Validates GH issue #632 (docs/Decisions.md §5, docs/Ipam.md § Conflict-
# resolution summary): a sync that would give an auto-assigned node a new
# address, which its flashed seed doesn't have, is refused and persists
# nothing unless the operator opts in, one-shot, with
# POST /sync?allow_renumber=true. Against the real compose stack:
#
#   1. A fleet with two auto-assigned nodes (with macs) on a dhcp.mode off
#      network syncs, both drawing from dhcp_excluded_range.
#   2. A commit flipping the network to full moves the node range to
#      dhcp.pool: POST /sync answers 409 naming the count, the log names both
#      nodes with their old and new addresses, and the stored addresses and
#      commit are unchanged.
#   3. POST /sync?allow_renumber=true lets that sync through with the new
#      addresses, logging the moves as warnings. The opt-in is one-shot, and a
#      plain re-sync that moves nobody goes through without it.
#   4. An in-CIDR dns address added in the addressing file, with no commit,
#      carves the address one node holds: the same refusal for that node, and
#      the same opt-in.
#
# The network is state-addressed (its addressing comes from the addressing
# file, §28) so step 4 needs no commit; its dhcp.mode is git's. Like
# sync-resolves-network-addressing-from-one-source.sh, it pushes its own
# fleets into the config-repo git server at runtime.
#
# Intended to run INSIDE the devcontainer, from the repo root. Requires docker
# compose, jq and curl.

set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/validate/lib.sh
. "$ROOT_DIR/scripts/validate/lib.sh"
# shellcheck source=scripts/validate/lib-compose.sh
. "$ROOT_DIR/scripts/validate/lib-compose.sh"

VALIDATE_PROVES="a sync that would renumber an auto-assigned node is refused (409) unless POST /sync?allow_renumber=true (#632)"
VALIDATE_GROUP="compose"
VALIDATE_NEEDS="docker-compose jq curl"
VALIDATE_DURATION="~20s"
VALIDATE_SUPPORTED_OS="any"

validate_parse_args "$@"
require_compose
check_prereqs
cd "$ROOT_DIR" || exit 1

ADDR_DIR="$(mktemp -d)"
ADDR_FILE="$ADDR_DIR/networks.yaml"
export ADDR_DIR
OVERRIDE="$(mktemp /tmp/compose-renumber-override.XXXXXX.yml)"
VALIDATE_COMPOSE_OVERRIDE="$OVERRIDE"

# The directory is mounted, not the file, so rewriting the file on the host
# shows up in the container on the next sync.
cat >"$OVERRIDE" <<'EOF'
services:
  web:
    volumes:
      - ${ADDR_DIR}:/addressing:ro
    environment:
      - NETWORK_ADDRESSING_PATH=/addressing/networks.yaml
EOF

# shellcheck disable=SC2329 # run by the EXIT trap
cleanup() {
  compose_down
  rm -rf "$ADDR_DIR"
  rm -f "$OVERRIDE"
}
trap cleanup EXIT

base_url="http://localhost:8080"

# addressing [dns line] — renum-lan's addressing: nodes draw from the static
# range .200-.210 in off, and from the pool .100-.150 in full.
addressing() {
  printf -- 'kind: Network\nname: renum-lan\ncidr: 10.0.5.0/24\ngateway: 10.0.5.1\ndhcp_excluded_range: 10.0.5.200-10.0.5.210\ndhcp:\n  pool: 10.0.5.100-10.0.5.150\n%s\n' \
    "${1:-}" >"$ADDR_FILE"
}

# fleet <mode> — renum-lan, named only, with dhcp.mode <mode>, and two
# auto-assigned nodes on it.
fleet() {
  printf -- 'kind: Network\nname: renum-lan\ndhcp:\n  mode: %s\n' "$1"
  local n
  for n in 0 1; do
    printf -- '---\nkind: Instance\nname: renum%s\nmac: aa:bb:cc:dd:ee:0%s\nnetwork: renum-lan\ndisk: single\nnic: single\napplications: [incus]\n' "$n" "$n"
  done
}

# stored_ips — the stored addresses of renum0 and renum1, space-separated.
stored_ips() {
  curl -s "$base_url/instances" |
    jq -r '[.[] | select(.Name == "renum0" or .Name == "renum1")] | sort_by(.Name) | map(.StaticIP) | join(" ")'
}

commit() { curl -s "$base_url/status" | jq -r .commit; }

# sync_refused <desc> <count> — POST /sync must answer 409 saying <count>
# nodes would move and how to opt in, and leave the stored addresses and
# commit as they were.
sync_refused() {
  local before_ips before_commit body code
  before_ips=$(stored_ips)
  before_commit=$(commit)
  body=$(mktemp)
  code=$(curl -s -o "$body" -w '%{http_code}' -X POST "$base_url/sync")
  check_eq "$1: POST /sync is refused with 409" "409" "$code"
  check "$1: the 409 says $2 node(s) would move" grep -qF "would renumber $2 auto-assigned node(s)" "$body"
  check "$1: the 409 says to re-run with allow_renumber=true" grep -qF "POST /sync?allow_renumber=true" "$body"
  rm -f "$body"
  check_eq "$1: the stored addresses are unchanged" "$before_ips" "$(stored_ips)"
  check_eq "$1: the stored commit is unchanged" "$before_commit" "$(commit)"
}

echo "== 1. Bring up the stack with the addressing file mounted =="
addressing
check "docker compose up --build succeeds" compose up --build -d
wait_web_ready "$base_url"

echo
echo "== 2. Two auto-assigned nodes on an off network sync =="
push_fleet "sync-refuses-renumber" "$(fleet off)"
sync_resp=$(curl -s -X POST "$base_url/sync")
check_json "POST /sync syncs the network and both nodes" "$sync_resp" '.networks == 1 and .instances == 2'
check_eq "both nodes draw from dhcp_excluded_range" "10.0.5.200 10.0.5.201" "$(stored_ips)"

echo
echo "== 3. Flipping the network to full is refused without the opt-in =="
push_fleet "sync-refuses-renumber" "$(fleet full)"
sync_refused "off to full" 2
check_log "the log names renum0's move" 'ipam: REFUSED: instance "renum0" on network "renum-lan" would be renumbered from 10.0.5.200 to 10.0.5.100'
check_log "the log names renum1's move" 'ipam: REFUSED: instance "renum1" on network "renum-lan" would be renumbered from 10.0.5.201 to 10.0.5.101'
check_log "the log says the node must be reflashed" 'so it must be reflashed once the move is accepted'

echo
echo "== 4. POST /sync?allow_renumber=true accepts it, once =="
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$base_url/sync?allow_renumber=true")
check_eq "the opted-in sync answers 200" "200" "$code"
check_eq "both nodes now hold pool addresses" "10.0.5.100 10.0.5.101" "$(stored_ips)"
check_log "the opted-in sync logs renum0's move as a warning" 'ipam: WARNING: instance "renum0" on network "renum-lan" renumbered from 10.0.5.200 to 10.0.5.100'
check_log "the opted-in sync logs renum1's move as a warning" 'ipam: WARNING: instance "renum1" on network "renum-lan" renumbered from 10.0.5.201 to 10.0.5.101'
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$base_url/sync")
check_eq "a re-sync that moves nobody needs no opt-in" "200" "$code"

echo
echo "== 5. An in-CIDR dns address from the addressing file, no commit =="
addressing 'dns: [10.0.5.101]'
sync_refused "a carved dns address" 1
check_log "the log names renum1's move off the dns address" 'ipam: REFUSED: instance "renum1" on network "renum-lan" would be renumbered from 10.0.5.101 to 10.0.5.102'
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$base_url/sync?allow_renumber=true")
check_eq "the opted-in sync answers 200" "200" "$code"
check_eq "renum1 moved off the dns address; renum0 kept its own" "10.0.5.100 10.0.5.102" "$(stored_ips)"

summary
