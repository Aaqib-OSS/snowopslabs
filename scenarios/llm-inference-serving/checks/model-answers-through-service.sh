#!/bin/sh
# Grades the first step by asking for a completion: a curl pod POSTs a prompt to
# the llm Service and needs a 200 with generated text and a token count, the
# shape of a llama.cpp /completion answer.
set -eu
. "$(dirname "$0")/_llm.sh"

kubectl -n "$NS" get service "$DEPLOY" >/dev/null 2>&1 ||
  fail "there is no Service $DEPLOY in $NS, so nothing answers at $SERVICE_URL." \
    "Deploy the model server and its Service: $RENDER manifests/model-server.yaml | kubectl apply -f -" \
    "The first start downloads the model (about 100 MiB): kubectl -n $NS rollout status deploy/$DEPLOY --timeout=10m"

script=$(
  cat <<EOF
code=\$(curl -s -m 90 -o /tmp/answer -w '%{http_code}' -H 'Content-Type: application/json' \
  -d '{"prompt":"The capital of France is","n_predict":16}' '$SERVICE_URL/completion')
echo "code=\$code"
echo "body=\$(tr -d '\n' </tmp/answer 2>/dev/null)"
EOF
)
out=$(probe "$script") || out=""
code=$(printf '%s\n' "$out" | sed -n 's/^code=//p' | head -1)
body=$(printf '%s\n' "$out" | sed -n 's/^body=//p' | head -1)

[ -n "$code" ] || fail "the probe pod gave no answer, so the Service could not be asked." \
  "Check the cluster can run a pod and pull $PROBE_IMAGE: kubectl -n $NS get events --sort-by=.lastTimestamp | tail"

case "$code" in
  200) ;;
  000)
    fail "nothing answered at $SERVICE_URL/completion." \
      "The Service has no ready endpoints: kubectl -n $NS get endpoints $DEPLOY && kubectl -n $NS get pods -l app=$DEPLOY" \
      "A pod stuck in Init is still downloading the model: kubectl -n $NS logs deploy/$DEPLOY -c fetch-model"
    ;;
  503)
    fail "the server answered 503: it is still loading the model." \
      "Wait for it to report ready: kubectl -n $NS rollout status deploy/$DEPLOY --timeout=5m"
    ;;
  *)
    fail "the server answered $code to POST /completion." \
      "Read what it logged: kubectl -n $NS logs deploy/$DEPLOY -c server --tail=30"
    ;;
esac

printf '%s' "$body" | grep -q '"tokens_predicted":[1-9]' ||
  fail "the answer is not a llama.cpp completion: it reports no generated tokens." \
    "The Service must select the llama.cpp pods: kubectl -n $NS get endpoints $DEPLOY -o wide"
printf '%s' "$body" | grep -q '"content":"[^"]' ||
  fail "the server answered 200 but generated no text." \
    "Read what it logged: kubectl -n $NS logs deploy/$DEPLOY -c server --tail=30"

echo "OK: POST $SERVICE_URL/completion returned generated text."
