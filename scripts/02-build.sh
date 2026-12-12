#!/usr/bin/env bash
# Builds the application image for the target platform.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

require_cmd docker
[[ -f "$APP_DIR/Dockerfile" ]] || die "Dockerfile não encontrado em $APP_DIR"

LABELS=(
  --label "org.opencontainers.image.title=${IMAGE_TITLE}"
  --label "org.opencontainers.image.revision=${IMAGE_TAG}"
  --label "org.opencontainers.image.source=${GITHUB_SERVER_URL:-local}/${GITHUB_REPOSITORY:-app}"
)

log "construindo $IMAGE para $PLATFORM"
if docker buildx version >/dev/null 2>&1; then
  docker buildx build \
    --platform "$PLATFORM" \
    --tag "$IMAGE" \
    --load \
    "${LABELS[@]}" \
    --file "$APP_DIR/Dockerfile" \
    "$APP_DIR" 2>&1 | tee "$REPORTS_DIR/docker-build.log"
else
  warn "buildx não disponível; usando docker build"
  docker build \
    --platform "$PLATFORM" \
    --tag "$IMAGE" \
    "${LABELS[@]}" \
    --file "$APP_DIR/Dockerfile" \
    "$APP_DIR" 2>&1 | tee "$REPORTS_DIR/docker-build.log"
fi

arch="$(docker image inspect "$IMAGE" --format '{{.Architecture}}')"
log "imagem $IMAGE construída (arch=$arch)"
printf '%s\n' "$IMAGE" >"$REPORTS_DIR/image-ref.txt"
