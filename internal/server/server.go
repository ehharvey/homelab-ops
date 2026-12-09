// Package server provides the homelab-ops web app's HTTP server, decoupled
// from cmd/web's process wiring so it can be exercised directly in tests.
package server

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/ehharvey/homelab-ops/internal/addressing"
	"github.com/ehharvey/homelab-ops/internal/agentdeploy"
	"github.com/ehharvey/homelab-ops/internal/config"
	"github.com/ehharvey/homelab-ops/internal/configdiff"
	"github.com/ehharvey/homelab-ops/internal/ipam"
	"github.com/ehharvey/homelab-ops/internal/nodeprovision"
	"github.com/ehharvey/homelab-ops/internal/wireguard"
)

// Syncer pulls fleet config from its source and reports the resulting
// commit SHA. Implemented by internal/configsync.Syncer.
type Syncer interface {
	Sync(ctx context.Context) (config.Config, string, error)
}

// Store persists the synced Config snapshot so it survives across sync
// runs. Implemented by internal/store.Store.
type Store interface {
	Replace(ctx context.Context, cfg config.Config, commit string, now time.Time) error
	LastSync(ctx context.Context) (commit string, syncedAt time.Time, ok bool, err error)
	Networks(ctx context.Context) ([]config.Network, error)
	Instances(ctx context.Context) ([]config.Instance, error)
	InstanceTunnelIPs(ctx context.Context) ([]config.Instance, error)
	Apps(ctx context.Context) ([]config.App, error)
	Network(ctx context.Context, name string) (config.Network, bool, error)
	Instance(ctx context.Context, name string) (config.Instance, bool, error)
}

// CertSource provides the deployment's single break-glass client
// certificate to preseed into every rendered instance's incus.yaml. It is
// parameterless because the cert is one per cluster, not one per instance
// — see docs/Decisions.md §4's follow-up.
type CertSource interface {
	ClientCertPEM(ctx context.Context) ([]byte, error)
}

// ImageBuilder bakes the seed written to seedDir into a bootable .img at
// outputPath, for an instance whose host OS is hostOS (config.Instance.HostOS),
// writing the underlying tool's subprocess output to logs. The one production
// implementation (cmd/web) goes through internal/hostos's IncusOS backend and
// owns the base-image and flasher-tool paths; keeping those out of this
// interface means tests can fake image generation without a real flasher-tool
// binary or a multi-GB base image.
type ImageBuilder interface {
	Build(ctx context.Context, hostOS, seedDir, outputPath string, logs io.Writer) error
}

// TunnelSource exposes the web app's own live in-process WireGuard tunnel
// (internal/wireguard.Tunnel). nil means WireGuard isn't configured for
// this deployment (WIREGUARD_ENDPOINT unset) — the seed/image routes then
// report themselves unconfigured, mirroring CertSource/ImageBuilder's nil
// convention. OperatorPeers reports the operator devices from deployment
// config (#195), which reconcileTunnelPeers keeps registered alongside the
// instances.
type TunnelSource interface {
	PublicKey() wireguard.PublicKey
	Endpoint() string
	OperatorPeers() []wireguard.OperatorPeer
	UpsertPeer(pub wireguard.PublicKey, tunnelIP netip.Addr) error
	DialContext(ctx context.Context, network, address string) (net.Conn, error)
	Close() error
}

// Service coordinates config syncs from one syncer into one store. It exists
// so a manual POST /sync and cmd/web's background poller share a single
// serialization point: the mutex below means their read-prior-then-replace
// sequences can't interleave (which would mis-attribute a diff warning) and
// two clones never run at once. syncer and store may be nil — see New.
type Service struct {
	syncer  Syncer
	store   Store
	certs   CertSource
	builder ImageBuilder
	tunnels TunnelSource
	creds   nodeprovision.CredentialStore
	// agentRepo is the config repo a deployed agent syncs from; see
	// SetAgentRepo.
	agentRepo agentdeploy.Repo
	// addressing is where a sync's network addressing may come from; see
	// SetAddressing.
	addressing Addressing
	mu         sync.Mutex
	// warnings are the addressing changes GET /status serves, one per
	// network at most (carryWarnings): each stays until its network's
	// addressing changes again or leaves state addressing, not just until
	// the next poll. In memory only: a restart clears them until a sync
	// reports more. warnMu, not mu, guards them, so /status doesn't wait out
	// a sync in progress.
	warnMu   sync.Mutex
	warnings []addressing.Change
}

// Addressing is where a sync's network addressing may come from
// (docs/Decisions.md §28, #199): git, for a private config repo, or the web
// app's state, one source per network. The zero value is the safe default:
// git addressing is rejected and there is no state source, so only a fleet
// with no Networks would sync.
type Addressing struct {
	// RepoPrivate allows git-addressed networks: CONFIG_REPO_PRIVATE=true.
	RepoPrivate bool
	// State supplies the state-addressed networks' addressing
	// (NETWORK_ADDRESSING_PATH's addressing.File). nil means none.
	State AddressingSource
}

// AddressingSource supplies the addressing of state-addressed networks, as
// full config.Networks. SyncOnce calls it on every sync, so a change to it is
// never hidden behind an unchanged commit.
type AddressingSource interface {
	Networks(ctx context.Context) ([]config.Network, error)
}

// SetAddressing sets where syncs take network addressing from. Like
// SetAgentRepo, call it before serving or polling.
func (s *Service) SetAddressing(a Addressing) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.addressing = a
}

// Warnings returns the addressing changes still in effect: the latest one
// for each network that is still state-addressed (carryWarnings).
func (s *Service) Warnings() []string {
	s.warnMu.Lock()
	defer s.warnMu.Unlock()
	return messages(s.warnings)
}

// carryWarnings is what Service.Warnings holds after the successful sync
// res, given prev, what it held before: res's warnings, and each of prev's
// whose network is still state-addressed and has no newer one in res. A
// network that left state addressing, moved into git or deleted, takes its
// warning with it, so /status never reports addressing that no longer
// applies.
func carryWarnings(prev []addressing.Change, res SyncResult) []addressing.Change {
	var kept []addressing.Change
	for _, w := range prev {
		superseded := slices.ContainsFunc(res.Warnings, func(c addressing.Change) bool { return c.Network == w.Network })
		if !superseded && slices.Contains(res.StateAddressed, w.Network) {
			kept = append(kept, w)
		}
	}
	return append(kept, res.Warnings...)
}

// messages is each change's Message, in order.
func messages(cs []addressing.Change) []string {
	var out []string
	for _, c := range cs {
		out = append(out, c.Message)
	}
	return out
}

// NewService builds a Service over syncer and store, either of which may be
// nil (POST /sync and the read endpoints then report themselves unconfigured).
// certs, builder, tunnels, and creds may also be nil (the seed and image
// routes then report themselves unconfigured; a nil tunnels also skips tunnel
// peer reconciliation in SyncOnce).
func NewService(syncer Syncer, store Store, certs CertSource, builder ImageBuilder, tunnels TunnelSource, creds nodeprovision.CredentialStore) *Service {
	return &Service{syncer: syncer, store: store, certs: certs, builder: builder, tunnels: tunnels, creds: creds}
}

// SetAgentRepo sets the config repo that agents deployed through
// POST /instances/{name}/deploy-agent sync from — the same repo this web app
// syncs from. That route reads it per request, so it may be set before or
// after NewFromService, but before serving; left unset, the route reports
// itself unconfigured.
func (s *Service) SetAgentRepo(repo agentdeploy.Repo) {
	s.agentRepo = repo
}

// Sync runs one serialized sync cycle at time now with opts; see SyncOnce
// for the per-stage semantics and error classification.
func (s *Service) Sync(ctx context.Context, now time.Time, opts SyncOptions) (SyncResult, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	res, err := SyncOnce(ctx, s.syncer, s.store, s.tunnels, s.creds, s.addressing, now, opts)
	if err == nil {
		s.warnMu.Lock()
		s.warnings = carryWarnings(s.warnings, res)
		s.warnMu.Unlock()
	}
	return res, err
}

// RestoreTunnelPeers registers the peers of every instance already in the
// store, then the operator peers, on the live tunnel (#269). cmd/web calls it
// once at startup, before it serves or polls, and it is the only thing that
// registers the operators there. The peer table lives only in the in-process
// tunnel and SyncOnce is the only other thing that fills it, so without this
// a restarted web app answers no node's handshake until the next sync, which
// with CONFIG_SYNC_INTERVAL unset waits on an operator's POST /sync. Nodes
// have no enrollment step that could re-register them (docs/Decisions.md
// §11).
//
// It reads the stored snapshot, not the fleet repo, so it needs no syncer
// and makes no network call. A nil tunnel or store makes it a no-op; an
// empty store registers only the operators. Instances are best-effort, as
// in SyncOnce: one whose stored tunnel address won't parse, or whose
// credential can't be read, is logged and skipped. A failure to read the
// store at all, or to register an operator peer, is returned, and cmd/web
// treats it as fatal: nothing else would retry before the next sync.
func (s *Service) RestoreTunnelPeers(ctx context.Context) error {
	if s.tunnels == nil || s.store == nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	instances, err := s.store.InstanceTunnelIPs(ctx)
	if err != nil {
		return fmt.Errorf("read stored instances: %w", err)
	}
	nInst, nOps := reconcileTunnelPeers(ctx, s.tunnels, s.creds, instances)
	ops := len(s.tunnels.OperatorPeers())
	log.Printf("wireguard: registered %d/%d stored instance peers and %d/%d operator peers", nInst, len(instances), nOps, ops)
	if nOps < ops {
		return fmt.Errorf("registered %d of %d operator peers", nOps, ops)
	}
	return nil
}

// New builds the web app's HTTP handler. syncer, store, certs, builder,
// tunnels, and creds may be nil, in which case POST /sync, the read
// endpoints, the seed route, and the image route report themselves as
// unconfigured rather than failing /healthz.
func New(syncer Syncer, store Store, certs CertSource, builder ImageBuilder, tunnels TunnelSource, creds nodeprovision.CredentialStore) http.Handler {
	return NewFromService(NewService(syncer, store, certs, builder, tunnels, creds))
}

// NewFromService builds the handler around an existing Service, so a caller
// (cmd/web) can share one sync serialization point between the HTTP handler
// and a background poller.
func NewFromService(svc *Service) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", handleHealthz)
	mux.HandleFunc("POST /sync", handleSync(svc))
	mux.HandleFunc("GET /status", handleStatus(svc))
	mux.HandleFunc("GET /networks", handleNetworks(svc.store))
	mux.HandleFunc("GET /instances", handleInstances(svc.store))
	mux.HandleFunc("POST /instances/{name}/seed", handleInstanceSeed(svc.store, svc.certs, svc.tunnels, svc.creds))
	mux.HandleFunc("GET /instances/{name}/image", handleInstanceImage(svc.store, svc.certs, svc.builder, svc.tunnels, svc.creds))
	mux.HandleFunc("POST /instances/{name}/deploy-agent", handleInstanceDeployAgent(svc.store, svc.tunnels, svc.creds, &svc.agentRepo))
	return mux
}

func handleHealthz(w http.ResponseWriter, _ *http.Request) {
	w.WriteHeader(http.StatusOK)
}

type syncResponse struct {
	Commit    string     `json:"commit"`
	Networks  int        `json:"networks"`
	Instances int        `json:"instances"`
	Diff      diffCounts `json:"diff"`
	// Warnings are this sync's own (SyncResult.Warnings). GET /status's
	// sync_warnings carries them on, with earlier ones still in effect.
	Warnings []string `json:"warnings,omitempty"`
}

// diffCounts summarizes a configdiff.Result for the sync response — counts
// only, not the full human-readable warning text (see Lines, which is
// log-only). The issue's done-when criterion ("visible diff/warning") is
// satisfied by the server log; the JSON response only needs to tell a
// caller that something changed, without committing the API to a
// long-form string contract this'll likely want to redesign once a UI
// exists.
type diffCounts struct {
	NetworksAdded    int `json:"networks_added"`
	NetworksChanged  int `json:"networks_changed"`
	NetworksRemoved  int `json:"networks_removed"`
	InstancesAdded   int `json:"instances_added"`
	InstancesChanged int `json:"instances_changed"`
	InstancesRemoved int `json:"instances_removed"`
	AppsAdded        int `json:"apps_added"`
	AppsChanged      int `json:"apps_changed"`
	AppsRemoved      int `json:"apps_removed"`
}

func newDiffCounts(d configdiff.Result) diffCounts {
	return diffCounts{
		NetworksAdded:    len(d.AddedNetworks),
		NetworksChanged:  len(d.ChangedNetworks),
		NetworksRemoved:  len(d.RemovedNetworks),
		InstancesAdded:   len(d.AddedInstances),
		InstancesChanged: len(d.ChangedInstances),
		InstancesRemoved: len(d.RemovedInstances),
		AppsAdded:        len(d.AddedApps),
		AppsChanged:      len(d.ChangedApps),
		AppsRemoved:      len(d.RemovedApps),
	}
}

// ErrSync, ErrValidate, ErrIPAM, ErrStore, ErrAddressing and ErrResolve
// classify a SyncOnce failure by stage: a pull/parse failure, a
// semantic-validation failure, or an IP-assignment data problem (all three
// upstream's fault — bad repo content — map to 502) versus a persistence
// failure or an unreadable addressing file (this deployment's own, map to
// 500), or git's networks not resolving against this web app's addressing
// (409, since the fix may be on either side), or a sync that would renumber
// nodes without the operator's opt-in (409 too: the operator's call).
// Callers use errors.Is to tell them apart.
var (
	ErrSync      = errors.New("sync failed")
	ErrValidate  = errors.New("config validation failed")
	ErrIPAM      = errors.New("ip assignment failed")
	ErrWireGuard = errors.New("wireguard tunnel ip assignment failed")
	ErrStore     = errors.New("store failed")
	// ErrAddressing is a failure to read the addressing source
	// (NETWORK_ADDRESSING_PATH), a local fault, not the git remote's.
	ErrAddressing = errors.New("network addressing unavailable")
	// ErrResolve is a resolution addressing.Resolve rejected for
	// Rejection.Resolve's reasons: git's networks and this web app's
	// addressing (CONFIG_REPO_PRIVATE, the addressing file) don't fit
	// together. The commit may be sound: the agents' sync accepts it. A
	// rejection with Rejection.Git issues is ErrValidate, since the commit
	// is wrong on its own.
	ErrResolve = errors.New("network addressing does not resolve")
	// ErrRenumber is a sync refused because it would give auto-assigned
	// nodes new addresses (ipam.Move) and SyncOptions.AllowRenumber wasn't
	// set. The error is a *RenumberError naming the moves (#632).
	ErrRenumber = errors.New("sync would renumber nodes")
)

// SyncOptions are the operator's choices for one sync. The zero value is
// the background poller's: it never opts in to anything.
type SyncOptions struct {
	// AllowRenumber lets this one sync through when it would move
	// auto-assigned nodes to new addresses (POST /sync?allow_renumber=true).
	// The moves are logged as warnings; each moved node must be reflashed,
	// since its seed still has the old address (docs/Ipam.md).
	AllowRenumber bool
}

// RenumberError is the ErrRenumber failure: the moves a sync would have
// made. errors.Is(err, ErrRenumber) holds for it.
type RenumberError struct {
	Moves []ipam.Move
}

func (e *RenumberError) Error() string {
	parts := make([]string, len(e.Moves))
	for i, m := range e.Moves {
		parts[i] = fmt.Sprintf("%s %s -> %s", m.Instance, m.From, m.To)
	}
	return fmt.Sprintf("%v: %d auto-assigned node(s) would move (%s); re-run with allow_renumber=true to accept", ErrRenumber, len(e.Moves), strings.Join(parts, ", "))
}

func (e *RenumberError) Unwrap() error { return ErrRenumber }

// SyncResult is the outcome of one successful SyncOnce: the synced commit,
// the resolved Config, its diff against the prior stored snapshot, the
// networks whose addressing came from state, and the sync's warnings:
// today, one per state-addressed network whose addressing was loaded for
// the first time or changed (addressing.Changes).
type SyncResult struct {
	Commit         string
	Config         config.Config
	Diff           configdiff.Result
	StateAddressed []string
	Warnings       []addressing.Change
}

// SyncOnce runs one config-sync cycle, shared by POST /sync and cmd/web's
// background poller so both surface the same diff warnings and IP
// assignments: pull from syncer, resolve each network's addressing from git
// or from addr.State (addressing.Resolve, docs/Decisions.md §28, read afresh
// every sync), semantically validate the resolved config (config.Validate),
// assign/validate static_ips (ipam.Assign) and WireGuard
// tunnel IPs (wireguard.AssignTunnelIPs) against the store's prior
// snapshot (so auto-assigned addresses are stable across re-syncs), diff
// the result against that same prior snapshot (logging warnings — the only
// place warnings are surfaced today, per Roadmap Phase 1), then replace the
// stored snapshot at time now. A failure reading prior state is logged and
// treated as no baseline — never failing the sync, since the diff is
// informational and a missing baseline only means auto-assignment can't
// reuse a prior address this one time. A nil store skips validation, IPAM,
// the diff, and the replace (sync-only mode).
//
// An auto-assigned node whose prior address stopped being reusable (a
// dhcp.mode flip to or from full, a moved or shrunk node range, a newly
// carved dns address, a cidr or gateway edit) draws a new one, which its
// flashed seed doesn't have. Unless opts.AllowRenumber is set, such a sync
// persists nothing and fails with ErrRenumber, logging each move; with it,
// the moves are logged as warnings and the sync proceeds (#632,
// docs/Decisions.md §5).
//
// Errors wrap ErrSync
// (pull/parse), ErrAddressing (the addressing source can't be read),
// ErrResolve (git's networks don't resolve against the addressing),
// ErrValidate (git's addressing is wrong on its own, or gateway/range/static_ip semantics), ErrIPAM
// (duplicate/out-of-range/exhausted static_ip), ErrRenumber (auto-assigned
// nodes would move, not opted in), ErrWireGuard (tunnel IP pool exhausted),
// or ErrStore (persistence).
//
// When tunnels is non-nil, every synced instance is also reconciled onto
// the web app's live WireGuard peer table after a successful Replace —
// minting each instance's nodeprovision.Credential on first sight and
// registering its public key/tunnel IP as a trusted peer, so a node's
// tunnel can come up the moment it boots rather than needing a live
// enrollment step. This is best-effort and logged, not fatal: it runs
// after the snapshot is already durably stored, matching the existing
// diff-and-warn posture rather than failing an otherwise-successful sync.
// Peer removal for instances no longer present is not done here — see
// docs/Out of Scope.md's existing cert-rotation/revocation deferral.
func SyncOnce(ctx context.Context, syncer Syncer, store Store, tunnels TunnelSource, creds nodeprovision.CredentialStore, addr Addressing, now time.Time, opts SyncOptions) (SyncResult, error) {
	cfg, sha, err := syncer.Sync(ctx)
	if err != nil {
		return SyncResult{}, fmt.Errorf("%w: %w", ErrSync, err)
	}

	var diff configdiff.Result
	var warnings []addressing.Change
	var stateAddressed []string
	if store != nil {
		oldCfg, firstSync, err := readSnapshot(ctx, store)
		priorRead := err == nil
		if err != nil {
			log.Printf("read prior state: %v", err)
			firstSync = true
		}

		// Join git's networks with the state addressing first, so every
		// check below sees one resolved Network per name whichever source
		// addressed it. The source is read on every sync, never cached by
		// commit: the addressing file can change while the commit doesn't.
		var state []config.Network
		if addr.State != nil {
			if state, err = addr.State.Networks(ctx); err != nil {
				return SyncResult{}, fmt.Errorf("%w: %w", ErrAddressing, err)
			}
		}
		resolved, rej := addressing.Resolve(cfg, state, addressing.Options{RepoPrivate: addr.RepoPrivate})
		switch {
		case !rej.Git.Empty():
			return SyncResult{}, fmt.Errorf("%w: addressing: %w", ErrValidate, rej.All())
		case !rej.Resolve.Empty():
			return SyncResult{}, fmt.Errorf("%w: %w", ErrResolve, rej.Resolve)
		}
		cfg, stateAddressed = resolved.Config, resolved.StateAddressed

		// Validate the operator-authored config before IPAM fills in any
		// auto-assigned addresses, so explicit static_ips/gateways/ranges are
		// checked as written and ipam.Assign can assume a semantically sound
		// Config (valid CIDRs, in-range explicit IPs).
		if issues := config.Validate(cfg); !issues.Empty() {
			return SyncResult{}, fmt.Errorf("%w: %w", ErrValidate, issues)
		}

		moves, err := ipam.Assign(cfg.Networks, cfg.Instances, oldCfg.Instances)
		if err != nil {
			return SyncResult{}, fmt.Errorf("%w: %w", ErrIPAM, err)
		}

		// Refuse a renumbering before anything is persisted, unless the
		// operator opted in for this sync.
		if len(moves) > 0 {
			logMovedNodes(moves, opts.AllowRenumber)
			if !opts.AllowRenumber {
				return SyncResult{}, &RenumberError{Moves: moves}
			}
		}

		if err := wireguard.AssignTunnelIPs(cfg.Instances, oldCfg.Instances); err != nil {
			return SyncResult{}, fmt.Errorf("%w: %w", ErrWireGuard, err)
		}
		logMovedTunnelIPs(cfg.Instances, oldCfg.Instances)

		if firstSync {
			log.Printf("configdiff: first sync, %d networks / %d instances / %d apps baseline",
				len(cfg.Networks), len(cfg.Instances), len(cfg.Apps))
		} else {
			diff = configdiff.Diff(oldCfg, cfg)
			if !diff.Empty() {
				log.Printf("configdiff: %d/%d/%d networks added/changed/removed, %d/%d/%d instances added/changed/removed, %d/%d/%d apps added/changed/removed:\n%s",
					len(diff.AddedNetworks), len(diff.ChangedNetworks), len(diff.RemovedNetworks),
					len(diff.AddedInstances), len(diff.ChangedInstances), len(diff.RemovedInstances),
					len(diff.AddedApps), len(diff.ChangedApps), len(diff.RemovedApps),
					strings.Join(diff.Lines(), "\n"))
			}
		}

		if err := store.Replace(ctx, cfg, sha, now); err != nil {
			return SyncResult{}, fmt.Errorf("%w: %w", ErrStore, err)
		}

		// Reported once the sync has landed, so a rejected sync never
		// announces addressing it didn't apply. With no prior snapshot read,
		// there's nothing to compare: every state-addressed network would be
		// reported as loaded, which would be false.
		switch {
		case !priorRead:
			log.Printf("addressing: prior state unreadable, so this sync reports no addressing changes")
		case firstSync:
			warnings = addressing.Changes(configdiff.Diff(config.Config{}, cfg), resolved)
		default:
			warnings = addressing.Changes(diff, resolved)
		}
		for _, w := range warnings {
			log.Printf("addressing: %s", w.Message)
		}

		if tunnels != nil {
			reconcileTunnelPeers(ctx, tunnels, creds, cfg.Instances)
		}
	}

	return SyncResult{Commit: sha, Config: cfg, Diff: diff, StateAddressed: stateAddressed, Warnings: warnings}, nil
}

// logMovedNodes logs each auto-assigned instance ipam.Assign gave a new
// address. Its flashed seed still has the old one (the seed writes
// static_ip in every mode until Phase 5, docs/Ipam.md), so the node stays
// there until it is reflashed. allowed says whether the sync opted in
// (SyncOptions.AllowRenumber): if so the lines are warnings about moves
// made, otherwise refusals of moves not made.
func logMovedNodes(moves []ipam.Move, allowed bool) {
	for _, m := range moves {
		if allowed {
			log.Printf("ipam: WARNING: instance %q on network %q renumbered from %s to %s (allow_renumber=true); its flashed seed still has %s, so reflash it", m.Instance, m.Network, m.From, m.To, m.From)
		} else {
			log.Printf("ipam: REFUSED: instance %q on network %q would be renumbered from %s to %s; its flashed seed still has %s, so it must be reflashed once the move is accepted with POST /sync?allow_renumber=true (or revert the change)", m.Instance, m.Network, m.From, m.To, m.From)
		}
	}
}

// logMovedTunnelIPs logs each instance whose tunnel address AssignTunnelIPs
// changed from the prior snapshot's. AssignTunnelIPs reuses a prior address
// unless it now falls outside the instance pool (for one, inside
// wireguard.OperatorCIDR since #195), and that address is baked into the
// node's flashed seed, so the node's tunnel breaks until it is reflashed.
// configdiff doesn't see TunnelIP, which isn't fleet YAML, so this is the
// only place the move surfaces.
func logMovedTunnelIPs(instances, prior []config.Instance) {
	priorByName := make(map[string]netip.Addr, len(prior))
	for _, inst := range prior {
		if inst.TunnelIP.IsValid() {
			priorByName[inst.Name] = inst.TunnelIP
		}
	}
	for _, inst := range instances {
		if old, ok := priorByName[inst.Name]; ok && old != inst.TunnelIP {
			log.Printf("wireguard: WARNING: instance %q's tunnel address moved from %s (no longer in the instance pool) to %s; its flashed seed still has %s, so reflash it to restore its tunnel", inst.Name, old, inst.TunnelIP, old)
		}
	}
}

// reconcileTunnelPeers registers every instance in instances as a trusted
// peer on tunnels, minting each one's nodeprovision.Credential on first
// sight, and then re-registers the operator peers (#195), so the peer table
// is always instances plus operators, never instances alone. Its callers are
// SyncOnce, after each stored sync, and Service.RestoreTunnelPeers, at
// startup (#269). Operators go last so that, should an instance ever hold an
// operator's address, the operator's key keeps it; AssignTunnelIPs keeps
// instances out of wireguard.OperatorCIDR, so that is a backstop. An
// instance with no tunnel address is skipped and logged rather than handed
// to UpsertPeer, which can't express one, and with a nil creds no instance
// is registered, since none has a key. Each upsert replaces the peer's
// allowed IPs, which unmaps its address for the instant between
// wireguard-go's remove and insert; a packet arriving then is dropped and
// resent by TCP, for operators as for instances. Best-effort/logged — see
// SyncOnce's doc comment. It returns how many instance and operator peers
// it registered.
func reconcileTunnelPeers(ctx context.Context, tunnels TunnelSource, creds nodeprovision.CredentialStore, instances []config.Instance) (nInst, nOps int) {
	if creds == nil && len(instances) > 0 {
		log.Printf("wireguard: no credential store, so no instance peers registered")
		instances = nil
	}
	for _, inst := range instances {
		if !inst.TunnelIP.IsValid() || inst.TunnelIP.IsUnspecified() {
			log.Printf("wireguard: skip peer for %q: no tunnel address assigned", inst.Name)
			continue
		}
		cred, err := nodeprovision.EnsureCredential(ctx, creds, inst.Name)
		if err != nil {
			log.Printf("wireguard: mint credential for %q: %v", inst.Name, err)
			continue
		}
		pub := wireguard.PublicKeyOf(cred.WireGuardPrivateKey)
		if err := tunnels.UpsertPeer(pub, inst.TunnelIP); err != nil {
			log.Printf("wireguard: register peer for %q: %v", inst.Name, err)
			continue
		}
		nInst++
	}
	for _, op := range tunnels.OperatorPeers() {
		if err := tunnels.UpsertPeer(op.PublicKey, op.Addr); err != nil {
			log.Printf("wireguard: register operator peer %s: %v", op.Addr, err)
			continue
		}
		nOps++
	}
	return nInst, nOps
}

func handleSync(svc *Service) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if svc.syncer == nil {
			http.Error(w, "sync not configured", http.StatusServiceUnavailable)
			return
		}

		var opts SyncOptions
		if v := r.URL.Query().Get("allow_renumber"); v != "" {
			allow, err := strconv.ParseBool(v)
			if err != nil {
				http.Error(w, "allow_renumber must be true or false", http.StatusBadRequest)
				return
			}
			opts.AllowRenumber = allow
		}

		res, err := svc.Sync(r.Context(), time.Now(), opts)
		if err != nil {
			// Avoid returning raw internal errors to clients; keep the
			// detail in the server log instead.
			log.Printf("sync failed: %v", err)
			switch {
			case errors.Is(err, ErrStore):
				http.Error(w, "internal server error", http.StatusInternalServerError)
			case errors.Is(err, ErrAddressing):
				// The web app's own addressing file, not the git remote:
				// a 502 would point the operator at the wrong cause.
				http.Error(w, "sync failed: can't read the network addressing file (NETWORK_ADDRESSING_PATH); see the server log", http.StatusInternalServerError)
			case errors.Is(err, ErrResolve):
				// Neither the remote's fault alone nor this deployment's:
				// the fix may be in git or in these settings.
				http.Error(w, "sync failed: git's networks don't resolve against this web app's network addressing (CONFIG_REPO_PRIVATE, NETWORK_ADDRESSING_PATH); see the server log", http.StatusConflict)
			case errors.Is(err, ErrRenumber):
				// Not a fault: the change is the operator's to accept.
				var rerr *RenumberError
				n := 0
				if errors.As(err, &rerr) {
					n = len(rerr.Moves)
				}
				http.Error(w, fmt.Sprintf("sync refused: it would renumber %d auto-assigned node(s), whose flashed seeds still have their old addresses (the server log names them); re-run as POST /sync?allow_renumber=true to accept, then reflash those nodes, or revert the change", n), http.StatusConflict)
			default:
				http.Error(w, "sync failed", http.StatusBadGateway)
			}
			return
		}

		writeJSON(w, syncResponse{
			Commit:    res.Commit,
			Networks:  len(res.Config.Networks),
			Instances: len(res.Config.Instances),
			Diff:      newDiffCounts(res.Diff),
			Warnings:  messages(res.Warnings),
		})
	}
}

// readSnapshot reads the store's current Networks/Instances/Apps (the
// last-synced snapshot, before the caller applies a new one via Replace)
// and reports whether no sync has happened yet (per LastSync's ok), so
// callers can skip a noisy "everything added" diff on first sync.
func readSnapshot(ctx context.Context, store Store) (cfg config.Config, firstSync bool, err error) {
	if _, _, ok, err := store.LastSync(ctx); err != nil {
		return config.Config{}, false, fmt.Errorf("query last sync: %w", err)
	} else if !ok {
		return config.Config{}, true, nil
	}

	networks, err := store.Networks(ctx)
	if err != nil {
		return config.Config{}, false, fmt.Errorf("query networks: %w", err)
	}
	instances, err := store.Instances(ctx)
	if err != nil {
		return config.Config{}, false, fmt.Errorf("query instances: %w", err)
	}
	apps, err := store.Apps(ctx)
	if err != nil {
		return config.Config{}, false, fmt.Errorf("query apps: %w", err)
	}
	return config.Config{Networks: networks, Instances: instances, Apps: apps}, false, nil
}

type statusResponse struct {
	Synced   bool   `json:"synced"`
	Commit   string `json:"commit,omitempty"`
	SyncedAt string `json:"synced_at,omitempty"`
	// SyncWarnings are the addressing changes still in effect since this
	// web app started (Service.Warnings): for each state-addressed network,
	// the last time its addressing was loaded or changed, which configdiff
	// can't attribute. Each stays until its network's addressing changes
	// again or leaves state addressing.
	SyncWarnings []string `json:"sync_warnings,omitempty"`
}

func handleStatus(svc *Service) http.HandlerFunc {
	store := svc.store
	return func(w http.ResponseWriter, r *http.Request) {
		if store == nil {
			http.Error(w, "store not configured", http.StatusServiceUnavailable)
			return
		}

		commit, syncedAt, ok, err := store.LastSync(r.Context())
		if err != nil {
			log.Printf("query last sync: %v", err)
			http.Error(w, "internal server error", http.StatusInternalServerError)
			return
		}
		if !ok {
			writeJSON(w, statusResponse{Synced: false})
			return
		}
		writeJSON(w, statusResponse{Synced: true, Commit: commit, SyncedAt: syncedAt.Format(time.RFC3339), SyncWarnings: svc.Warnings()})
	}
}

func handleNetworks(store Store) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if store == nil {
			http.Error(w, "store not configured", http.StatusServiceUnavailable)
			return
		}
		networks, err := store.Networks(r.Context())
		if err != nil {
			log.Printf("query networks: %v", err)
			http.Error(w, "internal server error", http.StatusInternalServerError)
			return
		}
		// Serve [] rather than null on an empty store so clients get a stable
		// array contract.
		if networks == nil {
			networks = []config.Network{}
		}
		writeJSON(w, networks)
	}
}

func handleInstances(store Store) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if store == nil {
			http.Error(w, "store not configured", http.StatusServiceUnavailable)
			return
		}
		instances, err := store.Instances(r.Context())
		if err != nil {
			log.Printf("query instances: %v", err)
			http.Error(w, "internal server error", http.StatusInternalServerError)
			return
		}
		if instances == nil {
			instances = []config.Instance{}
		}
		writeJSON(w, instances)
	}
}

// writeJSON encodes v into a buffer first so a (very unlikely) encoding
// error can still produce a clean error response instead of a partially
// written body followed by a superfluous WriteHeader call.
func writeJSON(w http.ResponseWriter, v any) {
	writeJSONStatus(w, http.StatusOK, v)
}

// writeJSONStatus is writeJSON with an explicit success status, e.g. 201.
func writeJSONStatus(w http.ResponseWriter, status int, v any) {
	var buf bytes.Buffer
	if err := json.NewEncoder(&buf).Encode(v); err != nil {
		log.Printf("encode response: %v", err)
		http.Error(w, "internal server error", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(buf.Bytes())
}
