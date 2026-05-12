#!/usr/bin/env bats
# tests/validate.bats — tests for validate.sh security guards and kubeval logic
#
# kubeval and kubectl are stubbed so tests run without cluster access.

bats_require_minimum_version 1.5.0

SCRIPTS_DIR="${BATS_TEST_DIRNAME}/../scripts"
FIXTURES_DIR="${BATS_TEST_DIRNAME}/fixtures"

setup() {
  WORK_DIR="$(mktemp -d)"
  STUB_BIN="${WORK_DIR}/stub-bin"
  mkdir -p "${STUB_BIN}"

  # Default kubeval stub: passes everything
  cat > "${STUB_BIN}/kubeval" <<'STUB'
#!/usr/bin/env bash
# If KUBEVAL_STUB_FAIL is set to 1, fail for files matching KUBEVAL_STUB_FAIL_PATTERN
for arg in "$@"; do
  if [[ -f "${arg}" ]] && [[ "${KUBEVAL_STUB_FAIL:-0}" == "1" ]]; then
    if grep -q "${KUBEVAL_STUB_FAIL_PATTERN:-NOMATCH}" "${arg}" 2>/dev/null; then
      echo "WARN - ${arg} is not valid under Kubernetes version 1.28.0"
      exit 1
    fi
  fi
done
echo "PASS - All files contain valid Kubernetes YAML"
exit 0
STUB
  chmod +x "${STUB_BIN}/kubeval"

  # Default kubectl stub: passes everything
  cat > "${STUB_BIN}/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl stub: $*" >&2
exit 0
STUB
  chmod +x "${STUB_BIN}/kubectl"

  # aws stub (for Slack and CW which we suppress)
  cat > "${STUB_BIN}/aws" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
  chmod +x "${STUB_BIN}/aws"

  # curl stub (for Slack notify)
  cat > "${STUB_BIN}/curl" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
  chmod +x "${STUB_BIN}/curl"

  export PATH="${STUB_BIN}:${PATH}"
  export KUBEVAL_BIN="${STUB_BIN}/kubeval"
  export CHANGED_FILE="${WORK_DIR}/changed.txt"
  export DEPLOY_ENV="staging"
  export SLACK_WEBHOOK_URL=""
  export KUBECONFIG=""   # disable server-side dry-run
}

teardown() {
  rm -rf "${WORK_DIR}"
}

# ── Tests ─────────────────────────────────────────────────────────────────────

@test "passes when changed.txt is empty" {
  : > "${CHANGED_FILE}"
  run bash "${SCRIPTS_DIR}/validate.sh"
  [ "${status}" -eq 0 ]
}

@test "passes when changed.txt does not exist" {
  rm -f "${CHANGED_FILE}"
  run bash "${SCRIPTS_DIR}/validate.sh"
  [ "${status}" -eq 0 ]
}

@test "valid deployment passes validation" {
  echo "${FIXTURES_DIR}/valid-deployment.yaml" > "${CHANGED_FILE}"
  run bash "${SCRIPTS_DIR}/validate.sh"
  [ "${status}" -eq 0 ]
}

@test "valid configmap passes validation" {
  echo "${FIXTURES_DIR}/valid-configmap.yaml" > "${CHANGED_FILE}"
  run bash "${SCRIPTS_DIR}/validate.sh"
  [ "${status}" -eq 0 ]
}

@test "kubeval failure causes non-zero exit" {
  echo "${FIXTURES_DIR}/invalid-deployment.yaml" > "${CHANGED_FILE}"
  export KUBEVAL_STUB_FAIL=1
  export KUBEVAL_STUB_FAIL_PATTERN="broken-svc"
  run bash "${SCRIPTS_DIR}/validate.sh"
  [ "${status}" -ne 0 ]
}

@test "kube-system namespace rejected by security guard" {
  echo "${FIXTURES_DIR}/kube-system-deployment.yaml" > "${CHANGED_FILE}"
  run bash "${SCRIPTS_DIR}/validate.sh"
  [ "${status}" -ne 0 ]
  echo "${output}" | grep -qi "SECURITY VIOLATION\|kube-system"
}

@test "cluster-admin binding rejected by security guard" {
  echo "${FIXTURES_DIR}/cluster-admin-binding.yaml" > "${CHANGED_FILE}"
  run bash "${SCRIPTS_DIR}/validate.sh"
  [ "${status}" -ne 0 ]
  echo "${output}" | grep -qi "SECURITY VIOLATION\|cluster-admin"
}

@test "multiple files: one valid one invalid — fails overall" {
  printf '%s\n%s\n' \
    "${FIXTURES_DIR}/valid-deployment.yaml" \
    "${FIXTURES_DIR}/invalid-deployment.yaml" \
    > "${CHANGED_FILE}"
  export KUBEVAL_STUB_FAIL=1
  export KUBEVAL_STUB_FAIL_PATTERN="broken-svc"
  run bash "${SCRIPTS_DIR}/validate.sh"
  [ "${status}" -ne 0 ]
}

@test "multiple files: all valid — passes overall" {
  printf '%s\n%s\n' \
    "${FIXTURES_DIR}/valid-deployment.yaml" \
    "${FIXTURES_DIR}/valid-configmap.yaml" \
    > "${CHANGED_FILE}"
  run bash "${SCRIPTS_DIR}/validate.sh"
  [ "${status}" -eq 0 ]
}

@test "multi-service multi-file scenario passes" {
  ALPHA="${FIXTURES_DIR}/multi-service/services/svc-alpha/k8s/staging/deployment.yaml"
  BETA="${FIXTURES_DIR}/multi-service/services/svc-beta/k8s/staging/deployment.yaml"
  printf '%s\n%s\n' "${ALPHA}" "${BETA}" > "${CHANGED_FILE}"
  run bash "${SCRIPTS_DIR}/validate.sh"
  [ "${status}" -eq 0 ]
}

@test "fail fast mode stops on first failure" {
  printf '%s\n%s\n%s\n' \
    "${FIXTURES_DIR}/kube-system-deployment.yaml" \
    "${FIXTURES_DIR}/valid-deployment.yaml" \
    "${FIXTURES_DIR}/valid-configmap.yaml" \
    > "${CHANGED_FILE}"
  export FAIL_FAST=true
  run bash "${SCRIPTS_DIR}/validate.sh"
  [ "${status}" -ne 0 ]
}

@test "wildcard RBAC verbs rejected" {
  cat > "${WORK_DIR}/wildcard-rbac.yaml" <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: too-permissive
  namespace: example
rules:
  - apiGroups: ["*"]
    resources: ["*"]
    verbs: ["*"]
EOF
  echo "${WORK_DIR}/wildcard-rbac.yaml" > "${CHANGED_FILE}"
  run bash "${SCRIPTS_DIR}/validate.sh"
  [ "${status}" -ne 0 ]
  echo "${output}" | grep -qi "SECURITY VIOLATION\|wildcard"
}

@test "summary output lists failed files" {
  echo "${FIXTURES_DIR}/kube-system-deployment.yaml" > "${CHANGED_FILE}"
  run bash "${SCRIPTS_DIR}/validate.sh"
  [ "${status}" -ne 0 ]
  echo "${output}" | grep -q "FAIL:"
}
