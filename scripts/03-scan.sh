#!/usr/bin/env bash
# Runs Trivy against the image and the application sources, and generates an SBOM.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

require_cmd docker

if [[ ! -S "$DOCKER_SOCK" ]]; then
  if [[ -n "${PREFIX:-}" && -S "$PREFIX/var/run/docker.sock" ]]; then
    DOCKER_SOCK="$PREFIX/var/run/docker.sock"
  else
    die "socket do Docker não encontrado em $DOCKER_SOCK (defina DOCKER_SOCK)"
  fi
fi

docker image inspect "$IMAGE" >/dev/null 2>&1 || die "imagem não encontrada localmente: $IMAGE"
mkdir -p "$TRIVY_CACHE_DIR"

DOCKER_GID="$(stat -c '%g' "$DOCKER_SOCK" 2>/dev/null || stat -f '%g' "$DOCKER_SOCK" 2>/dev/null || echo 0)"
TRIVY_ARGS=(
  --rm
  --user "$(id -u):$(id -g)"
  --group-add "$DOCKER_GID"
  -e HOME=/tmp
  -v "$DOCKER_SOCK":/var/run/docker.sock
  -v "$REPORTS_DIR":/reports
  -v "$TRIVY_CACHE_DIR":/cache
  -v "$APP_DIR":/src:ro
  "$TRIVY_IMAGE"
)

run_trivy() {
  docker run "${TRIVY_ARGS[@]}" "$@"
}

IGNORE_UNFIXED=()
if is_true "$TRIVY_IGNORE_UNFIXED"; then
  IGNORE_UNFIXED=(--ignore-unfixed)
fi

log "escaneando a imagem $IMAGE (gate: $SECURITY_GATE, severidades: $TRIVY_SEVERITY)"
set +e
run_trivy image \
  --cache-dir /cache \
  --severity "$TRIVY_SEVERITY" \
  "${IGNORE_UNFIXED[@]}" \
  --exit-code 1 \
  --format table \
  --output /reports/trivy-image.txt \
  "$IMAGE"
image_status=$?
set -e

log "gerando relatório JSON e SBOM CycloneDX"
run_trivy image --cache-dir /cache --format json --output /reports/trivy-image.json "$IMAGE"
run_trivy image --cache-dir /cache --format cyclonedx --output /reports/sbom.cdx.json "$IMAGE"

# Dependency vulnerabilities are already covered by the image scan (the fat
# JAR is scanned). Scanning vulns in sources makes Trivy resolve POMs from
# Maven Central, which is slow and can hit rate limits, so only secrets are
# checked here.
log "escaneando secrets nos fontes"
set +e
run_trivy fs \
  --cache-dir /cache \
  --scanners secret \
  --skip-files '**/pom.xml' \
  --skip-dirs '**/target/**' \
  --skip-dirs '**/.git/**' \
  --exit-code 1 \
  --format table \
  --output /reports/trivy-fs.txt \
  /src
fs_status=$?
set -e

# JSON do scan de secrets (sem valores) para o resumo do Actions (gh-summary.sh).
run_trivy fs \
  --cache-dir /cache \
  --scanners secret \
  --skip-files '**/pom.xml' \
  --skip-dirs '**/target/**' \
  --skip-dirs '**/.git/**' \
  --format json \
  --output /reports/trivy-fs.json \
  /src

if [[ $image_status -ne 0 || $fs_status -ne 0 ]]; then
  if [[ "$SECURITY_GATE" == "enforce" ]]; then
    die "gate de segurança bloqueou a imagem (image=$image_status fs=$fs_status). Veja $REPORTS_DIR/trivy-*.txt"
  fi
  warn "gate de segurança reportou achados, mas SECURITY_GATE=$SECURITY_GATE (image=$image_status fs=$fs_status)"
fi

log "scan concluído: $REPORTS_DIR/trivy-image.txt, trivy-fs.txt, sbom.cdx.json"
