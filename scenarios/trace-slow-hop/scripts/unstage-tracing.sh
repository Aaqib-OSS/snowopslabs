#!/bin/sh
# Takes the tracing provider out of the mesh configuration again.
set -eu

mesh=$(kubectl -n istio-system get configmap istio -o yaml 2>/dev/null) || exit 0
case "$mesh" in
  *'# trace-slow-hop'*) echo "$mesh" | sed '/# trace-slow-hop$/d' | kubectl replace -f - >/dev/null ;;
esac
echo "The mesh configuration has no provider of this drill."
