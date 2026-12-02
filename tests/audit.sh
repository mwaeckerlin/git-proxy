#!/usr/bin/env bash
# Audit of the Python requirements of the end-to-end runner with pip-audit in a
# throwaway container; no cache, so the advisories are current. The image is a
# local one, named for no registry. The audit of a checkout runs under the lock of
# its own, and the image is removed on every way out, a signal included; an image
# of that name that was there before the build and is unchanged after it stays.
set -uo pipefail
cd "$(dirname "$0")/.."
source tests/stack.sh
stack_use git-proxy-audit
IMAGE="git-proxy-audit-${E2E_OWNER}"

# the image id of the reference, empty when there is none; a listing that fails fails
_image_id() {
    docker image ls --quiet --filter "reference=${IMAGE}"
}

# the identity of the reference before the build, registered before the build starts
PRIOR=""
REGISTERED=0
cleanup() {
    local now
    [[ ${REGISTERED} -eq 1 ]] || return 0
    if ! now=$(_image_id); then
        echo "==> Audit: the image ${IMAGE} could not be listed, so it stays" >&2
        return 1
    fi
    [[ -z "${now}" ]] && return 0
    # the reference was there before the build and the build left it as it was
    [[ -n "${PRIOR}" && "${now}" == "${PRIOR}" ]] && return 0
    if ! docker image rm "${IMAGE}" > /dev/null 2>&1; then
        echo "==> Audit: the image ${IMAGE} could not be removed" >&2
        return 1
    fi
}
# the last call, also after an interrupt: bash runs the trap when the build in the foreground has ended; the status of
# the build or of the signal stays, a cleanup that fails turns a green run red, and a second INT or TERM must not end
# the cleanup that holds the lock, so both are ignored until it is done
finish() {
    local status=$?
    trap '' INT TERM
    trap - EXIT
    if ! cleanup; then
        [[ ${status} -eq 0 ]] && status=1
    fi
    exit "${status}"
}
if ! PRIOR=$(_image_id); then
    echo "==> Audit: the image ${IMAGE} could not be listed before the build" >&2
    exit 1
fi
REGISTERED=1
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "==> Audit: pip-audit over tests/e2e/runner/requirements.txt"
docker build --no-cache --build-context runner=tests/e2e/runner -f tests/audit/Dockerfile -t "${IMAGE}" tests/audit
rc=$?
if [[ ${rc} -eq 0 ]]; then
    echo "==> Audit results: no vulnerability reported"
else
    echo "==> Audit results: pip-audit reported a vulnerability or failed, see above"
    exit 1
fi
