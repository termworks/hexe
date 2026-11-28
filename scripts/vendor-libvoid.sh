#!/usr/bin/env bash
# Fetch the pinned libvoid and apply hexe's Zig 0.17 compatibility patch into vendor/libvoid.
set -euo pipefail

LIBVOID_REV="${LIBVOID_REV:-8fc034c27194089852920cd2213218150b29f23c}"
LIBVOID_URL="${LIBVOID_URL:-https://github.com/libzig/libvoid}"

root="$(cd "$(dirname "$0")/.." && pwd)"
dir="$root/vendor/libvoid"
patch="$root/patches/libvoid-zig-0.17.patch"

test -f "$patch" || { echo "missing $patch" >&2; exit 1; }

rm -rf "$dir"
mkdir -p "$dir"
git -C "$dir" init -q .
git -C "$dir" remote add origin "$LIBVOID_URL"
git -C "$dir" fetch -q --depth 1 origin "$LIBVOID_REV"
git -C "$dir" checkout -q FETCH_HEAD
git -C "$dir" apply --whitespace=nowarn "$patch"
echo "libvoid $LIBVOID_REV + patches/libvoid-zig-0.17.patch -> vendor/libvoid"
