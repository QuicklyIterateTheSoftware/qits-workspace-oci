#!/bin/sh
# npm, npx and pnpm, pointed at the platform's two npm registries and carrying the container's credential
# for both of them.
#
# WHY NPX TOO (qits-2254). /usr/bin/npx is the real npm's npx-cli.js, a separate executable that
# bypasses this shim entirely when it is the only one shadowed. A fetching npx run inside a
# repository whose project .npmrc names the platform hosts therefore went out with no credential and
# answered E401. This same file is installed as /usr/local/bin/npx too (a symlink to this script
# keeps the invoked name, which is how it tells which real binary to run below), so npx now carries
# the same registries and tokens npm does. One more thing follows from that: a workspace never needs
# a token file at all — no ~/.npmrc (HOME is shared across every agent container, qits-1918) and no
# NPM_CONFIG_USERCONFIG pointing somewhere else — because npm and npx on PATH already carry it.
#
# AND PNPM (qits-5494), the same way: a repository with a pnpm-lock.yaml installs from the same two
# registries, and pnpm 10 reads npm's configuration names from the environment. pnpm 11 and newer do
# not, so a repository's `packageManager` must stay on 10.
#
# THE ADDRESSES ARE CODE, NOT CONFIGURATION. The platform's only input is QITS_DOMAIN, the bare
# public domain; the hosts and paths below are constants of the platform (qits-731), the same ones
# every other consumer derives:
#
#   * the @qits scope   — qits-artifacts' hosted npm, https://registry.qits.<domain>/artifacts/npm/npm/
#   * everything else   — qits-mirror's npmjs cache,  https://mirror.qits.<domain>/npm/npmjs/
#
# Without QITS_DOMAIN the domain is wohlben.eu, the way the qits CLI's IdpUrl falls back; never an
# internal address. Nothing injected by qits-workspaces is read: npm_config_registry is SET here,
# and overrides whatever the container was created with, so this works the same whether or not
# the service still injects one. The public names answer from inside the platform network too
# (hairpin), so one address serves a workspace and a developer host alike — which is also why a
# lockfile written here records an address that resolves everywhere, and nothing ever rewrites one.
#
# WHY A SHIM AND NOT ENVIRONMENT. npm's only spelling for a scoped registry is the config key
# `@qits:registry`, whose environment form is `npm_config_@qits:registry` — a name containing `@`
# and `:`. That name cannot travel the normal route:
#
#   * qits-containers refuses it (`Invalid environment key`), and rightly: its env keys are
#     POSIX-shaped on purpose, and widening a platform-wide validator to admit one tool's
#     convention is the wrong trade; and
#   * a shell cannot create it either — `export 'npm_config_@qits:registry=…'` is "not a valid
#     identifier" in every POSIX shell — so /etc/profile.d cannot set it, the way it does set
#     MAVEN_ARGS.
#
# A process CAN inherit such a name (measured: bash passes it through untouched and `npm config get
# @qits:registry` reads it), which is what makes `env` in the exec below work where `export` cannot.
#
# WHY NOT A .npmrc. npm ranks a PROJECT .npmrc above the user and global ones, and a repository may
# commit one naming some other registry. Only the command line and the environment outrank it, so
# nothing written to a file in HOME could win — and nothing here touches the disk at all.
#
# THE CREDENTIAL, BY THE SAME ROUTE. Both public hosts answer 401 anonymously. They accept the
# container's own opaque qits_tok_ token, QITS_TOKEN — minted and injected by qits-workspaces into a
# runner-placed workspace container, and into an admin or editor workspace (DIRECT-placed on
# qits-containers) as well — as a bearer, which is exactly npm's per-registry `_authToken`. There
# is nothing to base64 and nothing to encode: the key carries the token itself. npm keys it by
# "nerf-dart", `//<host>/:_authToken`, and its environment form `npm_config_//<host>/:_authToken`
# is the same kind of name as the scope's — `/` and `:` in it, no shell can export it — so it rides
# the same `env` exec. npm looks a request's credential up by walking its URL's path back towards
# the host, so a host-level key covers every packument and tarball that host serves (a lockfile's
# `resolved` URLs included) and nothing on any other host: the credential never leaves for a
# registry that did not ask for it. TWO KEYS PER HOST, not one: the host-level key above, plus a
# second, path-level key scoped to this registry's own path (`/artifacts/npm/npm/` on the hosted
# side, `/npm/npmjs/` on the proxy side). npm does not pick the key by layer first — env over user
# over global — it picks by SPECIFICITY first, the longest path prefix of the request URL that has
# a key in ANY layer, and only breaks a tie between two equally specific keys by layer. A
# hand-written path-level key sitting in a lower layer — a stale token written into a shared
# HOME's ~/.npmrc, which is exactly what every agent container's /claude-home can carry (qits-1918)
# — therefore outranks this env's host-level key outright, because it is the more specific of the
# two, not because it loses on layer. Carrying the path-level key too, at the same env layer and
# the same token, closes that: it is then at least as specific as anything a lower layer could
# define at this path, so the container's own token wins regardless of what HOME has lying around.
#
# Without QITS_TOKEN the registries are still set and no auth key is added; the hosts will then
# refuse, which names the missing credential rather than hiding it behind a fallback. An explicit
# `--registry` on the command line still outranks all of this, as npm intends.
qits_domain=${QITS_DOMAIN:-wohlben.eu}
qits_hosted="registry.qits.$qits_domain"
qits_registry_url="https://$qits_hosted/artifacts/npm/npm/"
qits_proxy_url="https://$qits_hosted/artifacts/npm/npmjs/"
case "${0##*/}" in
  npx) qits_real=/usr/bin/npx ;;
  # pnpm reads the same names (qits-5494). It is corepack's, which fetches the version a repository's
  # `packageManager` names from registry.npmjs.org.
  pnpm) qits_real=/usr/bin/pnpm ;;
  *) qits_real=/usr/bin/npm ;;
esac
set -- "$qits_real" "$@"
if [ -n "${QITS_TOKEN:-}" ]; then
  set -- "npm_config_//$qits_hosted/:_authToken=$QITS_TOKEN" \
    "npm_config_//$qits_hosted/artifacts/npm/npm/:_authToken=$QITS_TOKEN" \
    "npm_config_//$qits_hosted/artifacts/npm/npmjs/:_authToken=$QITS_TOKEN" "$@"
fi

# A NODE-ROUTED LEASE (qits-3004) OVERRIDES EITHER REGISTRY with the node mirror's own address,
# read from /run/qits-node/artifacts.env the same way the Maven profile reads it — see
# /etc/qits/qits-node-artifacts.sh, shared with that profile, for why it is parsed rather than
# sourced.
# The four `_authToken` keys above are UNCHANGED either way: they stay keyed to the platform
# hostnames, which is exactly what makes them harmless when routed (npm only ever sends a host's
# key to that host, so they simply go unused), and the node mirror gateway gets no key of its own —
# it is reached over the lease network, not the public edge, and needs none.
. /etc/qits/qits-node-artifacts.sh
qits_node_artifacts_env=/run/qits-node/artifacts.env
qits_node_hosts=
qits_replace_host=
qits_val=$(qits_node_artifact "$qits_node_artifacts_env" QITS_NODE_NPM_PROXY_URL) \
  && qits_proxy_url=$qits_val && qits_node_hosts=$qits_val && qits_replace_host=always
qits_val=$(qits_node_artifact "$qits_node_artifacts_env" QITS_NODE_NPM_REGISTRY_URL) \
  && qits_registry_url=$qits_val && qits_node_hosts="$qits_node_hosts $qits_val"

# THE NODE MIRROR IS NEVER REACHED THROUGH THE EGRESS PROXY. The egress hook routes outbound HTTP
# through qits-egress and exempts the private ranges in NO_PROXY as CIDRs (192.168.0.0/16, …), which
# curl and the JVM understand but npm does not: npm matches noproxy entries against the host name
# only, so it sent the node mirror's gateway address to the proxy, which refuses a passthrough
# (403 "passthrough refused", found verifying qits-3004). So a routed lease adds the mirror's own
# host, exactly as the URL names it, to npm's noproxy, after whatever the environment already lists.
if [ -n "$qits_node_hosts" ]; then
  qits_noproxy=${npm_config_noproxy:-${NO_PROXY:-${no_proxy:-}}}
  for qits_url in $qits_node_hosts; do
    qits_host=${qits_url#*://}
    qits_host=${qits_host%%/*}
    qits_host=${qits_host%%:*}
    qits_noproxy="${qits_noproxy:+$qits_noproxy,}$qits_host"
  done
  set -- "npm_config_noproxy=$qits_noproxy" "$@"
fi

# A LOCKFILE INSTALL READS THROUGH IT TOO (qits-3294). `npm ci` fetches every tarball from the
# lockfile's `resolved` url, which names the platform hosts (and must: qits-ci-service checks the
# origins, and nothing rewrites a lockfile), not from the registry set above. While the default
# registry is the node mirror, `replace-registry-host=always` makes npm fetch each one from the
# DEFAULT registry's host instead — the @qits scope's too, which is why it follows the proxy URL
# and not the hosted one — keeping the lockfile's own path, which the node mirror answers by that
# path. Unrouted, npm's own default stays: `always` would send @qits tarballs to the proxy.
if [ -n "$qits_replace_host" ]; then
  set -- "npm_config_replace_registry_host=$qits_replace_host" "$@"
fi

exec env \
  "npm_config_registry=$qits_proxy_url" \
  "npm_config_@qits:registry=$qits_registry_url" \
  "$@"
