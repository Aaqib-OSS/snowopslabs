#!/bin/sh
# Grades the HTTPS listener on the wire: a client that trusts only the lab CA
# connects to the Gateway with the shop name and gets the app back.
#
# curl verifies the chain and the name, so a Secret holding a self-signed
# certificate, a certificate for another name, or a listener that is not there
# all fail.
set -eu
. "$(dirname "$0")/_gateway.sh"

need_gateway_ip

CA=$(kubectl -n cert-manager get secret lab-ca-secret -o jsonpath='{.data.tls\.crt}' 2>/dev/null) || CA=""
[ -n "$CA" ] || fail "the lab CA certificate (secret lab-ca-secret in cert-manager) could not be read." \
  "The certificate is signed by it, so it has to exist: labctl platform up security/tls/cert-manager"

script=$(
  cat <<EOF
echo '$CA' | base64 -d > /tmp/ca.pem
curl -s -m 8 --cacert /tmp/ca.pem --resolve '$HOST:443:$IP' -o /tmp/body -w 'code=%{http_code}\n' 'https://$HOST/shop/version'
echo "exit=\$?"
echo "body=\$(cat /tmp/body 2>/dev/null)"
EOF
)
out=$(probe "$script") || out=""

rc=$(printf '%s\n' "$out" | sed -n 's/^exit=//p' | head -1)
code=$(printf '%s\n' "$out" | sed -n 's/^code=//p' | head -1)

[ -n "$rc" ] || fail "the probe pod gave no answer, so the HTTPS listener could not be asked." \
  "Check the cluster can run a pod and pull $PROBE_IMAGE: kubectl -n $NS get events --sort-by=.lastTimestamp | tail"

case "$rc" in
  0) ;;
  7 | 28) fail "nothing answered on port 443 of the Gateway." \
    "Add an HTTPS listener: labctl scenario render gateway-api-migration manifests/gateway-tls.yaml | kubectl apply -f -" ;;
  35 | 60) fail "the Gateway answered, but the certificate is not valid for $HOST under the lab CA (curl exit $rc)." \
    "The Secret must come from the lab-ca-issuer Certificate for $HOST: kubectl -n $NS describe certificate shop-tls" ;;
  *) fail "the HTTPS request failed (curl exit $rc)." \
    "Look at the listener conditions: kubectl -n $NS describe gateway $GATEWAY" ;;
esac

[ "$code" = 200 ] || fail "the TLS handshake worked but GET /shop/version answered $code over HTTPS (want 200)." \
  "The route has to attach to the HTTPS listener too: leave sectionName out of its parentRef."

echo "OK: https://$HOST/shop/version is served over a certificate the lab CA signed."
