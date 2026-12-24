#!/bin/sh
# storefront reaches search through its route.
set -eu
. "$(dirname "$0")/_calls.sh"

code=$(call http://search:8080/hostname)
[ "$code" = 200 ] || fail "storefront's call to search got $code instead of 200." "$(flags search)" \
  "UH means no healthy upstream: the route points at a set of pods that is empty. Compare the subset's labels with the pods'."
echo "OK: search answers"
