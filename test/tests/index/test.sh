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

echo "# TEST: lake remove (TOML and Lean)"
pushd h
test_run remove bar
no_match_text 'name = "bar"' lakefile.toml
match_text 'name = "foo"' lakefile.toml
test_exp "$(jq -r '[.packages[].name] | join(",")' lake-manifest.json)" = "foo"
test_err "has no \`require\` of 'bar'" remove bar
popd
pushd i
test_run rm bar
no_match_text 'require bar' lakefile.lean
match_text 'require foo' lakefile.lean
popd

echo "# TEST: lake publish checks the release and writes the index entry"
# a package `baz` with a remote to publish from
git init -q --bare baz-remote.git
mkdir baz && pushd baz
printf 'name = "baz"\nversion = "0.2.0"\ndescription = "a test package"\n[[require]]\nname = "foo"\nversion = "^1.0"\n[[lean_lib]]\nname = "Baz"\n' > lakefile.toml
echo 'def baz := 1' > Baz.lean
echo "$TC" > lean-toolchain
init_git
git remote add origin "$ROOT/baz-remote.git"
git push -q origin master
test_err "no version tag at HEAD" publish
git tag v0.1.0
test_err "the package version is 0.2.0, but the tag says 0.1.0" publish
git tag -d v0.1.0 > /dev/null
git tag v0.2.0
test_err "is not on the remote" publish
git push -q origin v0.2.0
echo dirty >> Baz.lean
test_err "uncommitted changes" publish
git checkout -q Baz.lean
test_out "\"rev\": \"$(git rev-parse HEAD)\"" publish
match_text '"version": "^1.0"' produced.out
match_text "\"toolchain\": \"$TC\"" produced.out
# into a checkout of the index
git clone -q "$ROOT/index" "$ROOT/index-checkout"
test_run publish --index "$ROOT/index-checkout"
test_exp "$(jq -r '.versions[0].version' "$ROOT/index-checkout/packages/baz.json")" = "0.2.0"
test_exp "$(jq -r '.repo' "$ROOT/index-checkout/packages/baz.json")" = "$ROOT/baz-remote"
test_err "already in the index" publish --index "$ROOT/index-checkout"
popd
# the published entry resolves
pushd "$ROOT/index-checkout"
git add -A; git commit -qm "publish baz 0.2.0"
popd
mk_app j '[[require]]
name = "baz"
version = "^0.2"'
pushd j
LAKE_INDEX_URL="file://$ROOT/index-checkout" test_out "baz: using version 0.2.0" update --keep-toolchain
popd

echo "# TEST: prebuilt builds from the index (lake pack + lake publish --build)"
pushd baz
test_run build Baz
test_run pack
cp .lake/baz-*.tar.gz "$ROOT/baz-build.tar.gz"
rm -rf .lake
test_err "already in the index" publish --index "$ROOT/index-checkout"
test_run publish --index "$ROOT/index-checkout" --build "file://$ROOT/baz-build.tar.gz"
test_exp "$(jq -r '.versions[0].builds[0].url' "$ROOT/index-checkout/packages/baz.json")" = "file://$ROOT/baz-build.tar.gz"
test_err "already lists a build" publish --index "$ROOT/index-checkout" --build "file://$ROOT/other.tar.gz"
popd
# index files are written one entry per line with two-space indentation
test_exp "$(sed -n 2p "$ROOT/index-checkout/packages/baz.json")" = '  "description": "a test package",'
# a build may be added to a version the index lists at this commit even if the
# package configuration's version differs (the index was seeded from the tags)
git init -q --bare qux-remote.git
mkdir qux && pushd qux
printf 'name = "qux"\nversion = "0.1.0"\n[[lean_lib]]\nname = "Qux"\n' > lakefile.toml
echo 'def qux := 1' > Qux.lean
echo "$TC" > lean-toolchain
init_git
git remote add origin "$ROOT/qux-remote.git"
git tag v4.0.0
git push -q origin master v4.0.0
test_err "the package version is 0.1.0, but the tag says 4.0.0" publish --index "$ROOT/index-checkout"
cat > "$ROOT/index-checkout/packages/qux.json" <<JSON
{"name": "qux", "repo": "$ROOT/qux-remote",
 "versions": [{"version": "4.0.0", "tag": "v4.0.0", "rev": "$(git rev-parse HEAD)", "toolchain": "$TC"}]}
JSON
test_out "with a build" publish --index "$ROOT/index-checkout" --build "file://$ROOT/qux-build.tar.gz"
test_exp "$(jq -r '.versions[0].builds[0].url' "$ROOT/index-checkout/packages/qux.json")" = "file://$ROOT/qux-build.tar.gz"
popd
pushd "$ROOT/index-checkout"
git add -A; git commit -qm "baz 0.2.0: prebuilt build"
popd
mk_app k '[[require]]
name = "baz"
version = "^0.2"
[[lean_lib]]
name = "K"'
pushd k
echo 'import Baz
#eval baz' > K.lean
LAKE_INDEX_URL="file://$ROOT/index-checkout" test_run update --keep-toolchain
test_exp "$(jq -r '.packages[0].buildUrl' lake-manifest.json)" = "file://$ROOT/baz-build.tar.gz"
test_out "Built K" build K
no_match_text "Built Baz" produced.out
test -f .lake/packages/baz/.lake/build/lib/lean/Baz.olean
popd

echo "# TEST: a Git dependency at the commit of an index version uses its prebuilt build"
mk_app m "[[require]]
name = \"baz\"
git = \"$ROOT/baz-remote.git\"
rev = \"v0.2.0\"
[[lean_lib]]
name = \"M\""
pushd m
echo 'import Baz
#eval baz' > M.lean
LAKE_INDEX_URL="file://$ROOT/index-checkout" test_run update --keep-toolchain
test_exp "$(jq -r '.packages[] | select(.name == "baz") | .buildUrl' lake-manifest.json)" = "file://$ROOT/baz-build.tar.gz"
test_out "Built M" build M
no_match_text "Built Baz" produced.out
popd

echo "# TEST: so does one pinned in a dependency's manifest (like Batteries for Aesop)"
git init -q --bare hub-remote.git
mkdir hub && pushd hub
printf 'name = "hub"\n[[require]]\nname = "baz"\ngit = "%s"\nrev = "v0.2.0"\n[[lean_lib]]\nname = "Hub"\n' "$ROOT/baz-remote.git" > lakefile.toml
echo 'import Baz
def hub := baz' > Hub.lean
echo "$TC" > lean-toolchain
test_run update --keep-toolchain # index disabled: the manifest pins baz without a build
test_exp "$(jq -r '.packages[] | select(.name == "baz") | .buildUrl // "none"' lake-manifest.json)" = none
init_git
git remote add origin "$ROOT/hub-remote.git"
git push -q origin master
popd
mk_app n "[[require]]
name = \"hub\"
git = \"$ROOT/hub-remote.git\"
rev = \"master\"
[[lean_lib]]
name = \"N\""
pushd n
echo 'import Hub
#eval hub' > N.lean
LAKE_INDEX_URL="file://$ROOT/index-checkout" test_run update --keep-toolchain
test_exp "$(jq -r '.packages[] | select(.name == "baz") | .buildUrl' lake-manifest.json)" = "file://$ROOT/baz-build.tar.gz"
test_out "Built N" build N
no_match_text "Built Baz" produced.out
popd
