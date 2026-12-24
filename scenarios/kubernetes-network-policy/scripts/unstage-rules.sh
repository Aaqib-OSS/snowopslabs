#!/bin/sh
# Removes the bank's containers. The policies go with their namespace.
set -eu
. "$(dirname "$0")/_rules.sh"

docker rm -f "$BANK-1" "$BANK-2" "$BANK-retired" >/dev/null 2>&1 || true
echo "Removed the bank's servers outside the cluster."
