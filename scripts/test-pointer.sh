#!/bin/bash
# Run from a logged-in Mac desktop. Leave the physical pointer idle during sampling.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'if [[ -n ${pid:-} ]]; then kill "$pid" 2>/dev/null || true; fi; rm -rf "$tmp"' EXIT
swiftc -parse-as-library scripts/pointer/Target.swift -o "$tmp/Target"
swiftc -package-name OpenDive Sources/DiveKit/*/*.swift scripts/pointer/Check.swift -o "$tmp/Check"
"$tmp/Target" > "$tmp/events" &
pid=$!
sleep 1
"$tmp/Check" "$pid" "$tmp/events" || { cat "$tmp/events"; exit 1; }
