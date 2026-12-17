#!/usr/bin/env bash
# Release nlake in one go, from a Mac with the branch `main` checked out:
#
#   scripts/release.sh v0.15.0
#
# 1. checks that HEAD is committed and pushed, and waits for its CI run to pass;
# 2. installs this Lake locally (install.sh) and packs the macOS Lake-only archive;
# 3. tags HEAD and pushes the tag: CI packs Linux (skipping the tests, which already
#    passed for this commit) and creates the GitHub release;
# 4. uploads the macOS archive (about 45 MB) to the release;
# 5. installs the release with install-release.sh under another name and checks it.
#
# Needs `gh` signed in with push access to ccc-lean/nlake.
set -euo pipefail

TAG=${1:?usage: release.sh <tag>, e.g. v0.15.0}
GH_REPO=ccc-lean/nlake
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

step() { echo; echo "## $*"; }

# Waits for the run of the CI workflow for `$1` (a branch or tag) at HEAD.
wait_run() {
  local ref=$1 id=
  for _ in $(seq 60); do
    id=$(gh run list -R "$GH_REPO" --workflow ci.yml --branch "$ref" \
           --commit "$SHA" --json databaseId -q '.[0].databaseId' 2>/dev/null || true)
    [ -n "$id" ] && break
    sleep 10
  done
  [ -n "$id" ] || { echo "no CI run for $ref at $SHA" >&2; exit 1; }
  echo "CI run: https://github.com/$GH_REPO/actions/runs/$id"
  gh run watch "$id" -R "$GH_REPO" --exit-status --interval 30 > /dev/null \
    || { echo "CI run failed: https://github.com/$GH_REPO/actions/runs/$id" >&2; exit 1; }
}

step "checking the branch"
[ "$(git rev-parse --abbrev-ref HEAD)" = main ] || { echo "not on branch main" >&2; exit 1; }
git diff --quiet HEAD -- . || { echo "uncommitted changes" >&2; exit 1; }
git rev-parse -q --verify "refs/tags/$TAG" > /dev/null && { echo "tag $TAG exists" >&2; exit 1; }
git fetch -q origin main
SHA=$(git rev-parse HEAD)
[ "$SHA" = "$(git rev-parse origin/main)" ] || { echo "HEAD is not pushed to origin/main" >&2; exit 1; }

step "waiting for CI of $SHA on main"
wait_run main

step "installing and packing the macOS Lake-only archive"
scripts/install.sh > "$WORK/install.log" 2>&1 || { tail -20 "$WORK/install.log"; exit 1; }
scripts/package-lake.sh "$TAG" "$HOME/.local/share/nlake" "$WORK/dist"

step "tagging $TAG"
git tag "$TAG"
git push -q origin "$TAG"
wait_run "$TAG"

step "uploading the macOS archive"
for try in 1 2 3 4 5; do
  gh release upload "$TAG" "$WORK"/dist/*.tar.gz -R "$GH_REPO" --clobber && break
  [ "$try" = 5 ] && { echo "upload failed" >&2; exit 1; }
  echo "retrying ($try)"; sleep 15
done
gh release view "$TAG" -R "$GH_REPO" --json assets -q '.assets[] | "  \(.name)  \(.size)"'

step "checking the release installs"
NAME=nlake-release-check DST="$WORK/check" scripts/install-release.sh "$TAG"
elan toolchain uninstall nlake-release-check > /dev/null 2>&1 || true

echo; echo "released $TAG: https://github.com/$GH_REPO/releases/tag/$TAG"
