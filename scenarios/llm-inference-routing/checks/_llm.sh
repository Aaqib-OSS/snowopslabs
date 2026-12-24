#!/bin/sh
# shellcheck disable=SC2034  # read by the scripts that source this
# Shared by the llm-inference-routing checks and scripts; source it, do not
# run it.

NS=llm-lab
GATEWAY=http://chat-istio.llm-lab

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# waiting <pod> prints how many requests wait in its queue, 0 if it cannot say.
waiting() {
  n=$(kubectl -n "$NS" exec deploy/support-chat -- \
    curl -s -m 5 "http://$1.chat-model-pods:8000/metrics" 2>/dev/null |
    sed -n 's/^vllm:num_requests_waiting{.*} //p' | head -1) || n=""
  echo "${n:-0}" | cut -d. -f1
}

# ask <count> <beginning of the prompt> sends that many chats through the
# gateway, one after the other, and prints "<code> <seconds> <server>" each.
ask() {
  kubectl -n "$NS" exec deploy/support-chat -- sh -c '
    i=0
    while [ $i -lt '"$1"' ]; do
      i=$((i + 1))
      line=$(curl -s -m 10 -o /dev/null -D /tmp/check -w "%{http_code} %{time_total}" "'"$GATEWAY"'/v1/chat/completions" \
        -H "Content-Type: application/json" \
        -d "{\"model\":\"chat-small\",\"max_tokens\":5,\"messages\":[{\"role\":\"user\",\"content\":\"'"$2"' $i $(date +%s)\"}]}")
      echo "$line $(tr -d "\r" </tmp/check 2>/dev/null | sed -n "s/^x-inference-pod: //pi")"
      rm -f /tmp/check
    done' 2>/dev/null || true
}
