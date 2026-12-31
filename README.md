# qits-workspace-oci

The workspace toolchain base image, published as **`qits/workspace-base`**.

It holds the tools a workspace container needs to work on a checkout: git and a shell toolchain,
JDK 25, Go 1.27, node + pnpm, python, a pinned Playwright Chromium with a pinned font stack, the
coding agent CLIs (Claude Code, Antigravity), language servers (typescript-language-server,
gopls), and the docker
**client**. Every package is commented in the `Dockerfile` with the reason it is there. Read that
before changing anything.

Node and the screenshot renderer (Playwright Chromium and the fonts) come from the base image,
`qits/build-images/node-browser-base`, pinned in the `BROWSER_BASE` line. CI's `app` QA step runs
browser screenshot tests on that same image, so baselines regenerated in a workspace match CI. Change
the renderer there, never here.

The coding agent also gets a browser it drives: `qits-browser-mcp` starts Microsoft's Playwright MCP
server (`@playwright/mcp`, `PLAYWRIGHT_MCP_VERSION`) headless on the base's Chromium, with an
in-memory profile and its files under `/tmp/playwright-mcp`. qits-workspace-daemon attaches it to
every Claude launch as the MCP server `browser`. The build fails when `PLAYWRIGHT_MCP_VERSION` is
built on another Playwright major.minor than the base bakes.

The docker CLI is the one that looks alarming and is not: it is `docker-ce-cli` alone — no daemon,
no socket — and a workspace container reaches nothing with it unless it was created in **admin
mode**, the per-workspace posture that makes qits-containers bind the host's socket into it. In
every other workspace `docker ps` answers "Cannot connect to the Docker daemon", which is the honest
state. The privilege is the bind, which only the platform grants; this is the client that has
something to say once it exists.

It carries no daemon binary and no entrypoint. It is a base, not a runnable workspace.

## What consumes it

`qits-workspace-daemon`'s `docker/Dockerfile` builds its native binary and layers it onto this
image in one build — the final stage's `FROM` pins a released version of this repository, and the
pin is bumped by the train (`ci-event-upstream-oci-workspace.yml` there) whenever this repository
releases. That result is the image a workspace container runs. The project-agent images follow the
same shape for their own binary.

The published name is `qits/workspace-base`, not the repository name, because that is the name those
Dockerfiles already write.

## What a workspace gets from it besides tools

### `qits` — the platform's own command line

On PATH as `qits`, **pinned** by the tag of `ARG QITS_CLI_IMAGE` in the `Dockerfile` (also written
to `/etc/qits-cli-version`, so a container can answer the question about itself). It is what an agent
should reach for first: projects and repositories, tickets, epics, release requests, CI runs and
their logs, domain events, live telemetry, and `qits artifacts publish` from a CI step.

**There is no login.** Inside a container the CLI signs itself in from the `QITS_TOKEN`
qits-workspaces injects, so it acts as the container's **own agent identity** and never as the
operator. That identity reads: the
reads work, and a write only an operator may make answers **403**. A 403 from `qits` is the platform
saying "not this identity", not a broken install.

The version is pinned into the image rather than downloaded when a container starts, so a container
always runs the version its image was built with and starts with no download and no store to be
reachable.

**The pin is an image**: `qits/qits-platform-access-mcp-service`, the CLI's MCP service, which holds
the same static program at `/work/qits`. The `Dockerfile` copies it from there. Do not move the pin by
hand: qits-maintenance bumps it like `BROWSER_BASE`, this repository's release request gates the bump,
and the registry keeps an image that a release pins. The first tag that works is the CLI's first
release without Java; an older image has no `/work/qits`.

`.config/qits/release-steps.yml` asks the registry for the pinned image before the build, so a missing
one fails there and not after an hour of toolchain. The build itself compares `qits -V` with the pin.

### Two shell helpers, older than the CLI and not retired by it

Both inert until qits-workspaces injects `QITS_TOKEN` — a runner-placed workspace container's own
opaque `qits_tok_` token, and an admin or editor workspace container's too, even though those stay
DIRECT-placed on qits-containers. They answer straight from it and never mint: there is nothing to
mint, since `QITS_TOKEN` already works as a bearer — presented to a service, its own ingress gate
introspects it at idp and hands the routes a short `qits-platform` JWT.

- `qits-git-credential` — git's credential helper, answering the injected githost authority with
  `username=oauth2` and the token as `password=` (and nothing else: a checkout can name arbitrary
  submodule remotes). Silent and exit 0 on every failure, a missing token included, so git falls
  through to its next helper.
- `qits-token` — the same token, for the hands that are not git: qits-projects' release
  requests, the ci run list, any platform API. It prints `QITS_TOKEN` outright; there is only one
  audience, `qits-platform`, so it takes no argument (an old caller's audience positional is still
  accepted and ignored). Loud on failure (exit 1 without a token), unlike the git helper, since a
  person or an agent calling it needs to know why.

`npm` itself is a shim that points npm at the platform's registries and authenticates to them.
`npx` and `pnpm` are the same shim, installed as symlinks, so an `npx` that has to fetch a
package (qits-2254) and a `pnpm` install (qits-5494, qits-5851) authenticate and route the same
way instead of falling through to the real, uncredentialed binary underneath. The addresses are
code plus `QITS_DOMAIN` (falling back to `wohlben.eu`), never injected URLs: the `@qits` scope at
`https://registry.qits.<domain>/artifacts/npm/npm/` and everything else through the npmjs cache at
`https://registry.qits.<domain>/artifacts/npm/npmjs/`. With `QITS_TOKEN` set it carries that as a
per-host `_authToken` (and both path-level keys, qits-1918); without it no auth key is added and
the hosts refuse (see the shim's header). A lockfile written against those names resolves
everywhere, so a plain `npm ci` or `pnpm install` works and nothing rewrites a lockfile.

Both `pnpm@10.33.0` and `pnpm@12.31.0` are pre-installed into `COREPACK_HOME=/opt/corepack` (with
`pnpm@12.31.0`'s `pnpm-native` pre-warmed so arbitrary non-root UIDs never need network or write
access on first use, matching `ci-slot`). Because pnpm 11+ ignores `npm_config_*` environment
variables, when invoked as `pnpm` the shim also prepends `--config.@qits:registry=<url>`, sets
`pnpm_config_registry` and `pnpm_config_noproxy` (when node-routed), and forwards
`npm_config_store_dir` to `pnpm_config_store_dir` when unset. When `QITS_TOKEN` is set, the `pnpm`
branch atomically writes a container-local, token-free file
`/tmp/qits-pnpm-auth-<uid>-<host>.npmrc` (mode `0600`) containing only literal `${QITS_TOKEN}`
placeholders and points `pnpm_config_userconfig` at it: pnpm expands `QITS_TOKEN` from the
environment at runtime, no secret is ever persisted to disk, and stale `$HOME/.npmrc` entries
(`HOME` is shared across every agent container, qits-1918) are ignored. `npm` and `npx` write no
files at all. `test-npm-shim.sh`, run by the `check` target as both root and `nobody`, proves all of
this offline for `npm`, `npx`, `pnpm@10.33.0`, and `pnpm@12.31.0`: corepack may not download, and a
stub proxy takes and logs every https connection.

**A node-routed lease (qits-3004) overrides either registry.** The runner of a target that caches
artifacts writes `/run/qits-node/artifacts.env` with the node mirror's own
`QITS_NODE_NPM_PROXY_URL`/`QITS_NODE_NPM_REGISTRY_URL`, or an empty file when the lease is not
routed. The shim reads it a line at a time — never `.` (source) it, since it is lease-supplied
content — through the function in `/etc/qits/qits-node-artifacts.sh`, shared with the Maven
profile below. A value that is absent, or set empty, leaves the platform address above untouched;
one that is there replaces only the registry it names. The `_authToken` keys are unaffected either
way: they stay keyed to the platform hostnames, which is what makes them harmless when routed (npm
only ever sends a host's key to that host), and the node mirror gateway gets no key of its own — it
sits on the lease network, not on a platform host, and needs none.

Plus `/etc/profile.d/qits-workspace.sh` for every login shell: a passwd entry for the arbitrary uid,
and the Maven settings that send the `qits-maven` repository to
`https://registry.qits.<domain>/artifacts/maven/maven` and Maven Central through the cache at
`https://mirror.qits.<domain>/mirror/maven/central`. With `QITS_TOKEN` set the profile applies
`/etc/qits/maven-settings-token.xml`, whose two `<server>` entries carry the token as an
`Authorization: Bearer` header and no username or password; without it no settings are applied and
Maven stays on stock Maven Central. A caller that already passes its own `-s`/`--settings` keeps it
either way. The profile derives the two mirror URLs from `QITS_DOMAIN` and exports them for the
settings file to read; nothing injects them. The same node-routed lease overrides either exported
URL from `/run/qits-node/artifacts.env`'s `QITS_NODE_MAVEN_REPOSITORY_URL`/`QITS_NODE_MAVEN_CENTRAL_URL`,
by the same `qits-node-artifacts.sh` reader the npm shim uses, with the same all-or-nothing rule: a
missing or empty file, or a part the file does not mention, changes nothing.

### Go

`go`, `gofmt`, `gopls` and `sqlc` are on `PATH` in `/usr/local/bin`. `sqlc` (1.31.1, the same as
ci-slot) generates the data layer of a Go service on Postgres (qits-3131). The module cache is `GOPATH=/caches/go`
and the build cache `GOCACHE=/caches/go-build`, both writable by any uid and not under `HOME`.
`gcc`, `libc6-dev` and pact-go's `libpact_ffi` (0.5.12, in `/usr/local/lib`) are ci-slot's too, so a
service's contract tests build and run here with no setup (qits-5150). `test-ci-slot-pins.sh` holds
Go, sqlc, gcc and libpact_ffi to the Dockerfile's pins twice: in the `check` target, and in the release
step "check the ci-slot pins", which runs in the newest ci-slot. So a release fails when the two images
have drifted apart; ci-slot moved, or this file did: bump the other one.
`GOTOOLCHAIN=local`: a `go.mod` that asks for a newer Go fails instead of downloading one.

Modules come from the platform only, with the same values a CI lease gets (qits-ci's `CiSlotSpecs`,
qits-3356). The login-shell profile sets `GOPROXY` to
`https://registry.qits.<domain>/artifacts/go/go,https://mirror.qits.<domain>/mirror/go/golang,off`
and `GONOSUMDB=qits.<domain>`, both from `QITS_DOMAIN`, over any value the container was created
with. Where the sources carry another domain than the platform's, `QITS_GO_MODULE_PREFIX` names
their prefix (`qits.<their domain>`, qits-4823), and `GONOSUMDB` names both. With `QITS_TOKEN` set
it also sets `GOAUTH=/etc/qits/qits-goauth`, a command that answers the
two https hosts with the token as a bearer, as CI's does. On a node-routed lease, a non-empty
`QITS_NODE_GOPROXY` in `/run/qits-node/artifacts.env` (the node mirror's two Go paths, then `off`)
replaces `GOPROXY`, read by the same `qits-node-artifacts.sh` reader. Go sends `GOAUTH` headers over
https only, so the plain-http node mirror never gets the token. `test-go-profile.sh`, run by the
`check` target as root, proves all of this, including a `go mod download` against a plain-http stub
that must see no `Authorization` header. gopls runs below the same login shell and inherits the
values. The image build itself still installs gopls from proxy.golang.org.

### Android

Epic qits-2397: an agent builds and signs the Android app here. The image carries the same pins as
ci-slot (qits-build-images-oci, `ci-slot/Dockerfile`), minus the emulator and the system image, which
need KVM and belong to CI's instrumented tests: Temurin JDK 21 at `/opt/jdk-21` (Gradle's; JAVA_HOME
stays JDK 25), Gradle 9.9.4 at `/opt/gradle`, the command-line tools 24.0 (build 17093898), platform
`android-37.0`, build-tools 37.0.0 (apksigner, zipalign), NDK 30.0.16248370 and platform-tools in
`/opt/android-sdk`, and `gomobile`/`gobind` at the pseudo-version `v0.0.0-20261210021432-8278c22f72ca`.
Run Gradle as `JAVA_HOME=/opt/jdk-21 gradle ...`; no build downloads a Gradle. The SDK, NDK, Gradle and JDK
are separate `COPY --link` layers so none passes the registry's 1 GiB layer cap. `gradle`, `sdkmanager`,
`avdmanager`, `adb`, `apksigner` and `zipalign` are linked into `/usr/local/bin` (a login shell resets
`PATH`), and `/caches/gradle` is the writable Gradle cache place; the image sets no `GRADLE_USER_HOME`.
JDK 21's `cacerts` joins the trust layout like JDK 25's. On arm64 Google ships no SDK host tools, so
only JDK 21, Gradle and gomobile are there. `test-android-toolchain.sh`, run by the `check` target as
`nobody`, proves it, checking SDK packages by their `package.xml` (`sdkmanager --list_installed` needs a
root-owned lock and the network).

`test-agy-login.sh` (qits-5626), run by the `check` target without a network, starts the real `agy` with the stand-in that
the platform puts in place of a login. A new `AGY_VERSION` that does not take it fails the build.
It also starts its terminal: with the state that the workspace daemon writes once the owner accepted the terms, `agy` comes to its
input line without a question.

### ALSA `QITS_AUDIO_BRIDGE` plugin — `/etc/asound.conf`

`qits-6089`: Claude Code's two-way `/voice call` (`voice-call.node`, Rust `cpal 0.15.3` + `alsa 0.9.1`)
opens ALSA `"default"` directly via `libasound.so.2` with `SND_PCM_NONBLOCK` and `poll()`. The
`alsa-qits` builder stage compiles `alsa-qits/pcm_qits.c` against `libasound2-dev` into
`/usr/lib/<multiarch>/alsa-lib/libasound_module_pcm_qits.so` (keeping `libasound2-dev` out of the
runtime image, and never installing `alsa-utils` so `qits-6047`'s `/usr/local/bin/arecord` shim is
untouched) and installs `alsa-qits/asound.conf` at `/etc/asound.conf` (`pcm.!default` wrapping
`pcm.qits` in `type plug` with the `"QITS Audio Bridge"` hint). Capture dials `QITS_AUDIO_BRIDGE`
for raw 16 kHz mono `S16_LE` PCM; playback supports 16000–48000 Hz mono `S16_LE` with the
`JETSKI-AUDIO/1 speaker rate=<N>` handshake, `'A'` audio frames (<= 32 KiB), and `'C'` barge-in
clear frames. `test-alsa-qits.sh` runs the compiled `test_alsa_qits.c` harness in the `check`
stage as `nobody` against the real `libasound.so.2` and an offline loopback mock bridge.

### The egress init hook — `/etc/qits/init.d/50-egress.sh`

Epic qits-2525: agents are pointed at qits-egress for outside resources. Nothing in the network
holds a process to it. A process that leaves the proxy settings out connects directly, also to the
node's own network. Enforcing it in the network is idea qits-i-17 (ticket qits-5379).

`qits-trust-init`, the ENTRYPOINT of the workspace, agents and projects daemon images built on this
one, sources every `/etc/qits/init.d/*.sh` just before it execs the daemon (qits-build-images-oci,
qits-2656), so a hook's exports reach the daemon and everything it launches. This image installs
one, `qits-egress-hook.sh`, and carries the label `eu.wohlben.qits.egress-hook="1"`.

When `QITS_EGRESS` is not `off`, `QITS_DOMAIN` is set, `qits` is on PATH and the platform trust
anchor is present, the hook:

1. Asks `qits egress forward --help` and requires the command's own `Usage: qits egress forward`
   line. The exit status alone does not tell: an older CLI answers an unknown subcommand followed
   by `--help` with its top-level usage and exit 0. Without the command it logs one stderr line
   and stops.
2. Starts `qits egress forward --listen 127.0.0.1:3128` in a restart loop (2 s between runs),
   logging to `/tmp/qits-egress-forward.log`, with every descriptor of the init detached. When
   `qits egress forward --help` advertises `--media-listen` (qits-6089), it also passes
   `--media-listen 127.0.0.1:3129` so loopback WebRTC media relays through `qits-egress`.
3. Waits up to 3 s for 127.0.0.1:3128 to accept (bash's `/dev/tcp`). If it never does, it logs
   one stderr line and exports nothing. The loop keeps trying in the background.
4. Exports `QITS_EGRESS_PROXY=127.0.0.1:3128`, `HTTPS_PROXY`/`https_proxy`/`HTTP_PROXY`/`http_proxy`
   `=http://127.0.0.1:3128`, `NO_PROXY`/`no_proxy` (loopback, the apex `qits.<domain>`, the
   suffix `.qits.<domain>`, `nodes.<domain>`, `host.docker.internal`, `100.96.0.1` and the private ranges),
   `NODE_USE_ENV_PROXY=1`, and appends the JVM's proxy properties to `JDK_JAVA_OPTIONS`, whose
   `http.nonProxyHosts` likewise names `qits.<domain>`, `*.qits.<domain>` and `nodes.<domain>`. The apex is
   listed on its own because Chromium and the JVM read `.qits.<domain>` as subdomains only (curl
   does not), so without it a browser reached the landing app through the proxy and failed with
   `ERR_TUNNEL_CONNECTION_FAILED` (qits-2943).

It exports nothing unless the proxy is really there, because a proxy variable that names a dead
listener cuts the container off from everything outside it. `QITS_EGRESS=off` is the creator's kill
switch.

**The platform trust anchor is a precondition, not an afterthought.** `qits-trust-init` runs this
hook *after* it has already rewritten `$QITS_TRUST_DIR/anchors.pem` (default `/etc/ssl/qits`,
qits-build-images-oci's `trust/qits-trust-layout` and `trust/qits-trust-init`) from
`QITS_TRUST_ANCHORS`, so by the time the hook runs that file already says whether this container's
start carried the anchor. The hook checks it is present and holds at least one
`-----BEGIN CERTIFICATE-----` block before doing anything else. A container started without
`QITS_TRUST_ANCHORS` has a 0-byte `anchors.pem` — the hook logs
`qits-egress-hook: no platform trust anchor, the proxy stays off` to stderr and exports nothing,
starting no forwarder. Skipping this check was a live outage: qits-egress fronts some hosts with a
platform-CA leaf, so a container with the proxy on but no anchor in its trust store failed those
hosts' TLS with `SELF_SIGNED_CERT_IN_CHAIN` (qits-2525).

**`QITS_NETWORK_ACCESS_PROXY=[http://]host[:port]` replaces all of this** (qits-4756). It is for a
container on a machine that reaches the platform only through `qits network-access`: the companion's
address as the container sees it, port 47813 when left out. The hook then starts no forwarder and
makes the companion the https proxy for every host: `HTTPS_PROXY`/`https_proxy`, `NO_PROXY`/`no_proxy`
without the platform's hosts, `NODE_USE_ENV_PROXY=1`, the JVM's https proxy in `JDK_JAVA_OPTIONS`, and
in `MAVEN_ARGS` the switch that makes Maven read it. The companion serves CONNECT only, so plain http
gets no proxy. External https goes through the companion too and not through qits-egress, so
qits-egress puts no secrets into it. An IPv6 literal is not supported. Unset, empty or `off` changes
nothing.

The label is a promise. qits-system-runner hands the Claude login over to qits-egress only when every
container that mounts the credential volume runs an image that carries it. So the image must never
carry the label where the hook cannot work.

**The check is `test-egress-hook.sh`.** It runs the real `qits-trust-init` with a stub `qits` first
on PATH. It covers the happy path (the stub's argv, every exported value, `JDK_JAVA_OPTIONS`
appended to, the forwarder outliving the init), an older CLI answered both ways, a listener that
never comes up, a missing or empty `anchors.pem`, `QITS_EGRESS=off`, no `QITS_DOMAIN`, and the
network-access companion. The
happy-path and CLI/listener cases mint one throwaway self-signed certificate with `openssl` and pass
it as `QITS_TRUST_ANCHORS` so the real `qits-trust-init` populates `anchors.pem` exactly as a
container start would; the missing/empty cases run with no anchor at all, or with the anchor that an
earlier case's `QITS_TRUST_ANCHORS` populated now reset back to empty by `qits-trust-init`'s own
`reset_public` — the same way a plain start without the variable always resets it. The Dockerfile's
`check` target runs it with `--installed` as `nobody`, and the image's last stage depends on that
target, so every build of the image builds it first (qits-3748). The builds
of a node share one loopback and the hook's port 3128 is fixed (qits-5533), so the test runs a copy of
the hook with a free port in its place, and checks in the installed text that the port is 3128. No
check uses `RUN --network=none`: the image builders may not make a network (qits-5760). In installed
mode it also fails when the base's `qits-trust-init` sources no hooks
(`BROWSER_BASE` older than node-browser-base 2026.1125.234117) or the pinned CLI has no
`egress forward` (older than qits-platform-access-cli 2026.1126.33114). To run it without docker,
against a checkout of qits-build-images-oci (needs bash, python3, setsid and openssl):

    sh test-egress-hook.sh ../../qits-build-images/qits-build-images-oci/trust/qits-trust-init

## Building by hand

Log Docker in to the platform's registry first (`qits registry-login`): two images come from there.

    DOCKER_BUILDKIT=1 docker build -t qits/workspace-base:latest .

Expect a long, network-heavy build — roughly 3.4 GB of image, fetching two apt trees, a JDK, node,
a Chromium and several CLIs. CI allows two hours for it.

## Provenance — why this repository exists

Before this repository, the recipe lived only at
`~/code/qits-backend-devel/docker/qits/Dockerfile` as the `workspace` stage of the pre-split
monolith. That was the sole copy, it sat outside every repository, and it existed only on one
developer's disk. No CI could build a workspace image, and three Dockerfile headers elsewhere
pointed at it by a name it did not have.

The `Dockerfile` here is that stage copied verbatim, comments and pinned versions included. The one
change is dropping ` AS workspace` from the `FROM`, since the stage is now the whole image. It
therefore produces the same image the platform runs today.

Since qits-2657 the stage is named again, `workspace-base`, only so the `check` target can build on
it. A build that names no target still gets that stage unchanged; since qits-3748 that build also
builds `check` first, through a bind mount that writes nothing into the image.
