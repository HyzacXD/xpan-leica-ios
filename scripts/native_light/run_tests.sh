#!/usr/bin/env bash
# Tests Authentic Lighting without an iPhone or Metal: the analysis in Swift, then the real shader source on the CPU.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; src="$here/../../Sources/XPanLeica"; out="${1:-$(mktemp -d)}"; mkdir -p "$out"
swiftc -O -o "$out/nl_tool" "$src/NativeLightCore.swift" "$here/main.swift"
"$out/nl_tool" shader > "$out/native_light.metal"
if grep -nE '(^|[^A-Za-z0-9_.])[0-9]+\.[0-9]+([^0-9fe]|$)' "$out/native_light.metal"; then echo "unsuffixed float literal"; exit 1; fi
clang++ -std=c++20 -O2 -Wall -Werror=double-promotion -Wno-unknown-attributes -Wno-ignored-attributes -I"$here/../aperture" -I"$out" -o "$out/nl_harness" "$here/harness.cpp"
for s in $("$out/nl_tool" scenes "$out"); do "$out/nl_harness" "$out/$s.ppm" "$out/$s.bin" "$out/${s}_out.ppm"; done
"$out/nl_tool" check "$out"
