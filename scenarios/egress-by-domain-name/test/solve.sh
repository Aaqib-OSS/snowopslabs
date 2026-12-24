#!/bin/sh
# The learner's way out for checkout, for the cluster suite: the policy from
# the snippet, plus the pattern for the receipt store that they write.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"

render egress-by-domain-name manifests/checkout-egress.yaml |
  awk '{ print } /- matchName: api.payhub.example/ { sub(/- matchName:.*/, "- matchPattern: \"*.receipts.payhub.example\""); print }' |
  kubectl apply -f -
paid() {
  kubectl -n egress-shop exec deploy/checkout -- curl -s -m 3 -o /dev/null http://api.payhub.example:8080/hostname
}
wait_until 60 "checkout reaching the payment provider" paid
