#!/bin/sh
# Chats that begin with the same long text go to the server that has read it.
set -eu
. "$(dirname "$0")/_llm.sh"

begin="Handbook $(date +%s)."
i=0
while [ "$i" -lt 40 ]; do
  begin="$begin Answer in one friendly sentence and never promise a refund."
  i=$((i + 1))
done
ask 1 "$begin" >/dev/null
sleep 1
answers=$(ask 10 "$begin" | awk 'NF == 3 && $1 == 200 { print $3 }' | sort | uniq -c | sort -rn)
[ -n "$answers" ] || fail "the gateway answered none of ten chats."
most=$(printf '%s\n' "$answers" | awk 'NR == 1 { print $1 }')
[ "$most" -ge 9 ] || fail "ten chats with the same 2,400-character beginning were spread out:" "$answers" \
  "Only the picker knows who has read a prompt. Is it asked? kubectl -n $NS logs deploy/chat-picker --tail=5"
echo "OK: $most of 10 chats with the same beginning went to $(printf '%s\n' "$answers" | awk 'NR == 1 { print $2 }')"
