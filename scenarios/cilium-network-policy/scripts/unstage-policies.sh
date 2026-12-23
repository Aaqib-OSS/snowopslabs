#!/bin/sh
# Removes the learner's policies, so nothing blocks the namespaces' teardown.
set -eu
kubectl -n np-shop delete ciliumnetworkpolicies,networkpolicies --all --ignore-not-found 2>/dev/null || true
echo "Removed the network policies in np-shop."
