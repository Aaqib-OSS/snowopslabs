#!/bin/sh
# Every agent runs WireGuard and has a peer for each other node, so no pair of
# nodes is left talking in the clear.
set -eu
. "$(dirname "$0")/_wire.sh"

pods=$(kubectl -n kube-system get pods -l k8s-app=cilium \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}' 2>/dev/null) || pods=""
[ -n "$pods" ] || fail "no Cilium agent answered." "Look: kubectl -n kube-system get pods -l k8s-app=cilium"
want=$(($(printf '%s\n' "$pods" | wc -l) - 1))
[ "$want" -gt 0 ] || fail "the cluster has one node, so there is no traffic between nodes to encrypt."

printf '%s\n' "$pods" | while read -r pod node; do
  status=$(kubectl -n kube-system exec "$pod" -c cilium-agent -- cilium-dbg encrypt status 2>/dev/null </dev/null) || status=""
  case "$status" in
    *Wireguard*) ;;
    *) fail "the agent on $node does not run WireGuard (${status:-no answer})." \
      "Turn it on for the release, then wait for the agents: kubectl -n kube-system rollout status ds/cilium" ;;
  esac
  peers=$(printf '%s\n' "$status" | sed -n 's/.*[Pp]eers: *\([0-9]*\).*/\1/p' | head -1)
  [ "${peers:-0}" -eq "$want" ] || fail "the agent on $node has ${peers:-0} WireGuard peers, not $want." \
    "A node without a peer entry gets its traffic in the clear. Wait for the agents to exchange keys, then check again."
done
echo "OK: every node runs WireGuard with $want peers"
