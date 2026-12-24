#!/bin/sh
# Shared by the trace-slow-hop scripts; source it, do not run it.

NS=trace-shop

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# order <path> [traceparent] places one order as a customer and prints the
# seconds it took and the names of the services that took part. It stops when
# there is no pod to call from, because then nothing was tested.
order() {
  _answer=$(kubectl -n "$NS" exec deploy/customers -- python3 -c '
import sys, time, urllib.request
call = urllib.request.Request("http://checkout:8080" + sys.argv[1])
if sys.argv[2]: call.add_header("traceparent", sys.argv[2])
start = time.time()
try: answer = urllib.request.urlopen(call, timeout=15).read().decode()
except OSError as error: answer = str(error)
print(f"{time.time() - start:.2f} {answer}")' "$1" "${2:-}" 2>/dev/null </dev/null) || true
  [ -n "$_answer" ] || fail "no order could be sent from the pod customers, so nothing was tested." \
    "Look: kubectl -n $NS get pods"
  printf '%s\n' "$_answer"
}

# jaeger <path> prints an answer of Jaeger's API, nothing when it has none.
jaeger() {
  kubectl get --raw "/api/v1/namespaces/$NS/services/jaeger:16686/proxy/api/$1" 2>/dev/null || true
}

# need_jaeger stops a check that has nobody to ask.
need_jaeger() {
  case "$(jaeger v3/services)" in
    *'"services"'*) ;;
    *) fail "Jaeger does not answer, so nothing was tested." "Look: kubectl -n $NS get pods -l app=jaeger" ;;
  esac
}
