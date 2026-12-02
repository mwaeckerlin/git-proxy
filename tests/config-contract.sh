#!/usr/bin/env bash
# Config contract: every setting is checked before the configuration is
# written. A wrong value stops the start with a message that names the setting
# and never shows a token, before nginx reads a line; every allowed value
# renders a configuration nginx accepts.
#
# Each check runs run-git-proxy with `-t`, so nginx checks the configuration
# and the container ends. `tests/config/` builds an image on the image under
# test with token files of no value under /tokens. `--pull=never` keeps docker
# from testing an image of the registry instead of the local build.
#
# Usage: tests/config-contract.sh IMAGE

set -uo pipefail
# the labels of every container this contract starts: the run of the machine queue and the checkout
OWNER="${E2E_OWNER:-$(printf '%s' "$(dirname "$(dirname "$(realpath "$0")")")" | sha256sum | cut -c1-8)}"
LABELS=(--label "claude.machine-run=${PACTA_LOCK_HOLDER_MACHINE:-}" --label "git-proxy.e2e-owner=${OWNER}")
cd "$(dirname "$0")/.."

IMAGE="${1:?usage: tests/config-contract.sh IMAGE}"
# project and image names of this checkout, so a run of another checkout is
# never touched and the run removes what it built; `base` of tests/config builds
# the image under test again, under the tag E2E_IMAGE of the checkout
CHECKOUT="${OWNER}"
export E2E_IMAGE="${E2E_IMAGE:-${IMAGE}}"
COMPOSE=(docker compose -p "git-proxy-config-${CHECKOUT}" -f tests/config/docker-compose.yml)
TOKENS="git-proxy-config-tokens-${CHECKOUT}"
export GIT_PROXY_CONFIG_TOKENS_IMAGE="${TOKENS}"

PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

# this contract creates no stack, so it runs no `compose down`; it removes the
# image of the token files it built itself, found by reference, and a removal
# that fails fails the contract. The identity of the reference before the build
# is registered before the build starts: a reference that was there and is
# unchanged afterwards stays, and one the build produced goes, also when the
# build was interrupted.
TOKENS_PRIOR=""
TOKENS_REGISTERED=0
cleanup() {
    local listing
    [[ ${TOKENS_REGISTERED} -eq 1 ]] || return 0
    if ! listing=$(docker image ls --quiet --filter "reference=${TOKENS}"); then
        echo "the image ${TOKENS} could not be listed, so it stays" >&2
        return 1
    fi
    [[ -z "${listing}" ]] && return 0
    [[ -n "${TOKENS_PRIOR}" && "${listing}" == "${TOKENS_PRIOR}" ]] && return 0
    if ! docker image rm "${TOKENS}" > /dev/null; then
        echo "the image ${TOKENS} could not be removed" >&2
        return 1
    fi
}
# the status of the checks stays; a green run turns red when the cleanup fails
finish() {
    local status=$?
    # the cleanup holds the lock: a second INT or TERM must not end it, so both are ignored until it is done
    trap '' INT TERM
    trap - EXIT
    if ! cleanup; then
        echo "the final cleanup failed" >&2
        [[ ${status} -eq 0 ]] && status=1
    fi
    exit "${status}"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# run-git-proxy writes the configuration and runs `nginx -t`; $1 is the
# image, the rest are `docker run` options
_render() {
    local image="$1"
    shift
    docker run --rm --pull=never "${LABELS[@]}" "$@" "${image}" /usr/bin/run-git-proxy -t 2>&1
}

# the start succeeds and nginx accepts the configuration
_accepted() {
    local name="$1" image="$2" out rc
    shift 2
    out=$(_render "${image}" "$@")
    rc=$?
    if [[ ${rc} -eq 0 && "${out}" == *"test is successful"* && "${out}" != *"[warn]"* ]]; then
        _pass "${name}"
    else
        _fail "${name}" "exit code ${rc}: ${out}"
    fi
}

# the start stops before nginx runs, the message holds $3, and no token of
# tests/config/tokens and no password of the entry appears in it
_refused() {
    local name="$1" image="$2" expected="$3" out rc
    shift 3
    out=$(_render "${image}" "$@")
    rc=$?
    if [[ ${rc} -ne 0 && "${out}" == *"git-proxy: "*"${expected}"* && "${out}" != *"nginx:"* \
        && "${out}" != *"contract"* && "${out}" != *"hunter2"* ]]; then
        _pass "${name}"
    else
        _fail "${name}" "exit code ${rc}: ${out}"
    fi
}

# the start stops before nginx runs, the message holds $3, and the secret $4,
# a token written into GIT_PROXY_HOSTS, appears nowhere in it
_never_shows() {
    local name="$1" image="$2" expected="$3" secret="$4" out rc
    shift 4
    out=$(_render "${image}" "$@")
    rc=$?
    if [[ ${rc} -ne 0 && "${out}" == *"git-proxy: "*"${expected}"* && "${out}" != *"nginx:"* \
        && "${out}" != *"${secret}"* ]]; then
        _pass "${name}"
    else
        _fail "${name}" "exit code ${rc}: ${out}"
    fi
}

echo "==> Config contract: settings checked before they reach the configuration"

if ! docker image inspect "${IMAGE}" > /dev/null 2>&1; then
    _fail "${IMAGE}_image_exists" "image not built, run it through tests/image-check.sh config"
elif ! TOKENS_PRIOR=$(docker image ls --quiet --filter "reference=${TOKENS}"); then
    _fail tokens_image_listed "the image ${TOKENS} could not be listed before the build"
elif TOKENS_REGISTERED=1; ! "${COMPOSE[@]}" build --quiet > /dev/null 2>&1; then
    _fail tokens_image_built "docker compose build of tests/config failed"
else
    _accepted no_hosts_accepted "${IMAGE}"
    _accepted hosts_accepted "${TOKENS}" -e "GIT_PROXY_HOSTS=https://x-access-token@github.com, oauth2@gitlab.example.org http://gitea:3000"
    _accepted path_accepted "${TOKENS}" -e "GIT_PROXY_HOSTS=https://github.com/ https://github.com/mirror/git"
    _accepted line_break_accepted "${TOKENS}" -e $'GIT_PROXY_HOSTS=github.com\ngitlab.example.org'
    _accepted ca_file_accepted "${TOKENS}" -e GIT_PROXY_HOSTS=github.com -e GIT_PROXY_CA_FILE=/etc/ssl/certs/ca-certificates.crt
    _accepted resolver_timeout_accepted "${TOKENS}" -e GIT_PROXY_HOSTS=github.com -e "GIT_PROXY_RESOLVER=10.0.0.2 [fd00::53]" -e GIT_PROXY_TIMEOUT=600
    _accepted resolver_port_accepted "${TOKENS}" -e GIT_PROXY_HOSTS=github.com -e "GIT_PROXY_RESOLVER=10.0.0.2:5353  [fd00::53]:53"
    _accepted max_body_size_accepted "${TOKENS}" -e GIT_PROXY_HOSTS=github.com -e GIT_PROXY_MAX_BODY_SIZE=512M
    _accepted max_body_size_bytes_accepted "${TOKENS}" -e GIT_PROXY_HOSTS=github.com -e GIT_PROXY_MAX_BODY_SIZE=1048576

    _refused token_missing_refused   "${TOKENS}" "the token of unknown.example.org is missing" -e GIT_PROXY_HOSTS=unknown.example.org
    _refused token_empty_refused     "${TOKENS}" "the token of empty.example.org in /tokens/empty.example.org is empty" -e GIT_PROXY_HOSTS=empty.example.org
    _refused token_space_refused     "${TOKENS}" "no token has" -e GIT_PROXY_HOSTS=spaced.example.org
    _refused default_dir_refused     "${IMAGE}" "the token of github.com is missing: /run/secrets/github.com cannot be read" -e GIT_PROXY_HOSTS=github.com
    _refused password_refused        "${TOKENS}" "holds a password" -e "GIT_PROXY_HOSTS=x-access-token:hunter2@github.com"
    _refused scheme_refused          "${TOKENS}" "only http:// and https://" -e "GIT_PROXY_HOSTS=ftp://github.com"
    _refused password_slash_refused  "${TOKENS}" "holds a password" -e "GIT_PROXY_HOSTS=x-access-token:hunter2/x@github.com/mirror"
    _refused path_dots_refused       "${TOKENS}" "the path holds segments" -e "GIT_PROXY_HOSTS=github.com/../api"
    _refused path_character_refused  "${TOKENS}" "the path holds segments" -e "GIT_PROXY_HOSTS=github.com/mirror;return"
    _refused path_empty_segment_refused "${TOKENS}" "the path holds segments" -e "GIT_PROXY_HOSTS=github.com//mirror"
    _refused duplicate_path_refused  "${TOKENS}" "names github.com/mirror twice" -e "GIT_PROXY_HOSTS=github.com/mirror github.com/mirror/"
    _refused semicolon_refused       "${TOKENS}" "the form is" -e "GIT_PROXY_HOSTS=github.com;return"
    _refused brace_refused           "${TOKENS}" "the form is" -e "GIT_PROXY_HOSTS=github.com}"
    _refused quote_refused           "${TOKENS}" "the form is" -e 'GIT_PROXY_HOSTS=github.com"'
    _refused user_refused            "${TOKENS}" "the user holds" -e 'GIT_PROXY_HOSTS=us"er@github.com'
    _refused user_not_shown_refused  "${TOKENS}" "GIT_PROXY_HOSTS entry: the form is" -e "GIT_PROXY_HOSTS=ghp_contract@github.com;return"
    _refused token_alone_not_shown_refused "${TOKENS}" "GIT_PROXY_HOSTS entry: the form is" -e "GIT_PROXY_HOSTS=ghp_contract"
    # a Gitea token is 40 hexadecimal digits and a valid host name; its file would be named after it
    _never_shows token_alone_hex_not_shown_refused "${TOKENS}" "the token of an entry is missing" \
        3f9a1c07b2d84e65a0f1c3d9e7b5a4c2d1e0f9a8 -e GIT_PROXY_HOSTS=3f9a1c07b2d84e65a0f1c3d9e7b5a4c2d1e0f9a8
    _never_shows token_alone_hex_twice_not_shown_refused "${TOKENS}" "GIT_PROXY_HOSTS names an entry twice" \
        3f9a1c07b2d84e65a0f1c3d9e7b5a4c2d1e0f9a8 -e "GIT_PROXY_HOSTS=3f9a1c07b2d84e65a0f1c3d9e7b5a4c2d1e0f9a8 3f9a1c07b2d84e65a0f1c3d9e7b5a4c2d1e0f9a8"
    # a token with a slash and a character no path holds: the part after the slash is never shown
    _never_shows token_alone_slash_not_shown_refused "${TOKENS}" "the path holds segments" \
        gh+ij -e "GIT_PROXY_HOSTS=abcdef/gh+ij"
    _refused path_at_refused "${TOKENS}" "the path holds no '@'" -e "GIT_PROXY_HOSTS=github.com/a@b"
    _refused port_refused           "${TOKENS}" "the port is a number" -e "GIT_PROXY_HOSTS=gitea:99999"
    _refused duplicate_refused       "${TOKENS}" "names github.com twice" -e "GIT_PROXY_HOSTS=github.com https://x-access-token@github.com"
    _refused resolver_refused        "${TOKENS}" "GIT_PROXY_RESOLVER" -e "GIT_PROXY_RESOLVER=127.0.0.11; return 200"
    _refused resolver_ipv6_refused   "${TOKENS}" "IPv6 addresses in brackets" -e "GIT_PROXY_RESOLVER=fd00::53"
    _refused resolver_address_refused "${TOKENS}" "GIT_PROXY_RESOLVER" -e "GIT_PROXY_RESOLVER=10.0.0.256"
    _refused timeout_refused         "${TOKENS}" "GIT_PROXY_TIMEOUT" -e "GIT_PROXY_TIMEOUT=60s"
    _refused max_body_size_unit_refused "${TOKENS}" "GIT_PROXY_MAX_BODY_SIZE" -e "GIT_PROXY_MAX_BODY_SIZE=1t"
    _refused max_body_size_text_refused "${TOKENS}" "GIT_PROXY_MAX_BODY_SIZE" -e "GIT_PROXY_MAX_BODY_SIZE=10m; return 200"
    _refused max_body_size_empty_refused "${TOKENS}" "GIT_PROXY_MAX_BODY_SIZE" -e "GIT_PROXY_MAX_BODY_SIZE="
    _refused token_dir_refused       "${TOKENS}" "GIT_PROXY_TOKEN_DIR" -e "GIT_PROXY_TOKEN_DIR=tokens"
    _refused token_dir_target_refused "${TOKENS}" "holds the configuration of the proxy" -e "GIT_PROXY_TOKEN_DIR=/etc/nginx/"
    _refused token_dir_template_refused "${TOKENS}" "holds the configuration of the proxy" -e "GIT_PROXY_TOKEN_DIR=/etc/git-proxy"
    _refused ca_missing_refused      "${TOKENS}" "GIT_PROXY_CA_FILE: /etc/missing.crt cannot be read" -e GIT_PROXY_CA_FILE=/etc/missing.crt
    _refused ca_no_certificate_refused "${TOKENS}" "holds no PEM certificate" -e GIT_PROXY_CA_FILE=/etc/not-a-ca.txt
fi

echo ""
echo "==> Config contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
