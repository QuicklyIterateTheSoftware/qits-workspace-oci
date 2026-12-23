#!/bin/sh
# THE GO PROFILE TEST (qits-3356): proves that /etc/profile.d/qits-workspace.sh points `go` at the
# platform only, as a CI lease does, and that a node-routed lease's QITS_NODE_GOPROXY replaces it.
#
# It asserts, for a login shell with QITS_DOMAIN=t.example:
#   - no /run/qits-node/artifacts.env (the option off, or a lease without the mount): GOPROXY is the
#     hosted modules, then qits-mirror, then off; GONOSUMDB=qits.t.example; a GOPROXY the container
#     was created with is replaced;
#   - QITS_GO_MODULE_PREFIX=qits.sources.example: GONOSUMDB names it beside qits.t.example; a value
#     that is no such prefix, or the domain's own, changes nothing;
#   - an empty file (a lease that is not routed), and a file whose QITS_NODE_GOPROXY is empty or
#     beside junk lines: the same platform value;
#   - a file naming QITS_NODE_GOPROXY (the option on): exactly that value, GONOSUMDB unchanged;
#   - GOAUTH is /etc/qits/qits-goauth with QITS_TOKEN and unset without it, and `go env` agrees;
#   - qits-goauth answers the two https platform hosts with the bearer, and nothing without a token
#     or a domain;
#   - the credential never reaches the http node mirror: `go mod download` against a plain http
#     stub on 127.0.0.1, with GOAUTH and QITS_TOKEN set, sends requests with no Authorization header.
#
# Run inside the built image (the Dockerfile's `check` target), as root: it writes
# /run/qits-node/artifacts.env, the path the profile reads, and removes it again.
set -eu

profile=/etc/profile.d/qits-workspace.sh
env_dir=/run/qits-node
env_file=$env_dir/artifacts.env
platform="https://registry.qits.t.example/artifacts/go/go,https://registry.qits.t.example/artifacts/go/golang,off"
node_gw=10.0.0.5:47380
node="http://$node_gw/artifacts/registry/artifacts/go/go,http://$node_gw/artifacts/registry/artifacts/go/golang,off"
tmp=$(mktemp -d)
server=
cleanup() {
  [ -z "$server" ] || kill "$server" 2>/dev/null || true
  rm -rf "$tmp" "$env_dir"
}
trap cleanup EXIT

fail() {
  echo "test-go-profile: $*" >&2
  exit 1
}

# What a login shell resolves: GOPROXY|GONOSUMDB|GOAUTH. Extra NAME=value arguments go into the
# otherwise empty environment.
resolved() {
  env -i PATH=/usr/local/bin:/usr/bin:/bin HOME="$tmp" QITS_DOMAIN=t.example "$@" \
    bash -c ". $profile; printf '%s|%s|%s' \"\$GOPROXY\" \"\$GONOSUMDB\" \"\${GOAUTH:-}\""
}

expect() {
  name=$1 want=$2
  shift 2
  got=$(resolved "$@")
  [ "$got" = "$want" ] || fail "$name: got '$got', want '$want'"
}

rm -rf "$env_dir"
expect "no artifacts.env" "$platform|qits.t.example|"
expect "no artifacts.env, a token" "$platform|qits.t.example|/etc/qits/qits-goauth" QITS_TOKEN=tok
expect "a GOPROXY from the container" "$platform|qits.t.example|" \
  GOPROXY=https://proxy.golang.org,direct GONOSUMDB=elsewhere

# The prefix of the platform's modules, where the sources carry another domain (qits-4830).
expect "another module prefix" "$platform|qits.sources.example,qits.t.example|" QITS_GO_MODULE_PREFIX=qits.sources.example
expect "the domain's own module prefix" "$platform|qits.t.example|" QITS_GO_MODULE_PREFIX=qits.t.example
for bad in "" github.com qits qits.org "qits.*.org" qits.a.example,github.com "qits.a.example github.com"; do
  expect "the module prefix '$bad'" "$platform|qits.t.example|" QITS_GO_MODULE_PREFIX="$bad"
done

mkdir -p "$env_dir"
: > "$env_file"
expect "an empty artifacts.env" "$platform|qits.t.example|"

printf 'JUNK LINE WITH NO EQUALS\n# a comment\nQITS_NODE_GOPROXY=\nQITS_NODE_MAVEN_REPOSITORY_URL=http://%s/x\n' \
  "$node_gw" > "$env_file"
expect "QITS_NODE_GOPROXY set empty" "$platform|qits.t.example|"

printf 'QITS_NODE_MAVEN_REPOSITORY_URL=http://%s/x\nQITS_NODE_GOPROXY=%s\n' "$node_gw" "$node" > "$env_file"
expect "QITS_NODE_GOPROXY set" "$node|qits.t.example|"
expect "QITS_NODE_GOPROXY set, a token" "$node|qits.t.example|/etc/qits/qits-goauth" QITS_TOKEN=tok

# go reads the same three values.
got=$(env -i PATH=/usr/local/bin:/usr/bin:/bin HOME="$tmp" QITS_DOMAIN=t.example QITS_TOKEN=tok \
  bash -c ". $profile; go env GOPROXY GONOSUMDB GOAUTH" | tr '\n' '|')
[ "$got" = "$node|qits.t.example|/etc/qits/qits-goauth|" ] || fail "go env: got '$got'"

# The GOAUTH command: the https platform host and the bearer, or nothing.
got=$(env -i QITS_DOMAIN=t.example QITS_TOKEN=tok /etc/qits/qits-goauth https://registry.qits.t.example/x)
want=$(printf 'https://registry.qits.t.example\n\nAuthorization: Bearer tok\n')
[ "$got" = "$want" ] || fail "qits-goauth with a token: got '$got'"
[ -z "$(env -i QITS_DOMAIN=t.example /etc/qits/qits-goauth)" ] || fail "qits-goauth answered without a token"
[ -z "$(env -i QITS_TOKEN=tok /etc/qits/qits-goauth)" ] || fail "qits-goauth answered without a domain"

# The http node mirror gets no credential: a stub that records each request's Authorization
# header and answers 404, so go falls through to `off` and fails.
python3 -c '
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(sys.argv[2], "a") as f:
            f.write("%s auth=%s\n" % (self.path, self.headers.get("Authorization")))
        self.send_response(404)
        self.end_headers()
    def log_message(self, *args):
        pass
server = http.server.HTTPServer(("127.0.0.1", 0), H)
with open(sys.argv[1] + ".tmp", "w") as f:
    f.write(str(server.server_address[1]))
import os
os.rename(sys.argv[1] + ".tmp", sys.argv[1])
server.serve_forever()
' "$tmp/port" "$tmp/requests" &
server=$!
i=0
while [ ! -s "$tmp/port" ]; do
  i=$((i + 1))
  [ "$i" -le 50 ] || fail "the http stub did not start"
  sleep 0.1
done
stub=127.0.0.1:$(cat "$tmp/port")
printf 'QITS_NODE_GOPROXY=http://%s/artifacts/registry/artifacts/go/go,http://%s/artifacts/registry/artifacts/go/golang,off\n' \
  "$stub" "$stub" > "$env_file"
if env -i PATH=/usr/local/bin:/usr/bin:/bin HOME="$tmp" QITS_DOMAIN=t.example QITS_TOKEN=tok \
  GOPATH="$tmp/go" GOCACHE="$tmp/go-build" GOTOOLCHAIN=local \
  bash -c ". $profile; cd $tmp && go mod download example.com/qits3356@v1.0.0" >"$tmp/go.out" 2>&1; then
  fail "go mod download succeeded against a stub that answers 404"
fi
grep -q '^/artifacts/registry/artifacts/go/go/example.com/qits3356/@v/v1.0.0' "$tmp/requests" \
  || fail "go did not ask the node mirror's hosted path: $(cat "$tmp/requests" "$tmp/go.out")"
grep -q '^/artifacts/registry/artifacts/go/golang/example.com/qits3356/@v/v1.0.0' "$tmp/requests" \
  || fail "go did not fall through to the node mirror's proxy path: $(cat "$tmp/requests")"
if grep -v ' auth=None$' "$tmp/requests"; then
  fail "go sent a credential to the http node mirror"
fi

echo "test-go-profile: ok"
