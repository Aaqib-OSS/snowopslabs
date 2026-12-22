#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# scripts/mcp-bundle.sh packs the release's archives into one MCP bundle and
# writes the registry entry for it. The archives here hold a stand-in labctl
# that prints which build it is and what it was asked to do.

setup() {
  ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
  DIST="$(mktemp -d "${TMPDIR:-/tmp}/snowops-mcp-bundle.XXXXXX")"
  for target in darwin_amd64 darwin_arm64 linux_amd64 linux_arm64; do
    mkdir "$DIST/$target"
    printf '#!/bin/sh\necho "%s $*"\n' "$target" >"$DIST/$target/labctl"
    chmod +x "$DIST/$target/labctl"
    tar -czf "$DIST/labctl_1.2.3_$target.tar.gz" -C "$DIST/$target" labctl
  done
}

teardown() {
  rm -rf "$DIST"
}

# this_target is the build this computer needs, as the archives name it.
this_target() {
  arch="$(uname -m)"
  case "$arch" in
    x86_64) arch=amd64 ;;
    aarch64) arch=arm64 ;;
  esac
  echo "$(uname -s | tr '[:upper:]' '[:lower:]')_$arch"
}

@test "the bundle starts the labctl built for this computer" {
  run "$ROOT/scripts/mcp-bundle.sh" 1.2.3 "$DIST"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  unzip -q "$DIST/snowops-labs.mcpb" -d "$DIST/installed"

  # Run it as an assistant does: the manifest's command, with the extension's
  # folder filled in.
  manifest="$DIST/installed/manifest.json"
  [ "$(jq -r .version "$manifest")" = 1.2.3 ]
  [ -f "$DIST/installed/$(jq -r .icon "$manifest")" ]
  [ -f "$DIST/installed/$(jq -r .server.entry_point "$manifest")" ]
  command="$(jq -r .server.mcp_config.command "$manifest")"
  script="$(jq -r '.server.mcp_config.args[0]' "$manifest" | sed "s|\${__dirname}|$DIST/installed|")"
  [ "$(jq -r '.server.mcp_config.args[1]' "$manifest")" = mcp ]
  chmod -x "$DIST"/installed/server/* # an installer may drop the executable bit
  run "$command" "$script" mcp
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "$(this_target) mcp" ] || { echo "$output"; false; }
}

@test "the registry entry points at the release's bundle by its checksum" {
  "$ROOT/scripts/mcp-bundle.sh" 1.2.3 "$DIST"
  entry="$DIST/server.json"
  [ "$(jq -r .version "$entry")" = 1.2.3 ]
  [ "$(jq -r '.packages[0].identifier' "$entry")" = \
    "https://github.com/snowops-oss/snowopslabs/releases/download/v1.2.3/snowops-labs.mcpb" ]
  [ "$(jq -r '.packages[0].fileSha256' "$entry")" = \
    "$(openssl dgst -sha256 -r "$DIST/snowops-labs.mcpb" | cut -d' ' -f1)" ]
  # The registry refuses a longer description.
  [ "$(jq -r '.description | length' "$entry")" -le 100 ]
}

@test "the manifest lists the tools the server has" {
  listed="$(jq -r '.tools[].name' "$ROOT/packaging/mcp/manifest.json" | sort)"
  served="$(sed -n 's/^[[:space:]]*Name:[[:space:]]*"\([a-z]*_[a-z]*\)",$/\1/p' "$ROOT/src/internal/mcpserver/server.go" | sort)"
  [ "$listed" = "$served" ] || { echo "manifest: $listed"; echo "server: $served"; false; }
}

@test "a missing archive stops the bundle" {
  rm "$DIST/labctl_1.2.3_linux_arm64.tar.gz"
  run "$ROOT/scripts/mcp-bundle.sh" 1.2.3 "$DIST"
  [ "$status" -eq 1 ]
  [[ "$output" == *"labctl_1.2.3_linux_arm64.tar.gz is missing"* ]] || { echo "$output"; false; }
  [ ! -e "$DIST/snowops-labs.mcpb" ]
}

@test "a computer with no build is told where the lab runs" {
  "$ROOT/scripts/mcp-bundle.sh" 1.2.3 "$DIST"
  unzip -q "$DIST/snowops-labs.mcpb" -d "$DIST/installed"
  rm "$DIST"/installed/server/labctl_*
  run sh "$DIST/installed/server/labctl.sh" mcp
  [ "$status" -eq 1 ]
  [[ "$output" == *"It runs on macOS and Linux"* ]] || { echo "$output"; false; }
}

@test "the Cursor plugin starts the server the docs describe" {
  plugin="$ROOT/packaging/cursor"
  [ "$(jq -r .name "$plugin/.cursor-plugin/plugin.json")" = snowops-labs ]
  [ "$(jq -c '.mcpServers["snowops-labs"]' "$plugin/mcp.json")" = '{"command":"labctl","args":["mcp"]}' ]
}
