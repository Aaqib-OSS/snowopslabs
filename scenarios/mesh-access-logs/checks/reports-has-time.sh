#!/bin/sh
# reports gets the second it needs, and a request that hangs is still cut off.
set -eu
. "$(dirname "$0")/_calls.sh"

code=$(call 'http://reports:8080/shell?cmd=sleep%201')
[ "$code" = 200 ] || fail "storefront's call to reports got $code instead of 200." "$(flags reports)" \
  "UT means the upstream request timed out: the route gives up before the service is done. A report takes one second."
code=$(call 'http://reports:8080/shell?cmd=sleep%206')
[ "$code" = 504 ] || fail "a report that hangs for six seconds is not cut off (HTTP $code)." \
  "Give the route a timeout that fits, such as 3s, instead of none."
echo "OK: a report has time to finish, and one that hangs is cut off"
