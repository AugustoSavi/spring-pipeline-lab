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

# Testcontainers (testes de integração que sobem MariaDB/Redis reais):
# o container Maven precisa enxergar o daemon do host. Sem o mount do
# socket, esses testes falham com "Could not find a valid Docker
# environment" (NoSuchFile /var/run/docker.sock) — foi o caso de todos
# os runs de Build da payment-api no GitHub Actions. Os containers do
# Testcontainers são siblings (criados pelo daemon do host), então o
# host alcançável de dentro do Maven é o gateway da rede bridge.
if [[ -S /var/run/docker.sock ]]; then
  DOCKER_ARGS+=(-v /var/run/docker.sock:/var/run/docker.sock
                --group-add "$(stat -c %g /var/run/docker.sock)")
  BRIDGE_GW="$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null || true)"
  if [[ -n "$BRIDGE_GW" ]]; then
    DOCKER_ARGS+=(-e TESTCONTAINERS_HOST_OVERRIDE="$BRIDGE_GW")
  fi
  # Daemon novo (API >= 1.44, ex. Docker 29) recusa o cliente antigo do
  # docker-java/Testcontainers; fixa api.version=1.44 quando suportado.
  SERVER_API="$(docker version --format '{{.Server.APIVersion}}' 2>/dev/null || true)"
  if [[ -n "$SERVER_API" && "$(printf '1.44\n%s\n' "$SERVER_API" | sort -V | head -n1)" == "1.44" ]]; then
    MVN_ARGS+=(-Dapi.version=1.44)
  fi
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
