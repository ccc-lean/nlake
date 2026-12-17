#!/usr/bin/env bash
# Package the Lake of an installed lake-plus toolchain as a Lake-only release archive:
# just the files that differ from the official base toolchain (the `lake` binary,
# Lake's modules and libraries). `install-release.sh` combines it with the base
# toolchain from elan, so a release does not carry all of Lean (tens of MB, not 700).
#
#   doc/ccc-claude/package-lake.sh <tag> [toolchain dir] [outdir]
#   e.g. doc/ccc-claude/package-lake.sh v4.37.0-lakeplus.3
#
# Environment: BASE_TOOLCHAIN (default leanprover/lean4:v4.37.0), recorded in the archive.
set -euo pipefail

TAG=${1:?usage: package-lake.sh <tag> [toolchain dir] [outdir]}
DST=${2:-$HOME/.local/share/lean4-lakeplus}
OUT=${3:-dist}
VERSION=${TAG#v}
BASE=${BASE_TOOLCHAIN:-leanprover/lean4:v4.37.0}

case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) PLATFORM=darwin_aarch64 ;;
  Darwin-x86_64) PLATFORM=darwin ;;
  Linux-aarch64|Linux-arm64) PLATFORM=linux_aarch64 ;;
  Linux-x86_64) PLATFORM=linux ;;
  *) echo "unsupported platform: $(uname -s)-$(uname -m)" >&2; exit 1 ;;
esac

NAME="lake-plus-$VERSION-$PLATFORM"
mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/bin" "$STAGE/lib/lean"
cp "$DST/bin/lake" "$STAGE/bin/"
cp -R "$DST/lib/lean/Lake" "$STAGE/lib/lean/"
cp "$DST"/lib/lean/Lake.* "$DST"/lib/lean/LakeMain.* "$STAGE/lib/lean/"
cp "$DST/lib/lean/libLake.a" "$DST/lib/lean/libLeanExport.a" "$STAGE/lib/lean/"
cp "$DST"/lib/lean/libLake_shared.* "$STAGE/lib/lean/"
echo "$BASE" > "$STAGE/BASE_TOOLCHAIN"
# COPYFILE_DISABLE: no AppleDouble `._*` entries from macOS tar
COPYFILE_DISABLE=1 tar -C "$STAGE" -czf "$OUT/$NAME.tar.gz" .
ls -l "$OUT/$NAME.tar.gz"
