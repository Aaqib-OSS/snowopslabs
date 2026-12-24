#!/bin/sh
# storefront reaches the billing system outside the cluster by a Service name.
set -eu
. "$(dirname "$0")/../scripts/_outside.sh"
need_outside

got=$(from_storefront http://billing:8080/hostname)
[ "$got" = billing-system ] || fail "http://billing:8080 was answered by '${got:-nobody}' instead of the billing system." \
  "The Service has no pods to select, so its endpoints are yours to write: an EndpointSlice with the label kubernetes.io/service-name: billing." \
  "Look: kubectl -n $NS get endpointslices -l kubernetes.io/service-name=billing"
echo "OK: storefront reaches the system outside the cluster on http://billing:8080"
