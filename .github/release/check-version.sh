#!/usr/bin/env bash
# Print the version in Cargo.toml, which flake.nix reads as well. If a tag is given, refuse it
# unless it is that version: vX.Y.Z, or vX.Y.Z-rcN for a release candidate.
# Usage: check-version.sh [TAG]
set -euo pipefail

tag=${1:-}
version=$(sed -n 's/^version = "\(.*\)"$/\1/p' "$(dirname "$0")/../../Cargo.toml")
format='[0-9]+\.[0-9]+\.[0-9]+(-rc[0-9]+)?'

if ! [[ $version =~ ^$format$ ]]; then
  echo "The version in Cargo.toml is not X.Y.Z or X.Y.Z-rcN: '$version'" >&2
  exit 1
fi
if [ -n "$tag" ]; then
  if ! [[ $tag =~ ^v$format$ && ($tag == "v$version" || ${tag%-rc*} == "v$version") ]]; then
    echo "Tag '$tag' does not match version '$version' in Cargo.toml" >&2
    exit 1
  fi
fi
echo "$version"
