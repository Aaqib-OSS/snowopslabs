#!/bin/sh
# web takes customers from anywhere, on its own port and no other.
set -eu
. "$(dirname "$0")/../scripts/_rules.sh"

allowed "$PARTNER" scraper "web.$SHOP:8080" \
  "An ingress rule with ports and no from allows everyone, inside the cluster and out."
refused "$PARTNER" scraper "web.$SHOP:9100" "Name the port in the rule: customers get 8080 only."
refused "$PARTNER" scraper "api.$SHOP:8080" "The rule is for web only: select app: web, not every pod."
echo "OK: anyone reaches web on 8080, and only there"
