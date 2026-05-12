#!/usr/bin/env bash
# lib/common.sh — structured logging, error trapping, Slack + CloudWatch notifications
set -euo pipefail

# ── Environment defaults ────────────────────────────────────────────────────
DEPLOY_ENV="${DEPLOY_ENV:-unknown}"
PIPELINE_ID="${BITBUCKET_BUILD_NUMBER:-local}"
LOG_STREAM="${CLOUDWATCH_LOG_STREAM:-pipeline-${PIPELINE_ID}}"
LOG_GROUP="${CLOUDWATCH_LOG_GROUP:-/k8s-deploy}"
SLACK_WEBHOOK_URL="${SLACK_WEBHOOK_URL:-}"
CW_REGION="${AWS_REGION:-us-east-1}"
_CW_SEQ_TOKEN=""

# ── Structured JSON logger ──────────────────────────────────────────────────
log() {
  local level="$1"; shift
  local message="$*"
  local timestamp
  timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '{"timestamp":"%s","level":"%s","step":"%s","env":"%s","pipeline":"%s","message":"%s"}\n' \
    "${timestamp}" "${level}" "${STEP_NAME:-unknown}" "${DEPLOY_ENV}" "${PIPELINE_ID}" \
    "$(echo "${message}" | sed 's/"/\\"/g')"
}

log_info()    { log INFO    "$@"; }
log_warn()    { log WARNING "$@"; }
log_error()   { log ERROR   "$@" >&2; }
log_success() { log SUCCESS "$@"; }

log_event() {
  local service="$1" status="$2" message="${3:-}"
  local timestamp
  timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '{"timestamp":"%s","step":"%s","env":"%s","service":"%s","status":"%s","pipeline":"%s","message":"%s"}\n' \
    "${timestamp}" "${STEP_NAME:-unknown}" "${DEPLOY_ENV}" "${service}" "${status}" \
    "${PIPELINE_ID}" "$(echo "${message}" | sed 's/"/\\"/g')"
}

# ── Error trap ──────────────────────────────────────────────────────────────
_error_trap() {
  local exit_code=$? line="${BASH_LINENO[0]}" cmd="${BASH_COMMAND}"
  log_error "Command failed (exit ${exit_code}) at line ${line}: ${cmd}"
  slack_notify "danger" ":x: *Deploy failed* in \`${STEP_NAME:-unknown}\` (env: \`${DEPLOY_ENV}\`, pipeline: \`${PIPELINE_ID}\`)\nFailed at line ${line}: \`${cmd}\`"
  cw_flush
}

enable_error_trap() {
  trap '_error_trap' ERR
}

# ── Slack notifications ─────────────────────────────────────────────────────
slack_notify() {
  local color="${1:-good}"
  local text="${2:-}"
  [[ -z "${SLACK_WEBHOOK_URL}" ]] && { log_warn "SLACK_WEBHOOK_URL not set — skipping Slack notify"; return 0; }

  local payload
  payload=$(printf '{"attachments":[{"color":"%s","text":"%s","footer":"k8s-deploy | env: %s | pipeline: %s","ts":%s}]}' \
    "${color}" \
    "$(echo "${text}" | sed 's/"/\\"/g; s/$/\\n/' | tr -d '\n')" \
    "${DEPLOY_ENV}" "${PIPELINE_ID}" "$(date +%s)")

  curl -s -X POST -H 'Content-type: application/json' \
    --data "${payload}" \
    "${SLACK_WEBHOOK_URL}" >/dev/null || log_warn "Slack notify failed (non-fatal)"
}

slack_success() { slack_notify "good"    "$@"; }
slack_failure() { slack_notify "danger"  "$@"; }
slack_warning() { slack_notify "warning" "$@"; }

# ── CloudWatch log shipping ─────────────────────────────────────────────────
# Buffers log lines and ships them in one batch at the end of a step.
_CW_BUFFER=()

cw_log() {
  local message="$*"
  local epoch_ms
  epoch_ms=$(date +%s%3N)
  _CW_BUFFER+=("{\"timestamp\":${epoch_ms},\"message\":\"$(echo "${message}" | sed 's/"/\\"/g')\"}")
}

cw_flush() {
  [[ ${#_CW_BUFFER[@]} -eq 0 ]] && return 0
  command -v aws &>/dev/null || { log_warn "aws CLI not found — skipping CloudWatch flush"; return 0; }

  # Ensure log group + stream exist
  aws logs create-log-group --log-group-name "${LOG_GROUP}" --region "${CW_REGION}" 2>/dev/null || true
  aws logs create-log-stream \
    --log-group-name "${LOG_GROUP}" \
    --log-stream-name "${LOG_STREAM}" \
    --region "${CW_REGION}" 2>/dev/null || true

  local events
  events="[$(IFS=','; echo "${_CW_BUFFER[*]}")]"

  local args=()
  args+=(logs put-log-events)
  args+=(--log-group-name "${LOG_GROUP}")
  args+=(--log-stream-name "${LOG_STREAM}")
  args+=(--log-events "${events}")
  args+=(--region "${CW_REGION}")
  [[ -n "${_CW_SEQ_TOKEN}" ]] && args+=(--sequence-token "${_CW_SEQ_TOKEN}")

  _CW_SEQ_TOKEN=$(aws "${args[@]}" --query 'nextSequenceToken' --output text 2>/dev/null) || \
    log_warn "CloudWatch put-log-events failed (non-fatal)"

  _CW_BUFFER=()
}

# Tee every log line to the CW buffer automatically
_orig_log=$(declare -f log)
log() {
  local level="$1"; shift
  local message="$*"
  local timestamp
  timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  local line
  line=$(printf '{"timestamp":"%s","level":"%s","step":"%s","env":"%s","pipeline":"%s","message":"%s"}' \
    "${timestamp}" "${level}" "${STEP_NAME:-unknown}" "${DEPLOY_ENV}" "${PIPELINE_ID}" \
    "$(echo "${message}" | sed 's/"/\\"/g')")
  echo "${line}"
  cw_log "${line}"
}

# ── Annotation injector ─────────────────────────────────────────────────────
# Adds bitbucket.org/deployed-by annotation to a manifest file (in-place, temp file swap).
inject_deploy_annotation() {
  local manifest="$1"
  command -v python3 &>/dev/null || { log_warn "python3 not found — skipping annotation injection"; return 0; }
  python3 - "${manifest}" "${PIPELINE_ID}" <<'PYEOF'
import sys, re, os

path, pipeline_id = sys.argv[1], sys.argv[2]
annotation_key = "bitbucket.org/deployed-by"
annotation_val = pipeline_id

with open(path) as f:
    content = f.read()

# Inject under metadata.annotations — handles cases where annotations key may be absent.
if "annotations:" in content:
    # Insert into existing annotations block
    content = re.sub(
        r'(annotations:\s*\n)',
        lambda m: m.group(0) + f'    {annotation_key}: "{annotation_val}"\n',
        content,
        count=1,
    )
else:
    # Insert annotations block under metadata
    content = re.sub(
        r'(metadata:\s*\n)',
        lambda m: m.group(0) + f'  annotations:\n    {annotation_key}: "{annotation_val}"\n',
        content,
        count=1,
    )

tmp = path + ".annotated"
with open(tmp, "w") as f:
    f.write(content)
os.replace(tmp, path)
PYEOF
}

# ── Misc helpers ────────────────────────────────────────────────────────────
require_env() {
  local var
  for var in "$@"; do
    if [[ -z "${!var:-}" ]]; then
      log_error "Required environment variable \$${var} is not set"
      exit 1
    fi
  done
}

step_banner() {
  local name="$1"
  export STEP_NAME="${name}"
  log_info "===== BEGIN STEP: ${name} ====="
}

step_done() {
  log_success "===== DONE STEP: ${STEP_NAME:-unknown} ====="
  cw_flush
}
