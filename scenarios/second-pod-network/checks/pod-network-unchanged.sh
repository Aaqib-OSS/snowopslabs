#!/bin/sh
# The second interface did not take over: outside traffic and cluster DNS still
# use the pod network.
set -eu
. "$(dirname "$0")/_storage.sh"

for app in store backup; do
  addrs=$(in_pod "$app" ip -4 -o addr show)
  printf '%s\n' "$addrs" | grep -q 'inet 10\.50\.0\.' ||
    fail "the $app pod is not on the storage network yet, so there is nothing to compare." "Attach it first: snippets 1 and 2."
  # One address in each half of the internet, and the cluster's DNS server:
  # two half routes take over without touching the default one.
  dns=$(in_pod "$app" cat /etc/resolv.conf | awk '$1 == "nameserver" { print $2; exit }')
  for to in 1.1.1.1 198.51.100.1 ${dns:-}; do
    route=$(in_pod "$app" ip -4 route get "$to" | head -n 1)
    case "$route" in
      *" dev eth0 "*) ;;
      *) fail "the $app pod's traffic to $to does not leave through eth0: '${route:-no route}'." \
        "Leave routes, gateway and default-route out of the network definition." ;;
    esac
  done
  # dig prints its own errors as answers that start with a semicolon.
  got=$(in_pod "$app" dig +short +time=2 +tries=2 kubernetes.default.svc.cluster.local | grep -v '^;' || true)
  [ -n "$got" ] || fail "the $app pod no longer resolves Service names." "Look at its routes: kubectl -n $NS exec deploy/$app -- ip route"
done
echo "OK: both pods still use the pod network for everything else"
