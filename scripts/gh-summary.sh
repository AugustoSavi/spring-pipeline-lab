#!/usr/bin/env bash
# Writes a rich GitHub Actions job summary (mode: test|build|scan|publish|
# deploy|promote). Called from the reusable workflows with `if: always()`
# so the summary is written even when the job fails. It must never fail the
# job by itself: no `set -e`, every optional read is guarded, and without
# GITHUB_STEP_SUMMARY set it just prints to stdout (local testing).
set -uo pipefail

MODE="${1:-}"
REPORTS_DIR="${REPORTS_DIR:-$PWD/reports}"
JOB_STATUS="${JOB_STATUS:-success}"
IMAGE_REPO="${IMAGE_REPO:-}"
IMAGE_TAG="${IMAGE_TAG:-}"
IMAGE="${IMAGE:-}"
if [[ -z "$IMAGE" && -n "$IMAGE_REPO" && -n "$IMAGE_TAG" ]]; then
  IMAGE="${IMAGE_REPO}:${IMAGE_TAG}"
fi
SHORT_TAG=""
if [[ -n "$IMAGE_TAG" ]]; then
  SHORT_TAG="${IMAGE_TAG:0:12}"
fi
RUN_NUMBER="${RUN_NUMBER:-${GITHUB_RUN_NUMBER:-}}"
RUN_ATTEMPT="${RUN_ATTEMPT:-${GITHUB_RUN_ATTEMPT:-1}}"
COMMIT_SHA="${COMMIT_SHA:-${GITHUB_SHA:-}}"
SHORT_SHA=""
if [[ -n "$COMMIT_SHA" ]]; then
  SHORT_SHA="${COMMIT_SHA:0:12}"
fi

# Collapses newlines/pipes so user-controlled text (commit subject, branch)
# cannot break the markdown table.
one_line() {
  local value="${1:-}"
  printf '%s' "$value" | tr '\n\r' ' ' | sed 's/|/\\|/g' | cut -c1-240
}

first_line() {
  local file="${1:-}"
  if [[ -f "$file" ]]; then
    head -n 1 "$file" 2>/dev/null || true
  fi
}

run_summary() {
  local title="Pipeline"
  case "$MODE" in
    test) title="Testes Maven" ;;
    build) title="Build da imagem" ;;
    scan) title="Scan de segurança (Trivy + SBOM)" ;;
    publish) title="Publicação no Zot" ;;
    deploy) title="Deploy no k3s" ;;
    promote) title="Promote no router" ;;
    hpa) title="Ajuste de HPA" ;;
    load) title="Teste de carga e escala (k6)" ;;
    *) [[ -n "$MODE" ]] && title="$MODE" ;;
  esac

  local status_text="❓ ${JOB_STATUS}"
  case "$JOB_STATUS" in
    success) status_text="✅ Sucesso" ;;
    failure) status_text="❌ Falha" ;;
    cancelled) status_text="⏹️ Cancelado" ;;
  esac

  printf '## %s — %s: **%s**\n\n' "$status_text" "$title" "$(one_line "$JOB_STATUS")"
  printf '| Campo | Valor |\n'
  printf '| --- | --- |\n'
  printf '| Status | %s |\n' "$status_text"
  if [[ -n "${GITHUB_WORKFLOW:-}" ]]; then
    printf '| Workflow | %s |\n' "$(one_line "$GITHUB_WORKFLOW")"
  fi
  if [[ -n "${EVENT_NAME:-}" || -n "${REF_NAME:-}" ]]; then
    printf '| Evento / ref | %s %s |\n' "$(one_line "${EVENT_NAME:-}")" "$(one_line "${REF_NAME:-}")"
  fi
  if [[ -n "${ACTOR:-}" ]]; then
    printf '| Disparado por | @%s |\n' "$(one_line "$ACTOR")"
  fi
  if [[ -n "$COMMIT_SHA" ]]; then
    printf '| Commit | `%s` (`%s`) |\n' "$SHORT_SHA" "$COMMIT_SHA"
  fi
  if [[ -n "${COMMIT_MESSAGE:-}" ]]; then
    printf '| Mensagem do commit | %s |\n' "$(one_line "$COMMIT_MESSAGE")"
  fi
  if [[ -n "${PIPELINE_REF:-}" ]]; then
    printf '| Pipeline ref (scripts) | `%s` |\n' "$(one_line "$PIPELINE_REF")"
  fi
  if [[ -n "${GITHUB_SERVER_URL:-}" && -n "${GITHUB_REPOSITORY:-}" && -n "${GITHUB_RUN_ID:-}" ]]; then
    printf '| Run | [#%s attempt %s](%s/%s/actions/runs/%s) |\n' "${RUN_NUMBER:-}" "${RUN_ATTEMPT:-1}" "$GITHUB_SERVER_URL" "$GITHUB_REPOSITORY" "$GITHUB_RUN_ID"
  fi
  printf '\n'

  case "$MODE" in
    test)
      printf '### Testes Maven\n\n'
      local tests_line=""
      tests_line="$(grep -E 'Tests run:' "$REPORTS_DIR/maven-test.log" 2>/dev/null | tail -n 1 || true)"
      if [[ -n "$tests_line" ]]; then
        printf -- '- Resultado: `%s`\n' "$(one_line "$tests_line")"
      else
        printf -- '- Resultado: log `maven-test.log` não encontrado em `%s`\n' "$REPORTS_DIR"
      fi
      printf -- '- Cache do Maven: `actions/cache` (~/.m2) + mirror do Maven Central (Google), retry com backoff nos 429\n'
      ;;
    build)
      printf '### Imagem gerada\n\n'
      printf '| Campo | Valor |\n| --- | --- |\n'
      [[ -n "$IMAGE" ]] && printf '| Imagem | `%s` |\n' "$IMAGE"
      [[ -n "$SHORT_TAG" ]] && printf '| Versão (tag) | `%s` |\n' "$IMAGE_TAG"
      [[ -n "${PLATFORM:-}" ]] && printf '| Plataforma | `%s` |\n' "$PLATFORM"
      local arch=""
      if [[ -n "$IMAGE" ]] && command -v docker >/dev/null 2>&1; then
        arch="$(docker image inspect "$IMAGE" --format '{{.Architecture}}' 2>/dev/null || true)"
      fi
      printf '| Arquitetura | `%s` |\n' "${arch:-indisponível nesta etapa}"
      [[ -n "${IMAGE_ARTIFACT:-}" ]] && printf '| Artefato da imagem | `%s` |\n' "$IMAGE_ARTIFACT"
      printf '\n'
      ;;
    scan)
      printf '### Apontamentos do Trivy\n\n'
      printf -- '- Gate de segurança: `%s` (severidades bloqueantes: HIGH, CRITICAL)\n' "${SECURITY_GATE:-enforce}"
      printf -- '- Imagem escaneada: `%s`\n\n' "${IMAGE:-indisponível}"
      if [[ -f "$REPORTS_DIR/trivy-image.json" ]] && command -v python3 >/dev/null 2>&1; then
        python3 - "$REPORTS_DIR" <<'PY' || printf -- '- (falha ao resumir os JSONs do Trivy; veja os artefatos)\n'
import json, os, sys
from collections import Counter

reports = sys.argv[1]
rank = {"CRITICAL": 0, "HIGH": 1, "MEDIUM": 2, "LOW": 3, "UNKNOWN": 4}

def load(name):
    path = os.path.join(reports, name)
    if os.path.exists(path):
        try:
            with open(path) as fh:
                return json.load(fh)
        except Exception:
            return None
    return None

def clean(text):
    return str(text or "").replace("\n", " ").replace("|", "\\|")[:160]

data = load("trivy-image.json") or {}
vulns = []
for result in data.get("Results") or []:
    for vuln in result.get("Vulnerabilities") or []:
        vulns.append((result.get("Target", ""), vuln))
counts = Counter((v.get("Severity") or "UNKNOWN").upper() for _, v in vulns)
print("| Severidade | Achados na imagem |")
print("| --- | --- |")
for sev in ["CRITICAL", "HIGH", "MEDIUM", "LOW", "UNKNOWN"]:
    print(f"| {sev} | {counts.get(sev, 0)} |")
print(f"| **Total** | **{len(vulns)}** |")
print()
top = sorted(vulns, key=lambda item: (rank.get((item[1].get("Severity") or "UNKNOWN").upper(), 9),
                                      item[1].get("VulnerabilityID") or ""))[:15]
if top:
    print("**Principais achados (CRITICAL/HIGH primeiro):**")
    print()
    for target, vuln in top:
        sev = (vuln.get("Severity") or "UNKNOWN").upper()
        pkg = vuln.get("PkgName") or "?"
        fixed = vuln.get("FixedVersion") or "sem correção"
        print(f"- **{sev}** `{clean(vuln.get('VulnerabilityID'))}` em {clean(pkg)}@{clean(vuln.get('InstalledVersion'))} "
              f"→ corrigir: {clean(fixed)} (alvo: {clean(target)})")
    print()
else:
    print("Nenhuma vulnerabilidade encontrada na imagem.")
    print()

fs_data = load("trivy-fs.json")
if fs_data is not None:
    secrets = []
    for result in fs_data.get("Results") or []:
        for secret in result.get("Secrets") or []:
            secrets.append((result.get("Target", ""), secret))
    print(f"**Secrets nos fontes:** {len(secrets)} apontamento(s)")
    seen = []
    for target, secret in secrets:
        item = (target, secret.get("RuleID") or "?", secret.get("Category") or "")
        if item not in seen:
            seen.append(item)
    for target, rule, category in seen[:10]:
        print(f"- `{clean(rule)}` ({clean(category)}) em {clean(target)}")
    print()
else:
    print("**Secrets nos fontes:** relatório `trivy-fs.json` indisponível nesta etapa.")
    print()

sbom = load("sbom.cdx.json") or {}
components = sbom.get("components") or []
print(f"**SBOM CycloneDX:** {len(components)} componente(s) inventariados (`sbom.cdx.json`).")
PY
      else
        printf -- '- Relatório JSON `trivy-image.json` não encontrado em `%s`; veja `trivy-image.txt` no artefato desta etapa.\n' "$REPORTS_DIR"
      fi
      printf '\n'
      ;;
    publish)
      printf '### Publicação no registry\n\n'
      printf '| Campo | Valor |\n| --- | --- |\n'
      [[ -n "$IMAGE" ]] && printf '| Imagem publicada | `%s` |\n' "$IMAGE"
      [[ -n "$IMAGE_TAG" ]] && printf '| Versão (tag) | `%s` |\n' "$IMAGE_TAG"
      printf '| Registry | Zot (`%s`, via túnel SSH — localhost:5000 no A50) |\n' "${IMAGE_REPO:-localhost:5000/spring-app}"
      local digest=""
      digest="$(first_line "$REPORTS_DIR/image-digest.txt")"
      if [[ -n "$digest" ]]; then
        printf '| Digest | `%s` |\n' "$digest"
      else
        printf '| Digest | indisponível (publicação não concluída nesta etapa) |\n'
      fi
      printf '| Gate | só publica após scan aprovado (job `needs: scan`) |\n'
      printf '\n'
      ;;
    deploy)
      printf '### Deploy\n\n'
      printf '| Campo | Valor |\n| --- | --- |\n'
      [[ -n "${TRACK:-}" ]] && printf '| Trilha | `%s` |\n' "$TRACK"
      [[ -n "$IMAGE" ]] && printf '| Imagem | `%s` |\n' "$IMAGE"
      [[ -n "$IMAGE_TAG" ]] && printf '| Versão (tag) | `%s` |\n' "$IMAGE_TAG"
      [[ -n "${NAMESPACE:-}" ]] && printf '| Namespace | `%s` |\n' "$NAMESPACE"
      [[ -n "${RELEASE_NAME:-}" ]] && printf '| Release Helm | `%s` |\n' "$RELEASE_NAME"
      [[ -n "${VALUES_FILE:-}" ]] && printf '| Values | `%s` |\n' "$(one_line "$VALUES_FILE")"
      printf '\n'
      ;;
    promote)
      printf '### Promote\n\n'
      printf '| Campo | Valor |\n| --- | --- |\n'
      [[ -n "${TRACK:-}" ]] && printf '| Trilha ativa | `%s` |\n' "$TRACK"
      [[ -n "${ROUTER_RELEASE:-}" ]] && printf '| Release do router | `%s` |\n' "$ROUTER_RELEASE"
      [[ -n "${NAMESPACE:-}" ]] && printf '| Namespace | `%s` |\n' "$NAMESPACE"
      printf '| Service estável | `%s` %s → 80 |\n' "${ROUTER_SERVICE_TYPE:-NodePort}" "${ROUTER_NODEPORT:-30080}"
      printf '| App reimplantada | não (só o router) |\n'
      printf '\n'
      ;;
    hpa)
      printf '### HPA\n\n'
      printf '| Campo | Valor |\n| --- | --- |\n'
      [[ -n "${TRACK:-}" ]] && printf '| Trilha | `%s` |\n' "$TRACK"
      [[ -n "${RELEASE_NAME:-}" ]] && printf '| Release Helm | `%s` |\n' "$RELEASE_NAME"
      [[ -n "${NAMESPACE:-}" ]] && printf '| Namespace | `%s` |\n' "$NAMESPACE"
      [[ -n "${HPA_MIN_REPLICAS:-}" ]] && printf '| minReplicas desejado | `%s` |\n' "$HPA_MIN_REPLICAS"
      if [[ -n "${HPA_MAX_REPLICAS:-}" && "$HPA_MAX_REPLICAS" != "0" ]]; then
        printf '| maxReplicas desejado | `%s` |\n' "$HPA_MAX_REPLICAS"
      else
        printf '| maxReplicas desejado | manter o atual (ou o mínimo, se menor) |\n'
      fi
      if [[ -n "${HPA_TARGET_CPU:-}" && "$HPA_TARGET_CPU" != "0" ]]; then
        printf '| CPU alvo desejada | `%s%%` |\n' "$HPA_TARGET_CPU"
      else
        printf '| CPU alvo desejada | manter a atual |\n'
      fi
      printf '| App reimplantada | não (só o HPA, via `helm upgrade --reuse-values`) |\n'
      printf '\n'
      if [[ -f "$REPORTS_DIR/hpa-change.txt" ]]; then
        printf '**Antes/depois:**\n\n```text\n'
        cat "$REPORTS_DIR/hpa-change.txt" 2>/dev/null || true
        printf '```\n\n'
      fi
      ;;
    load)
      printf '### Teste de carga (k6)\n\n'
      printf '| Campo | Valor |\n| --- | --- |\n'
      [[ -n "${TRACK:-}" ]] && printf '| Trilha | `%s` |\n' "$TRACK"
      [[ -n "${K6_REPO:-}" ]] && printf '| Repo do cenário k6 | `%s` |\n' "$(one_line "$K6_REPO")"
      [[ -n "${K6_SCRIPT:-}" ]] && printf '| Cenário k6 | `%s` |\n' "$(one_line "$K6_SCRIPT")"
      [[ -n "${NAMESPACE:-}" ]] && printf '| Namespace | `%s` |\n' "$NAMESPACE"
      [[ -n "${LOAD_TEST_URL:-}" ]] && printf '| URL alvo | `%s` |\n' "$(one_line "$LOAD_TEST_URL")"
      [[ -n "${LOAD_TEST_RATE:-}" ]] && printf '| Taxa alvo | `%s` req/s |\n' "$LOAD_TEST_RATE"
      [[ -n "${LOAD_TEST_DURATION:-}" ]] && printf '| Duração do sustain | `%s` |\n' "$LOAD_TEST_DURATION"
      printf '| Deploy/HPA alterados | não (só leitura + carga) |\n'
      printf '\n'
      if [[ -f "$REPORTS_DIR/scale-report.json" ]] && command -v python3 >/dev/null 2>&1; then
        python3 - "$REPORTS_DIR/scale-report.json" <<'PY' || printf -- '- (falha ao resumir `scale-report.json`; veja o artefato)\n'
import json, sys
with open(sys.argv[1]) as fh:
    d = json.load(fh)
lat = d.get("latency_ms") or {}
hpa = d.get("hpa") or {}
def ms(v):
    return "n/d" if v is None else f"{v:.1f} ms"
print("| Métrica | Valor |")
print("| --- | --- |")
print(f"| Requisições | {d.get('requests', 'n/d')} (falhas: {d.get('failed', 'n/d')}) |")
print(f"| Latência p95 | {ms(lat.get('p95'))} |")
print(f"| Latência p99 | {ms(lat.get('p99'))} |")
print(f"| Réplicas observadas | {hpa.get('initial_replicas', 'n/d')} → {hpa.get('max_replicas_observed', 'n/d')} (máx. do HPA: {hpa.get('max_replicas_spec', 'n/d')}) |")
print(f"| Tempo até scale-out | {hpa.get('time_to_first_scale_out_s') or 'não observado'} |")
print(f"| Escala horizontal observada | {'sim' if d.get('scaled') else 'não'} |")
print()
PY
      elif [[ -f "$REPORTS_DIR/scale-report.md" ]]; then
        cat "$REPORTS_DIR/scale-report.md" 2>/dev/null || true
        printf '\n'
      else
        printf -- '- Relatório `scale-report.md` não encontrado em `%s`.\n\n' "$REPORTS_DIR"
      fi
      ;;
  esac

  if [[ -f "$REPORTS_DIR/summary.md" ]]; then
    printf '<details>\n<summary><code>reports/summary.md</code> do pipeline</summary>\n\n'
    cat "$REPORTS_DIR/summary.md" 2>/dev/null || true
    printf '\n</details>\n\n'
  fi

  if [[ -n "${REPORT_ARTIFACT:-}" ]]; then
    printf '_Relatórios completos (logs, Trivy JSON/texto, SBOM): artefato `%s` desta run._\n' "$REPORT_ARTIFACT"
  fi
}

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  run_summary >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || run_summary
else
  run_summary
fi
