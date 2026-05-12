#!/usr/bin/env bash
# pre-commit hook: run kubeval on staged K8s manifest files
set -euo pipefail

KUBEVAL_BIN="${KUBEVAL_BIN:-kubeval}"
KUBEVAL_K8S_VERSION="${KUBEVAL_K8S_VERSION:-1.28.0}"

if ! command -v "${KUBEVAL_BIN}" &>/dev/null; then
  echo "kubeval not found — skipping schema validation (install from https://github.com/instrumenta/kubeval/releases)"
  exit 0
fi

FAILED=0
for file in "$@"; do
  if ! "${KUBEVAL_BIN}" \
      --strict \
      --ignore-missing-schemas \
      --kubernetes-version "${KUBEVAL_K8S_VERSION}" \
      "${file}"; then
    echo "  FAIL: ${file}"
    FAILED=$(( FAILED + 1 ))
  fi
done

if [[ ${FAILED} -gt 0 ]]; then
  echo ""
  echo "kubeval: ${FAILED} file(s) failed schema validation. Fix before committing."
  exit 1
fi
