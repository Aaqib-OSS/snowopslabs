#!/bin/sh
# An order takes well under a second, and all six services still take part.
set -eu
. "$(dirname "$0")/../scripts/_trace.sh"

best=""
for _ in 1 2 3; do
  answer=$(order /order) || exit 1
  for service in checkout cart pricing shipping tax rates; do
    case "$answer" in
      *"\"$service\""*) ;;
      *) fail "$service took no part in an order: $answer" \
        "Every service has to be called and to answer. Take out what slows the call down, not the call." ;;
    esac
  done
  best=$(printf '%s\n%s\n' "$best" "${answer%% *}" | grep . | sort -n | head -1)
done
awk -v s="$best" 'BEGIN { exit !(s < 1) }' || fail "the fastest of three orders took ${best}s." \
  "Find the call where the caller waits long and the service answers at once: the time goes in between." \
  "The flag on that span says what Envoy did there. DI is a delay it was told to inject."
echo "OK: an order takes ${best}s, and all six services take part"
