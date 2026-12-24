#!/bin/sh
# The firewall still does its job: an address that is not a pod's cannot open
# a connection to the ledger's port on another node.
set -eu
. "$(dirname "$0")/../scripts/_guard.sh"

list=$(workers)
bad=""
for target in $(printf '%s\n' "$list" | cut -d' ' -f1); do
  ip=$(kubectl -n "$NS" get pods -l app=ledger --field-selector "spec.nodeName=$target,status.phase=Running" -o jsonpath='{.items[0].status.podIP}')
  from=$(printf '%s\n' "$list" | cut -d' ' -f1 | grep -vx "$target" | head -1)
  [ -n "$from" ] || fail "ledger runs on one node only, so there is no other node to ask from."
  if docker exec "$from" curl -s -m 3 -o /dev/null "http://$ip:$PORT/hostname"; then
    bad="$bad $target"
  fi
done
[ -z "$bad" ] || fail "port $PORT on these nodes now accepts connections from outside the pod network:$bad" \
  "The security team's rule is right, its list of pod ranges is not. Keep the agent and correct the list."
echo "OK: node addresses are still refused on port $PORT"
