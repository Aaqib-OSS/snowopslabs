#!/bin/sh
# Grades the memory sizing against what the server used in this run. The
# server container has a request and a limit; the limit sits above the peak
# working set Prometheus recorded, and no more than four times it; the request
# is at least half the peak; and the pods running those settings took a burst
# without an OOMKill. An OOMKill under an earlier, smaller limit does not count
# against the current one.
set -eu
. "$(dirname "$0")/_llm.sh"

SET="kubectl -n $NS set resources deployment/$DEPLOY -c server --requests=memory=<peak>Mi --limits=memory=<peak + headroom>Mi"

res=$(kubectl -n "$NS" get deployment "$DEPLOY" \
  -o jsonpath='{range .spec.template.spec.containers[?(@.name=="server")]}{.resources.requests.memory}{"\t"}{.resources.limits.memory}{end}' 2>/dev/null) ||
  fail "deployment/$DEPLOY in $NS could not be read." \
    "Deploy the model server first: $RENDER manifests/model-server.yaml | kubectl apply -f -"
req=$(printf '%s' "$res" | cut -f1)
lim=$(printf '%s' "$res" | cut -s -f2)

[ -n "$lim" ] || fail "the server container has no memory limit, so one runaway request can take memory from everything else on the node." \
  "Measure the peak under a burst ($BURST), then set both: $SET"
[ -n "$req" ] || fail "the server container has a memory limit but no request, so the scheduler places it without reserving that memory." \
  "Set the request from the measured peak: $SET"
lim_b=$(to_bytes "$lim") || fail "the memory limit '$lim' is not a quantity this check reads." "Write it in Mi or Gi: $SET"
req_b=$(to_bytes "$req") || fail "the memory request '$req' is not a quantity this check reads." "Write it in Mi or Gi: $SET"

run_window

peak=$(prom "max(max_over_time(container_memory_working_set_bytes{namespace=\"$NS\",container=\"server\"}[${WINDOW}s]))") || prom_down
[ -n "$peak" ] || fail "Prometheus has no memory samples for the server container in this run, so there is no peak to size against." \
  "Deploy the model server and drive a burst: $BURST"
peak_mi=$(mib "$peak")

# The ReplicaSet that runs the current resources; its pods are named after it.
rs=$(kubectl -n "$NS" get replicaset -l "app=$DEPLOY" \
  -o jsonpath='{range .items[*]}{.metadata.annotations.deployment\.kubernetes\.io/revision}{"\t"}{.metadata.name}{"\n"}{end}' 2>/dev/null) ||
  fail "the ReplicaSets in $NS could not be read." "kubectl -n $NS get replicaset -l app=$DEPLOY"
rs=$(printf '%s\n' "$rs" | sort -n | tail -1 | cut -s -f2)
[ -n "$rs" ] || fail "deployment/$DEPLOY has no ReplicaSet labelled app=$DEPLOY." "kubectl -n $NS get replicaset"

age=$(prom "time() - max(kube_replicaset_created{namespace=\"$NS\",replicaset=\"$rs\"})") || prom_down
[ -n "$age" ] || fail "Prometheus has not seen ReplicaSet $rs yet." "Give it a minute after the rollout, then verify again."
since=$(awk -v a="$age" -v w="$WINDOW" 'BEGIN { a = int(a); if (a > w) a = w; if (a < 60) a = 60; print a }')

sent=$(prom "sum(increase(${K6_LLM}[${since}s]))") || prom_down
[ -n "$sent" ] && gt "$sent" 200 ||
  fail "the pods running these settings have not taken a burst (${sent:-0} requests since ReplicaSet $rs started), so the limit is untested." \
    "Drive one now: $BURST"

oom=$(prom "max(max_over_time(kube_pod_container_status_last_terminated_reason{namespace=\"$NS\",container=\"server\",reason=\"OOMKilled\",pod=~\"$rs-.*\"}[${since}s]))") || prom_down
pods=$(kubectl -n "$NS" get pods -l "app=$DEPLOY" \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{range .status.containerStatuses[?(@.name=="server")]}{.lastState.terminated.reason}{end}{"\n"}{end}' 2>/dev/null) ||
  fail "the model server pods could not be read." "kubectl -n $NS get pods -l app=$DEPLOY"
killed=$(printf '%s\n' "$pods" | awk -F '\t' -v p="$rs-" 'index($1, p) == 1 && $2 == "OOMKilled" { printf "%s ", $1 }')
if [ -n "$killed" ] || { [ -n "$oom" ] && gt "$oom" 0; }; then
  fail "a server container was OOMKilled under the current limit of $lim (${killed:-seen by Prometheus during the burst})." \
    "The limit is below what the server needs under load. Read the peak (${peak_mi}Mi in this run) and raise it: $SET"
fi

gt "$lim_b" "$peak" ||
  fail "the memory limit $lim is not above the peak working set of ${peak_mi}Mi in this run, so a burst like that one is OOMKilled." \
    "Set it above the peak with headroom: kubectl -n $NS set resources deployment/$DEPLOY -c server --limits=memory=$((peak_mi * 3 / 2))Mi"
if gt "$lim_b" "$(awk -v p="$peak" 'BEGIN { printf "%.0f", p * 4 }')"; then
  fail "the memory limit $lim is more than four times the peak of ${peak_mi}Mi, so it no longer says what the server needs." \
    "Bring it down to the peak plus headroom: kubectl -n $NS set resources deployment/$DEPLOY -c server --limits=memory=$((peak_mi * 3 / 2))Mi"
fi
gt "$(awk -v r="$req_b" 'BEGIN { printf "%.0f", r * 2 }')" "$peak" ||
  fail "the memory request $req is less than half the peak of ${peak_mi}Mi, so the scheduler reserves far less than each replica uses." \
    "Request what the server uses: kubectl -n $NS set resources deployment/$DEPLOY -c server --requests=memory=${peak_mi}Mi"

echo "OK: request $req and limit $lim against a peak of ${peak_mi}Mi, and no OOMKill under them through a burst of ${sent%.*} requests."
