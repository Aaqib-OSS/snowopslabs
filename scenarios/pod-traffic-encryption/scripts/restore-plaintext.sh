#!/bin/sh
# Puts Cilium back to the platform's settings, without encryption, when an
# earlier run left it on. Does nothing otherwise.
set -eu

if helm get values cilium -n kube-system -o json 2>/dev/null | grep -q '"encryption"'; then
  bash "$PROJECT_ROOT/platform/network/cilium/install.sh"
  echo "Cilium is back to the platform's settings: traffic between nodes is not encrypted."
else
  echo "Traffic between nodes is not encrypted."
fi
