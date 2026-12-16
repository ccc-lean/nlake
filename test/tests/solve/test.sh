#!/usr/bin/env bash
source ../common.sh

./clean.sh

# Test version solving over the package index (lake-plus v0.10): Lake picks versions
# of all index packages together, backtracking from the newest when a later
# requirement rules a choice out, and explains requirements that cannot all hold.

mkdir work && cd work
ROOT=$(pwd)
export LAKE_INDEX_URL="file://$ROOT/index"
export LAKE_INDEX_DIR="$ROOT/index-clones"
LEAN_VER=$("$LAKE" --version | sed 's/.*(Lean version \([^)]*\)).*/\1/')
TC="leanprover/lean4:v$LEAN_VER"

# q 1.0.0 and 2.0.0
mkdir q && pushd q
printf 'name = "q"\n[[lean_lib]]\nname = "Q"\n' > lakefile.toml
echo 'def q := 1' > Q.lean
init_git; git tag v1.0.0
echo 'def q := 2' > Q.lean
git add -A; git commit -qm v2; git tag v2.0.0
popd
# p 1.0.0 requires q ^1.0; p 2.0.0 requires q ^2.0
mkdir p && pushd p
printf 'name = "p"\n[[require]]\nname = "q"\nversion = "^1.0"\n[[lean_lib]]\nname = "P"\n' > lakefile.toml
echo 'def p := 1' > P.lean
init_git; git tag v1.0.0
printf 'name = "p"\n[[require]]\nname = "q"\nversion = "^2.0"\n[[lean_lib]]\nname = "P"\n' > lakefile.toml
git add -A; git commit -qm v2; git tag v2.0.0
popd

mkdir index && pushd index
mkdir packages
echo '{"schemaVersion": 1}' > config.json
ver() { # pkg version deps
  echo "{\"version\": \"$2\", \"tag\": \"v$2\", \"rev\": \"$(git -C "$ROOT/$1" rev-parse "v$2")\", \"toolchain\": \"$TC\", \"deps\": $3}"
}
cat > packages/q.json <<JSON
{"name": "q", "repo": "file://$ROOT/q", "versions": [$(ver q 1.0.0 '[]'), $(ver q 2.0.0 '[]')]}
JSON
cat > packages/p.json <<JSON
{"name": "p", "repo": "file://$ROOT/p", "versions": [
  $(ver p 1.0.0 '[{"name": "q", "version": "^1.0"}]'),
  $(ver p 2.0.0 '[{"name": "q", "version": "^2.0"}]')
]}
JSON
init_git
popd

mk_app() { # dir require-lines
  mkdir "$1"
  printf 'name = "%s"\n%s\n' "$1" "$2" > "$1/lakefile.toml"
}
locked() { # package
  jq -r ".packages[] | select(.name == \"$1\") | .version" lake-manifest.json
}

echo "# TEST: backtracks from the newest version when a requirement rules it out"
mk_app a '[[require]]
name = "p"
[[require]]
name = "q"
version = "^1.0"'
pushd a
test_out "p: using version 1.0.0" update --keep-toolchain
no_match_text "but version" produced.out
test_exp "$(locked p)" = 1.0.0
test_exp "$(locked q)" = 1.0.0
popd

echo "# TEST: the newest versions when nothing rules them out"
mk_app b '[[require]]
name = "p"'
pushd b
test_run update --keep-toolchain
test_exp "$(locked p)" = 2.0.0
test_exp "$(locked q)" = 2.0.0
popd

echo "# TEST: requirements that cannot all hold are explained"
mk_app c '[[require]]
name = "p"
version = "^2.0"
[[require]]
name = "q"
version = "^1.0"'
pushd c
test_err "no versions of the required packages fit together; for 'q':" update --keep-toolchain
match_text "c requires q \`^1.0\`" produced.out
match_text "p 2.0.0 requires q \`^2.0\`" produced.out
match_text "versions of q in the index: 1.0.0, 2.0.0" produced.out
test ! -f lake-manifest.json
popd

echo "# TEST: a partial update keeps the other locked versions"
pushd a
# a newer p 1.1.0 (still q ^1.0) appears in the index
pushd "$ROOT/p"
printf 'name = "p"\n[[require]]\nname = "q"\nversion = "^1.0"\n[[lean_lib]]\nname = "P"\n' > lakefile.toml
git add -A; git commit -qm v1.1; git tag v1.1.0
popd
pushd "$ROOT/index"
jq --argjson v "$(ver p 1.1.0 '[{"name": "q", "version": "^1.0"}]')" '.versions += [$v]' packages/p.json > p.tmp && mv p.tmp packages/p.json
git add -A; git commit -qm "p 1.1.0"
popd
test_run update p --keep-toolchain
test_exp "$(locked p)" = 1.1.0
test_exp "$(locked q)" = 1.0.0
popd
