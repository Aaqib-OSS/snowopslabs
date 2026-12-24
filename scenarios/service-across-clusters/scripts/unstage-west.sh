#!/bin/sh
# Deletes the west cluster and takes the connection to it out of Cilium.
set -eu
. "$(dirname "$0")/_west.sh"

if kind get clusters 2>/dev/null | grep -qx "$WEST"; then
  kind delete cluster --name "$WEST" --kubeconfig "$WEST_KUBECONFIG"
fi
rm -f "$WEST_KUBECONFIG"
if helm get values cilium -n kube-system -o json 2>/dev/null | grep -q '"clustermesh"'; then
  bash "$PROJECT_ROOT/platform/network/cilium/install.sh" >/dev/null
fi
echo "Removed the west cluster and the connection to it."
