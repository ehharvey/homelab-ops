package ipam

import (
	"errors"
	"net/netip"
	"runtime"
	"testing"

	"github.com/ehharvey/homelab-ops/internal/config"
)

// rng is a small helper for building a config.Range from two address strings.
func rng(start, end string) config.Range {
	return config.Range{Start: netip.MustParseAddr(start), End: netip.MustParseAddr(end)}
}

// usableIPs is every address auto-assignment may draw from p, in order. Only
// tests walk the whole range: in full mode with no range written it is the
// whole cidr, which Assign never materialises.
func usableIPs(p *NetworkPool) []netip.Addr {
	var out []netip.Addr
	c := p.cursor()
	for ip, ok := c.next(); ok; ip, ok = c.next() {
		out = append(out, ip)
	}
	return out
}

func sampleNetwork() config.Network {
	return config.Network{
		Name:              "lan",
		CIDR:              netip.MustParsePrefix("192.168.1.0/24"),
		Gateway:           netip.MustParseAddr("192.168.1.1"),
		DHCPExcludedRange: rng("192.168.1.200", "192.168.1.203"),
	}
}

func TestNormalAssignment(t *testing.T) {
	networks := []config.Network{sampleNetwork()}
	instances := []config.Instance{{Name: "node-a", Network: "lan"}}

	if _, err := Assign(networks, instances, nil); err != nil {
		t.Fatalf("Assign: %v", err)
	}
	if got, want := instances[0].StaticIP.String(), "192.168.1.200"; got != want {
		t.Fatalf("StaticIP = %q, want %q", got, want)
	}
}

func TestPoolExhaustion(t *testing.T) {
	networks := []config.Network{sampleNetwork()} // 4-address pool: .200-.203
	instances := []config.Instance{
		{Name: "node-a", Network: "lan"},
		{Name: "node-b", Network: "lan"},
		{Name: "node-c", Network: "lan"},
		{Name: "node-d", Network: "lan"},
		{Name: "node-e", Network: "lan"},
	}

	_, err := Assign(networks, instances, nil)
	if !errors.Is(err, ErrPoolExhausted) {
		t.Fatalf("Assign error = %v, want ErrPoolExhausted", err)
	}
}

// TestUsableIPsTerminatesAtBroadcast guards against an infinite loop when the
// excluded range ends at the all-ones broadcast (255.255.255.255): Next() past
// the last address returns the zero Addr, which sorts before the range end, so
// an unguarded "<= end" loop never terminates. config.Validate accepts such a
// config (the range is within the CIDR), so the pool builder must be robust to
// it. Without the guard this test hangs the whole package's `go test`.
func TestUsableIPsTerminatesAtBroadcast(t *testing.T) {
	p, err := NewNetworkPool(config.Network{
		Name:              "edge",
		CIDR:              netip.MustParsePrefix("255.255.255.0/24"),
		DHCPExcludedRange: rng("255.255.255.200", "255.255.255.255"),
	})
	if err != nil {
		t.Fatalf("NewNetworkPool: %v", err)
	}
	usable := usableIPs(p)
	// .200-.254 minus the network/broadcast (.255 is the broadcast and must be
	// dropped); .200-.254 is 55 addresses.
	if got, want := len(usable), 55; got != want {
		t.Fatalf("usableIPs returned %d addresses, want %d", got, want)
	}
	for _, ip := range usable {
		if ip == netip.MustParseAddr("255.255.255.255") {
			t.Fatalf("usableIPs included the broadcast address %s", ip)
		}
	}
}

func TestOutOfRangeSuppliedIP(t *testing.T) {
	cases := []struct {
		name     string
		staticIP string
	}{
		{"outside cidr", "10.0.0.5"},
		{"inside cidr, outside excluded range", "192.168.1.50"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			networks := []config.Network{sampleNetwork()}
			instances := []config.Instance{{Name: "node-a", Network: "lan", StaticIP: netip.MustParseAddr(tc.staticIP)}}

			_, err := Assign(networks, instances, nil)
			if !errors.Is(err, ErrOutOfRange) {
				t.Fatalf("Assign error = %v, want ErrOutOfRange", err)
			}
		})
	}
}

func TestDuplicateSuppliedIPs(t *testing.T) {
	networks := []config.Network{sampleNetwork()}
	instances := []config.Instance{
		{Name: "node-a", Network: "lan", StaticIP: netip.MustParseAddr("192.168.1.200")},
		{Name: "node-b", Network: "lan", StaticIP: netip.MustParseAddr("192.168.1.200")},
	}

	if _, err := Assign(networks, instances, nil); !errors.Is(err, ErrDuplicate) {
		t.Fatalf("Assign error = %v, want ErrDuplicate", err)
	}
}

func TestDuplicateSuppliedIPsAcrossNetworksAllowed(t *testing.T) {
	networks := []config.Network{
		sampleNetwork(),
		{Name: "lan2", CIDR: netip.MustParsePrefix("192.168.2.0/24"), Gateway: netip.MustParseAddr("192.168.2.1"), DHCPExcludedRange: rng("192.168.2.200", "192.168.2.203")},
	}
	instances := []config.Instance{
		{Name: "node-a", Network: "lan", StaticIP: netip.MustParseAddr("192.168.1.200")},
		{Name: "node-b", Network: "lan2", StaticIP: netip.MustParseAddr("192.168.2.200")},
	}

	if _, err := Assign(networks, instances, nil); err != nil {
		t.Fatalf("Assign: %v", err)
	}
}

func TestAssignedAlreadyInStore(t *testing.T) {
	networks := []config.Network{sampleNetwork()}
	instances := []config.Instance{
		{Name: "node-a", Network: "lan", StaticIP: netip.MustParseAddr("192.168.1.200")},
		{Name: "node-b", Network: "lan"}, // auto-assign, must skip .200
	}

	if _, err := Assign(networks, instances, nil); err != nil {
		t.Fatalf("Assign: %v", err)
	}
	if got, want := instances[1].StaticIP.String(), "192.168.1.201"; got != want {
		t.Fatalf("node-b StaticIP = %q, want %q", got, want)
	}
}

func TestNoDHCPExcludedRange(t *testing.T) {
	net := sampleNetwork()
	net.DHCPExcludedRange = config.Range{}
	networks := []config.Network{net}

	t.Run("auto-assign unavailable", func(t *testing.T) {
		instances := []config.Instance{{Name: "node-a", Network: "lan"}}
		if _, err := Assign(networks, instances, nil); !errors.Is(err, ErrPoolExhausted) {
			t.Fatalf("Assign error = %v, want ErrPoolExhausted", err)
		}
	})

	t.Run("explicit static_ip still validated against cidr", func(t *testing.T) {
		instances := []config.Instance{{Name: "node-a", Network: "lan", StaticIP: netip.MustParseAddr("192.168.1.50")}}
		if _, err := Assign(networks, instances, nil); err != nil {
			t.Fatalf("Assign: %v", err)
		}

		instances = []config.Instance{{Name: "node-a", Network: "lan", StaticIP: netip.MustParseAddr("10.0.0.5")}}
		if _, err := Assign(networks, instances, nil); !errors.Is(err, ErrOutOfRange) {
			t.Fatalf("Assign error = %v, want ErrOutOfRange", err)
		}
	})
}

func TestAssignmentStableAcrossResyncs(t *testing.T) {
	networks := []config.Network{sampleNetwork()}
	instances := []config.Instance{{Name: "node-a", Network: "lan"}}

	if _, err := Assign(networks, instances, nil); err != nil {
		t.Fatalf("first Assign: %v", err)
	}
	first := instances[0].StaticIP

	// Re-sync: fresh YAML parse, still no explicit static_ip, but the
	// prior store snapshot now reflects the previous run's assignment.
	prior := []config.Instance{{Name: "node-a", Network: "lan", StaticIP: first}}
	instances = []config.Instance{{Name: "node-a", Network: "lan"}}
	if _, err := Assign(networks, instances, prior); err != nil {
		t.Fatalf("second Assign: %v", err)
	}

	if instances[0].StaticIP != first {
		t.Fatalf("StaticIP churned across resync: first %q, second %q", first, instances[0].StaticIP)
	}
}

func TestAssignmentRedrawnWhenPriorIPNoLongerValid(t *testing.T) {
	networks := []config.Network{sampleNetwork()}
	prior := []config.Instance{{Name: "node-a", Network: "lan", StaticIP: netip.MustParseAddr("192.168.1.50")}} // now outside the excluded range
	instances := []config.Instance{{Name: "node-a", Network: "lan"}}

	if _, err := Assign(networks, instances, prior); err != nil {
		t.Fatalf("Assign: %v", err)
	}
	if instances[0].StaticIP.String() == "192.168.1.50" {
		t.Fatalf("stale out-of-pool prior IP was reused, want a fresh draw")
	}
	if got, want := instances[0].StaticIP.String(), "192.168.1.200"; got != want {
		t.Fatalf("StaticIP = %q, want %q", got, want)
	}
}

// TestNewInstanceDoesNotTakeAnotherInstancesPriorIP: an instance added ahead
// of an existing node in the order draws a fresh address; the node keeps the
// one it holds rather than being renumbered because a node was added.
func TestNewInstanceDoesNotTakeAnotherInstancesPriorIP(t *testing.T) {
	networks := []config.Network{sampleNetwork()}
	prior := []config.Instance{{Name: "node0", Network: "lan", StaticIP: netip.MustParseAddr("192.168.1.200")}}
	instances := []config.Instance{{Name: "aaa", Network: "lan"}, {Name: "node0", Network: "lan"}}

	if _, err := Assign(networks, instances, prior); err != nil {
		t.Fatalf("Assign: %v", err)
	}
	if got, want := instances[1].StaticIP.String(), "192.168.1.200"; got != want {
		t.Fatalf("node0 StaticIP = %q, want its prior %q", got, want)
	}
	if got, want := instances[0].StaticIP.String(), "192.168.1.201"; got != want {
		t.Fatalf("aaa StaticIP = %q, want %q", got, want)
	}
}

func TestExplicitStaticIPRejectedWhenConflictsWithPriorAssignedIP(t *testing.T) {
	networks := []config.Network{sampleNetwork()}
	prior := []config.Instance{
		{Name: "node-a", Network: "lan", StaticIP: netip.MustParseAddr("192.168.1.200")},
	}
	instances := []config.Instance{
		{Name: "node-a", Network: "lan"},
		{Name: "node-b", Network: "lan", StaticIP: netip.MustParseAddr("192.168.1.200")}, // reserved for node-a
	}

	// Expected behaviour: Assign should reject an explicit static_ip that
	// conflicts with a prior-assigned IP owned by a different instance,
	// rather than silently relocating the prior holder to a new address.
	if _, err := Assign(networks, instances, prior); !errors.Is(err, ErrDuplicate) {
		t.Fatalf("Assign error = %v, want ErrDuplicate", err)
	}
}

func TestExplicitStaticIPReassertingOwnPriorIPAccepted(t *testing.T) {
	networks := []config.Network{sampleNetwork()}
	prior := []config.Instance{{Name: "node-a", Network: "lan", StaticIP: netip.MustParseAddr("192.168.1.200")}}
	instances := []config.Instance{{Name: "node-a", Network: "lan", StaticIP: netip.MustParseAddr("192.168.1.200")}}

	// An instance explicitly reasserting its own prior-assigned IP is never
	// a conflict, even though that IP is "reserved" against other instances.
	if _, err := Assign(networks, instances, prior); err != nil {
		t.Fatalf("Assign: %v", err)
	}
	if got, want := instances[0].StaticIP.String(), "192.168.1.200"; got != want {
		t.Fatalf("StaticIP = %q, want %q", got, want)
	}
}

// TestAssignWalksLargePoolLazily: a full network with neither range written
// draws nodes from the whole cidr. Assign hands out the next free addresses,
// skipping a pinned one, without building a list of the range: on a /8 that
// list would be 16M addresses (~400 MB), so the test bounds what Assign
// allocates well below it.
func TestAssignWalksLargePoolLazily(t *testing.T) {
	networks := []config.Network{{
		Name:    "lan",
		CIDR:    netip.MustParsePrefix("10.0.0.0/8"),
		Gateway: netip.MustParseAddr("10.0.0.1"),
		DHCP:    config.DHCP{Mode: config.DHCPFull},
	}}
	instances := []config.Instance{
		{Name: "pinned", Network: "lan", StaticIP: netip.MustParseAddr("10.0.0.3")},
		{Name: "a", Network: "lan"},
		{Name: "b", Network: "lan"},
		{Name: "c", Network: "lan"},
	}
	var before, after runtime.MemStats
	runtime.ReadMemStats(&before)
	if _, err := Assign(networks, instances, nil); err != nil {
		t.Fatalf("Assign: %v", err)
	}
	runtime.ReadMemStats(&after)
	for i, want := range []string{"10.0.0.3", "10.0.0.2", "10.0.0.4", "10.0.0.5"} {
		if got := instances[i].StaticIP; got != netip.MustParseAddr(want) {
			t.Errorf("%s: StaticIP = %v, want %s", instances[i].Name, got, want)
		}
	}
	if n := after.TotalAlloc - before.TotalAlloc; n > 16<<20 {
		t.Errorf("Assign allocated %d bytes on a /8, want it not to build the whole pool", n)
	}
}
