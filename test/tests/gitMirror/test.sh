#!/usr/bin/env bash
source ../common.sh

./clean.sh

# Test the shared Git mirror (`LAKE_GIT_MIRROR_DIR`) and offline mode (`--offline`).

echo "# SETUP"
mkdir work && cd work
ROOT=$(pwd)
export LAKE_GIT_MIRROR_DIR="$ROOT/mirror"
unset LAKE_OFFLINE LAKE_GIT_MIRROR

mkdir dep
pushd dep
cat > lakefile.toml <<TOML
name = "dep"
[[lean_lib]]
name = "Dep"
TOML
echo 'def dep := 1' > Dep.lean
init_git
REV1=$(git rev-parse HEAD)
popd

DEP_URL="file://$ROOT/dep"

mk_ws() {
  mkdir "$1"
  cat > "$1/lakefile.toml" <<TOML
name = "$1"
[[require]]
name = "dep"
git = "$DEP_URL"
rev = "${2:-master}"
TOML
}

mk_ws a
mk_ws b

echo "# TEST: the first workspace fills the mirror"
pushd a
test_out "fetching revision 'master'" update
popd
test_exp -d "$LAKE_GIT_MIRROR_DIR"
test_exp "$(ls "$LAKE_GIT_MIRROR_DIR" | wc -l | tr -d ' ')" = 1
MIRROR="$LAKE_GIT_MIRROR_DIR/$(ls "$LAKE_GIT_MIRROR_DIR")"
test_cmd git -C "$MIRROR" rev-parse --verify "refs/lake/keep/$REV1"
test_cmd git -C "$MIRROR" rev-parse --verify "refs/lake/rev/master"

echo "# TEST: the workspace copy borrows the mirror's objects"
ALT=a/.lake/packages/dep/.git/objects/info/alternates
test_exp -f "$ALT"
match_text "$(cd "$MIRROR" && pwd -P)/objects" "$ALT"
test_cmd_out "size-pack: 0" git -C a/.lake/packages/dep count-objects -v
test_exp "$(git -C a/.lake/packages/dep rev-parse HEAD)" = "$REV1"
test_cmd git -C a/.lake/packages/dep diff --exit-code HEAD

echo "# TEST: a second workspace shares the same mirror"
pushd b
test_run update
popd
test_exp "$(ls "$LAKE_GIT_MIRROR_DIR" | wc -l | tr -d ' ')" = 1
test_exp "$(git -C b/.lake/packages/dep rev-parse HEAD)" = "$REV1"

echo "# TEST: a locked revision materializes offline from the mirror"
rm -rf b/.lake
pushd b
test_not_out "fetching" resolve-deps --offline
popd
test_exp "$(git -C b/.lake/packages/dep rev-parse HEAD)" = "$REV1"
test_exp -f b/.lake/packages/dep/Dep.lean

echo "# TEST: LAKE_OFFLINE works like --offline"
rm -rf b/.lake
pushd b
LAKE_OFFLINE=1 test_not_out "fetching" resolve-deps
popd
test_exp -f b/.lake/packages/dep/Dep.lean

echo "# TEST: an offline update uses the last fetched commit of a branch"
pushd dep
echo 'def dep2 := 2' >> Dep.lean
git commit -q -am "second commit"
REV2=$(git rev-parse HEAD)
popd
pushd b
test_out "offline; using commit '$REV1'" update --offline
popd
test_exp "$(git -C b/.lake/packages/dep rev-parse HEAD)" = "$REV1"

echo "# TEST: an online update fetches the new commit into the mirror"
pushd b
test_out "fetching revision 'master'" update
popd
test_exp "$(git -C b/.lake/packages/dep rev-parse HEAD)" = "$REV2"
test_cmd git -C "$MIRROR" rev-parse --verify "refs/lake/keep/$REV2"

echo "# TEST: a revision missing from the mirror fails offline"
mk_ws c no-such-branch
pushd c
test_err "is not available offline" update --offline
popd

echo "# TEST: offline mode refuses Reservoir lookups"
mkdir r
cat > r/lakefile.toml <<TOML
name = "r"
[[require]]
name = "batteries"
scope = "leanprover-community"
TOML
pushd r
test_err "cannot look up the package on Reservoir offline" update --offline
popd

echo "# TEST: a deleted mirror is fetched again"
rm -rf "$LAKE_GIT_MIRROR_DIR"
pushd a
test_out "fetching revision '$REV1'" resolve-deps
popd
test_cmd git -C a/.lake/packages/dep diff --exit-code HEAD
test_exp -d "$MIRROR"

echo "# TEST: LAKE_GIT_MIRROR=0 disables the mirror"
mk_ws d
pushd d
LAKE_GIT_MIRROR=0 test_run update
popd
test_exp ! -f d/.lake/packages/dep/.git/objects/info/alternates
test_exp "$(git -C d/.lake/packages/dep rev-parse HEAD)" = "$REV2"

echo "# TEST: local path dependencies bypass the mirror"
mkdir e
cat > e/lakefile.toml <<TOML
name = "e"
[[require]]
name = "dep"
git = "$ROOT/dep"
rev = "master"
TOML
rm -rf "$LAKE_GIT_MIRROR_DIR"
pushd e
test_run update
popd
test_exp ! -d "$LAKE_GIT_MIRROR_DIR"
test_exp ! -f e/.lake/packages/dep/.git/objects/info/alternates

echo "# TEST: the mirror fetches commits without their history (lake-plus v0.8)"
pushd "$ROOT/dep"
for i in 2 3 4; do echo "def dep := $i" > Dep.lean; git commit -qam "c$i"; done
REVN=$(git rev-parse HEAD)
popd
mk_ws s "$REVN"
pushd s
test_run update
test_exp "$(git -C .lake/packages/dep rev-parse HEAD)" = "$REVN"
test -f "$(ls -d "$LAKE_GIT_MIRROR_DIR"/dep-*.git)/shallow"
# history stops at the fetched commit instead of failing on missing parents
test_exp "$(git -C .lake/packages/dep rev-list HEAD | wc -l | tr -d ' ')" -ge 1
git -C .lake/packages/dep log --oneline > /dev/null
test_run build
popd
