#!/usr/bin/env bash
# Write package index entries (doc/ccc-claude/index-format.md) for known releases,
# e.g. to seed the index with the packages a Mathlib release uses.
#
#   doc/ccc-claude/seed-index.sh <index checkout> < list
#
# Each input line is `name url rev`: the package name, its Git URL, and a commit.
# The version is taken from a version tag (`vX.Y.Z`) pointing at that commit;
# commits without one are skipped. The toolchain is the commit's `lean-toolchain`.
# Needs `git`, `jq`, and `gh` (to read `lean-toolchain` on GitHub without cloning).
set -euo pipefail
INDEX=${1:?usage: seed-index.sh <index checkout> < list}
mkdir -p "$INDEX/packages"
while read -r name url rev; do
  [ -n "$name" ] || continue
  tag=$(git ls-remote --tags "$url" | awk -v rev="$rev" '$1 == rev {print $2}' \
    | sed 's|refs/tags/||; s|\^{}$||' | grep -E '^v?[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1 || true)
  if [ -z "$tag" ]; then echo "skip $name: no version tag at $rev" >&2; continue; fi
  version=${tag#v}
  slug=$(echo "$url" | sed -E 's|https://github.com/||; s|\.git$||')
  toolchain=$(gh api "repos/$slug/contents/lean-toolchain?ref=$rev" --jq .content | base64 -d | tr -d '[:space:]')
  file="$INDEX/packages/$name.json"
  entry=$(jq -n --arg v "$version" --arg t "$tag" --arg r "$rev" --arg tc "$toolchain" \
    '{version: $v, tag: $t, rev: $r, toolchain: $tc, yanked: false}')
  if [ -f "$file" ]; then
    if jq -e --arg v "$version" '.versions[] | select(.version == $v)' "$file" > /dev/null; then
      echo "skip $name $version: already in the index" >&2; continue
    fi
    jq --argjson e "$entry" '.versions += [$e]' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
  else
    desc=$(gh api "repos/$slug" --jq '.description // ""')
    jq -n --arg n "$name" --arg u "$url" --arg d "$desc" --argjson e "$entry" \
      '{name: $n, repo: $u, description: $d, versions: [$e]}' > "$file"
  fi
  echo "$name $version ($tag at ${rev:0:10}, $toolchain)"
done
