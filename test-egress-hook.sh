#!/bin/sh
# THE EGRESS HOOK TEST (epic qits-2525, qits-2657): proves /etc/qits/init.d/50-egress.sh
# (qits-egress-hook.sh here) through the real qits-trust-init, with a stub `qits` first on PATH that
# records its argv and plays one of three CLIs:
#
#   listen  has `egress forward` and really listens on the --listen address (a python3 socket)
#   old     an older CLI as it really answers (2026.1125.25906): `egress forward --help` prints the
#           TOP-LEVEL usage and exits 0, and `egress forward --listen ...` is unmatched
#   unknown an older CLI that exits 2 on the unknown subcommand
#   dead    has `egress forward`, but the forwarder exits at once and never listens
#
# It asserts, from what `qits-trust-init env` prints:
#   - listen: the stub was started with `egress forward --listen 127.0.0.1:3128`, every export has
#     exactly the dossier's value (JDK_JAVA_OPTIONS appended to, not replaced), NO_PROXY, no_proxy
#     and http.nonProxyHosts each name the apex qits.<domain> beside the suffix (qits-2943), the
#     init is quiet, and the forwarder outlives the init (it is still accepting after `env` exited);
#   - old, unknown: nothing started, nothing exported, one stderr line;
#   - dead: nothing exported after the ~3 s wait, one stderr line;
#   - no platform trust anchor (qits-2525's live outage: a container started without
#     QITS_TRUST_ANCHORS, so anchors.pem is missing or 0 bytes): nothing started, nothing exported,
#     one stderr line, regardless of what the CLI would have answered;
#   - QITS_EGRESS=off, and no QITS_DOMAIN: nothing started, nothing exported, nothing on stderr;
#   - QITS_NETWORK_ACCESS_PROXY (qits-4756): the companion is the https proxy, whatever the CLI, the
#     anchor, QITS_DOMAIN or QITS_EGRESS say; no forwarder, no plain http proxy, no platform host in
#     NO_PROXY. One that does not answer costs a stderr line. `off`, or no host:port, exports nothing.
#
#   sh test-egress-hook.sh <qits-trust-init>   simulate: that qits-trust-init (a checkout of
#                                              qits-build-images-oci's trust/qits-trust-init) and the
#                                              hook from this directory, in a temp hook dir. No root,
#                                              no docker; $trustdir starts out not existing, so a run
#                                              with no QITS_TRUST_ANCHORS (every run below except the
#                                              trust-anchor tests) never touches the machine's own
#                                              trust store. The trust-anchor tests point
#                                              QITS_TRUST_DIR at that same directory once it is
#                                              seeded with an empty public-bundle.pem, so the real
#                                              qits-trust-init can populate anchors.pem from
#                                              QITS_TRUST_ANCHORS exactly as a container start does;
#                                              it is still never the machine's own trust store.
#   sh test-egress-hook.sh --installed          inside the built image (the Dockerfile's `check`
#                                              target): /usr/local/bin/qits-trust-init and the real
#                                              /etc/qits/init.d, including its real
#                                              /etc/ssl/qits/anchors.pem (mode 0666, so the check's
#                                              `nobody` can write it like any other container start).
#
# The hook listens on the fixed 127.0.0.1:3128, and the image builds of a node share one loopback, so
# that port may be another build's (qits-5533). So what runs is a copy of the installed hook that has a
# free port in the place of 3128, and nothing else changed; that the installed one names 3128 is checked
# in its text. A network of its own (RUN --network=none) would need a right that the image builders do
# not have (qits-5760).
#
# Needs bash, python3, setsid (each run is its own session, so the restart loop it leaves behind is
# killed as one process group) and openssl (to mint one throwaway self-signed anchor certificate;
# qits-trust-init's own apply() needs it to validate, and both images this repository builds on
# already carry it as ca-certificates' own dependency).
set -u

failures=0
pass() { echo "ok    $1"; }
fail() { echo "FAIL  $1" >&2; failures=$((failures + 1)); }

for tool in bash python3 setsid openssl; do
  command -v "$tool" >/dev/null 2>&1 || { echo "test-egress-hook: $tool is required" >&2; exit 2; }
done
# Below the ports that the kernel gives out by itself, so nobody gets it in passing.
port_free() { ! bash -c ": </dev/tcp/127.0.0.1/$1" >/dev/null 2>&1; }
hook_port=''
media_port=''
for candidate in $(python3 -c 'import random; print(*random.sample(range(20000, 32000), 40))'); do
  if port_free "$candidate"; then
    if [ -z "$hook_port" ]; then
      hook_port=$candidate
    elif [ -z "$media_port" ] && [ "$candidate" != "$hook_port" ]; then
      media_port=$candidate
      break
    fi
  fi
done
[ -n "$hook_port" ] && [ -n "$media_port" ] || { echo "test-egress-hook: no free ports for the hook" >&2; exit 2; }
listening() { ! port_free "$hook_port"; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/test-egress-hook.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' INT TERM

if [ "${1:-}" = --installed ]; then
  init=/usr/local/bin/qits-trust-init
  installed=/etc/qits/init.d
  trustdir=''
  hook=$installed/50-egress.sh
  if [ -f "$hook" ] && [ -r "$hook" ]; then pass "$hook is installed and readable"; else fail "$hook is missing or unreadable"; fi
  # The image's label promises a working hook, so the two things it rests on are part of the image
  # contract: a qits-trust-init that sources /etc/qits/init.d (node-browser-base 2026.1125.234117 on,
  # qits-2656) and a pinned CLI that has `egress forward` (qits-platform-access-cli 2026.1126.33114 on).
  if grep -q QITS_INIT_HOOK_DIR "$init"; then
    pass "qits-trust-init sources /etc/qits/init.d"
  else
    fail "$init sources no /etc/qits/init.d hooks: BROWSER_BASE predates qits-2656"
  fi
  if /usr/local/bin/qits egress forward --help 2>/dev/null | grep -q 'Usage: qits egress forward'; then
    pass "the pinned qits CLI has 'egress forward'"
  else
    fail "the pinned qits CLI ($(cat /etc/qits-cli-version 2>/dev/null)) has no 'egress forward': QITS_CLI_IMAGE predates it"
  fi
else
  init=${1:?usage: test-egress-hook.sh <path to qits-trust-init> | --installed}
  here=$(cd "$(dirname "$0")" && pwd)
  installed=$tmp/installed
  trustdir=$tmp/no-trust-dir
  mkdir -p "$installed"
  cp "$here/qits-egress-hook.sh" "$installed/50-egress.sh"
  hook=$installed/50-egress.sh
fi
if sh -n "$hook"; then pass "the hook parses as POSIX sh"; else fail "the hook does not parse"; fi
for text in "qits egress forward --listen 127.0.0.1:3128 " "--media-listen 127.0.0.1:3129 " "</dev/tcp/127.0.0.1/3128'" "QITS_EGRESS_PROXY=127.0.0.1:3128"; do
  if grep -v '^#' "$hook" | grep -qF -- "$text"; then pass "the hook has '$text'"; else fail "the hook has no '$text'"; fi
done
hookdir=$tmp/init.d
mkdir -p "$hookdir"
for file in "$installed"/*.sh; do
  sed "s/3128/$hook_port/g; s/3129/$media_port/g" "$file" >"$hookdir/${file##*/}" || fail "$file cannot be copied"
done

# A throwaway self-signed anchor, minted once: the trust-anchor tests below pass it as
# QITS_TRUST_ANCHORS so the REAL qits-trust-init populates anchors.pem exactly as a container start
# does, and its own apply() validates the PEM with openssl x509 before it will do that.
anchor_cert=$(openssl req -x509 -newkey ed25519 -days 1 -nodes -subj /CN=test-egress-hook -keyout /dev/null -out - 2>/dev/null) \
  && [ -n "$anchor_cert" ] || { echo "test-egress-hook: could not mint a throwaway anchor certificate with openssl" >&2; exit 2; }

# THE STUB. Its state directory is baked in, because the runs below start from a cleaned environment.
mkdir -p "$tmp/bin"
cat >"$tmp/bin/qits" <<STUB
#!/bin/sh
printf '%s\n' "\$*" >>"$tmp/argv"
mode=\$(cat "$tmp/mode")
[ "\${1:-} \${2:-}" = "egress forward" ] || exit 0
case "\$mode" in
  old) if [ "\${3:-}" = --help ]; then echo 'Usage: qits [-hV] [COMMAND]'; exit 0; fi
       echo "Unmatched arguments from index 0: 'egress', 'forward'" >&2; exit 0 ;;
  unknown) echo "Unmatched argument at index 1: 'forward'" >&2; exit 2 ;;
esac
if [ "\${3:-}" = --help ]; then
  if [ "\$mode" = listen_media ]; then
    echo 'Usage: qits egress forward [-hV] [--listen=<host:port>] [--media-listen=<host:port>] [--url=<wss url>]'
  else
    echo 'Usage: qits egress forward [-hV] [--listen=<host:port>] [--url=<wss url>]'
  fi
  exit 0
fi
[ "\$mode" = dead ] && exit 1
[ "\${3:-}" = --listen ] || exit 2
if [ "\$mode" = listen_media ]; then
  [ "\${5:-}" = --media-listen ] && [ -n "\${6:-}" ] || exit 2
else
  [ "\$#" = 4 ] || exit 2
fi
exec python3 -c '
import socket, sys
host, port = sys.argv[1].rsplit(":", 1)
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind((host, int(port)))
s.listen(16)
while True:
    c, _ = s.accept()
    c.close()
' "\$4"
STUB
chmod 0755 "$tmp/bin/qits"

# One start: `qits-trust-init env` in a session of its own, from an environment with none of the
# variables the hook writes. Prints nothing; leaves $tmp/out, $tmp/err, $tmp/argv and, in $tmp/alive,
# whether the forwarder still accepted once `env` had exited. Then kills whatever the start left.
start() {
  mode=$1
  shift
  echo "$mode" >"$tmp/mode"
  : >"$tmp/argv"
  rm -f "$tmp/pgid"
  setsid -w env -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy -u NO_PROXY -u no_proxy \
      -u NODE_USE_ENV_PROXY -u QITS_EGRESS_PROXY -u JDK_JAVA_OPTIONS -u QITS_EGRESS -u QITS_DOMAIN \
      -u QITS_TRUST_ANCHORS -u QITS_NETWORK_ACCESS_PROXY -u MAVEN_ARGS ${trustdir:+QITS_TRUST_DIR=$trustdir} \
      QITS_INIT_HOOK_DIR="$hookdir" PATH="$tmp/bin:$PATH" "$@" \
      sh -c 'echo $$ >"$0"; exec sh "$1" env' "$tmp/pgid" "$init" >"$tmp/out" 2>"$tmp/err"
  if listening; then echo yes >"$tmp/alive"; else echo no >"$tmp/alive"; fi
  if [ -s "$tmp/pgid" ]; then kill -TERM -"$(cat "$tmp/pgid")" 2>/dev/null; fi
  i=0
  while listening && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
}
exported() { grep -E '^(HTTPS_PROXY|https_proxy|HTTP_PROXY|http_proxy|NO_PROXY|no_proxy|NODE_USE_ENV_PROXY|QITS_EGRESS_PROXY|JDK_JAVA_OPTIONS|MAVEN_ARGS)=' "$tmp/out"; }
has_line() { grep -qxF -- "$1" "$2"; }
lines() { if [ -s "$1" ]; then wc -l <"$1" | tr -d ' '; else echo 0; fi; }

domain=example.test
proxy=http://127.0.0.1:$hook_port
no_proxy_list="localhost,127.0.0.1,::1,qits.$domain,.qits.$domain,nodes.$domain,host.docker.internal,100.96.0.1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,100.64.0.0/10"
jvm="-Dhttps.proxyHost=127.0.0.1 -Dhttps.proxyPort=$hook_port -Dhttp.proxyHost=127.0.0.1 -Dhttp.proxyPort=$hook_port -Dhttp.nonProxyHosts=localhost|127.*|10.*|172.*|192.168.*|100.*|qits.$domain|*.qits.$domain|nodes.$domain|host.docker.internal"

# 0. No platform trust anchor (qits-2525's live outage: a container started without
# QITS_TRUST_ANCHORS). Simulate mode: $trustdir does not exist yet, so qits-trust-init's dir never
# gets so much as a reset_public() pass over it. --installed mode: the real anchors.pem, touched
# empty at build time and reset empty by qits-trust-init's own reset_public on every start that
# carries no QITS_TRUST_ANCHORS — true of every start below, this one included. Either way the
# hook must not even ask the CLI anything.
start listen QITS_DOMAIN="$domain"
if [ -z "$(exported)" ]; then pass "no trust anchor: nothing exported"; else fail "no trust anchor: exported $(exported | tr '\n' ' ')"; fi
if [ -s "$tmp/argv" ]; then fail "no trust anchor: qits was called ($(tr '\n' ';' <"$tmp/argv"))"; else pass "no trust anchor: qits was never called"; fi
if [ "$(lines "$tmp/err")" = 1 ] && grep -qxF 'qits-egress-hook: no platform trust anchor, the proxy stays off' "$tmp/err"; then
  pass "no trust anchor: one stderr line"
else
  fail "no trust anchor: stderr '$(cat "$tmp/err")'"
fi

# From here on $trustdir (simulate mode) carries a real platform anchor for tests 1-4, through
# QITS_TRUST_ANCHORS exactly as a container start writes it — seeded with an empty public-bundle.pem
# so the real qits-trust-init's apply() has the one file it insists on before it will write anything.
# --installed mode needs no seed: /etc/ssl/qits already carries that file.
if [ -n "$trustdir" ]; then
  mkdir -p "$trustdir"
  : >"$trustdir/public-bundle.pem"
fi

# 1. The happy path: a CLI with `egress forward` that listens, with a real platform trust anchor.
start listen QITS_DOMAIN="$domain" QITS_TRUST_ANCHORS="$anchor_cert"
if has_line "egress forward --listen 127.0.0.1:$hook_port" "$tmp/argv"; then
  pass "listen: the stub was started with 'egress forward --listen 127.0.0.1:$hook_port'"
else
  fail "listen: the stub's argv was '$(tr '\n' ';' <"$tmp/argv")'"
fi
if has_line 'egress forward --help' "$tmp/argv"; then pass "listen: the CLI was asked for 'egress forward --help' first"; else fail "listen: no 'egress forward --help' guard call"; fi
for pair in "QITS_EGRESS_PROXY=127.0.0.1:$hook_port" "HTTPS_PROXY=$proxy" "https_proxy=$proxy" "HTTP_PROXY=$proxy" \
    "http_proxy=$proxy" "NO_PROXY=$no_proxy_list" "no_proxy=$no_proxy_list" "NODE_USE_ENV_PROXY=1" \
    "JDK_JAVA_OPTIONS=$jvm"; do
  if has_line "$pair" "$tmp/out"; then pass "listen: exports ${pair%%=*}"; else fail "listen: ${pair%%=*} is '$(grep "^${pair%%=*}=" "$tmp/out")'"; fi
done
# qits-2943: the apex `qits.<domain>` beside the suffix `.qits.<domain>`, in every list, because
# Chromium and the JVM do not read the leading dot as matching the apex.
for var in NO_PROXY no_proxy; do
  for entry in "qits.$domain" ".qits.$domain" "nodes.$domain"; do
    if grep "^$var=" "$tmp/out" | cut -d= -f2- | tr ',' '\n' | grep -qxF -- "$entry"; then
      pass "listen: $var lists $entry"
    else
      fail "listen: $var does not list $entry"
    fi
  done
done
for entry in "qits.$domain" "*.qits.$domain" "nodes.$domain"; do
  if grep '^JDK_JAVA_OPTIONS=' "$tmp/out" | sed -n 's/.*-Dhttp\.nonProxyHosts=\([^ ]*\).*/\1/p' | tr '|' '\n' | grep -qxF -- "$entry"; then
    pass "listen: http.nonProxyHosts lists $entry"
  else
    fail "listen: http.nonProxyHosts does not list $entry"
  fi
done
if [ "$(lines "$tmp/err")" = 0 ]; then pass "listen: the init is quiet"; else fail "listen: stderr '$(cat "$tmp/err")'"; fi
if [ "$(cat "$tmp/alive")" = yes ]; then pass "listen: the forwarder outlives the init"; else fail "listen: nothing accepts on 127.0.0.1:$hook_port once the init exec'd"; fi
if grep -qE '^(_h|_m|_p|_n|_up|_i|_td|_c|_ch|_cp)=' "$tmp/out"; then fail "listen: the hook leaked a helper variable"; else pass "listen: no helper variable leaks"; fi

# 1b. A CLI that advertises --media-listen (qits-6089): the hook passes --media-listen 127.0.0.1:3129.
start listen_media QITS_DOMAIN="$domain" QITS_TRUST_ANCHORS="$anchor_cert"
if has_line "egress forward --listen 127.0.0.1:$hook_port --media-listen 127.0.0.1:$media_port" "$tmp/argv"; then
  pass "listen_media: the stub was started with '--listen 127.0.0.1:$hook_port --media-listen 127.0.0.1:$media_port'"
else
  fail "listen_media: the stub's argv was '$(tr '\n' ';' <"$tmp/argv")'"
fi
if has_line "QITS_EGRESS_PROXY=127.0.0.1:$hook_port" "$tmp/out" && [ "$(lines "$tmp/err")" = 0 ] && [ "$(cat "$tmp/alive")" = yes ]; then
  pass "listen_media: exports proxy, quiet, and forwarder outlives init"
else
  fail "listen_media: exported '$(exported | tr '\n' ' ')', stderr '$(cat "$tmp/err")', alive '$(cat "$tmp/alive")'"
fi
if grep -qE '^(_h|_m|_p|_n|_up|_i|_td|_c|_ch|_cp)=' "$tmp/out"; then fail "listen_media: the hook leaked a helper variable"; else pass "listen_media: no helper variable leaks"; fi

# 2. JDK_JAVA_OPTIONS a creator already set is appended to, not replaced.
start listen QITS_DOMAIN="$domain" QITS_TRUST_ANCHORS="$anchor_cert" JDK_JAVA_OPTIONS=-Dcreator=1
if has_line "JDK_JAVA_OPTIONS=-Dcreator=1 $jvm" "$tmp/out"; then
  pass "listen: JDK_JAVA_OPTIONS is appended to"
else
  fail "listen: JDK_JAVA_OPTIONS is '$(grep '^JDK_JAVA_OPTIONS=' "$tmp/out")'"
fi

# 3. An older CLI, without `egress forward`, both ways it can answer: the guard keeps every proxy
# variable out. The anchor is present throughout, so this isolates the CLI guard from the anchor one.
for mode in old unknown; do
  start "$mode" QITS_DOMAIN="$domain" QITS_TRUST_ANCHORS="$anchor_cert"
  if [ -z "$(exported)" ]; then pass "$mode CLI: nothing exported"; else fail "$mode CLI: exported $(exported | tr '\n' ' ')"; fi
  if grep -q -- '--listen' "$tmp/argv"; then fail "$mode CLI: the forwarder was started anyway"; else pass "$mode CLI: no forwarder started"; fi
  if [ "$(lines "$tmp/err")" = 1 ] && grep -q 'egress forward' "$tmp/err"; then pass "$mode CLI: one stderr line"; else fail "$mode CLI: stderr '$(cat "$tmp/err")'"; fi
done

# 4. A forwarder that never listens: after the wait, one line and nothing exported. The anchor is
# present, isolating the listener guard from the anchor one.
start dead QITS_DOMAIN="$domain" QITS_TRUST_ANCHORS="$anchor_cert"
if grep -q -- "egress forward --listen 127.0.0.1:$hook_port" "$tmp/argv"; then pass "dead listener: the forwarder was started"; else fail "dead listener: the forwarder was never started"; fi
if [ -z "$(exported)" ]; then pass "dead listener: nothing exported"; else fail "dead listener: exported $(exported | tr '\n' ' ')"; fi
if [ "$(lines "$tmp/err")" = 1 ] && grep -q "127.0.0.1:$hook_port" "$tmp/err"; then pass "dead listener: one stderr line"; else fail "dead listener: stderr '$(cat "$tmp/err")'"; fi

# 5. The anchor from tests 1-4, now present but empty (0 bytes): exactly the live outage's shape.
# No QITS_TRUST_ANCHORS this time, so qits-trust-init's own reset_public produces it unaided, the
# same way a plain container start without the variable does.
start listen QITS_DOMAIN="$domain"
if [ -z "$(exported)" ]; then pass "empty trust anchor: nothing exported"; else fail "empty trust anchor: exported $(exported | tr '\n' ' ')"; fi
if [ -s "$tmp/argv" ]; then fail "empty trust anchor: qits was called ($(tr '\n' ';' <"$tmp/argv"))"; else pass "empty trust anchor: qits was never called"; fi
if [ "$(lines "$tmp/err")" = 1 ] && grep -qxF 'qits-egress-hook: no platform trust anchor, the proxy stays off' "$tmp/err"; then
  pass "empty trust anchor: one stderr line"
else
  fail "empty trust anchor: stderr '$(cat "$tmp/err")'"
fi

# 6. The kill switch, and a container with no QITS_DOMAIN: nothing at all, silently — before the
# hook even looks at the anchor, so a real one from tests 1-4 being present changes nothing.
start listen QITS_DOMAIN="$domain" QITS_TRUST_ANCHORS="$anchor_cert" QITS_EGRESS=off
if [ -z "$(exported)" ] && ! [ -s "$tmp/argv" ] && [ "$(lines "$tmp/err")" = 0 ]; then
  pass "QITS_EGRESS=off: nothing started, nothing exported, quiet"
else
  fail "QITS_EGRESS=off: exported '$(exported | tr '\n' ' ')', argv '$(tr '\n' ';' <"$tmp/argv")', stderr '$(cat "$tmp/err")'"
fi
start listen QITS_TRUST_ANCHORS="$anchor_cert"
if [ -z "$(exported)" ] && ! [ -s "$tmp/argv" ] && [ "$(lines "$tmp/err")" = 0 ]; then
  pass "no QITS_DOMAIN: nothing started, nothing exported, quiet"
else
  fail "no QITS_DOMAIN: exported '$(exported | tr '\n' ' ')', argv '$(tr '\n' ';' <"$tmp/argv")', stderr '$(cat "$tmp/err")'"
fi

# 7. The network-access companion.
no_proxy_companion="localhost,127.0.0.1,::1,host.docker.internal,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16"
# companion_is <name> <host> <port>: the start exported this companion, exactly, and started nothing.
companion_is() {
  jvm_companion="-Dhttps.proxyHost=$2 -Dhttps.proxyPort=$3 -Dhttp.nonProxyHosts=localhost|127.*|10.*|172.*|192.168.*|host.docker.internal"
  printf '%s\n' "HTTPS_PROXY=http://$2:$3" "https_proxy=http://$2:$3" "NO_PROXY=$no_proxy_companion" \
    "no_proxy=$no_proxy_companion" NODE_USE_ENV_PROXY=1 "JDK_JAVA_OPTIONS=${4:-}$jvm_companion" \
    "MAVEN_ARGS=${5:-}-Daether.connector.http.useSystemProperties=true" | sort >"$tmp/want"
  if exported | sort | cmp -s "$tmp/want" -; then pass "$1: exports the companion and no more"; else fail "$1: exported $(exported | sort | diff "$tmp/want" -)"; fi
  if [ -s "$tmp/argv" ]; then fail "$1: qits was called ($(tr '\n' ';' <"$tmp/argv"))"; else pass "$1: no forwarder"; fi
  if grep -qE '^(_h|_m|_p|_n|_up|_i|_td|_c|_ch|_cp)=' "$tmp/out"; then fail "$1: the hook leaked a helper variable"; else pass "$1: no helper variable leaks"; fi
}
python3 -c '
import socket, sys
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen(16)
open(sys.argv[1], "w").write(str(s.getsockname()[1]))
while True:
    s.accept()[0].close()
' "$tmp/port" &
companion_pid=$!
trap 'kill "$companion_pid" 2>/dev/null; rm -rf "$tmp"' EXIT
i=0
while ! [ -s "$tmp/port" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
port=$(cat "$tmp/port")

start listen QITS_DOMAIN="$domain" QITS_TRUST_ANCHORS="$anchor_cert" QITS_NETWORK_ACCESS_PROXY="http://127.0.0.1:$port/"
companion_is companion 127.0.0.1 "$port"
if [ "$(lines "$tmp/err")" = 0 ]; then pass "companion: the init is quiet"; else fail "companion: stderr '$(cat "$tmp/err")'"; fi
start old QITS_EGRESS=off QITS_NETWORK_ACCESS_PROXY="127.0.0.1:$port" JDK_JAVA_OPTIONS=-Dcreator=1 MAVEN_ARGS=-B
companion_is "companion, no anchor, no domain, QITS_EGRESS=off" 127.0.0.1 "$port" "-Dcreator=1 " "-B "
start listen QITS_DOMAIN="$domain" QITS_TRUST_ANCHORS="$anchor_cert" QITS_NETWORK_ACCESS_PROXY=companion.invalid
companion_is "companion that does not answer" companion.invalid 47813
if [ "$(lines "$tmp/err")" = 1 ] && grep -q 'does not answer on companion.invalid:47813' "$tmp/err"; then
  pass "companion that does not answer: one stderr line"
else
  fail "companion that does not answer: stderr '$(cat "$tmp/err")'"
fi
for bad in http:// 'a b' 'user@host:1' host:port host: '[::1]:47813'; do
  start listen QITS_NETWORK_ACCESS_PROXY="$bad"
  if [ -z "$(exported)" ] && [ "$(lines "$tmp/err")" = 1 ] && grep -q 'is not host:port' "$tmp/err"; then
    pass "companion '$bad': one stderr line, nothing exported"
  else
    fail "companion '$bad': exported '$(exported | tr '\n' ' ')', stderr '$(cat "$tmp/err")'"
  fi
done
for off in off OFF ''; do
  start listen QITS_DOMAIN="$domain" QITS_TRUST_ANCHORS="$anchor_cert" QITS_NETWORK_ACCESS_PROXY="$off"
  if has_line "QITS_EGRESS_PROXY=127.0.0.1:$hook_port" "$tmp/out" && has_line "NO_PROXY=$no_proxy_list" "$tmp/out" &&
    has_line "JDK_JAVA_OPTIONS=$jvm" "$tmp/out" && ! grep -q '^MAVEN_ARGS=' "$tmp/out"; then
    pass "companion '$off': the egress forwarder as ever"
  else
    fail "companion '$off': exported '$(exported | tr '\n' ' ')'"
  fi
done

if [ "$failures" -gt 0 ]; then
  echo "test-egress-hook: $failures failure(s)" >&2
  exit 1
fi
echo "test-egress-hook: all passed"
