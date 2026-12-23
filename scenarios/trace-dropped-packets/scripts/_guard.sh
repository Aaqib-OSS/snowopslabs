#!/bin/sh
# shellcheck disable=SC2034  # read by the scripts that source this
# Shared by the trace-dropped-packets scripts; source it, do not run it.

NS=trace-lab
CHAIN=NODE-GUARD
PORT=7400

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# workers prints "<node> <pod range>" for each node that runs a ledger pod,
# oldest node first.
workers() {
  running=$(kubectl -n "$NS" get pods -l app=ledger --field-selector status.phase=Running \
    -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}')
  kubectl get nodes --sort-by=.metadata.creationTimestamp \
    -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.podCIDR}{"\n"}{end}' |
    while read -r node range; do
      printf '%s\n' "$running" | grep -qx "$node" && echo "$node $range"
    done
  return 0
}
