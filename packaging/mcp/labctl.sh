#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Starts the labctl in this extension that was built for this computer.
set -eu

dir=$(
  unset CDPATH
  cd -- "$(dirname -- "$0")" && pwd
)
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in
  x86_64 | amd64) arch=amd64 ;;
  arm64 | aarch64) arch=arm64 ;;
  *) arch=$(uname -m) ;;
esac
bin="$dir/labctl_${os}_${arch}"
if [ ! -f "$bin" ]; then
  echo "SnowOps Labs has no build for $os on $arch. It runs on macOS and Linux, and in Ubuntu on WSL2." >&2
  exit 1
fi
# An unpacked extension can lose the executable bit.
[ -x "$bin" ] || chmod +x "$bin"
exec "$bin" "$@"
