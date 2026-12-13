#!/usr/bin/env bash
# Shared configuration and helpers for the Spring pipeline.
# This file is sourced by the numbered scripts; it must not execute steps.

set -euo pipefail

log() {
  printf '\033[1;34m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*" >&2
}

warn() {
  printf '\033[1;33m[%s] AVISO:\033[0m %s\n' "$(date +%H:%M:%S)" "$*" >&2
}

die() {
  printf '\033[1;31m[%s] ERRO:\033[0m %s\n' "$(date +%H:%M:%S)" "$*" >&2
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "comando não encontrado: $1"
}

is_true() {
  case "${1:-}" in
    1 | true | TRUE | yes | YES | on | ON) return 0 ;;
    *) return 1 ;;
  esac
}

PIPELINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

APP_DIR="${APP_DIR:-$PWD}"
[[ -d "$APP_DIR" ]] || die "APP_DIR não existe: $APP_DIR"
APP_DIR="$(cd "$APP_DIR" && pwd)"

if [[ -z "${IMAGE_TAG:-}" ]]; then
  if [[ -n "${GITHUB_SHA:-}" ]]; then
    IMAGE_TAG="${GITHUB_SHA:0:12}"
  else
    IMAGE_TAG="$(git -C "$APP_DIR" rev-parse --short=12 HEAD 2>/dev/null || date +%Y%m%d%H%M%S)"
  fi
fi

# Defaults abaixo são do app demo (spring-app). Ao reusar o pipeline para
# outra aplicação, defina IMAGE_REPO (e APP_NAME/RELEASE no deploy).
IMAGE_REPO="${IMAGE_REPO:-localhost:5000/spring-app}"
IMAGE_TITLE="${IMAGE_TITLE:-$(basename "$IMAGE_REPO")}"
IMAGE="${IMAGE_REPO}:${IMAGE_TAG}"
PLATFORM="${PLATFORM:-linux/arm64}"

REPORTS_DIR="${REPORTS_DIR:-$PWD/reports}"
mkdir -p "$REPORTS_DIR"
REPORTS_DIR="$(cd "$REPORTS_DIR" && pwd)"

MAVEN_IMAGE="${MAVEN_IMAGE:-maven:3.9-eclipse-temurin-21}"
MAVEN_CACHE_DIR="${MAVEN_CACHE_DIR:-$HOME/.m2}"
# Settings do Maven usados no teste (mirror do Maven Central). Default é a
# cópia deste repo; aponte MAVEN_SETTINGS para outro arquivo para customizar.
MAVEN_SETTINGS="${MAVEN_SETTINGS:-$PIPELINE_DIR/scripts/maven-settings.xml}"

TRIVY_IMAGE="${TRIVY_IMAGE:-aquasec/trivy:0.77.0}"
TRIVY_CACHE_DIR="${TRIVY_CACHE_DIR:-$PWD/.trivy-cache}"
TRIVY_SEVERITY="${TRIVY_SEVERITY:-HIGH,CRITICAL}"
TRIVY_IGNORE_UNFIXED="${TRIVY_IGNORE_UNFIXED:-false}"
SECURITY_GATE="${SECURITY_GATE:-enforce}"

DOCKER_SOCK="${DOCKER_SOCK:-/var/run/docker.sock}"

SSH_HOST="${SSH_HOST:-galaxy-a50}"
SSH_PORT="${SSH_PORT:-8022}"
SSH_USER="${SSH_USER:-u0_a260}"
K3S_BIN="${K3S_BIN:-/data/k3s/bin/k3s}"
KUBECONFIG_REMOTE="${KUBECONFIG_REMOTE:-/data/k3s/kubeconfig.yaml}"
API_LOCAL_PORT="${API_LOCAL_PORT:-16443}"

HELM_CHART="${HELM_CHART:-}"
# Versão obrigatória quando HELM_CHART/ROUTER_CHART = oci://... (charts no Zot).
HELM_CHART_VERSION="${HELM_CHART_VERSION:-}"
ROUTER_CHART_VERSION="${ROUTER_CHART_VERSION:-}"
# Zot is plain HTTP (LAN/tailnet only): Helm OCI refs need --plain-http.
OCI_PLAIN_HTTP="${OCI_PLAIN_HTTP:-true}"
HELM_TIMEOUT="${HELM_TIMEOUT:-420s}"
NAMESPACE="${NAMESPACE:-apps}"
RELEASE="${RELEASE:-spring-app}"
TRACK="${TRACK:-}"
VALUES_FILE="${VALUES_FILE:-}"
PROMOTE="${PROMOTE:-false}"
# true (default): 05-deploy.sh implanta a release da app.
# false: só o promote do router (modo --promote-only do pipeline.sh).
DEPLOY_APP="${DEPLOY_APP:-true}"
ROUTER_CHART="${ROUTER_CHART:-}"
ROUTER_RELEASE="${ROUTER_RELEASE:-spring-router}"
APP_NAME="${APP_NAME:-spring-app}"
# Ajuste de HPA (06-hpa.sh / pipeline.sh --hpa-only). Vazios/0 = manter o atual
# (exceto o mínimo, que é obrigatório no modo hpa).
HPA_MIN_REPLICAS="${HPA_MIN_REPLICAS:-}"
HPA_MAX_REPLICAS="${HPA_MAX_REPLICAS:-}"
HPA_TARGET_CPU="${HPA_TARGET_CPU:-}"
# Teste de carga k6 (07-load-test.sh / pipeline.sh --load-only). Não
# implanta nem altera o HPA: só gera evidência (k6 + snapshots + relatório).
# O cenário k6 NÃO mora neste repo: LOAD_TEST_SCRIPT (obrigatório no modo
# load-only) aponta para o script de um repo externo de cenários (ex.:
# k6-app-ping-lab, k6-payment-api-lab), via --load-script ou env.
# LOAD_TEST_EXTRA_ENV: linhas KEY=VALUE repassadas como k6 --env extras.
LOAD_TEST_SCRIPT="${LOAD_TEST_SCRIPT:-}"
LOAD_TEST_EXTRA_ENV="${LOAD_TEST_EXTRA_ENV:-}"
LOAD_TEST_WHOAMI_PATH="${LOAD_TEST_WHOAMI_PATH:-/whoami}"
LOAD_TEST_URL="${LOAD_TEST_URL:-http://galaxy-a50:30081}"
LOAD_TEST_DURATION="${LOAD_TEST_DURATION:-60s}"
LOAD_TEST_RATE="${LOAD_TEST_RATE:-30}"
LOAD_TEST_PREALLOCATED_VUS="${LOAD_TEST_PREALLOCATED_VUS:-50}"
LOAD_TEST_MAX_VUS="${LOAD_TEST_MAX_VUS:-200}"
LOAD_SNAPSHOT_INTERVAL="${LOAD_SNAPSHOT_INTERVAL:-5}"
# Router Service type. Use NodePort to reach the app from any Tailscale device
# (http://galaxy-a50:<port>/ping); ROUTER_NODEPORT pins the port (30000-32767).
ROUTER_SERVICE_TYPE="${ROUTER_SERVICE_TYPE:-NodePort}"
ROUTER_NODEPORT="${ROUTER_NODEPORT:-30080}"

export APP_DIR IMAGE_TAG IMAGE_REPO IMAGE IMAGE_TITLE PLATFORM REPORTS_DIR
export MAVEN_IMAGE MAVEN_CACHE_DIR MAVEN_SETTINGS TRIVY_IMAGE TRIVY_CACHE_DIR
export TRIVY_SEVERITY TRIVY_IGNORE_UNFIXED SECURITY_GATE DOCKER_SOCK
export SSH_HOST SSH_PORT SSH_USER K3S_BIN KUBECONFIG_REMOTE API_LOCAL_PORT
export HELM_CHART HELM_CHART_VERSION ROUTER_CHART_VERSION OCI_PLAIN_HTTP HELM_TIMEOUT NAMESPACE RELEASE TRACK VALUES_FILE PROMOTE DEPLOY_APP
export ROUTER_CHART ROUTER_RELEASE APP_NAME ROUTER_SERVICE_TYPE ROUTER_NODEPORT
export HPA_MIN_REPLICAS HPA_MAX_REPLICAS HPA_TARGET_CPU
export LOAD_TEST_URL LOAD_TEST_DURATION LOAD_TEST_RATE
export LOAD_TEST_PREALLOCATED_VUS LOAD_TEST_MAX_VUS LOAD_SNAPSHOT_INTERVAL
export LOAD_TEST_SCRIPT LOAD_TEST_EXTRA_ENV LOAD_TEST_WHOAMI_PATH
