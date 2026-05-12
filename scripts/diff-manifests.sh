#!/usr/bin/env bash
# diff-manifests.sh — detect changed K8s manifests vs last successful deploy SHA
#
# Outputs: changed.txt (newline-separated list of changed manifest paths)
# Exit 0 always; callers check if changed.txt is empty.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=lib/state.sh
source "${SCRIPT_DIR}/lib/state.sh"

# ── Helpers ── (defined early so sourcing for unit tests exposes them)
extract_service() {
  # services/<svc>/k8s/<env>/<file>.yaml → <svc>
  echo "$1" | awk -F'/' '{print $2}'
}

step_banner "diff-manifests"
enable_error_trap
require_env DEPLOY_ENV STATE_BUCKET

OUTPUT_FILE="${OUTPUT_FILE:-changed.txt}"
: > "${OUTPUT_FILE}"   # truncate / create

# ── Resolve diff base SHA ────────────────────────────────────────────────────
LAST_SHA="$(read_last_sha)"
HEAD_SHA="$(git rev-parse HEAD)"

log_info "HEAD SHA: ${HEAD_SHA}"

if [[ -z "${LAST_SHA}" ]]; then
  log_warn "No last-deployed SHA found in s3://${STATE_BUCKET}/$(_sha_key). First run — deploying ALL manifests."
  # List everything instead of diffing
  git ls-files "services/***/k8s/${DEPLOY_ENV}/*.yaml" \
    | grep -E "^services/.+/k8s/${DEPLOY_ENV}/[^/]+\.yaml$" \
    > "${OUTPUT_FILE}" || true
else
  log_info "Last deployed SHA: ${LAST_SHA}"

  # Validate that LAST_SHA still exists in the repo (guards against force-pushes)
  if ! git cat-file -e "${LAST_SHA}^{commit}" 2>/dev/null; then
    log_warn "Last-deployed SHA ${LAST_SHA} not found in repo history. Falling back to full deploy."
    git ls-files "services/***/k8s/${DEPLOY_ENV}/*.yaml" \
      | grep -E "^services/.+/k8s/${DEPLOY_ENV}/[^/]+\.yaml$" \
      > "${OUTPUT_FILE}" || true
  else
    # Core diff: changed + added files only (deleted handled by rollback, not apply)
    git diff --name-only --diff-filter=ACMR "${LAST_SHA}" "${HEAD_SHA}" \
      -- "services/**/k8s/${DEPLOY_ENV}/*.yaml" \
      | grep -E "^services/.+/k8s/${DEPLOY_ENV}/[^/]+\.yaml$" \
      > "${OUTPUT_FILE}" || true
  fi
fi

# ── Idempotency guard ────────────────────────────────────────────────────────
# Re-running on the same SHA is a no-op.
if [[ "${LAST_SHA}" == "${HEAD_SHA}" ]]; then
  log_info "HEAD matches last-deployed SHA (${HEAD_SHA}). Nothing to deploy."
  : > "${OUTPUT_FILE}"
fi

# ── Report ───────────────────────────────────────────────────────────────────
CHANGED_COUNT=$(wc -l < "${OUTPUT_FILE}" | tr -d ' ')

if [[ "${CHANGED_COUNT}" -eq 0 ]]; then
  log_info "No manifest changes detected. Skipping deploy."
else
  log_info "Detected ${CHANGED_COUNT} changed manifest(s):"
  while IFS= read -r path; do
    log_event "$(extract_service "${path}")" "changed" "${path}"
  done < "${OUTPUT_FILE}"
fi

# Export for downstream steps via Bitbucket artifacts
echo "${HEAD_SHA}" > current-sha.txt
echo "${LAST_SHA:-}" > previous-sha.txt

step_done
