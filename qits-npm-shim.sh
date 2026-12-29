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
# AND PNPM (qits-5494, qits-5851), for both pnpm 10 and pnpm 12: a repository with a pnpm-lock.yaml
# installs from the same two registries. pnpm 10 reads npm's `npm_config_*` names from the
# environment; pnpm 11 and newer ignore `npm_config_*` and read `pnpm_config_*` plus CLI flags and
# userconfig instead. So when invoked as `pnpm`, this shim also:
#
#   * for pnpm 11+ (or when no ancestor `package.json` pins pnpm 10 or older), prepends
#     `--config.@qits:registry=<url>` to `/usr/bin/pnpm` (outranks a project `.npmrc`, since pnpm 11+
#     dropped `npm_config_*` and ignores `pnpm_config_@qits:registry`). For pnpm <= 10, that flag is
#     omitted: pnpm 10 already reads `npm_config_@qits:registry` from the environment (which outranks
#     project `.npmrc`), whereas a leading `--config.*` flag breaks pnpm 10's npm-passthrough
#     commands such as `pnpm view` (`ERR_PNPM_RECURSIVE_EXEC_FIRST_FAIL Command "view" not found`);
#   * sets `pnpm_config_registry`, `pnpm_config_noproxy` (when node-routed), and forwards
#     `npm_config_store_dir` to `pnpm_config_store_dir` when the latter is unset;
#   * when `QITS_TOKEN` is set, atomically writes a container-local, token-free file under `/tmp`
#     (`/tmp/qits-pnpm-auth-<uid>-<host>.npmrc`, mode 0600) containing ONLY literal `${QITS_TOKEN}`
#     placeholders for the host and both registry paths, and points `pnpm_config_userconfig` at it
#     (so pnpm expands `QITS_TOKEN` from the environment at runtime, never persists a secret on disk,
#     and ignores any stale `$HOME/.npmrc`, qits-1918). Without `QITS_TOKEN`, no file is written and
#     `pnpm_config_userconfig` is not set.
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

qits_invoked=${0##*/}
case "$qits_invoked" in
  npx) qits_real=/usr/bin/npx ;;
  # pnpm is corepack's shim, which dispatches to the version a repository's `packageManager` names
  # from COREPACK_HOME (qits-5494, qits-5851).
  pnpm) qits_real=/usr/bin/pnpm ;;
  *) qits_real=/usr/bin/npm ;;
esac

# A NODE-ROUTED LEASE (qits-3004) OVERRIDES EITHER REGISTRY with the node mirror's own address,
# read from /run/qits-node/artifacts.env the same way the Maven profile reads it — see
# /etc/qits/qits-node-artifacts.sh, shared with that profile, for why it is parsed rather than
# sourced.
# The `_authToken` keys below are UNCHANGED either way: they stay keyed to the platform
# hostname, which is exactly what makes them harmless when routed (npm and pnpm only ever send a
# host's key to that host, so they simply go unused), and the node mirror gateway gets no key of its
# own — it is reached over the lease network, not the public edge, and needs none.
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
# curl and the JVM understand but npm/pnpm do not: they match noproxy entries against the host name
# only, so requests sent the node mirror's gateway address to the proxy, which refuses a passthrough
# (403 "passthrough refused", found verifying qits-3004). So a routed lease adds the mirror's own
# host, exactly as the URL names it, to noproxy, after whatever the environment already lists.
qits_noproxy=
if [ -n "$qits_node_hosts" ]; then
  if [ "$qits_invoked" = pnpm ]; then
    qits_noproxy=${pnpm_config_noproxy:-${npm_config_noproxy:-${NO_PROXY:-${no_proxy:-}}}}
  else
    qits_noproxy=${npm_config_noproxy:-${NO_PROXY:-${no_proxy:-}}}
  fi
  for qits_url in $qits_node_hosts; do
    qits_host=${qits_url#*://}
    qits_host=${qits_host%%/*}
    qits_host=${qits_host%%:*}
    qits_noproxy="${qits_noproxy:+$qits_noproxy,}$qits_host"
  done
fi

if [ "$qits_invoked" = pnpm ]; then
  # pnpm 11+ dropped `npm_config_*` and ignores `pnpm_config_@qits:registry`, so it needs
  # `--config.@qits:registry=<url>` on the command line to outrank a project `.npmrc`. pnpm <= 10
  # already reads `npm_config_@qits:registry` from the environment (outranking project `.npmrc`),
  # and a leading `--config.*` flag breaks pnpm 10's npm-passthrough commands (`pnpm view`, etc.).
  # Mirror corepack's upward walk from $PWD for `packageManager` so pnpm <= 10 omits the flag.
  qits_pnpm_major=
  qits_dir=$PWD
  while :; do
    if [ -f "$qits_dir/package.json" ] && [ -r "$qits_dir/package.json" ]; then
      qits_pm=$(sed -n 's/.*"packageManager"[[:space:]]*:[[:space:]]*"pnpm@\([0-9][0-9]*\)[^"]*".*/\1/p' "$qits_dir/package.json" | head -n 1)
      if [ -n "$qits_pm" ]; then
        qits_pnpm_major=$qits_pm
        break
      fi
    fi
    case "$qits_dir" in
      /|'') break ;;
      *) qits_dir=${qits_dir%/*}; [ -n "$qits_dir" ] || qits_dir=/ ;;
    esac
  done
  if [ -z "$qits_pnpm_major" ] || [ "$qits_pnpm_major" -ge 11 ]; then
    set -- "$qits_real" "--config.@qits:registry=$qits_registry_url" "$@"
  else
    set -- "$qits_real" "$@"
  fi
  set -- "pnpm_config_registry=$qits_proxy_url" "$@"
  if [ -n "$qits_noproxy" ]; then
    set -- "pnpm_config_noproxy=$qits_noproxy" "$@"
  fi
  if [ -z "${pnpm_config_store_dir+x}" ] && [ -n "${npm_config_store_dir:-}" ]; then
    set -- "pnpm_config_store_dir=$npm_config_store_dir" "$@"
  fi
  if [ -n "${QITS_TOKEN:-}" ]; then
    qits_uid=$(id -u)
    qits_hosted_safe=$(printf '%s' "$qits_hosted" | tr -c 'A-Za-z0-9._-' '_')
    qits_pnpm_rc="/tmp/qits-pnpm-auth-${qits_uid}-${qits_hosted_safe}.npmrc"
    qits_pnpm_tmp=$(mktemp "/tmp/qits-pnpm-auth-${qits_uid}.XXXXXX")
    chmod 0600 "$qits_pnpm_tmp"
    # Literal ${QITS_TOKEN} placeholders only — never expand QITS_TOKEN into the file.
    printf '//%s/:_authToken=${QITS_TOKEN}\n//%s/artifacts/npm/npm/:_authToken=${QITS_TOKEN}\n//%s/artifacts/npm/npmjs/:_authToken=${QITS_TOKEN}\n' \
      "$qits_hosted" "$qits_hosted" "$qits_hosted" > "$qits_pnpm_tmp"
    mv -f "$qits_pnpm_tmp" "$qits_pnpm_rc"
    set -- "pnpm_config_userconfig=$qits_pnpm_rc" "$@"
  fi
else
  set -- "$qits_real" "$@"
fi

if [ -n "${QITS_TOKEN:-}" ]; then
  set -- "npm_config_//$qits_hosted/:_authToken=$QITS_TOKEN" \
    "npm_config_//$qits_hosted/artifacts/npm/npm/:_authToken=$QITS_TOKEN" \
    "npm_config_//$qits_hosted/artifacts/npm/npmjs/:_authToken=$QITS_TOKEN" "$@"
fi

if [ -n "$qits_noproxy" ]; then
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
