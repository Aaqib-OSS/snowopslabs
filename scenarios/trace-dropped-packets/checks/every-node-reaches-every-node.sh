#!/bin/sh
# A till on each node opens a connection to the ledger pod on every node, now
# and again after the agent has had time to write its rules back.
set -eu
. "$(dirname "$0")/../scripts/_guard.sh"

tills=$(kubectl -n "$NS" get pods -l app=till --field-selector status.phase=Running \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}')
ledgers=$(kubectl -n "$NS" get pods -l app=ledger --field-selector status.phase=Running \
  -o jsonpath='{range .items[*]}{.status.podIP}{" "}{.spec.nodeName}{"\n"}{end}')
nodes=$(printf '%s\n' "$ledgers" | awk 'NF { print $2 }' | sort -u | wc -l | tr -d ' ')
[ "$nodes" -ge 2 ] || fail "ledger runs on $nodes node(s), and the fault is between nodes." \
  "Start the drill again: labctl scenario up trace-dropped-packets --force"

# broken prints one line per pair that does not connect.
broken() {
  printf '%s\n' "$tills" | while read -r till from; do
    printf '%s\n' "$ledgers" | while read -r ip to; do
      kubectl -n "$NS" exec "$till" -- curl -s -m 3 -o /dev/null "http://$ip:$PORT/hostname" >/dev/null 2>&1 </dev/null ||
        echo "a pod on $from cannot open a connection to ledger on $to"
    done
  done
}

for round in now later; do
  pairs=$(broken)
  if [ -n "$pairs" ]; then
    [ "$round" = now ] || fail "it worked for a moment, and something put the fault back:" "$pairs" \
      "Fix what writes the rule, not only the rule."
    fail "some nodes cannot reach others:" "$pairs"
  fi
  [ "$round" = later ] || sleep 12
done
echo "OK: tills on every node reach ledger on every node, and it stays that way"
