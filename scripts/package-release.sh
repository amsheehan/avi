#!/bin/sh
# Run from the repository root. Package the committed runtime at HEAD.
set -eu

tag=${1:-}
case "$tag" in
  *[!a-zA-Z0-9.-]*) printf 'Invalid release tag: %s\n' "$tag" >&2; exit 1 ;;
  v[0-9]*) ;;
  *) printf 'Usage: sh scripts/package-release.sh <release-tag>\n' >&2; exit 1 ;;
esac

mkdir -p dist
archive=avi-$tag.tar.gz
git archive --format=tar.gz --prefix="avi-$tag/" -o "dist/$archive" HEAD \
  avi init.lua lua scripts assets cloud-bin
git show HEAD:install.sh > dist/install.sh
cd dist
shasum -a 256 "$archive" > "$archive.sha256"
