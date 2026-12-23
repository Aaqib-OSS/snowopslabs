#!/bin/sh
# The backup client reaches the store from another node, and the store sees
# the client's storage address.
set -eu
. "$(dirname "$0")/_storage.sh"

nodes=$(kubectl -n "$NS" get pods -l 'app in (store, backup)' --field-selector status.phase=Running \
  -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' 2>/dev/null | sort -u | grep -c . || true)
[ "$nodes" -eq 2 ] || fail "store and backup do not run on two nodes, so nothing crosses the storage network." \
  "Look: kubectl -n $NS get pods -o wide"
got=$(in_pod backup sh -c 'nc -w 3 10.50.0.10 9000 </dev/null')
case "$got" in
  "stored for 10.50.0.20") ;;
  "") fail "the backup client gets no answer from the store at 10.50.0.10:9000." \
    "Does the store have its address yet? kubectl -n $NS logs deploy/store --tail=2" ;;
  *) fail "the store answered, but it saw another address: $got." "The backup client's address on the storage network is 10.50.0.20." ;;
esac
echo "OK: the store answers the backup client at 10.50.0.20, from another node"
