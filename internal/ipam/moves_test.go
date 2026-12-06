package ipam

import (
	"errors"
	"net/netip"
	"reflect"
	"testing"

	"github.com/ehharvey/homelab-ops/internal/config"
)

// moveNetwork is 10.0.0.0/24, gateway .1, with both ranges written: nodes
// draw from the static range .10-.20 in off, proxy and reservations, and
// from the pool .100-.200 in full.
func moveNetwork(mode config.DHCPMode) config.Network {
	return config.Network{
		Name:              "lan",
		CIDR:              netip.MustParsePrefix("10.0.0.0/24"),
		Gateway:           netip.MustParseAddr("10.0.0.1"),
		DHCPExcludedRange: rng("10.0.0.10", "10.0.0.20"),
		DHCP:              config.DHCP{Mode: mode, Pool: rng("10.0.0.100", "10.0.0.200")},
	}
}

// twoNodes is two auto-assigned instances on lan, as the fleet YAML has them.
func twoNodes() []config.Instance {
	return []config.Instance{{Name: "node0", Network: "lan"}, {Name: "node1", Network: "lan"}}
}

// resync assigns twoNodes-shaped instances against before, then again
// against after with the first run as the prior snapshot, and returns the
// second run's moves and instances.
func resync(t *testing.T, before, after config.Network, instances func() []config.Instance) ([]Move, []config.Instance) {
	t.Helper()
	prior := instances()
	if mv, err := Assign([]config.Network{before}, prior, nil); err != nil || mv != nil {
		t.Fatalf("first Assign = (%v, %v), want no moves and no error", mv, err)
	}
	next := instances()
	mv, err := Assign([]config.Network{after}, next, prior)
	if err != nil {
		t.Fatalf("second Assign: %v", err)
	}
	return mv, next
}

func move(name, from, to string) Move {
	return Move{Instance: name, Network: "lan", From: netip.MustParseAddr(from), To: netip.MustParseAddr(to)}
}

// TestAssignReportsMovesOnFullFlip: flipping dhcp.mode to or from full
// moves the node range between dhcp_excluded_range and dhcp.pool, so every
// auto-assigned node moves (trigger 1, #632).
func TestAssignReportsMovesOnFullFlip(t *testing.T) {
	t.Run("off to full", func(t *testing.T) {
		mv, _ := resync(t, moveNetwork(config.DHCPOff), moveNetwork(config.DHCPFull), twoNodes)
		want := []Move{move("node0", "10.0.0.10", "10.0.0.100"), move("node1", "10.0.0.11", "10.0.0.101")}
		if !reflect.DeepEqual(mv, want) {
			t.Errorf("moves = %v, want %v", mv, want)
		}
	})
	t.Run("full to reservations", func(t *testing.T) {
		mv, _ := resync(t, moveNetwork(config.DHCPFull), moveNetwork(config.DHCPReservations), twoNodes)
		want := []Move{move("node0", "10.0.0.100", "10.0.0.10"), move("node1", "10.0.0.101", "10.0.0.11")}
		if !reflect.DeepEqual(mv, want) {
			t.Errorf("moves = %v, want %v", mv, want)
		}
	})
}

// TestAssignReportsNoMovesAmongStaticRangeModes: off, proxy and
// reservations all draw from the static range, so flipping among them
// moves nobody.
func TestAssignReportsNoMovesAmongStaticRangeModes(t *testing.T) {
	modes := []config.DHCPMode{config.DHCPOff, config.DHCPProxy, config.DHCPReservations}
	for _, from := range modes {
		for _, to := range modes {
			if from == to {
				continue
			}
			t.Run(string(from)+" to "+string(to), func(t *testing.T) {
				mv, got := resync(t, moveNetwork(from), moveNetwork(to), twoNodes)
				if len(mv) != 0 {
					t.Errorf("moves = %v, want none", mv)
				}
				if want := addrs("10.0.0.10", "10.0.0.11"); got[0].StaticIP != want[0] || got[1].StaticIP != want[1] {
					t.Errorf("assigned %v, %v, want %v", got[0].StaticIP, got[1].StaticIP, want)
				}
			})
		}
	}
}

// TestAssignReportsMovesOnShrunkRange: moving or shrinking the node range
// strands the nodes outside it (trigger 2). The node still inside keeps its
// address and isn't reported.
func TestAssignReportsMovesOnShrunkRange(t *testing.T) {
	before := moveNetwork(config.DHCPOff)
	after := before
	after.DHCPExcludedRange = rng("10.0.0.11", "10.0.0.20")
	mv, got := resync(t, before, after, twoNodes)
	if want := []Move{move("node0", "10.0.0.10", "10.0.0.12")}; !reflect.DeepEqual(mv, want) {
		t.Errorf("moves = %v, want %v", mv, want)
	}
	if got[1].StaticIP != netip.MustParseAddr("10.0.0.11") {
		t.Errorf("node1 = %v, want its prior 10.0.0.11", got[1].StaticIP)
	}
}

// TestAssignReportsMoveOnCarvedDNSAddress: a new in-cidr dns address is
// carved out of the node range, so the node holding it moves (trigger 3).
func TestAssignReportsMoveOnCarvedDNSAddress(t *testing.T) {
	before := moveNetwork(config.DHCPOff)
	after := before
	after.DNS = []netip.Addr{netip.MustParseAddr("10.0.0.11")}
	mv, _ := resync(t, before, after, twoNodes)
	if want := []Move{move("node1", "10.0.0.11", "10.0.0.12")}; !reflect.DeepEqual(mv, want) {
		t.Errorf("moves = %v, want %v", mv, want)
	}
}

// TestAssignReportsNoMovesOnResync: an unchanged network, an added node and
// a removed one move nobody.
func TestAssignReportsNoMovesOnResync(t *testing.T) {
	n := moveNetwork(config.DHCPOff)
	mv, _ := resync(t, n, n, twoNodes)
	if len(mv) != 0 {
		t.Errorf("unchanged re-sync: moves = %v, want none", mv)
	}
	mv, _ = resync(t, n, n, func() []config.Instance {
		return []config.Instance{{Name: "new", Network: "lan"}, {Name: "node0", Network: "lan"}}
	})
	if len(mv) != 0 {
		t.Errorf("re-sync with an added node: moves = %v, want none", mv)
	}
}

// TestAssignMovesExcludeNonAutoAndNetworkChanges: a node the operator pins
// with an explicit static_ip, or moves to another network, wasn't moved by
// IPAM, and a first sync (no prior) has nothing to move from.
func TestAssignMovesExcludeNonAutoAndNetworkChanges(t *testing.T) {
	other := config.Network{Name: "other", CIDR: netip.MustParsePrefix("10.9.0.0/24"), DHCPExcludedRange: rng("10.9.0.10", "10.9.0.20")}
	networks := []config.Network{moveNetwork(config.DHCPOff), other}
	prior := []config.Instance{
		{Name: "node0", Network: "lan", StaticIP: netip.MustParseAddr("10.0.0.10")},
		{Name: "node1", Network: "lan", StaticIP: netip.MustParseAddr("10.0.0.11")},
	}
	instances := []config.Instance{
		{Name: "node0", Network: "lan", StaticIP: netip.MustParseAddr("10.0.0.15")},
		{Name: "node1", Network: "other"},
	}
	mv, err := Assign(networks, instances, prior)
	if err != nil {
		t.Fatalf("Assign: %v", err)
	}
	if len(mv) != 0 {
		t.Errorf("moves = %v, want none", mv)
	}

	if mv, err := Assign(networks, twoNodes(), nil); err != nil || len(mv) != 0 {
		t.Errorf("first sync: Assign = (%v, %v), want no moves", mv, err)
	}
}

// TestAssignReportsMovesAlongsideError: the moves made before a failure are
// still reported with it.
func TestAssignReportsMovesAlongsideError(t *testing.T) {
	before := moveNetwork(config.DHCPOff)
	after := before
	after.DHCPExcludedRange = rng("10.0.0.15", "10.0.0.15")
	prior := []config.Instance{
		{Name: "node0", Network: "lan", StaticIP: netip.MustParseAddr("10.0.0.10")},
		{Name: "node1", Network: "lan", StaticIP: netip.MustParseAddr("10.0.0.11")},
	}
	mv, err := Assign([]config.Network{after}, twoNodes(), prior)
	if !errors.Is(err, ErrPoolExhausted) {
		t.Fatalf("Assign err = %v, want ErrPoolExhausted", err)
	}
	if want := []Move{move("node0", "10.0.0.10", "10.0.0.15")}; !reflect.DeepEqual(mv, want) {
		t.Errorf("moves = %v, want %v", mv, want)
	}
}
