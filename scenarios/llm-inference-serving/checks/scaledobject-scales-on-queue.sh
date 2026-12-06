#!/bin/sh
# Grades the autoscaler's design: a KEDA ScaledObject scales deployment/llm with
# a prometheus trigger on the llama.cpp request queue, from a floor of at least
# one, with room to grow, and KEDA accepts it. A CPU or memory trigger, or a
# plain HPA beside it, fails.
set -eu
. "$(dirname "$0")/_llm.sh"

need_queue_scaledobject

echo "OK: ScaledObject $SO scales deployment/$DEPLOY from $MIN to $MAX replicas on the llama.cpp request queue."
