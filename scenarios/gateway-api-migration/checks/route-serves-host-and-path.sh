#!/bin/sh
# Grades that the Gateway itself serves what the Ingress served: the shop host,
# the /shop prefix with the prefix stripped before the app sees it, and nothing
# for another host.
#
# The request goes to the Gateway's own Service, not through the ingress
# controller, so an HTTPRoute that exists while the Ingress still carries the
# traffic cannot pass.
set -eu
. "$(dirname "$0")/_gateway.sh"

need_gateway_ip

script=$(
  cat <<EOF
curl -s -m 5 -o /tmp/body -w 'route=%{http_code}\n' -H 'Host: $HOST' 'http://$IP/shop/version'
echo "body=\$(cat /tmp/body 2>/dev/null)"
curl -s -m 5 -o /dev/null -w 'other=%{http_code}\n' -H 'Host: other.invalid' 'http://$IP/shop/version'
EOF
)
out=$(probe "$script") || out=""

code=$(printf '%s\n' "$out" | sed -n 's/^route=//p' | head -1)
other=$(printf '%s\n' "$out" | sed -n 's/^other=//p' | head -1)
body=$(printf '%s\n' "$out" | sed -n 's/^body=//p' | head -1)

[ -n "$code" ] || fail "the probe pod gave no answer, so the Gateway could not be asked." \
  "Check the cluster can run a pod and pull $PROBE_IMAGE: kubectl -n $NS get events --sort-by=.lastTimestamp | tail"

case "$code" in
  200) ;;
  000) fail "nothing answered at the Gateway ($IP port 80)." \
    "Is the listener Programmed? kubectl -n $NS get gateway $GATEWAY" ;;
  404) fail "the Gateway answered 404 for GET /shop/version with Host: $HOST." \
    "The route is not attached, its hostname or path prefix does not match, or /shop reaches the app unstripped. See the conditions: kubectl -n $NS describe httproute" ;;
  *) fail "the Gateway answered $code for GET /shop/version with Host: $HOST (want 200)." \
    "A 500 or 503 means a backend did not resolve or has no ready pod: kubectl -n $NS describe httproute" ;;
esac

case "$body" in
  *'"version"'*) ;;
  *) fail "the Gateway answered 200 but the body is not the app's /version: '$body'." \
    "The /shop prefix must be rewritten to / before the request reaches the app (a URLRewrite filter with ReplacePrefixMatch)." ;;
esac

[ "$other" = 404 ] || fail "a request for Host: other.invalid got '$other' from the Gateway, and the Ingress would answer 404." \
  "Set hostnames on the route (or hostname on the listener) to $HOST, so only that host reaches the shop."

echo "OK: the Gateway serves GET /shop/version for $HOST ($body) and refuses another host."
