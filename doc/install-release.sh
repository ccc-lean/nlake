#!/usr/bin/env bash
# Install a lake-plus release as the elan toolchain `lean4-lakeplus`: downloads the
# release's Lake-only archive (made by package-lake.sh) and combines it with the
# official base toolchain, which elan installs if needed.
#
#   curl -sSfL https://raw.githubusercontent.com/ccc-lean/lean4/lake-plus/doc/ccc-claude/install-release.sh | bash
#   curl -sSfL …/install-release.sh | bash -s -- v4.37.0-lakeplus.3     # a given release
#
# Then, in a project: `elan override set lean4-lakeplus`.
# Environment: NAME (toolchain name), DST (install directory), ELAN_HOME,
# ARCHIVE (a local Lake-only archive to install instead of downloading one).
set -euo pipefail

REPO=ccc-lean/lean4
TAG=${1:-latest}
NAME=${NAME:-lean4-lakeplus}
DST=${DST:-$HOME/.local/share/$NAME}
ELAN_HOME=${ELAN_HOME:-$HOME/.elan}

command -v elan > /dev/null || { echo "elan is required: https://github.com/leanprover/elan" >&2; exit 1; }
case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) PLATFORM=darwin_aarch64 ;;
  Darwin-x86_64) PLATFORM=darwin ;;
  Linux-aarch64|Linux-arm64) PLATFORM=linux_aarch64 ;;
  Linux-x86_64) PLATFORM=linux ;;
  *) echo "unsupported platform: $(uname -s)-$(uname -m)" >&2; exit 1 ;;
esac

if [ "$TAG" = latest ] && [ -z "${ARCHIVE:-}" ]; then
  TAG=$(curl -sSfL -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest")
  TAG=${TAG##*/}
fi
VERSION=${TAG#v}
URL="https://github.com/$REPO/releases/download/$TAG/lake-plus-$VERSION-$PLATFORM.tar.gz"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
if [ -n "${ARCHIVE:-}" ]; then        # a local archive instead (for testing)
  cp "$ARCHIVE" "$TMP/lake.tar.gz"
else
  echo "# downloading $URL"
  curl -sSfL -o "$TMP/lake.tar.gz" "$URL" || { echo "no Lake-only archive for $PLATFORM in release $TAG" >&2; exit 1; }
fi
mkdir "$TMP/lake"
tar -xzf "$TMP/lake.tar.gz" -C "$TMP/lake"

BASE=$(cat "$TMP/lake/BASE_TOOLCHAIN")
rm "$TMP/lake/BASE_TOOLCHAIN"
echo "# base toolchain $BASE"
elan toolchain install "$BASE"
BASEDIR=${BASE//\//--}; BASEDIR=${BASEDIR//:/---}
SRC="$ELAN_HOME/toolchains/$BASEDIR"
[ -d "$SRC" ] || { echo "base toolchain not found: $SRC" >&2; exit 1; }

echo "# installing $DST"
rm -rf "$DST"
mkdir -p "$(dirname -- "$DST")"
if [ "$(uname)" = Darwin ]; then
  cp -cR "$SRC" "$DST"            # APFS clone: no extra disk space
else
  cp -a --reflink=auto "$SRC" "$DST"
fi
rm -rf "$DST/lib/lean/Lake"
cp -R "$TMP/lake/." "$DST/"

elan toolchain list | grep -qx "$NAME" || elan toolchain link "$NAME" "$DST"
echo "# installed toolchain '$NAME' (${ARCHIVE:-$TAG}) at $DST"
"$DST/bin/lake" --version
