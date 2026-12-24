#!/bin/sh
# A pod that no rule names can look up a name, and nothing else: it cannot call
# out, and nobody can call it.
set -eu
. "$(dirname "$0")/../scripts/_rules.sh"

pod="probe-$$-$(date +%s)"
trap 'kubectl -n "$SHOP" delete pod "$pod" --ignore-not-found --wait=false >/dev/null 2>&1 || true' EXIT
kubectl -n "$SHOP" run "$pod" --restart=Never --image=registry.k8s.io/e2e-test-images/agnhost:2.53 -- \
  netexec --http-port=8080 --udp-port=-1 >/dev/null 2>&1 || true
kubectl -n "$SHOP" wait --for=condition=Ready "pod/$pod" --timeout=60s >/dev/null 2>&1 ||
  fail "could not start a new pod in $SHOP, so nothing was tested." "Look: kubectl -n $SHOP get events"
ip=$(kubectl -n "$SHOP" get pod "$pod" -o jsonpath='{.status.podIP}')
# Policies reach a new pod a moment after it starts.
sleep 3

code=$(kubectl -n "$OPS" exec deploy/scraper -c app -- curl -s -m 3 -o /dev/null -w '%{http_code}' http://localhost:1/ 2>/dev/null </dev/null) || true
[ "$code" = 000 ] || fail "no request could be sent from scraper in $OPS, so nothing was tested." "Look: kubectl -n $OPS get pods"

# The name ends in a dot, so that the host's own search domain is not tried.
kubectl -n "$SHOP" exec "$pod" -- nslookup "web.$SHOP.svc.cluster.local." >/dev/null 2>&1 </dev/null ||
  fail "a new pod in $SHOP cannot look up a name, so every client in it is about to break." \
    "Allow egress to the DNS pods in kube-system on port 53, UDP and TCP, for every pod."

out=$(kubectl -n "$SHOP" exec "$pod" -- curl -s -m 3 -o /dev/null -w '%{http_code}' "http://$(told bank-servers | cut -d' ' -f1):8443/hostname" 2>/dev/null </dev/null) || true
[ "$out" = 000 ] || fail "a pod that no rule names calls a server outside the cluster (${out:-no answer from the pod})." \
  "Deny Egress as well as Ingress, for podSelector: {}."

for caller in "$SHOP/web" "$PARTNER/scraper" "$OPS/toolbox"; do
  refused "${caller%/*}" "${caller#*/}" "$ip:8080" \
    "It calls a new pod that no rule names. Deny Ingress for podSelector: {}, then look for a policy that allows too much:" \
    "kubectl -n $SHOP describe networkpolicies"
done
echo "OK: a pod no rule names can look up a name, and that is all"
