#!/usr/bin/env bash
# Adjusts only the HPA of an already-deployed release (min/max replicas,
# optionally the CPU target) via `helm upgrade --reuse-values`. The deployed
# image and the pod template are preserved: this changes the
# HorizontalPodAutoscaler object, it does not redeploy the app.
#
# Required: HPA_MIN_REPLICAS (integer >= 1), HELM_CHART, and a deployed
# release (RELEASE, or TRACK to derive "${APP_NAME}-${TRACK}").
# Optional: HPA_MAX_REPLICAS (empty/0 keeps the current max; if the new min
# is higher than the current max, the max is raised to the min),
# HPA_TARGET_CPU (empty/0 keeps the current target).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

[[ -n "$HELM_CHART" ]] || die "defina HELM_CHART com o caminho do chart ou ref oci://"
HELM_VER_ARGS=()
if [[ "$HELM_CHART" == oci://* ]]; then
  [[ -n "$HELM_CHART_VERSION" ]] || die "HELM_CHART oci:// exige HELM_CHART_VERSION"
  HELM_VER_ARGS=(--version "$HELM_CHART_VERSION")
  is_true "$OCI_PLAIN_HTTP" && HELM_VER_ARGS+=(--plain-http)
else
  [[ -d "$HELM_CHART" ]] || die "HELM_CHART não é um diretório: $HELM_CHART"
fi
require_cmd helm
require_cmd ssh
require_cmd curl
require_cmd python3

# Release: com TRACK, o default do lib.sh ("${APP_NAME}") vira trilha.
if [[ -n "$TRACK" && "$RELEASE" == "$APP_NAME" ]]; then
  RELEASE="${APP_NAME}-${TRACK}"
fi

require_uint() {
  local name="$1" value="$2"
  [[ "$value" =~ ^[0-9]+$ ]] || die "$name deve ser um inteiro >= 0 (recebido: $value)"
}

[[ -n "$HPA_MIN_REPLICAS" ]] || die "defina HPA_MIN_REPLICAS (mínimo de pods desejado, >= 1)"
require_uint HPA_MIN_REPLICAS "$HPA_MIN_REPLICAS"
if [[ "$HPA_MIN_REPLICAS" =~ ^0+$ ]]; then
  die "HPA_MIN_REPLICAS deve ser >= 1 (recebido: $HPA_MIN_REPLICAS)"
fi
if [[ -n "$HPA_MAX_REPLICAS" && "$HPA_MAX_REPLICAS" != "0" ]]; then
  require_uint HPA_MAX_REPLICAS "$HPA_MAX_REPLICAS"
  if ((10#$HPA_MAX_REPLICAS < 10#$HPA_MIN_REPLICAS)); then
    die "HPA_MAX_REPLICAS ($HPA_MAX_REPLICAS) não pode ser menor que HPA_MIN_REPLICAS ($HPA_MIN_REPLICAS)"
  fi
fi
if [[ -n "$HPA_TARGET_CPU" && "$HPA_TARGET_CPU" != "0" ]]; then
  require_uint HPA_TARGET_CPU "$HPA_TARGET_CPU"
  if ((10#$HPA_TARGET_CPU < 1 || 10#$HPA_TARGET_CPU > 100)); then
    die "HPA_TARGET_CPU deve estar entre 1 e 100 (recebido: $HPA_TARGET_CPU)"
  fi
fi

HELM_ATOMIC="${HELM_ATOMIC:-true}"
HELM_MAJOR="$(helm version --template '{{.Version}}' 2>/dev/null | sed -E 's/^v([0-9]+).*/\1/' || echo 3)"
if [[ "$HELM_MAJOR" =~ ^[0-9]+$ ]] && ((HELM_MAJOR >= 4)); then
  HELM_ROLLBACK=(--rollback-on-failure)
else
  HELM_ROLLBACK=(--atomic)
fi

TMP_DIR="$(mktemp -d)"
TUNNEL_PID=""

cleanup() {
  if [[ -n "${TUNNEL_PID:-}" ]]; then
    kill "$TUNNEL_PID" 2>/dev/null || true
    wait "$TUNNEL_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# O túnel SSH e a cópia do kubeconfig seguem o mesmo desenho do 05-deploy.sh
# (mantenha as duas seções em sincronia).
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=30 -o ExitOnForwardFailure=yes)
if [[ -n "$SSH_PORT" ]]; then
  SSH_OPTS+=(-p "$SSH_PORT")
fi
if [[ -n "$SSH_USER" ]]; then
  SSH_DEST="${SSH_USER}@${SSH_HOST}"
else
  SSH_DEST="$SSH_HOST"
fi

log "abrindo túnel SSH localhost:$API_LOCAL_PORT -> $SSH_DEST:127.0.0.1:6443"
ssh "${SSH_OPTS[@]}" -N -L "${API_LOCAL_PORT}:127.0.0.1:6443" "$SSH_DEST" &
TUNNEL_PID=$!

api_code=""
for _ in $(seq 1 30); do
  api_code="$(curl -k -s -o /dev/null -w '%{http_code}' "https://127.0.0.1:${API_LOCAL_PORT}/version" 2>/dev/null || true)"
  case "$api_code" in
    200 | 401 | 403) break ;;
  esac
  if ! kill -0 "$TUNNEL_PID" 2>/dev/null; then
    die "o túnel SSH caiu; verifique $SSH_USER@$SSH_HOST:$SSH_PORT"
  fi
  sleep 1
done
case "$api_code" in
  200 | 401 | 403) ;;
  *) die "API do k3s não respondeu no túnel (HTTP $api_code)" ;;
esac

log "copiando kubeconfig de $KUBECONFIG_REMOTE"
ssh "${SSH_OPTS[@]}" "$SSH_DEST" "su -c 'cat ${KUBECONFIG_REMOTE}'" >"$TMP_DIR/kubeconfig"
grep -q 'server:' "$TMP_DIR/kubeconfig" || die "kubeconfig remoto inválido"

sed -E "s#server: https://127\.0\.0\.1:6443#server: https://127.0.0.1:${API_LOCAL_PORT}#" \
  "$TMP_DIR/kubeconfig" >"$TMP_DIR/kubeconfig.local"
mv "$TMP_DIR/kubeconfig.local" "$TMP_DIR/kubeconfig"
grep -q "server: https://127.0.0.1:${API_LOCAL_PORT}" "$TMP_DIR/kubeconfig" ||
  die "não foi possível reescrever o server do kubeconfig"

HELM_KUBE=(--namespace "$NAMESPACE" --kubeconfig "$TMP_DIR/kubeconfig")

helm status "$RELEASE" "${HELM_KUBE[@]}" >/dev/null 2>&1 ||
  die "release '$RELEASE' não encontrada no namespace '$NAMESPACE' (faça o deploy antes)"

# Lê os valores efetivos (autoscaling + imagem) do JSON de `helm get values`.
# Só inteiros/booleanos são passados para o shell (CURRENT_*).
read_current_values() {
  local values_file="$1"
  eval "$(python3 - "$values_file" <<'PY'
import json, sys
with open(sys.argv[1]) as fh:
    data = json.load(fh) or {}
auto = data.get("autoscaling") or {}
def as_int(value, default=""):
    return str(value) if isinstance(value, bool) is False and isinstance(value, int) else default
enabled = "true" if auto.get("enabled") is True else "false"
print(f"CURRENT_ENABLED={enabled}")
print(f"CURRENT_MIN_REPLICAS={as_int(auto.get('minReplicas'))}")
print(f"CURRENT_MAX_REPLICAS={as_int(auto.get('maxReplicas'))}")
print(f"CURRENT_TARGET_CPU={as_int(auto.get('targetCPUUtilizationPercentage'))}")
PY
)"
}
current_image() {
  python3 - "$1" <<'PY'
import json, sys
with open(sys.argv[1]) as fh:
    data = json.load(fh) or {}
image = data.get("image") or {}
repo = image.get("repository") or "?"
tag = image.get("tag") or "?"
print(f"{repo}:{tag}")
PY
}

helm get values "$RELEASE" "${HELM_KUBE[@]}" --all -o json >"$TMP_DIR/values-before.json"
read_current_values "$TMP_DIR/values-before.json"
BEFORE_ENABLED="$CURRENT_ENABLED"
BEFORE_MIN="${CURRENT_MIN_REPLICAS:-}"
BEFORE_MAX="${CURRENT_MAX_REPLICAS:-}"
BEFORE_TARGET_CPU="${CURRENT_TARGET_CPU:-}"
BEFORE_IMAGE="$(current_image "$TMP_DIR/values-before.json")"

EFFECTIVE_MAX="$BEFORE_MAX"
if [[ -n "$HPA_MAX_REPLICAS" && "$HPA_MAX_REPLICAS" != "0" ]]; then
  EFFECTIVE_MAX="$HPA_MAX_REPLICAS"
elif [[ -z "$BEFORE_MAX" ]]; then
  EFFECTIVE_MAX="$HPA_MIN_REPLICAS"
  warn "maxReplicas atual não encontrado nos values da release; será definido para $EFFECTIVE_MAX"
elif ((10#$HPA_MIN_REPLICAS > 10#$BEFORE_MAX)); then
  EFFECTIVE_MAX="$HPA_MIN_REPLICAS"
  warn "HPA_MAX_REPLICAS não informado e o mínimo desejado ($HPA_MIN_REPLICAS) supera o max atual ($BEFORE_MAX); maxReplicas será ajustado para $EFFECTIVE_MAX"
fi

REPORT_FILE="$REPORTS_DIR/hpa-change.txt"
{
  printf 'release=%s\n' "$RELEASE"
  printf 'namespace=%s\n' "$NAMESPACE"
  printf 'track=%s\n' "${TRACK:-standalone}"
  printf 'antes: autoscaling.enabled=%s minReplicas=%s maxReplicas=%s targetCPU=%s imagem=%s\n' \
    "$BEFORE_ENABLED" "${BEFORE_MIN:-?}" "${BEFORE_MAX:-?}" "${BEFORE_TARGET_CPU:-?}" "$BEFORE_IMAGE"
  printf 'desejado: minReplicas=%s maxReplicas=%s targetCPU=%s\n' \
    "$HPA_MIN_REPLICAS" "$EFFECTIVE_MAX" "${HPA_TARGET_CPU:-manter}"
} >"$REPORT_FILE"

HELM_ARGS=(
  upgrade "$RELEASE" "$HELM_CHART" "${HELM_VER_ARGS[@]}"
  "${HELM_KUBE[@]}"
  --reuse-values
  --set autoscaling.enabled=true
  --set "autoscaling.minReplicas=$HPA_MIN_REPLICAS"
  --set "autoscaling.maxReplicas=$EFFECTIVE_MAX"
  --wait
  --timeout "$HELM_TIMEOUT"
  --history-max 5
)
if [[ -n "$HPA_TARGET_CPU" && "$HPA_TARGET_CPU" != "0" ]]; then
  HELM_ARGS+=(--set "autoscaling.targetCPUUtilizationPercentage=$HPA_TARGET_CPU")
fi
if is_true "$HELM_ATOMIC"; then
  HELM_ARGS+=("${HELM_ROLLBACK[@]}")
fi

log "helm upgrade $RELEASE (só HPA: min=$HPA_MIN_REPLICAS max=$EFFECTIVE_MAX; imagem preservada: $BEFORE_IMAGE)"
helm "${HELM_ARGS[@]}"

helm get values "$RELEASE" "${HELM_KUBE[@]}" --all -o json >"$TMP_DIR/values-after.json"
read_current_values "$TMP_DIR/values-after.json"
printf 'depois: autoscaling.enabled=%s minReplicas=%s maxReplicas=%s targetCPU=%s imagem=%s\n' \
  "$CURRENT_ENABLED" "${CURRENT_MIN_REPLICAS:-?}" "${CURRENT_MAX_REPLICAS:-?}" \
  "${CURRENT_TARGET_CPU:-?}" "$(current_image "$TMP_DIR/values-after.json")" >>"$REPORT_FILE"

log "estado no cluster"
ssh "${SSH_OPTS[@]}" "$SSH_DEST" \
  "su -c 'KUBECONFIG=${KUBECONFIG_REMOTE} ${K3S_BIN} kubectl get hpa,deploy,pods -n ${NAMESPACE} -o wide'" ||
  warn "não foi possível consultar o cluster pelo SSH (o ajuste em si terminou)"

log "HPA ajustado: $RELEASE minReplicas=${CURRENT_MIN_REPLICAS:-?} maxReplicas=${CURRENT_MAX_REPLICAS:-?} (detalhes: $REPORT_FILE)"
