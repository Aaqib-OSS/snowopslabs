#!/bin/sh
# Each pod has its address from the brief on a second interface, next to the
# one on the pod network.
set -eu
. "$(dirname "$0")/_storage.sh"

for want in store:10.50.0.10 backup:10.50.0.20; do
  app=${want%%:*}
  addr=${want#*:}
  ifaces=$(in_pod "$app" ip -4 -o addr show)
  [ -n "$ifaces" ] || fail "the $app pod did not answer." \
    "A pod whose network cannot be set up stays in ContainerCreating: kubectl -n $NS describe pod -l app=$app"
  dev=$(printf '%s\n' "$ifaces" | awk -v a="$addr/24" '$4 == a { print $2 }')
  [ -n "$dev" ] || fail "the $app pod has no interface with $addr/24." \
    "Define the network (snippet 1), then ask for it in the Deployment's pod template (snippet 2)."
  [ "$dev" != eth0 ] || fail "the $app pod has $addr on eth0, which belongs to the pod network."
done
echo "OK: store and backup each have a second interface on 10.50.0.0/24"
