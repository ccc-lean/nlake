#!/usr/bin/env bash
# Install nlake as the elan toolchain `nlake`:
# a copy of the base toolchain (default v4.37.0) whose Lake is replaced.
#
#   scripts/install.sh
#   elan override set nlake   # in a project, or: lake +nlake build
#
# Environment: BASE_TOOLCHAIN, NAME (toolchain name), DST (install directory).
set -euo pipefail

REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
ELAN_HOME=${ELAN_HOME:-$HOME/.elan}
# Either elan's name (`leanprover/lean4:v4.37.0`) or its directory name.
BASE=${BASE_TOOLCHAIN:-leanprover/lean4:v4.37.0}
BASE=${BASE//\//--}; BASE=${BASE//:/---}
NAME=${NAME:-nlake}
DST=${DST:-$HOME/.local/share/$NAME}
SRC="$ELAN_HOME/toolchains/$BASE"

[ -d "$SRC" ] || { echo "base toolchain not found: $SRC (run: elan toolchain install ${BASE_TOOLCHAIN:-leanprover/lean4:v4.37.0})" >&2; exit 1; }

echo "# building Lake"
# The Lake package is built as `bootstrap` (like Lean core), which compiles C files
# against `.lake/build/include`: point it at the base toolchain's headers.
mkdir -p "$REPO/.lake/build/include"
ln -sfn "$SRC/include/lean" "$REPO/.lake/build/include/lean"
(cd "$REPO" && lake build && lake build Lake.All Lake:shared LeanExport:shared LeanExport:static)
BUILD="$REPO/.lake/build"
# Object files of every Lake module, also those outside the `Lake` library's import
# closure (e.g., `Lake.All`), for `libLake.a` and `libLake_shared` below.
# shellcheck disable=SC2046
(cd "$REPO" && lake build $(cd "$BUILD/ir" && find Lake -name '*.c' \
  | sed 's/\.c$//; s|/|.|g; s/^/+/; s/$/:c.o.export/'))

echo "# copying $SRC -> $DST"
rm -rf "$DST"
mkdir -p "$DST"
# Copy the contents (`$SRC/.`): a toolchain from `elan toolchain link` is a symlink,
# and copying the link itself would make `$DST` point at the base toolchain,
# so replacing Lake below would overwrite the base toolchain's Lake.
if [ "$(uname)" = Darwin ]; then
  cp -cR "$SRC/." "$DST"          # APFS clone: no extra disk space
else
  cp -a --reflink=auto "$SRC/." "$DST"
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
# Executables that import Lake (e.g., Batteries' `runLinter`) link these static libraries.
# Like the official `libLake.a`, it holds every module of Lake: the `static` facet of the
# `Lake` library would hold only those `Lake.lean` imports.
# Members are named by path (`Lake_Build_Basic.o`): `ar` keeps one member per file name.
OBJDIR=$(mktemp -d)
(cd "$BUILD/ir" && find Lake Lake.c.o.export -name '*.c.o.export') | while read -r o; do
  n=${o%.c.o.export}; cp "$BUILD/ir/$o" "$OBJDIR/${n//\//_}.o"
done
rm -f "$DST/lib/lean/libLake.a"
(cd "$OBJDIR" && find . -name '*.o' -print0 | xargs -0 ar rcs "$DST/lib/lean/libLake.a")
rm -rf "$OBJDIR"
cp "$BUILD/lib/libLeanExport.a" "$DST/lib/lean/"

# `libLake_shared` is loaded by modules that import Lake (e.g., with `precompileModules`);
# it must match the new Lake too. Relink it from the objects of `Lake` and `LeanExport`.
if [ "$(uname)" = Darwin ]; then
  # Not `LeanExport.c.o.export`: the root of the `lean4export` executable defines
  # `lean_main`, which would take over `lean`'s own `main` in processes loading it.
  OBJS=$(find "$BUILD/ir/Lake" "$BUILD/ir/LeanExport" "$BUILD/ir/Lake.c.o.export" \
    -name '*.c.o.export')
  # shellcheck disable=SC2086
  "$DST/bin/clang" -shared -o "$DST/lib/lean/libLake_shared.dylib" $OBJS \
    --sysroot "$DST" -L "$DST/lib/lean" -L "$DST/lib" -L "$DST/lib/libc" -fuse-ld=lld \
    -install_name @rpath/libLake_shared.dylib \
    -lInit_shared -lleanshared -lleanshared_1 -lleanshared_2 -lleanshared_3 \
    -lc++ -lgmp -luv -lssl -lcrypto -Wl,-undefined,dynamic_lookup -Wl,-no_fixup_chains
  # Like the official one, `lake` links `libLake_shared` instead of holding all of
  # Lean and Lake (35 KB instead of 200 MB), so a Lake-only release is small.
  "$DST/bin/clang" -o "$DST/bin/lake" "$BUILD/ir/LakeMain.c.o.export" \
    --sysroot "$DST" -L "$DST/lib/lean" -L "$DST/lib" -L "$DST/lib/libc" -fuse-ld=lld \
    -lLake_shared -lInit_shared -lleanshared_3 -lleanshared_2 -lleanshared_1 -lleanshared \
    -Wl,-rpath,@executable_path/../lib -Wl,-rpath,@executable_path/../lib/lean
elif [ "$(uname)" = Linux ]; then
  OBJS=$(find "$BUILD/ir/Lake" "$BUILD/ir/LeanExport" "$BUILD/ir/Lake.c.o.export" \
    -name '*.c.o.export')
  LEANSHARED=$(cd "$DST/lib/lean" && ls libleanshared*.so | sed 's/^lib\(.*\)\.so$/-l\1/')
  # `leanc` supplies the sysroot and flags, as when Lake links shared libraries itself.
  # shellcheck disable=SC2086
  "$DST/bin/leanc" -shared -o "$DST/lib/lean/libLake_shared.so" $OBJS \
    -L "$DST/lib/lean" -Wl,-soname,libLake_shared.so -lInit_shared $LEANSHARED
else
  echo "warning: libLake_shared not relinked on this platform" >&2
fi

# Already linked from an earlier install: the link points at `$DST`, which was just refreshed.
if [ -z "${NO_ELAN_LINK:-}" ]; then
  elan toolchain list | grep -qx "$NAME" || elan toolchain link "$NAME" "$DST"
fi
echo "# installed toolchain '$NAME' at $DST"
"$DST/bin/lake" --version
