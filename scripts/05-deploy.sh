#!/usr/bin/env bash
# Deploys a release with Helm through an SSH tunnel to the k3s API.
# The tunnel is opened over Tailscale (or the LAN) using the Termux SSH user.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

# DEPLOY_APP=false (pipeline.sh --promote-only) pula a release da app e
# só executa o bloco de promote do router mais abaixo.
HELM_VER_ARGS=()
if is_true "$DEPLOY_APP"; then
  [[ -n "$HELM_CHART" ]] || die "defina HELM_CHART com o caminho do chart ou ref oci://"
  if [[ "$HELM_CHART" == oci://* ]]; then
    [[ -n "$HELM_CHART_VERSION" ]] || die "HELM_CHART oci:// exige HELM_CHART_VERSION"
    HELM_VER_ARGS=(--version "$HELM_CHART_VERSION")
    is_true "$OCI_PLAIN_HTTP" && HELM_VER_ARGS+=(--plain-http)
  else
    [[ -d "$HELM_CHART" ]] || die "HELM_CHART não é um diretório: $HELM_CHART"
  fi
fi
require_cmd helm
require_cmd ssh
require_cmd curl

HELM_ATOMIC="${HELM_ATOMIC:-true}"
HELM_TESTS="${HELM_TESTS:-true}"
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
  # The k3s API requires auth even for /version; 401/403 still proves the
  # tunnel and TLS are working.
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

if is_true "$DEPLOY_APP"; then
  HELM_ARGS=(
    upgrade --install "$RELEASE" "$HELM_CHART" "${HELM_VER_ARGS[@]}"
    "${HELM_KUBE[@]}"
    --create-namespace
    --set-string "image.repository=$IMAGE_REPO"
    --set-string "image.tag=$IMAGE_TAG"
    --wait
    --timeout "$HELM_TIMEOUT"
    --history-max 5
  )

  if is_true "$HELM_ATOMIC"; then
    HELM_ARGS+=("${HELM_ROLLBACK[@]}")
  fi
  if [[ -n "$VALUES_FILE" ]]; then
    [[ -f "$VALUES_FILE" ]] || die "VALUES_FILE não existe: $VALUES_FILE"
    HELM_ARGS+=(--values "$VALUES_FILE")
  fi
  if [[ -n "$TRACK" ]]; then
    HELM_ARGS+=(--set-string "track=$TRACK")
  fi

  log "helm upgrade --install $RELEASE ($IMAGE)"
  helm "${HELM_ARGS[@]}"

  if is_true "$HELM_TESTS"; then
    log "helm test $RELEASE"
    helm test "$RELEASE" "${HELM_KUBE[@]}" --timeout 120s --logs
  fi
else
  log "DEPLOY_APP=false: pulando o deploy da app; só o promote do router roda"
fi

if is_true "$PROMOTE"; then
  [[ -n "$ROUTER_CHART" ]] || die "PROMOTE=true exige ROUTER_CHART"
  ROUTER_VER_ARGS=()
  if [[ "$ROUTER_CHART" == oci://* ]]; then
    [[ -n "$ROUTER_CHART_VERSION" ]] || die "ROUTER_CHART oci:// exige ROUTER_CHART_VERSION"
    ROUTER_VER_ARGS=(--version "$ROUTER_CHART_VERSION")
    is_true "$OCI_PLAIN_HTTP" && ROUTER_VER_ARGS+=(--plain-http)
  else
    [[ -d "$ROUTER_CHART" ]] || die "ROUTER_CHART não é um diretório: $ROUTER_CHART"
  fi
  [[ -n "$TRACK" ]] || die "PROMOTE=true exige TRACK=blue|green"

  log "promovendo o tráfego para $TRACK via $ROUTER_RELEASE"
  ROUTER_ARGS=(
    upgrade --install "$ROUTER_RELEASE" "$ROUTER_CHART" "${ROUTER_VER_ARGS[@]}"
    "${HELM_KUBE[@]}"
    --create-namespace
    --set-string "appName=$APP_NAME"
    --set-string "activeTrack=$TRACK"
    --set-string "service.type=$ROUTER_SERVICE_TYPE"
    --wait
    --timeout "$HELM_TIMEOUT"
  )
  if [[ -n "$ROUTER_NODEPORT" ]]; then
    ROUTER_ARGS+=(--set "service.nodePort=$ROUTER_NODEPORT")
  fi
  if is_true "$HELM_ATOMIC"; then
    ROUTER_ARGS+=("${HELM_ROLLBACK[@]}")
  fi
  helm "${ROUTER_ARGS[@]}"

  if is_true "$HELM_TESTS"; then
    helm test "$ROUTER_RELEASE" "${HELM_KUBE[@]}" --timeout 120s --logs
  fi
fi

log "estado no cluster"
ssh "${SSH_OPTS[@]}" "$SSH_DEST" \
  "su -c 'KUBECONFIG=${KUBECONFIG_REMOTE} ${K3S_BIN} kubectl get deploy,svc,pods -n ${NAMESPACE} -o wide'" ||
  warn "não foi possível consultar o cluster pelo SSH (o deploy em si terminou)"

log "deploy concluído"
