#!/bin/sh
# Regenerate version.blood from package.blood so the binary reports the package version.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
manifest="$root/package.blood"
out="$root/version.blood"

version=$(sed -nE 's/^[[:space:]]*version:[[:space:]]*"([^"]+)".*/\1/p' "$manifest" | head -n 1)
if [ -z "$version" ]; then
    echo "sync-version: no version field found in $manifest" >&2
    exit 1
fi

tmp="$out.tmp"
trap 'rm -f "$tmp"' 0
trap 'rm -f "$tmp"; exit 1' HUP INT TERM
cat > "$tmp" <<EOF
namespace hookd

// Generated from package.blood by scripts/sync-version.sh. Do not edit by hand.
pub const VERSION: str = "$version"
EOF

if [ -f "$out" ] && cmp -s "$tmp" "$out"; then
    exit 0
fi
mv "$tmp" "$out"
