#!/usr/bin/env bash
# Usage: run_tests.sh [reference-dir]   (reference-dir: stack.f32 + stack.txt written by evaluate.py)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; root="$here/../.."
bin="$(mktemp -d)"; trap 'rm -rf "$bin"' EXIT
swiftc -O -swift-version 5 -o "$bin/t" "$root/Sources/XPanLeica/IroNightDenoiseCore.swift" "$here/main.swift"
if [ $# -ge 1 ]; then "$bin/t" "$root/Sources/XPanLeica/Resources/leica_engine" "$1"; else "$bin/t"; fi
