#!/bin/sh
# shellcheck disable=SC2034  # read by the scripts that source this
# Shared by the network-latency-metrics scripts; source it, do not run it.

NS=lat-shop

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# workers prints the names of the worker nodes, one a line.
workers() {
  kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'
}

# is_slow <node> succeeds when the node's link has the delay this drill adds.
is_slow() {
  docker exec "$1" tc qdisc show dev eth0 2>/dev/null </dev/null | grep -q netem
}

# mend_nodes takes the delay off every node and opens them for pods again.
mend_nodes() {
  for node in $(workers); do
    if is_slow "$node"; then docker exec "$node" tc qdisc del dev eth0 root; fi
    kubectl uncordon "$node" >/dev/null
  done
}
