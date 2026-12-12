#!/usr/bin/env bash
# Runs the Maven test suite inside a container. No JDK/Maven on the host.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

require_cmd docker
[[ -f "$APP_DIR/pom.xml" ]] || die "pom.xml não encontrado em $APP_DIR"
mkdir -p "$MAVEN_CACHE_DIR"

log "rodando testes Maven (imagem $MAVEN_IMAGE)"
set +e
docker run --rm \
  --user "$(id -u):$(id -g)" \
  -e HOME=/tmp \
  -e MAVEN_CONFIG=/tmp/.m2 \
  -v "$APP_DIR":/workspace \
  -v "$MAVEN_CACHE_DIR":/cache/m2 \
  -w /workspace \
  "$MAVEN_IMAGE" \
  mvn -B -ntp -Dmaven.repo.local=/cache/m2 test 2>&1 | tee "$REPORTS_DIR/maven-test.log"
status=${PIPESTATUS[0]}
set -e

if [[ $status -ne 0 ]]; then
  die "testes Maven falharam (log: $REPORTS_DIR/maven-test.log)"
fi
log "testes Maven aprovados"
