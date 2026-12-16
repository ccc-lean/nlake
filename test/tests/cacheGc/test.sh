#!/usr/bin/env bash
source ../common.sh

./clean.sh

# Test `lake cache du` and `lake cache gc` over the workspace registry,
# the shared Git mirrors, and the artifact cache.

echo "# SETUP"
mkdir work && cd work
ROOT=$(pwd)
export LAKE_GIT_MIRROR_DIR="$ROOT/mirror"
export LAKE_REGISTRY_DIR="$ROOT/registry"
export LAKE_CACHE_DIR="$ROOT/cache"
unset LAKE_ARTIFACT_CACHE

mkdir dep
pushd dep
printf 'name = "dep"\n[[lean_lib]]\nname = "Dep"\n' > lakefile.toml
echo 'def dep := 1' > Dep.lean
init_git
REV1=$(git rev-parse HEAD)
popd

mk_ws() {
  mkdir "$1"
  cat > "$1/lakefile.toml" <<TOML
name = "$1"
defaultTargets = ["$2"]
[[require]]
name = "dep"
git = "file://$ROOT/dep"
rev = "master"
[[lean_lib]]
name = "$2"
TOML
  echo "import Dep
def $1 := dep + $3" > "$1/$2.lean"
}
mk_ws a A 1
mk_ws b B 2

echo "# TEST: builds register workspaces and fill the caches"
pushd a; test_run build; popd
pushd b; test_run build; popd
test_exp "$(ls "$LAKE_REGISTRY_DIR" | wc -l | tr -d ' ')" = 2
test_exp -d "$LAKE_CACHE_DIR/artifacts"
ARTS0=$(find "$LAKE_CACHE_DIR/artifacts" -type f | wc -l | tr -d ' ')
test_exp "$ARTS0" -gt 0

echo "# TEST: lake cache du"
test_out "artifact cache" cache du
match_text "git mirrors" produced.out
match_text "$ROOT/a" produced.out
match_text "$ROOT/b" produced.out

echo "# TEST: the workspaces use different commits of the mirror"
pushd dep
echo 'def dep2 := 2' >> Dep.lean
git commit -q -am "second commit"
REV2=$(git rev-parse HEAD)
popd
pushd b; test_run update; test_run build; popd
ARTS0=$(find "$LAKE_CACHE_DIR/artifacts" -type f | wc -l | tr -d ' ')
MIRROR="$LAKE_GIT_MIRROR_DIR/$(ls "$LAKE_GIT_MIRROR_DIR")"
test_cmd git -C "$MIRROR" rev-parse --verify "refs/lake/keep/$REV1"
test_cmd git -C "$MIRROR" rev-parse --verify "refs/lake/keep/$REV2"

echo "# TEST: --dry-run removes nothing"
rm -rf a
test_out "would remove" cache gc --dry-run --older-than=0
match_text "1 gone workspaces" produced.out
test_exp "$(ls "$LAKE_REGISTRY_DIR" | wc -l | tr -d ' ')" = 2
test_exp "$(find "$LAKE_CACHE_DIR/artifacts" -type f | wc -l | tr -d ' ')" = "$ARTS0"

echo "# TEST: gc drops what only the deleted workspace used"
test_out "removed:" cache gc --older-than=0
test_exp "$(ls "$LAKE_REGISTRY_DIR" | wc -l | tr -d ' ')" = 1
test_cmd_fails git -C "$MIRROR" rev-parse --verify --quiet "refs/lake/keep/$REV1"
test_cmd git -C "$MIRROR" rev-parse --verify "refs/lake/keep/$REV2"
ARTS1=$(find "$LAKE_CACHE_DIR/artifacts" -type f | wc -l | tr -d ' ')
test_exp "$ARTS1" -lt "$ARTS0"
# what b uses stays (hard-linked or named by its traces), so b is still up to date
pushd b
test_run build --no-build
popd

echo "# TEST: the default age keeps recent artifacts"
rm -rf b/.lake/build
test_out "removed: 0 artifacts" cache gc

echo "# TEST: artifacts used straight from the cache are kept"
pushd b; test_run build; popd
mk_ws c C 3
pushd c; test_run build; popd
rm -rf b
test_out "removed:" cache gc --older-than=0
pushd c
test_run build --no-build
popd

echo "# TEST: a mirror no workspace uses is removed"
rm -rf c
test_out "1 mirrors" cache gc --older-than=0
test_exp ! -d "$MIRROR"
