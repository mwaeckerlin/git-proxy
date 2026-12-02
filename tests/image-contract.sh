#!/usr/bin/env bash
# Image contract: every shipped image is headless, runs as an unprivileged
# user, and writes the configuration that holds the tokens readable by that
# user alone.
#
# A production image must contain nothing that lets an attacker who reaches
# code execution pivot: no shell, no perl, no busybox. The image ships the
# service binary, its libraries and its configuration, nothing else.
#
# The check runs the interpreter as the container entrypoint instead of asking
# the image to look at its own filesystem: a headless image has no `ls` either,
# so a missing tool must be detected from outside. `--pull=never` keeps docker
# from silently pulling a stale image from the registry when the local build is
# missing; that would test the wrong artefact.
#
# Usage: tests/image-contract.sh IMAGE...

set -uo pipefail

# the labels of every container this contract starts: the run of the machine queue and the checkout
OWNER="${E2E_OWNER:-$(printf '%s' "$(dirname "$(dirname "$(realpath "$0")")")" | sha256sum | cut -c1-8)}"
# every container of this invocation carries a label of its own, so a container the daemon created whose answer never
# arrived is found again by the label; the label of another invocation of this checkout is never swept
INVOCATION="${OWNER}-$$-$(date +%s%N)"
LABELS=(--label "claude.machine-run=${PACTA_LOCK_HOLDER_MACHINE:-}" --label "git-proxy.e2e-owner=${OWNER}" --label "git-proxy.invocation=${INVOCATION}")

PASS=0
FAIL=0
declare -a FAILED_NAMES

# The containers this contract started and has not removed yet, by their ids: an id stays in the list until its
# removal has succeeded. The last call, also after an interrupt, removes them by id and the containers the daemon
# lists under the label of this invocation, and turns a green run red when a removal or the listing fails.
CONTAINERS=()
_forget() {
    local kept=() id
    for id in "${CONTAINERS[@]}"; do
        [[ "${id}" == "$1" ]] || kept+=("${id}")
    done
    CONTAINERS=("${kept[@]}")
}
_remove_all() {
    local listed id seen=" " remaining=() status=0
    if ! listed=$(docker ps -a --quiet --no-trunc --filter "label=git-proxy.invocation=${INVOCATION}" --filter "label=git-proxy.e2e-owner=${OWNER}"); then
        echo "the containers of this invocation could not be listed" >&2
        status=1
        listed=""
    fi
    for id in "${CONTAINERS[@]}" ${listed}; do
        [[ -n "${id}" && "${seen}" != *" ${id} "* ]] || continue
        seen+="${id} "
        if ! docker rm -f "${id}" > /dev/null 2>&1; then
            echo "the container ${id} could not be removed" >&2
            remaining+=("${id}")
            status=1
        fi
    done
    CONTAINERS=("${remaining[@]}")
    return "${status}"
}
finish() {
    local status=$?
    # the cleanup holds the lock: a second INT or TERM must not end it, so both are ignored until it is done
    trap '' INT TERM
    trap - EXIT
    if ! _remove_all; then
        [[ ${status} -eq 0 ]] && status=1
    fi
    exit "${status}"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

# Absence of the interpreter is the pass condition, so the image itself must be
# present; otherwise every check would "pass" on a nonexistent image.
_image_exists() {
    local image="$1"
    if docker image inspect "${image}" > /dev/null 2>&1; then
        return 0
    fi
    _fail "${image}_image_exists" "image not built, run 'npm run build' first"
    return 1
}

# the interpreter is absent only when docker reports status 127, command not found;
# 0 means it ran, and 126, 125 and every other status say that the probe itself failed
_no_interpreter() {
    local image="$1" path="$2" name="$3" status
    shift 3
    docker run --rm --pull=never "${LABELS[@]}" --entrypoint "${path}" "${image}" "$@" > /dev/null 2>&1
    status=$?
    case "${status}" in
        127) _pass "${image}_no_${name}" ;;
        0) _fail "${image}_no_${name}" "${path} exists — image is not headless" ;;
        *) _fail "${image}_no_${name}" "docker run of ${path} ended with status ${status}, not 127: the probe did not show that the interpreter is absent" ;;
    esac
}

# the user of the image is set and is not root
_unprivileged_user() {
    local image="$1" user
    if ! user=$(docker image inspect --format '{{.Config.User}}' "${image}"); then
        _fail "${image}_unprivileged_user" "docker image inspect of ${image} failed, so its user is unknown: ${user}"
        return
    fi
    case "${user%%:*}" in
        "" | root | 0) _fail "${image}_unprivileged_user" "the image runs as «${user}»" ;;
        *) _pass "${image}_unprivileged_user" ;;
    esac
}

# the id that `docker create` or `docker run -d` printed last, left in
# CONTAINER_ID; every later call names this id, never a name another container may hold
_created_id() {
    local last="${1##*$'\n'}"
    [[ "${last}" =~ ^[0-9a-f]{64}$ ]] && CONTAINER_ID="${last}" || CONTAINER_ID=""
    [[ -n "${CONTAINER_ID}" ]]
}

# a container that cannot be removed fails the test: it would stay behind
_remove_container() {
    local id="$1" test_name="$2" output
    if ! output=$(docker rm -f "${id}" 2>&1); then
        _fail "${test_name}_container_removed" "container ${id} could not be removed: ${output}"
        return 1
    fi
    _forget "${id}"
    return 0
}

# the files run-git-proxy writes at start have the mode 0600: the container
# writes its configuration with `-t` and ends, and the mode is read from the
# archive docker cp makes of the stopped container
_written_mode() {
    local image="$1" file listing output copied container
    if ! output=$(docker create --pull=never "${LABELS[@]}" "${image}" /usr/bin/run-git-proxy -t 2>&1) || ! _created_id "${output}"; then
        _fail "${image}_configuration_written" "the container could not be created: ${output}"
        return
    fi
    container="${CONTAINER_ID}"
    CONTAINERS+=("${container}")
    if ! docker start -a "${container}" > /dev/null 2>&1; then
        _fail "${image}_configuration_written" "run-git-proxy -t failed: $(docker logs "${container}" 2>&1)"
        _remove_container "${container}" "${image}_configuration_written"
        return
    fi
    for file in /etc/nginx/nginx.conf /etc/nginx/ca.pem; do
        listing=$(docker cp "${container}:${file}" - 2> /dev/null | tar -tvf - 2> /dev/null)
        copied=$?
        if [[ ${copied} -eq 0 && "${listing%% *}" == "-rw-------" ]]; then
            _pass "${image}_mode_0600_${file##*/}"
        else
            _fail "${image}_mode_0600_${file##*/}" "${file}: ${listing:-not found} (copy status ${copied})"
        fi
    done
    _remove_container "${container}" "${image}_mode_0600"
}

# the image carries a HEALTHCHECK without a shell, and a started container turns
# healthy from it; the interval of the run is shortened, the command is the
# image's own
_healthcheck() {
    local image="$1" test started status="" i container inspected
    if ! test=$(docker image inspect --format '{{json .Config.Healthcheck.Test}}' "${image}"); then
        _fail "${image}_healthcheck_declared" "docker image inspect of ${image} failed, so its HEALTHCHECK is unknown: ${test}"
        return
    fi
    if [[ "${test}" != *'"/usr/bin/run-git-proxy","--health"'* ]]; then
        _fail "${image}_healthcheck_declared" "the image declares no HEALTHCHECK with run-git-proxy --health: ${test}"
        return
    fi
    _pass "${image}_healthcheck_declared"
    if ! started=$(docker run -d --pull=never "${LABELS[@]}" --health-interval=2s --health-start-period=1s "${image}" 2>&1) || ! _created_id "${started}"; then
        _fail "${image}_turns_healthy" "the container could not be started: ${started}"
        return
    fi
    container="${CONTAINER_ID}"
    CONTAINERS+=("${container}")
    for i in $(seq 1 "${HEALTH_ATTEMPTS:-30}"); do
        # only the answer of an inspect that succeeded counts as the health status
        if inspected=$(docker inspect --format '{{.State.Health.Status}}' "${container}"); then
            status="${inspected}"
        else
            status="docker inspect failed: ${inspected}"
        fi
        [[ "${status}" == healthy ]] && break
        sleep "${HEALTH_PAUSE:-2}"
    done
    _remove_container "${container}" "${image}_turns_healthy"
    if [[ "${status}" == healthy ]]; then
        _pass "${image}_turns_healthy"
    else
        _fail "${image}_turns_healthy" "the health status is «${status}» after 60 seconds"
    fi
}

echo "==> Image contract: headless images of an unprivileged user"

for image in "$@"; do
    _image_exists "${image}" || continue
    _no_interpreter "${image}" /bin/sh      sh      -c :
    _no_interpreter "${image}" /bin/bash    bash    -c :
    _no_interpreter "${image}" /bin/busybox busybox ls /
    _no_interpreter "${image}" /usr/bin/perl perl   -e 1
    _unprivileged_user "${image}"
    _written_mode "${image}"
    _healthcheck "${image}"
done

echo ""
echo "==> Image contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
