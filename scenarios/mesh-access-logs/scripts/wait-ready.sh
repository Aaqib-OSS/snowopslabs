#!/bin/sh
# Takes out an earlier run's log setting, and waits for the pods, so the first
# command of the drill finds storefront calling.
set -eu

kubectl -n log-shop delete telemetries.telemetry.istio.io --all >/dev/null
for deploy in catalog search reports invoices storefront; do
  kubectl -n log-shop rollout status "deployment/$deploy" --timeout=180s
done
