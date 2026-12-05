// Command web is the homelab-ops web app: the always-on service that, per
// docs/Roadmap.md Phase 1 onward, syncs fleet config from GitHub and drives
// per-instance provisioning.
package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/signal"
	"path/filepath"
	"sync"
	"syscall"
	"time"

	"github.com/ehharvey/homelab-ops/internal/addressing"
	"github.com/ehharvey/homelab-ops/internal/agentdeploy"
	"github.com/ehharvey/homelab-ops/internal/config"
	"github.com/ehharvey/homelab-ops/internal/configsync"
	"github.com/ehharvey/homelab-ops/internal/deployconfig"
	"github.com/ehharvey/homelab-ops/internal/hostos"
	"github.com/ehharvey/homelab-ops/internal/server"
	"github.com/ehharvey/homelab-ops/internal/store"
	"github.com/ehharvey/homelab-ops/internal/webtls"
	"github.com/ehharvey/homelab-ops/internal/wireguard"
)

func main() {
	if err := run(); err != nil {
		log.Print(err)
		os.Exit(1)
	}
}

func run() error {
	// Every setting, read and validated up front (#241, absorbing #67): a bad
	// deployment stops here, naming each problem, before anything starts.
	cfg, err := deployconfig.Load()
	if err != nil {
		return err
	}
	if cfg.Dir != "" {
		//nolint:gosec // G706: the path is an operator-supplied env var (not untrusted input) and %q quotes it
		log.Printf("deployment config directory %q", cfg.Dir)
	}
	noteRetiredPort(cfg.RetiredPort)

	syncer := newSyncer(cfg)

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	st, err := openStore(ctx, cfg.StorePath)
	if err != nil {
		return err
	}
	defer st.Close() //nolint:errcheck // best-effort cleanup on shutdown

	operators := cfg.OperatorPeers

	// Unlike the other optional sources (cert/image builder, which degrade to
	// "route reports itself unconfigured"), a *set* WIREGUARD_ENDPOINT
	// expresses explicit operator intent to run the tunnel — failing to
	// start it is fatal, not silently degraded. An unset WIREGUARD_ENDPOINT
	// leaves tunnelSrc as a true nil server.TunnelSource; deployconfig.Load
	// has already refused operator peers without one.
	var tunnelSrc server.TunnelSource
	var tun *wireguard.Tunnel
	// The identity the API's TLS key is derived from (#397): the tunnel's
	// own, or with the tunnel off, secrets/wireguard.key, which
	// deployconfig.Load has already required and read for a TLS host
	// listener.
	identity := cfg.WireGuardKey
	if cfg.WireGuardEndpoint != "" {
		ts, err := newTunnelSource(ctx, st, cfg.WireGuardEndpoint, cfg.WireGuardPort, operators)
		if err != nil {
			return fmt.Errorf("start wireguard tunnel: %w", err)
		}
		tunnelSrc, tun, identity = ts, ts.tun, ts.identity
		defer tunnelSrc.Close() //nolint:errcheck // best-effort cleanup on shutdown
		warnUnreadWireGuardKey(cfg.Dir, identity)
	}

	// Built from the identity and the operator certs only. With the tunnel
	// off the identity is secrets/wireguard.key, so nothing here needs the
	// store. With the tunnel on it is still the store's wireguard_identity
	// row (newTunnelSource) until #197 moves it to secrets/wireguard.key;
	// until then a locked store (#197) couldn't derive this key, so #197
	// has to make that move before it can serve its unlock route over TLS.
	var apiTLS *tls.Config
	if cfg.TLSAPI() {
		apiTLS, err = newAPITLS(identity, time.Now())
		if err != nil {
			return err
		}
		logOperatorCerts(len(cfg.OperatorCerts), cfg.OperatorCertsFrom)
	}

	// One Service shared between the HTTP handlers and the background poller
	// so their syncs serialize through a single lock.
	svc := server.NewService(syncer, st, newCertSource(cfg.ClientCertPath), newImageBuilder(cfg), tunnelSrc, st)
	// A deployed agent syncs from the same repo as this web app.
	svc.SetAgentRepo(agentdeploy.Repo{URL: cfg.ConfigRepoURL, Ref: cfg.ConfigRepoRef})
	addr := networkAddressing(cfg)
	if err := checkAddressing(ctx, addr); err != nil {
		return err
	}
	svc.SetAddressing(addr)

	// Nodes flashed before this restart must get a handshake reply now, not
	// after the next sync (#269), and this also registers the operators.
	// Fatal, like starting the tunnel: with CONFIG_SYNC_INTERVAL unset nothing
	// would retry it before an operator's POST /sync.
	if err := svc.RestoreTunnelPeers(ctx); err != nil {
		return fmt.Errorf("restore wireguard peers: %w", err)
	}

	listeners, err := listen(server.NewFromService(svc), listenOptions{
		tun:           tun,
		operators:     operators,
		healthAddr:    cfg.HealthListenAddr,
		hostAddr:      cfg.APIHostListenAddr,
		hostTLS:       cfg.HostTLS(),
		tls:           apiTLS,
		operatorCerts: cfg.OperatorCerts,
	})
	if err != nil {
		return err
	}

	if syncer != nil && cfg.SyncInterval > 0 {
		go pollSync(ctx, svc, cfg.SyncInterval)
	}

	errCh := make(chan error, len(listeners))
	for _, l := range listeners {
		go func() {
			if err := l.srv.Serve(l.ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
				errCh <- fmt.Errorf("%s: %w", l.name, err)
			}
		}()
	}

	var serveErr error
	select {
	case serveErr = <-errCh:
	case <-ctx.Done():
	}

	if err := shutdown(listeners, 5*time.Second); err != nil && serveErr == nil {
		serveErr = err
	}
	return serveErr
}

// openStore opens the local store at path (STORE_PATH), creating the default
// path's directory first (#355): the image has none, and an appliance that
// mounts a volume there has one already. A path the operator set is used as
// given, so a mistyped mount point fails here rather than quietly writing
// into the container's own filesystem. The error names STORE_PATH.
func openStore(ctx context.Context, path string) (*store.Store, error) {
	if path == deployconfig.DefaultStorePath {
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			return nil, fmt.Errorf("open store: create the default STORE_PATH's directory (set STORE_PATH to a writable file, docs/Deployment.md): %w", err)
		}
	}
	st, err := store.Open(ctx, path)
	if err != nil {
		return nil, fmt.Errorf("open store %q (set STORE_PATH to a writable file, docs/Deployment.md): %w", path, err)
	}
	if path == deployconfig.MemoryStorePath {
		log.Print("store: STORE_PATH=" + deployconfig.MemoryStorePath + " keeps nothing across a restart, the WireGuard identity and IPAM assignments included")
	} else {
		//nolint:gosec // G706: the path is an operator-supplied env var (not untrusted input) and %q quotes it
		log.Printf("store %q", path)
	}
	return st, nil
}

// noteRetiredPort logs that a set PORT, which #195 retired, isn't read.
// deployconfig.Load has already refused one with no API listener configured:
// before #195 such a deployment served the API on PORT, and now it would serve
// it nowhere while /healthz, on its own listener, kept reporting healthy.
func noteRetiredPort(port string) {
	if port == "" {
		return
	}
	//nolint:gosec // G706: port is an operator-supplied env var (not untrusted input) and %q quotes it
	log.Printf("PORT=%q is no longer read (#195): the API is served over the WireGuard tunnel, or on API_HOST_LISTEN_ADDR if set; /healthz is on HEALTH_LISTEN_ADDR", port)
}

// shutdown drains every listener's server in parallel, all against one
// deadline. Shutdown closes a server's listener before it waits, so in
// parallel every listener stops accepting at once; one at a time, a slow
// drain on one (say, an image stream on the tunnel listener) would leave the
// later ones taking new requests that the deadline then cuts off. It reports
// the first listener's error, in listener order.
func shutdown(listeners []listener, grace time.Duration) error {
	ctx, cancel := context.WithTimeout(context.Background(), grace)
	defer cancel()
	errs := make([]error, len(listeners))
	var wg sync.WaitGroup
	for i, l := range listeners {
		wg.Go(func() {
			if err := l.srv.Shutdown(ctx); err != nil {
				errs[i] = fmt.Errorf("shut down %s: %w", l.name, err)
			}
		})
	}
	wg.Wait()
	for _, err := range errs {
		if err != nil {
			return err
		}
	}
	return nil
}

// listener is one bound address and the server that serves it.
type listener struct {
	name string
	ln   net.Listener
	srv  *http.Server
}

// newAPITLS is the API listeners' TLS config (#397, docs/Decisions.md §32):
// a P-256 key derived from the web app's WireGuard identity, in a
// self-signed cert made now, asking clients for a cert that the listeners'
// webtls.RequireOperator then checks. It logs the key's fingerprint, which is
// the same at every start with the same identity, for operators to pin.
func newAPITLS(identity wireguard.PrivateKey, now time.Time) (*tls.Config, error) {
	key, err := webtls.DeriveKey(identity)
	if err != nil {
		return nil, err
	}
	cert, err := webtls.SelfSigned(key, now)
	if err != nil {
		return nil, err
	}
	fp, err := webtls.PublicKeyFingerprint(&key.PublicKey)
	if err != nil {
		return nil, err
	}
	log.Printf("TLS server key fingerprint %s (derived from the WireGuard identity; pin it with bootstrap api --server-fingerprint, or curl --pinnedpubkey)", fp)
	return webtls.ServerConfig(cert), nil
}

// logOperatorCerts logs how many operator certs the TLS API listeners admit,
// and from which setting.
func logOperatorCerts(n int, from string) {
	if n == 0 {
		// deployconfig.Load allows this only while nothing could get past
		// the tunnel's peer gate anyway: no operator peers, no TLS host
		// listener.
		log.Print("WARNING: no operator cert is configured (OPERATOR_CERTS_PATH, or CLIENT_CERT_PATH), so the TLS API listeners refuse every client; add one along with an operator peer")
		return
	}
	//nolint:gosec // G706: from is a setting's name, chosen by deployconfig, not input
	log.Printf("the TLS API listeners require a client cert: one of %d operator certs from %s", n, from)
}

// warnUnreadWireGuardKey warns when the deployment config directory holds a
// secrets/wireguard.key other than the identity the tunnel runs on, which
// until #197 is the store's. The API's TLS key is derived from whichever
// identity the tunnel uses, and from that file with the tunnel off (#397),
// so unsetting WIREGUARD_ENDPOINT would change the pinned fingerprint.
//
// A file that can't be read or doesn't parse gets its own warning, naming
// the error, since it would fail startup once the tunnel is off.
func warnUnreadWireGuardKey(dir string, identity wireguard.PrivateKey) {
	if dir == "" {
		return
	}
	path := filepath.Join(dir, deployconfig.WireGuardKeyFile)
	if _, err := os.Stat(path); err != nil {
		return
	}
	key, err := wireguard.ReadPrivateKeyFile(path)
	if err != nil {
		//nolint:gosec // G706: path is under the operator's DEPLOYMENT_CONFIG_DIR, not untrusted input
		log.Printf("WARNING: %s isn't read while the tunnel is on, and can't be: %v. With WIREGUARD_ENDPOINT unset the API's TLS key is derived from that file, so startup would fail until it is fixed", path, err)
		return
	}
	if key == identity {
		return
	}
	//nolint:gosec // G706: path is under the operator's DEPLOYMENT_CONFIG_DIR, not untrusted input
	log.Printf("WARNING: %s isn't read while the tunnel is on: until #197 the tunnel's identity, and so the API's TLS key, come from the store. With WIREGUARD_ENDPOINT unset the TLS key would come from that file instead, so its fingerprint would change and clients pinned to this one would be refused", path)
}

// listenOptions is which listeners listen binds, from the deployment config.
type listenOptions struct {
	// tun, when non-nil, gets the tunnel API listener.
	tun       *wireguard.Tunnel
	operators []wireguard.OperatorPeer
	// healthAddr is HEALTH_LISTEN_ADDR.
	healthAddr string
	// hostAddr is API_HOST_LISTEN_ADDR; "" means no host listener.
	hostAddr string
	// hostTLS is deployconfig.Config.HostTLS: the host listener is on and
	// serves TLS. With hostAddr set and hostTLS false it is plain HTTP
	// (API_HOST_PLAIN_HTTP).
	hostTLS bool
	// tls is the API's TLS config (newAPITLS). Required whenever a
	// listener serves TLS: the tunnel's, and the host's if hostTLS.
	tls *tls.Config
	// operatorCerts are the certs a TLS listener admits
	// (webtls.RequireOperator, around everything it serves).
	operatorCerts []*x509.Certificate
}

// listen binds every listener the deployment config asks for (#195, #397,
// docs/Decisions.md §28 and §29), before anything is served, so a bad or
// taken address fails startup instead of a background goroutine:
//
//   - health: GET /healthz only, plain HTTP, on healthAddr
//     (HEALTH_LISTEN_ADDR, default :8081), whatever the API listener
//     setting, for container health checks.
//   - tunnel (the default API listener): the API at wireguard.WebAppAddr,
//     port wireguard.APIPort, inside the tunnel, over TLS. A request needs a
//     listed operator cert, and then an operator peer's source address
//     (server.OperatorsOnly). It runs whenever the tunnel does (tun
//     non-nil).
//   - host (explicit opt-in): the API on hostAddr (API_HOST_LISTEN_ADDR),
//     with no source filter. Over TLS it requires a listed operator cert,
//     its only gate; without hostTLS it is plain HTTP with no
//     authentication at all, for dev, and logs a warning. Off unless set;
//     there is no default address.
//
// The operator-cert check (webtls.RequireOperator) wraps everything a TLS
// listener serves, so a route added later is covered without being listed.
// It answers an unlisted or missing cert with 403, over HTTP, rather than
// failing the handshake, so a client can tell that refusal from a dropped
// connection.
func listen(api http.Handler, o listenOptions) ([]listener, error) {
	tun, operators, healthAddr, hostAddr, hostTLS := o.tun, o.operators, o.healthAddr, o.hostAddr, o.hostTLS
	if (tun != nil || hostTLS) && o.tls == nil {
		return nil, errors.New("an API listener serves TLS, but no TLS config was built")
	}
	var out []listener
	fail := func(err error) ([]listener, error) {
		for _, l := range out {
			_ = l.ln.Close()
		}
		return nil, err
	}
	add := func(name string, ln net.Listener, h http.Handler) {
		out = append(out, listener{name: name, ln: ln, srv: &http.Server{Handler: h, ReadHeaderTimeout: 5 * time.Second}})
		//nolint:gosec // G706: the address is the bound listener's, from operator-supplied env vars (not untrusted input), and %q quotes it
		log.Printf("%s listening on %q", name, ln.Addr().String())
	}

	ln, err := net.Listen("tcp", healthAddr)
	if err != nil {
		return fail(fmt.Errorf("health listener on %s: %w", healthAddr, err))
	}
	add("health listener (/healthz only)", ln, server.NewHealthHandler())

	if tun != nil {
		ln, err := tun.Listen(wireguard.APIPort)
		if err != nil {
			return fail(fmt.Errorf("tunnel API listener: %w", err))
		}
		// The peer filter goes first: it logs what it refuses, so a node's
		// key used against the API leaves a trace, cert or no cert.
		add(fmt.Sprintf("tunnel API listener (%d operator peers)", len(operators)), tls.NewListener(ln, o.tls), server.OperatorsOnly(operators, webtls.RequireOperator(o.operatorCerts, api)))
		if len(operators) == 0 {
			log.Print("WARNING: WIREGUARD_OPERATOR_PEERS is empty, so the tunnel API listener refuses every request; add an operator peer to use the API over the tunnel")
		}
	}

	if hostAddr != "" {
		ln, err := net.Listen("tcp", hostAddr)
		if err != nil {
			return fail(fmt.Errorf("API_HOST_LISTEN_ADDR %s: %w", hostAddr, err))
		}
		if hostTLS {
			add("host API listener (TLS, operator certs only, no source filter)", tls.NewListener(ln, o.tls), webtls.RequireOperator(o.operatorCerts, api))
		} else {
			add("host API listener (plain HTTP, no source filter)", ln, api)
			//nolint:gosec // G706: hostAddr is an operator-supplied env var (not untrusted input) and %q quotes it
			log.Printf("WARNING: API_HOST_LISTEN_ADDR=%q exposes the whole API as plain HTTP with no authentication, because API_HOST_PLAIN_HTTP=true: anyone who can reach that address can call POST /instances/{name}/seed or GET /instances/{name}/image and receive that node's WireGuard private key. That is for dev and the validate suite; unset API_HOST_PLAIN_HTTP to require an operator cert over TLS instead (#195, #397)", hostAddr)
		}
	}

	if tun == nil && hostAddr == "" {
		log.Print("WARNING: the API is not served on any listener: set WIREGUARD_ENDPOINT and WIREGUARD_OPERATOR_PEERS (the default, tunnel-only posture), or opt in to API_HOST_LISTEN_ADDR")
	}
	return out, nil
}

// newSyncer builds the config-sync client from the deployment config, or a nil
// server.Syncer if CONFIG_REPO_URL is unset (sync stays disabled). The return
// type is the interface, not *configsync.Syncer, so an unconfigured result is
// a true nil interface — boxing a nil *configsync.Syncer would defeat the
// nil-check in handleSync and panic on the first request.
func newSyncer(cfg deployconfig.Config) server.Syncer {
	if cfg.ConfigRepoURL == "" {
		return nil
	}
	return &configsync.Syncer{
		RepoURL: cfg.ConfigRepoURL,
		Ref:     cfg.ConfigRepoRef,
	}
}

// networkAddressing is where syncs take network addressing from
// (docs/Decisions.md §28, #199): CONFIG_REPO_PRIVATE=true allows addressing
// in git, and NETWORK_ADDRESSING_PATH names the addressing file for
// state-addressed networks. Both default off, so by default git addressing
// is rejected (§29's safe default: a public repo must not publish the LAN's
// addresses by accident). deployconfig.Load has already refused a
// CONFIG_REPO_PRIVATE other than "true" or "false".
func networkAddressing(cfg deployconfig.Config) server.Addressing {
	a := server.Addressing{RepoPrivate: cfg.ConfigRepoPrivate}
	if cfg.NetworkAddressingPath != "" {
		a.State = addressing.File{Path: cfg.NetworkAddressingPath}
	}
	return a
}

// checkAddressing reads the addressing file once at startup and runs the
// checks on its entries that need no git (addressing.CheckEntries: a name, a
// cidr, no name twice). So a file that doesn't parse, or fails them, stops
// the web app here, naming the setting, rather than failing every sync
// later. Syncs still re-read it each time, and check its entries against
// git. With neither source set, no network can be addressed, so every sync
// of a fleet that declares one is rejected; that's a warning, not fatal,
// since the fleet isn't known until the first sync.
func checkAddressing(ctx context.Context, a server.Addressing) error {
	if a.State != nil {
		nets, err := a.State.Networks(ctx)
		if err != nil {
			return fmt.Errorf("NETWORK_ADDRESSING_PATH: %w", err)
		}
		if issues := addressing.CheckEntries(nets); !issues.Empty() {
			return fmt.Errorf("NETWORK_ADDRESSING_PATH: %w", issues)
		}
	}
	if !a.RepoPrivate && a.State == nil {
		log.Printf("WARNING: neither CONFIG_REPO_PRIVATE=true nor NETWORK_ADDRESSING_PATH is set, so no network can be addressed: every sync of a fleet that declares a network will be rejected (docs/Decisions.md §28)")
	}
	return nil
}

func pollSync(ctx context.Context, svc *server.Service, interval time.Duration) {
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	for {
		// Sync once up front so a fresh process serves current state before
		// the first interval elapses, then again on every tick. Going through
		// svc.Sync (the same path POST /sync drives) surfaces diff warnings
		// against the prior snapshot rather than silently replacing it.
		if res, err := svc.Sync(ctx, time.Now()); err != nil {
			log.Printf("background sync: %v", err)
		} else {
			log.Printf("synced commit %s: %d networks, %d instances", res.Commit, len(res.Config.Networks), len(res.Config.Instances))
		}

		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

// newCertSource builds the deployment's break-glass CertSource from
// CLIENT_CERT_PATH (or the config directory's client.crt), or a nil
// server.CertSource if unset (the seed route then reports itself
// unconfigured, mirroring newSyncer's nil-Syncer convention).
func newCertSource(path string) server.CertSource {
	if path == "" {
		return nil
	}
	return fileCertSource{path: path}
}

// fileCertSource reads the operator-supplied break-glass client cert from a
// local path on every call. It is never generated, minted, or persisted by
// the app — see docs/Architecture.md's "Cert sourcing".
type fileCertSource struct{ path string }

func (f fileCertSource) ClientCertPEM(_ context.Context) ([]byte, error) {
	return os.ReadFile(f.path) //nolint:gosec // path is operator-supplied deployment config, not untrusted input
}

// newImageBuilder builds the flasher-backed ImageBuilder from BASE_IMAGE_PATH
// (the operator-supplied base IncusOS raw image), or a nil server.ImageBuilder
// if unset (the image route then reports itself unconfigured, mirroring
// newCertSource's nil-CertSource convention). FLASHER_TOOL_PATH overrides the
// flasher-tool binary location — the Docker image sets it to /flasher-tool
// since distroless has no $PATH; unset falls back to resolving "flasher-tool"
// from $PATH for dev/devcontainer use.
func newImageBuilder(cfg deployconfig.Config) server.ImageBuilder {
	if cfg.BaseImagePath == "" {
		return nil
	}
	return flasherBuilder{basePath: cfg.BaseImagePath, binPath: cfg.FlasherToolPath}
}

// flasherBuilder implements server.ImageBuilder with internal/hostos's IncusOS
// backend, which shells out to flasher-tool via internal/flasher.Run. Force is
// always set: the output path is a fresh per-request temp file the handler
// owns, so there is nothing to protect from overwrite.
type flasherBuilder struct{ basePath, binPath string }

func (b flasherBuilder) Build(ctx context.Context, hostOS, seedDir, outputPath string, logs io.Writer) error {
	// No dispatch on hostOS yet: a deployment supplies one base image and one
	// image tool (BASE_IMAGE_PATH, FLASHER_TOOL_PATH), and both are IncusOS's.
	// Building for another OS needs that OS's own base image and tool, which
	// arrive with its backend; until then any other OS is refused rather than
	// baked into an IncusOS image.
	if hostOS != config.OSIncusOS {
		return fmt.Errorf("no base image for host OS %q: BASE_IMAGE_PATH is an IncusOS image", hostOS)
	}
	return hostos.IncusOS.RenderImage(ctx, hostos.ImageInput{
		ConfigDir:   seedDir,
		BaseImage:   b.basePath,
		OutputImage: outputPath,
		Force:       true,
		ToolPath:    b.binPath,
		Stdout:      logs,
		Stderr:      logs,
	})
}

// newTunnelSource builds the web app's in-process WireGuard tunnel, bound
// to endpoint (the operator-supplied host:port nodes dial to reach this
// deployment — see run()'s WIREGUARD_ENDPOINT check, which only calls this
// when it's set). It registers no peers: run()'s RestoreTunnelPeers call
// adds the stored instances and then operators, in SyncOnce's order, so the
// operators reach the tunnel API before the first sync. Always returns
// either a usable source or a non-nil error — unlike newCertSource/
// newImageBuilder's nil-means-unconfigured convention, "unconfigured" is
// decided by the caller before this runs, since a *set* WIREGUARD_ENDPOINT
// that then fails to start is fatal (see run()'s comment). The identity
// persists in st (internal/wireguard.LoadOrGenerateIdentity), so it survives
// restarts; #197 moves it to the deployment config directory's
// secrets/wireguard.key (docs/Deployment.md). The source keeps it, since the
// API's TLS key is derived from it (#397).
// port is the UDP listen port (WIREGUARD_PORT, default 51820, WireGuard's
// IANA-assigned port; 0 lets the OS pick).
func newTunnelSource(ctx context.Context, st *store.Store, endpoint string, port int, operators []wireguard.OperatorPeer) (wireguardTunnelSource, error) {
	priv, err := wireguard.LoadOrGenerateIdentity(ctx, st)
	if err != nil {
		return wireguardTunnelSource{}, fmt.Errorf("load wireguard identity: %w", err)
	}
	tun, err := wireguard.Start(wireguard.Options{PrivateKey: priv, ListenPort: port, LocalAddr: wireguard.WebAppAddr})
	if err != nil {
		return wireguardTunnelSource{}, fmt.Errorf("start tunnel: %w", err)
	}
	// Operators need this key for their own peer entry, and in the default
	// tunnel-only posture no API route can hand it to them. It is public.
	//nolint:gosec // G706: endpoint is an operator-supplied env var (not untrusted input) and %q quotes it
	log.Printf("wireguard public key %s, overlay address %s, endpoint %q", tun.PublicKey(), wireguard.WebAppAddr, endpoint)
	return wireguardTunnelSource{tun: tun, endpoint: endpoint, operators: operators, identity: priv}, nil
}

// wireguardTunnelSource implements server.TunnelSource over a live
// *wireguard.Tunnel plus the operator-supplied endpoint nodes dial to
// reach it (the tunnel itself has no way to learn its own externally
// reachable address, e.g. behind NAT), and the operator peers from
// WIREGUARD_OPERATOR_PEERS that startup and every sync register (#195, #269).
type wireguardTunnelSource struct {
	tun       *wireguard.Tunnel
	endpoint  string
	operators []wireguard.OperatorPeer
	// identity is the tunnel's private key, which the API's TLS key is
	// derived from (#397). It never leaves this process.
	identity wireguard.PrivateKey
}

func (t wireguardTunnelSource) PublicKey() wireguard.PublicKey { return t.tun.PublicKey() }
func (t wireguardTunnelSource) Endpoint() string               { return t.endpoint }

func (t wireguardTunnelSource) OperatorPeers() []wireguard.OperatorPeer { return t.operators }

func (t wireguardTunnelSource) UpsertPeer(pub wireguard.PublicKey, tunnelIP netip.Addr) error {
	return t.tun.UpsertPeer(pub, tunnelIP)
}

func (t wireguardTunnelSource) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	return t.tun.DialContext(ctx, network, address)
}

func (t wireguardTunnelSource) Close() error { return t.tun.Close() }
