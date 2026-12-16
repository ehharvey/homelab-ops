package server

import (
	"bytes"
	"context"
	"errors"
	"log"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/ehharvey/homelab-ops/internal/config"
	"github.com/ehharvey/homelab-ops/internal/ipam"
)

// renumberFleet is two auto-assigned nodes on lan, which draws from the
// static range .200-.203 in mode off and from the pool .100-.150 in full: a
// flip between them moves both nodes (#632).
func renumberFleet(mode config.DHCPMode) config.Config {
	return config.Config{
		Networks: []config.Network{{
			Name:              "lan",
			CIDR:              prefix("192.168.1.0/24"),
			Gateway:           addr("192.168.1.1"),
			DHCPExcludedRange: rng("192.168.1.200-192.168.1.203"),
			DHCP:              config.DHCP{Mode: mode, Pool: rng("192.168.1.100-192.168.1.150")},
		}},
		Instances: []config.Instance{
			{Name: "node0", Network: "lan", MAC: "02:00:00:00:00:01"},
			{Name: "node1", Network: "lan", MAC: "02:00:00:00:00:02"},
		},
	}
}

// syncedStore is a store holding first's synced snapshot, as the next poll
// sees it.
func syncedStore(t *testing.T, first config.Config) *fakeStore {
	t.Helper()
	st := &fakeStore{}
	res, err := SyncOnce(context.Background(), fakeSyncer{cfg: first, sha: "c1"}, st, nil, nil, privateRepo, time.Now(), SyncOptions{})
	if err != nil {
		t.Fatalf("first SyncOnce: %v", err)
	}
	return &fakeStore{synced: true, commit: "c1", networks: res.Config.Networks, instances: res.Config.Instances}
}

// captureLog redirects the standard logger for the test and returns its
// buffer.
func captureLog(t *testing.T) *bytes.Buffer {
	t.Helper()
	var buf bytes.Buffer
	prev, flags := log.Writer(), log.Flags()
	log.SetOutput(&buf)
	log.SetFlags(0)
	t.Cleanup(func() { log.SetOutput(prev); log.SetFlags(flags) })
	return &buf
}

func TestSyncOnceRefusesRenumberWithoutOptIn(t *testing.T) {
	st := syncedStore(t, renumberFleet(config.DHCPOff))
	logs := captureLog(t)

	_, err := SyncOnce(context.Background(), fakeSyncer{cfg: renumberFleet(config.DHCPFull), sha: "c2"}, st, nil, nil, privateRepo, time.Now(), SyncOptions{})
	if !errors.Is(err, ErrRenumber) {
		t.Fatalf("SyncOnce err = %v, want ErrRenumber", err)
	}
	var rerr *RenumberError
	if !errors.As(err, &rerr) {
		t.Fatalf("SyncOnce err = %T, want *RenumberError", err)
	}
	want := []ipam.Move{
		{Instance: "node0", Network: "lan", From: addr("192.168.1.200"), To: addr("192.168.1.100")},
		{Instance: "node1", Network: "lan", From: addr("192.168.1.201"), To: addr("192.168.1.101")},
	}
	if !reflect.DeepEqual(rerr.Moves, want) {
		t.Errorf("moves = %v, want %v", rerr.Moves, want)
	}
	if st.replaced {
		t.Error("a refused renumbering called Store.Replace")
	}
	for _, line := range []string{
		`ipam: REFUSED: instance "node0" on network "lan" would be renumbered from 192.168.1.200 to 192.168.1.100`,
		`ipam: REFUSED: instance "node1" on network "lan" would be renumbered from 192.168.1.201 to 192.168.1.101`,
	} {
		if !strings.Contains(logs.String(), line) {
			t.Errorf("log lacks %q:\n%s", line, logs)
		}
	}
}

func TestSyncOnceRenumbersWithOptIn(t *testing.T) {
	st := syncedStore(t, renumberFleet(config.DHCPOff))
	logs := captureLog(t)

	res, err := SyncOnce(context.Background(), fakeSyncer{cfg: renumberFleet(config.DHCPFull), sha: "c2"}, st, nil, nil, privateRepo, time.Now(), SyncOptions{AllowRenumber: true})
	if err != nil {
		t.Fatalf("SyncOnce: %v", err)
	}
	if !st.replaced {
		t.Fatal("an opted-in renumbering didn't call Store.Replace")
	}
	got := []string{st.replaceCfg.Instances[0].StaticIP.String(), st.replaceCfg.Instances[1].StaticIP.String()}
	if want := []string{"192.168.1.100", "192.168.1.101"}; !reflect.DeepEqual(got, want) {
		t.Errorf("stored addresses = %v, want %v", got, want)
	}
	if res.Commit != "c2" {
		t.Errorf("commit = %q, want c2", res.Commit)
	}
	if line := `ipam: WARNING: instance "node0" on network "lan" renumbered from 192.168.1.200 to 192.168.1.100`; !strings.Contains(logs.String(), line) {
		t.Errorf("log lacks %q:\n%s", line, logs)
	}
}

// TestSyncOnceNoMoveNeedsNoOptIn: a change that moves no node (a flip
// between two modes that share the static range) syncs without the opt-in.
func TestSyncOnceNoMoveNeedsNoOptIn(t *testing.T) {
	st := syncedStore(t, renumberFleet(config.DHCPOff))
	if _, err := SyncOnce(context.Background(), fakeSyncer{cfg: renumberFleet(config.DHCPReservations), sha: "c2"}, st, nil, nil, privateRepo, time.Now(), SyncOptions{}); err != nil {
		t.Fatalf("SyncOnce: %v", err)
	}
	if !st.replaced {
		t.Error("a sync that moves no node wasn't persisted")
	}
}

func TestSyncHandlerRenumber(t *testing.T) {
	for _, tc := range []struct {
		query    string
		code     int
		body     string
		replaced bool
	}{
		{"", http.StatusConflict, "would renumber 2 auto-assigned node(s)", false},
		{"?allow_renumber=false", http.StatusConflict, "POST /sync?allow_renumber=true", false},
		{"?allow_renumber=true", http.StatusOK, `"commit":"c2"`, true},
		{"?allow_renumber=yes", http.StatusBadRequest, "allow_renumber must be true or false", false},
	} {
		t.Run(tc.query, func(t *testing.T) {
			st := syncedStore(t, renumberFleet(config.DHCPOff))
			captureLog(t)
			rec := httptest.NewRecorder()
			newPrivateRepo(fakeSyncer{cfg: renumberFleet(config.DHCPFull), sha: "c2"}, st).
				ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/sync"+tc.query, nil))
			if rec.Code != tc.code || !strings.Contains(rec.Body.String(), tc.body) {
				t.Errorf("POST /sync%s = %d %q, want %d containing %q", tc.query, rec.Code, rec.Body, tc.code, tc.body)
			}
			if st.replaced != tc.replaced {
				t.Errorf("Store.Replace called = %v, want %v", st.replaced, tc.replaced)
			}
		})
	}
}
