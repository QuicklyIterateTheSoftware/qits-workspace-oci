#!/bin/sh
# THE ANTIGRAVITY LOGIN TEST (qits-5626): the real agy of this image takes the stand-in that the
# platform puts in place of a login (qits-system-runner's agyPlaceholderFor). A new AGY_VERSION that
# wants another form or another file fails the build here, not on a worker that starts signed out.
#
# Everything agy sends goes to a proxy that is not there, so it decides from its files alone. A network of
# its own (RUN --network=none) would need a right that the image builders do not have (qits-5760):
#   - signed out, `agy models` says at once "Please sign in";
#   - with the stand-in it goes on to ask Google, and gives up after about 10 seconds;
#   - with the empty file antigravity-oauth-token-unified-session beside it, it is signed out again.
#     This is why the runner removes that file. If agy stops looking at it, drop this part.
#
# Then agy's terminal, as an agent has it. On an empty volume its first start asks for the colours and the
# terms, where nobody answers; with the state that qits-workspace-godaemon writes once the owner accepted
# them (internal/codingagents/agy_first_start.go) it comes to its input line with no question.
#
# The stand-in holds no login. Nothing else does either: HOME is a new folder.
set -eu

# Nothing listens on this port, so every connection is refused at once.
nowhere=http://127.0.0.1:9
export HTTPS_PROXY=$nowhere https_proxy=$nowhere HTTP_PROXY=$nowhere http_proxy=$nowhere NO_PROXY= no_proxy=
if bash -c ': </dev/tcp/127.0.0.1/9' 2>/dev/null; then
  echo "test-agy-login: something listens on 127.0.0.1:9, so agy would not be offline" >&2
  exit 2
fi

tmp=$(mktemp -d)
trap 'tmux -S "$tmp/tmux" kill-server 2>/dev/null || true; rm -rf "$tmp" 2>/dev/null || true' EXIT
dir=$tmp/.gemini/antigravity-cli
token=$dir/antigravity-oauth-token
mkdir -p "$dir"

fail() {
  echo "test-agy-login: $*" >&2
  exit 1
}

# says <what is tried> <text that must be there>
says() {
  out=$(cd "$tmp" && HOME=$tmp timeout 60 agy models 2>&1) || true
  case "$out" in
    *"$2"*) echo "test-agy-login: $1: ok" ;;
    *) fail "$1: agy $(agy --version) does not say '$2': $out" ;;
  esac
}

signed_out="Please sign in"
signed_in="timed out waiting for available models"

says "without a login" "$signed_out"
p=qits-egress-placeholder
printf '{"auth_method":"consumer","id_token_email":"a@example.test","token":{"access_token":"%s","expires_in":3599,"expiry":"2100-01-01T00:00:00Z","refresh_token":"%s","token_type":"Bearer"}}\n' "$p" "$p" > "$token"
chmod 600 "$token"
says "with the stand-in" "$signed_in"
: > "$token-unified-session"
says "with the marker of a unified session" "$signed_out"
rm "$token-unified-session"

in_tmux() { tmux -u -f /dev/null -S "$tmp/tmux" "$@"; }

# shows <what is tried> <home> <text that must come>. tmux runs a command with $SHELL, or the login shell of
# the user: that of `nobody` is nologin, which ends at once and the server with it. So SHELL is set.
shows() {
  mkdir -p "$2/repo"
  started=$(SHELL=/bin/sh in_tmux new-session -d -x 120 -y 40 -c "$2/repo" \
    "HOME=$2 AGY_CLI_DISABLE_AUTO_UPDATE=true agy --no-server --settings '{\"trustedWorkspaces\":[\"$2/repo\"]}'; echo \"agy ended with \$?\"; sleep 300" 2>&1) ||
    fail "$1: tmux does not start: $started"
  screen= found=
  for _ in $(seq 60); do
    sleep 1
    screen=$(in_tmux capture-pane -p 2>&1) || break # its server is gone: screen says so
    case "$screen" in
      *"$3"*) found=yes; break ;;
      *"agy ended with"*) break ;;
    esac
  done
  in_tmux kill-server 2>/dev/null || true
  if [ -z "$found" ]; then
    echo "the end of agy's log:" >&2
    tail -n 20 "$2"/.gemini/antigravity-cli/log/* >&2 || true
    fail "$1: agy $(agy --version) does not show '$3', but: $screen"
  fi
  echo "test-agy-login: $1: ok"
}

# A home of its own each, as an agy that is just ending may still write to its.
for home in first accepted; do
  mkdir -p "$tmp/$home/.gemini/antigravity-cli/cache"
  cp -p "$token" "$tmp/$home/.gemini/antigravity-cli/"
done
shows "the first start" "$tmp/first" "Choose your color scheme"
printf '{"consumerOnboardingComplete":true,"onboardingComplete":true}\n' > "$tmp/accepted/.gemini/antigravity-cli/cache/onboarding.json"
shows "with the terms accepted" "$tmp/accepted" "? for shortcuts"
