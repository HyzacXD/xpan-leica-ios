#!/usr/bin/env bash
# Tests the aperture feature without an iPhone or Metal: pure Swift logic, then the real shader source on the CPU.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; src="$here/../../Sources/XPanLeica"; out="${1:-$(mktemp -d)}"; mkdir -p "$out"
swiftc -O -o "$out/aperture_tool" "$src/ApertureModel.swift" "$src/ApertureLights.swift" "$src/ApertureShaders.swift" "$here/main.swift"
"$out/aperture_tool" test
"$out/aperture_tool" shader > "$out/shaders.metal"
# Metal has no implicit double: an unsuffixed literal silently changes types in C++, so reject them
if grep -nE '(^|[^A-Za-z0-9_.])[0-9]+\.[0-9]+([^0-9fe]|$)' "$out/shaders.metal"; then echo "unsuffixed float literal"; exit 1; fi
clang++ -std=c++20 -O3 -ffast-math -Wall -Werror=double-promotion -Wno-unknown-attributes -Wno-ignored-attributes -pthread -I"$here" -I"$out" -o "$out/harness" "$here/harness.cpp"
echo "shader source compiles; harness: $out/harness"
