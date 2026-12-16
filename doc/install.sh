#!/usr/bin/env bash
# Install this fork's Lake as the elan toolchain `lean4-lakeplus`:
# a copy of the base toolchain (default v4.37.0) whose Lake is replaced.
#
#   doc/ccc-claude/install.sh
#   elan override set lean4-lakeplus   # in a project, or: lake +lean4-lakeplus build
#
# Environment: BASE_TOOLCHAIN, NAME (toolchain name), DST (install directory).
set -euo pipefail

REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
ELAN_HOME=${ELAN_HOME:-$HOME/.elan}
BASE=${BASE_TOOLCHAIN:-leanprover--lean4---v4.37.0}
NAME=${NAME:-lean4-lakeplus}
DST=${DST:-$HOME/.local/share/$NAME}
SRC="$ELAN_HOME/toolchains/$BASE"

[ -d "$SRC" ] || { echo "base toolchain not found: $SRC (run: elan toolchain install ${BASE//---/:})" >&2; exit 1; }

echo "# building Lake"
(cd "$REPO/tests/lake" && lake build)
BUILD="$REPO/tests/lake/.lake/build"

echo "# copying $SRC -> $DST"
rm -rf "$DST"
mkdir -p "$(dirname -- "$DST")"
if [ "$(uname)" = Darwin ]; then
  cp -cR "$SRC" "$DST"            # APFS clone: no extra disk space
else
  cp -a --reflink=auto "$SRC" "$DST"
fi

echo "# replacing Lake"
cp "$BUILD/bin/lake" "$DST/bin/lake"
# Lake's modules are imported when elaborating `lakefile.lean`; they must match the binary.
rm -rf "$DST/lib/lean/Lake"
cp -R "$BUILD/lib/lean/Lake" "$DST/lib/lean/Lake"
for f in "$BUILD"/lib/lean/Lake.* "$BUILD"/lib/lean/LakeMain.*; do
  case "$f" in *.hash|*.trace) continue;; esac
  cp "$f" "$DST/lib/lean/"
done
find "$DST/lib/lean/Lake" \( -name '*.hash' -o -name '*.trace' \) -delete

elan toolchain link "$NAME" "$DST"
echo "# installed toolchain '$NAME' at $DST"
"$DST/bin/lake" --version
