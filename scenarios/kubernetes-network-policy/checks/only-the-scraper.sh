#!/bin/sh
# The ops team's scraper reads the metrics of every shop pod. Neither its
# neighbour nor a pod elsewhere with the same label gets anything.
set -eu
. "$(dirname "$0")/../scripts/_rules.sh"

for app in web api db; do
  allowed "$OPS" scraper "$app.$SHOP:9100" "Allow port 9100 into every shop pod (podSelector: {}) from that one pod."
done
refused "$OPS" toolbox "db.$SHOP:5432" \
  "Under from, each dash is a way in of its own. The policy ops-metrics lists the namespace and the label with a dash each, so either is enough." \
  "In one item, without the second dash, both have to match."
refused "$OPS" toolbox "db.$SHOP:9100" "Both selectors belong in one item of from: the namespace and the pod."
refused "$OPS" scraper "db.$SHOP:5432" "The rule names no port, so the scraper gets all of them. It needs 9100."
refused "$PARTNER" scraper "db.$SHOP:9100" "A label says nothing about whose pod it is. Keep the namespaceSelector next to the podSelector."
echo "OK: the ops team's scraper reads the metrics, and nobody else does"
