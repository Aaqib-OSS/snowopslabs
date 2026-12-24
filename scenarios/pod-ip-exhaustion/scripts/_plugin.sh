#!/bin/sh
# shellcheck disable=SC2034  # read by the scripts that source this
# Shared by the pod-ip-exhaustion scripts; source it, do not run it.

NS=ip-lab
NEW_RANGE=10.61

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# remove_plugin takes the cluster back to no network plugin. The drill that
# installs one from nothing owns that script.
remove_plugin() {
  "$(dirname "$0")/../../cni-from-scratch/scripts/remove-plugin.sh"
}

# blocks prints "<node> <block>" for every node, "<node>" when it has none.
blocks() {
  kubectl get ciliumnodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.ipam.podCIDRs[*]}{"\n"}{end}' 2>/dev/null || true
}
