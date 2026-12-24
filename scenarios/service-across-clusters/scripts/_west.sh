#!/bin/sh
# shellcheck disable=SC2034  # read by the scripts that source this
# Shared by the service-across-clusters scripts; source it, do not run it.
#
# The second cluster is a kind cluster of one node next to the lab's, with a
# kubeconfig of its own, so the lab's context and yours stay as they are.

NS=mesh-shop
CLUSTER="${CLUSTER_NAME:-snowops-kind}"
WEST="${CLUSTER}-west"
WEST_KUBECONFIG="${LAB_STATE_DIR:-${SNOWOPS_HOME:-$HOME/.snowops}/state/$CLUSTER}/west.kubeconfig"

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# west runs kubectl against the second cluster.
west() {
  kubectl --kubeconfig "$WEST_KUBECONFIG" "$@"
}

# node_ip <node container> prints its IPv4 address on the kind network.
node_ip() {
  docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1" 2>/dev/null || true
}
