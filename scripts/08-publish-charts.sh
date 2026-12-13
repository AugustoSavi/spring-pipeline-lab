#!/usr/bin/env bash
# Publishes the Helm charts (spring-app, spring-router) as OCI artifacts to
# the Zot registry and reads them back to prove availability.
# Requires the registry tunnel already open (ssh -L 5000:127.0.0.1:5000 galaxy-a50)
# or Zot reachable at OCI_REGISTRY. Zot is plain HTTP (LAN/tailnet only).
#
# Env: CHARTS_DIR (required, dir containing spring-app/ and spring-router/),
#      OCI_REGISTRY (default localhost:5000), OCI_CHARTS_PATH (default charts)
set -euo pipefail
source "$(dirname "$0")/lib.sh"

CHARTS_DIR="${CHARTS_DIR:?defina CHARTS_DIR (pai de spring-app/ e spring-router/)}"
OCI_REGISTRY="${OCI_REGISTRY:-localhost:5000}"
OCI_CHARTS_PATH="${OCI_CHARTS_PATH:-charts}"
require_cmd helm
require_cmd python3

PLAIN_HTTP_ARGS=()
is_true "$OCI_PLAIN_HTTP" && PLAIN_HTTP_ARGS=(--plain-http)

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

for chart in spring-app spring-router; do
  dir="$CHARTS_DIR/$chart"
  [[ -d "$dir" ]] || die "chart não encontrado: $dir"
  version="$(python3 -c "import yaml,sys; print(yaml.safe_load(open(sys.argv[1]))['version'])" "$dir/Chart.yaml")"
  log "helm lint $chart $version"
  helm lint "$dir" >/dev/null
  log "helm package $chart"
  helm package "$dir" -d "$TMP_DIR" --version "$version" >/dev/null
  # helm push appends the chart name to the repository path.
  parent="oci://${OCI_REGISTRY}/${OCI_CHARTS_PATH}"
  ref="${parent}/${chart}"
  log "helm push $ref:$version"
  helm push "$TMP_DIR/${chart}-${version}.tgz" "$parent" "${PLAIN_HTTP_ARGS[@]}" | tee "$TMP_DIR/push-${chart}.txt"
  log "verificando via helm show chart (pull do manifesto OCI)"
  helm show chart "$ref" --version "$version" "${PLAIN_HTTP_ARGS[@]}" >/dev/null
  log "OK: $ref:$version"
done
log "charts OCI publicados em oci://${OCI_REGISTRY}/${OCI_CHARTS_PATH}"
