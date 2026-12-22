#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Installs Go and Node into ~/.local, for a codespace on main: it builds labctl
# from source. A release checkout needs neither, so they are not part of the
# container, where they would add over a minute to every first start.
set -eu

LAB_DIR="$(cd "$(dirname "$0")/.." && pwd)"
case "$(uname -m)" in
  x86_64) goarch=amd64 nodearch=x64 ;;
  aarch64 | arm64) goarch=arm64 nodearch=arm64 ;;
  *)
    echo "toolchain.sh: no Go and Node builds for $(uname -m)" >&2
    exit 1
    ;;
esac
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$HOME/.local/bin"

if ! command -v go >/dev/null 2>&1; then
  file="$(sed -n 's/^toolchain //p' "$LAB_DIR/src/go.mod").linux-$goarch.tar.gz"
  echo "==> Installing Go (${file%.linux*})"
  curl -fsSL "https://dl.google.com/go/$file" -o "$tmp/$file"
  printf '%s  %s\n' "$(curl -fsSL "https://dl.google.com/go/$file.sha256")" "$tmp/$file" | sha256sum -c - >/dev/null
  tar -C "$HOME/.local" -xzf "$tmp/$file"
  ln -sf "$HOME/.local/go/bin/go" "$HOME/.local/go/bin/gofmt" "$HOME/.local/bin/"
fi

if ! command -v node >/dev/null 2>&1; then
  base=https://nodejs.org/dist/latest-v22.x
  line="$(curl -fsSL "$base/SHASUMS256.txt" | grep "linux-$nodearch.tar.xz\$")"
  file="${line##* }"
  echo "==> Installing Node (${file%-linux*})"
  curl -fsSL "$base/$file" -o "$tmp/$file"
  (cd "$tmp" && printf '%s\n' "$line" | sha256sum -c - >/dev/null)
  mkdir -p "$HOME/.local/node"
  tar -C "$HOME/.local/node" --strip-components=1 -xJf "$tmp/$file"
  ln -sf "$HOME/.local/node/bin/node" "$HOME/.local/node/bin/npm" "$HOME/.local/node/bin/npx" "$HOME/.local/bin/"
fi
