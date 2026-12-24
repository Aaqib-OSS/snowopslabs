#!/bin/sh
# shellcheck disable=SC2034  # NS is read by the scripts that source this
# Shared by the cni-from-scratch check scripts; source it, do not run it.

NS=net-lab

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# from_client <args...> runs curl in the client pod and prints the answer.
from_client() {
  kubectl -n "$NS" exec deploy/client -- curl -s -m 5 "$@" 2>/dev/null || true
}
