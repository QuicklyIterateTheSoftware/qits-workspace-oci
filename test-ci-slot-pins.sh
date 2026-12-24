#!/bin/sh
# Holds the Go toolchain of the image it runs in to the pins of a Dockerfile of this repository
# (qits-5150): Go, sqlc, gcc, and libpact_ffi as a CGO program links and loads it, which is what
# `go test` of a service's contract tests does. It runs twice with the same Dockerfile: in the `check`
# target, on this image, and in the release step "check the ci-slot pins", on ci-slot. Both green
# means both images carry the same versions.
#
#   test-ci-slot-pins.sh <Dockerfile>
set -u
dockerfile=${1:?usage: test-ci-slot-pins.sh <Dockerfile>}
status=0
same() { # <tool> <the pin> <what this image has>
  if [ -z "$2" ] || [ "$2" != "$3" ]; then
    echo "test-ci-slot-pins: $1 is '$3' in this image and '$2' in $dockerfile;" \
      "the workspace image and ci-slot (qits-build-images-oci) carry the same version" >&2
    status=1
  fi
}
pin() { sed -n "s/^ARG $1=//p" "$dockerfile"; }

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cat > "$dir/main.go" <<'GO'
package main

/*
#cgo LDFLAGS: -L/usr/local/lib -lpact_ffi
const char *pactffi_version(void);
*/
import "C"

import "fmt"

func main() { fmt.Println(C.GoString(C.pactffi_version())) }
GO
printf 'module pins\n\ngo 1.27\n' > "$dir/go.mod"
pact=$(cd "$dir" && GOWORK=off GOFLAGS= GOCACHE="$dir/cache" CGO_ENABLED=1 go run . 2>&1)

same Go "$(pin GO_VERSION)" "$(go env GOVERSION | sed 's/^go//')"
same sqlc "$(pin SQLC_VERSION)" "$(sqlc version | sed 's/^v//')"
same gcc 12 "$(gcc -dumpversion)" # Debian bookworm's; neither image pins it closer
same libpact_ffi "$(pin PACT_FFI_VERSION)" "$pact"
[ "$status" = 0 ] && echo "test-ci-slot-pins: Go, sqlc, gcc and libpact_ffi are as $dockerfile pins them"
exit "$status"
