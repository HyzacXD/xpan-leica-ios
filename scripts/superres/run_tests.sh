#!/usr/bin/env bash
# Tests the 2x super-resolution merge without an iPhone or Metal: geometry in Swift, then the real shader source on the
# CPU against a synthetic hand-held burst whose true high-resolution picture is known.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; src="$here/../../Sources/XPanLeica"; out="${1:-$(mktemp -d)}"; mkdir -p "$out"
swiftc -O -o "$out/sr_tool" "$src/SuperResCore.swift" "$here/main.swift"
"$out/sr_tool" test
"$out/sr_tool" shader > "$out/superres.metal"
if grep -nE '(^|[^A-Za-z0-9_.])[0-9]+\.[0-9]+([^0-9fe]|$)' "$out/superres.metal"; then echo "unsuffixed float literal"; exit 1; fi
clang++ -std=c++20 -O3 -ffast-math -fno-finite-math-only -Wall -Werror=double-promotion -Wno-unknown-attributes -Wno-ignored-attributes -Wno-unused-function -pthread -I"$here/../aperture" -I"$out" -o "$out/sr_harness" "$here/harness.cpp"
"$out/sr_harness"
