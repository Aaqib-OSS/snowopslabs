#!/bin/sh
# Waits for the pods, so the first command of the drill finds them running.
set -eu

for deploy in store backup; do
  kubectl -n storage-lab rollout status "deployment/$deploy" --timeout=180s
done
