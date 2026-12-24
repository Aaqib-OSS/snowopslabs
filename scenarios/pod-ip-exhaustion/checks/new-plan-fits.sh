#!/bin/sh
# Every node holds a block of the new range that has room for 110 pods, and
# the range has a block for each of 200 nodes.
set -eu
. "$(dirname "$0")/../scripts/_plugin.sh"

have=$(blocks)
[ -n "$have" ] || fail "no node has a block of pod addresses from Cilium." "Look: kubectl get ciliumnodes"
old=$(printf '%s\n' "$have" | awk -v new="$NEW_RANGE." 'NF < 2 || index($2, new) != 1')
[ -z "$old" ] || fail "these nodes hold no block of the new range ${NEW_RANGE}.0.0/16:" "$old" \
  "A node keeps the block it was given, whatever the values say now. It gets a new one when its CiliumNode is deleted and its agent starts again."
# A block of 2^n addresses loses four: the first, the last, and one each for
# the node's router and Cilium's health check.
small=$(printf '%s\n' "$have" | awk '{ split($2, b, "/"); if (2 ^ (32 - b[2]) - 4 < 110) print }')
[ -z "$small" ] || fail "these blocks have no room for 110 pods:" "$small" \
  "A /26 has 64 addresses, a /25 has 128."
large=$(printf '%s\n' "$have" | awk '{ split($2, b, "/"); if (2 ^ (b[2] - 16) < 200) print }')
[ -z "$large" ] || fail "with blocks this large the range is used up before 200 nodes:" "$large" \
  "A /16 holds 256 blocks of /24, or 512 of /25."
echo "OK: every node holds a block that fits 110 pods, and the range fits 200 nodes"
