#!/usr/bin/env bash
# Shared helpers for the labfault-* bookkeeping annotations.
#
# Sourced, not executed:
#   . "$PROJECT_ROOT/incidents/_lib/marks.sh"

# _drop_labfault_keys <namespace> <kind> [name] - remove every labfault-*
# annotation from one object, with no annotate call when it carries none.
_drop_labfault_keys() {
  ns="$1"
  shift
  keys="$(kubectl -n "$ns" get "$@" \
    -o 'go-template={{range $k, $v := .metadata.annotations}}{{$k}}{{"\n"}}{{end}}' \
    2>/dev/null | grep '^labfault-' || true)"
  [ -n "$keys" ] || return 0

  args=""
  for key in $keys; do
    args="$args ${key}-"
  done
  # shellcheck disable=SC2086 # deliberate word splitting: one flag per key
  kubectl -n "$ns" annotate "$@" $args --overwrite >/dev/null 2>&1 || true
}

# clear_marks <namespace> <deployment> - remove every labfault-* annotation
# from a Deployment AND from its ReplicaSets, whichever fault left it.
#
# The ReplicaSets matter. `kubectl rollout undo` restores the target
# ReplicaSet's annotations onto the Deployment, so a mark left on an old
# ReplicaSet by an earlier drill returns the moment a learner rolls a release
# back, and shows a fault that is not active. Only labfault-* keys are touched,
# so a learner's own annotations stay.
clear_marks() {
  ns="$1"
  deploy="$2"

  _drop_labfault_keys "$ns" deploy "$deploy"

  for rs in $(kubectl -n "$ns" get rs -o name 2>/dev/null | head -20); do
    owner="$(kubectl -n "$ns" get "$rs" -o 'jsonpath={.metadata.ownerReferences[0].name}' 2>/dev/null || true)"
    [ "$owner" = "$deploy" ] || continue
    _drop_labfault_keys "$ns" "$rs"
  done
}
