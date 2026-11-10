#! /bin/bash
# Validates GH issue #91 ("Seed WireGuard connectivity between nodes and the
# web app"), rescoped per its issue thread: the original "POST /phone-home"
# done-when criterion is deferred to #92 (the local app-manager agent is the
# natural thing to phone home, once it exists). What this script actually
# proves:
#   1. A freshly-installed node's WireGuard tunnel to the web app comes up
#      and survives a NAT hop (PersistentKeepalive) — proven against a real
#      simulated-NAT topology, not just configured.
#   2. The node's Incus API is reachable *through the tunnel specifically*
#      (not just "same LAN"), from the real web app process.
#   3. (#100) The real web app's POST /instances/node0/deploy-agent puts
#      the first agent on node0 over its own tunnel: minted one-shot
#      credential -> dial-over-tunnel -> create agent-node0-g0 -> revoke.
#      The agent image, built from this tree, starts and publishes its registry keys, and a
#      repeat call gets 409, because node0 no longer trusts that credential.
#
# Runs against the "homelab-host" remote's DEFAULT project. An earlier
# "homelab-dev" project got stuck with features.networks=true while this
# script was being built and could see no networks at all (#96); rather than
# repair it, #132 repointed the suite here and #131 deleted it. This script
# creates and tears down its
# own network/instances entirely within the default project, alongside
# node-boots-and-trusts-bootstrap-cert.sh's "home-lan" network, which it reuses read-only.
#
# Requires a real, bootable base IncusOS raw image — like #5. `make
# incusos-base` caches the pinned one, used when INCUSOS_BASE_IMAGE is unset
# (#296); export the variable to use another. The node-boot-dependent sections
# are skipped with a clear message if no image is usable.
#
# The tunnel checks (Incus reachable over the tunnel, and creating an
# instance over it — since #100, the deploy-agent route's) are the ones that
# prove this file's headline claim, and both were
# KNOWN RED from #137 until #157: a node's seeded wg0 got a /32 address, so the
# kernel installed no route covering 10.100.0.0/24 and the node completed a
# WireGuard handshake it could not carry IP traffic over. #157 widened the
# seeded address to the overlay's own prefix, and the first of the two now
# passes — node0's Incus API is genuinely reachable over the tunnel for the
# first time since #91. See docs/Decisions.md §23 (making these assertions
# honest) and §24 (why the fix is the address, not a route).
#
# Expect 44 passed, 0 failed (with INCUSOS_BASE_IMAGE set). The create-instance check spent one run red for a
# second reason #157 uncovered rather than caused: cmd/validate-tunnel-harness
# defaulted -storage-pool to "default" while IncusOS names its only pool
# "local", so the request reached Incus over the now-working tunnel and failed
# on its own merits with "Failed loading storage pool: Storage pool not found".
# Fixed in #161. Like #157 before it, that check had never once passed, so a
# wrong pool name sat behind a network failure from #91 onward — until an
# assertion actually passes, nothing downstream of it has been exercised.
# #100 retired that harness mode: the web app's deploy-agent route now
# creates the instance, through the web app's own tunnel, and the agent's
# root disk comes from node0's default profile.
#
# #288: wan-sim was only ever IPv4-isolated. Incus gave it a default fd42::/64
# with ipv6.nat=true, and the webapp container's `apk add git` went out over
# that for as long as homelab-host had an IPv6 upstream. When the host lost it,
# apk hung, /web was never pushed and section 4 stopped exercising the web app.
# wan-sim now has ipv6.address=none and a check that the webapp container has no
# global IPv6 address; the container installs git on home-lan, then moves to
# wan-sim, so nothing runs `apk` there. That added three checks to the count.
#
# If either goes red again: node0's /os/1.0/system/network state is NOT an
# oracle for that route. IncusOS builds state.interfaces.wg0.routes by
# regex-matching `ip route show dev wg0` against `(.+) via (.+) proto`, so it
# only ever reports routes with an explicit gateway — a connected route has
# none and never appears there, fixed or not. It strips prefix lengths off
# state addresses too. The rendered network.yaml is what to look at, which is
# why section 6's failure text prints wg0's seeded address stanza.
#
# ---------------------------------------------------------------------------
# Topology (see docs/Roadmap.md #91's plan for the full design rationale):
#
#   node0 ---- home-lan ---- [gateway] ---- wan-sim ---- webapp
#                              NAT/MASQUERADE +
#                              tuned-down conntrack
#                              UDP timeout
#
# Both subnets are read off the bridges at runtime rather than written here —
# home-lan's from `incus network get`, wan-sim's from $WAN_CIDR.
#
# - webapp runs the REAL statically-built `web` binary (not a test double)
#   on wan-sim, so this proves the actual production SyncOnce reconcile
#   loop (AssignTunnelIPs -> EnsureCredential -> UpsertPeer), not a parallel
#   mechanism. It gets its fleet config from a small bare git repo pushed
#   into its own container (go-git supports plain local filesystem paths —
#   no separate git-server container needed).
# - gateway is a disposable container with NICs on both networks, doing its
#   own MASQUERADE + a deliberately short nf_conntrack_udp_timeout (~15s,
#   shorter than WireGuard's 25s PersistentKeepalive) — chosen over Incus's
#   own per-network NAT because that would tune the SHARED HOST's netfilter
#   state; a disposable container keeps it fully scoped and torn down with
#   everything else. Section 4 asserts a UDP datagram actually crosses it and
#   lands with a NAT-translated conntrack entry, per run — that used to be a
#   one-time manual check at authoring time, which is what made #137 so hard
#   to diagnose (see section 2's comment).
# - node0 reaches the internet through home-lan's own ipv4.nat, and IncusOS
#   auto-updates itself on first boot. That is deliberate, not an oversight:
#   confining node0's egress with a network ACL was tried under #137 and
#   breaks the node outright — IncusOS fetches the Incus application from
#   images.linuxcontainers.org during first boot, so with egress blocked
#   Incus never starts and port 8443 never opens. The defence against a
#   moving upstream is therefore to make the assertions version-agnostic
#   (see the endpoint fallback in section 5), not to freeze the version.
# - node0's only change versus #5's topology: one extra static route to
#   wan-sim via the gateway's home-lan address, appended onto the rendered
#   seed after the real seed.Render call (not a production Render feature).
# - The harness (cmd/validate-tunnel-harness) probes node0's Incus from a
#   third container on home-lan, with its own throwaway WireGuard identity
#   appended as a second test-only peer on node0's seed — proving
#   reachability over *a* tunnel, not re-proving NAT traversal (already
#   covered by the webapp<->node0 tunnel check). Creating an instance goes
#   through the real web app's own tunnel instead, via deploy-agent (#100).

set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/validate/lib.sh
. "$ROOT_DIR/scripts/validate/lib.sh"
# shellcheck source=scripts/validate/lib-incus.sh
. "$ROOT_DIR/scripts/validate/lib-incus.sh"

VALIDATE_PROVES="a node's WireGuard tunnel survives a NAT hop and carries provisioning: the web app deploys the first agent over it (#91, #100)"
VALIDATE_GROUP="incus-vm"
VALIDATE_NEEDS="incus go git python3 jq docker pinned-base-images [flasher-tool] [INCUSOS_BASE_IMAGE]"
VALIDATE_DURATION="~13m"
VALIDATE_SUPPORTED_OS="incusos"

validate_parse_args "$@"
default_incusos_base_image
WORK_DIR="$(mktemp -d)"
# Overridable so this can run somewhere other than the devcontainer — notably
# on the Incus host itself, where Incus is a local unix socket and no remote
# named "homelab-host" exists (see #115's CI design). This script already
# targeted "default" (see the #96 note above); the other three now match it.
REMOTE="${VALIDATE_INCUS_REMOTE:-homelab-host}"
PROJECT="${VALIDATE_INCUS_PROJECT:-default}"
LAN_NETWORK="${VALIDATE_INCUS_NETWORK:-home-lan}"
# Bridge network names become real host-level interface names (ip link),
# capped at 15 characters — keep this short.
WAN_NETWORK="valwan-$$"
POOL="default"
MAC="aa:bb:cc:dd:ee:02"
WAN_CIDR="10.200.0.0/24"
WAN_GATEWAY_ADDR="10.200.0.1"

# The LAN side is derived from the bridge itself, just after the prereq gate
# below — see the "LAN addressing" block there.
LAN_ADDR=""
LAN_GATEWAY_ADDR=""
LAN_CIDR=""
STATIC_IP=""

VM_NAME="validate-tunnel-node0-$$"
WRITER_NAME="validate-tunnel-writer-$$"
PROBE_NAME="validate-tunnel-probe-$$"
GATEWAY_NAME="validate-tunnel-gw-$$"
WEBAPP_NAME="validate-tunnel-webapp-$$"
HARNESS_NAME="validate-tunnel-harness-$$"
NAT_SENDER_NAME="validate-tunnel-natsend-$$"
SEED_VOL="validate-tunnel-seeded-img-$$"

BOOTSTRAP_BIN="$WORK_DIR/bootstrap"
WEB_BIN="$WORK_DIR/web"
HARNESS_BIN="$WORK_DIR/validate-tunnel-harness"

# WireGuard UDP port both the webapp and the conntrack-tuning target on the
# gateway care about.
WG_PORT=51820

# shellcheck disable=SC2329 # run by the EXIT trap
cleanup() {
  incus delete --force --project "$PROJECT" "$REMOTE:$VM_NAME" >/dev/null 2>&1
  incus delete --force --project "$PROJECT" "$REMOTE:$WRITER_NAME" >/dev/null 2>&1
  incus delete --force --project "$PROJECT" "$REMOTE:$PROBE_NAME" >/dev/null 2>&1
  incus delete --force --project "$PROJECT" "$REMOTE:$GATEWAY_NAME" >/dev/null 2>&1
  incus delete --force --project "$PROJECT" "$REMOTE:$WEBAPP_NAME" >/dev/null 2>&1
  incus delete --force --project "$PROJECT" "$REMOTE:$HARNESS_NAME" >/dev/null 2>&1
  incus delete --force --project "$PROJECT" "$REMOTE:$NAT_SENDER_NAME" >/dev/null 2>&1
  incus storage volume delete "$REMOTE:$POOL" "$SEED_VOL" --project "$PROJECT" >/dev/null 2>&1
  incus network delete "$REMOTE:$WAN_NETWORK" --project "$PROJECT" >/dev/null 2>&1
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

check() {
  local desc="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    record_pass "$desc"
  else
    record_fail "$desc"
  fi
}

console_log() {
  incus console --project "$PROJECT" "$REMOTE:$VM_NAME" --show-log 2>&1 | tr -d '\0'
}

wait_for_console_text() {
  local needle="$1" timeout_s="$2" waited=0
  while [ "$waited" -lt "$timeout_s" ]; do
    if console_log | grep -qF "$needle"; then
      return 0
    fi
    sleep 5
    waited=$((waited + 5))
  done
  return 1
}

# incus_exec_bg runs a command inside an instance in the background (from
# the host side — the backgrounded `incus exec` process itself, not a
# nohup/disown trick inside the container), logging to logfile, and prints
# the backgrounded PID. Cleanup happens via cleanup_bg_pids (populated by
# the caller) since these aren't real container-level services.
BG_PIDS=()
incus_exec_bg() {
  local logfile="$1"
  shift
  incus exec --project "$PROJECT" "$@" >"$logfile" 2>&1 &
  BG_PIDS+=("$!")
}

# shellcheck disable=SC2329 # run by the EXIT trap
cleanup_bg_pids() {
  for pid in "${BG_PIDS[@]:-}"; do
    kill "$pid" >/dev/null 2>&1
  done
}
trap 'cleanup_bg_pids; cleanup' EXIT

echo "== 0. Hard prerequisites =="
# Preconditions, not assertions — this script's subject is the tunnel, and
# require_flasher_tool in particular is #136: build-image's dependency used to
# fail here as four cascading failures with no diagnostic.
require_cmd incus go git python3 jq docker
require_flasher_tool
require_incus_remote "$REMOTE"
require_incus_network "$REMOTE" "$PROJECT" "$LAN_NETWORK"
require_incus_image "$REMOTE" "$PROJECT" "$VALIDATE_ALPINE_CT"
require_incus_image "$REMOTE" "$PROJECT" "$VALIDATE_ALPINE_VM"
check_prereqs

# LAN addressing, derived from the bridge rather than hardcoded. #132 made the
# network *name* overridable but left its addressing written out literally in
# three places, so pointing this script at any bridge that isn't a
# 192.168.1.0/24 already rendered a fleet.yaml describing a network that didn't
# exist, and left the fleet.yaml and the rendered seed disagreeing about the
# network the node is actually on.
#
# Derived here rather than up with the other config so an unreachable remote
# still gets require_incus_remote's diagnostic instead of an empty variable.
# Assumes a /24, matching the assumption $WAN_GATEWAY_ADDR/24 already makes.
LAN_ADDR="$(incus network get "$REMOTE:$LAN_NETWORK" ipv4.address 2>/dev/null)"
if [ -z "$LAN_ADDR" ] || [ "$LAN_ADDR" = "none" ]; then
  echo "ERROR: network '$LAN_NETWORK' on $REMOTE has no ipv4.address; this script needs a managed IPv4 bridge" >&2
  exit 2
fi
LAN_GATEWAY_ADDR="${LAN_ADDR%/*}"
LAN_CIDR="${LAN_GATEWAY_ADDR%.*}.0/24"
STATIC_IP="${LAN_GATEWAY_ADDR%.*}.202"

echo
echo "== 1. Build the binaries =="
# CGO_ENABLED=0 as for the harness below: besides running here, it is pushed
# into the webapp's Alpine container to init the web app's store (#197).
check "bootstrap CLI builds (CGO_ENABLED=0, it also runs inside Alpine)" \
  bash -c "cd '$ROOT_DIR' && CGO_ENABLED=0 go build -o '$BOOTSTRAP_BIN' ./cmd/bootstrap"
check "web app builds (CGO_ENABLED=0, matching the real Docker image)" \
  bash -c "cd '$ROOT_DIR' && CGO_ENABLED=0 go build -o '$WEB_BIN' ./cmd/web"
# CGO_ENABLED=0 for the same reason as the web app above, and it is not
# cosmetic: this binary is pushed into an Alpine container and executed there.
# A default cgo build requests /lib64/ld-linux-x86-64.so.2, which musl-based
# Alpine does not have, so `incus exec` reports the famously unhelpful
# "Error: Command not found" — for a file that exists and is executable.
# That is why both harness assertions had never passed (#137).
check "validate-tunnel-harness builds (CGO_ENABLED=0, it runs inside Alpine)" \
  bash -c "cd '$ROOT_DIR' && CGO_ENABLED=0 go build -o '$HARNESS_BIN' ./cmd/validate-tunnel-harness"
# deploy-agent's agent, from this tree rather than GHCR's :latest (lib.sh).
check "agent image builds from Dockerfile.agent" build_agent_incus_image "$ROOT_DIR" "$WORK_DIR/agent-image"

if [ ! -x "$BOOTSTRAP_BIN" ] || [ ! -x "$WEB_BIN" ] || [ ! -x "$HARNESS_BIN" ]; then
  echo "ERROR: a required binary didn't build; nothing downstream can be meaningful" >&2
  summary
fi

echo
echo "== 2. NAT-simulation topology: wan-sim network + gateway =="
# home-lan already exists (shared with node-boots-and-trusts-bootstrap-cert.sh); wan-sim is
# this run's own, deleted in cleanup. No ipv4.nat here — the gateway
# container does its own MASQUERADE (see this file's header for why).
#
# ipv6.address=none as well, as home-lan has it (#288). ipv4.nat=false alone
# leaves IPv6 at Incus's defaults: an auto fd42::/64 with ipv6.nat=true, i.e.
# host-NATed IPv6 egress whenever the host has an IPv6 upstream. That quietly
# let the webapp container `apk add git` from wan-sim for months, and broke
# the run the day homelab-host lost IPv6.
check "network '$WAN_NETWORK' created" incus network create "$REMOTE:$WAN_NETWORK" \
  "ipv4.address=$WAN_GATEWAY_ADDR/24" "ipv4.nat=false" "ipv4.dhcp=true" \
  "ipv6.address=none"

check "gateway container launched on $LAN_NETWORK" incus launch "$VALIDATE_ALPINE_CT" "$REMOTE:$GATEWAY_NAME" \
  --project "$PROJECT" --network "$LAN_NETWORK"

check "gateway attached to $WAN_NETWORK" incus config device add --project "$PROJECT" \
  "$REMOTE:$GATEWAY_NAME" eth1 nic network="$WAN_NETWORK"

# A device added after launch isn't picked up automatically (unlike the
# primary NIC present at launch, which DHCPs on first boot) — bring it up
# and request a lease explicitly. Short timeouts: fail fast rather than
# hang if the network's DHCP isn't answering.
check "gateway's wan-sim interface (eth1) configured" bash -c "
  incus exec --project '$PROJECT' '$REMOTE:$GATEWAY_NAME' -- ip link set eth1 up &&
  incus exec --project '$PROJECT' '$REMOTE:$GATEWAY_NAME' -- udhcpc -i eth1 -n -q -t 3 -T 3
"

GATEWAY_LAN_IP=$(incus exec --project "$PROJECT" "$REMOTE:$GATEWAY_NAME" -- \
  sh -c "ip -4 -o addr show eth0 | awk '{print \$4}' | cut -d/ -f1" 2>/dev/null)
GATEWAY_WAN_IP=$(incus exec --project "$PROJECT" "$REMOTE:$GATEWAY_NAME" -- \
  sh -c "ip -4 -o addr show eth1 | awk '{print \$4}' | cut -d/ -f1" 2>/dev/null)
check "gateway has addresses on both networks" bash -c "[ -n '$GATEWAY_LAN_IP' ] && [ -n '$GATEWAY_WAN_IP' ]"

# The gateway's own MASQUERADE + a conntrack UDP timeout tuned below
# WireGuard's PersistentKeepalive interval (25s, see internal/seed.go's
# wireGuardPersistentKeepaliveSeconds) but long enough that one keepalive
# keeps re-arming it — simulating an aggressive home router, so the
# NAT-survival check later is a real proof, not just "traffic crosses two
# bridges".
#
# These used to be one check that ran four setup commands and asserted they
# exited 0. That is the defect #137 was filed for: it could not distinguish a
# broken NAT simulation from a broken tunnel, because it never asserted NAT
# *translates* anything — both present as "handshake never observed". Now each
# setting is read back, and section 4 proves an actual packet traverses.
check "gateway iptables installed" \
  incus exec --project "$PROJECT" "$REMOTE:$GATEWAY_NAME" -- apk add --no-cache iptables
check_eq "gateway forwards IPv4" "1" \
  "$(incus exec --project "$PROJECT" "$REMOTE:$GATEWAY_NAME" -- \
    sh -c "sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1; sysctl -n net.ipv4.ip_forward" 2>/dev/null)"
# Its own check because sysctl -w on a netfilter key can fail in a container
# depending on namespace ownership, and the old chained bash -c hid which of
# the four commands failed.
check_eq "gateway conntrack UDP timeout tuned below the 25s keepalive" "15" \
  "$(incus exec --project "$PROJECT" "$REMOTE:$GATEWAY_NAME" -- \
    sh -c "sysctl -w net.netfilter.nf_conntrack_udp_timeout=15 >/dev/null 2>&1; sysctl -n net.netfilter.nf_conntrack_udp_timeout" 2>/dev/null)"
incus exec --project "$PROJECT" "$REMOTE:$GATEWAY_NAME" -- \
  iptables -t nat -A POSTROUTING -o eth1 -j MASQUERADE >/dev/null 2>&1
check "gateway MASQUERADEs out of eth1" bash -c "
  incus exec --project '$PROJECT' '$REMOTE:$GATEWAY_NAME' -- iptables -t nat -S POSTROUTING |
    grep -qF -- '-A POSTROUTING -o eth1 -j MASQUERADE'
"

echo
echo "== 3. Build the pipeline: gen-cert -> render-seed =="
check "gen-cert exits 0" "$BOOTSTRAP_BIN" gen-cert --output-dir "$WORK_DIR/cert"

cat >"$WORK_DIR/fleet.yaml" <<EOF
kind: Network
name: $LAN_NETWORK
cidr: $LAN_CIDR
gateway: $LAN_GATEWAY_ADDR
dns: [$LAN_GATEWAY_ADDR]
---
kind: Instance
name: node0
mac: $MAC
network: $LAN_NETWORK
static_ip: $STATIC_IP
disk: single
nic: single
security:
  tpm: false
  secure_boot: true
applications: [incus]
---
# For the web app's deploy-agent route (#100): the agent image built from
# this tree, which section 7 imports into node0's own image store, so no
# image.server. render-seed ignores Apps.
kind: App
name: agent
type: agent
replicas: per-node
image:
  alias: $AGENT_IMAGE_ALIAS
EOF

# No WireGuard config yet via the bootstrap CLI — see internal/seed.go and
# docs/Architecture.md's Flow A vs. Flow B: the bootstrap CLI's render-seed
# is node0-bootstrap-only, before any web app (and therefore any tunnel)
# exists. This produces node0's base seed; step 4 below runs the REAL web
# app and re-fetches node0's seed from it (now with WireGuard embedded)
# before build-image, exactly mirroring how steady-state provisioning
# works for every node after node0.
check "render-seed exits 0 (base seed, no WireGuard yet)" "$BOOTSTRAP_BIN" render-seed \
  --file "$WORK_DIR/fleet.yaml" \
  --cert "$WORK_DIR/cert/client.crt" \
  --output-dir "$WORK_DIR/seed-base"
check "incus.yaml rendered" test -f "$WORK_DIR/seed-base/incus.yaml"

echo
echo "== 4. Stand up the real web app on wan-sim, wired to node0's fleet config =="
# A small bare git repo pushed directly into the webapp container's own
# filesystem — go-git (internal/configsync.Syncer) supports plain local
# filesystem paths, so no separate git-server container is needed.
mkdir -p "$WORK_DIR/fleet-repo-src"
cp "$WORK_DIR/fleet.yaml" "$WORK_DIR/fleet-repo-src/fleet.yaml"
check "fleet git repo built" bash -c "
  cd '$WORK_DIR/fleet-repo-src' &&
  git init -q -b main . &&
  git config user.email 'dev@homelab-ops.local' &&
  git config user.name 'node-tunnel-survives-nat' &&
  git add fleet.yaml &&
  git commit -q -m 'node-tunnel-survives-nat fleet' &&
  git clone -q --bare . '$WORK_DIR/fleet-repo.git'
"

# The webapp container starts on home-lan, the only network here with egress,
# installs `git` there, and only then moves to wan-sim — the same pattern as
# the gateway's `apk add iptables` in section 2. Nothing runs `apk` while
# attached to wan-sim, which has no route out over either address family
# (#288; asserted after the NAT probe below).
check "webapp container launched on $LAN_NETWORK" incus launch "$VALIDATE_ALPINE_CT" "$REMOTE:$WEBAPP_NAME" \
  --project "$PROJECT" --network "$LAN_NETWORK"

# git is installed here purely for go-git's benefit: internal/configsync's
# "no git binary needed" guarantee holds for the git://, http(s)://, and
# ssh:// transports it uses in production, but go-git's *local filesystem
# path* transport (this script's own convenience choice, not a production
# concern) shells out to a real `git` binary internally
# (go-git/plumbing/transport/file/client.go) — confirmed while building
# this script. The distroless production image never needs this, and the
# pinned validate-alpine image doesn't ship it. Wait for a home-lan lease
# first so apk doesn't race the first-boot DHCP.
check "webapp git installed (on $LAN_NETWORK)" bash -c "
  for _ in \$(seq 1 20); do
    incus exec --project '$PROJECT' '$REMOTE:$WEBAPP_NAME' -- \
      sh -c 'ip -4 -o addr show eth0 | grep -q inet' && break
    sleep 1
  done &&
  incus exec --project '$PROJECT' '$REMOTE:$WEBAPP_NAME' -- apk add --no-cache git
"

# Stopped, re-pointed and started rather than re-pointed live: on boot the
# primary NIC DHCPs on its new bridge by itself (verified on homelab-host,
# leased on the first poll), whereas whether a live change re-DHCPs is
# unverified — the gateway's hot-added eth1 above needs udhcpc by hand.
# --force because a clean stop of the Alpine container sits out
# Incus's shutdown wait (~50s measured on homelab-host), and apk has already
# exited, so nothing is left unwritten.
check "webapp moved to $WAN_NETWORK" bash -c "
  incus stop --force --project '$PROJECT' '$REMOTE:$WEBAPP_NAME' &&
  incus config device set --project '$PROJECT' '$REMOTE:$WEBAPP_NAME' eth0 network='$WAN_NETWORK' &&
  incus start --project '$PROJECT' '$REMOTE:$WEBAPP_NAME'
"

# The primary NIC DHCPs on boot, but not necessarily instantly — retry rather
# than checking exactly once immediately after the start.
WEBAPP_WAN_IP=""
for _ in $(seq 1 20); do
  WEBAPP_WAN_IP=$(incus exec --project "$PROJECT" "$REMOTE:$WEBAPP_NAME" -- \
    sh -c "ip -4 -o addr show eth0 | awk '{print \$4}' | cut -d/ -f1" 2>/dev/null)
  [ -n "$WEBAPP_WAN_IP" ] && break
  sleep 1
done
check "webapp has a wan-sim address" bash -c "[ -n '$WEBAPP_WAN_IP' ]"

# Prove the NAT simulation actually carries UDP across the gateway, before
# anything depends on it. Section 2 asserts the gateway is *configured*; this
# asserts it *works*, which is the distinction #137 was filed over — a
# silently-broken NAT simulation and a broken WireGuard tunnel both present as
# "handshake never observed", and telling them apart previously meant
# preserving the topology and inspecting it by hand.
#
# Runs here because the sender must sit behind the gateway on home-lan and the
# receiver on wan-sim, which is only true once the webapp container exists —
# and before /web starts, so nothing is competing for the port. A port other
# than $WG_PORT for the same reason.
#
# busybox nc on both ends deliberately: wan-sim is ipv4.nat=false with
# ipv6.address=none and nothing MASQUERADEs for it, so the webapp container
# has no route off its bridge over either address family. IPv4 egress was
# verified absent under #137; IPv6 was not, and was there (#288) — the
# no-global-IPv6 check below now asserts it every run. Anything needing
# `apk add` would hang on mirror timeouts rather than fail cleanly, which is
# why git went in on home-lan above.
NAT_PROBE_PORT=51821
NAT_NONCE="natprobe-$$"
check "NAT probe sender launched behind the gateway" bash -c "
  incus launch '$VALIDATE_ALPINE_CT' '$REMOTE:$NAT_SENDER_NAME' --project '$PROJECT' --network '$LAN_NETWORK' &&
  for _ in \$(seq 1 20); do
    incus exec --project '$PROJECT' '$REMOTE:$NAT_SENDER_NAME' -- \
      sh -c 'ip -4 -o addr show eth0 | grep -q inet' && break
    sleep 1
  done &&
  incus exec --project '$PROJECT' '$REMOTE:$NAT_SENDER_NAME' -- \
    ip route replace default via '$GATEWAY_LAN_IP'
"
# Listener first, in the background, then the datagram. UDP is fire-and-forget:
# if nc isn't bound yet the packet is silently dropped and the check fails for
# the wrong reason, hence the settle.
incus_exec_bg "$WORK_DIR/natprobe-listen.log" "$REMOTE:$WEBAPP_NAME" -- \
  sh -c "nc -u -l -p $NAT_PROBE_PORT >/tmp/natprobe.out"
sleep 2
incus exec --project "$PROJECT" "$REMOTE:$NAT_SENDER_NAME" -- \
  sh -c "echo $NAT_NONCE | nc -u -w2 $WEBAPP_WAN_IP $NAT_PROBE_PORT" >/dev/null 2>&1
sleep 2
check "a UDP datagram traverses the gateway to wan-sim" bash -c "
  incus exec --project '$PROJECT' '$REMOTE:$WEBAPP_NAME' -- \
    grep -qF '$NAT_NONCE' /tmp/natprobe.out
"
# Delivery alone would also pass if the gateway merely *routed* between two
# bridges. What makes it NAT is the reply-direction destination being the
# gateway's own wan-sim address rather than the sender's home-lan one — i.e.
# the source really was rewritten on the way out.
check "the gateway NAT-translated it (conntrack reply dst is the gateway's wan-sim address)" bash -c "
  incus exec --project '$PROJECT' '$REMOTE:$GATEWAY_NAME' -- \
    grep -F 'dport=$NAT_PROBE_PORT' /proc/net/nf_conntrack |
    grep -qF 'dst=$GATEWAY_WAN_IP'
"
incus delete --force --project "$PROJECT" "$REMOTE:$NAT_SENDER_NAME" >/dev/null 2>&1

# wan-sim must hand out no IPv6 at all (#288): a global address here means
# the bridge has IPv6 — and, at Incus's defaults, host-NATed IPv6 egress — so
# any egress dependency would pass only on hosts with an IPv6 upstream. Placed
# after the NAT probe, seconds after the container came up on wan-sim, so a
# SLAAC address from a router advertisement would already have landed: the
# check can't pass by running before one arrives. The exit status rides along
# so that a failed `incus exec` (empty output) can't pass for "no addresses";
# on failure the addresses found are printed.
check_eq "webapp has no global IPv6 address on $WAN_NETWORK" "rc=0" \
  "$(incus exec --project "$PROJECT" "$REMOTE:$WEBAPP_NAME" -- \
    ip -6 -o addr show scope global 2>&1; echo "rc=$?")"

# git is already in the container (installed on home-lan above), so this is
# only the files: the bare repo go-git clones from, the web binary and the
# cert, the bootstrap CLI that inits its store, and its deployment config
# directory holding the tunnel's identity, secrets/wireguard.key, which the
# web app needs with WIREGUARD_ENDPOINT set (#197).
compose_web_identity "$WORK_DIR/webdeploy"
check "webapp fleet repo + binaries + cert + identity pushed" bash -c "
  incus file push -r --project '$PROJECT' '$WORK_DIR/fleet-repo.git' '$REMOTE:$WEBAPP_NAME/root/' &&
  incus file push --project '$PROJECT' '$WEB_BIN' '$REMOTE:$WEBAPP_NAME/web' --mode=0755 &&
  incus file push --project '$PROJECT' '$BOOTSTRAP_BIN' '$REMOTE:$WEBAPP_NAME/bootstrap' --mode=0755 &&
  incus file push --project '$PROJECT' '$WORK_DIR/cert/client.crt' '$REMOTE:$WEBAPP_NAME/root/client.crt' &&
  incus exec --project '$PROJECT' '$REMOTE:$WEBAPP_NAME' -- mkdir -p -m 0700 /root/webdeploy/secrets &&
  incus file push --project '$PROJECT' '$WORK_DIR/webdeploy/secrets/wireguard.key' '$REMOTE:$WEBAPP_NAME/root/webdeploy/secrets/wireguard.key' --mode=0600
"

echo "Starting the real web app (WIREGUARD_ENDPOINT=$WEBAPP_WAN_IP:$WG_PORT) ..."
# The host listener, bound to the container's localhost, is plain HTTP by its
# own second opt-in (API_HOST_PLAIN_HTTP, #397), so wget reaches it with no
# operator cert. The tunnel API serves TLS and requires client.crt's cert.
incus_exec_bg "$WORK_DIR/webapp.log" "$REMOTE:$WEBAPP_NAME" -- env \
  API_HOST_LISTEN_ADDR=127.0.0.1:8080 \
  API_HOST_PLAIN_HTTP=true \
  STORE_PATH=/root/store.db \
  CLIENT_CERT_PATH=/root/client.crt \
  CONFIG_REPO_URL=/root/fleet-repo.git \
  CONFIG_REPO_PRIVATE=true \
  CONFIG_SYNC_INTERVAL=5s \
  DEPLOYMENT_CONFIG_DIR=/root/webdeploy \
  WIREGUARD_ENDPOINT="$WEBAPP_WAN_IP:$WG_PORT" \
  WIREGUARD_PORT="$WG_PORT" \
  /web

# The store is locked after every start until init (#197); the background
# sync waits for it.
# shellcheck disable=SC2329 # run by store_init_with
webapp_exec() { incus exec --project "$PROJECT" "$REMOTE:$WEBAPP_NAME" -- "$@"; }
store_init_with "web app store initialized (bootstrap api init)" 15 2 /root/store.key /bootstrap webapp_exec \
  --url http://127.0.0.1:8080

echo "Waiting up to 30s for the web app to sync and assign node0 a tunnel_ip ..."
NODE_TUNNEL_IP=""
APP_PUBLIC_KEY=""
for _ in $(seq 1 15); do
  resp=$(incus exec --project "$PROJECT" "$REMOTE:$WEBAPP_NAME" -- \
    wget -qO- http://127.0.0.1:8080/instances 2>/dev/null)
  NODE_TUNNEL_IP=$(echo "$resp" | grep -o '"TunnelIP":"[^"]*"' | head -1 | cut -d'"' -f4)
  if [ -n "$NODE_TUNNEL_IP" ]; then
    break
  fi
  sleep 2
done
if [ -n "$NODE_TUNNEL_IP" ]; then
  record_pass "web app synced and assigned node0 tunnel_ip $NODE_TUNNEL_IP"
else
  record_fail "web app synced and assigned node0 a tunnel_ip (webapp.log: $(tail -5 "$WORK_DIR/webapp.log" 2>/dev/null))"
fi

echo
echo "== 5. Boot node0 with the real WireGuard-enabled seed and confirm the tunnel =="
# Every check the else-branch below records, in order and worded identically.
# They have to match: skip_check and record_pass/record_fail both feed the same
# tally, so a skip label that doesn't correspond to a real check makes the
# summary describe a run that never happened — and a check with no skip entry
# silently shrinks the total when the branch is skipped.
_vm_checks=(
  "fetched WireGuard-enabled seed from the real web app"
  "all four seed files extracted from the web app's response"
  "web app's WireGuard public key present in node0's seed"
  "harness identity generated"
  "wan-sim route + harness test peer appended to network.yaml"
  "build-image exits 0"
  "seed .img streamed onto $REMOTE as a block volume"
  "VM created with empty disk + seeded image as install media"
  "VM installs IncusOS from the seeded image"
  "probe instance ready on $LAN_NETWORK"
  "node0's WireGuard tunnel to the webapp shows a completed handshake"
  "node0's own wg0 public key and listening port read from the node"
  "harness container launched on $LAN_NETWORK"
  "harness binary + key pushed"
  "node0's Incus API reachable through a real WireGuard tunnel (10.100.0.0/24), not just the LAN"
  "the tree's agent image is imported into node0 as $AGENT_IMAGE_ALIAS"
  "POST /instances/node0/deploy-agent creates agent-node0-g0 over the web app's tunnel (201)"
  "agent-node0-g0 runs with incus-socket and publishes its registry keys through it"
  "a repeat deploy-agent gets 409: node0 no longer trusts the spent bootstrap credential"
)
if ! have_env_file INCUSOS_BASE_IMAGE; then
  # Base image absent: says nothing about the tunnel.
  for _desc in "${_vm_checks[@]}"; do
    skip_check "$_desc" base-image "$(base_image_skip_reason)"
  done
elif [ -z "$NODE_TUNNEL_IP" ]; then
  # Distinct from the case above: this isn't a missing prerequisite, it's a
  # cascade from step 4's already-recorded failure. Tagged separately so
  # --strict promotes it (the run is red regardless) and so the output doesn't
  # imply the operator forgot to supply something.
  for _desc in "${_vm_checks[@]}"; do
    skip_check "$_desc" upstream "web app never assigned node0 a tunnel_ip, see step 4"
  done
else
  # Fetch node0's seed from the REAL running web app — now with WireGuard
  # config + the bootstrap cert embedded, unlike step 3's base seed. Then
  # append this run's two test-only additions the real seed.Render never
  # produces itself: the extra wan-sim route, and the harness's second
  # test peer (added below, after the harness has a keypair).
  check "fetched WireGuard-enabled seed from the real web app" bash -c "
    incus exec --project '$PROJECT' '$REMOTE:$WEBAPP_NAME' -- \
      wget -qO- --post-data='' http://127.0.0.1:8080/instances/node0/seed > '$WORK_DIR/node0-seed.json'
  "
  mkdir -p "$WORK_DIR/seed"
  python3 - "$WORK_DIR/node0-seed.json" "$WORK_DIR/seed" <<'PYEOF'
import json, sys, pathlib
data = json.load(open(sys.argv[1]))
out = pathlib.Path(sys.argv[2])
(out / "install.yaml").write_text(data["install_yaml"])
(out / "network.yaml").write_text(data["network_yaml"])
(out / "applications.yaml").write_text(data["applications_yaml"])
(out / "incus.yaml").write_text(data["incus_yaml"])
PYEOF
  check "all four seed files extracted from the web app's response" bash -c "
    test -s '$WORK_DIR/seed/install.yaml' && test -s '$WORK_DIR/seed/network.yaml' &&
    test -s '$WORK_DIR/seed/applications.yaml' && test -s '$WORK_DIR/seed/incus.yaml'
  "

  # Read from the rendered YAML, not the JSON envelope. /instances/{name}/seed
  # returns compact JSON whose *values* are YAML documents, so the web app's
  # key appears as `public_key: <base64>` (YAML), never as `"public_key": "..."`
  # (JSON). The old JSON-shaped grep therefore matched nothing on every run
  # this script has ever had, leaving APP_PUBLIC_KEY empty — and nothing
  # noticed, because the handshake check below only ever grepped for the
  # *string* and an empty key made its pattern vacuous. That is the third
  # distinct reason #137's three assertions failed.
  #
  # Taken before patch-seed appends the harness's test peer, so the first
  # public_key in the file is unambiguously the web app's.
  APP_PUBLIC_KEY=$(awk '/^ *public_key:/ {print $2; exit}' "$WORK_DIR/seed/network.yaml")
  check "web app's WireGuard public key present in node0's seed" bash -c "[ -n '$APP_PUBLIC_KEY' ]"

  # Harness identity + this run's two validate-script-only seed additions
  # (route to wan-sim via the gateway, and the harness as a second trusted
  # peer) — see this file's header for why these are test-only, not
  # production seed.Render features.
  HARNESS_PUBLIC_KEY=$("$HARNESS_BIN" -mode=genkey -private-key-file="$WORK_DIR/harness.key")
  check "harness identity generated" bash -c "[ -n '$HARNESS_PUBLIC_KEY' ]"

  # Patches network.yaml in place using the exact vendored types
  # internal/seed renders with (see cmd/validate-tunnel-harness's patch-seed
  # mode) — no Python/PyYAML dependency, and byte-compatible with what
  # IncusOS actually parses.
  check "wan-sim route + harness test peer appended to network.yaml" "$HARNESS_BIN" -mode=patch-seed \
    -network-yaml="$WORK_DIR/seed/network.yaml" \
    -add-route-to="$WAN_CIDR" -add-route-via="$GATEWAY_LAN_IP" \
    -add-peer-public-key="$HARNESS_PUBLIC_KEY" -add-peer-allowed-ip=10.100.0.254/32

  check "build-image exits 0" "$BOOTSTRAP_BIN" build-image \
    --seed-dir "$WORK_DIR/seed" \
    --image "$INCUSOS_BASE_IMAGE" \
    --output "$WORK_DIR/node0.img"

  img_bytes=$(stat -c%s "$WORK_DIR/node0.img")
  vol_gib=$(((img_bytes + (1 << 30) - 1) / (1 << 30)))

  check "seed .img streamed onto $REMOTE as a block volume" bash -c "
    set -eu
    incus storage volume create '$REMOTE:$POOL' '$SEED_VOL' --type=block size=${vol_gib}GiB --project '$PROJECT' &&
    incus launch '$VALIDATE_ALPINE_VM' '$REMOTE:$WRITER_NAME' --vm --project '$PROJECT' \
      --network '$LAN_NETWORK' --storage '$POOL' \
      -c security.secureboot=false -c limits.cpu=1 -c limits.memory=512MiB &&
    incus config device add '$REMOTE:$WRITER_NAME' raw-disk disk pool='$POOL' source='$SEED_VOL' --project '$PROJECT' &&
    for _ in \$(seq 1 30); do
      incus exec --project '$PROJECT' '$REMOTE:$WRITER_NAME' -- true >/dev/null 2>&1 && break
      sleep 2
    done &&
    writer_dev=\$(incus exec --project '$PROJECT' '$REMOTE:$WRITER_NAME' -- \
      sh -c \"awk '\\\$4 ~ /^sd[a-z]+\\\$/ && \\\$4 != \\\"sda\\\" {print \\\$4}' /proc/partitions\" | head -1) &&
    [ -n \"\$writer_dev\" ] &&
    cat '$WORK_DIR/node0.img' | incus exec --project '$PROJECT' '$REMOTE:$WRITER_NAME' -- dd of=/dev/\$writer_dev bs=4M &&
    incus delete --force --project '$PROJECT' '$REMOTE:$WRITER_NAME'
  "

  check "VM created with empty disk + seeded image as install media" bash -c "
    incus init --empty --vm --project '$PROJECT' '$REMOTE:$VM_NAME' \
      -c security.secureboot=false -c limits.cpu=2 -c limits.memory=2GiB \
      --storage '$POOL' -d root,size=50GiB &&
    incus config device add --project '$PROJECT' '$REMOTE:$VM_NAME' install-media disk pool='$POOL' source='$SEED_VOL' boot.priority=10 &&
    incus config device add --project '$PROJECT' '$REMOTE:$VM_NAME' eth0 nic network='$LAN_NETWORK' hwaddr='$MAC' &&
    incus start --project '$PROJECT' '$REMOTE:$VM_NAME'
  "

  echo "Waiting up to 5 minutes for the install to complete ..."
  if wait_for_console_text "successfully installed" 300; then
    record_pass "VM installs IncusOS from the seeded image"
    incus stop --project "$PROJECT" "$REMOTE:$VM_NAME" --force >/dev/null 2>&1
    incus config device remove --project "$PROJECT" "$REMOTE:$VM_NAME" install-media >/dev/null 2>&1
    incus start --project "$PROJECT" "$REMOTE:$VM_NAME" >/dev/null 2>&1
  else
    record_fail "VM installs IncusOS from the seeded image"
  fi

  echo "Waiting up to 3 minutes for node0's WireGuard tunnel to the webapp to come up (checked via node0's own IncusOS network state) ..."
  # LAN-side probe, exactly like #5, for querying node0's own IncusOS
  # network state — this is a different check than "Incus reachable over
  # the tunnel" below: it confirms the HANDSHAKE happened at all, from the
  # LAN side which we already know is reachable.
  #
  # The probe only fetches; parsing happens host-side with jq. The old check
  # grepped the whole response body for two strings independently, which is a
  # #129-class false pass: the web app's public key appears in the *config*
  # stanza whether or not any traffic ever flowed, and `latest_handshake`
  # appears if ANY peer has handshaked — including the harness's own test peer.
  # Both could match with the webapp tunnel completely dead.
  check "probe instance ready on $LAN_NETWORK" bash -c "
    set -eu
    incus launch '$VALIDATE_ALPINE_CT' '$REMOTE:$PROBE_NAME' --project '$PROJECT' --network '$LAN_NETWORK' --storage '$POOL' &&
    for _ in \$(seq 1 15); do
      incus exec --project '$PROJECT' '$REMOTE:$PROBE_NAME' -- apk add --no-cache curl >/dev/null 2>&1 && break
      sleep 2
    done &&
    incus exec --project '$PROJECT' '$REMOTE:$PROBE_NAME' -- sh -c 'command -v curl' &&
    incus file push '$WORK_DIR/cert/client.crt' '$REMOTE:$PROBE_NAME/root/client.crt' --project '$PROJECT' &&
    incus file push '$WORK_DIR/cert/client.key' '$REMOTE:$PROBE_NAME/root/client.key' --project '$PROJECT'
  "

  # IncusOS moved this endpoint from /1.0/... to /os/1.0/... — 202606201302
  # serves the former, 202607060039 the latter. The script only ever asked for
  # the old one, so on a node that had auto-updated it got a 404 and reported
  # "handshake never observed", which is how #137 presented. Ask for both and
  # use whichever answers, so the assertion tracks the tunnel rather than
  # whichever IncusOS release the operator's base image happens to be.
  node_net_state() {
    local path
    for path in /os/1.0/system/network /1.0/system/network; do
      local body
      body=$(incus exec --project "$PROJECT" "$REMOTE:$PROBE_NAME" -- \
        curl --cert /root/client.crt --key /root/client.key -k -s \
        "https://$STATIC_IP:8443$path" 2>/dev/null)
      if [ -n "$body" ] && ! grep -q '"error_code":404' <<<"$body"; then
        printf '%s' "$body"
        return 0
      fi
    done
    return 1
  }

  # wg0's address exactly as the real web app rendered it into the seed. The
  # state API cannot show the prefix length (see this file's header) and the
  # prefix length is the whole of #157, so a red reachability check reports
  # the seed instead of a state field that could not distinguish the two.
  # Deliberately extracts one line: the stanza wholesale would put the node's
  # WireGuard private key into the run log.
  seeded_wg0_address() {
    sed -n '/^wireguard:/,$p' "$WORK_DIR/seed/network.yaml" 2>/dev/null |
      sed -n '/addresses:/{n;s/^ *- */wg0 as seeded: /p;q;}'
  }

  # The peer is matched by public key and then asked for its own
  # latest_handshake. IncusOS omits that field entirely until a handshake
  # actually completes — verified live against both peers on a running node,
  # where the webapp peer had it and the never-contacted harness peer did not.
  handshake_seen=false
  last_peer=""
  for _ in $(seq 1 36); do
    net_state=$(node_net_state)
    last_peer=$(jq -c --arg k "$APP_PUBLIC_KEY" \
      '.metadata.state.interfaces.wg0.wireguard.peers[]? | select(.public_key == $k)' \
      <<<"$net_state" 2>/dev/null)
    if [ -n "$last_peer" ] && jq -e '(.latest_handshake // "") != ""' <<<"$last_peer" >/dev/null 2>&1; then
      handshake_seen=true
      break
    fi
    sleep 5
  done
  if "$handshake_seen"; then
    record_pass "node0's WireGuard tunnel to the webapp shows a completed handshake"
  else
    # Report what was actually seen. #137 took a preserved live topology and
    # manual inspection to diagnose; the peer stanza and the tail of the
    # console are what that inspection turned out to need.
    record_fail "node0's WireGuard tunnel to the webapp shows a completed handshake" \
      "no handshake within 3 minutes; webapp peer stanza: ${last_peer:-<peer $APP_PUBLIC_KEY absent from wg0>}; console tail: $(console_log | tail -20 | tr '\n' '|')"
  fi

  echo
  echo "== 6. Prove reachability over a tunnel via the harness =="
  # The tunnel is a userspace network stack with no host-level route to it
  # — nothing outside the process that owns it can dial through it, and
  # there's deliberately no general HTTP route exposing the real webapp's
  # own tunnel (see docs/Roadmap.md #91's scope decision; section 7's
  # deploy-agent does one specific thing over it). So the reachability check
  # below runs from the harness's own, separate tunnel instead — registered as a
  # second trusted peer on node0's seed back in step 5. This still proves
  # "Incus reachable over a real WireGuard tunnel to node0", the mechanism
  # in question; NAT survival specifically was already proven by the
  # webapp<->node0 handshake check above, which is the pair that actually
  # crosses the gateway (the harness sits on home-lan, L2-adjacent to
  # node0, by design — see this file's header).
  # node0's *own* wg0 identity, read off the node rather than assumed. Both
  # values were previously missing, and between them are why these two checks
  # had never passed since #91 (see docs/Decisions.md §23):
  #
  #  - the public key: the harness was handed $APP_PUBLIC_KEY, which is the
  #    *web app's* key. The harness's peer is node0, whose wg0 key is a
  #    different one entirely, so it was trusting the wrong identity.
  #  - the listening port: node0's seed sets no `port` for wg0, so IncusOS
  #    binds a random one. Nothing can initiate to node0 without reading it.
  _wg=$(node_net_state | jq -r '.metadata.state.interfaces.wg0.wireguard // empty' 2>/dev/null)
  NODE_WG_PUBKEY=$(jq -r '.public_key // empty' <<<"$_wg" 2>/dev/null)
  NODE_WG_PORT=$(jq -r '.listening_port // empty' <<<"$_wg" 2>/dev/null)
  check "node0's own wg0 public key and listening port read from the node" bash -c \
    "[ -n '$NODE_WG_PUBKEY' ] && [ -n '$NODE_WG_PORT' ]"

  # The DHCP wait matters: the harness dials node0 the moment it starts, and
  # an interface without a lease yet has no route to home-lan, which surfaces
  # as `sendmmsg: network is unreachable` from inside WireGuard's own
  # handshake — a message that reads like a tunnel fault rather than a
  # container that isn't up yet. Every other container here already waits;
  # this one didn't, and nothing noticed while the binary couldn't execute.
  check "harness container launched on $LAN_NETWORK" bash -c "
    incus launch '$VALIDATE_ALPINE_CT' '$REMOTE:$HARNESS_NAME' --project '$PROJECT' --network '$LAN_NETWORK' &&
    for _ in \$(seq 1 20); do
      incus exec --project '$PROJECT' '$REMOTE:$HARNESS_NAME' -- \
        sh -c 'ip -4 -o addr show eth0 | grep -q inet' && break
      sleep 1
    done &&
    incus exec --project '$PROJECT' '$REMOTE:$HARNESS_NAME' -- \
      sh -c 'ip -4 -o addr show eth0 | grep -q inet'
  "
  check "harness binary + key pushed" bash -c "
    incus file push --project '$PROJECT' '$HARNESS_BIN' '$REMOTE:$HARNESS_NAME/harness' --mode=0755 &&
    incus file push --project '$PROJECT' '$WORK_DIR/harness.key' '$REMOTE:$HARNESS_NAME/harness.key'
  "

  echo "Running the harness's probe mode against node0 ($NODE_TUNNEL_IP:8443) over its own tunnel ..."
  if incus exec --project "$PROJECT" "$REMOTE:$HARNESS_NAME" -- \
    /harness -mode=probe \
      -private-key-file=/harness.key \
      -local-addr=10.100.0.254 \
      -peer-public-key="$NODE_WG_PUBKEY" \
      -peer-tunnel-ip="$NODE_TUNNEL_IP" \
      -peer-endpoint="$STATIC_IP:$NODE_WG_PORT" \
      -node-addr="$NODE_TUNNEL_IP:8443" \
      -timeout=60s >"$WORK_DIR/harness-probe.log" 2>&1; then
    record_pass "node0's Incus API reachable through a real WireGuard tunnel (10.100.0.0/24), not just the LAN"
  else
    # node0's view of the harness peer separates "the handshake never
    # happened" from "it handshaked but no IP traffic came back", which are
    # different faults with the same symptom at the HTTP layer. The seeded
    # address then separates the latter into "the seed didn't carry the
    # overlay-width prefix" and "it did, and that wasn't enough" — the state
    # API cannot answer that, per this file's header.
    record_fail "node0's Incus API reachable through a real WireGuard tunnel (10.100.0.0/24), not just the LAN" \
      "$(tail -5 "$WORK_DIR/harness-probe.log" 2>/dev/null | tr '\n' '|') node0's view of the harness peer: $(node_net_state | jq -c --arg k "$HARNESS_PUBLIC_KEY" '.metadata.state.interfaces.wg0.wireguard.peers[]? | select(.public_key == $k)' 2>/dev/null); $(seeded_wg0_address)"
  fi

  echo
  echo "== 7. Deploy the first agent through the real web app's route (#100) =="
  # The route mints nothing new: node0's bootstrap credential was minted by
  # the live SyncOnce loop in step 4 and seeded into node0. It dials node0
  # through the web app's own tunnel, the pair proven above to cross the
  # NAT, and CreateInstance revokes the credential afterwards. The call
  # blocks while node0 creates the agent from its image, hence -T.
  #
  # CONFIG_REPO_URL is the web app's local bare-repo path, which the agent
  # can't clone; it logs and retries, and its heartbeat writes the registry
  # keys asserted below either way.
  # The image goes in over the LAN, from section 5's probe with the
  # break-glass cert: the web app's credential is the thing under test, and
  # spending it on an import would leave nothing for the route.
  check "the tree's agent image is imported into node0 as $AGENT_IMAGE_ALIAS" \
    import_agent_incus_image "$REMOTE" "$PROJECT" "$PROBE_NAME" "$STATIC_IP" "$WORK_DIR/agent-image"

  deploy_agent_route() {
    incus exec --project "$PROJECT" "$REMOTE:$WEBAPP_NAME" -- \
      wget -S -T 600 -qO- --post-data='' http://127.0.0.1:8080/instances/node0/deploy-agent 2>&1
  }
  deploy_resp=$(deploy_agent_route)
  if grep -q 'HTTP/1.1 201' <<<"$deploy_resp" && grep -qF '"instance":"agent-node0-g0"' <<<"$deploy_resp"; then
    record_pass "POST /instances/node0/deploy-agent creates agent-node0-g0 over the web app's tunnel (201)"
  else
    record_fail "POST /instances/node0/deploy-agent creates agent-node0-g0 over the web app's tunnel (201)" \
      "$(tr '\n' '|' <<<"$deploy_resp") webapp log tail: $(tail -5 "$WORK_DIR/webapp.log" 2>/dev/null | tr '\n' '|')"
  fi

  check_agent_registered "$REMOTE" "$PROJECT" "$PROBE_NAME" "$STATIC_IP" agent-node0-g0

  # The route lists node0's instances before creating, with the same
  # credential; node0 answering 403 to that list is what proves the revoke.
  repeat_resp=$(deploy_agent_route)
  if grep -q 'HTTP/1.1 409' <<<"$repeat_resp"; then
    record_pass "a repeat deploy-agent gets 409: node0 no longer trusts the spent bootstrap credential"
  else
    record_fail "a repeat deploy-agent gets 409: node0 no longer trusts the spent bootstrap credential" \
      "$(tr '\n' '|' <<<"$repeat_resp")"
  fi
fi

echo
summary
