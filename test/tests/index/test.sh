#!/usr/bin/env bash
source ../common.sh

./clean.sh

# Test resolving dependencies from a rupm package index (lake-plus v0.6):
# a requirement with a version but no source and no scope.

mkdir work && cd work
ROOT=$(pwd)
export LAKE_INDEX_URL="file://$ROOT/index"
export LAKE_INDEX_DIR="$ROOT/index-clones"
LEAN_VER=$("$LAKE" --version | sed 's/.*(Lean version \([^)]*\)).*/\1/')
TC="leanprover/lean4:v$LEAN_VER"

# A package `foo` with several tagged versions
mkdir foo && pushd foo
cat > lakefile.toml <<TOML
name = "foo"
[[lean_lib]]
name = "Foo"
TOML
echo 'def fooVersion := "0.0.0"' > Foo.lean
init_git
for v in 1.0.0 1.1.0 1.2.0 1.3.0 2.0.0; do
  echo "def fooVersion := \"$v\"" > Foo.lean
  git add -A; git commit -qm "v$v"; git tag "v$v"
done
popd
REV() { git -C "$ROOT/foo" rev-parse "v$1"; }

# A package `bar` that itself requires `foo` from the index
mkdir bar && pushd bar
cat > lakefile.toml <<TOML
name = "bar"
[[require]]
name = "foo"
version = "^1.0"
[[lean_lib]]
name = "Bar"
TOML
echo 'import Foo
def barFoo := fooVersion' > Bar.lean
init_git; git tag v0.1.0
popd

# The index: 1.2.0 is built for another Lean, 1.3.0 is yanked
mkdir index && pushd index
mkdir packages
echo '{"schemaVersion": 1}' > config.json
ver() { # version toolchain yanked
  echo "{\"version\": \"$1\", \"tag\": \"v$1\", \"rev\": \"$(REV "$1")\", \"toolchain\": \"$2\", \"yanked\": $3}"
}
cat > packages/foo.json <<JSON
{"name": "foo", "repo": "file://$ROOT/foo", "versions": [
  $(ver 1.0.0 "$TC" false),
  $(ver 1.1.0 "$TC" false),
  $(ver 1.2.0 "leanprover/lean4:v4.0.0" false),
  $(ver 1.3.0 "$TC" true),
  $(ver 2.0.0 "$TC" false)
]}
JSON
cat > packages/bar.json <<JSON
{"name": "bar", "repo": "file://$ROOT/bar", "versions": [
  {"version": "0.1.0", "tag": "v0.1.0", "rev": "$(git -C "$ROOT/bar" rev-parse v0.1.0)", "toolchain": "$TC"}
]}
JSON
init_git
popd

mk_app() { # dir lakefile-require-lines
  mkdir "$1"
  printf 'name = "%s"\n%s\n[[lean_lib]]\nname = "App"\n' "$1" "$2" > "$1/lakefile.toml"
  echo 'def app := 1' > "$1/App.lean"
}
locked() { # field of foo's manifest entry
  jq -r ".packages[] | select(.name == \"foo\") | .$1" lake-manifest.json
}

echo "# TEST: the newest version in range built for this Lean, skipping yanked ones"
mk_app a '[[require]]
name = "foo"
version = "^1.0"'
pushd a
test_out "foo: using version 1.1.0" update
test_exp "$(locked version)" = "1.1.0"
test_exp "$(locked rev)" = "$(REV 1.1.0)"
test_exp "$(locked index)" = "$LAKE_INDEX_URL"
test_exp "$(git -C .lake/packages/foo rev-parse HEAD)" = "$(REV 1.1.0)"
test_run build
popd

echo "# TEST: no version built for this Lean in range: newest in range, with a warning"
mk_app b '[[require]]
name = "foo"
version = "^1.2"'
pushd b
test_out "no version matching \`^1.2\` is built for" update
test_exp "$(locked version)" = "1.2.0"
popd

echo "# TEST: no version given: the newest release"
mk_app c '[[require]]
name = "foo"'
pushd c
test_run update
test_exp "$(locked version)" = "2.0.0"
popd

echo "# TEST: nothing in range"
mk_app d '[[require]]
name = "foo"
version = "^3.0"'
pushd d
test_err "no version matching \`^3.0\`" update
popd

echo "# TEST: not in the index"
mk_app e '[[require]]
name = "nosuch"
version = "^1.0"'
pushd e
test_err "package not found in the package index" update
popd

echo "# TEST: a changed range is reported until updated, and update stays in range"
pushd a
sed -i.bak 's/\^1.0/^2.0/' lakefile.toml
test_out "manifest out of date: version range of dependency 'foo' changed" build
test_out "foo: using version 2.0.0" update
test_exp "$(locked version)" = "2.0.0"
popd

echo "# TEST: dependencies of dependencies are resolved from the index too"
mk_app f '[[require]]
name = "bar"
version = "~0.1"'
pushd f
test_run update
test_exp "$(locked version)" = "1.1.0"
test_run build
popd

echo "# TEST: the Lean DSL"
mkdir g && pushd g
cat > lakefile.lean <<'LEAN'
import Lake
open Lake DSL
package g
require foo @ "~1.0"
LEAN
test_run update
test_exp "$(locked version)" = "1.0.0"
popd

echo "# TEST: offline, using the index fetched before"
pushd a
rm -rf .lake lake-manifest.json
test_out "foo: using version 2.0.0" --offline update
popd

echo "# TEST: the commit the index lists is used, not what the tag points to"
pushd index
sed -i.bak "s/$(REV 1.0.0)/$(REV 2.0.0)/" packages/foo.json
rm packages/foo.json.bak
git commit -qam "bad rev"
popd
rm -f "$LAKE_INDEX_DIR"/*/lake-index-fetched # fetch again
pushd g
test_run update
test_exp "$(locked rev)" = "$(REV 2.0.0)"
popd

echo "# TEST: lake add from the index, with and without a range"
mk_app h ''
pushd h
test_out "foo: using version 2.0.0" add foo
match_text 'version = "^2.0.0"' lakefile.toml
test_exp "$(locked version)" = "2.0.0"
test_err "already requires 'foo'" add foo@^1.0
# bar wants foo ^1.0, but the root's foo 2.0.0 is used
test_out "bar: requires foo" add bar@~0.1
match_text 'version = "~0.1"' lakefile.toml
test_run build
popd

echo "# TEST: lake add to a Lean configuration, and with a Git source"
mkdir i && pushd i
printf 'import Lake\nopen Lake DSL\npackage i\n' > lakefile.lean
test_run add foo@~1.0
match_text 'require foo @ "~1.0"' lakefile.lean
test_exp "$(locked version)" = "1.0.0"
test_run add bar --git "file://$ROOT/bar" --rev v0.1.0
match_text "require bar from git \"file://$ROOT/bar\" @ \"v0.1.0\"" lakefile.lean
popd

echo "# TEST: lake outdated"
pushd i
test_out_pat "foo +1\.0\.0 +1\.0\.0 +2\.0\.0" outdated
popd
pushd e
printf 'name = "e"\n[[lean_lib]]\nname = "App"\n' > lakefile.toml
test_out "no dependencies from the package index" outdated
popd

echo "# TEST: lake tree"
pushd h
lake_out tree || true
match_text "├── foo v2.0.0" produced.out
match_text "└── bar v0.1.0" produced.out
match_pat "    └── foo v2\.0\.0 \(wants .*1\.0.*\) \(\*\)" produced.out
popd
