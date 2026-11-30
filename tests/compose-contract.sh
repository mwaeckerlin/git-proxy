#!/usr/bin/env bash
# Compose contract: whoever reaches the proxy uses its tokens, so neither the
# development stack nor an example of the README publishes a port of it on the
# host, and the network of the clients has no route out. The stack renders
# without a warning.
#
# Usage: tests/compose-contract.sh

set -uo pipefail
cd "$(dirname "$0")/.."

PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

COMPOSE=docker-compose.yml

# prints the YAML code blocks of a markdown file
_yaml_blocks() {
    awk '/^```yaml/ { inside = 1; next } /^```/ { inside = 0 } inside { print }' "$1"
}

_no_ports() {
    local name="$1" text="$2"
    if [[ -z "${text}" ]]; then
        _fail "${name}" "nothing to check"
    elif grep -qE '^[[:space:]]*ports:' <<< "${text}"; then
        _fail "${name}" "a port is published: $(grep -E -A2 '^[[:space:]]*ports:' <<< "${text}" | tr '\n' ' ')"
    else
        _pass "${name}"
    fi
}

echo "==> Compose contract: no published port, an internal network for the clients"

_no_ports docker-compose_publishes_no_port "$(cat "${COMPOSE}")"
_no_ports readme_examples_publish_no_port "$(_yaml_blocks README.md)"

# the rendered stack: no published port, the network sandbox internal; the
# empty env file keeps a .env of the repository out of it
EMPTY_ENV=$(mktemp)
trap 'rm -f "${EMPTY_ENV}"' EXIT
if ! RENDERED=$(docker compose --env-file "${EMPTY_ENV}" -f "${COMPOSE}" config --format json 2> /dev/null); then
    _fail docker-compose_renders "docker compose config failed on ${COMPOSE}"
else
    if grep -q '"published"' <<< "${RENDERED}"; then
        _fail docker-compose_rendered_no_port "the rendered stack publishes a port"
    else
        _pass docker-compose_rendered_no_port
    fi
    if python3 -c 'import json, sys; sys.exit(0 if json.load(sys.stdin)["networks"]["sandbox"].get("internal") is True else 1)' <<< "${RENDERED}"; then
        _pass docker-compose_sandbox_internal
    else
        _fail docker-compose_sandbox_internal "the network sandbox has a route out"
    fi
fi

WARNINGS=$(env -u GIT_PROXY_HOSTS docker compose --env-file "${EMPTY_ENV}" -f "${COMPOSE}" config --format json 2>&1 > /dev/null)
if [[ -z "${WARNINGS}" ]]; then
    _pass docker-compose_renders_without_warning
else
    _fail docker-compose_renders_without_warning "${WARNINGS}"
fi

# the detection itself: a published port must be found
if [[ "$(printf 'services:\n  x:\n    ports:\n      - 8080:8080\n' | grep -cE '^[[:space:]]*ports:')" -eq 1 ]]; then
    _pass selftest_port_detected
else
    _fail selftest_port_detected "a ports entry was not found"
fi

echo ""
echo "==> Compose contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
