#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# runtimes/_lib/move-domain.sh moves a lab's hostnames to another domain suffix
# in place: resources naming a host under the old suffix are rewritten, the
# rest are left untouched, and the cluster record takes the new suffix.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  STATE="$STUB_DIR/state"
  mkdir -p "$STATE"
  export STATE
  export SNOWOPS_HOME="$STUB_DIR/snowops"
  mkdir -p "$SNOWOPS_HOME/clusters"
  printf 'HTTP_PORT=8080\nHTTPS_PORT=8443\nDOMAIN_SUFFIX=k3d.local\n' >"$SNOWOPS_HOME/clusters/lab.env"

  cat >"$STATE/monitoring-grafana.yaml" <<'EOF'
metadata:
  creationTimestamp: "2026-09-11T11:45:18Z"
  generation: 1
  name: grafana
  resourceVersion: "736"
  uid: 877f651b-32e0-47d2-8617-845bf3cd18e5
  annotations:
    note: http://grafana.k3d.local:8080/login
spec:
  rules:
    - host: grafana.k3d.local
    - host: grafana.k3d.localdomain
EOF
  cat >"$STATE/apps-go-api.yaml" <<'EOF'
spec:
  rules:
    - host: go-api.example.com
EOF
  cat >"$STATE/kube-system-traefik-dashboard.yaml" <<'EOF'
spec:
  routes:
    - match: Host(`traefik.k3d.local`)
EOF

  # What labs built before the externalUrls followed the domain suffix hold:
  # a fixed default for Prometheus, the Service address for Alertmanager.
  cat >"$STATE/monitoring-prometheus-kube-prometheus-prometheus.yaml" <<'EOF'
spec:
  externalUrl: http://prometheus.snowops.localhost/
EOF
  cat >"$STATE/monitoring-prometheus-kube-prometheus-alertmanager.yaml" <<'EOF'
spec:
  externalUrl: http://prometheus-kube-prometheus-alertmanager.monitoring:9093
EOF

  # kubectl lists and prints the fixtures above; the Certificate CRD is absent.
  # replace records what it was given and stores it as the object, so a second
  # run sees the first one's result; it fails for the object named in
  # FAIL_REPLACE. patch records its arguments.
  cat >"$STUB_BIN/kubectl" <<'EOF'
#!/usr/bin/env bash
case "$1 $2 $3" in
  "get ingresses -A") printf 'monitoring grafana\napps go-api\n' ;;
  "get ingressroutes.traefik.io -A") printf 'kube-system traefik-dashboard\n' ;;
  "get certificates.cert-manager.io -A") echo "error: the server doesn't have a resource type" >&2; exit 1 ;;
  "get "*" -n") printf '%s' "$4-$5" >"$STATE/last" && cat "$STATE/$4-$5.yaml" ;;
  "replace -f -")
    obj="$(cat "$STATE/last")"
    if [ "$obj" = "${FAIL_REPLACE:-}" ]; then
      echo "Unable to connect to the server: connection refused" >&2
      exit 1
    fi
    cat >"$STATE/$obj.new"
    { cat "$STATE/$obj.new"; echo ---; } >>"$STATE/replaced"
    mv "$STATE/$obj.new" "$STATE/$obj.yaml"
    ;;
  "patch "*) echo "$*" >>"$STATE/patched" ;;
esac
EOF
  chmod +x "$STUB_BIN/kubectl"
}

teardown() {
  stub_teardown
}

@test "move-domain rewrites hosts under the old suffix and records the new one" {
  run bash "$ROOT/runtimes/_lib/move-domain.sh" lab k3d.local lab.localhost
  [ "$status" -eq 0 ]
  grep -q "host: grafana.lab.localhost$" "$STATE/replaced"
  grep -q "http://grafana.lab.localhost:8080/login" "$STATE/replaced"
  grep -q 'Host(`traefik.lab.localhost`)' "$STATE/replaced"
  grep -qx "HTTP_PORT=8080" "$SNOWOPS_HOME/clusters/lab.env"
  grep -qx "DOMAIN_SUFFIX=lab.localhost" "$SNOWOPS_HOME/clusters/lab.env"
}

# Alert links come from the externalUrl of Prometheus and Alertmanager, so a
# moved lab's alerts must name the new hostnames too, whatever the old
# externalUrl held.
@test "move-domain sets the alert links of Prometheus and Alertmanager from their old values" {
  run bash "$ROOT/runtimes/_lib/move-domain.sh" lab k3d.local lab.192.0.2.10.sslip.io
  [ "$status" -eq 0 ]
  grep -q '^patch prometheuses.monitoring.coreos.com -n monitoring prometheus-kube-prometheus-prometheus .*"externalUrl":"http://prometheus.lab.192.0.2.10.sslip.io:8080"' "$STATE/patched"
  grep -q '^patch alertmanagers.monitoring.coreos.com -n monitoring prometheus-kube-prometheus-alertmanager .*"externalUrl":"http://alertmanager.lab.192.0.2.10.sslip.io:8080"' "$STATE/patched"
  [[ "$output" == *"prometheuses monitoring/prometheus-kube-prometheus-prometheus"* ]] || false
}

@test "move-domain leaves out the port of a lab on port 80 and skips a lab without monitoring" {
  printf 'HTTP_PORT=80\nHTTPS_PORT=443\nDOMAIN_SUFFIX=k3d.local\n' >"$SNOWOPS_HOME/clusters/lab.env"
  rm "$STATE/monitoring-prometheus-kube-prometheus-alertmanager.yaml"
  run bash "$ROOT/runtimes/_lib/move-domain.sh" lab k3d.local lab.localhost
  [ "$status" -eq 0 ]
  grep -q '"externalUrl":"http://prometheus.lab.localhost"' "$STATE/patched"
  ! grep -q alertmanager "$STATE/patched"
}

# The record is written last, so a move that stops partway is retried with the
# same old suffix. When the new suffix ends with the old one, the retry must
# not add the new suffix's labels to names the first run already moved.
@test "move-domain run again after a failed move moves every name once" {
  FAIL_REPLACE=kube-system-traefik-dashboard \
    run bash "$ROOT/runtimes/_lib/move-domain.sh" lab k3d.local lab.k3d.local
  [ "$status" -ne 0 ]
  grep -qx "DOMAIN_SUFFIX=k3d.local" "$SNOWOPS_HOME/clusters/lab.env"
  grep -q "host: grafana.lab.k3d.local$" "$STATE/monitoring-grafana.yaml"

  run bash "$ROOT/runtimes/_lib/move-domain.sh" lab k3d.local lab.k3d.local
  [ "$status" -eq 0 ]
  [[ "$output" != *"ingresses monitoring/grafana"* ]] || false
  [[ "$output" == *"ingressroutes kube-system/traefik-dashboard"* ]] || false
  run bash "$ROOT/runtimes/_lib/move-domain.sh" lab k3d.local lab.k3d.local
  [ "$status" -eq 0 ]
  grep -q "host: grafana.lab.k3d.local$" "$STATE/monitoring-grafana.yaml"
  grep -q "http://grafana.lab.k3d.local:8080/login" "$STATE/monitoring-grafana.yaml"
  grep -q "host: grafana.k3d.localdomain$" "$STATE/monitoring-grafana.yaml"
  grep -q 'Host(`traefik.lab.k3d.local`)' "$STATE/kube-system-traefik-dashboard.yaml"
  ! grep -rq "lab\.lab\." "$STATE"
  grep -qx "DOMAIN_SUFFIX=lab.k3d.local" "$SNOWOPS_HOME/clusters/lab.env"
}

# The other way round, names under the old suffix are also under the new one;
# they still move.
@test "move-domain moves names to a suffix the old one ends with" {
  printf 'HTTP_PORT=8080\nHTTPS_PORT=8443\nDOMAIN_SUFFIX=lab.k3d.local\n' >"$SNOWOPS_HOME/clusters/lab.env"
  sed -i.bak 's/k3d\.local/lab.k3d.local/' "$STATE/monitoring-grafana.yaml"
  run bash "$ROOT/runtimes/_lib/move-domain.sh" lab lab.k3d.local k3d.local
  [ "$status" -eq 0 ]
  grep -q "host: grafana.k3d.local$" "$STATE/monitoring-grafana.yaml"
  ! grep -Eq "lab\.k3d\.local(:|/|$)" "$STATE/monitoring-grafana.yaml"
}

@test "move-domain leaves other names and other resources alone" {
  run bash "$ROOT/runtimes/_lib/move-domain.sh" lab k3d.local lab.localhost
  [ "$status" -eq 0 ]
  grep -q "host: grafana.k3d.localdomain" "$STATE/replaced"
  ! grep -q "go-api" "$STATE/replaced"
  [[ "$output" != *"apps/go-api"* ]] || false
}

@test "move-domain sends no server-set metadata, so a later kubectl apply still works" {
  run bash "$ROOT/runtimes/_lib/move-domain.sh" lab k3d.local lab.localhost
  [ "$status" -eq 0 ]
  grep -q "^  name: grafana$" "$STATE/replaced"
  ! grep -Eq "^  (resourceVersion|uid|creationTimestamp|generation):" "$STATE/replaced"
}

@test "move-domain moves the domain suffix in the lab's outputs too" {
  state_dir="$SNOWOPS_HOME/state/lab"
  mkdir -p "$state_dir"
  printf 'KUBECONFIG=%s/kubeconfig\nKUBE_CONTEXT=k3d-lab\nHTTP_PORT=8080\nDOMAIN_SUFFIX=k3d.local\n' "$state_dir" >"$state_dir/outputs.env"
  run bash "$ROOT/runtimes/_lib/move-domain.sh" lab k3d.local lab.localhost
  [ "$status" -eq 0 ]
  grep -qx "DOMAIN_SUFFIX=lab.localhost" "$state_dir/outputs.env"
  grep -qx "KUBE_CONTEXT=k3d-lab" "$state_dir/outputs.env"
}
