#!/usr/bin/env bash
# Runs the Maven test suite inside a container. No JDK/Maven on the host.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

require_cmd docker
[[ -f "$APP_DIR/pom.xml" ]] || die "pom.xml não encontrado em $APP_DIR"
mkdir -p "$MAVEN_CACHE_DIR" "$REPORTS_DIR"

DOCKER_ARGS=(
  --rm
  --user "$(id -u):$(id -g)"
  -e HOME=/tmp
  -e MAVEN_CONFIG=/tmp/.m2
  -v "$APP_DIR":/workspace
  -v "$MAVEN_CACHE_DIR":/cache/m2
  -w /workspace
)
MVN_ARGS=(-B -ntp -Dmaven.repo.local=/cache/m2)
if [[ -n "${MAVEN_SETTINGS:-}" && -f "$MAVEN_SETTINGS" ]]; then
  DOCKER_ARGS+=(-v "$MAVEN_SETTINGS":/tmp/maven-settings.xml:ro)
  MVN_ARGS+=(-s /tmp/maven-settings.xml)
else
  warn "MAVEN_SETTINGS não encontrado ($MAVEN_SETTINGS); usando o repositório Maven padrão"
fi

# O Maven Central devolve HTTP 429 intermitente a partir de IPs de CI
# compartilhados; o mirror (maven-settings.xml) reduz o problema, mas
# mantemos retry com backoff para os casos restantes.
MAX_ATTEMPTS=3
log_file="$REPORTS_DIR/maven-test.log"
: >"$log_file"

log "rodando testes Maven (imagem $MAVEN_IMAGE, tentativas: $MAX_ATTEMPTS)"
status=1
for attempt in $(seq 1 "$MAX_ATTEMPTS"); do
  log "tentativa $attempt/$MAX_ATTEMPTS"
  set +e
  docker run "${DOCKER_ARGS[@]}" "$MAVEN_IMAGE" \
    mvn "${MVN_ARGS[@]}" test 2>&1 | tee -a "$log_file"
  status=${PIPESTATUS[0]}
  set -e
  if [[ $status -eq 0 ]]; then
    break
  fi
  if [[ $attempt -lt $MAX_ATTEMPTS ]]; then
    delay=$((attempt * 15))
    warn "testes Maven falharam (tentativa $attempt); nova tentativa em ${delay}s"
    sleep "$delay"
  fi
done

if [[ $status -ne 0 ]]; then
  die "testes Maven falharam (log: $log_file)"
fi
log "testes Maven aprovados"
