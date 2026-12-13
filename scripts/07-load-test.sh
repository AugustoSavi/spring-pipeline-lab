#!/usr/bin/env bash
# Load/scale evidence run: runs an EXTERNAL k6 scenario (LOAD_TEST_SCRIPT,
# owned by a scenarios repo such as k6-app-ping-lab/k6-payment-api-lab —
# this pipeline stays scenario-agnostic) against the deployed app, while
# polling the cluster over SSH (HPA/pods/deploy JSON + `top pods`) every
# LOAD_SNAPSHOT_INTERVAL seconds.
# Produces reports/k6-*.json, reports/load-snapshots/*, whoami samples and
# reports/scale-report.{md,json}. It does not deploy or change the HPA:
# scaling observed here is whatever the current HPA spec does under load.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

require_cmd k6
require_cmd python3
require_cmd curl

LOAD_TEST_URL="${LOAD_TEST_URL:-http://galaxy-a50:30081}"
LOAD_TEST_DURATION="${LOAD_TEST_DURATION:-60s}"
LOAD_TEST_RATE="${LOAD_TEST_RATE:-30}"
LOAD_TEST_PREALLOCATED_VUS="${LOAD_TEST_PREALLOCATED_VUS:-50}"
LOAD_TEST_MAX_VUS="${LOAD_TEST_MAX_VUS:-200}"
LOAD_SNAPSHOT_INTERVAL="${LOAD_SNAPSHOT_INTERVAL:-5}"

[[ "$LOAD_TEST_RATE" =~ ^[0-9]+$ ]] || die "LOAD_TEST_RATE deve ser inteiro >= 1 (recebido: $LOAD_TEST_RATE)"
((10#$LOAD_TEST_RATE >= 1)) || die "LOAD_TEST_RATE deve ser inteiro >= 1 (recebido: $LOAD_TEST_RATE)"
[[ "$LOAD_TEST_DURATION" =~ ^[0-9]+(ms|s|m)$ ]] || die "LOAD_TEST_DURATION deve ser duração k6 (ex.: 60s, 2m; recebido: $LOAD_TEST_DURATION)"
[[ "$LOAD_SNAPSHOT_INTERVAL" =~ ^[0-9]+$ ]] || die "LOAD_SNAPSHOT_INTERVAL deve ser inteiro >= 1 (recebido: $LOAD_SNAPSHOT_INTERVAL)"

K6_SCRIPT="${LOAD_TEST_SCRIPT:-}"
[[ -n "$K6_SCRIPT" ]] || die "LOAD_TEST_SCRIPT vazio: informe o cenário k6 externo (--load-script PATH ou env LOAD_TEST_SCRIPT)"
REPORT_SCRIPT="$PIPELINE_DIR/scripts/load/scale-report.py"
[[ -f "$K6_SCRIPT" ]] || die "script k6 não encontrado: $K6_SCRIPT"
[[ -f "$REPORT_SCRIPT" ]] || die "gerador de relatório não encontrado: $REPORT_SCRIPT"

SNAP_DIR="$REPORTS_DIR/load-snapshots"
mkdir -p "$SNAP_DIR"
rm -f "$SNAP_DIR"/*.json "$SNAP_DIR"/*.top.txt

release_for_track() {
  if [[ -n "$TRACK" ]]; then
    printf '%s-%s' "$APP_NAME" "$TRACK"
  else
    printf '%s' "$RELEASE"
  fi
}
HPA_NAME="$(release_for_track)"

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=30)
if [[ -n "$SSH_PORT" ]]; then
  SSH_OPTS+=(-p "$SSH_PORT")
fi
if [[ -n "$SSH_USER" ]]; then
  SSH_DEST="${SSH_USER}@${SSH_HOST}"
else
  SSH_DEST="$SSH_HOST"
fi

SNAPSHOTS_OK=true
snapshot_once() {
  local epoch stem
  epoch="$(date +%s)"
  stem="${epoch}-$$"
  ssh "${SSH_OPTS[@]}" "$SSH_DEST" \
    "su -c 'KUBECONFIG=${KUBECONFIG_REMOTE} ${K3S_BIN} kubectl -n ${NAMESPACE} get hpa,pods,deploy -o json 2>/dev/null'" \
    >"$SNAP_DIR/${stem}.json" 2>/dev/null || return 1
  [[ -s "$SNAP_DIR/${stem}.json" ]] || return 1
  python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$SNAP_DIR/${stem}.json" 2>/dev/null || return 1
  ssh "${SSH_OPTS[@]}" "$SSH_DEST" \
    "su -c 'KUBECONFIG=${KUBECONFIG_REMOTE} ${K3S_BIN} kubectl -n ${NAMESPACE} top pods --no-headers 2>/dev/null'" \
    >"$SNAP_DIR/${stem}.top.txt" 2>/dev/null || true
  return 0
}

POLL_PID=""
cleanup() {
  if [[ -n "${POLL_PID:-}" ]]; then
    kill "$POLL_PID" 2>/dev/null || true
    wait "$POLL_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

log "coletando snapshot inicial do cluster ($NAMESPACE/$HPA_NAME)"
if ! snapshot_once; then
  SNAPSHOTS_OK=false
  warn "SSH/kubectl indisponível para snapshots ($SSH_DEST); o teste k6 roda mesmo assim, sem série de escala"
fi

if [[ "$SNAPSHOTS_OK" == true ]]; then
  (
    while true; do
      sleep "$LOAD_SNAPSHOT_INTERVAL"
      snapshot_once || true
    done
  ) &
  POLL_PID=$!
fi

base_url_no_slash="${LOAD_TEST_URL%/}"
log "k6: $(basename "$K6_SCRIPT") -> $base_url_no_slash rate=${LOAD_TEST_RATE}/s sustain=${LOAD_TEST_DURATION} (k6 $(k6 version 2>/dev/null | head -n 1))"
K6_ENV_ARGS=(
  --env "BASE_URL=$base_url_no_slash"
  --env "RATE=$LOAD_TEST_RATE"
  --env "DURATION=$LOAD_TEST_DURATION"
  --env "PREALLOCATED_VUS=$LOAD_TEST_PREALLOCATED_VUS"
  --env "MAX_VUS=$LOAD_TEST_MAX_VUS"
)
# Cenários externos podem pedir envs próprias (uma por linha, KEY=VALUE).
if [[ -n "${LOAD_TEST_EXTRA_ENV:-}" ]]; then
  while IFS= read -r extra_line; do
    [[ -n "$extra_line" ]] && K6_ENV_ARGS+=(--env "$extra_line")
  done <<< "$LOAD_TEST_EXTRA_ENV"
fi
set +e
k6 run \
  "${K6_ENV_ARGS[@]}" \
  --summary-export "$REPORTS_DIR/k6-summary.json" \
  --out "json=$REPORTS_DIR/k6-results.json" \
  "$K6_SCRIPT"
K6_EXIT=$?
set -e

cleanup
POLL_PID=""
if [[ "$SNAPSHOTS_OK" == true ]]; then
  snapshot_once || warn "snapshot final indisponível"
fi

# Sequential whoami samples right after the load (LOAD_TEST_WHOAMI_PATH,
# default /whoami; vazio desliga): while the HPA still holds any scale-out,
# this shows the pod distribution behind the router.
: >"$REPORTS_DIR/whoami-samples.txt"
if [[ -n "${LOAD_TEST_WHOAMI_PATH:-/whoami}" ]]; then
  for _ in $(seq 1 12); do
    curl -sS -m 5 "$base_url_no_slash${LOAD_TEST_WHOAMI_PATH}" >>"$REPORTS_DIR/whoami-samples.txt" 2>/dev/null || true
    printf '\n' >>"$REPORTS_DIR/whoami-samples.txt"
  done
fi

log "gerando relatório de escala"
python3 "$REPORT_SCRIPT" \
  --reports-dir "$REPORTS_DIR" \
  --track "$TRACK" \
  --namespace "$NAMESPACE" \
  --app-name "$APP_NAME" \
  --url "$base_url_no_slash" \
  --rate "$LOAD_TEST_RATE" \
  --duration "$LOAD_TEST_DURATION" \
  --k6-exit "$K6_EXIT" >/dev/null

log "relatório: $REPORTS_DIR/scale-report.md (k6 exit=$K6_EXIT)"
if [[ "$K6_EXIT" != "0" ]]; then
  die "k6 terminou com exit $K6_EXIT (thresholds/checks falharam); veja $REPORTS_DIR/scale-report.md"
fi
