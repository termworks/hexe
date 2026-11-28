#!/usr/bin/env bash
# Fetch pinned libfast + libsafe and apply hexe's Zig 0.17 compatibility patches into vendor/libfast.
set -euo pipefail

LIBFAST_REV="${LIBFAST_REV:-0.0.16}"
LIBFAST_URL="${LIBFAST_URL:-https://github.com/bresilla/libfast}"
LIBSAFE_REV="${LIBSAFE_REV:-0.0.8}"
LIBSAFE_URL="${LIBSAFE_URL:-https://github.com/libzig/libsafe}"

root="$(cd "$(dirname "$0")/.." && pwd)"
dir="$root/vendor/libfast"
patch_fast="$root/patches/libfast-zig-0.17.patch"
patch_safe="$root/patches/libsafe-zig-0.17.patch"

test -f "$patch_fast" || { echo "missing $patch_fast" >&2; exit 1; }
test -f "$patch_safe" || { echo "missing $patch_safe" >&2; exit 1; }

rm -rf "$dir"
mkdir -p "$dir"
git -C "$dir" init -q .
git -C "$dir" remote add origin "$LIBFAST_URL"
git -C "$dir" fetch -q --depth 1 origin "$LIBFAST_REV"
git -C "$dir" checkout -q FETCH_HEAD
git -C "$dir" apply --whitespace=nowarn "$patch_fast"

mkdir -p "$dir/libsafe"
git -C "$dir/libsafe" init -q .
git -C "$dir/libsafe" remote add origin "$LIBSAFE_URL"
git -C "$dir/libsafe" fetch -q --depth 1 origin "$LIBSAFE_REV"
git -C "$dir/libsafe" checkout -q FETCH_HEAD
git -C "$dir/libsafe" apply --whitespace=nowarn "$patch_safe"
rm -rf "$dir/libsafe/.git"

echo "libfast $LIBFAST_REV + libsafe $LIBSAFE_REV -> vendor/libfast"
