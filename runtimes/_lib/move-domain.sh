#!/usr/bin/env bash
set -euo pipefail

# Move a local lab's hostnames from one domain suffix to another, in place.
# Every Ingress, Traefik IngressRoute and cert-manager Certificate naming a host
# under <old> is rewritten to <new>, the platform's Prometheus and Alertmanager
# get their externalUrl under <new>, then the cluster record points every URL
# and check at <new>. Helm installs read the record, so upgrades keep <new>.
# Running it again after a move that stopped partway finishes the move.
# Usage: move-domain.sh <cluster> <old-suffix> <new-suffix>

CLUSTER_NAME="$1"
OLD="$2"
NEW="$3"
MONITORING_NS="${MONITORING_NAMESPACE:-monitoring}"

# shellcheck source=docker.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/docker.sh"
# shellcheck source=kubeconfig.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/kubeconfig.sh"
# shellcheck source=outputs.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/outputs.sh"

# The suffixes as sed patterns: their dots match only dots.
old_re="$(printf '%s' "$OLD" | sed 's/\./\\./g')"
new_re="$(printf '%s' "$NEW" | sed 's/\./\\./g')"

# rewrite_hosts replaces ".<old>" with ".<new>" wherever it ends a hostname,
# so a longer name that merely starts with <old> is left alone. When <new> ends
# with <old> (lab.example.com after example.com), a name already under <new> is
# also under <old>, and a second run would add <new>'s extra labels again, so
# their suffix is parked as a token with "@" (never part of a hostname) while
# the old suffix is replaced.
rewrite_hosts() {
  local park='@move-domain-new@'
  case "$NEW" in
    *".$OLD")
      sed -e "s/\.${new_re}\([^A-Za-z0-9.-]\)/${park}\1/g" -e "s/\.${new_re}\$/${park}/" \
        -e "s/\.${old_re}\([^A-Za-z0-9.-]\)/.${NEW}\1/g" -e "s/\.${old_re}\$/.${NEW}/" \
        -e "s/${park}/.${NEW}/g"
      ;;
    *)
      sed -e "s/\.${old_re}\([^A-Za-z0-9.-]\)/.${NEW}\1/g" -e "s/\.${old_re}\$/.${NEW}/"
      ;;
  esac
}

# strip_server_fields drops the metadata the API server sets. kubectl replace
# copies the object it sends into an existing last-applied annotation, and a
# later kubectl apply rejects an annotation that pins resourceVersion.
strip_server_fields() {
  sed -e '/^  resourceVersion:/d' -e '/^  uid:/d' \
    -e '/^  creationTimestamp:/d' -e '/^  generation:/d'
}

# move_kind rewrites every resource of <kind> that names a host under <old>
# and is not moved yet. A kind the cluster does not serve (its CRD is not
# installed) is skipped.
move_kind() {
  local kind="$1" list ns name manifest moved
  list="$(kubectl get "$kind" -A \
    -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' 2>/dev/null)" || return 0
  while read -r ns name; do
    [ -n "$name" ] || continue
    manifest="$(kubectl get "$kind" -n "$ns" "$name" -o yaml)"
    case "$manifest" in
      *".$OLD"*) ;;
      *) continue ;;
    esac
    moved="$(printf '%s\n' "$manifest" | rewrite_hosts)"
    [ "$moved" != "$manifest" ] || continue
    printf '%s\n' "$moved" | strip_server_fields | kubectl replace -f - >/dev/null
    echo "  ${kind%%.*} ${ns}/${name}"
  done <<EOF
$list
EOF
}

# set_external_url points the externalUrl of the platform's Prometheus or
# Alertmanager at its hostname under <new>. It sets the whole URL rather than
# rewriting the old one, because labs built before the URL followed the domain
# suffix hold a Service address or a fixed default there. A lab without the
# monitoring stack has neither object and is skipped.
set_external_url() {
  local kind="$1" name="$2" host="$3" url
  kubectl get "$kind" -n "$MONITORING_NS" "$name" >/dev/null 2>&1 || return 0
  url="http://${host}.${url_suffix}"
  kubectl patch "$kind" -n "$MONITORING_NS" "$name" --type merge \
    -p "{\"spec\":{\"externalUrl\":\"${url}\"}}" >/dev/null
  echo "  ${kind%%.*} ${MONITORING_NS}/${name} (externalUrl ${url})"
}

http="$(record_value "$CLUSTER_NAME" HTTP_PORT)"
https="$(record_value "$CLUSTER_NAME" HTTPS_PORT)"
# Browser URLs carry the ingress port when it is not 80.
url_suffix="$NEW"
[ "${http:-80}" = 80 ] || url_suffix="${NEW}:${http}"

echo "Moving the hostnames of '$CLUSTER_NAME' from *.${OLD} to *.${NEW}..."
move_kind ingresses
move_kind ingressroutes.traefik.io
move_kind certificates.cert-manager.io
# Prometheus and Alertmanager put their externalUrl in every alert's links.
set_external_url prometheuses.monitoring.coreos.com prometheus-kube-prometheus-prometheus prometheus
set_external_url alertmanagers.monitoring.coreos.com prometheus-kube-prometheus-alertmanager alertmanager

write_record "$CLUSTER_NAME" "${http:-80}" "${https:-443}" "$NEW"
refresh_outputs "$CLUSTER_NAME"
echo "Lab URLs now end in .${NEW}."
