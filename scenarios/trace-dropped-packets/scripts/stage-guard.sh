#!/bin/sh
# Configures the node agent with the pod range of every node except the newest,
# as if the list was written before that node joined.
set -eu
. "$(dirname "$0")/_guard.sh"

if kubectl -n kube-system get daemonset cilium >/dev/null 2>&1; then
  fail "this cluster runs Cilium, whose traffic does not cross the node firewall this drill is about." \
    "Unset CNI_PROVIDER in .env, then: labctl reset --rebuild"
fi
kubectl -n "$NS" rollout status daemonset/ledger --timeout=180s
kubectl -n "$NS" rollout status daemonset/till --timeout=180s

newest=$(workers | tail -1 | cut -d' ' -f1)
[ "$(workers | wc -l)" -ge 2 ] || fail "this drill needs two workers." "Set AGENTS=2 in .env, then: labctl reset --rebuild"
ranges=$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.podCIDR}{"\n"}{end}' |
  awk -v newest="$newest" '$1 != newest { print $2 }')

kubectl -n node-guard create configmap node-guard \
  --from-literal=pod-ranges="$ranges" \
  --from-literal=port="$PORT" \
  --from-file=apply.sh="$(dirname "$0")/apply.sh" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n node-guard rollout restart daemonset/node-guard >/dev/null
kubectl -n node-guard rollout status daemonset/node-guard --timeout=180s

# The symptom shows once a till has asked the ledger on the other node.
tries=0
until kubectl -n "$NS" logs -l app=till --tail=20 | grep -q '000$'; do
  tries=$((tries + 1))
  [ "$tries" -le 30 ] || fail "no till has timed out after a minute, so the fault is not in place." \
    "Look: kubectl -n node-guard logs daemonset/node-guard"
  sleep 2
done
echo "The node agent is running on every worker."
