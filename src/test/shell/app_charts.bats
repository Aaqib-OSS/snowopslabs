#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# The demo apps' charts serve the app on the host the deploy engine passes as
# ingress.host, which follows the lab's domain. A chart that ignores it serves
# every lab on the default lab's host, so a lab with another name finds its
# app answering 404.

load 'helpers/stub'

setup() {
  ROOT="$(project_root)"
}

# needs_helm skips a chart-rendering test without helm, except on CI, which
# must run it.
needs_helm() {
  if ! command -v helm >/dev/null 2>&1; then
    [ -z "${CI:-}" ] || { echo "helm is not installed on this CI runner"; false; }
    skip "helm is not installed"
  fi
}

charts() {
  printf '%s\n' "$ROOT/apps/go-api/deploy/helm" "$ROOT/apps/echo-server/deploy/helm" "$ROOT/apps/_shared/chart"
}

@test "each app chart serves ingress.host, and only it" {
  needs_helm
  while read -r chart; do
    run helm template t "$chart" --set appName=zz-app --set image.repository=zz-app --set ingress.host=zz-app.lab.test
    [ "$status" -eq 0 ] || { echo "$chart: $output"; false; }
    [[ "$output" == *'host: "zz-app.lab.test"'* || "$output" == *"host: zz-app.lab.test"* ]] || { echo "$chart ignores ingress.host"; false; }
    [[ "$output" != *"snowops.localhost"* ]] || { echo "$chart still serves the default host"; false; }
  done < <(charts)
}

@test "without ingress.host a chart serves its default host" {
  needs_helm
  while read -r chart; do
    run helm template t "$chart" --set appName=zz-app --set image.repository=zz-app
    [ "$status" -eq 0 ] || { echo "$chart: $output"; false; }
    [[ "$output" == *"snowops.localhost"* ]] || { echo "$chart has no default host"; false; }
  done < <(charts)
}

@test "the deploy engine passes the lab's domain as ingress.host" {
  grep -q -- '--set "ingress.host=${APP_NAME}.${DOMAIN_SUFFIX:-${CLUSTER_NAME:-snowops}.localhost}"' \
    "$ROOT/src/engine/deploy/helm.sh"
}

@test "go-api reads API_TOKEN from a key of its own Secret, and the Secret holds that key" {
  needs_helm
  run helm template t "$ROOT/apps/go-api/deploy/helm" -f "$ROOT/apps/go-api/deploy/helm/values-dev.yaml"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *$'- name: API_TOKEN\n          valueFrom:\n            secretKeyRef:\n              name: go-api-secret\n              key: "api-token"'* ]] || { echo "$output"; false; }
  [[ "$output" == *$'kind: Secret\nmetadata:\n  name: go-api-secret'* ]] || false
  [[ "$output" == *$'stringData:\n  api-token: lab-only-api-token'* ]] || false
}

@test "go-api with its Secret turned off renders no Secret and no secret reference" {
  needs_helm
  run helm template t "$ROOT/apps/go-api/deploy/helm" --set secrets.enabled=false
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"secretKeyRef"* ]] || false
  [[ "$output" != *"kind: Secret"* ]] || false
}

@test "go-api's behaviour switches set nothing by default" {
  needs_helm
  run helm template t "$ROOT/apps/go-api/deploy/helm" -f "$ROOT/apps/go-api/deploy/helm/values-dev.yaml"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  for var in UPSTREAM_URL STARTUP_DELAY_SECONDS CPU_WORK_MS; do
    [[ "$output" != *"$var"* ]] || { echo "$var is set by default"; false; }
  done
}

@test "go-api keeps a response cache by default, and none when it is set to 0" {
  needs_helm
  run helm template t "$ROOT/apps/go-api/deploy/helm" -f "$ROOT/apps/go-api/deploy/helm/values-dev.yaml"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *$'- name: RESPONSE_CACHE_MB\n          value: "8"'* ]] || false
  run helm template t "$ROOT/apps/go-api/deploy/helm" --set responseCacheMb=0
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"RESPONSE_CACHE_MB"* ]] || false
}

@test "go-api's behaviour switches each set their variable" {
  needs_helm
  run helm template t "$ROOT/apps/go-api/deploy/helm" \
    --set upstreamURL=http://echo-server.echo-server.svc.cluster.local:8080/ \
    --set startupDelaySeconds=45 --set cpuWorkMs=3
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *$'- name: UPSTREAM_URL\n          value: "http://echo-server.echo-server.svc.cluster.local:8080/"'* ]] || false
  [[ "$output" == *$'- name: STARTUP_DELAY_SECONDS\n          value: "45"'* ]] || false
  [[ "$output" == *$'- name: CPU_WORK_MS\n          value: "3"'* ]] || false
}
