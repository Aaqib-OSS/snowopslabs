#!/bin/sh
# shellcheck disable=SC2034  # NODE, COUNTS and SERVER_NODE are read by the scripts that source this
# Shared by the pod-traffic-encryption check scripts; source it, do not run it.
#
# capture reads the wire itself: a host-network pod on the client's node runs
# tcpdump on eth0 while the clients send their markers every second.

NS=enc-bank

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# node_of <app> prints the node that app's pod runs on.
node_of() {
  kubectl -n "$NS" get pod -l "app=$1" -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null || true
}

# need_two_nodes <client> <server> sets NODE and SERVER_NODE, and stops when
# the call does not leave the node, because then nothing is on the wire.
need_two_nodes() {
  NODE=$(node_of "$1")
  SERVER_NODE=$(node_of "$2")
  if [ -z "$NODE" ] || [ -z "$SERVER_NODE" ]; then
    fail "$1 or $2 has no running pod in $NS." "Look: kubectl -n $NS get pods -o wide"
  fi
  [ "$NODE" != "$SERVER_NODE" ] ||
    fail "$1 and $2 run on the same node ($NODE), so their traffic never reaches the wire." \
      "Delete one of the pods so it is scheduled away again: kubectl -n $NS delete pod -l app=$1"
}

# need_answers <client> stops unless the client's call works, so an empty
# capture is never read as an encrypted one.
need_answers() {
  _last=$(kubectl -n "$NS" logs "deploy/$1" -c client --tail=2 2>/dev/null) || _last=""
  case "$_last" in
    *"-> 200"*) ;;
    *) fail "$1's calls are not answered, so there is nothing to look for on the wire." \
      "Its last lines: ${_last:-none}" ;;
  esac
}

# capture <marker> sets COUNTS to "packets=<n> wireguard=<n> marker=<n>", read
# in eight seconds on eth0 of NODE.
capture() {
  _pod="wire-$$-$(date +%s)"
  _script="timeout 8 tcpdump -i eth0 -n -s 0 -w /tmp/wire.pcap >/dev/null 2>&1
echo packets=\$(tcpdump -n -r /tmp/wire.pcap 2>/dev/null | wc -l | tr -d ' ') \
wireguard=\$(tcpdump -n -r /tmp/wire.pcap 'udp port 51871' 2>/dev/null | wc -l | tr -d ' ') \
marker=\$(grep -a -o '$1' /tmp/wire.pcap | wc -l | tr -d ' ')"
  # shellcheck disable=SC2064 # the pod's name is fixed now
  trap "kubectl -n $NS delete pod $_pod --ignore-not-found --wait=false >/dev/null 2>&1 || true" EXIT
  kubectl -n "$NS" run "$_pod" --restart=Never --image=nicolaka/netshoot:v0.13 \
    --overrides="{\"spec\":{\"hostNetwork\":true,\"nodeName\":\"$NODE\"}}" \
    --command -- sh -c "$_script" >/dev/null 2>&1 || fail "could not start a capture pod on $NODE."
  _waited=0
  until [ "$(kubectl -n "$NS" get pod "$_pod" -o jsonpath='{.status.phase}' 2>/dev/null)" = Succeeded ]; do
    [ "$_waited" -lt 90 ] || fail "the capture on $NODE did not finish within 90s." "Look at it: kubectl -n $NS describe pod $_pod"
    sleep 1
    _waited=$((_waited + 1))
  done
  COUNTS=$(kubectl -n "$NS" logs "$_pod" 2>/dev/null) || COUNTS=""
  case "$COUNTS" in
    packets=0* | "") fail "the capture on $NODE saw no packets at all, so it proves nothing." ;;
  esac
}

# count <name> prints one number out of COUNTS.
count() {
  printf '%s\n' "$COUNTS" | tr ' ' '\n' | sed -n "s/^$1=//p"
}
