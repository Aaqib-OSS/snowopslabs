#!/bin/sh
# Stops on a cluster whose network plugin allows no other beside it. The
# matching uninstall script cleans the nodes once Multus is gone.
set -eu

if kubectl -n kube-system get daemonset cilium >/dev/null 2>&1; then
  echo "This cluster runs Cilium, which removes any other network configuration from its nodes." >&2
  echo "Run this drill on kind's own network: unset CNI_PROVIDER in .env, then: labctl reset --rebuild" >&2
  exit 1
fi
echo "The cluster's network plugin accepts Multus beside it."
