#!/bin/sh
# Waits for the pods, so the first command of the drill finds them running.
set -eu

for deploy in payments checkout reports cron; do
  kubectl -n id-shop rollout status "deployment/$deploy" --timeout=180s
done
kubectl -n id-outside rollout status deployment/scanner --timeout=180s
