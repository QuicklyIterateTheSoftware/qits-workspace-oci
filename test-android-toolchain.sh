#!/bin/sh
# Proves the Android toolchain of the workspace image (epic qits-2397), run by the `check` target as
# an unprivileged user: JDK 21 and Gradle, gomobile, and on amd64 the SDK packages the Dockerfile's
# `android` stage installs. The SDK is checked by each package's package.xml, NOT by
# `sdkmanager --list_installed`: the Android CLI behind it takes a write lock in the root-owned
# /opt/android-sdk/.sdk and reaches dl.google.com, so it fails for a non-root user with no network.
# Google ships no Linux arm64 host tools, so the SDK checks are skipped there.
set -u
status=0
fail() { echo "test-android-toolchain: $*" >&2; status=1; }

jdk21="$(/opt/jdk-21/bin/java -version 2>&1)" || fail "/opt/jdk-21/bin/java -version failed: $jdk21"
case "$jdk21" in
  *'version "21.'*) ;;
  *) fail "/opt/jdk-21 is not JDK 21: $(echo "$jdk21" | head -1)" ;;
esac
[ "$(readlink -f /opt/jdk-21/lib/security/cacerts)" = /etc/ssl/qits/java-cacerts ] \
  || fail "/opt/jdk-21's cacerts does not resolve to /etc/ssl/qits/java-cacerts"

# `nobody` has no home (HOME=/nonexistent), so Gradle gets a user home of its own for this check.
gradle_home="$(mktemp -d)"
out="$(JAVA_HOME=/opt/jdk-21 GRADLE_USER_HOME="$gradle_home" gradle --version 2>&1)" \
  || fail "gradle --version failed: $(echo "$out" | head -8 | tr '\n' ' ')"
rm -rf "$gradle_home"
# Outside a module `gomobile version` cannot name its own version, but it still answers.
gomobile version 2>&1 | grep -q '^gomobile version' || fail "gomobile version does not answer"
command -v gobind >/dev/null 2>&1 || fail "gobind is missing"
[ -d /caches/gradle ] && [ -w /caches/gradle ] || fail "/caches/gradle is missing or not writable"

if [ "$(uname -m)" = x86_64 ]; then
  [ "${ANDROID_HOME:-}" = /opt/android-sdk ] || fail "ANDROID_HOME is not /opt/android-sdk"
  api="$(find "$ANDROID_HOME/platforms" -mindepth 1 -maxdepth 1 -name 'android-*' -printf '%f\n' 2>/dev/null | head -1)"
  build_tools="$(find "$ANDROID_HOME/build-tools" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | head -1)"
  for path in platform-tools "platforms/$api" "build-tools/$build_tools" "ndk/$(basename "$ANDROID_NDK_HOME")"; do
    [ -f "$ANDROID_HOME/$path/package.xml" ] || fail "$path is not installed (no $ANDROID_HOME/$path/package.xml)"
  done
  [ -d "$ANDROID_NDK_HOME/toolchains/llvm" ] || fail "ANDROID_NDK_HOME ($ANDROID_NDK_HOME) holds no NDK"
  for emulator_tree in emulator system-images; do
    [ ! -e "$ANDROID_HOME/$emulator_tree" ] || fail "$emulator_tree is in the image: a workspace ships without the emulator and system image"
  done
  for check in 'adb version' 'apksigner --version'; do
    out="$($check 2>&1)" || fail "$check fails: $(echo "$out" | tail -3 | tr '\n' ' ')"
  done
  [ -x "$ANDROID_HOME/build-tools/$build_tools/zipalign" ] || fail "zipalign is missing from build-tools;$build_tools"
else
  echo "test-android-toolchain: $(uname -m): no Linux host build of the Android SDK, its checks skipped"
fi
exit "$status"
