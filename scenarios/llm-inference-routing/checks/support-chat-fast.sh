#!/bin/sh
# The support chat itself is fast now: it asks the gateway, and its last ten
# answers all came quickly from a free server.
set -eu
. "$(dirname "$0")/_llm.sh"

url=$(kubectl -n "$NS" get deployment support-chat -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="CHAT_URL")].value}')
case "$url" in
  "$GATEWAY"*) ;;
  *) fail "the support chat still asks $url, not the gateway." \
    "Move it: kubectl -n $NS set env deployment/support-chat CHAT_URL=$GATEWAY" ;;
esac
lines=$(kubectl -n "$NS" logs deploy/support-chat --tail=10)
good=$(printf '%s\n' "$lines" | awk '$2 == 200 && $4 + 0 < 3 && $6 ~ /^chat-model-[1-9]/' | wc -l | tr -d ' ')
[ "$good" -eq 10 ] || fail "$good of the support chat's last 10 questions had a quick answer from a free server:" \
  "$(printf '%s\n' "$lines" | tail -3)" \
  "Moved only just now? Give it half a minute."
echo "OK: the support chat's last 10 questions were answered quickly"
