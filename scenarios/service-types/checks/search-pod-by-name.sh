#!/bin/sh
# storefront reaches each search pod by that pod's own name.
set -eu
. "$(dirname "$0")/../scripts/_outside.sh"

for pod in search-0 search-1; do
  got=$(from_storefront "http://$pod.search:8080/hostname")
  [ "$got" = "$pod" ] || fail "http://$pod.search:8080 was answered by '${got:-nobody}' instead of $pod." \
    "A pod gets a name under the Service its StatefulSet names in serviceName, when that Service is headless (clusterIP: None)." \
    "Look: kubectl -n $NS get service search; kubectl -n $NS get statefulset search -o jsonpath='{.spec.serviceName}'"
done
echo "OK: storefront picks a search pod by name"
