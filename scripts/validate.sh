#!/usr/bin/env bash
# validate.sh — kubeval schema check + kubectl server-side dry-run on changed manifests
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

step_banner "validate"
enable_error_trap
require_env DEPLOY_ENV

CHANGED_FILE="${CHANGED_FILE:-changed.txt}"
KUBEVAL_BIN="${KUBEVAL_BIN:-kubeval}"
KUBEVAL_K8S_VERSION="${KUBEVAL_K8S_VERSION:-1.28.0}"
FAIL_FAST="${FAIL_FAST:-false}"

# ── Guards ───────────────────────────────────────────────────────────────────
if [[ ! -f "${CHANGED_FILE}" ]]; then
  log_info "No ${CHANGED_FILE} found. Nothing to validate."
  step_done; exit 0
fi

mapfile -t MANIFESTS < "${CHANGED_FILE}"
if [[ ${#MANIFESTS[@]} -eq 0 ]]; then
  log_info "changed.txt is empty. Nothing to validate."
  step_done; exit 0
fi

log_info "Validating ${#MANIFESTS[@]} manifest(s)…"

FAILED=0
FAILED_FILES=()

# ── Security guards ──────────────────────────────────────────────────────────
check_security_constraints() {
  local file="$1"
  local issues=()

  # Reject manifests targeting kube-system
  if grep -qE '^(\s+)?namespace:\s+kube-system' "${file}"; then
    issues+=("targets kube-system namespace")
  fi

  # Reject cluster-admin bindings
  if grep -qE 'cluster-admin' "${file}"; then
    issues+=("references cluster-admin role")
  fi

  # Reject wildcards in RBAC rules
  if grep -qE 'verbs:.*\*|resources:.*\*' "${file}"; then
    issues+=("contains wildcard RBAC verbs/resources")
  fi

  if [[ ${#issues[@]} -gt 0 ]]; then
    log_error "SECURITY VIOLATION in ${file}:"
    for issue in "${issues[@]}"; do
      log_error "  - ${issue}"
    done
    return 1
  fi
  return 0
}

# ── Parallel kubeval ─────────────────────────────────────────────────────────
run_kubeval() {
  local file="$1"
  local out
  if out=$("${KUBEVAL_BIN}" \
      --strict \
      --ignore-missing-schemas \
      --kubernetes-version "${KUBEVAL_K8S_VERSION}" \
      "${file}" 2>&1); then
    log_event "$(extract_service "${file}")" "kubeval-pass" "${file}"
    return 0
  else
    log_error "kubeval FAILED: ${file}"
    echo "${out}" | while IFS= read -r line; do log_error "  ${line}"; done
    return 1
  fi
}

# Run kubeval in parallel (one job per file, bounded to nproc)
KUBEVAL_JOBS=()
declare -A KUBEVAL_PIDS
KUBEVAL_TMPDIR=$(mktemp -d)

for manifest in "${MANIFESTS[@]}"; do
  (
    overall=0
    check_security_constraints "${manifest}" || overall=1
    run_kubeval "${manifest}"               || overall=1
    exit ${overall}
  ) >"${KUBEVAL_TMPDIR}/$(basename "${manifest}").log" 2>&1 &
  KUBEVAL_PIDS[$!]="${manifest}"
done

for pid in "${!KUBEVAL_PIDS[@]}"; do
  manifest="${KUBEVAL_PIDS[$pid]}"
  if ! wait "${pid}"; then
    cat "${KUBEVAL_TMPDIR}/$(basename "${manifest}").log" >&2
    FAILED_FILES+=("${manifest}")
    FAILED=$(( FAILED + 1 ))
    [[ "${FAIL_FAST}" == "true" ]] && break
  else
    cat "${KUBEVAL_TMPDIR}/$(basename "${manifest}").log"
  fi
done
rm -rf "${KUBEVAL_TMPDIR}"

# ── Server-side dry-run ──────────────────────────────────────────────────────
# Must run sequentially (no parallel kubectl to the API server here).
DRY_RUN_FAILED=()

if [[ -n "${KUBECONFIG:-}" ]] || kubectl config view --minify &>/dev/null 2>&1; then
  log_info "Running kubectl server-side dry-run…"
  for manifest in "${MANIFESTS[@]}"; do
    local_fail=0
    log_info "  dry-run: ${manifest}"
    if ! kubectl apply \
        --dry-run=server \
        -f "${manifest}" 2>&1 | while IFS= read -r line; do log_info "    ${line}"; done; then
      DRY_RUN_FAILED+=("${manifest}")
      local_fail=1
    fi
    if [[ ${local_fail} -eq 1 ]]; then
      FAILED_FILES+=("${manifest}")
      FAILED=$(( FAILED + 1 ))
      [[ "${FAIL_FAST}" == "true" ]] && break
    fi
  done
else
  log_warn "No kubeconfig available — skipping server-side dry-run (kubeval only)"
fi

# ── Summary ──────────────────────────────────────────────────────────────────
log_info "Validation complete: $((${#MANIFESTS[@]} - FAILED))/${#MANIFESTS[@]} passed"

if [[ ${FAILED} -gt 0 ]]; then
  log_error "=== VALIDATION FAILURES ==="
  for f in "${FAILED_FILES[@]}"; do
    log_error "  FAIL: ${f}"
  done
  slack_failure ":x: *Validation failed* for ${FAILED} manifest(s) in env \`${DEPLOY_ENV}\`\n$(printf '• %s\n' "${FAILED_FILES[@]}")"
  step_done
  exit 1
fi

log_success "All manifests valid."
slack_success ":white_check_mark: *Validation passed* for ${#MANIFESTS[@]} manifest(s) (env: \`${DEPLOY_ENV}\`)"
step_done

# ── Helpers ──────────────────────────────────────────────────────────────────
extract_service() { echo "$1" | awk -F'/' '{print $2}'; }
