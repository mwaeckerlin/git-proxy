#!/usr/bin/env bash
# Audit of the Python requirements of the end-to-end runner with pip-audit in a
# throwaway container; no cache, so the advisories are current. The image is a
# local one, named for no registry, and removed after the run.
set -uo pipefail
cd "$(dirname "$0")/.."
IMAGE="git-proxy-audit-$(printf '%s' "${PWD}" | sha256sum | cut -c1-8)"
echo "==> Audit: pip-audit over tests/e2e/runner/requirements.txt"
docker build --no-cache --build-context runner=tests/e2e/runner -f tests/audit/Dockerfile -t "${IMAGE}" tests/audit
rc=$?
docker image rm "${IMAGE}" > /dev/null 2>&1
if [[ ${rc} -eq 0 ]]; then
    echo "==> Audit results: no vulnerability reported"
else
    echo "==> Audit results: pip-audit reported a vulnerability or failed, see above"
    exit 1
fi
