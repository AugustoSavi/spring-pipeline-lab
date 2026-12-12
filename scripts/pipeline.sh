#!/usr/bin/env bash
# End-to-end pipeline: preflight -> tests -> build -> scan -> publish -> deploy.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

NO_DEPLOY=false
NO_PUBLISH=false
SKIP_TESTS=false
SKIP_SCAN=false
RELEASE_EXPLICIT=false

usage() {
  cat <<'EOF'
Uso: pipeline.sh [opções]

  --no-deploy          para depois do publish
  --no-publish         não publica a imagem (mantém local)
  --skip-tests         não executa o Maven
  --skip-scan          não executa o Trivy
  --tag TAG            sobrescreve IMAGE_TAG (default: git/GITHUB_SHA)
  --track blue|green   label/imagem da trilha blue/green
  --promote            aponta o spring-router para a trilha
  --chart PATH         chart spring-app (obrigatório p/ deploy:
                       --chart ou HELM_CHART; sem default de monorepo)
  --router-chart PATH  chart spring-router (obrigatório p/ --promote:
                       --router-chart ou ROUTER_CHART)
  --values PATH        values extra do app
  --namespace NS       namespace (default: apps)
  --release NAME       release do app (default: ${APP_NAME}[-track],
                       APP_NAME default spring-app)
  -h, --help           esta ajuda

Variáveis principais: APP_DIR, IMAGE_REPO, PLATFORM, REPORTS_DIR,
MAVEN_IMAGE, TRIVY_IMAGE, SECURITY_GATE, SSH_HOST, SSH_PORT, SSH_USER,
K3S_BIN, KUBECONFIG_REMOTE, API_LOCAL_PORT, HELM_CHART, ROUTER_CHART,
APP_NAME.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-deploy) NO_DEPLOY=true ;;
    --no-publish) NO_PUBLISH=true ;;
    --skip-tests) SKIP_TESTS=true ;;
    --skip-scan) SKIP_SCAN=true ;;
    --tag) IMAGE_TAG="${2:?--tag exige um valor}"; shift ;;
    --track) TRACK="${2:?--track exige blue|green}"; shift ;;
    --promote) PROMOTE=true ;;
    --chart) HELM_CHART="${2:?--chart exige um caminho}"; shift ;;
    --router-chart) ROUTER_CHART="${2:?--router-chart exige um caminho}"; shift ;;
    --values) VALUES_FILE="${2:?--values exige um caminho}"; shift ;;
    --namespace) NAMESPACE="${2:?--namespace exige um valor}"; shift ;;
    --release) RELEASE="${2:?--release exige um valor}"; RELEASE_EXPLICIT=true; shift ;;
    -h | --help) usage; exit 0 ;;
    *) echo "opção desconhecida: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

export NO_DEPLOY NO_PUBLISH SKIP_TESTS SKIP_SCAN
export IMAGE_TAG="${IMAGE_TAG:-}"
export TRACK="${TRACK:-}"
export PROMOTE="${PROMOTE:-false}"

source "$SCRIPT_DIR/lib.sh"

# Sem default de monorepo: cada repo é clonado separadamente, então os
# caminhos dos charts vêm do workflow (--chart/--router-chart ou
# HELM_CHART/ROUTER_CHART). Falhar cedo evita build/teste à toa.
if [[ -z "$HELM_CHART" && "$NO_DEPLOY" == false ]]; then
  die "defina o chart da aplicação com --chart PATH ou HELM_CHART=PATH (deploy)"
fi
if [[ -z "$ROUTER_CHART" && "$PROMOTE" == true ]]; then
  die "defina o chart do router com --router-chart PATH ou ROUTER_CHART=PATH (--promote)"
fi
if [[ -n "$TRACK" && "$RELEASE_EXPLICIT" == false ]]; then
  RELEASE="${APP_NAME}-${TRACK}"
fi
HELM_CHART="${HELM_CHART:-}"
ROUTER_CHART="${ROUTER_CHART:-}"
export HELM_CHART ROUTER_CHART RELEASE

START_TS="$(date +%s)"
STATUS="sucesso"

summary() {
  local code=$?
  local elapsed=$(( $(date +%s) - START_TS ))
  if [[ $code -ne 0 ]]; then
    STATUS="falha (exit $code)"
  fi
  mkdir -p "$REPORTS_DIR"
  {
    echo "# Pipeline Spring"
    echo
    echo "- imagem: \`$IMAGE\`"
    echo "- plataforma: \`$PLATFORM\`"
    echo "- track: \`${TRACK:-standalone}\`"
    echo "- release: \`$RELEASE\`"
    echo "- status: **$STATUS**"
    echo "- duração: ${elapsed}s"
    echo "- relatórios: \`$REPORTS_DIR\`"
    echo
    echo "## Etapas"
    echo
    printf -- '- testes: %s\n' "$([[ "$SKIP_TESTS" == true ]] && echo ignorado || echo executado)"
    printf -- '- build: executado\n'
    printf -- '- scan: %s\n' "$([[ "$SKIP_SCAN" == true ]] && echo ignorado || echo executado)"
    printf -- '- publish: %s\n' "$([[ "$NO_PUBLISH" == true ]] && echo ignorado || echo executado)"
    printf -- '- deploy: %s\n' "$([[ "$NO_DEPLOY" == true ]] && echo ignorado || echo executado)"
  } >"$REPORTS_DIR/summary.md"
}
trap summary EXIT

run_step() {
  local name="$1"
  shift
  log "== $name =="
  "$@"
}

run_step "preflight" "$SCRIPT_DIR/00-preflight.sh"

if [[ "$SKIP_TESTS" == false ]]; then
  run_step "testes Maven" "$SCRIPT_DIR/01-test.sh"
fi

run_step "build da imagem" "$SCRIPT_DIR/02-build.sh"

if [[ "$SKIP_SCAN" == false ]]; then
  run_step "scan de segurança" "$SCRIPT_DIR/03-scan.sh"
fi

if [[ "$NO_PUBLISH" == false ]]; then
  run_step "publicação no registry" "$SCRIPT_DIR/04-publish.sh"
fi

if [[ "$NO_DEPLOY" == false ]]; then
  run_step "deploy no k3s" "$SCRIPT_DIR/05-deploy.sh"
fi

log "pipeline concluído: $IMAGE"
log "resumo: $REPORTS_DIR/summary.md"
