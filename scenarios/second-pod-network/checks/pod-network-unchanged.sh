#!/bin/sh
# The second interface did not take over: the default route and cluster DNS
# still use the pod network.
set -eu
. "$(dirname "$0")/_storage.sh"

for app in store backup; do
  addrs=$(in_pod "$app" ip -4 -o addr show)
  printf '%s\n' "$addrs" | grep -q 'inet 10\.50\.0\.' ||
    fail "the $app pod is not on the storage network yet, so there is nothing to compare." "Attach it first: snippets 1 and 2."
  route=$(in_pod "$app" ip -4 route show default)
  case "$route" in
    *"dev eth0"*) ;;
    *) fail "the $app pod's default route is '${route:-missing}', not through eth0." \
      "Leave gateway and default-route out of the network definition." ;;
  esac
  got=$(in_pod "$app" dig +short +time=2 +tries=2 kubernetes.default.svc.cluster.local)
  [ -n "$got" ] || fail "the $app pod no longer resolves Service names." "Look at its routes: kubectl -n $NS exec deploy/$app -- ip route"
done
echo "OK: both pods still use the pod network for everything else"
