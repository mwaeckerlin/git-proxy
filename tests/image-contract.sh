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

PASS=0
FAIL=0
declare -a FAILED_NAMES

# every container of this run carries the label of its process, and the trap
# removes those, also after an interruption; no other container is touched
RUN_LABEL="git-proxy-image-contract=$$"
_remove_containers() {
    local ids
    ids=$(docker ps -aq --filter "label=${RUN_LABEL}")
    [[ -z "${ids}" ]] || docker rm -f ${ids} > /dev/null 2>&1
}
trap _remove_containers EXIT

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

_no_interpreter() {
    local image="$1" path="$2" name="$3"
    shift 3
    if docker run --rm --pull=never --entrypoint "${path}" "${image}" "$@" > /dev/null 2>&1; then
        _fail "${image}_no_${name}" "${path} exists, the image is not headless"
    else
        _pass "${image}_no_${name}"
    fi
}

# the user of the image is set and is not root
_unprivileged_user() {
    local image="$1" user
    user=$(docker image inspect --format '{{.Config.User}}' "${image}")
    case "${user%%:*}" in
        "" | root | 0) _fail "${image}_unprivileged_user" "the image runs as «${user}»" ;;
        *) _pass "${image}_unprivileged_user" ;;
    esac
}

# the files run-git-proxy writes at start have the mode 0600: the container
# writes its configuration with `-t` and ends, and the mode is read from the
# archive docker cp makes of the stopped container
_written_mode() {
    local image="$1" container file listing
    container=$(docker create --pull=never --label "${RUN_LABEL}" "${image}" /usr/bin/run-git-proxy -t)
    if ! docker start -a "${container}" > /dev/null 2>&1; then
        _fail "${image}_configuration_written" "run-git-proxy -t failed: $(docker logs "${container}" 2>&1)"
        docker rm "${container}" > /dev/null
        return
    fi
    for file in /etc/nginx/nginx.conf /etc/nginx/ca.pem; do
        listing=$(docker cp "${container}:${file}" - 2> /dev/null | tar -tvf - 2> /dev/null)
        if [[ "${listing%% *}" == "-rw-------" ]]; then
            _pass "${image}_mode_0600_${file##*/}"
        else
            _fail "${image}_mode_0600_${file##*/}" "${file}: ${listing:-not found}"
        fi
    done
    docker rm "${container}" > /dev/null
}

# the image carries a HEALTHCHECK without a shell, and a started container turns
# healthy from it; the interval of the run is shortened, the command is the
# image's own
_healthcheck() {
    local image="$1" test container status="" i
    test=$(docker image inspect --format '{{json .Config.Healthcheck.Test}}' "${image}")
    if [[ "${test}" != *'"/usr/bin/run-git-proxy","--health"'* ]]; then
        _fail "${image}_healthcheck_declared" "the image declares no HEALTHCHECK with run-git-proxy --health: ${test}"
        return
    fi
    _pass "${image}_healthcheck_declared"
    container=$(docker run -d --pull=never --label "${RUN_LABEL}" --health-interval=2s --health-start-period=1s "${image}")
    for i in $(seq 1 30); do
        status=$(docker inspect --format '{{.State.Health.Status}}' "${container}")
        [[ "${status}" == healthy ]] && break
        sleep 2
    done
    docker rm -f "${container}" > /dev/null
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
