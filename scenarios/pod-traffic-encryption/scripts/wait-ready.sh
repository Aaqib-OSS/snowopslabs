#!/bin/sh
# Waits for the pods, so the first command of the drill finds them running.
set -eu

for deploy in ledger teller vault backup-agent; do
  kubectl -n enc-bank rollout status "deployment/$deploy" --timeout=180s
done
