#!/bin/sh
# shellcheck disable=SC2034  # NS is read by the scripts that source this
# Shared by the second-pod-network check scripts; source it, do not run it.

NS=storage-lab

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# in_pod <deployment> <command...> prints what the command prints in its pod.
in_pod() {
  _deploy=$1
  shift
  kubectl -n "$NS" exec "deploy/$_deploy" -- "$@" 2>/dev/null </dev/null || true
}
