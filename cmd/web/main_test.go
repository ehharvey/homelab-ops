package main

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/ehharvey/homelab-ops/internal/cert"
	"github.com/ehharvey/homelab-ops/internal/config"
	"github.com/ehharvey/homelab-ops/internal/deployconfig"
	"github.com/ehharvey/homelab-ops/internal/server"
	"github.com/ehharvey/homelab-ops/internal/store"
	"github.com/ehharvey/homelab-ops/internal/wireguard"
)

type countingSyncer struct{ n int64 }

func (c *countingSyncer) Sync(context.Context) (config.Config, string, error) {
	atomic.AddInt64(&c.n, 1)
	return config.Config{}, "sha", nil
}

func TestPollSyncRunsAtStartup(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	st, err := store.Open(ctx, ":memory:")
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close() //nolint:errcheck // test cleanup

	cs := &countingSyncer{}
	svc := server.NewService(cs, st, nil, nil, nil, nil)

	// A long interval means only the startup sync can fire within the test
	// window, so observing one sync proves pollSync doesn't wait for the
	// first tick to do its initial sync.
	done := make(chan struct{})
	go func() {
		pollSync(ctx, svc, time.Hour)
		close(done)
	}()

	deadline := time.Now().Add(2 * time.Second)
	for atomic.LoadInt64(&cs.n) == 0 && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if atomic.LoadInt64(&cs.n) == 0 {
		t.Fatal("pollSync did not sync at startup before the first tick")
	}

	cancel()
	<-done
}

func TestFileCertSourceReadsConfiguredPath(t *testing.T) {
	pair, err := cert.Generate(cert.Options{CommonName: "test", ValidityDays: 1})
	if err != nil {
		t.Fatalf("cert.Generate: %v", err)
	}

	path := filepath.Join(t.TempDir(), "client.crt")
	if err := os.WriteFile(path, pair.CertPEM, 0o600); err != nil {
		t.Fatalf("write cert: %v", err)
	}

	got, err := (fileCertSource{path: path}).ClientCertPEM(context.Background())
	if err != nil {
		t.Fatalf("ClientCertPEM: %v", err)
	}
	if string(got) != string(pair.CertPEM) {
		t.Errorf("ClientCertPEM returned %q, want %q", got, pair.CertPEM)
	}
}

func TestFileCertSourceMissingFileReturnsClearError(t *testing.T) {
	path := filepath.Join(t.TempDir(), "does-not-exist.crt")

	_, err := (fileCertSource{path: path}).ClientCertPEM(context.Background())
	if err == nil {
		t.Fatal("ClientCertPEM with a missing file = nil error, want non-nil")
	}
}

func TestNewCertSourceUnsetReturnsNil(t *testing.T) {
	if cs := newCertSource(""); cs != nil {
		t.Errorf("newCertSource with CLIENT_CERT_PATH unset = %v, want nil", cs)
	}
}

func TestNewTunnelSourceStartsAndPersistsIdentity(t *testing.T) {
	st, err := store.Open(context.Background(), ":memory:")
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close() //nolint:errcheck // test cleanup

	ts, err := newTunnelSource(context.Background(), st, "203.0.113.1:51820", 0, nil)
	if err != nil {
		t.Fatalf("newTunnelSource: %v", err)
	}
	if ts.tun == nil {
		t.Fatal("newTunnelSource returned no tunnel")
	}
	defer ts.Close() //nolint:errcheck // test cleanup

	if ts.Endpoint() != "203.0.113.1:51820" {
		t.Errorf("Endpoint() = %q, want %q", ts.Endpoint(), "203.0.113.1:51820")
	}

	// A second call must reuse the persisted identity rather than minting a
	// new one, so a restarted process keeps the same public key every node's
	// seed already trusts.
	ts2, err := newTunnelSource(context.Background(), st, "203.0.113.1:51820", 0, nil)
	if err != nil {
		t.Fatalf("second newTunnelSource: %v", err)
	}
	defer ts2.Close() //nolint:errcheck // test cleanup

	if ts.PublicKey() != ts2.PublicKey() {
		t.Errorf("PublicKey() changed across newTunnelSource calls: %s != %s", ts.PublicKey(), ts2.PublicKey())
	}
}

// TestFlasherBuilderRefusesOtherHostOS pins that the IncusOS-only image
// builder never bakes another OS's config into an IncusOS base image.
func TestFlasherBuilderRefusesOtherHostOS(t *testing.T) {
	b := flasherBuilder{basePath: "/nonexistent/base.img", binPath: "/nonexistent/flasher-tool"}
	err := b.Build(context.Background(), config.OSTalos, t.TempDir(), filepath.Join(t.TempDir(), "out.img"), io.Discard)
	if err == nil || !strings.Contains(err.Error(), `no base image for host OS "talos"`) {
		t.Fatalf("Build(talos) = %v, want a refusal naming the OS", err)
	}
}

// openStore (#355): a file STORE_PATH keeps the tunnel's WireGuard identity
// across a reopen, as across a restart; an operator-set path whose directory
// is missing fails naming STORE_PATH rather than being created; :memory:
// still opens.
func TestOpenStore(t *testing.T) {
	ctx := context.Background()

	path := filepath.Join(t.TempDir(), "web.db")
	st, err := openStore(ctx, path)
	if err != nil {
		t.Fatalf("openStore(%q): %v", path, err)
	}
	first, err := wireguard.LoadOrGenerateIdentity(ctx, st)
	if err != nil {
		t.Fatalf("LoadOrGenerateIdentity: %v", err)
	}
	if err := st.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
	st, err = openStore(ctx, path)
	if err != nil {
		t.Fatalf("reopen %q: %v", path, err)
	}
	again, err := wireguard.LoadOrGenerateIdentity(ctx, st)
	st.Close() //nolint:errcheck,gosec // test cleanup
	if err != nil {
		t.Fatalf("LoadOrGenerateIdentity after reopen: %v", err)
	}
	if again != first {
		t.Error("the WireGuard identity changed across a reopen of a file store")
	}

	missing := filepath.Join(t.TempDir(), "no-such-dir", "web.db")
	if st, err := openStore(ctx, missing); err == nil {
		st.Close() //nolint:errcheck,gosec // test cleanup
		t.Errorf("openStore(%q) = nil error, want one naming STORE_PATH", missing)
	} else if !strings.Contains(err.Error(), "STORE_PATH") {
		t.Errorf("openStore(%q) error %q doesn't name STORE_PATH", missing, err)
	}
	if _, err := os.Stat(filepath.Dir(missing)); !os.IsNotExist(err) {
		t.Errorf("openStore created %s for an operator-set path", filepath.Dir(missing))
	}

	mem, err := openStore(ctx, deployconfig.MemoryStorePath)
	if err != nil {
		t.Fatalf("openStore(%s): %v", deployconfig.MemoryStorePath, err)
	}
	mem.Close() //nolint:errcheck,gosec // test cleanup
}
