#!/bin/sh
# Removes the provider and takes its names out of the cluster's DNS.
set -eu
. "$(dirname "$0")/_provider.sh"

docker rm -f "$PROVIDER" >/dev/null 2>&1 || true
corefile=$(kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}')
case "$corefile" in
  *"# egress-by-domain-name: start"*) printf '%s\n' "$corefile" | without_zone | write_corefile ;;
esac
echo "Removed the provider, and its names from the cluster's DNS."
