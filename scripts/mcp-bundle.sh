#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Packs `labctl mcp` as one MCP bundle for every supported computer, and writes
# the MCP Registry entry that points at it.
#
# Usage: scripts/mcp-bundle.sh <version> <directory>
#   <directory> holds goreleaser's labctl_<version>_<os>_<arch>.tar.gz archives.
#   Writes snowops-labs.mcpb and server.json into it.
set -eu

if [ $# -ne 2 ]; then
  echo "usage: scripts/mcp-bundle.sh <version> <directory>" >&2
  exit 2
fi
version=$1
root=$(
  unset CDPATH
  cd -- "$(dirname -- "$0")/.." && pwd
)
out=$(cd -- "$2" && pwd)
src="$root/packaging/mcp"
bundle="$out/snowops-labs.mcpb"

work=$(mktemp -d "${TMPDIR:-/tmp}/snowops-mcpb.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bundle/server" "$work/archive"

for target in darwin_amd64 darwin_arm64 linux_amd64 linux_arm64; do
  archive="$out/labctl_${version}_${target}.tar.gz"
  if [ ! -f "$archive" ]; then
    echo "$archive is missing: run goreleaser first" >&2
    exit 1
  fi
  tar -xzf "$archive" -C "$work/archive" labctl
  mv "$work/archive/labctl" "$work/bundle/server/labctl_$target"
done
cp "$src/labctl.sh" "$work/bundle/server/labctl.sh"
cp "$root/docs/assets/brand/mark.png" "$work/bundle/icon.png"
cp "$root/LICENSE" "$root/NOTICE" "$work/bundle/"
jq --arg v "$version" '.version = $v' "$src/manifest.json" >"$work/bundle/manifest.json"

rm -f "$bundle"
(cd "$work/bundle" && zip -q -r -X "$bundle" .)

sha=$(openssl dgst -sha256 -r "$bundle" | cut -d' ' -f1)
url="https://github.com/snowops-oss/snowopslabs/releases/download/v$version/snowops-labs.mcpb"
jq --arg v "$version" --arg url "$url" --arg sha "$sha" \
  '.version = $v | .packages[0].identifier = $url | .packages[0].fileSha256 = $sha' \
  "$src/server.json" >"$out/server.json"
echo "Wrote $bundle and $out/server.json"
