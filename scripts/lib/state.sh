#!/usr/bin/env bash
# lib/state.sh — read/write last-deployed-sha and deploy lock in S3
set -euo pipefail

# ── Dependencies ────────────────────────────────────────────────────────────
# Expects: STATE_BUCKET, DEPLOY_ENV, AWS_REGION
# Optionally sourced after common.sh (log_* functions expected).

STATE_BUCKET="${STATE_BUCKET:-}"
DEPLOY_ENV="${DEPLOY_ENV:-unknown}"
AWS_REGION="${AWS_REGION:-us-east-1}"

_sha_key()  { echo "${DEPLOY_ENV}/last-deployed-sha"; }
_lock_key() { echo "${DEPLOY_ENV}/deploy.lock"; }

# ── SHA state ───────────────────────────────────────────────────────────────
read_last_sha() {
  require_env STATE_BUCKET
  local key
  key="$(_sha_key)"
  local sha
  sha=$(aws s3 cp "s3://${STATE_BUCKET}/${key}" - \
    --region "${AWS_REGION}" 2>/dev/null) || true
  echo "${sha:-}"
}

write_last_sha() {
  local sha="$1"
  require_env STATE_BUCKET
  local key
  key="$(_sha_key)"
  echo "${sha}" | aws s3 cp - "s3://${STATE_BUCKET}/${key}" \
    --region "${AWS_REGION}" \
    --content-type "text/plain" \
    --metadata "pipeline=${PIPELINE_ID:-local},env=${DEPLOY_ENV}"
  log_info "State updated: ${key} → ${sha}"
}

# ── Concurrency lock ────────────────────────────────────────────────────────
# Uses S3 object existence as a mutex. Not perfectly atomic but sufficient for
# a single-pipeline-per-env constraint enforced by Bitbucket's own runner queue.

LOCK_TTL_SECONDS="${LOCK_TTL_SECONDS:-600}"   # 10-minute safety expiry

acquire_lock() {
  require_env STATE_BUCKET
  local key
  key="$(_lock_key)"
  local s3_uri="s3://${STATE_BUCKET}/${key}"

  # Check if a lock already exists
  local existing_lock
  existing_lock=$(aws s3 cp "${s3_uri}" - --region "${AWS_REGION}" 2>/dev/null) || true

  if [[ -n "${existing_lock}" ]]; then
    local lock_time pipeline_id
    lock_time=$(echo "${existing_lock}" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('time',0))" 2>/dev/null || echo 0)
    pipeline_id=$(echo "${existing_lock}" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('pipeline','?'))" 2>/dev/null || echo "?")
    local now
    now=$(date +%s)
    local age=$(( now - lock_time ))

    if (( age < LOCK_TTL_SECONDS )); then
      log_error "Deploy lock held by pipeline ${pipeline_id} (age: ${age}s < TTL: ${LOCK_TTL_SECONDS}s). Aborting."
      exit 1
    else
      log_warn "Stale lock found (age: ${age}s >= TTL: ${LOCK_TTL_SECONDS}s) — overwriting."
    fi
  fi

  local payload
  payload=$(printf '{"pipeline":"%s","env":"%s","time":%s}' \
    "${PIPELINE_ID:-local}" "${DEPLOY_ENV}" "$(date +%s)")
  echo "${payload}" | aws s3 cp - "${s3_uri}" \
    --region "${AWS_REGION}" \
    --content-type "application/json"
  log_info "Deploy lock acquired: ${key}"
}

release_lock() {
  require_env STATE_BUCKET
  local key
  key="$(_lock_key)"
  aws s3 rm "s3://${STATE_BUCKET}/${key}" --region "${AWS_REGION}" 2>/dev/null || true
  log_info "Deploy lock released: ${key}"
}

# Ensure lock is always released on exit
register_lock_cleanup() {
  trap 'release_lock' EXIT
}
