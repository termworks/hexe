#!/usr/bin/env bash
# Fetch the pinned liblink and apply hexe's Zig 0.17 compatibility patch into vendor/liblink.
set -euo pipefail

LIBLINK_REV="${LIBLINK_REV:-0.0.13}"
LIBLINK_URL="${LIBLINK_URL:-https://github.com/libzig/liblink}"

root="$(cd "$(dirname "$0")/.." && pwd)"
dir="$root/vendor/liblink"
patch="$root/patches/liblink-zig-0.17.patch"

test -f "$patch" || { echo "missing $patch" >&2; exit 1; }

rm -rf "$dir"
mkdir -p "$dir"
git -C "$dir" init -q .
git -C "$dir" remote add origin "$LIBLINK_URL"
git -C "$dir" fetch -q --depth 1 origin "$LIBLINK_REV"
git -C "$dir" checkout -q FETCH_HEAD
git -C "$dir" apply --whitespace=nowarn "$patch"
echo "liblink $LIBLINK_REV + patches/liblink-zig-0.17.patch -> vendor/liblink"
