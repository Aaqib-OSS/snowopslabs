#!/bin/sh
# Takes the delay off the nodes' links and opens the nodes for pods again.
set -eu
. "$(dirname "$0")/_nodes.sh"

mend_nodes
echo "Every node's link is back to normal, and every node takes pods."
