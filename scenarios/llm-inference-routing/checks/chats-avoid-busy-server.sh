#!/bin/sh
# While chat-model-0 has a queue, different chats go to both of the others.
set -eu
. "$(dirname "$0")/_llm.sh"

queue=$(waiting chat-model-0)
[ "$queue" -ge 3 ] || fail "chat-model-0 has $queue requests waiting, so there is no busy server to avoid." \
  "Leave the batch job alone: kubectl -n $NS scale deployment nightly-report --replicas=1"

answers=$(ask 12 "Chat")
total=0
slow=0
servers=""
for line in $(printf '%s\n' "$answers" | awk 'NF == 3 && $1 == 200 { print $3 ":" ($2 > 3) }'); do
  total=$((total + 1))
  [ "${line#*:}" = 0 ] || slow=$((slow + 1))
  case " $servers " in *" ${line%:*} "*) ;; *) servers="$servers ${line%:*}" ;; esac
done
[ "$total" -eq 12 ] || fail "$total of 12 chats through the gateway were answered within ten seconds."
case "$servers " in
  *" chat-model-0 "*) fail "chats still went to chat-model-0, which has $queue requests waiting." \
    "The route must end at the InferencePool, not at a Service: only a pool asks the picker." ;;
esac
[ "$slow" -eq 0 ] || fail "$slow of 12 chats took more than three seconds."
[ "$(echo "$servers" | wc -w)" -ge 2 ] || fail "all 12 chats went to one server:$servers." \
  "The pool must hold every model server: select the label app=chat-model."
echo "OK: 12 chats were answered by$servers while $queue requests waited at chat-model-0"
