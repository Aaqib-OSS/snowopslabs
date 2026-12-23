#!/bin/sh
# web calls stock by its ordinary name and the west cluster's pod answers.
set -eu
. "$(dirname "$0")/../scripts/_west.sh"

local_pods=$(kubectl -n "$NS" get pods -l app=stock -o name)
[ -z "$local_pods" ] || fail "stock runs in your cluster now, so an answer says nothing about the other one." \
  "Remove it again: its pods are the west team's."
pod=$(west -n "$NS" get pods -l app=stock -o jsonpath='{.items[0].metadata.name}' 2>/dev/null) || pod=""
[ -n "$pod" ] || fail "the west cluster does not answer, or runs no stock pod." \
  "Start the drill again: labctl scenario up service-across-clusters --force"
got=$(kubectl -n "$NS" exec deploy/web -- curl -s -m 5 http://stock/hostname 2>/dev/null) || got=""
[ "$got" = "$pod" ] || fail "web got '${got:-no answer}' from http://stock/, not the west pod $pod." \
  "A Service is shared only when both clusters mark it: kubectl -n $NS annotate service stock service.cilium.io/global=true"
echo "OK: http://stock/ is answered by $pod in the west cluster"
