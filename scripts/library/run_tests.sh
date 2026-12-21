#!/usr/bin/env bash
# Tests the Auri Library rules (storage cap, focus point after a crop change) without the iOS SDK.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; src="$here/../../Sources/XPanLeica"; out="${1:-$(mktemp -d)}"; mkdir -p "$out"
swiftc -o "$out/library_tests" "$src/AuriLibraryPolicy.swift" "$here/main.swift"
"$out/library_tests"
