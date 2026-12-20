#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="exec-format-error"
MARK="labfault-$FAULT"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
PROJECT_ROOT="${PROJECT_ROOT:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
# The app's source, with the Dockerfile the release is built from.
SRC_DIR="${APP_SOURCE_DIR:-$PROJECT_ROOT/apps/$DEPLOY}"
PROFILE="${PROFILE:-k3d}"
CLUSTER="${CLUSTER_NAME:-snowops}"
# A plausible next release: the tag carries no hint of what is wrong with it.
RELEASE_TAG="v1.8.4"
MON_NS="${MONITORING_NAMESPACE:-monitoring}"

# shellcheck source=incidents/_lib/render.sh
. "$LIB/render.sh"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

# Guard on the fault itself, not on its record: a record can outlive a hand
# fix, and a guard on it then refuses to inject on a healthy Deployment.
CURRENT_IMAGE="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].image}')"
case "$CURRENT_IMAGE" in
  *:"$RELEASE_TAG")
    echo "Fault already injected - nothing to do."
    exit 0
    ;;
esac

# Everything that can be refused is checked before the lab changes.
if [ ! -f "$SRC_DIR/Dockerfile" ] || ! grep -q '^ARG GOARCH' "$SRC_DIR/Dockerfile"; then
  echo "ERROR: no buildable $DEPLOY source found at $SRC_DIR." >&2
  echo "  This fault builds the app from apps/$DEPLOY/Dockerfile in the project content path; run it from a lab whose project has that app." >&2
  exit 1
fi
case "$PROFILE" in
  k3d | kind) ;;
  *)
    echo "ERROR: this fault loads a locally built image into the cluster, which the $PROFILE runtime cannot do." >&2
    echo "  Use a lab on k3d or kind: labctl start --profile k3d" >&2
    exit 1
    ;;
esac
for tool in docker "$PROFILE"; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "ERROR: $tool is not installed or not on PATH, and this fault needs it to build and load an image." >&2
    exit 1
  }
done

# The architecture of the node the workload runs on, from what its kubelet
# reports. A mixed cluster is judged by the workload's own node.
SELECTOR="$(workload_selector "$NS" "$DEPLOY")"
NODE="$(kubectl -n "$NS" get pods -l "${SELECTOR:-app.kubernetes.io/name=$DEPLOY}" --field-selector=status.phase=Running \
  -o 'jsonpath={.items[0].spec.nodeName}' 2>/dev/null || true)"
NODE_ARCH=""
if [ -n "$NODE" ]; then
  NODE_ARCH="$(kubectl get node "$NODE" -o 'jsonpath={.status.nodeInfo.architecture}' 2>/dev/null || true)"
fi
if [ -z "$NODE_ARCH" ]; then
  NODE_ARCH="$(kubectl get nodes -o 'jsonpath={.items[0].status.nodeInfo.architecture}' 2>/dev/null || true)"
fi
# The other mainstream architecture first; the rest only for a Docker that
# runs that one through emulation (Colima and Docker Desktop register qemu).
case "$NODE_ARCH" in
  amd64) CANDIDATES="arm64 riscv64 ppc64le s390x loong64" ;;
  arm64) CANDIDATES="amd64 riscv64 ppc64le s390x loong64" ;;
  *)
    echo "ERROR: cannot tell which CPU architecture the cluster's nodes use (got '${NODE_ARCH}')." >&2
    echo "  Check the nodes are Ready: kubectl get nodes" >&2
    exit 1
    ;;
esac

# Keep the repository the workload already pulls from, and change only the tag,
# so the new release looks like the next one of the same image.
REPO="$CURRENT_IMAGE"
case "${CURRENT_IMAGE##*:}" in
  */*) : ;;              # "host:5000/repo" - no tag to strip
  "$CURRENT_IMAGE") : ;; # no colon at all
  *) REPO="${CURRENT_IMAGE%:*}" ;;
esac
NEW_IMAGE="${REPO}:${RELEASE_TAG}"
CONTAINER="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].name}')"
REPLICAS="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.replicas}')"

# Arm the paging rule first so the on-call drill measures real detection.
# Tolerate a missing prometheus operator - the fault still works unpaged.
render_rule "$SCRIPT_DIR/alerts/rule.yaml" | kubectl apply -n "$MON_NS" -f - 2>/dev/null ||
  echo "Note: the alert rule could not be installed (a lab without monitoring has none), so this incident does not page. The brief is your alert."

# Record what resolve puts back, before anything changes.
fault_state_save "$FAULT" "original-image=$CURRENT_IMAGE" "replicas=${REPLICAS:-1}" "faulty-image=$NEW_IMAGE"

# A failed build leaves the lab as it was: drop the record and the rule again.
abort() {
  echo "ERROR: $1" >&2
  [ ! -s "$LOG" ] || tail -n 15 "$LOG" >&2
  fault_state_clear "$FAULT"
  kubectl delete prometheusrule "$MARK" labfault-silent -n "$MON_NS" --ignore-not-found >/dev/null 2>&1 || true
  rm -f "$LOG"
  exit 1
}

# Nothing printed here names the fault: build output lists the build argument,
# so it is kept in a log and shown only when the build fails.
echo "Rolling out a new release of $NS/$DEPLOY..."
LOG="$(mktemp "${TMPDIR:-/tmp}/release-build.XXXXXX")"
# The Go compiler cross-compiles the binary; the image metadata stays native,
# which is what a binary copied in from another machine produces.
# A binary the kernel can run, natively or through an emulator, would start
# and show nothing, so each build is started once on the lab's Docker first.
CHOSEN=""
for arch in $CANDIDATES; do
  PROBE="release-check-$arch-$$"
  docker build --build-arg "GOARCH=$arch" --build-arg "VERSION=$RELEASE_TAG" \
    -t "$NEW_IMAGE" "$SRC_DIR" >"$LOG" 2>&1 || abort "building the release image failed."
  # Docker reports a container started before its binary runs, so the probe
  # reads a moment later whether it stopped, and stopped because the kernel
  # refused the binary rather than for any other reason.
  docker run -d --name "$PROBE" "$NEW_IMAGE" >>"$LOG" 2>&1 || true
  sleep "${PROBE_SECONDS:-3}"
  RUNNING="$(docker inspect -f '{{.State.Running}}' "$PROBE" 2>/dev/null || echo false)"
  REFUSED="$(docker logs "$PROBE" 2>&1 | grep -c 'exec format error' || true)"
  docker rm -f "$PROBE" >/dev/null 2>&1 || true
  if [ "$RUNNING" != true ] && [ "${REFUSED:-0}" -gt 0 ]; then
    CHOSEN="$arch"
    break
  fi
done
[ -n "$CHOSEN" ] || abort "this Docker runs every architecture tried through emulation, so a wrong-architecture binary starts instead of failing. The fault cannot be shown on this machine."
# The lab's own image load, as src/engine/deploy.sh does it for every build.
case "$PROFILE" in
  k3d) k3d image import "$NEW_IMAGE" -c "$CLUSTER" >"$LOG" 2>&1 || abort "loading the release image into the cluster failed." ;;
  kind) kind load docker-image "$NEW_IMAGE" --name "$CLUSTER" >"$LOG" 2>&1 || abort "loading the release image into the cluster failed." ;;
esac
rm -f "$LOG"

kubectl -n "$NS" set image "deploy/$DEPLOY" "$CONTAINER=$NEW_IMAGE" >/dev/null

echo "Done. The rollout is in progress."
