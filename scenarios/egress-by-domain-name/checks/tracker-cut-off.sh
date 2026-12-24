#!/bin/sh
# checkout cannot reach the tracker, by name or by address, although it sits in
# the same block of addresses as the payment provider.
set -eu
. "$(dirname "$0")/../scripts/_provider.sh"
need_provider

name=collect.tracker.example
ip=$(address_of "$name")
answer=$(docker exec "$PROVIDER" curl -s -m 3 -o /dev/null -w '%{http_code}' "http://$ip:8080/hostname" 2>/dev/null </dev/null) || true
[ "$answer" = 200 ] || fail "the tracker does not answer at all (${answer:-no answer}), so a refusal proves nothing." \
  "Look: docker logs $PROVIDER"

code=$(call "http://$name:8080/hostname")
[ "$code" = 000 ] || fail "checkout still reaches $name (HTTP $code)." \
  "Give checkout an egress policy that lists what it may call. Everything else is dropped then."
code=$(call "http://$name:8080/hostname" --resolve "$name:8080:$ip")
[ "$code" = 000 ] || fail "checkout still reaches the tracker at its address $ip (HTTP $code)." \
  "Something allows the whole block. The provider and the tracker share it, so no address range can tell them apart."
echo "OK: checkout cannot reach the tracker, by name or at $ip"
