#!/bin/sh
# checkout gets stock's answer without the slow link: stock runs on another
# node. Taking the delay off the link is not the learner's to do.
set -eu
. "$(dirname "$0")/../scripts/_nodes.sh"

slow=""
for node in $(workers); do
  if is_slow "$node"; then slow=$node; fi
done
[ -n "$slow" ] || fail "no node has a slow link any more, so there is nothing left to work around." \
  "The network team repairs the link. Start the drill again: labctl scenario up network-latency-metrics --force"

took=$(kubectl -n "$NS" exec deploy/checkout -- sh -c \
  'for i in 1 2 3 4 5; do curl -s -m 5 -o /dev/null -w "%{http_code} %{time_total}\n" http://stock:8080/hostname; done' 2>/dev/null </dev/null) || took=""
[ -n "$took" ] || fail "no request could be sent from checkout, so nothing was tested." "Look: kubectl -n $NS get pods"
printf '%s\n' "$took" | awk '$1 != 200 { bad = 1 } END { exit bad }' ||
  fail "stock does not answer every request: $(echo "$took" | tr '\n' ' ')" "Look: kubectl -n $NS get pods -l app=stock"
# The middle one of five, so that one slow request does not decide.
middle=$(printf '%s\n' "$took" | awk '{print $2}' | sort -n | sed -n 3p)
awk -v t="$middle" 'BEGIN { exit !(t < 0.06) }' || fail "stock still takes ${middle}s to answer checkout." \
  "Compare where the pods run with the node behind the slow link: kubectl -n $NS get pods -o wide" \
  "Keep new pods off that node (kubectl cordon), then start stock again so that it lands elsewhere."

nodes=$(kubectl -n "$NS" get pods -l app=stock --field-selector status.phase=Running -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}')
if printf '%s\n' "$nodes" | grep -qx "$slow"; then
  fail "a stock pod still runs on $slow, behind the slow link."
fi
echo "OK: stock answers in ${middle}s, away from $slow"
