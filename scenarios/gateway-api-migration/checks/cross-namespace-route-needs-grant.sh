#!/bin/sh
# Grades a route to a Service in another namespace by what the Gateway does with
# it. The backendRef must name the gw-ops namespace and that Service must still
# live there, so moving the Service next to the route does not count. The
# Gateway must report the reference resolved, which it does only while gw-ops
# publishes a ReferenceGrant, and a request must reach the pod behind it.
set -eu
. "$(dirname "$0")/_gateway.sh"

OPS_NS=gw-ops
OPS_SVC=ops-report

refs=$(kubectl -n "$NS" get httproute \
  -o jsonpath='{range .items[*]}{range .spec.rules[*].backendRefs[*]}{.name}{" "}{.namespace}{"\n"}{end}{end}' 2>/dev/null) ||
  fail "the HTTPRoutes in $NS could not be read." "kubectl -n $NS get httproute"

printf '%s\n' "$refs" | grep -qx "$OPS_SVC $OPS_NS" ||
  fail "no HTTPRoute in $NS sends traffic to $OPS_SVC in namespace $OPS_NS." \
    "The point is a backend that lives in another namespace, so name it: backendRefs: [{name: $OPS_SVC, namespace: $OPS_NS, port: 80}]" \
    "Moving the Service into $NS skips the ReferenceGrant and the lesson."

kubectl -n "$OPS_NS" get service "$OPS_SVC" >/dev/null 2>&1 ||
  fail "service/$OPS_SVC is not in namespace $OPS_NS." \
    "The route has to reach the Service where its owners run it: kubectl -n $OPS_NS get svc"

resolved=$(kubectl -n "$NS" get httproute \
  -o jsonpath='{range .items[*].status.parents[*].conditions[?(@.type=="ResolvedRefs")]}{.status}{" "}{.reason}{"\n"}{end}' 2>/dev/null) ||
  fail "the route status could not be read." "kubectl -n $NS get httproute -o yaml"

[ -n "$resolved" ] || fail "no Gateway has reported on the route yet." \
  "Wait a few seconds, then look at the status: kubectl -n $NS describe httproute"

case "$resolved" in
  *False*) fail "the Gateway refuses the backend in $OPS_NS: $(printf '%s\n' "$resolved" | grep False | head -1)." \
    "$OPS_NS has to allow it with a ReferenceGrant: labctl scenario render gateway-api-migration manifests/reference-grant.yaml | kubectl apply -f -" ;;
esac

need_gateway_ip

script=$(
  cat <<EOF
curl -s -m 5 -o /tmp/body -w 'code=%{http_code}\n' -H 'Host: $HOST' 'http://$IP/ops/version'
echo "body=\$(cat /tmp/body 2>/dev/null)"
EOF
)
out=$(probe "$script") || out=""

code=$(printf '%s\n' "$out" | sed -n 's/^code=//p' | head -1)
body=$(printf '%s\n' "$out" | sed -n 's/^body=//p' | head -1)

[ -n "$code" ] || fail "the probe pod gave no answer, so the route could not be asked." \
  "Check the cluster can run a pod and pull $PROBE_IMAGE: kubectl -n $NS get events --sort-by=.lastTimestamp | tail"

[ "$code" = 200 ] || fail "GET /ops/version through the Gateway answered $code (want 200)." \
  "kubectl -n $NS describe httproute, and check the ReferenceGrant in $OPS_NS: kubectl -n $OPS_NS get referencegrant"

case "$body" in
  *'"version":"ops"'* | *'"version": "ops"'*) ;;
  *) fail "GET /ops/version answered 200 but not from the pod in $OPS_NS: '$body'." \
    "The /ops route has to reach $OPS_SVC, with /ops rewritten to /." ;;
esac

echo "OK: /ops is served by $OPS_SVC in $OPS_NS, reachable because $OPS_NS granted it."
