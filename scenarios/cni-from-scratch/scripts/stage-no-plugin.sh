#!/bin/sh
# Lets the drill start only on a cluster that has no network plugin, and takes
# out the one an earlier run of this drill installed.
set -eu

ready=$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -cx True || true)
if [ "$ready" -gt 0 ]; then
  if kubectl -n net-lab get configmap network-brief >/dev/null 2>&1; then
    "$(dirname "$0")/remove-plugin.sh"
  else
    echo "This cluster already has a network plugin, and this drill starts from one that has none." >&2
    echo "Set PROFILE=kind, CNI_PROVIDER=none and AGENTS=2 in .env, then: labctl reset --rebuild" >&2
    echo "A rebuild removes the apps and scenarios of this lab. To keep them, set another CLUSTER_NAME as well and run: labctl start" >&2
    exit 1
  fi
fi
echo "The cluster has no network plugin: its nodes are NotReady and its pods wait."
