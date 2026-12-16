#!/usr/bin/env bash
source ../common.sh

./clean.sh

# Test that a failed `lake update` rolls back the manifest, toolchain, and
# dependencies, and that concurrent updates are serialized by a lock.

echo "# SETUP"
mkdir work && cd work
ROOT=$(pwd)
export LAKE_GIT_MIRROR_DIR="$ROOT/mirror"

mk_dep() {
  mkdir "$1"
  pushd "$1"
  printf 'name = "%s"\n[[lean_lib]]\nname = "%s"\n' "$1" "$2" > lakefile.toml
  echo "def x := 1" > "$2.lean"
  init_git
  popd
}
mk_dep dep Dep
mk_dep other Other
REV1=$(git -C dep rev-parse HEAD)

mkdir ws
cat > ws/lakefile.toml <<TOML
name = "ws"
[[require]]
name = "dep"
git = "file://$ROOT/dep"
rev = "master"
TOML

echo "# TEST: a successful update"
pushd ws
test_run update
cp lake-manifest.json ../manifest.before
popd
test_exp "$(git -C ws/.lake/packages/dep rev-parse HEAD)" = "$REV1"

echo "# TEST: a failed update restores the previous state"
pushd dep
echo "def y := 2" >> Dep.lean
git commit -q -am "second commit"
REV2=$(git rev-parse HEAD)
popd
# Requires are updated in reverse order: `dep` and `other` are materialized
# (and `dep` moves to REV2) before `bad` fails.
cat > ws/lakefile.toml <<TOML
name = "ws"
[[require]]
name = "bad"
git = "file://$ROOT/no-such-repo"
rev = "master"
[[require]]
name = "other"
git = "file://$ROOT/other"
rev = "master"
[[require]]
name = "dep"
git = "file://$ROOT/dep"
rev = "master"
TOML
pushd ws
test_err "update failed; restoring" update
match_text "rollback: removing" produced.out
test_cmd cmp lake-manifest.json ../manifest.before
popd
test_exp "$(git -C ws/.lake/packages/dep rev-parse HEAD)" = "$REV1"
test_exp ! -e ws/.lake/packages/other
test_exp ! -e ws/.lake/packages/bad
test_exp -z "$(find ws -name '*.tmp')"
test_exp ! -e ws/.lake/update.lock

echo "# TEST: the update succeeds once the bad requirement is gone"
cat > ws/lakefile.toml <<TOML
name = "ws"
[[require]]
name = "other"
git = "file://$ROOT/other"
rev = "master"
[[require]]
name = "dep"
git = "file://$ROOT/dep"
rev = "master"
TOML
pushd ws
test_run update
popd
test_exp "$(git -C ws/.lake/packages/dep rev-parse HEAD)" = "$REV2"
test_exp -d ws/.lake/packages/other

echo "# TEST: a concurrent update waits for the lock"
echo 99999 > ws/.lake/update.lock
pushd ws
lake_out update --keep-toolchain &
PID=$!
sleep 3
match_text 'waiting for prior `lake update` invocation' produced.out
rm .lake/update.lock
wait $PID
popd
test_exp ! -e ws/.lake/update.lock
