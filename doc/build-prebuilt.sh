#!/usr/bin/env bash
# Build a package of the index at its latest version and pack its build directory
# for the index's `builds` (doc/ccc-claude/p9-prebuilt.md, p13-builds.md).
#
#   doc/ccc-claude/build-prebuilt.sh [--publish] <index checkout> <package> [workdir]
#
# Uses `$LAKE` (default `lake`), which must be lake-plus for the version's toolchain.
# Clones the package at its tag into <workdir>/src/<package>, runs `lake build` with
# caches of its own under <workdir>, and writes
# <workdir>/<package>-<version>-<platform>.tar.gz.
#
# With --publish, also uploads the archive to the release `builds` of the index's
# GitHub repository and records it in the checkout with `lake publish --build`
# (commit and push the index afterwards). Needs `gh` and `jq`.
set -euo pipefail
PUBLISH=
if [ "${1:-}" = --publish ]; then PUBLISH=1; shift; fi
INDEX=$(cd "${1:?usage: build-prebuilt.sh [--publish] <index> <package> [workdir]}" && pwd)
PKG=${2:?usage: build-prebuilt.sh [--publish] <index> <package> [workdir]}
WORK=${3:-$PWD/prebuilt}
LAKE=${LAKE:-lake}

ENTRY="$INDEX/packages/$PKG.json"
[ -f "$ENTRY" ] || { echo "no index entry: $ENTRY" >&2; exit 1; }
REPO=$(jq -r .repo "$ENTRY")
VERSION=$(jq -r '.versions | map(select(.yanked | not)) | last | .version' "$ENTRY")
TAG=$(jq -r --arg v "$VERSION" '.versions[] | select(.version == $v) | .tag' "$ENTRY")
TOOLCHAIN=$(jq -r --arg v "$VERSION" '.versions[] | select(.version == $v) | .toolchain' "$ENTRY")

case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) PLATFORM=darwin_aarch64 ;;
  Darwin-x86_64) PLATFORM=darwin ;;
  Linux-aarch64|Linux-arm64) PLATFORM=linux_aarch64 ;;
  Linux-x86_64) PLATFORM=linux ;;
  *) echo "unsupported platform: $(uname -s)-$(uname -m)" >&2; exit 1 ;;
esac

mkdir -p "$WORK/src"; WORK=$(cd "$WORK" && pwd)
SRC="$WORK/src/$PKG"
ARCHIVE="$WORK/$PKG-$VERSION-$PLATFORM.tar.gz"
echo "== $PKG $VERSION ($TAG, $TOOLCHAIN, $PLATFORM)"

rm -rf "$SRC"
git clone -q --depth 1 --branch "$TAG" "$REPO" "$SRC"
if [ "$(tr -d '[:space:]' < "$SRC/lean-toolchain")" != "$TOOLCHAIN" ]; then
  echo "$PKG: lean-toolchain is not $TOOLCHAIN" >&2; exit 1
fi

# caches of its own, so the archive holds files rather than links into a shared cache
export XDG_CACHE_HOME="$WORK/xdg" LAKE_CACHE_DIR="$WORK/xdg/lake"
export LAKE_GIT_MIRROR_DIR="$WORK/xdg/lake/git" LAKE_REGISTRY_DIR="$WORK/xdg/lake/ws"
(cd "$SRC" && "$LAKE" build)
(cd "$SRC" && "$LAKE" pack "$ARCHIVE")
ls -l "$ARCHIVE"

if [ -n "$PUBLISH" ]; then
  SLUG=$(git -C "$INDEX" remote get-url origin | sed -E 's|.*github.com[:/]||; s|\.git$||')
  gh release upload builds "$ARCHIVE" -R "$SLUG" --clobber
  URL="https://github.com/$SLUG/releases/download/builds/$(basename "$ARCHIVE")"
  (cd "$SRC" && "$LAKE" publish --tag "$TAG" --index "$INDEX" --build "$URL")
fi
