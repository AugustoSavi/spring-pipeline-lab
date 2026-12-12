#!/usr/bin/env bash
# Prints the effective configuration without touching the environment.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

log "pipeline dir: $PIPELINE_DIR"
log "app dir:      $APP_DIR"
log "image:        $IMAGE"
log "platform:     $PLATFORM"
log "reports:      $REPORTS_DIR"
log "security:     gate=$SECURITY_GATE severities=$TRIVY_SEVERITY ignore_unfixed=$TRIVY_IGNORE_UNFIXED"
log "deploy:       ssh=$SSH_USER@$SSH_HOST:$SSH_PORT namespace=$NAMESPACE release=$RELEASE track=${TRACK:-standalone}"
log "helm chart:   ${HELM_CHART:-<not set>}"

for cmd in docker; do
  require_cmd "$cmd"
done

if [[ -n "${HELM_CHART:-}" || -n "${ROUTER_CHART:-}" ]]; then
  require_cmd helm
fi
if [[ -n "${HELM_CHART:-}" ]]; then
  require_cmd ssh
fi

docker version --format 'docker {{.Server.Version}}' >&2
if docker buildx version >/dev/null 2>&1; then
  log "buildx: $(docker buildx version 2>/dev/null | head -n1)"
fi
