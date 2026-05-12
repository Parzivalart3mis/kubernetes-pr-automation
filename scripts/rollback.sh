#!/usr/bin/env bash
# rollback.sh — auto-rollback (called by deploy.sh on failure) or manual rollback to a SHA
#
# ROLLBACK_MODE=auto   : undo each workload in APPLIED_WORKLOADS_FILE
# ROLLBACK_MODE=manual : check out manifests at TARGET_SHA, apply them
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=lib/state.sh
source "${SCRIPT_DIR}/lib/state.sh"

step_banner "rollback"
enable_error_trap
require_env DEPLOY_ENV

ROLLBACK_MODE="${ROLLBACK_MODE:-auto}"
APPLIED_WORKLOADS_FILE="${APPLIED_WORKLOADS_FILE:-applied-workloads.txt}"
TARGET_SHA="${TARGET_SHA:-}"
ROLLOUT_TIMEOUT="${ROLLOUT_TIMEOUT:-5m}"
PIPELINE_ID="${BITBUCKET_BUILD_NUMBER:-local}"

# ── Helpers ───────────────────────────────────────────────────────────────────
rollback_workload() {
  local namespace="$1" kind="$2" name="$3"
  log_info "Rolling back ${kind}/${name} in ${namespace}…"

  local exit_code=0
  kubectl rollout undo "${kind}/${name}" -n "${namespace}" 2>&1 \
    | while IFS= read -r line; do log_info "  ${line}"; done || exit_code=$?

  if [[ ${exit_code} -ne 0 ]]; then
    log_error "rollout undo failed for ${kind}/${name} in ${namespace}"
    return ${exit_code}
  fi

  log_info "Waiting for rollback rollout: ${kind}/${name} in ${namespace}"
  if ! kubectl rollout status \
      "${kind}/${name}" \
      -n "${namespace}" \
      --timeout="${ROLLOUT_TIMEOUT}"; then
    log_error "Rollback rollout timed out: ${kind}/${name} in ${namespace}"
    return 1
  fi

  log_event "${name}" "rolled-back" "${namespace}/${kind}/${name}"
}

# ── AUTO MODE ─────────────────────────────────────────────────────────────────
auto_rollback() {
  if [[ ! -f "${APPLIED_WORKLOADS_FILE}" ]] || [[ ! -s "${APPLIED_WORKLOADS_FILE}" ]]; then
    log_warn "No applied workloads file found — nothing to roll back automatically."
    return 0
  fi

  log_info "=== AUTO ROLLBACK ==="
  local failed=0
  local rolled_back=()
  local roll_failed=()

  while IFS='/' read -r namespace kind name; do
    [[ -z "${name}" ]] && continue
    if rollback_workload "${namespace}" "${kind}" "${name}"; then
      rolled_back+=("${namespace}/${kind}/${name}")
    else
      roll_failed+=("${namespace}/${kind}/${name}")
      failed=$(( failed + 1 ))
    fi
  done < "${APPLIED_WORKLOADS_FILE}"

  local summary
  summary=$(printf "Rolled back: %d, Failed: %d\n" "${#rolled_back[@]}" "${#roll_failed[@]}")
  log_info "${summary}"

  if [[ ${failed} -gt 0 ]]; then
    log_error "Some rollbacks failed:"
    for r in "${roll_failed[@]}"; do log_error "  ${r}"; done
    slack_failure ":warning: *Auto-rollback PARTIAL* (env: \`${DEPLOY_ENV}\`, pipeline: \`${PIPELINE_ID}\`)\n${summary}\nManual intervention may be required."
    return 1
  fi

  slack_warning ":rewind: *Auto-rollback complete* (env: \`${DEPLOY_ENV}\`, pipeline: \`${PIPELINE_ID}\`)\n${summary}\nSuccessfully rolled back:\n$(printf '• %s\n' "${rolled_back[@]}")"
  log_success "Auto-rollback complete."
}

# ── MANUAL MODE ───────────────────────────────────────────────────────────────
manual_rollback() {
  if [[ -z "${TARGET_SHA}" ]]; then
    log_error "TARGET_SHA must be set for manual rollback mode."
    exit 1
  fi

  require_env STATE_BUCKET

  log_info "=== MANUAL ROLLBACK to SHA: ${TARGET_SHA} ==="

  # Verify the SHA exists
  if ! git cat-file -e "${TARGET_SHA}^{commit}" 2>/dev/null; then
    log_error "Target SHA ${TARGET_SHA} not found in repo history."
    exit 1
  fi

  # Check out manifests at target SHA into a temp workspace
  local tmp_dir
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "${tmp_dir}"' RETURN

  log_info "Checking out manifests at ${TARGET_SHA}…"
  git worktree add "${tmp_dir}/tree" "${TARGET_SHA}" --detach 2>&1 | \
    while IFS= read -r line; do log_info "  ${line}"; done

  local manifest_glob="${tmp_dir}/tree/services/***/k8s/${DEPLOY_ENV}/*.yaml"
  # shellcheck disable=SC2206
  local manifests=( ${manifest_glob} )

  if [[ ${#manifests[@]} -eq 0 ]] || [[ ! -f "${manifests[0]}" ]]; then
    log_warn "No manifests found at ${TARGET_SHA} for env ${DEPLOY_ENV}. Aborting."
    git worktree remove "${tmp_dir}/tree" --force 2>/dev/null || true
    return 1
  fi

  log_info "Applying ${#manifests[@]} manifest(s) from ${TARGET_SHA}…"
  local failed=0
  local applied=()

  for manifest in "${manifests[@]}"; do
    local rel_path="${manifest#"${tmp_dir}/tree/"}"
    local svc
    svc="$(echo "${rel_path}" | awk -F'/' '{print $2}')"

    log_event "${svc}" "manual-rollback-apply" "${rel_path}"
    local tmp_annotated
    tmp_annotated="$(mktemp --suffix=.yaml)"
    cp "${manifest}" "${tmp_annotated}"
    inject_deploy_annotation "${tmp_annotated}"

    if kubectl apply -f "${tmp_annotated}" 2>&1 | \
        while IFS= read -r line; do log_info "  ${line}"; done; then
      applied+=("${rel_path}")
    else
      log_error "Failed to apply ${rel_path}"
      failed=$(( failed + 1 ))
    fi
    rm -f "${tmp_annotated}"
  done

  git worktree remove "${tmp_dir}/tree" --force 2>/dev/null || true

  local summary="Applied: ${#applied[@]}, Failed: ${failed}"
  log_info "${summary}"

  if [[ ${failed} -gt 0 ]]; then
    slack_failure ":warning: *Manual rollback PARTIAL* (env: \`${DEPLOY_ENV}\`, pipeline: \`${PIPELINE_ID}\`)\nTarget SHA: \`${TARGET_SHA}\`\n${summary}"
    return 1
  fi

  # Update state SHA to the rollback target
  write_last_sha "${TARGET_SHA}"

  slack_warning ":rewind: *Manual rollback complete* (env: \`${DEPLOY_ENV}\`, pipeline: \`${PIPELINE_ID}\`)\nRolled back to \`${TARGET_SHA}\`\n${#applied[@]} manifest(s) applied."
  log_success "Manual rollback to ${TARGET_SHA} complete."
}

# ── Dispatch ──────────────────────────────────────────────────────────────────
case "${ROLLBACK_MODE}" in
  auto)   auto_rollback   ;;
  manual) manual_rollback ;;
  *)
    log_error "Unknown ROLLBACK_MODE: ${ROLLBACK_MODE}. Expected 'auto' or 'manual'."
    exit 1
    ;;
esac

step_done
