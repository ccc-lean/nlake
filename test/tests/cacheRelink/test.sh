#!/usr/bin/env bash
source ../common.sh

./clean.sh

# lake-plus v0.11: outputs that are separate copies of artifacts already in the
# writable cache become hard links to them, on restore and on ingest. Copies arise
# when a tool other than Lake unpacks a build into each project (Mathlib's cache).

mkdir work && cd work
ROOT=$(pwd)
export LAKE_CACHE_DIR="$ROOT/cache"
export LAKE_REGISTRY_DIR="$ROOT/registry"
unset LAKE_ARTIFACT_CACHE LAKE_RESTORE_ARTIFACTS

links() { ls -l "$1" | awk '{print $2}'; }
copy_in_place() { cp "$1" "$1.tmp" && rm -f "$1" && mv "$1.tmp" "$1"; }

mk_ws() {
  mkdir "$1"
  printf 'name = "%s"\ndefaultTargets = ["A"]\n[[lean_lib]]\nname = "A"\n' "$1" > "$1/lakefile.toml"
  echo 'def a := 1' > "$1/A.lean"
}

echo "# TEST: restore turns a copy back into a link"
mk_ws a
pushd a
test_run build
OLEAN=.lake/build/lib/lean/A.olean
test_exp "$(links $OLEAN)" -gt 1
copy_in_place $OLEAN
copy_in_place .lake/build/lib/lean/A.ilean
test_exp "$(links $OLEAN)" = 1
test_run build
test_exp "$(links $OLEAN)" -gt 1
test_exp "$(links .lake/build/lib/lean/A.ilean)" -gt 1
popd

echo "# TEST: ingest links a copy whose content is already cached"
# b is built without the cache: its outputs are files of their own
mk_ws b
pushd b
LAKE_ARTIFACT_CACHE=false test_run build
OLEAN=.lake/build/lib/lean/A.olean
test_exp "$(links $OLEAN)" = 1
# with the cache, Lake records b's up-to-date outputs; a already put the same content there
test_run build
test_exp "$(links $OLEAN)" -gt 1
test_run build --no-build
popd

echo "# TEST: no linking when the cache is read-only"
mk_ws c
pushd c
LAKE_ARTIFACT_CACHE=false test_run build
OLEAN=.lake/build/lib/lean/A.olean
LAKE_ARTIFACT_CACHE=read test_run build
test_exp "$(links $OLEAN)" = 1
popd

echo "# TEST: after lake exe, outputs the program unpacked are linked to the cache"
# like Mathlib's `lake exe cache get`: rewrites a build output and its `.hash`
mkdir d
cat > d/lakefile.toml <<'TOML'
name = "d"
defaultTargets = ["A"]
[[lean_lib]]
name = "A"
[[lean_exe]]
name = "unpack"
root = "Unpack"
TOML
echo 'def a := 1' > d/A.lean
cat > d/Unpack.lean <<'LEAN'
def main : IO Unit := do
  let f : System.FilePath := ".lake/build/lib/lean/A.olean"
  let bytes ← IO.FS.readBinFile f
  IO.FS.removeFile f
  IO.FS.writeBinFile f bytes
  let hash := f.toString ++ ".hash"
  IO.FS.writeFile hash (← IO.FS.readFile hash)
LEAN
pushd d
test_run build
OLEAN=.lake/build/lib/lean/A.olean
test_exp "$(links $OLEAN)" -gt 1
test_out "linked 1 new files" exe unpack
test_exp "$(links $OLEAN)" -gt 1
# without a writable cache, nothing is linked
LAKE_ARTIFACT_CACHE=read test_run exe unpack
test_exp "$(links $OLEAN)" = 1
popd

echo "# TEST: after post-update hooks, outputs they unpacked are linked to the cache"
# like Mathlib's hook, which runs `cache get` inside `lake update`
mkdir e
cat > e/lakefile.lean <<'LEAN'
import Lake
open Lake DSL

package e

@[default_target] lean_lib A

post_update pkg do
  let f := pkg.dir / ".lake" / "build" / "lib" / "lean" / "A.olean"
  if (← f.pathExists) then
    let bytes ← IO.FS.readBinFile f
    IO.FS.removeFile f
    IO.FS.writeBinFile f bytes
    let hash := f.toString ++ ".hash"
    IO.FS.writeFile hash (← IO.FS.readFile hash)
LEAN
echo 'def a := 1' > e/A.lean
pushd e
test_run build
OLEAN=.lake/build/lib/lean/A.olean
test_exp "$(links $OLEAN)" -gt 1
test_out "linked 1 new files" update
test_exp "$(links $OLEAN)" -gt 1
popd
