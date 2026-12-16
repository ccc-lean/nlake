#!/usr/bin/env bash
set -euo pipefail

# Ensure this runs from the lake test directory
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

# Build `LAKE` from this directory or use the provided one
LAKE=${LAKE:-$(lake query lake)}

# Give the test its own artifact cache, Git mirrors, and workspace registry, so it
# neither touches the user's nor sees another test's (a cached build would mask a
# real one). Most tests were written for a cache that is read but not written,
# which lake-plus spells `LAKE_ARTIFACT_CACHE=read`; cache tests unset it.
export LAKE_TEST_STATE=$(mktemp -d "${TMPDIR:-/tmp}/lake-plus-test.XXXXXX")
trap 'rm -rf "$LAKE_TEST_STATE"' EXIT
export LAKE_CACHE_DIR="$LAKE_TEST_STATE/cache"
export LAKE_GIT_MIRROR_DIR="$LAKE_TEST_STATE/git"
export LAKE_REGISTRY_DIR="$LAKE_TEST_STATE/workspaces"
export LAKE_ARTIFACT_CACHE=read
# No package index unless a test sets one (the default one is on the network).
export LAKE_INDEX_URL=
export LAKE_INDEX_DIR="$LAKE_TEST_STATE/index"

# Run the test
TEST_DIR="$1"; shift
CMD1="cd \"$TEST_DIR\" && ./test.sh"
CMD2='rc=$?; echo "EXIT: $rc"; exit $rc'
$LAKE env bash -c "$CMD1; $CMD2"
