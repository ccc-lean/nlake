#!/usr/bin/env bash
# Release lake-plus in one go, from a Mac with the branch `lake-plus` checked out:
#
#   doc/ccc-claude/release.sh v4.37.0-lakeplus.4
#
# 1. checks that HEAD is committed and pushed, and waits for its CI run to pass;
# 2. installs this Lake locally (install.sh) and packs the macOS Lake-only archive;
# 3. tags HEAD and pushes the tag: CI packs Linux (skipping the tests, which already
#    passed for this commit) and creates the GitHub release;
# 4. uploads the macOS archive (about 45 MB) to the release;
# 5. installs the release with install-release.sh under another name and checks it.
#
# Needs `gh` signed in with push access to ccc-lean/lean4.
set -euo pipefail

TAG=${1:?usage: release.sh <tag>, e.g. v4.37.0-lakeplus.4}
GH_REPO=ccc-lean/lean4
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$REPO"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

step() { echo; echo "## $*"; }

# Waits for the run of the lake-plus workflow for `$1` (a branch or tag) at HEAD.
wait_run() {
  local ref=$1 id=
  for _ in $(seq 60); do
    id=$(gh run list -R "$GH_REPO" --workflow lake-plus.yml --branch "$ref" \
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
[ "$(git rev-parse --abbrev-ref HEAD)" = lake-plus ] || { echo "not on branch lake-plus" >&2; exit 1; }
git diff --quiet HEAD -- . || { echo "uncommitted changes" >&2; exit 1; }
git rev-parse -q --verify "refs/tags/$TAG" > /dev/null && { echo "tag $TAG exists" >&2; exit 1; }
git fetch -q origin lake-plus
SHA=$(git rev-parse HEAD)
[ "$SHA" = "$(git rev-parse origin/lake-plus)" ] || { echo "HEAD is not pushed to origin/lake-plus" >&2; exit 1; }

step "waiting for CI of $SHA on lake-plus"
wait_run lake-plus

step "installing and packing the macOS Lake-only archive"
doc/ccc-claude/install.sh > "$WORK/install.log" 2>&1 || { tail -20 "$WORK/install.log"; exit 1; }
doc/ccc-claude/package-lake.sh "$TAG" "$HOME/.local/share/lean4-lakeplus" "$WORK/dist"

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
NAME=lakeplus-release-check DST="$WORK/check" doc/ccc-claude/install-release.sh "$TAG"
elan toolchain uninstall lakeplus-release-check > /dev/null 2>&1 || true

echo; echo "released $TAG: https://github.com/$GH_REPO/releases/tag/$TAG"
