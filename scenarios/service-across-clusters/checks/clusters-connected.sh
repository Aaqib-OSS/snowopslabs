#!/bin/sh
# Every agent, in both clusters, has a working connection to the other one.
set -eu
. "$(dirname "$0")/../scripts/_west.sh"

# remote <kubectl or west> prints one line per agent: its node and what it
# says about remote clusters.
remote() {
  "$1" -n kube-system get pods -l k8s-app=cilium -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}' |
    while read -r pod node; do
      state=$("$1" -n kube-system exec "$pod" -c cilium-agent -- cilium-dbg status 2>/dev/null </dev/null |
        sed -n 's/^ClusterMesh: *//p') || state=""
      echo "$node: ${state:-no connection configured}"
    done
}

for side in kubectl west; do
  lines=$(remote "$side" 2>/dev/null) || lines=""
  [ -n "$lines" ] || fail "no Cilium agent answered in $([ "$side" = west ] && echo "the west cluster" || echo "your cluster")." \
    "Start the drill again: labctl scenario up service-across-clusters --force"
  bad=$(printf '%s\n' "$lines" | grep -v ': 1/1 remote clusters ready' || true)
  [ -z "$bad" ] || fail "these nodes are not connected to the other cluster:" "$bad" \
    "Both sides connect to each other's node port 32379. Why it fails: kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg troubleshoot clustermesh"
done
echo "OK: every node in both clusters is connected to the other cluster"
