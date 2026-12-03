# The validation suite

These scripts each drive a real pipeline end-to-end, proving a "done when"
criterion `make test` can't. See `CLAUDE.md` § Validating changes for real for
why they exist, and `docs/Decisions.md` §20 for why they're bash rather than Go.

Each is named for the **behaviour it proves**, not the issue that prompted it —
an issue number ages into meaninglessness. The originating issue is recorded in
each file's header comment and in its `VALIDATE_PROVES` declaration.

## Running them

```
make validate                     # the unattended subset — CI's intended entry point
make validate-hardware            # needs the Incus remote and a real VM boot; sets VALIDATE_OS=incusos
make incusos-base                 # once per host: fetch the IncusOS base image they use

./scripts/validate/run.sh --group compose
./scripts/validate/run.sh --describe            # the prerequisite matrix, live
./scripts/validate/run.sh --list --group compose --json
VALIDATE_OS=incusos make validate                # opt in to the IncusOS scripts; unset means no backend
```

Any script also runs standalone and takes the same flags:

```
./scripts/validate/image-route-streams-seeded-image.sh --describe
./scripts/validate/image-route-streams-seeded-image.sh --strict --allow-skip base-image
```

## Exit codes

| code | meaning |
|---|---|
| `0` | every check ran and passed |
| `1` | at least one check **failed** — a real defect |
| `2` | **hard** prerequisites unmet, or a usage error (an unknown flag or `VALIDATE_OS`); declined to run at all |
| `3` | no failures, but at least one check was **skipped** |

The `2`/`3` split is the point of the harness. Before it, "you didn't install a
tool" and "the thing under test is broken" were the same outcome — #136 is what
that cost: a missing `go install` presented as five failures that read like a
node-provisioning regression.

`run.sh` aggregates: any `1` → `1`; else any `2` → `2`; else any `3` → `3`; else
`0`. "Something is broken" always outranks "something couldn't run", which
always outranks "everything that ran, passed".

`VALIDATE_OS` adds no code: an unknown backend is a `2` and a known one a
script doesn't support is a `3` ([below](#the-host-os-backend-validate_os-486)).

Neither does the hardware lock. When someone else holds it, `run.sh` starts no
script and exits `2`, the "declined to run" code, after naming the holder. It
also exits `2` for a `VALIDATE_HARDWARE_LOCK_NAME` it can't use, or a
`VALIDATE_HARDWARE_LOCK_HELD` that doesn't name the lock's current generation
([below](#the-hardware-lock-665)).

## Skips, tags, and `--strict`

An unmet *soft* prerequisite produces a `SKIP` carrying a reason tag:

```
SKIP: image route returns 200 [base-image] — INCUSOS_BASE_IMAGE unset and the pinned IncusOS image is not cached — run 'make incusos-base'
```

Every `[base-image]` skip carries that reason (`base_image_skip_reason` in
`lib.sh`), so the output names the command that makes the check run.

`--strict` turns any skip into a failure, except those explicitly allowed:

```
run.sh --group compose --strict --allow-skip base-image
```

That combination is the suite's intended anti-rot mechanism. A hosted runner
has no 3.2 GB IncusOS image and no workflow fetches one (see
[The IncusOS base image](#the-incusos-base-image-296)), so `base-image` skips
are blessed — but **any other** skip fails the build, including a *new* tag nobody
has blessed yet. A route that silently gains a precondition produces a `FAIL`,
not a quietly-tolerated skip, on the day it lands rather than weeks later by
accident (which is exactly how #107 broke four scripts).

**What runs it automatically.** The hardware groups (`incus`, `incus-vm`) run
on every trusted PR head through [the hardware queue](#the-hardware-queue-664),
a polling job in a VM on `homelab-host` that posts `validate/hardware`, under
`--strict --allow-skip incus-cluster`; that status is a required check on
`main` (#666). There is still no validate workflow in
`.github/workflows/` for the `none` and `compose` groups, so for those the
"belongs in CI" column below states intent, not current fact.

Tags in use: `base-image`, `ct-image`, `flasher-tool`, `host-os`, `incus-cluster`, `incus-instances`,
`incus-remote`, `incus-socket`, `opt-in`, `secureboot-tools`, `upstream`. Seven describe a prerequisite the environment
didn't supply — an IncusOS image, a container image, the `flasher-tool`
binary, sbsigntool or efitools (`secureboot-tools`), a readable/writable Incus unix socket, (`incus-cluster`) a
clustered daemon, for a check that needs cluster members or a create's
`target=` (at least two Online members for the targeted create, so that an
ignored target would land elsewhere), or (`incus-remote`) a reachable
standalone Incus remote, for `agent-self-upgrades-blue-green-without-gap.sh`,
which upgrades a standalone host's agent. `incus-instances` is a
*probe* rather than a named cause: a script that needs to create instances
asks the daemon to create one and skips with the daemon's own words if it
can't, which covers an uninitialized daemon (no storage pool) and a
devcontainer with no idmap without enumerating either. `upstream` means "a
prior check already failed, so this couldn't run" — a cascade, not a missing
prerequisite. `opt-in` is a `github`-group script declining to write to the
real repository because nobody asked it to (`VALIDATE_GITHUB_WRITES=1`, see
[Groups](#groups)); `lib.sh`'s `require_github_writes` raises it. `host-os` is
a whole script skipped because `VALIDATE_OS` names a backend it doesn't declare,
or names none (unset, the default) and the script isn't declared `any`, or the
script is in group `incus`/`incus-vm` and `VALIDATE_OS` isn't `incusos`
([below](#the-host-os-backend-validate_os-486)). On an Incus-touching change a
`host-os` skip is not proof: rerun with `VALIDATE_OS=incusos`. `lib.sh` raises
it, so the grep below doesn't find it.

Enumerate them from the scripts rather than trusting this list:

```
grep -rhoE 'skip_check "[^"]*" [a-z-]+' scripts/validate/*.sh | awk '{print $NF}' | sort -u
```

## The IncusOS base image (#296)

The `[base-image]` checks need a real IncusOS raw image: 3.2 GB, gitignored,
and not something the repo can carry. One command supplies it:

```
make incusos-base     # scripts/fetch-incusos-base.sh; ~610 MB down, 3.2 GB on disk
```

It fetches the version pinned in `scripts/incusos-base.version` from the Linux
Containers CDN, verifies it, caches it, and prints an
`export INCUSOS_BASE_IMAGE=…` line on stdout. A second run downloads nothing.
After it, the validate scripts find the image themselves.

**Trust chain.** The CDN publishes no `.sha256` file. The checksum is in
`<version>/update.sjson`, an S/MIME-signed manifest, so the fetch is:

1. `scripts/incusos-keys/root-E1.crt`, the committed trust root (`CN = Incus OS
   - Root E1`, SHA-256 fingerprint `10:D0:90:00:12:CF:8E:60:E0:23:B4:C2:96:32:57:63:59:63:9F:F9:F2:53:24:68:4C:74:4C:8A:0C:EC:8D:47`,
   expires 2045-06-21). It was downloaded once and checked against that
   fingerprint. It is never fetched at run time: taking the trust root from the
   CDN being verified would be circular.
2. `update.sjson` must verify against that root (`openssl smime -verify`, with
   the system CA store excluded), **and** its signer must have been issued by
   the `Incus OS - Update E1` CA, itself issued directly by Root E1. Root E1
   alone would accept a signer under any of its intermediates; upstream trusts
   only the Update CA (`incus-osd/internal/providers/provider_images.go`). The
   signing certificates themselves rotate yearly (`Incus OS - Update 2025 E1`,
   `… 2026 E1`), which is why the check is on their issuer.
3. The `.img.gz`'s sha256 is read from that verified JSON and must match the
   download.
4. The decompressed `.img`'s sha256 goes in a sidecar, `IncusOS_<v>.img.sha256`.
   Every later `make incusos-base` re-checks the image against it. This catches
   a truncated or corrupted cache; it says nothing new about authenticity.

Any failure exits non-zero and leaves nothing at the final path. The image's
own contents (sysext and verity signatures) are not verified: the chain stops
at the signed manifest's sha256.

**Cache layout.** One directory per version, under the *main checkout*:

```
<main checkout>/bootstrap-output/incusos/<version>/IncusOS_<version>.img
<main checkout>/bootstrap-output/incusos/<version>/IncusOS_<version>.img.sha256
```

It is shared by every worktree on purpose. Each issue gets its own worktree
(#252) with its own empty `bootstrap-output/`, so a per-checkout cache would
leave every worker skipping. `make incusos-base` run from any worktree fills
the same directory, and a later run from another is a no-op printing the same
path. The directory is gitignored, so this never touches tracked work. A fetch
is assembled in a temp directory beside the cache and renamed into place whole,
so an interrupted run leaves nothing behind that a later check would trust. (A
run killed outright can leave that `.fetch.*` directory; it is safe to delete.)

If a cached image stops matching its sidecar, the script exits non-zero and
names the directory to delete. It never re-fetches silently.

A flat, hand-placed `bootstrap-output/incusos/IncusOS_<version>.img` from
before this existed is neither used nor touched. Delete it once
`make incusos-base` has run.

**The default is the pinned version only.** When `INCUSOS_BASE_IMAGE` is unset,
`default_incusos_base_image` (`lib.sh`) reads *this checkout's*
`scripts/incusos-base.version` and uses that version's cached image if it is
there, printing one `NOTE` with the path and version. It does not fall back to
some other cached version. After a pin bump, or when only another version was
fetched, the checks skip until `make incusos-base` has run again. That keeps
two machines on the same commit from quietly testing different IncusOS builds,
the drift `docs/Decisions.md` §21 was written against. The harness never
fetches (a 610 MB download shouldn't hide inside a test run) and never
re-hashes the image.

To test against another image, say so explicitly:

```
INCUSOS_VERSION=202609271243 make incusos-base   # fetch a non-pinned version
export INCUSOS_BASE_IMAGE=…                      # the line it printed
```

`INCUSOS_VERSION` overrides the pin for the fetch script only; the harness
ignores it.

**The pin and how it moves.** `scripts/incusos-base.version` is one line: a
CDN `stable`-channel version. It is *not* the `third_party/incus-os` submodule
tag. Not every tag gets a CDN build, and old builds are pruned, so the two move
independently.

`.github/workflows/bump-incusos.yml` runs daily. Its `bump-base-pin` job asks
`scripts/fetch-incusos-base.sh --latest-stable` for the newest `stable` version
in the verified `os/index.sjson`, and when that differs from the pin it opens a
PR on `chore/bump-incusos-base` changing only the pin file. That PR is separate
from the submodule bump's `chore/bump-incus-os`, and is opened whether or not
lxc/incus-os cut a new tag.

**Pin PRs need an operator push before their checks run.** The PR is opened
with `GITHUB_TOKEN`, and a `GITHUB_TOKEN` push triggers no workflows. So it
arrives without the workflow-run required checks (`build-test`, `lint`,
`docker-smoke`, `one-commit`) and stays blocked. The fifth required check,
`validate/hardware`, does arrive: [the hardware queue](#the-hardware-queue-664)
isn't a workflow, and it runs the PR whatever token opened it
(`app/github-actions` is on its author list). That doesn't unblock it, since
the other four still need the operator's push. To land one: check out the
branch, run `make incusos-base` and the scripts that use the image with
`VALIDATE_OS=incusos` (without it they skip, #605), then push to the branch
(amending the commit is enough). The push is a new head, so the queue runs it
again. This is a known limitation and it is accepted:
a pin refresh is meant to be a conscious act (§21), not something that merges
itself.

**The pin job is tested, on request.** Nothing lints workflows, so the only
proof is a real run: `bump-workflow-opens-pin-only-pr.sh` (group `github`).
It writes to the real repository, so it is opt-in and in no `make` target:

```
VALIDATE_GITHUB_WRITES=1 ./scripts/validate/bump-workflow-opens-pin-only-pr.sh
```

Without that variable it skips (`[opt-in]`, exit 3) before contacting GitHub,
and it never runs in CI. With it, it:

- pushes a throwaway branch, `validate-296/pin-<time>-<pid>`: this checkout's
  `HEAD` plus one commit setting the pin to an older version
  (`VALIDATE_OLD_PIN`, default `202609271243`);
- dispatches `bump-incusos.yml` from that branch with `test_mode=true` and
  waits for that run (`VALIDATE_RUN_TIMEOUT`, default 300 s);
- asserts the run succeeded, the submodule job was skipped, and exactly one PR
  came of it: on `chore/bump-incusos-base-test-<run id>`, into the throwaway
  branch, one commit, one file, the pin moved to the newest stable;
- dispatches it again from the same branch *without* `test_mode` (#310) and
  asserts both jobs were `skipped`, no `chore/*` branch appeared or moved, and
  no second PR came of it;
- closes that PR and deletes both branches, in an `EXIT` trap, so also after a
  failed assertion, a timeout or Ctrl-C (a run still in progress is cancelled
  first). It only removes what that run made, never anything matched by name;
- asserts `chore/bump-incus-os`, `chore/bump-incusos-base` and every PR on them
  are exactly as they were before it started.

The throwaway push uses `--no-verify`: the branch is two commits ahead of
`main` by construction and never becomes a PR into `main`, so the pre-push
hook's one-commit rule doesn't apply to it. The hook is unchanged.

**Why `test_mode` exists, and the main-ref guard (#310).** Both jobs commit
on top of the ref the workflow was dispatched from, so an unguarded plain
dispatch from a feature branch rebuilt `chore/bump-incus-os` on that branch
and put its commits into the real submodule bump PR (this happened while
proving #296 by hand). So outside test mode both jobs run only when
`github.ref` is `refs/heads/main`: a plain dispatch from any other ref runs
neither job, and the schedule, whose ref is the default branch, is
unaffected. The `test_mode` input is the one path from another ref: it skips
the submodule job entirely and gives the pin PR a per-run branch, so a test
run cannot touch a real bump branch or PR. The guard's limit: GitHub runs the
workflow file as it exists on the dispatched ref, so only branches that
contain the guard are protected. Don't dispatch from a branch cut before it.

**The rejections are tested.**
`incusos-base-fetch-rejects-untrusted-or-corrupt.sh` (group `none` and
`os: incusos`, so it is part of `VALIDATE_OS=incusos make validate`) drives the
fetch script through each link of that chain failing: a manifest with one digit flipped, one served unsigned, one
signed under a foreign root, three shapes of "under the root but not through
the Update CA", an `.img.gz` with the wrong sha256, a manifest replayed for
another version, a download that isn't gzip, and a cached image that no longer
matches its sidecar. Each must exit non-zero for that reason, print no `export`
line and leave the cache empty; the sidecar cases must name the directory and
re-fetch nothing. Positive controls show the same setup accepts a correctly
signed image.

It is hermetic. It builds a private PKI at run time, serves a fake CDN from a
temp directory over `file://`, and uses a made-up version, so it needs no
network, never downloads the real image and never touches the real cache. It
does this through the fetch script's three environment overrides
(`INCUSOS_CDN_URL`, `INCUSOS_ROOT_CERT`, `INCUSOS_CACHE_DIR`), which exist for
that purpose. Each is announced on stderr when set, and none of them skips a
verification step. What it cannot show is that the real CDN's files verify
against the committed root; `make incusos-base` and the daily
`--latest-stable` in `bump-incusos.yml` do that.

## The host-OS backend (`VALIDATE_OS`, #486)

The scripts take the host-OS backend under test as a parameter rather than
being copied per OS: names stay behavioural (#138), and every backend passes the
same set (`docs/Decisions.md` §31).

```
make validate                                     # unset: no backend; IncusOS scripts skip
VALIDATE_OS=incusos make validate                 # opt in: they run, and must
VALIDATE_OS=incusos ./scripts/validate/node-boots-and-trusts-bootstrap-cert.sh
```

The backend is **opt-in** (#605). The Incus runtime is parked
(`docs/Decisions.md` §31), so nothing pays for its scripts unless it asks.

- **Unset or empty** means no backend. Only scripts declared `any` run; every
  other script skips as a whole under `host-os`. The opted-out scripts still show in `--describe` and
  `--list`, with their `group` and `os`.
- **`VALIDATE_OS=incusos`** opts in: every script runs exactly as it did when
  `incusos` was the default. `make validate-hardware` sets it itself, unless
  the caller set `VALIDATE_OS` to something else.
- **The group doesn't gate on the backend.** `incus` and `incus-vm` say a
  script needs an Incus host to run on, not which node OS it proves, so a
  script there is gated by its own declaration like any other. The IncusOS
  scripts declare `incusos` and skip with no backend. The ones that only use
  Incus as a hypervisor declare `any` and run whenever their prerequisites
  are met: `devcontainer-reaches-host-incus.sh`, the hardware lock's own
  script, and `web-appliance-boots-from-image-and-seed.sh`, which boots the
  NixOS appliance. `run.sh` asks `lib.sh`'s `validate_os_supports` before
  taking the [hardware lock](#the-hardware-lock-665), so a run whose
  hardware scripts all skip never contacts the lock's remote.
- **An unknown value** is a usage error: exit `2` before any work, `--describe`
  included, naming the known backends (`VALIDATE_KNOWN_OS` in `lib.sh`, which
  lists `incusos` only). `run.sh` checks it once, up front. A typo never passes
  quietly, locally or in CI.
- **A known backend a script doesn't support** skips the whole script, before
  any work, as one `SKIP` tagged `host-os` (exit `3`). Under `--strict` it is a
  failure unless `--allow-skip host-os` blesses it, which is how a run says
  "every backend passes the same set": allow it only while a backend is being
  brought up. `make validate` allows it only when `VALIDATE_OS` is empty, so a
  default run stays green while `VALIDATE_OS=incusos make validate`, and any
  future backend's, stays strict.

On an Incus-touching change, a `host-os` skip proves nothing: rerun the
scripts that cover it with `VALIDATE_OS=incusos`.

Each script declares what it supports next to its other declarations:

```
VALIDATE_SUPPORTED_OS="incusos"   # the backends it proves its behaviour on, space-separated
VALIDATE_SUPPORTED_OS="any"       # it exercises no host OS: the ship tooling, the web app's sync and store
```

A script that renders a seed, builds or boots an image, or talks to a node's
Incus lists backends; one that would run the same whatever the nodes run says
`any`. The declaration isn't read from the environment, and a script that
leaves it out gets `incusos`, so a forgotten line skips under a new backend, or
none, rather than passing without proving anything.
`harness-rejects-unknown-os-and-skips-unsupported.sh` proves both exit paths
with a fake backend, the no-backend default, that an `incus`-group script is
gated only by its own declaration, the
`make validate` allow-list, and that every script declares only `any` or known
backends.

## Prerequisite matrix

Don't maintain a table here — it would drift the moment a script changed, which
is the disease this suite exists to treat. Ask the scripts instead:

```
./scripts/validate/run.sh --describe
```

Each declares `VALIDATE_PROVES`, `VALIDATE_GROUP`, `VALIDATE_NEEDS`,
`VALIDATE_DURATION` and `VALIDATE_SUPPORTED_OS` (its `os:` line, above);
`--describe` prints them and exits without running anything. Square brackets in
`needs` mark an *optional* prerequisite whose absence causes a skip rather than
a failure.

## Groups

| group | what it needs | belongs in CI |
|---|---|---|
| `none` | Go only; `incusos-base-fetch-rejects-untrusted-or-corrupt.sh` instead needs `curl`, `openssl`, `jq`, `gzip`, `sha256sum` (no network), `ship-squashes-and-rebases-onto-main.sh` only `git` (local repos, a stub `gh`), `finding-hook-records-noticed-bullets.sh` and `file-findings-holds-non-bugs-at-proposed-cap.sh` need `jq`, `flock`, `git` (the latter a stub `gh`), `ready-queue-skips-done-when-without-proof.sh` and `repo-hygiene-flags-issue-state-drift.sh` need `jq`, `git` (a stub `gh`), `hardware-queue-runs-trusted-prs-one-at-a-time.sh` `git`, `jq`, `flock`, `setsid`, `timeout`, `make` (local repos, a stub `gh`, `incus`, lock and suite), `worktree-push-runs-its-own-pre-push-hook.sh` needs `git`, `timeout` (local repos), `commit-identity-guard-refuses-other-addresses.sh` only `git` (local repos), `backfill-refuses-non-adjacent-unit.sh` `git`, `jq` (a local repo, no GitHub), `commit-msg-no-closes-checks-sections-only.sh` nothing (stdin), and `secureboot-keys-sign-and-verify-a-test-binary.sh` `openssl`, plus sbsigntool and efitools (skipped, tagged `secureboot-tools`, without them; the devcontainer installs both) | yes |
| `compose` | Docker, `docker compose`, `jq` (`lib-compose.sh`'s port guard); `compose-refuses-unlisted-host-port.sh` also `python3`, `ss`; `cli-builds-install-media-from-downloaded-seed.sh` also `blkid`, and `flasher-tool` for its local-build checks (skipped, tagged `flasher-tool`, without it) | yes |
| `incus` | `VALIDATE_OS=incusos` for the scripts declared `incusos` (opt-in, #605); an Incus remote **or** a readable/writable Incus unix socket, `jq`; `agent-self-upgrades-blue-green-without-gap.sh` also `go` and `docker` (it builds the agent and fixture images); `hardware-lock-admits-one-holder-and-recovers-from-a-dead-one.sh` an Incus remote through the `incus` CLI, `timeout`, `make` | no — needs the host; [the hardware queue](#the-hardware-queue-664) runs it on PRs |
| `incus-vm` | `VALIDATE_OS=incusos` for the scripts declared `incusos` (opt-in, #605); an Incus remote, the pinned base images, a real VM boot, the IncusOS base image (`make incusos-base`, or `INCUSOS_BASE_IMAGE`); `web-appliance-boots-from-image-and-seed.sh` needs no IncusOS image but Docker, to build the NixOS appliance image (`make appliance-image`), and internet on `home-lan` (it skips without the remote or Docker) | no — needs the host; [the hardware queue](#the-hardware-queue-664) runs it on PRs |
| `github` | `VALIDATE_GITHUB_WRITES=1` for every script, since each writes to the real repository: throwaway `validate-<n>/*` branches and PRs, always closed and deleted by the script, and (`bump-workflow-opens-pin-only-pr.sh`) two dispatches of `bump-incusos.yml`. Without it, and always under CI (`CI` or `GITHUB_ACTIONS` set), each skips (`[opt-in]`, exit 3) before any `gh` call (`require_github_writes`, #311), so a bare `run.sh` writes nothing. Also authenticated `gh` with repo admin (`amended-commit-reships-to-open-pr.sh` and `ship-copies-issue-details-into-commit.sh` open and close a real PR, the latter also reading two closed issues, `FIXTURE_ISSUE` and `OTHER_ISSUE`) | never — opens real PRs, would recurse |

`run.sh` derives these from the scripts themselves rather than a list kept here,
so a new script is covered without editing anything central.

Target the Incus groups elsewhere with `VALIDATE_INCUS_REMOTE`,
`VALIDATE_INCUS_PROJECT`, `VALIDATE_INCUS_NETWORK` (#132) — needed to run on the
Incus host itself, where Incus is a local unix socket and no `homelab-host`
remote exists. `VALIDATE_INCUS_POOL` and `VALIDATE_ALPINE_CT` /
`VALIDATE_ALPINE_VM` (#131) override the storage pool and the pinned base image
aliases the same way.

`run.sh --group incus` is a one-second health check on the host and the client
— it asserts the remote is reachable, the network exists, and that the Incus
client and server share a major version.

## A hung docker credential helper (#300)

In the devcontainer, `~/.docker/config.json` sets `credsStore` to VS Code's
dev-containers helper, which forwards every credential lookup to the attached
VS Code client. With no client attached (a headless Claude Code session, an
`issue-worker`) it never answers, and every pull and build waits on it until
something times out. `docker build` and `compose up --build` fail with
`DeadlineExceeded`, and a `docker pull` cut short ends in:

```
Error getting credentials - err: signal: terminated, out: ``
```

The compose script's first checks then fail for a reason that has nothing to
do with the thing under test.

The fix lives in `lib.sh`'s `require_docker_credential_helper`, which
`require_compose` calls before any compose script pulls or builds. It asks the
helper what a Docker Hub pull asks it, with a 5-second timeout. A helper that
answers, found or not, changes nothing. One that doesn't is bypassed for that
run: the harness exports `DOCKER_CONFIG` as a scratch copy of the config dir
without `credsStore` (Docker then pulls anonymously, as it does with a client
attached and nothing stored), and prints one line:

```
NOTE: docker credential helper docker-credential-dev-containers-<id> did not answer within 5s (no VS Code client attached?) — bypassing it with a scratch DOCKER_CONFIG without credsStore: /tmp/validate-docker-config.XXXXXX
```

If it can't build that copy, the script exits 2 with an `ERROR` naming the
helper. `~/.docker/config.json` itself is never edited, so forwarding still
works whenever VS Code is attached. Only `credsStore` is probed, not
per-registry `credHelpers`. `harness-bypasses-hung-credential-helper.sh`
proves this against a stub helper that sleeps.

## Parallelism

`run.sh --jobs N` runs scripts concurrently. **The `compose` group cannot use it
yet**: those scripts share the host ports listed in `COMPOSE_HOST_PORTS` (in
`lib-compose.sh`, the one list of them) and a single Compose project name, so
two at once fight over both. `compose up` refuses to start a stack that
publishes a host port the list doesn't name, so a script whose override adds
one fails a check until it's listed (#271). The `incus-vm` group likewise
shares the `home-lan` bridge, and `app-produces-working-installer-e2e.sh`'s
header warns against running it concurrently with
`node-boots-and-trusts-bootstrap-cert.sh` for that reason. Two separate runs
of those groups are kept apart by [the hardware lock](#the-hardware-lock-665).

Per-run isolation is tracked separately. Until then `--jobs` is safe only across
groups that don't contend — and the measured serial cost is low: the whole
non-hardware set runs in about two and a half minutes.

Serially, the same contention can bite at the boundary between two compose
scripts: one script's teardown must fully release the shared ports and project
network before the next script's `compose up`. That is what `compose_down`
(in `lib-compose.sh`) guarantees — every compose script's cleanup trap calls it
instead of a bare `docker compose down`, and it blocks until the containers and
published ports are actually gone. On Compose v5 `down` is already synchronous,
so the barrier is a no-op there; it exists so the group stays deterministic on
an older or CI-provided Compose where `down` returns early (#153).

### The hardware lock (#665)

The `incus` and `incus-vm` scripts share one Incus server, and the `incus-vm`
ones its `home-lan` bridge, so two runs of them must not overlap: a person's
`make validate-hardware` from a devcontainer, and #664's job from a VM. A
host-side `flock` reaches neither, so the lock lives on the Incus server
itself (`lib-hardware-lock.sh`, after `docs/Decisions.md` §25's profile-create
arbiter).

**Who takes it.** `run.sh` does, when it is about to run scripts (not `--list`
or `--describe`) and at least one selected `incus`/`incus-vm` script would run
under `VALIDATE_OS` rather than skip at the gate. That covers
`make validate-hardware` and any `VALIDATE_OS=incusos run.sh --group incus…`.
Other groups, and a run whose Incus scripts would all skip, neither take it
nor contact the remote; with `VALIDATE_OS` unset every `incus`/`incus-vm`
script skips (#605), so such a run never does. **A single script run directly does not take it**, so
`./scripts/validate/node-boots-and-trusts-bootstrap-cert.sh` can still collide
with a run; go through `run.sh` when someone else might be using the host.

**What `run.sh` does with it.**

- **Free:** it takes the lock, runs, and releases it on exit, including on
  Ctrl-C, `TERM` or `HUP`, but never while a script still runs: in sequence,
  once the script in the foreground has ended; with `--jobs` above 1, after
  sending the running scripts `TERM` and waiting for them.
- **Held:** it starts no script, names the holder, and exits `2`:

  ```
  hardware lock: validate-hardware-lock-7 is unreleased; watching its heartbeat (up to 300s)
  ERROR: hardware lock: held: validate-hardware-lock-7 by vscode@3e60… pid 4242 since 2026-11-25T05:19:58Z, in /workspaces/infra at 7f11806…, running: run.sh --group incus,incus-vm — starting no script (incus profile show homelab-host:validate-hardware-lock-7 --project default)
  ```

  It first watches the holder's heartbeat, so a refusal takes up to one
  heartbeat interval plus a poll (a fifth of it): about 36s at the defaults,
  plus the time the remote takes to answer, since each Incus call is cut off
  at 20s (`VALIDATE_HARDWARE_LOCK_CALL_TIMEOUT`).
- **Remote unreachable** (no such remote, a connection failure, or a timeout
  or reset that persists through two retries) on its first look at the lock:
  a `NOTE`, and the run goes ahead without the lock. The scripts then report
  the unreachable remote themselves. Once it has read the lock, losing the
  remote while it watches a holder is a refusal (exit `2`), since that holder
  may be live.
- **Any other Incus error**, such as a certificate restricted to a project
  other than `default`, which reaches the server but can't see the lock: no
  script starts, exit `2`.

**A caller that already holds it** sets `VALIDATE_HARDWARE_LOCK_HELD` to the
generation it holds, and `run.sh` runs without taking it. `run.sh` checks that
the name is the lock's current, unreleased generation, and refuses (exit `2`)
otherwise, so a stale or mistyped value can't bypass a real holder.
`lib-hardware-lock.sh hold` sets it for its command. [The hardware
queue](#the-hardware-queue-664) holds the lock across its cleanup sweep and its
run with

```
VALIDATE_HARDWARE_LOCK_SHA=<pr sha> lib-hardware-lock.sh hold -- job.sh _locked …
	# sweep, make incusos-base, then VALIDATE_OS=incusos run.sh --group incus,incus-vm --strict …
```

which exits `2`, running nothing, when someone else holds the lock, the remote
can't be reached, or Incus errors; otherwise with its command's code.
`run.sh` exports `VALIDATE_HARDWARE_LOCK_HELD` to the scripts it starts too.

**Seeing the holder.** The lock is a profile `<base>-<n>` in the `default`
project; the highest `n` is the current generation:

```
incus profile list homelab-host: --project default    # validate-hardware-lock-<n>, at most two
incus profile show homelab-host:validate-hardware-lock-7 --project default
./scripts/validate/lib-hardware-lock.sh status         # the same, in one line
```

The holder is in its `user.*` keys: `user.who`, `user.host`, `user.where` (the
working directory), `user.pid`, `user.since`, `user.sha` (the checkout's
`HEAD`, or `VALIDATE_HARDWARE_LOCK_SHA`), `user.command`, `user.heartbeat`, and
`user.released` once released.

**The timeout.** The holder bumps `user.heartbeat` every 30 seconds. A caller
that sees it stand still for 5 minutes, on its own clock, takes the lock over:
that is how a SIGKILLed or rebooted holder's lock frees itself. To free it
sooner by hand, after making sure nothing is running, set
`user.released=true` on the highest generation
(`incus profile set homelab-host:validate-hardware-lock-7 user.released=true --project default`).
Never delete the highest generation.

**How it works.** Each acquire, and each takeover, creates generation
`highest+1`; Incus's database lets exactly one of several concurrent creators
of one name win, and the losers' 500 is confirmed by re-reading. The winner
re-lists, defers to any higher generation, and deletes every generation below
`n-1`. Release sets `user.released=true`; nothing ever deletes the highest
generation. Not ETag/`If-Match`, which §25 measured letting several writers
land. Details are in the header of `lib-hardware-lock.sh`.

**Settings.**

| variable | default | |
|---|---|---|
| `VALIDATE_INCUS_REMOTE` | `homelab-host` | the server the lock lives on; `local` on the host itself |
| `VALIDATE_HARDWARE_LOCK_NAME` | `validate-hardware-lock` | the base name; at most 53 characters, leaving room for a ten-digit generation in Incus's 64-character profile names (else exit `2`) |
| `VALIDATE_HARDWARE_LOCK_HEARTBEAT` | `30` | seconds between heartbeats |
| `VALIDATE_HARDWARE_LOCK_STALE` | `300` | seconds of unchanged heartbeat before a takeover; must exceed 2×heartbeat + 4×call timeout (else exit `2`), or a waiter could take over a live holder |
| `VALIDATE_HARDWARE_LOCK_CALL_TIMEOUT` | `20` | seconds before each Incus call is cut off |
| `VALIDATE_HARDWARE_LOCK_HELD` | unset | the generation the caller holds (above) |
| `VALIDATE_HARDWARE_LOCK_SHA` | the checkout's `HEAD` | recorded as `user.sha` |

`hardware-lock-admits-one-holder-and-recovers-from-a-dead-one.sh` proves it
against the real server on a private lock name, with the heartbeat at 1s, the
call timeout at 4s and the stale period at 20s. The lock assumes the server has one database member.
§25's evidence is from an unclustered server; the proof runs against
`homelab-host`, a one-member cluster. Neither covers a cluster of several
members.

## The hardware queue (#664)

A VM on `homelab-host`, `hardware-queue`, polls GitHub for open PRs into
`main`, runs the `incus` and `incus-vm` groups on each eligible head **one at
a time**, and posts the result to that commit as the status
`validate/hardware`. It pulls work, so nothing reaches into the host from
outside: no runner, no tailnet hop, no inbound credential
(`docs/Decisions.md` §20 records why this replaced the hosted-runner route).

**`validate/hardware` is a required check on `main`** (#666,
`docs/Decisions.md` §20), alongside `one-commit`, `build-test`, `lint` and
`docker-smoke`:

- Every PR into `main` needs it, docs-only PRs included; there is no path
  filter, since the queue posts it on every eligible head.
- **While `homelab-host` is off or the job is broken, nothing merges.** An
  offline host leaves no job queued amber; the status just isn't there, and
  the PR waits until the host is back and has run it. There is no override
  status and no ruleset bypass actor.
- A fork PR can't merge as it stands, because the queue never runs one (below).
  Push its change to a same-repo branch first.
- The ruleset stays strict, so when `main` moves, `auto-rebase.yml` rewrites
  every auto-merge PR and each one needs a new run (about 48 minutes). That's
  why auto-merge PRs go first.

**Recovering from a broken job.** An admin takes the context out of the
`main` ruleset, fixes the job, and puts it back; nothing waives it for one PR.
The ruleset is found by name, as `multi-commit-pr-cannot-reach-main.sh` finds
it, and `PUT` replaces its whole `rules` list, so each command rewrites only
the required-check entry and sends the rest back as it was:

```
REPO=ehharvey/homelab-ops
ID=$(gh api "repos/$REPO/rulesets?per_page=100" --jq '.[] | select(.name == "main") | .id')

# remove validate/hardware
gh api "repos/$REPO/rulesets/$ID" --jq '{rules: [.rules[]
  | if .type == "required_status_checks"
    then .parameters.required_status_checks |= map(select(.context != "validate/hardware"))
    else . end]}' \
  | gh api -X PUT "repos/$REPO/rulesets/$ID" --input - \
      --jq '.rules[] | select(.type == "required_status_checks") | .parameters'

# restore it, once the job is fixed (also how it was first added)
gh api "repos/$REPO/rulesets/$ID" --jq '{rules: [.rules[]
  | if .type == "required_status_checks"
    then .parameters.required_status_checks |= (map(select(.context != "validate/hardware")) + [{context: "validate/hardware"}])
    else . end]}' \
  | gh api -X PUT "repos/$REPO/rulesets/$ID" --input - \
      --jq '.rules[] | select(.type == "required_status_checks") | .parameters'
```

Each prints the required checks as they now stand; strict stays `true`.
`multi-commit-pr-cannot-reach-main.sh` fails while the context is out.

The code is `scripts/hardware-queue/`: `job.sh` (the queue, a systemd service
in the VM), `setup.sh` (builds the VM), `provision.sh` (its tools) and
`config.env` (the defaults). The job runs from a copy of `main` taken when
the VM was built, never from a PR head.

**Which PRs run.** All of: it targets `main`; it isn't cross-repository; its
author is on `HQ_AUTHORS`, spelled as `gh pr list` spells it (`ehharvey`,
`app/dependabot`, `app/github-actions`); and the operator is still the only
collaborator with write access, checked on `/collaborators` before every run.
A fork PR or an author off the list never runs and gets no status. A second
writer means nothing runs and the picked head gets `error`. Bump and
Dependabot PRs run automatically, by the operator's choice. Nothing else about
a PR is read: branch names and titles never reach a shell.

**The queue.** GitHub's statuses are its only memory:

- `success` and `failure` on a head are final.
- `pending` means rerun. A crash or reboot leaves one; **posting `pending`
  yourself retries a flake.**
- `error` runs again once it is 30 minutes old (`HQ_ERROR_BACKOFF`). So does a
  head whose final status couldn't be posted: the job remembers it locally,
  and `setup.sh` proves the token can write statuses.
- Only each PR's latest head counts, so a push replaces its queued entry.
  PRs with auto-merge enabled go first, then by number. A run in progress is
  never preempted.
- A push to the PR being run, or closing it, stops the run within a minute,
  and the old SHA gets `error` "superseded".

**A run.** In a fresh detached worktree of one persistent clone, so the
IncusOS image cache under the clone is shared:

```
lib-hardware-lock.sh hold --              # VALIDATE_HARDWARE_LOCK_SHA=<head>
	sweep                                 # below
	make incusos-base                     # the PR's pin; older cached versions pruned
	VALIDATE_OS=incusos ./scripts/validate/run.sh --group incus,incus-vm --strict --allow-skip incus-cluster
```

Sequential, never `--jobs`, and never the `github` group (the job refuses it,
and refuses `host-os` on the allow-list). `pending` goes up once the lock is
held. If a person holds the lock, or Incus is unreachable, nothing runs, no
status is posted, and the head stays queued. A run is stopped after 2 hours.
The backend, groups and allow-list are instance config (`HQ_BACKEND`,
`HQ_GROUPS`, `HQ_ALLOW_SKIP`), so another node-OS backend can reuse the queue.
`incus-cluster` is allowed because `homelab-host` is a one-member cluster, so
the targeted create in `incuslocal-round-trips-instances-over-unix-socket.sh`
can never run there.

| outcome | status | description |
|---|---|---|
| `run.sh` exit 0 | `success` | the script count and duration |
| `run.sh` exit 3 | `success` | the number of allow-listed skips |
| `run.sh` exit 1 | `failure` | the scripts that failed (a skip not on the allow-list is one) |
| `run.sh` exit 2, a timeout, a failed sweep or checkout, a second writer | `error` | why; it says nothing about the PR |

**The sweep.** Holding the lock, before each run, the job deletes **every**
match of the [naming table](#what-the-scripts-name-things-on-the-incus-host-131),
whatever its age, in the `default` project: instances and custom volumes
`validate-<slug>[-<role>]-<pid>[-<more>]`, images aliased by such a name (the
upgrade and failover scripts import their own), and networks `valwan-<pid>`. A PID means
nothing across runs, and an interrupted run's leftovers hold `home-lan`'s
fixed addresses. It never touches profiles (so neither the lock's
`validate-hardware-lock-<n>` nor `incus-socket`), other images (the pinned
`validate-alpine` and `validate-alpine-vm` have no numeric segment, so a pin's
name must never gain one), or the job's own VM, whose name the
job refuses if the pattern would match it. In the VM it also removes every
container but the `incus-bridge` service's. A sweep that fails is a job fault:
no run, and `error`. **Accepted cost:** a script you run directly takes no lock
([above](#the-hardware-lock-665)), so the sweep can delete its instances
mid-run. Go through `run.sh`, which waits its turn, while the queue is up. To
sweep by hand, in the VM:
`lib-hardware-lock.sh hold -- /opt/hardware-queue/main/scripts/hardware-queue/job.sh sweep`.

**Setup.** From a checkout, as the operator (your Incus remote, your own `gh`):

```
scripts/hardware-queue/setup.sh
```

It reads `ISSUE664_VALIDATE_BOT_PAT` from the environment or the repository
root's `.env`, and refuses, naming the file, when that `.env` is tracked or
not ignored (`git check-ignore -q .env`). It checks that the operator is the
only writer and that the repository has no deploy keys or pending invitations,
which the job's own token can't see. It then creates the VM if it's missing
(`images:debian/13`, `boot.autostart`, on `home-lan` at `192.168.1.253`, outside
the DHCP range and the scripts' fixed addresses), pushes `origin/main`'s copy
of the job, installs the tools (`run.sh --describe` for the two groups, plus
`tofu` and `gh`, which `devcontainer-reaches-host-incus.sh` checks for, and an
`incus` client of the server's major), gives the VM a client certificate, and
starts the job. Rerunning it updates all of that; deleting the VM and
rerunning it rebuilds it. `--no-start` leaves the job stopped; `--code-ref
<commit>` pushes another commit's job code, to prove a change to the job
before it merges. The three unix-socket scripts get `VALIDATE_INCUS_SOCKET`
from the `incus-bridge` compose service, which the job starts in the VM
against `home-lan`'s gateway (`192.168.1.1:8443`).

**The token.** A fine-grained token for this repository only: Contents read,
Pull requests read, Commit statuses write. It lives in the VM at
`/etc/hardware-queue/token` (mode `0400`), is handed to `gh` alone, and is kept
out of the suite's environment (the run starts under `env -i`) and its logs.
The job reads its expiry from GitHub's `GitHub-Authentication-Token-Expiration`
header. Within 30 days of it, the job's log warns and every description ends
`token expires YYYY-MM-DD`. **To rotate it:** make a new token with the same
permissions, put it in `.env`, and rerun `setup.sh`.

**The trust model is loose, on purpose.** The VM's Incus certificate has full
trust: a certificate restricted to a project can't pass the suite, since
`agent-self-upgrades-blue-green-without-gap.sh` and
`incuslocal-round-trips-instances-over-unix-socket.sh` use the `default`
project, `agents-act-one-at-a-time-through-failover.sh` runs on incuslocal, and
`node-tunnel-survives-nat-and-provisions.sh` creates a network. So PR code has
admin over the host and its other instances. The suite also has Docker, which
is root in the VM, so PR code could read the token or change the job, and a
PR can edit the scripts that judge it. **The boundary is the operator being
the only writer.** The writer check catches a mistake; it does not defend
against a hostile writer.

**Operating it.**

```
incus exec homelab-host:hardware-queue -- journalctl -fu hardware-queue   # the job
incus exec homelab-host:hardware-queue -- ls -t /var/lib/hardware-queue/logs   # one log per SHA, newest 50 kept
incus exec homelab-host:hardware-queue -- systemctl stop hardware-queue   # pause it
```

Overrides go in the VM's `/etc/hardware-queue/config.env`, which `setup.sh`
creates once and never rewrites; `scripts/hardware-queue/config.env` lists every
setting. `hardware-queue-runs-trusted-prs-one-at-a-time.sh` proves the queue's
rules against stubs of `gh`, `incus`, the lock and the suite.

## The library

| file | contents | sourced by |
|---|---|---|
| `lib.sh` | counters, `check`/`check_json`/`check_eq`, `json_matches`/`json_shown` (a blank body never matches and shows as `<empty>`, #302), `fail_why` (a helper's failure reason on `check`'s FAIL line), `skip_check`, the prereq DSL, `require_github_writes` (the `github` group's opt-in, #311), `require_docker_credential_helper` (bypasses a hung credential helper, #300), `default_incusos_base_image`/`base_image_skip_reason`, the `VALIDATE_OS` gate (`VALIDATE_KNOWN_OS`, `validate_os_known`, `validate_os_supports`), arg parsing, `summary` | all, and `run.sh` |
| `lib-compose.sh` | `compose()` (with the published-port guard, #271), `require_compose` (docker compose, jq, the credential-helper probe), `COMPOSE_HOST_PORTS`, `compose_down` (teardown barrier, #153), `wait_web_ready`, `wait_http`/`wait_json`, `check_log`/`wait_log`, `push_fleet`, `web_tls_fingerprint`/`web_tls_fingerprint_count` (the API's logged TLS key pin, #397) | `compose` |
| `lib-incus.sh` | `console_log`, `wait_for_console_text`, `incus_exec_bg`, `require_flasher_tool`, the pinned-image aliases, `incus_versions_compatible` | `incus`, `incus-vm` |
| `lib-hardware-lock.sh` | [the hardware lock](#the-hardware-lock-665): `hwlock_acquire`, `hwlock_release`, `hwlock_check_held`, `hwlock_status`; also a command (`hold [--] <cmd>`, `status`). Separate from `lib-incus.sh` because `run.sh` sources it, the lock has its own remote and project rather than a script's `$REMOTE`/`$PROJECT`, and #664's job runs it | `run.sh`, its proof |

`lib.sh`'s prereq DSL includes `require_incus_image`, which asserts the pinned
base images exist. It is a hard prerequisite (exit 2), not a skip: a missing
alias means operator setup wasn't run, the same class as "the remote isn't
there" — not an environmental limit like a missing multi-gigabyte IncusOS
image, which is a skip (below). The diagnostic names the script that fixes it.

Two deliberate irregularities, both documented in the scripts themselves:

- **The `github` scripts are fail-fast** (`multi-commit-pr-cannot-reach-main.sh`,
  `amended-commit-reships-to-open-pr.sh`, `ship-copies-issue-details-into-commit.sh`,
  `bump-workflow-opens-pin-only-pr.sh`).
  Each drives one real PR through GitHub and each step depends on the last, so
  there is nothing to accumulate after a failure. They use the shared recorders
  for output and exit codes but keep their own aborting `fail`. The bump one is
  fail-fast only until its workflow run has finished; its assertions about that
  run accumulate. All four are opt-in (`VALIDATE_GITHUB_WRITES=1`, see
  [Groups](#groups)).
- **`cmd/validate-tunnel-harness` is a Go program.** It runs *inside* a container
  to probe the node's Incus over a WireGuard tunnel of its own, which bash can't
  do from outside. It's a fixture the bash drives — the same category as
  `bootstrap` or `flasher-tool` — not a test. Go's layout requires it live under
  `cmd/`, so the suite is all-bash with one Go fixture binary.

## What the scripts name things on the Incus host (#131)

Every object a script creates on the host carries a recognisable prefix, so
anything left behind can be identified and removed by hand:

| object | pattern | example |
|---|---|---|
| instances | `validate-<slug>-<role>-$$` (the PID may be followed by more) | `validate-tunnel-gw-31337`, `validate-upg-31337-pc0-g0` |
| custom volumes | `validate-<slug>-<purpose>-$$` | `validate-nodeboot-seeded-img-31337` |
| imported images (aliases) | `validate-<slug>-$$-<role>` | `validate-upg-31337-a` |
| networks | `valwan-$$` | `valwan-31337` |
| the hardware lock (a profile, `default` project) | `validate-hardware-lock-<n>` | `validate-hardware-lock-7` |

The lock is not a leftover: it outlives every run by design, and its `<n>` is
a generation, not a PID, though the name has the instance pattern's shape. A
cleanup sweep must leave profiles alone ([the hardware lock](#the-hardware-lock-665)).
Scripts create other profiles too, and delete them on exit: the lock's proof
creates `validate-hwlock-proof-$$-<n>`, and
`incus-etag-write-guards-lost-updates-not-races.sh` creates
`validate-etag-prof-$$-<round>`.
`agent-self-upgrades-blue-green-without-gap.sh` creates `incus-socket` per
run when the host lacks one (marked `user.created-by: validate-upg-$$`), and
deletes it on exit, after its instances are gone; a run that couldn't delete
them keeps it and says so in a `WARN:` line. No sweep reclaims it, since the
sweep never touches a profile: one left behind stays until someone runs
`incus profile delete homelab-host:incus-socket`, and later runs find it
present and leave it alone.

Networks break the pattern on purpose: a bridge's name becomes a real
host-level interface name (`ip link`), which is capped at 15 characters.
`validate-wan-` plus a PID does not fit.

**What this buys, and what it doesn't.** `validate-*` is a safe glob for
spotting leftovers, but `$$` is the *devcontainer's* PID and means nothing on
the host — so a re-run cannot recognise or reclaim its own previous leftovers,
and two concurrent runs cannot tell each other's objects apart. Cleanup is
`trap ... EXIT` only, so `kill -9`, a devcontainer rebuild mid-run, or a host
reboot orphans everything that run created.

A reaper was declined in #131, and [the hardware queue](#the-hardware-queue-664)
now sweeps before each run (#664, `docs/Decisions.md` §21): every instance, custom
volume and image matching the table's first rows and every `valwan-<pid>` network, with
no age or PID filter, and never a profile. Age-based collection was the shape
#131 suggested; it was declined because an interrupted run's leftovers are
recent and hold `home-lan`'s fixed addresses, and the sweep runs only while
the queue holds the lock. Its cost: a script someone runs directly takes no
lock, so the sweep can delete its objects mid-run.
