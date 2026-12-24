#!/bin/sh
# Requires mesh certificates, closes the namespace, and opens one call each
# for checkout and reports.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"

for deploy in payments checkout reports cron; do
  kubectl -n id-shop rollout status "deployment/$deploy" --timeout=240s
done
for file in strict-mtls deny-by-default checkout-charges; do
  render mesh-service-identity "manifests/$file.yaml" | kubectl apply -f -
done
render mesh-service-identity manifests/checkout-charges.yaml |
  sed -e 's/payments-callers/payments-readers/' -e 's#sa/checkout#sa/reports#' -e 's/"POST"/"GET"/' -e 's#/charge#/report#' |
  kubectl apply -f -
