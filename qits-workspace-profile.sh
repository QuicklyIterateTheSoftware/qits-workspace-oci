# Sourced by every login shell (/etc/profile.d). The workspace daemon runs EVERY command it starts
# as `bash -lc` — builds, actions and both coding-agent harnesses — so this
# runs ahead of any build without this image owning an entrypoint and without a change to the
# daemon that is PID 1.
#
# Both fixes are idempotent and both fail soft: a login shell is never worth breaking over them.

# --- 1. give the container's arbitrary uid a name -------------------------------------------------
# The container runs as the deployment host's uid (qits-workspaces passes `--user <uid>`, group 0)
# and this image cannot know that number at build time, so the uid resolves to no user at all.
# Almost every tool is content with that. PostgreSQL is not: `initdb` calls getpwuid() and refuses
# to run when it cannot name its own user —
#
#     initdb: could not look up effective user ID 1000: user does not exist
#
# — so EVERY test that starts an embedded PostgreSQL fails inside a workspace and passes everywhere
# else: a developer machine has a passwd entry, and CI builds in a different image. That makes the
# gap invisible until someone runs a suite here. qits-deployments, qits-githost and
# qits-platform-edge all carry such suites today.
#
# /etc/passwd is group-writable for group 0 (see the Dockerfile, which explains the trade-off);
# the `-w` test is what keeps this silent rather than noisy where it is not.
if ! getent passwd "$(id -u)" >/dev/null 2>&1 && [ -w /etc/passwd ]; then
  printf 'qits:x:%s:%s:qits workspace:%s:/bin/bash\n' \
    "$(id -u)" "$(id -g)" "${HOME:-/workspace}" >> /etc/passwd
fi

# --- 2. point Maven at the platform's repositories ------------------------------------------------
# Every qits pom declares its platform repository as `qits-maven`, with a developer-host default
# address that does not exist inside a container; /etc/qits/maven-settings-token.xml mirrors that
# id to qits-artifacts' hosted maven, routes Maven Central through qits-mirror's cache, and sends
# the container's own QITS_TOKEN to both as a bearer header. MAVEN_ARGS (Maven 3.9+) applies it to
# `./mvnw` as well as `mvn`, which matters because every repository here builds through its wrapper.
#
# THE ADDRESSES ARE CODE, NOT CONFIGURATION (qits-731). The platform's only input is QITS_DOMAIN;
# the hosts and paths are constants, derived here because Maven settings cannot compute a string —
# the file can only read ${env.*}, so this exports what it reads. Whatever qits-workspaces may still
# inject under these two names is overwritten, so the image works the same whether or not the
# service has stopped injecting them. Without QITS_DOMAIN the domain is wohlben.eu, as for the qits
# CLI; never an internal address. The public names answer from inside the platform network too.
qits_domain=${QITS_DOMAIN:-wohlben.eu}
QITS_MAVEN_REPOSITORY_URL="https://registry.qits.$qits_domain/artifacts/maven/maven"
QITS_MAVEN_CENTRAL_URL="https://registry.qits.$qits_domain/artifacts/maven/central"
unset qits_domain

# A NODE-ROUTED LEASE (qits-3004) OVERRIDES EITHER ADDRESS. The runner writes
# /run/qits-node/artifacts.env with the node mirror's own QITS_NODE_MAVEN_REPOSITORY_URL /
# QITS_NODE_MAVEN_CENTRAL_URL for a routed lease, or an empty file otherwise; see
# qits-node-artifacts.sh for why it is parsed line by line and never sourced. A value that is
# absent, or set empty, leaves the derived platform address above untouched — a missing or empty
# file therefore behaves byte for byte as before this existed.
. /etc/qits/qits-node-artifacts.sh
qits_node_artifacts_env=/run/qits-node/artifacts.env
qits_val=$(qits_node_artifact "$qits_node_artifacts_env" QITS_NODE_MAVEN_REPOSITORY_URL) \
  && QITS_MAVEN_REPOSITORY_URL=$qits_val
qits_val=$(qits_node_artifact "$qits_node_artifacts_env" QITS_NODE_MAVEN_CENTRAL_URL) \
  && QITS_MAVEN_CENTRAL_URL=$qits_val
unset qits_node_artifacts_env qits_val

export QITS_MAVEN_REPOSITORY_URL QITS_MAVEN_CENTRAL_URL

# INERT WITHOUT A CREDENTIAL. Both hosts answer 401 anonymously, so routing Maven at them with
# nothing to authenticate with would fail every build that stock Maven Central would have served;
# the settings are applied only when there is something to send: QITS_TOKEN, which
# maven-settings-token.xml sends as a bearer header and never mints. Without it Maven is left on
# stock Maven Central.
case " ${MAVEN_ARGS:-} " in
  # A caller that named its own settings keeps them — a repository's own
  # .qits-maven-settings.xml must still win when someone passes it.
  *" -s "* | *" --settings "*) : ;;
  *)
    if [ -n "${QITS_TOKEN:-}" ]; then
      MAVEN_ARGS="${MAVEN_ARGS:+$MAVEN_ARGS }-s /etc/qits/maven-settings-token.xml"; export MAVEN_ARGS
    fi
    ;;
esac

# --- 3. point Go at the platform's modules (qits-3356) --------------------------------------------
# The same three variables a CI lease gets (qits-ci's CiSlotSpecs and CiSlotAddresses), so `go`
# here never reads proxy.golang.org: GOPROXY is qits-artifacts' hosted modules, then qits-mirror's
# cache of proxy.golang.org, then `off`; GONOSUMDB names the platform's own module prefix, which no
# public checksum database knows. Derived from QITS_DOMAIN like the Maven URLs above, and set over
# whatever the container was created with. QITS_GO_MODULE_PREFIX names the prefix where the sources
# carry another domain than the platform's (qits-4823); the platform's own stays beside it, so no
# private name leaves the platform. A value that is no such prefix is left out: it would switch the
# checksums of foreign modules off.
qits_domain=${QITS_DOMAIN:-wohlben.eu}
GOPROXY="https://registry.qits.$qits_domain/artifacts/go/go,https://registry.qits.$qits_domain/artifacts/go/golang,off"
GONOSUMDB="qits.$qits_domain"
case "${QITS_GO_MODULE_PREFIX:-}" in
  "$GONOSUMDB" | *[!0-9a-z.-]*) ;;
  qits.?*.?*) GONOSUMDB="$QITS_GO_MODULE_PREFIX,$GONOSUMDB" ;;
esac
unset qits_domain

# A node-routed lease uses the node mirror's two Go paths instead (QITS_NODE_GOPROXY, written by the
# runner since qits-3308), read the same way as the Maven URLs. Absent or empty: the value above.
qits_val=$(qits_node_artifact /run/qits-node/artifacts.env QITS_NODE_GOPROXY) && GOPROXY=$qits_val
unset qits_val
export GOPROXY GONOSUMDB

# THE CREDENTIAL, AS CI GIVES IT: GOAUTH names a command that answers the two https platform hosts
# with QITS_TOKEN as a bearer. go sends GOAUTH headers over https only, so the http node mirror
# never gets the token. Without QITS_TOKEN, GOAUTH is left alone, as the Maven settings are.
if [ -n "${QITS_TOKEN:-}" ]; then
  GOAUTH=/etc/qits/qits-goauth; export GOAUTH
fi
