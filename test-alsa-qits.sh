#!/bin/sh
# Offline ALSA QITS_AUDIO_BRIDGE plugin verification (qits-6089).
# Runs inside the Dockerfile's `check` stage as `nobody`, exercising the real
# installed libasound.so.2, /etc/asound.conf, and libasound_module_pcm_qits.so
# against an in-process loopback mock QITS_AUDIO_BRIDGE TCP server.
set -eu

bin="${1:-/tmp/test-alsa-qits}"
multiarch="$(gcc -print-multiarch)"
plugin="/usr/lib/${multiarch}/alsa-lib/libasound_module_pcm_qits.so"

[ -r /etc/asound.conf ] || { echo "FAIL  /etc/asound.conf is missing or unreadable" >&2; exit 1; }
echo "ok    /etc/asound.conf is installed and readable"

[ -r "$plugin" ] || { echo "FAIL  $plugin is missing or unreadable" >&2; exit 1; }
echo "ok    $plugin is installed and readable"

# qits-6047 coexistence: alsa-utils must NOT be installed (it would place /usr/bin/arecord
# alongside qits-workspace-godaemon's /usr/local/bin/arecord multicall shim).
if [ -e /usr/bin/arecord ]; then
  echo "FAIL  /usr/bin/arecord exists (alsa-utils must not be installed)" >&2
  exit 1
fi
echo "ok    /usr/bin/arecord is absent (coexists cleanly with qits-6047 arecord shim)"

# libasound2-dev headers must stay in the builder stage, never in workspace-base.
if [ -e /usr/include/alsa/pcm_external.h ]; then
  echo "FAIL  /usr/include/alsa/pcm_external.h is present in the runtime image" >&2
  exit 1
fi
echo "ok    libasound2-dev headers are absent from the runtime image"

[ -x "$bin" ] || { echo "FAIL  test binary $bin is missing or not executable" >&2; exit 1; }
timeout 30 "$bin"
