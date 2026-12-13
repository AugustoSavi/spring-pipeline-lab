#!/usr/bin/env bash
# End-to-end pipeline: preflight -> tests -> build -> scan -> publish -> deploy.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

NO_DEPLOY=false
NO_PUBLISH=false
SKIP_TESTS=false
SKIP_SCAN=false
RELEASE_EXPLICIT=false
DEPLOY_ONLY=false
PROMOTE_ONLY=false
HPA_ONLY=false
LOAD_ONLY=false
LOAD_TEST_URL="${LOAD_TEST_URL:-}"
LOAD_TEST_DURATION="${LOAD_TEST_DURATION:-}"
LOAD_TEST_RATE="${LOAD_TEST_RATE:-}"
LOAD_TEST_SCRIPT="${LOAD_TEST_SCRIPT:-}"
LOAD_TEST_EXTRA_ENV="${LOAD_TEST_EXTRA_ENV:-}"
HPA_MIN_REPLICAS="${HPA_MIN_REPLICAS:-}"
HPA_MAX_REPLICAS="${HPA_MAX_REPLICAS:-}"
HPA_TARGET_CPU="${HPA_TARGET_CPU:-}"

usage() {
  cat <<'EOF'
Uso: pipeline.sh [opções]

  --no-deploy          para depois do publish
  --no-publish         não publica a imagem (mantém local)
  --skip-tests         não executa o Maven
  --skip-scan          não executa o Trivy
  --deploy-only        só o deploy no k3s de uma imagem já publicada
                       (pula testes, build, scan e publish; use --tag)
  --promote-only       só o promote no router (DEPLOY_APP=false; a app
                       não é reimplantada)
  --hpa-only           só ajusta o HPA da release implantada (sem
                       redeploy; preserva imagem e values atuais)
  --load-only          só teste de carga k6 + snapshots do cluster
                       (sem deploy; gera reports/scale-report.md)
  --load-script PATH   cenário k6 externo (obrigatório no --load-only;
                       ex.: ../k6-payment-api-lab/scenarios/payment-load.js)
  --load-env K=V       env extra p/ o cenário k6 (repetível)
  --load-url URL       URL base do k6 (default: LOAD_TEST_URL)
  --load-duration DUR  sustain do k6, ex.: 60s (default: LOAD_TEST_DURATION)
  --load-rate N        req/s alvo no sustain (default: LOAD_TEST_RATE)
  --min-replicas N     mínimo de pods do HPA p/ --hpa-only (obrigatório)
  --max-replicas N     máximo de pods (default: manter; 0 = manter)
  --target-cpu N       CPU alvo do HPA em % (default: manter; 0 = manter)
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
APP_NAME, HPA_MIN_REPLICAS, HPA_MAX_REPLICAS, HPA_TARGET_CPU,
LOAD_TEST_URL, LOAD_TEST_DURATION, LOAD_TEST_RATE, LOAD_TEST_SCRIPT,
LOAD_TEST_EXTRA_ENV.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-deploy) NO_DEPLOY=true ;;
    --no-publish) NO_PUBLISH=true ;;
    --skip-tests) SKIP_TESTS=true ;;
    --skip-scan) SKIP_SCAN=true ;;
    --deploy-only) DEPLOY_ONLY=true ;;
    --promote-only) PROMOTE_ONLY=true ;;
    --hpa-only) HPA_ONLY=true ;;
    --load-only) LOAD_ONLY=true ;;
    --load-script) LOAD_TEST_SCRIPT="${2:?--load-script exige um caminho}"; shift ;;
    --load-env) LOAD_TEST_EXTRA_ENV="${LOAD_TEST_EXTRA_ENV:+$LOAD_TEST_EXTRA_ENV
}${2:?--load-env exige KEY=VALUE}"; shift ;;
    --load-url) LOAD_TEST_URL="${2:?--load-url exige um valor}"; shift ;;
    --load-duration) LOAD_TEST_DURATION="${2:?--load-duration exige um valor}"; shift ;;
    --load-rate) LOAD_TEST_RATE="${2:?--load-rate exige um valor}"; shift ;;
    --min-replicas) HPA_MIN_REPLICAS="${2:?--min-replicas exige um valor}"; shift ;;
    --max-replicas) HPA_MAX_REPLICAS="${2:?--max-replicas exige um valor}"; shift ;;
    --target-cpu) HPA_TARGET_CPU="${2:?--target-cpu exige um valor}"; shift ;;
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
export DEPLOY_ONLY PROMOTE_ONLY HPA_ONLY LOAD_ONLY
export LOAD_TEST_URL LOAD_TEST_DURATION LOAD_TEST_RATE
export LOAD_TEST_SCRIPT LOAD_TEST_EXTRA_ENV
# Vazios voltam aos defaults do lib.sh/07-load-test.sh.
[[ -n "$LOAD_TEST_URL" ]] || LOAD_TEST_URL="http://galaxy-a50:30081"
[[ -n "$LOAD_TEST_DURATION" ]] || LOAD_TEST_DURATION="60s"
[[ -n "$LOAD_TEST_RATE" ]] || LOAD_TEST_RATE="30"
export LOAD_TEST_URL LOAD_TEST_DURATION LOAD_TEST_RATE LOAD_TEST_SCRIPT LOAD_TEST_EXTRA_ENV
export HPA_MIN_REPLICAS HPA_MAX_REPLICAS HPA_TARGET_CPU
export IMAGE_TAG="${IMAGE_TAG:-}"
export TRACK="${TRACK:-}"
export PROMOTE="${PROMOTE:-false}"
export DEPLOY_APP="${DEPLOY_APP:-true}"

source "$SCRIPT_DIR/lib.sh"

# Modos deploy-only/promote-only: executam apenas o 05-deploy.sh sobre uma
# imagem já publicada (release feita pelo workflow build). São mutuamente
# exclusivos e incompatíveis com --no-deploy.
if [[ "$DEPLOY_ONLY" == true && "$PROMOTE_ONLY" == true ]]; then
  die "--deploy-only e --promote-only são mutuamente exclusivos"
fi
if [[ "$DEPLOY_ONLY" == true || "$PROMOTE_ONLY" == true ]]; then
  if [[ "$NO_DEPLOY" == true ]]; then
    die "--deploy-only/--promote-only não combinam com --no-deploy"
  fi
  NO_PUBLISH=true
  export NO_PUBLISH
fi
if [[ "$PROMOTE_ONLY" == true ]]; then
  PROMOTE=true
  DEPLOY_APP=false
fi

# Modo hpa-only: executa apenas o 06-hpa.sh sobre a release já implantada.
if [[ "$HPA_ONLY" == true ]]; then
  if [[ "$DEPLOY_ONLY" == true || "$PROMOTE_ONLY" == true || "$PROMOTE" == true ]]; then
    die "--hpa-only é mutuamente exclusivo com --deploy-only/--promote-only/--promote"
  fi
  if [[ "$NO_DEPLOY" == true ]]; then
    die "--hpa-only não combina com --no-deploy"
  fi
  NO_PUBLISH=true
  export NO_PUBLISH
  [[ -n "$HPA_MIN_REPLICAS" ]] || die "--hpa-only exige --min-replicas N (>= 1)"
  [[ "$HPA_MIN_REPLICAS" =~ ^[0-9]+$ ]] || die "--min-replicas deve ser inteiro >= 1 (recebido: $HPA_MIN_REPLICAS)"
  [[ "$HPA_MIN_REPLICAS" =~ ^0+$ ]] && die "--min-replicas deve ser >= 1 (recebido: $HPA_MIN_REPLICAS)"
  if [[ -n "$HPA_MAX_REPLICAS" && "$HPA_MAX_REPLICAS" != "0" ]]; then
    [[ "$HPA_MAX_REPLICAS" =~ ^[0-9]+$ ]] || die "--max-replicas deve ser inteiro >= 0 ou 0 p/ manter (recebido: $HPA_MAX_REPLICAS)"
    if ((10#$HPA_MAX_REPLICAS < 10#$HPA_MIN_REPLICAS)); then
      die "--max-replicas ($HPA_MAX_REPLICAS) não pode ser menor que --min-replicas ($HPA_MIN_REPLICAS)"
    fi
  fi
  if [[ -n "$HPA_TARGET_CPU" && "$HPA_TARGET_CPU" != "0" ]]; then
    [[ "$HPA_TARGET_CPU" =~ ^[0-9]+$ ]] || die "--target-cpu deve ser inteiro entre 1 e 100 ou 0 p/ manter (recebido: $HPA_TARGET_CPU)"
    if ((10#$HPA_TARGET_CPU < 1 || 10#$HPA_TARGET_CPU > 100)); then
      die "--target-cpu deve estar entre 1 e 100 (recebido: $HPA_TARGET_CPU)"
    fi
  fi
fi
# Modo load-only: executa apenas o 07-load-test.sh (k6 + snapshots + relatório).
if [[ "$LOAD_ONLY" == true ]]; then
  if [[ "$DEPLOY_ONLY" == true || "$PROMOTE_ONLY" == true || "$HPA_ONLY" == true || "$PROMOTE" == true ]]; then
    die "--load-only é mutuamente exclusivo com --deploy-only/--promote-only/--hpa-only/--promote"
  fi
  if [[ "$NO_DEPLOY" == true ]]; then
    die "--load-only não combina com --no-deploy"
  fi
  [[ -n "$LOAD_TEST_SCRIPT" ]] || die "--load-only exige --load-script PATH (cenário k6 de um repo externo, ex.: ../k6-payment-api-lab/scenarios/payment-load.js)"
  NO_PUBLISH=true
  export NO_PUBLISH
  [[ "$LOAD_TEST_RATE" =~ ^[0-9]+$ ]] || die "--load-rate deve ser inteiro >= 1 (recebido: $LOAD_TEST_RATE)"
  ((10#$LOAD_TEST_RATE >= 1)) || die "--load-rate deve ser inteiro >= 1 (recebido: $LOAD_TEST_RATE)"
  [[ "$LOAD_TEST_DURATION" =~ ^[0-9]+(ms|s|m)$ ]] || die "--load-duration deve ser duração k6 (ex.: 60s; recebido: $LOAD_TEST_DURATION)"
fi
# Normaliza DEPLOY_APP para "true"/"false" (is_true vem do lib.sh).
if is_true "$DEPLOY_APP"; then
  DEPLOY_APP=true
else
  DEPLOY_APP=false
fi
export PROMOTE DEPLOY_APP

# Sem default de monorepo: cada repo é clonado separadamente, então os
# caminhos dos charts vêm do workflow (--chart/--router-chart ou
# HELM_CHART/ROUTER_CHART). Falhar cedo evita build/teste à toa.
if [[ -z "$HELM_CHART" && "$NO_DEPLOY" == false && "$DEPLOY_APP" == true && "$HPA_ONLY" == false && "$LOAD_ONLY" == false ]]; then
  die "defina o chart da aplicação com --chart PATH ou HELM_CHART=PATH (deploy)"
fi
if [[ -z "$ROUTER_CHART" && "$PROMOTE" == true ]]; then
  die "defina o chart do router com --router-chart PATH ou ROUTER_CHART=PATH (--promote)"
fi
if [[ "$HPA_ONLY" == true && -z "$HELM_CHART" ]]; then
  die "defina o chart da aplicação com --chart PATH ou HELM_CHART=PATH (--hpa-only)"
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
  local mode="completo"
  local tests_state="executado" build_state="executado" scan_state="executado"
  local publish_state="executado" deploy_state="executado"
  if [[ $code -ne 0 ]]; then
    STATUS="falha (exit $code)"
  fi
  if [[ "$DEPLOY_ONLY" == true ]]; then
    mode="deploy-only"
  elif [[ "$PROMOTE_ONLY" == true ]]; then
    mode="promote-only"
  elif [[ "$HPA_ONLY" == true ]]; then
    mode="hpa-only"
  elif [[ "$LOAD_ONLY" == true ]]; then
    mode="load-only"
  fi
  if [[ "$mode" != "completo" ]]; then
    tests_state="ignorado (modo $mode)"
    build_state="ignorado (modo $mode)"
    scan_state="ignorado (modo $mode)"
    publish_state="ignorado (modo $mode)"
  else
    [[ "$SKIP_TESTS" == true ]] && tests_state="ignorado"
    [[ "$SKIP_SCAN" == true ]] && scan_state="ignorado"
    [[ "$NO_PUBLISH" == true ]] && publish_state="ignorado"
  fi
  if [[ "$NO_DEPLOY" == true ]]; then
    deploy_state="ignorado"
  elif [[ "$mode" == "promote-only" ]]; then
    deploy_state="promote do router (app não reimplantada)"
  elif [[ "$mode" == "hpa-only" ]]; then
    deploy_state="ajuste de HPA (sem redeploy)"
  elif [[ "$mode" == "load-only" ]]; then
    deploy_state="teste de carga k6 (sem deploy nem alteração de HPA)"
  fi
  local commit_ref="${GITHUB_SHA:-}"
  if [[ -z "$commit_ref" ]]; then
    commit_ref="$(git -C "$APP_DIR" rev-parse HEAD 2>/dev/null || true)"
  fi
  local branch_ref="${GITHUB_REF_NAME:-}"
  if [[ -z "$branch_ref" ]]; then
    branch_ref="$(git -C "$APP_DIR" branch --show-current 2>/dev/null || true)"
  fi
  local trivy_counts="não disponível (scan não executado ou sem relatório)"
  if [[ -f "$REPORTS_DIR/trivy-image.json" ]] && command -v python3 >/dev/null 2>&1; then
    local counts=""
    counts="$(python3 -c 'import json,sys,collections; d=json.load(open(sys.argv[1])); c=collections.Counter((v.get("Severity") or "UNKNOWN").upper() for r in d.get("Results") or [] for v in r.get("Vulnerabilities") or []); print("CRITICAL %d, HIGH %d, MEDIUM %d, LOW %d, UNKNOWN %d (total %d)" % (c.get("CRITICAL",0),c.get("HIGH",0),c.get("MEDIUM",0),c.get("LOW",0),c.get("UNKNOWN",0),sum(c.values())))' "$REPORTS_DIR/trivy-image.json" 2>/dev/null || true)"
    [[ -n "$counts" ]] && trivy_counts="$counts"
  fi
  local sbom_components="não disponível"
  if [[ -f "$REPORTS_DIR/sbom.cdx.json" ]] && command -v python3 >/dev/null 2>&1; then
    local sbom_count=""
    sbom_count="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("components") or []))' "$REPORTS_DIR/sbom.cdx.json" 2>/dev/null || true)"
    [[ -n "$sbom_count" ]] && sbom_components="$sbom_count componente(s)"
  fi
  mkdir -p "$REPORTS_DIR"
  {
    echo "# Pipeline Spring"
    echo
    echo "- imagem: \`$IMAGE\`"
    echo "- versão/tag da imagem: \`$IMAGE_TAG\`"
    echo "- commit: \`${commit_ref:-não disponível}\`"
    echo "- branch: \`${branch_ref:-não disponível}\`"
    echo "- plataforma: \`$PLATFORM\`"
    echo "- Trivy (imagem): $trivy_counts"
    echo "- SBOM CycloneDX: $sbom_components"
    echo "- modo: \`$mode\`"
    echo "- track: \`${TRACK:-standalone}\`"
    echo "- release: \`$RELEASE\`"
    echo "- status: **$STATUS**"
    echo "- duração: ${elapsed}s"
    echo "- relatórios: \`$REPORTS_DIR\`"
    echo
    echo "## Etapas"
    echo
    printf -- '- testes: %s\n' "$tests_state"
    printf -- '- build: %s\n' "$build_state"
    printf -- '- scan: %s\n' "$scan_state"
    printf -- '- publish: %s\n' "$publish_state"
    printf -- '- deploy: %s\n' "$deploy_state"
  } >"$REPORTS_DIR/summary.md"
}
trap summary EXIT

run_step() {
  local name="$1"
  shift
  log "== $name =="
  "$@"
}

if [[ "$LOAD_ONLY" == true ]]; then
  run_step "teste de carga k6 + snapshots do cluster" "$SCRIPT_DIR/07-load-test.sh"
elif [[ "$HPA_ONLY" == true ]]; then
  run_step "ajuste de HPA no k3s (sem redeploy)" "$SCRIPT_DIR/06-hpa.sh"
elif [[ "$DEPLOY_ONLY" == true || "$PROMOTE_ONLY" == true ]]; then
  # Modes used by the manual deploy/promote workflows: the image was already
  # tested, scanned and published by the build workflow. Only 05-deploy.sh
  # runs (with DEPLOY_APP=false in promote-only mode).
  run_step "deploy/promote no k3s (imagem já publicada)" "$SCRIPT_DIR/05-deploy.sh"
else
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
fi

log "pipeline concluído: $IMAGE"
log "resumo: $REPORTS_DIR/summary.md"
