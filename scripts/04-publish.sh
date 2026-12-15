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
# O push vai pelo túnel SSH/Tailscale até o Zot no Galaxy: um blob grande
# pode travar e o Zot devolve i/o timeout (500) após ~60s no meio do
# upload (observado no log do Zot em 2026-12-14). Retry reaproveita os
# blobs já enviados (HEAD 200 no registry) e publica só o que faltou.
push_status=1
for attempt in 1 2 3; do
  set +e
  docker push "$IMAGE" 2>&1 | tee "$REPORTS_DIR/docker-push.log"
  push_status=${PIPESTATUS[0]}
  set -e
  [[ $push_status -eq 0 ]] && break
  if [[ $attempt -lt 3 ]]; then
    delay=$((attempt * 15))
    warn "docker push falhou (tentativa $attempt/3); nova tentativa em ${delay}s"
    sleep "$delay"
  fi
done
[[ $push_status -eq 0 ]] || die "docker push falhou (log: $REPORTS_DIR/docker-push.log)"

digest="$(docker image inspect "$IMAGE" --format '{{if .RepoDigests}}{{index .RepoDigests 0}}{{end}}')"
if [[ -n "$digest" ]]; then
  printf '%s\n' "$digest" >"$REPORTS_DIR/image-digest.txt"
  log "digest: $digest"
fi

log "imagem publicada"
