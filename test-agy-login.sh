#!/bin/sh
# THE ANTIGRAVITY LOGIN TEST (qits-5626): the real agy of this image takes the stand-in that the
# platform puts in place of a login (qits-system-runner's agyPlaceholderFor). A new AGY_VERSION that
# wants another form or another file fails the build here, not on a worker that starts signed out.
#
# It runs without a network (the Dockerfile's `check` target), so agy decides from its files alone:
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

tmp=$(mktemp -d)
trap 'tmux -S "$tmp/tmux" kill-server 2>/dev/null || true; rm -rf "$tmp"' EXIT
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

# shows <what is tried> <text that must come>
shows() {
  mkdir -p "$tmp/repo"
  tmux -S "$tmp/tmux" new-session -d -x 120 -y 40 -c "$tmp/repo" \
    "HOME=$tmp AGY_CLI_DISABLE_AUTO_UPDATE=true agy --no-server --settings '{\"trustedWorkspaces\":[\"$tmp/repo\"]}'; sleep 60"
  screen=
  for _ in $(seq 60); do
    sleep 1
    screen=$(tmux -S "$tmp/tmux" capture-pane -p)
    case "$screen" in *"$2"*) break ;; esac
  done
  tmux -S "$tmp/tmux" kill-server
  case "$screen" in
    *"$2"*) echo "test-agy-login: $1: ok" ;;
    *) fail "$1: agy $(agy --version) does not show '$2': $screen" ;;
  esac
}

shows "the first start" "Choose your color scheme"
printf '{"consumerOnboardingComplete":true,"onboardingComplete":true}\n' > "$dir/cache/onboarding.json"
shows "with the terms accepted" "? for shortcuts"
