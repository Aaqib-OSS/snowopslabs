#!/bin/sh
# The hand fix from solution.md, for the cluster suite: a new self-signed
# serving certificate for the webhook, in its Secret and in its caBundle.
set -eu
host=pod-policy-webhook.pod-policy.svc
dir="$(mktemp -d "${TMPDIR:-/tmp}/renew.XXXXXX")"
trap 'rm -rf "$dir"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj "/CN=$host" \
  -addext "subjectAltName=DNS:$host" -keyout "$dir/tls.key" -out "$dir/tls.crt" 2>/dev/null
kubectl -n pod-policy create secret tls pod-policy-webhook-tls \
  --cert="$dir/tls.crt" --key="$dir/tls.key" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n pod-policy rollout restart deploy/pod-policy-webhook
kubectl -n pod-policy rollout status deploy/pod-policy-webhook --timeout=120s
kubectl patch validatingwebhookconfiguration pod-policy --type=json -p \
  "[{\"op\":\"replace\",\"path\":\"/webhooks/0/clientConfig/caBundle\",\"value\":\"$(base64 <"$dir/tls.crt" | tr -d '\n')\"}]"
