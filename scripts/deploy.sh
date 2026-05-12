#!/usr/bin/env bash
# deploy.sh — ordered kubectl apply of changed manifests with rollout wait + auto-rollback
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=lib/state.sh
source "${SCRIPT_DIR}/lib/state.sh"

step_banner "deploy"
require_env DEPLOY_ENV STATE_BUCKET

CHANGED_FILE="${CHANGED_FILE:-changed.txt}"
ROLLOUT_TIMEOUT="${ROLLOUT_TIMEOUT:-5m}"
PIPELINE_ID="${BITBUCKET_BUILD_NUMBER:-local}"

# Track which workloads we successfully applied so rollback.sh knows what to undo.
APPLIED_WORKLOADS_FILE="applied-workloads.txt"
: > "${APPLIED_WORKLOADS_FILE}"

# ── Guards ────────────────────────────────────────────────────────────────────
if [[ ! -f "${CHANGED_FILE}" ]]; then
  log_info "No ${CHANGED_FILE}. Nothing to deploy."
  step_done; exit 0
fi

mapfile -t ALL_MANIFESTS < "${CHANGED_FILE}"
if [[ ${#ALL_MANIFESTS[@]} -eq 0 ]]; then
  log_info "changed.txt is empty. Nothing to deploy."
  step_done; exit 0
fi

HEAD_SHA="$(cat current-sha.txt 2>/dev/null || git rev-parse HEAD)"
log_info "Deploying ${#ALL_MANIFESTS[@]} manifest(s) at SHA ${HEAD_SHA}"

# ── Ordering: Namespaces → ConfigMaps/Secrets → everything else ───────────────
declare -a TIER1=()   # Namespace
declare -a TIER2=()   # ConfigMap, Secret
declare -a TIER3=()   # everything else (Deployment, Service, Ingress, …)

classify_manifest() {
  local file="$1"
  local kind
  kind=$(grep -m1 '^kind:' "${file}" | awk '{print $2}' | tr -d '"'"'" || echo "Unknown")
  case "${kind}" in
    Namespace)           TIER1+=("${file}") ;;
    ConfigMap|Secret)    TIER2+=("${file}") ;;
    *)                   TIER3+=("${file}") ;;
  esac
}

for manifest in "${ALL_MANIFESTS[@]}"; do
  classify_manifest "${manifest}"
done

ORDERED=("${TIER1[@]}" "${TIER2[@]}" "${TIER3[@]}")
log_info "Apply order: ${#TIER1[@]} Namespace(s), ${#TIER2[@]} ConfigMap/Secret(s), ${#TIER3[@]} other(s)"

# ── Apply helper ──────────────────────────────────────────────────────────────
apply_manifest() {
  local file="$1"
  local svc
  svc="$(extract_service "${file}")"

  # Inject audit annotation before apply (works on a temp copy to avoid modifying tracked file)
  local tmp_file
  tmp_file="$(mktemp --suffix=.yaml)"
  cp "${file}" "${tmp_file}"
  inject_deploy_annotation "${tmp_file}"

  log_event "${svc}" "applying" "${file}"

  local out exit_code=0
  out=$(kubectl apply -f "${tmp_file}" 2>&1) || exit_code=$?
  rm -f "${tmp_file}"

  if [[ ${exit_code} -ne 0 ]]; then
    log_error "kubectl apply failed for ${file} (exit ${exit_code}):"
    echo "${out}" | while IFS= read -r line; do log_error "  ${line}"; done
    return ${exit_code}
  fi

  echo "${out}" | while IFS= read -r line; do log_info "  ${line}"; done

  # Record namespace/kind/name for potential rollback
  local kind namespace name
  kind=$(grep -m1 '^kind:' "${file}" | awk '{print $2}' | tr -d '"'"'")
  namespace=$(grep -m1 '^  namespace:' "${file}" | awk '{print $2}' | tr -d '"'"'" || echo "default")
  name=$(grep -m1 '^  name:' "${file}" | awk '{print $2}' | tr -d '"'"'")

  if [[ "${kind}" =~ ^(Deployment|StatefulSet|DaemonSet)$ ]]; then
    echo "${namespace}/${kind}/${name}" >> "${APPLIED_WORKLOADS_FILE}"
  fi

  log_event "${svc}" "applied" "${file}"
}

# ── Rollout wait helper ───────────────────────────────────────────────────────
wait_rollout() {
  local namespace="$1" kind="$2" name="$3"
  log_info "Waiting for rollout: ${kind}/${name} in ${namespace} (timeout: ${ROLLOUT_TIMEOUT})"
  if ! kubectl rollout status \
      "${kind}/${name}" \
      -n "${namespace}" \
      --timeout="${ROLLOUT_TIMEOUT}"; then
    log_error "Rollout timed out or failed: ${kind}/${name} in ${namespace}"
    return 1
  fi
  log_event "${name}" "rollout-complete" "${namespace}/${kind}/${name}"
}

# ── Lock + deploy ─────────────────────────────────────────────────────────────
acquire_lock
register_lock_cleanup

DEPLOY_FAILED=0
FAILED_MANIFEST=""

for manifest in "${ORDERED[@]}"; do
  if ! apply_manifest "${manifest}"; then
    DEPLOY_FAILED=1
    FAILED_MANIFEST="${manifest}"
    break
  fi
done

# ── Rollout waits ─────────────────────────────────────────────────────────────
if [[ ${DEPLOY_FAILED} -eq 0 ]] && [[ -s "${APPLIED_WORKLOADS_FILE}" ]]; then
  while IFS='/' read -r namespace kind name; do
    if ! wait_rollout "${namespace}" "${kind}" "${name}"; then
      DEPLOY_FAILED=1
      FAILED_MANIFEST="${namespace}/${kind}/${name}"
      break
    fi
  done < "${APPLIED_WORKLOADS_FILE}"
fi

# ── Handle failure: trigger rollback ─────────────────────────────────────────
if [[ ${DEPLOY_FAILED} -eq 1 ]]; then
  log_error "Deploy failed at: ${FAILED_MANIFEST}"
  slack_failure ":rotating_light: *Deploy FAILED* (env: \`${DEPLOY_ENV}\`, pipeline: \`${PIPELINE_ID}\`)\nFailed resource: \`${FAILED_MANIFEST}\`\nInitiating automatic rollback…"

  if [[ -s "${APPLIED_WORKLOADS_FILE}" ]]; then
    log_info "Triggering auto-rollback via rollback.sh…"
    ROLLBACK_MODE=auto \
    APPLIED_WORKLOADS_FILE="${APPLIED_WORKLOADS_FILE}" \
      "${SCRIPT_DIR}/rollback.sh" || true
  fi
  step_done
  exit 1
fi

# ── Record state on success ───────────────────────────────────────────────────
write_last_sha "${HEAD_SHA}"
log_success "All ${#ALL_MANIFESTS[@]} manifest(s) deployed and rolled out successfully."
slack_success ":rocket: *Deploy complete* (env: \`${DEPLOY_ENV}\`, pipeline: \`${PIPELINE_ID}\`)\n${#ALL_MANIFESTS[@]} manifest(s) applied at \`${HEAD_SHA}\`"
step_done

# ── Helpers ───────────────────────────────────────────────────────────────────
extract_service() { echo "$1" | awk -F'/' '{print $2}'; }
