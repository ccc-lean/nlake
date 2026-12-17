#!/usr/bin/env bash
# Package an installed lake-plus toolchain as an elan release archive, named like
# the official ones, so that `elan toolchain install ccc-lean/lean4:<tag>` works
# once the archive is attached to the GitHub release `<tag>` of the fork.
#
#   doc/ccc-claude/package.sh <tag> [toolchain dir] [outdir]
#   e.g. doc/ccc-claude/package.sh v4.37.0-lakeplus.5
set -euo pipefail

TAG=${1:?usage: package.sh <tag> [toolchain dir] [outdir]}
DST=${2:-$HOME/.local/share/lean4-lakeplus}
OUT=${3:-dist}
VERSION=${TAG#v}

case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) PLATFORM=darwin_aarch64 ;;
  Darwin-x86_64) PLATFORM=darwin ;;
  Linux-aarch64|Linux-arm64) PLATFORM=linux_aarch64 ;;
  Linux-x86_64) PLATFORM=linux ;;
  *) echo "unsupported platform: $(uname -s)-$(uname -m)" >&2; exit 1 ;;
esac

NAME="lean-$VERSION-$PLATFORM"
mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
# The archive holds one top-level directory, like the official releases.
cp -R "$DST" "$STAGE/$NAME"
# COPYFILE_DISABLE: no AppleDouble `._*` entries from macOS tar (elan rejects them)
COPYFILE_DISABLE=1 tar -C "$STAGE" -cf - "$NAME" | zstd "-${ZSTD_LEVEL:-19}" -T0 -q -o "$OUT/$NAME.tar.zst" -f
# No `.zip`: elan prefers it to `.tar.zst` where both exist, and its zip extraction
# writes symbolic links (e.g., `lib/libc++.so.1`) as small files holding the link
# target, which breaks the toolchain. With only `.tar.zst`, elan uses that.
ls -l "$OUT/$NAME.tar.zst"
