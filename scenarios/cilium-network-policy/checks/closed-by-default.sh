#!/bin/sh
# Nothing reaches np-shop from another namespace, and a pod no rule names cannot
# reach out of it, while the storefront's calls and DNS lookups still work.
set -eu
. "$(dirname "$0")/_policy.sh"

code=$(ask "$NS" storefront GET "$ORDERS/orders")
[ "$code" = 200 ] || fail "the storefront's GET /orders got $code instead of 200, so a refusal proves nothing yet." \
  "Allow the storefront first, at both ends of the call: labctl scenario render cilium-network-policy manifests/storefront-reads-orders.yaml | kubectl apply -f -" \
  "Then see what is dropped: Hubble with --namespace $NS --verdict DROPPED"

code=$(ask "$OTHER" crawler GET "$ORDERS/orders")
[ "$code" = 000 ] || fail "the crawler in $OTHER reached the orders API (HTTP $code)." \
  "Deny what no rule allows, both directions, for every pod in $NS: labctl scenario render cilium-network-policy manifests/default-deny.yaml | kubectl apply -f -"

code=$(ask "$OTHER" crawler GET http://web.np-other:8080/)
[ "$code" = 200 ] || fail "the web server in $OTHER does not answer its own namespace (HTTP $code), so it cannot show that $NS is kept from it." \
  "Look at it: kubectl -n $OTHER get pods,svc"

# A pod with labels no policy names: only a rule for the whole namespace covers it.
# The name ends in a dot, so that the host's own search domain is not tried.
pod="np-probe-$$-$(date +%s)"
trap 'kubectl -n "$NS" delete pod "$pod" --ignore-not-found --wait=false >/dev/null 2>&1 || true' EXIT
kubectl -n "$NS" run "$pod" --restart=Never --image=registry.k8s.io/e2e-test-images/agnhost:2.53 --command -- \
  sh -c 'nslookup web.np-other.svc.cluster.local. >/dev/null 2>&1 && echo dns=ok || echo dns=failed
echo out=$(curl -s -m 3 -o /dev/null -w "%{http_code}" http://web.np-other:8080/)' >/dev/null 2>&1 ||
  fail "could not start a probe pod in $NS." "Check the namespace accepts pods: kubectl -n $NS get events"
waited=0
until [ "$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null)" = Succeeded ]; do
  [ "$waited" -lt 60 ] || fail "the probe pod in $NS did not finish within 60s." "Look at it: kubectl -n $NS describe pod $pod"
  sleep 1
  waited=$((waited + 1))
done
answers=$(kubectl -n "$NS" logs "$pod" 2>/dev/null) || answers=""
case "$answers" in
  *dns=ok*) ;;
  *dns=failed*) fail "a new pod in $NS cannot look up a name, so every client in it is about to break." \
    "The deny policy has to allow egress to kube-dns in kube-system on port 53." ;;
  *) fail "the probe pod in $NS gave no answer." ;;
esac
case "$answers" in
  *out=000*) ;;
  *) fail "a new pod in $NS that no rule names can still reach $OTHER (${answers##*out=})." \
    "The deny has to select every pod (endpointSelector: {}) and cover egress as well as ingress." ;;
esac
echo "OK: np-shop refuses the crawler, a new pod in it cannot call out, and DNS and the storefront still work"
