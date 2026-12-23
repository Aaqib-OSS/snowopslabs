#!/bin/sh
# A chat sent to the gateway is answered by one of the model servers.
set -eu
. "$(dirname "$0")/_llm.sh"

answer=$(ask 1 "Hello")
case "$answer" in
  "200 "*chat-model-*) echo "OK: the gateway's answer came from ${answer##* }" ;;
  "" | 000*) fail "the gateway chat does not answer at $GATEWAY." \
    "Is it there, and Programmed? kubectl -n $NS get gateway,httproute,inferencepool" ;;
  *) fail "the gateway answered HTTP ${answer%% *}, and no model server did." \
    "What the route says: kubectl -n $NS get httproute chat -o jsonpath='{.status.parents[*].conditions}'" ;;
esac
