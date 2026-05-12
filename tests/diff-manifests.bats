#!/usr/bin/env bats
# tests/diff-manifests.bats — unit tests for diff-manifests.sh logic
#
# Tests run against a temporary git repo with controlled commits.
# AWS S3 calls are stubbed via PATH-priority shims.

bats_require_minimum_version 1.5.0

SCRIPTS_DIR="${BATS_TEST_DIRNAME}/../scripts"
FIXTURES_DIR="${BATS_TEST_DIRNAME}/fixtures"

# ── Stubs ─────────────────────────────────────────────────────────────────────
setup() {
  # Create a temp directory that acts as our workspace
  WORK_DIR="$(mktemp -d)"
  STUB_BIN="${WORK_DIR}/stub-bin"
  mkdir -p "${STUB_BIN}"

  # Stub aws so S3 calls don't hit real AWS
  cat > "${STUB_BIN}/aws" <<'STUB'
#!/usr/bin/env bash
# Minimal aws stub for tests
case "$*" in
  *s3\ cp*--*) cat "${AWS_STUB_SHA_FILE:-/dev/null}" 2>/dev/null; exit "${AWS_STUB_EXIT:-0}" ;;
  *s3\ cp*) echo "${AWS_STUB_SHA:-}" > /dev/null; exit "${AWS_STUB_EXIT:-0}" ;;
  *) exit 0 ;;
esac
STUB
  chmod +x "${STUB_BIN}/aws"

  export PATH="${STUB_BIN}:${PATH}"
  export STATE_BUCKET="test-bucket"
  export AWS_REGION="us-east-1"
  export OUTPUT_FILE="${WORK_DIR}/changed.txt"
  export SLACK_WEBHOOK_URL=""  # suppress Slack calls

  # Build a minimal git repo for diffing
  GIT_REPO="${WORK_DIR}/repo"
  mkdir -p "${GIT_REPO}"
  cd "${GIT_REPO}"
  git init -q
  git config user.email "test@test.com"
  git config user.name "Test"

  # Initial commit (becomes last-deployed SHA)
  mkdir -p services/svc-a/k8s/staging services/svc-b/k8s/staging services/svc-a/k8s/prod
  echo "v1" > services/svc-a/k8s/staging/deployment.yaml
  echo "v1" > services/svc-b/k8s/staging/deployment.yaml
  echo "v1" > services/svc-a/k8s/prod/deployment.yaml
  git add .
  git commit -q -m "initial"
  BASE_SHA="$(git rev-parse HEAD)"
  export BASE_SHA
}

teardown() {
  rm -rf "${WORK_DIR}"
}

# ── Helper to set the stubbed "last SHA" returned by S3 ───────────────────────
stub_last_sha() {
  local sha="$1"
  local sha_file="${WORK_DIR}/last-sha.txt"
  echo "${sha}" > "${sha_file}"
  cat > "${STUB_BIN}/aws" <<STUB
#!/usr/bin/env bash
case "\$*" in
  *s3\ cp*last-deployed-sha\ -*)
    cat "${sha_file}" 2>/dev/null; exit 0 ;;
  *s3\ cp*) exit 0 ;;
  *) exit 0 ;;
esac
STUB
  chmod +x "${STUB_BIN}/aws"
}

# ── Helper: commit a change to a file ────────────────────────────────────────
add_commit() {
  local file="$1" content="${2:-changed}"
  echo "${content}" > "${file}"
  git add "${file}"
  git commit -q -m "update ${file}"
}

# ── Tests ─────────────────────────────────────────────────────────────────────

@test "no changes: same SHA → empty changed.txt" {
  cd "${GIT_REPO}"
  stub_last_sha "${BASE_SHA}"
  export DEPLOY_ENV="staging"

  run bash "${SCRIPTS_DIR}/diff-manifests.sh"
  [ "${status}" -eq 0 ]

  [ -f "${OUTPUT_FILE}" ]
  COUNT=$(wc -l < "${OUTPUT_FILE}" | tr -d ' ')
  [ "${COUNT}" -eq 0 ]
}

@test "single service change in staging detected" {
  cd "${GIT_REPO}"
  stub_last_sha "${BASE_SHA}"
  add_commit "services/svc-a/k8s/staging/deployment.yaml" "v2"
  export DEPLOY_ENV="staging"

  run bash "${SCRIPTS_DIR}/diff-manifests.sh"
  [ "${status}" -eq 0 ]

  grep -q "services/svc-a/k8s/staging/deployment.yaml" "${OUTPUT_FILE}"
  COUNT=$(wc -l < "${OUTPUT_FILE}" | tr -d ' ')
  [ "${COUNT}" -eq 1 ]
}

@test "change in prod not included when DEPLOY_ENV=staging" {
  cd "${GIT_REPO}"
  stub_last_sha "${BASE_SHA}"
  add_commit "services/svc-a/k8s/prod/deployment.yaml" "v2-prod"
  export DEPLOY_ENV="staging"

  run bash "${SCRIPTS_DIR}/diff-manifests.sh"
  [ "${status}" -eq 0 ]

  COUNT=$(wc -l < "${OUTPUT_FILE}" | tr -d ' ')
  [ "${COUNT}" -eq 0 ]
}

@test "multi-service change: both files detected" {
  cd "${GIT_REPO}"
  stub_last_sha "${BASE_SHA}"

  add_commit "services/svc-a/k8s/staging/deployment.yaml" "v2-a"
  add_commit "services/svc-b/k8s/staging/deployment.yaml" "v2-b"
  export DEPLOY_ENV="staging"

  run bash "${SCRIPTS_DIR}/diff-manifests.sh"
  [ "${status}" -eq 0 ]

  grep -q "services/svc-a/k8s/staging/deployment.yaml" "${OUTPUT_FILE}"
  grep -q "services/svc-b/k8s/staging/deployment.yaml" "${OUTPUT_FILE}"
  COUNT=$(wc -l < "${OUTPUT_FILE}" | tr -d ' ')
  [ "${COUNT}" -eq 2 ]
}

@test "missing last-SHA (first run): deploys all manifests with warning" {
  cd "${GIT_REPO}"
  # Stub aws to return empty (no last-deployed sha)
  cat > "${STUB_BIN}/aws" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *s3\ cp*last-deployed-sha*) exit 1 ;;  # simulate missing object
  *) exit 0 ;;
esac
STUB
  chmod +x "${STUB_BIN}/aws"
  export DEPLOY_ENV="staging"

  run bash "${SCRIPTS_DIR}/diff-manifests.sh"
  [ "${status}" -eq 0 ]

  # Output should contain warning about first run
  echo "${output}" | grep -qi "first run\|no last-deployed\|warning"

  # Should list all staging manifests
  COUNT=$(wc -l < "${OUTPUT_FILE}" | tr -d ' ')
  [ "${COUNT}" -ge 2 ]
}

@test "idempotency: re-running same HEAD as last-SHA produces empty diff" {
  cd "${GIT_REPO}"
  add_commit "services/svc-a/k8s/staging/deployment.yaml" "v2"
  CURRENT_HEAD="$(git rev-parse HEAD)"
  stub_last_sha "${CURRENT_HEAD}"
  export DEPLOY_ENV="staging"

  run bash "${SCRIPTS_DIR}/diff-manifests.sh"
  [ "${status}" -eq 0 ]

  COUNT=$(wc -l < "${OUTPUT_FILE}" | tr -d ' ')
  [ "${COUNT}" -eq 0 ]
}

@test "extract_service parses service name correctly" {
  # Test the awk expression the helper uses, without sourcing the full script
  run bash -c 'echo "services/my-service/k8s/staging/deployment.yaml" | awk -F/ "{print \$2}"'
  [ "${output}" = "my-service" ]
}

@test "non-manifest yaml files are not included" {
  cd "${GIT_REPO}"
  stub_last_sha "${BASE_SHA}"
  mkdir -p config
  echo "some: config" > config/app.yaml
  git add config/app.yaml
  git commit -q -m "add non-manifest yaml"
  export DEPLOY_ENV="staging"

  run bash "${SCRIPTS_DIR}/diff-manifests.sh"
  [ "${status}" -eq 0 ]

  COUNT=$(wc -l < "${OUTPUT_FILE}" | tr -d ' ')
  [ "${COUNT}" -eq 0 ]
}
