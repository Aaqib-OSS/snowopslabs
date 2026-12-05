#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# The Pod Resources dashboard: a namespace variable scopes every pod panel, and
# the memory panel draws each pod's limit so a kill reads against a ceiling.

setup() {
  DASH="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)/platform/monitoring/grafana/provisioning/dashboards/pod-resources.json"
}

@test "pod-resources has a multi-value namespace variable defaulting to All" {
  run jq -r '.templating.list[] | select(.name == "namespace") | [.multi, .includeAll, (.current.value | tostring)] | join(",")' "$DASH"
  [ "$status" -eq 0 ]
  [ "$output" = 'true,true,$__all' ]
}

@test "pod memory panel draws the memory limit as a dashed series for the selected namespace" {
  run jq -r '.panels[] | select(.title == "Pod memory working set") | .targets[].expr' "$DASH"
  [ "$status" -eq 0 ]
  [[ "$output" == *'kube_pod_container_resource_limits{resource="memory", namespace=~"$namespace"}'* ]] || false
  [[ "$output" == *'container_memory_working_set_bytes{container!="", namespace=~"$namespace"}'* ]] || false

  run jq -r '.panels[] | select(.title == "Pod memory working set") | .fieldConfig.overrides[].properties[] | select(.id == "custom.lineStyle") | .value.dash | length' "$DASH"
  [ "$status" -eq 0 ]
  [ "$output" -gt 0 ]
}

@test "every pod panel filters by the namespace variable" {
  run jq -r '.panels[] | select(.title != "Pod Count by Namespace") | select([.targets[].expr | contains("$namespace")] | all | not) | .title' "$DASH"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}
