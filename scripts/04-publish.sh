#!/usr/bin/env bash
# Publishes the already-scanned image to the registry.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

require_cmd docker
docker image inspect "$IMAGE" >/dev/null 2>&1 || die "imagem não encontrada localmente: $IMAGE"

if [[ "$IMAGE_REPO" != localhost:* && "$IMAGE_REPO" != 127.0.0.1:* ]]; then
  warn "se $IMAGE_REPO for HTTP inseguro, configure insecure-registries no daemon Docker"
fi

log "publicando $IMAGE"
docker push "$IMAGE" 2>&1 | tee "$REPORTS_DIR/docker-push.log"

digest="$(docker image inspect "$IMAGE" --format '{{if .RepoDigests}}{{index .RepoDigests 0}}{{end}}')"
if [[ -n "$digest" ]]; then
  printf '%s\n' "$digest" >"$REPORTS_DIR/image-digest.txt"
  log "digest: $digest"
fi

log "imagem publicada"
