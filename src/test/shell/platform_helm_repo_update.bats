#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# A bare `helm repo update` refreshes every repository in the user's own Helm
# config, so one unreachable entry there fails the install. Each installer
# refreshes only the repository it adds.

load 'helpers/stub'

setup() {
  stub_setup
  stub_command kubectl curl
  # Stands in for a Helm config holding one dead repository: refreshing all of
  # them fails, refreshing a named one succeeds.
  stub_script helm <<'EOF'
if [ "$*" = "repo update" ]; then
  echo 'Error: failed to fetch https://istio-release.storage.googleapis.com/charts/index.yaml : 403 Forbidden' >&2
  exit 1
fi
exit 0
EOF
  ROOT="$(project_root)"
}

teardown() { stub_teardown; }

@test "installers succeed when another repo in the Helm config is unreachable" {
  for script in \
    platform/ingress/nginx/install.sh \
    platform/ingress/traefik/install.sh \
    platform/security/secrets/sealed-secrets/install.sh \
    platform/security/tls/cert-manager/install.sh \
    platform/security/policy/kyverno/install.sh \
    platform/gitops/argocd/install.sh \
    platform/monitoring/metrics/prometheus/install.sh \
    platform/chaos/chaos-mesh/install.sh \
    src/services/redis/install.sh; do
    run bash "$ROOT/$script"
    [ "$status" -eq 0 ] || {
      echo "$script failed: $output"
      return 1
    }
  done
}

@test "no installer refreshes every Helm repository" {
  run grep -rnE 'helm repo update[[:space:]]*($|[;&|#])' \
    "$ROOT/platform" "$ROOT/src/services" "$ROOT/runtimes" "$ROOT/src/engine"
  [ "$status" -eq 1 ] || {
    echo "bare helm repo update found: $output"
    return 1
  }
}
