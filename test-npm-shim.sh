#!/bin/sh
# THE NPM / NPX / PNPM SHIM TEST (qits-5851): proves offline that /usr/local/bin/{npm,npx,pnpm}
# authenticates and routes npm, npx, pnpm@10.33.0, and pnpm@12.31.0 against the platform registries
# and a node-routed mirror, without ever persisting QITS_TOKEN to disk.
#
# Run inside the built image (the Dockerfile's `check` target), both as root
# (which also exercises /run/qits-node/artifacts.env) and as `nobody` (which proves COREPACK_HOME
# and pnpm-native work offline for an arbitrary non-root uid). Offline without a network of its own
# (qits-5760): corepack may not download (COREPACK_ENABLE_NETWORK=0), and every command has the stub
# below as its https proxy, which takes any host and logs it.
#
# Optional flags for local testing:
#   --shim <path>            test a candidate qits-npm-shim.sh instead of /usr/local/bin/npm
#   --versions "<v1> <v2>"   override the pnpm versions to test (default: "10.33.0 12.31.0")
set -eu

shim=/usr/local/bin/npm
pnpm_versions="10.33.0 12.31.0"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --shim) shim=$2; shift 2 ;;
    --versions) pnpm_versions=$2; shift 2 ;;
    *) echo "test-npm-shim: unknown argument: $1" >&2; exit 2 ;;
  esac
done

uid=$(id -u)
env_dir=/run/qits-node
env_file=$env_dir/artifacts.env
can_route=0
if [ "$uid" = 0 ]; then
  can_route=1
fi

tmp=$(mktemp -d /tmp/qits-test-npm-shim.XXXXXX)
server=
cleanup() {
  [ -z "$server" ] || kill "$server" 2>/dev/null || true
  rm -rf "$tmp"
  rm -f "/tmp/qits-pnpm-auth-${uid}-"*.npmrc
  if [ "$can_route" = 1 ] && [ "$env_dir" = /run/qits-node ]; then
    rm -rf "$env_dir"
  fi
}
trap cleanup EXIT

fail() {
  echo "test-npm-shim: $*" >&2
  exit 1
}

# If testing a candidate shim, expose npm/npx/pnpm symlinks ahead of /usr/local/bin on PATH, and
# redirect the temporary copy's artifacts.env path into $tmp so both unrouted and routed cases can
# be exercised locally without touching /run/qits-node.
bin_path=/usr/local/bin:/usr/bin:/bin
if [ "$shim" != /usr/local/bin/npm ]; then
  mkdir -p "$tmp/bin"
  env_dir="$tmp/qits-node"
  env_file="$env_dir/artifacts.env"
  can_route=1
  sed "s|^qits_node_artifacts_env=/run/qits-node/artifacts.env\$|qits_node_artifacts_env=$env_file|" \
    "$shim" > "$tmp/bin/npm"
  chmod 0755 "$tmp/bin/npm"
  ln -s npm "$tmp/bin/npx"
  ln -s npm "$tmp/bin/pnpm"
  bin_path="$tmp/bin:$bin_path"
fi

# Mint a throwaway CA + leaf cert for registry.qits.t.example (basicConstraints=CA:FALSE on the
# leaf so both rustls in pnpm 12 and OpenSSL in Node/pnpm 10/npm accept it).
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$tmp/ca.key" -out "$tmp/ca.pem" \
  -subj "/CN=qits-test-ca" \
  -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=critical,keyCertSign" \
  -days 1 >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes -keyout "$tmp/leaf.key" -out "$tmp/leaf.csr" \
  -subj "/CN=registry.qits.t.example" >/dev/null 2>&1
printf 'basicConstraints=CA:FALSE\nsubjectAltName=DNS:registry.qits.t.example\n' > "$tmp/leaf.ext"
openssl x509 -req -in "$tmp/leaf.csr" -CA "$tmp/ca.pem" -CAkey "$tmp/ca.key" -CAcreateserial \
  -out "$tmp/leaf.pem" -days 1 -extfile "$tmp/leaf.ext" >/dev/null 2>&1

# Local loopback stub:
#   - HTTPS CONNECT tunnels for registry.qits.t.example -> terminated with leaf.pem, logged with plain=false
#   - Plain HTTP requests (simulating the node mirror on 127.0.0.1) -> logged with plain=true
# Every request answers 404 JSON so view commands return immediately after sending headers.
req_log="$tmp/requests.jsonl"
: > "$req_log"
node -e '
const http = require("http");
const tls = require("tls");
const fs = require("fs");
const key = fs.readFileSync(process.argv[1]);
const cert = fs.readFileSync(process.argv[2]);
const logFile = process.argv[3];
const portFile = process.argv[4];

function record(plain, req, res) {
  const entry = {
    plain,
    host: req.headers.host || null,
    url: req.url || null,
    auth: req.headers.authorization || null,
  };
  fs.appendFileSync(logFile, JSON.stringify(entry) + "\n");
  res.writeHead(404, { "content-type": "application/json" });
  res.end(JSON.stringify({ error: "not found" }));
}

const inner = http.createServer((req, res) => record(false, req, res));
const server = http.createServer((req, res) => record(true, req, res));

server.on("connect", (req, clientSocket, head) => {
  clientSocket.write("HTTP/1.1 200 Connection Established\r\n\r\n");
  const tlsSock = new tls.TLSSocket(clientSocket, { isServer: true, key, cert });
  tlsSock.on("error", () => {});
  clientSocket.on("error", () => {});
  if (head && head.length) tlsSock.unshift(head);
  inner.emit("connection", tlsSock);
});

server.listen(0, "127.0.0.1", () => {
  fs.writeFileSync(portFile + ".tmp", String(server.address().port));
  fs.renameSync(portFile + ".tmp", portFile);
});
' "$tmp/leaf.key" "$tmp/leaf.pem" "$req_log" "$tmp/port" &
server=$!

i=0
while [ ! -s "$tmp/port" ]; do
  i=$((i + 1))
  [ "$i" -le 100 ] || fail "local stub server did not start"
  sleep 0.05
done
port=$(cat "$tmp/port")
stub_proxy="http://127.0.0.1:$port"

# Assert a JSONL request log matches expectations via node (exact JSON parsing, no regex fragility).
cmd_log="$tmp/cmd.log"
: > "$cmd_log"

assert_requests() {
  desc=$1
  expr=$2
  node -e '
const fs = require("fs");
const lines = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").filter(Boolean);
const reqs = lines.map((l) => JSON.parse(l));
const fn = new Function("reqs", process.argv[2]);
if (!fn(reqs)) {
  console.error("Assertion failed (" + process.argv[3] + "); requests were:\n" + JSON.stringify(reqs, null, 2));
  const out = fs.existsSync(process.argv[4]) ? fs.readFileSync(process.argv[4], "utf8").trim() : "";
  if (out) console.error("Command output was:\n" + out);
  process.exit(1);
}
' "$req_log" "$expr" "$desc" "$cmd_log" || fail "$desc"
}

run_in() {
  dir=$1
  home_dir=$2
  shift 2
  (
    cd "$dir"
    env -i \
      PATH="$bin_path" \
      HOME="$home_dir" \
      COREPACK_HOME="${COREPACK_HOME:-/opt/corepack}" \
      COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
      COREPACK_ENABLE_NETWORK=0 \
      QITS_DOMAIN=t.example \
      HTTPS_PROXY="$stub_proxy" \
      https_proxy="$stub_proxy" \
      NODE_EXTRA_CA_CERTS="$tmp/ca.pem" \
      npm_config_cafile="$tmp/ca.pem" \
      npm_config_fetch_retries=0 \
      pnpm_config_cafile="$tmp/ca.pem" \
      pnpm_config_fetch_retries=0 \
      pnpm_config_pm_on_fail=ignore \
      "$@"
  )
}

token="dummy-test-token"
auth_rc="/tmp/qits-pnpm-auth-${uid}-registry.qits.t.example.npmrc"

# --- pnpm tests (both 10.33.0 and 12.31.0) -------------------------------------------------------
for ver in $pnpm_versions; do
  proj="$tmp/proj-$ver"
  home_stale="$tmp/home-stale-$ver"
  home_clean="$tmp/home-clean-$ver"
  mkdir -p "$proj" "$home_stale" "$home_clean"
  printf '{"name":"selftest","packageManager":"pnpm@%s"}\n' "$ver" > "$proj/package.json"
  # Project .npmrc trying to hijack both registries — the shim must outrank it.
  printf 'registry=https://evil.example/unscoped/\n@qits:registry=https://evil.example/scoped/\n' \
    > "$proj/.npmrc"
  # Stale $HOME/.npmrc (qits-1918) — must never win over QITS_TOKEN.
  printf '//registry.qits.t.example/:_authToken=stale-home-token\n//registry.qits.t.example/artifacts/npm/npm/:_authToken=stale-home-token\n//registry.qits.t.example/artifacts/npm/npmjs/:_authToken=stale-home-token\n' \
    > "$home_stale/.npmrc"

  # 1) Corepack dispatches to the exact pinned version offline, including from a subdirectory.
  got_ver=$(run_in "$proj" "$home_clean" pnpm --version | tail -n 1)
  [ "$got_ver" = "$ver" ] || fail "pnpm@$ver: pnpm --version printed '$got_ver'"
  mkdir -p "$proj/packages/sub"
  got_scoped=$(run_in "$proj/packages/sub" "$home_clean" pnpm config get @qits:registry | tail -n 1)
  [ "$got_scoped" = "https://registry.qits.t.example/artifacts/npm/npm/" ] \
    || fail "pnpm@$ver: subdir @qits:registry mismatch (got '$got_scoped')"

  # 2) Authenticated requests to the platform host (scoped + unscoped), overriding project .npmrc
  #    and ignoring stale $HOME/.npmrc.
  if [ "$can_route" = 1 ]; then rm -rf "$env_dir"; fi
  rm -f "/tmp/qits-pnpm-auth-${uid}-"*.npmrc
  : > "$req_log"
  : > "$cmd_log"
  run_in "$proj" "$home_stale" QITS_TOKEN="$token" pnpm view @qits/test-pkg >>"$cmd_log" 2>&1 || true
  run_in "$proj" "$home_stale" QITS_TOKEN="$token" pnpm view test-unscoped-pkg >>"$cmd_log" 2>&1 || true

  assert_requests "pnpm@$ver sends Bearer token to platform host for @qits and unscoped" '
    const scoped = reqs.find(r => !r.plain && r.host === "registry.qits.t.example"
      && /^\/artifacts\/npm\/npm\/@qits(%2[fF]|\/)test-pkg/.test(r.url)
      && r.auth === "Bearer dummy-test-token");
    const unscoped = reqs.find(r => !r.plain && r.host === "registry.qits.t.example"
      && /^\/artifacts\/npm\/npmjs\/test-unscoped-pkg/.test(r.url)
      && r.auth === "Bearer dummy-test-token");
    const badHost = reqs.some(r => r.host !== "registry.qits.t.example");
    const stale = reqs.some(r => r.auth && r.auth.includes("stale-home-token"));
    return Boolean(scoped && unscoped && !badHost && !stale);
  '

  # 3) Token-free /tmp userconfig: exists, mode 600, literal ${QITS_TOKEN}, ZERO literal secret bytes.
  [ -f "$auth_rc" ] || fail "pnpm@$ver: expected $auth_rc to exist"
  mode=$(stat -c %a "$auth_rc")
  [ "$mode" = 600 ] || fail "pnpm@$ver: expected $auth_rc mode 600, got $mode"
  grep -qF '//registry.qits.t.example/:_authToken=${QITS_TOKEN}' "$auth_rc" \
    || fail "pnpm@$ver: missing host-level placeholder in $auth_rc"
  grep -qF '//registry.qits.t.example/artifacts/npm/npm/:_authToken=${QITS_TOKEN}' "$auth_rc" \
    || fail "pnpm@$ver: missing npm path placeholder in $auth_rc"
  grep -qF '//registry.qits.t.example/artifacts/npm/npmjs/:_authToken=${QITS_TOKEN}' "$auth_rc" \
    || fail "pnpm@$ver: missing npmjs path placeholder in $auth_rc"
  if grep -qF "$token" /tmp/qits-pnpm-auth-*.npmrc 2>/dev/null; then
    fail "pnpm@$ver: literal QITS_TOKEN leaked into /tmp/qits-pnpm-auth-*.npmrc"
  fi
  if grep -rqF "$token" "$home_stale" 2>/dev/null; then
    fail "pnpm@$ver: literal QITS_TOKEN leaked into HOME"
  fi

  # 4) Without QITS_TOKEN: no auth header sent and no auth file created.
  rm -f "/tmp/qits-pnpm-auth-${uid}-"*.npmrc
  : > "$req_log"
  : > "$cmd_log"
  run_in "$proj" "$home_clean" pnpm view @qits/test-pkg >>"$cmd_log" 2>&1 || true
  run_in "$proj" "$home_clean" pnpm view test-unscoped-pkg >>"$cmd_log" 2>&1 || true
  if [ -e "$auth_rc" ]; then
    fail "pnpm@$ver: auth file $auth_rc created without QITS_TOKEN"
  fi
  assert_requests "pnpm@$ver sends no Authorization header without QITS_TOKEN" '
    return reqs.length >= 2 && reqs.every(r => !r.plain && r.host === "registry.qits.t.example" && r.auth === null);
  '

  # 5) Node-routed lease (root only): neither scoped nor unscoped sends Authorization to 127.0.0.1.
  if [ "$can_route" = 1 ]; then
    mkdir -p "$env_dir"
    printf 'QITS_NODE_NPM_PROXY_URL=http://127.0.0.1:%s/artifacts/registry/artifacts/npm/npmjs/\nQITS_NODE_NPM_REGISTRY_URL=http://127.0.0.1:%s/artifacts/registry/artifacts/npm/npm/\n' \
      "$port" "$port" > "$env_file"
    : > "$req_log"
    : > "$cmd_log"
    run_in "$proj" "$home_stale" QITS_TOKEN="$token" NO_PROXY=localhost,192.168.0.0/16 \
      pnpm view @qits/test-pkg >>"$cmd_log" 2>&1 || true
    run_in "$proj" "$home_stale" QITS_TOKEN="$token" NO_PROXY=localhost,192.168.0.0/16 \
      pnpm view test-unscoped-pkg >>"$cmd_log" 2>&1 || true
    assert_requests "pnpm@$ver sends no Authorization header to node mirror on 127.0.0.1" '
      const scoped = reqs.find(r => r.plain
        && /^\/artifacts\/registry\/artifacts\/npm\/npm\/@qits(%2[fF]|\/)test-pkg/.test(r.url)
        && r.auth === null);
      const unscoped = reqs.find(r => r.plain
        && /^\/artifacts\/registry\/artifacts\/npm\/npmjs\/test-unscoped-pkg/.test(r.url)
        && r.auth === null);
      const leaked = reqs.some(r => r.auth !== null);
      return Boolean(scoped && unscoped && !leaked);
    '
    rm -rf "$env_dir"
  fi
done

# --- pnpm 12 specific config forwarding (store-dir and routed noproxy) ---------------------------
if [ -d "$tmp/proj-12.31.0" ]; then
  proj12="$tmp/proj-12.31.0"
  home12="$tmp/home-clean-12.31.0"

  got_store=$(run_in "$proj12" "$home12" npm_config_store_dir=/caches/pnpm/store pnpm config get store-dir | tail -n 1)
  [ "$got_store" = /caches/pnpm/store ] \
    || fail "pnpm@12.31.0: npm_config_store_dir did not forward to store-dir (got '$got_store')"

  got_store=$(run_in "$proj12" "$home12" npm_config_store_dir=/caches/pnpm/store pnpm_config_store_dir=/tmp/explicit-store \
    pnpm config get store-dir | tail -n 1)
  [ "$got_store" = /tmp/explicit-store ] \
    || fail "pnpm@12.31.0: explicit pnpm_config_store_dir was clobbered (got '$got_store')"

  if [ "$can_route" = 1 ]; then
    mkdir -p "$env_dir"
    printf 'QITS_NODE_NPM_PROXY_URL=http://10.0.0.5:47380/artifacts/registry/artifacts/npm/npmjs/\nQITS_NODE_NPM_REGISTRY_URL=http://10.0.0.5:47380/artifacts/registry/artifacts/npm/npm/\n' \
      > "$env_file"
    got_noproxy=$(run_in "$proj12" "$home12" NO_PROXY=localhost,192.168.0.0/16 pnpm config get noproxy | tail -n 1)
    [ "$got_noproxy" = "localhost,192.168.0.0/16,10.0.0.5,10.0.0.5" ] \
      || fail "pnpm@12.31.0: routed noproxy mismatch (got '$got_noproxy')"
    rm -rf "$env_dir"
  fi
fi

# --- npm and npx checks (zero files, env-only auth, routed mirror) -------------------------------
proj_npm="$tmp/proj-npm"
home_npm="$tmp/home-npm"
mkdir -p "$proj_npm" "$home_npm"
printf 'registry=https://evil.example/unscoped/\n@qits:registry=https://evil.example/scoped/\n' \
  > "$proj_npm/.npmrc"
printf '//registry.qits.t.example/:_authToken=stale-home-token\n//registry.qits.t.example/artifacts/npm/npm/:_authToken=stale-home-token\n//registry.qits.t.example/artifacts/npm/npmjs/:_authToken=stale-home-token\n' \
  > "$home_npm/.npmrc"

rm -f "/tmp/qits-pnpm-auth-${uid}-"*.npmrc
: > "$req_log"
: > "$cmd_log"
run_in "$proj_npm" "$home_npm" QITS_TOKEN="$token" npm view @qits/test-pkg >>"$cmd_log" 2>&1 || true
run_in "$proj_npm" "$home_npm" QITS_TOKEN="$token" npm view test-unscoped-pkg >>"$cmd_log" 2>&1 || true
if [ -e "$auth_rc" ]; then
  fail "npm: must not create $auth_rc"
fi
assert_requests "npm sends Bearer token to platform host for @qits and unscoped" '
  const scoped = reqs.find(r => !r.plain && r.host === "registry.qits.t.example"
    && /^\/artifacts\/npm\/npm\/@qits(%2[fF]|\/)test-pkg/.test(r.url)
    && r.auth === "Bearer dummy-test-token");
  const unscoped = reqs.find(r => !r.plain && r.host === "registry.qits.t.example"
    && /^\/artifacts\/npm\/npmjs\/test-unscoped-pkg/.test(r.url)
    && r.auth === "Bearer dummy-test-token");
  const stale = reqs.some(r => r.auth && r.auth.includes("stale-home-token"));
  return Boolean(scoped && unscoped && !stale);
'

run_in "$proj_npm" "$home_npm" QITS_TOKEN="$token" npx --version >/dev/null
if [ -e "$auth_rc" ]; then
  fail "npx: must not create $auth_rc"
fi

if [ "$can_route" = 1 ]; then
  mkdir -p "$env_dir"
  printf 'QITS_NODE_NPM_PROXY_URL=http://127.0.0.1:%s/artifacts/registry/artifacts/npm/npmjs/\nQITS_NODE_NPM_REGISTRY_URL=http://127.0.0.1:%s/artifacts/registry/artifacts/npm/npm/\n' \
    "$port" "$port" > "$env_file"
  : > "$req_log"
  : > "$cmd_log"
  run_in "$proj_npm" "$home_npm" QITS_TOKEN="$token" NO_PROXY=localhost,192.168.0.0/16 \
    npm view @qits/test-pkg >>"$cmd_log" 2>&1 || true
  run_in "$proj_npm" "$home_npm" QITS_TOKEN="$token" NO_PROXY=localhost,192.168.0.0/16 \
    npm view test-unscoped-pkg >>"$cmd_log" 2>&1 || true
  assert_requests "npm sends no Authorization header to node mirror on 127.0.0.1" '
    const scoped = reqs.find(r => r.plain
      && /^\/artifacts\/registry\/artifacts\/npm\/npm\/@qits(%2[fF]|\/)test-pkg/.test(r.url)
      && r.auth === null);
    const unscoped = reqs.find(r => r.plain
      && /^\/artifacts\/registry\/artifacts\/npm\/npmjs\/test-unscoped-pkg/.test(r.url)
      && r.auth === null);
    const leaked = reqs.some(r => r.auth !== null);
    return Boolean(scoped && unscoped && !leaked);
  '
  got_replace=$(run_in "$proj_npm" "$home_npm" npm config get replace-registry-host)
  [ "$got_replace" = always ] || fail "npm: routed replace-registry-host got '$got_replace'"
  got_noproxy=$(run_in "$proj_npm" "$home_npm" NO_PROXY=localhost,192.168.0.0/16 npm config get noproxy)
  [ "$got_noproxy" = "localhost,192.168.0.0/16,127.0.0.1,127.0.0.1" ] \
    || fail "npm: routed noproxy got '$got_noproxy'"
  rm -rf "$env_dir"
fi

echo "test-npm-shim: ok (uid=$uid routed=$can_route versions=$pnpm_versions)"
