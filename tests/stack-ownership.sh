#!/usr/bin/env bash
# Ownership contract of tests/stack.sh and tests/run-e2e.sh, with a fake
# `docker` first in PATH: a stack is changed only when its containers were
# listed and every one of them carries this checkout's owner label, only while
# the lock of the stack is free, and a failed removal stops the runner before
# it starts anything. The fake docker records its calls; no stack is started.
#
# Usage: tests/stack-ownership.sh

set -uo pipefail
ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
OWNER="$(printf '%s' "${ROOT}" | sha256sum | cut -c1-8)"
STACK=git-proxy-e2e
RUNNER=run-e2e.sh

PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
mkdir "${WORK}/bin"
cat > "${WORK}/bin/docker" << 'FAKE'
#!/usr/bin/env bash
echo "$* [project=${COMPOSE_PROJECT_NAME:-}]" >> "${FAKE_DOCKER_LOG}"
# compose refuses a file whose ${VAR:?message} variable is unset or empty
if [[ "$1" == compose ]]; then
    args=("$@")
    for ((i = 0; i < ${#args[@]}; i++)); do
        [[ "${args[i]}" == -f ]] || continue
        for var in $(grep -o -E '\$\{[A-Za-z_][A-Za-z0-9_]*:\?' "${args[i+1]}" 2> /dev/null | tr -d '${:?'); do
            if [[ -z "${!var:-}" ]]; then
                echo "required variable ${var} is missing a value" >&2
                exit 1
            fi
        done
    done
fi
if [[ "$1" == ps ]]; then
    case "${FAKE_PS}" in
        fail) exit 1 ;;
        empty) ;;
        own) echo "c1 ${FAKE_OWNER}" ;;
        foreign) echo "c1 ffffffff" ;;
        unlabelled) echo "c1 " ;;
        mixed) echo "c1 ${FAKE_OWNER}"; echo "c2 ${FAKE_OWNER}"; echo "c3 " ;;
    esac
    # the listing of the containers of one invocation by its label: the container whose creation was never answered
    if [[ " $* " == *"invocation="* && -f "${FAKE_DOCKER_LOG}.pending" ]]; then
        cat "${FAKE_DOCKER_LOG}.pending"
        echo
    fi
fi
if [[ "$1" == compose && " $* " == *" down "* && "${FAKE_DOWN:-ok}" == fail ]]; then
    exit 1
fi
[[ "$1 $2" == "image rm" && -n "${FAKE_RM_SLEEP:-}" ]] && { sleep "${FAKE_RM_SLEEP}"; echo "removal finished" >> "${FAKE_DOCKER_LOG}"; }
if [[ "$1 $2" == "image rm" && "${FAKE_RM:-ok}" == fail ]]; then
    exit 1
fi
# a build, plain or of compose: it fails with FAKE_BUILD_STATUS before it makes a tag, or it makes the tag (the marker)
# and takes its time, for the signal that arrives while it runs
if [[ "$1" == build || "$1" == compose && " $* " == *" build "* ]]; then
    [[ -n "${FAKE_BUILD_STATUS:-}" ]] && exit "${FAKE_BUILD_STATUS}"
    : > "${FAKE_DOCKER_LOG}.built"
    [[ -n "${FAKE_BUILD_SLEEP:-}" ]] && sleep "${FAKE_BUILD_SLEEP}"
fi
# the answers of compose that the GitLab part of the runner reads: the start of the components, the state of
# the migrations, the logs, the sign-in page and the setup of GitLab
if [[ "$1" == compose ]]; then
    case " $* " in
        *" up "*" --wait "*)
            exit "${FAKE_UP_STATUS:-0}" ;;
        *" ps "*)
            printf '%s\n' "${FAKE_MIGRATIONS_OUT:-exited 0}"
            exit "${FAKE_MIGRATIONS_STATUS:-0}" ;;
        *" logs "*)
            [[ -n "${FAKE_LOGS_OUT:-}" ]] && printf '%s\n' "${FAKE_LOGS_OUT}"
            exit "${FAKE_LOGS_STATUS:-0}" ;;
        *" exec "*)
            if [[ " $* " == *" curl "* ]]; then
                printf '%s' "${FAKE_WEB_OUT:-200}"
                exit "${FAKE_WEB_STATUS:-0}"
            fi
            if [[ " $* " == *"/rails runner "* ]]; then
                printf '%s\n' "${FAKE_SETUP_OUT:-TOKEN=glpat-fake}"
                exit "${FAKE_SETUP_STATUS:-0}"
            fi ;;
    esac
fi
# the id of a container the fake creates: all zeros, or distinct ones (FAKE_IDS=distinct) for a run that creates several
_new_id() {
    local n=0
    if [[ "${FAKE_IDS:-same}" == distinct ]]; then
        [[ -f "${FAKE_DOCKER_LOG}.ids" ]] && n=$(<"${FAKE_DOCKER_LOG}.ids")
        printf '%s' $((n + 1)) > "${FAKE_DOCKER_LOG}.ids"
    fi
    printf '%064d\n' "${n}"
}
# a creation whose answer never arrives: the container exists, its id is not reported
_partial() {
    printf '%064d' 9 > "${FAKE_DOCKER_LOG}.pending"
    echo "not an id"
}
# the commands of the contract scripts: create, remove, run and inspect
case "$1" in
    create)
        case "${FAKE_CREATE:-ok}" in
            fail) echo "Error response from daemon: create failed" >&2; exit 1 ;;
            conflict) echo 'Conflict. The container name "/fixed" is already in use by container "abc"' >&2; exit 1 ;;
            partial) _partial ;;
            *) _new_id ;;
        esac ;;
    rm)
        # FAKE_CONTAINER_RM=first fails the first removal only
        if [[ "${FAKE_CONTAINER_RM:-ok}" == first && ! -f "${FAKE_DOCKER_LOG}.rmfailed" ]]; then
            : > "${FAKE_DOCKER_LOG}.rmfailed"
            echo "Error: cannot remove" >&2
            exit 1
        fi
        [[ "${FAKE_CONTAINER_RM:-ok}" == fail ]] && { echo "Error: cannot remove" >&2; exit 1; }
        # the removal of the container whose creation was never answered
        [[ -f "${FAKE_DOCKER_LOG}.pending" && " $* " == *" $(<"${FAKE_DOCKER_LOG}.pending") "* ]] && rm -f "${FAKE_DOCKER_LOG}.pending" ;;
    run)
        [[ -n "${FAKE_RUN_SLEEP:-}" ]] && sleep "${FAKE_RUN_SLEEP}"
        [[ -n "${FAKE_RUN_STATUS:-}" ]] && exit "${FAKE_RUN_STATUS}"
        if [[ "${FAKE_RUN:-ok}" == gitproxy && " $* " == *" /usr/bin/run-git-proxy "* ]]; then
            # `run-git-proxy -t` as the image answers it: each call of tests/config-contract.sh,
            # named by the image (the one with the token files or the plain one) and its -e values
            kind=plain; envs=""
            args=("$@")
            for ((i = 0; i < ${#args[@]}; i++)); do
                [[ "${args[i]}" == -e ]] && envs+="${args[i+1]}|"
                [[ "${args[i]}" == *git-proxy-config-tokens* ]] && kind=tokens
            done
            case "${kind}:${envs}" in
                plain:) printf '%s\n' 'configuration file /etc/nginx/nginx.conf test is successful'; exit 0 ;;
                'tokens:GIT_PROXY_HOSTS=https://x-access-token@github.com, oauth2@gitlab.example.org http://gitea:3000|') printf '%s\n' 'configuration file /etc/nginx/nginx.conf test is successful'; exit 0 ;;
                'tokens:GIT_PROXY_HOSTS=https://github.com/ https://github.com/mirror/git|') printf '%s\n' 'configuration file /etc/nginx/nginx.conf test is successful'; exit 0 ;;
                'tokens:GIT_PROXY_HOSTS=github.com
gitlab.example.org|') printf '%s\n' 'configuration file /etc/nginx/nginx.conf test is successful'; exit 0 ;;
                'tokens:GIT_PROXY_HOSTS=github.com|GIT_PROXY_CA_FILE=/etc/ssl/certs/ca-certificates.crt|') printf '%s\n' 'configuration file /etc/nginx/nginx.conf test is successful'; exit 0 ;;
                'tokens:GIT_PROXY_HOSTS=github.com|GIT_PROXY_RESOLVER=10.0.0.2 [fd00::53]|GIT_PROXY_TIMEOUT=600|') printf '%s\n' 'configuration file /etc/nginx/nginx.conf test is successful'; exit 0 ;;
                'tokens:GIT_PROXY_HOSTS=github.com|GIT_PROXY_RESOLVER=10.0.0.2:5353  [fd00::53]:53|') printf '%s\n' 'configuration file /etc/nginx/nginx.conf test is successful'; exit 0 ;;
                'tokens:GIT_PROXY_HOSTS=github.com|GIT_PROXY_MAX_BODY_SIZE=512M|') printf '%s\n' 'configuration file /etc/nginx/nginx.conf test is successful'; exit 0 ;;
                'tokens:GIT_PROXY_HOSTS=github.com|GIT_PROXY_MAX_BODY_SIZE=1048576|') printf '%s\n' 'configuration file /etc/nginx/nginx.conf test is successful'; exit 0 ;;
                'tokens:GIT_PROXY_HOSTS=unknown.example.org|') printf '%s\n' 'git-proxy: the token of unknown.example.org is missing'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=empty.example.org|') printf '%s\n' 'git-proxy: the token of empty.example.org in /tokens/empty.example.org is empty'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=spaced.example.org|') printf '%s\n' 'git-proxy: no token has'; exit 1 ;;
                'plain:GIT_PROXY_HOSTS=github.com|') printf '%s\n' 'git-proxy: the token of github.com is missing: /run/secrets/github.com cannot be read'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=x-access-token:hunter2@github.com|') printf '%s\n' 'git-proxy: holds a password'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=ftp://github.com|') printf '%s\n' 'git-proxy: only http:// and https://'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=x-access-token:hunter2/x@github.com/mirror|') printf '%s\n' 'git-proxy: holds a password'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=github.com/../api|') printf '%s\n' 'git-proxy: the path holds segments'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=github.com/mirror;return|') printf '%s\n' 'git-proxy: the path holds segments'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=github.com//mirror|') printf '%s\n' 'git-proxy: the path holds segments'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=github.com/mirror github.com/mirror/|') printf '%s\n' 'git-proxy: names github.com/mirror twice'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=github.com;return|') printf '%s\n' 'git-proxy: the form is'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=github.com}|') printf '%s\n' 'git-proxy: the form is'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=github.com"|') printf '%s\n' 'git-proxy: the form is'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=us"er@github.com|') printf '%s\n' 'git-proxy: the user holds'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=ghp_contract@github.com;return|') printf '%s\n' 'git-proxy: GIT_PROXY_HOSTS entry: the form is'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=ghp_contract|') printf '%s\n' 'git-proxy: GIT_PROXY_HOSTS entry: the form is'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=3f9a1c07b2d84e65a0f1c3d9e7b5a4c2d1e0f9a8|') printf '%s\n' 'git-proxy: the token of an entry is missing'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=3f9a1c07b2d84e65a0f1c3d9e7b5a4c2d1e0f9a8 3f9a1c07b2d84e65a0f1c3d9e7b5a4c2d1e0f9a8|') printf '%s\n' 'git-proxy: GIT_PROXY_HOSTS names an entry twice'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=abcdef/gh+ij|') printf '%s\n' 'git-proxy: the path holds segments'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=github.com/a@b|') printf '%s\n' 'git-proxy: the path holds no '"'"'@'"'"''; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=gitea:99999|') printf '%s\n' 'git-proxy: the port is a number'; exit 1 ;;
                'tokens:GIT_PROXY_HOSTS=github.com https://x-access-token@github.com|') printf '%s\n' 'git-proxy: names github.com twice'; exit 1 ;;
                'tokens:GIT_PROXY_RESOLVER=127.0.0.11; return 200|') printf '%s\n' 'git-proxy: GIT_PROXY_RESOLVER'; exit 1 ;;
                'tokens:GIT_PROXY_RESOLVER=fd00::53|') printf '%s\n' 'git-proxy: IPv6 addresses in brackets'; exit 1 ;;
                'tokens:GIT_PROXY_RESOLVER=10.0.0.256|') printf '%s\n' 'git-proxy: GIT_PROXY_RESOLVER'; exit 1 ;;
                'tokens:GIT_PROXY_TIMEOUT=60s|') printf '%s\n' 'git-proxy: GIT_PROXY_TIMEOUT'; exit 1 ;;
                'tokens:GIT_PROXY_MAX_BODY_SIZE=1t|') printf '%s\n' 'git-proxy: GIT_PROXY_MAX_BODY_SIZE'; exit 1 ;;
                'tokens:GIT_PROXY_MAX_BODY_SIZE=10m; return 200|') printf '%s\n' 'git-proxy: GIT_PROXY_MAX_BODY_SIZE'; exit 1 ;;
                'tokens:GIT_PROXY_MAX_BODY_SIZE=|') printf '%s\n' 'git-proxy: GIT_PROXY_MAX_BODY_SIZE'; exit 1 ;;
                'tokens:GIT_PROXY_TOKEN_DIR=tokens|') printf '%s\n' 'git-proxy: GIT_PROXY_TOKEN_DIR'; exit 1 ;;
                'tokens:GIT_PROXY_TOKEN_DIR=/etc/nginx/|') printf '%s\n' 'git-proxy: holds the configuration of the proxy'; exit 1 ;;
                'tokens:GIT_PROXY_TOKEN_DIR=/etc/git-proxy|') printf '%s\n' 'git-proxy: holds the configuration of the proxy'; exit 1 ;;
                'tokens:GIT_PROXY_CA_FILE=/etc/missing.crt|') printf '%s\n' 'git-proxy: GIT_PROXY_CA_FILE: /etc/missing.crt cannot be read'; exit 1 ;;
                'tokens:GIT_PROXY_CA_FILE=/etc/not-a-ca.txt|') printf '%s\n' 'git-proxy: holds no PEM certificate'; exit 1 ;;
                *) echo "the fake knows no answer for ${kind}:${envs}" >&2; exit 99 ;;
            esac
        fi
        if [[ " $* " == *" -d "* ]]; then
            case "${FAKE_RUN_D:-ok}" in
                fail) echo "Error response from daemon: start failed" >&2; exit 1 ;;
                none) echo "not an id" ;;
                partial) _partial ;;
                *) _new_id ;;
            esac
            exit 0
        fi
        if [[ "${FAKE_RUN:-ok}" == config && " $* " == *" /usr/bin/envwrap "* ]]; then
            # envwrap + nginx -t of tests/config-contract.sh: every `-e VAR=value` is read
            # against the set the contract expects, a value outside it is refused by name
            args=("$@")
            for ((i = 0; i < ${#args[@]}; i++)); do
                [[ "${args[i]}" == -e ]] || continue
                name="${args[i+1]%%=*}"
                value="${args[i+1]#*=}"
                bad=0
                case "${name}" in
                    PHP_FPM_HOST) [[ "${value}" =~ ^[A-Za-z0-9._-]*$ ]] || bad=1 ;;
                    X_ROBOTS_TAG) [[ "${value}" == *'"'* ]] && bad=1 ;;
                    ROOT) [[ "${value}" == *'{'* || "${value}" == *'}'* ]] && bad=1 ;;
                    KEEPALIVE_TIMEOUT) [[ "${value}" == *'}'* ]] && bad=1 ;;
                    SPA_FALLBACK) [[ "${value}" == yes || "${value}" == no ]] || bad=1 ;;
                    PHP_FPM_PORT) [[ "${value}" =~ ^[0-9]+$ ]] || bad=1 ;;
                    CLIENT_MAX_BODY_SIZE) [[ "${value}" =~ ^[0-9]+[kKmM]?$ ]] || bad=1 ;;
                    FASTCGI_READ_TIMEOUT) [[ "${value}" =~ ^[0-9]+[smhd]?$ ]] || bad=1 ;;
                    WORKER_CONNECTIONS) [[ "${value}" =~ ^[0-9]+$ ]] || bad=1 ;;
                    DERIVED_VALUE) [[ "${value}" == *';'* || "${value}" == *'}'* || "${value}" == *"'"* || "${value}" == *$'\n'* ]] && bad=1 ;;
                esac
                if [[ ${bad} -eq 1 ]]; then
                    echo "invalid ${name} value"
                    exit 1
                fi
            done
            echo "configuration file /etc/nginx/nginx.conf test is successful"
            exit 0
        fi
        [[ "${FAKE_RUN:-ok}" == failwithoutput ]] && { printf '%s\n' "${FAKE_RUN_OUTPUT:-}"; exit 1; } ;;
    exec)
        [[ -n "${FAKE_EXEC_SLEEP:-}" ]] && sleep "${FAKE_EXEC_SLEEP}"
        [[ -n "${FAKE_EXEC_OUT:-}" ]] && printf '%s\n' "${FAKE_EXEC_OUT}" ;;
    start) [[ "${FAKE_START:-ok}" == fail ]] && exit 1 ;;
    inspect)
        [[ -n "${FAKE_INSPECT_SLEEP:-}" ]] && sleep "${FAKE_INSPECT_SLEEP}"
        printf '%s\n' "${FAKE_HEALTH:-healthy}"
        [[ "${FAKE_CONTAINER_INSPECT:-ok}" == fail ]] && exit 1 ;;
    logs) [[ "${FAKE_LOGS:-ok}" == fail ]] && { echo "Error: no such container"; exit 1; } ;;
    cp)
        d=$(mktemp -d)
        printf '%s' "${FAKE_CP_TEXT:-}" > "${d}/403.html"
        tar -cf - -C "${d}" 403.html
        rm -rf "${d}"
        [[ "${FAKE_CP:-ok}" == fail ]] && exit 1 ;;
    volume | network)
        if [[ "$2" == ls ]]; then
            mode="${FAKE_VOLUMES:-absent}"
            [[ "$1" == network ]] && mode="${FAKE_NETWORKS:-absent}"
            # the query is `--filter label=...` or `--filter name=...`; FAKE_VIA names the one that answers,
            # the other one is listed successfully and empty
            query="${4%%=*}"
            [[ "${FAKE_VIA:-both}" != both && "${FAKE_VIA}" != "${query}" ]] && exit 0
            case "${mode}" in
                fail) exit 1 ;;
                substring) echo "other-${COMPOSE_PROJECT_NAME}_x ffffffff" ;;
                own) echo "${COMPOSE_PROJECT_NAME}_x ${FAKE_OWNER}" ;;
                foreign) echo "${COMPOSE_PROJECT_NAME}_x ffffffff" ;;
                unlabelled) echo "${COMPOSE_PROJECT_NAME}_x " ;;
                mixed) echo "${COMPOSE_PROJECT_NAME}_x ${FAKE_OWNER}"; echo "${COMPOSE_PROJECT_NAME}_y " ;;
            esac
        fi ;;
    image)
        if [[ "$2" == inspect && " $* " == *" --format "* || "$2" == inspect && " $* " == *" -f "* ]]; then
            [[ -n "${FAKE_IMAGE_INSPECT_OUT:-}" ]] && { printf '%s\n' "${FAKE_IMAGE_INSPECT_OUT}"; exit 0; }
            [[ "${FAKE_INSPECT:-ok}" == failwithoutput ]] && { printf '%s\n' "${FAKE_INSPECT_OUTPUT:-}"; exit 1; }
        fi
        if [[ "$2" == ls ]]; then
            case "${FAKE_IMAGE_LS:-present}" in
                fail) [[ -z "${FAKE_LS_FAIL_AFTER:-}" || -e "${FAKE_DOCKER_LOG}.${FAKE_LS_FAIL_AFTER}" ]] && exit 1 ;;
                absent) ;;
                *)
                    if [[ -n "${FAKE_IMAGE_PRIOR+x}" && ! -e "${FAKE_DOCKER_LOG}.built" ]]; then
                        [[ -n "${FAKE_IMAGE_PRIOR}" ]] && echo "${FAKE_IMAGE_PRIOR}"
                    else
                        echo "${FAKE_IMAGE_AFTER:-0123456789ab}"
                    fi ;;
            esac
        fi ;;
esac
exit 0
FAKE
chmod +x "${WORK}/bin/docker"
export PATH="${WORK}/bin:${PATH}"
export FAKE_DOCKER_LOG="${WORK}/docker.log"
export FAKE_OWNER="${OWNER}"
export E2E_LOCK_DIR="${WORK}/locks"

# a command of the fake log that changes a stack
_changed() { grep -q -E '^(compose .* )?(down|up|run|build|rm|kill|start|restart|exec|tag|save|image)( |$)' "${FAKE_DOCKER_LOG}"; }

# _helper <listing> <down>: stack_down of the helper under the fake listing
_helper() {
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(FAKE_PS="$1" FAKE_DOWN="$2" bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); stack_down' _ "${ROOT}" "${STACK}" 2>&1)
    STATUS=$?
}

echo "==> Ownership contract: tests/stack.sh and tests/${RUNNER}"

# the own stack, and a successfully listed empty one, are removed under the project of the checkout
for listing in own empty; do
    _helper "${listing}" ok
    if [[ ${STATUS} -eq 0 ]] && grep -q "^compose -f x.yml down --volumes --remove-orphans \[project=${STACK}-${OWNER}\]" "${FAKE_DOCKER_LOG}"; then
        _pass "${listing}_stack_is_removed_under_the_project_of_the_checkout"
    else
        _fail "${listing}_stack_is_removed_under_the_project_of_the_checkout" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"
    fi
done

# a failing removal fails the helper
_helper own fail
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"failed"* ]]; then
    _pass "failed_removal_fails_the_helper"
else
    _fail "failed_removal_fails_the_helper" "exit ${STATUS}: ${OUTPUT}"
fi

# the final cleanup of a runner: it keeps the status of the work, and a green
# run turns red when the removal of the stack or of an image fails
# _finish <work-status> <down> <image-rm>: a runner trap around work that exits with <work-status>
_finish() {
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(FAKE_PS=own FAKE_DOWN="$2" FAKE_RM="$3" bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); cleanup() { stack_down && stack_image_rm img:1; }; STACK_CLEANUP=cleanup; trap stack_finish EXIT; exit "$3"' _ "${ROOT}" "${STACK}" "$1" 2>&1)
    STATUS=$?
}
_finish 0 ok ok
if [[ ${STATUS} -eq 0 ]]; then _pass "green_run_stays_green_after_a_clean_cleanup"; else _fail "green_run_stays_green_after_a_clean_cleanup" "exit ${STATUS}: ${OUTPUT}"; fi
_finish 0 fail ok
if [[ ${STATUS} -ne 0 ]]; then _pass "green_run_turns_red_when_the_stack_removal_fails"; else _fail "green_run_turns_red_when_the_stack_removal_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_finish 0 ok fail
if [[ ${STATUS} -ne 0 ]]; then _pass "green_run_turns_red_when_the_image_removal_fails"; else _fail "green_run_turns_red_when_the_image_removal_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_finish 3 fail fail
if [[ ${STATUS} -eq 3 ]]; then _pass "red_run_keeps_its_status_when_the_cleanup_fails"; else _fail "red_run_keeps_its_status_when_the_cleanup_fails" "exit ${STATUS}: ${OUTPUT}"; fi

# the runner keeps a stack it cannot list, one with a container of another
# owner, and one with a container without an owner label, also at the end of a list
for listing in fail foreign unlabelled mixed; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(FAKE_PS="${listing}" bash "${ROOT}/tests/${RUNNER}" 2>&1)
    STATUS=$?
    if [[ ${STATUS} -ne 0 ]] && ! _changed && [[ "${OUTPUT}" == *"could not be listed"* || "${OUTPUT}" == *"another owner or without an owner label"* ]]; then
        _pass "runner_keeps_the_stack_on_a_${listing}_listing"
    else
        _fail "runner_keeps_the_stack_on_a_${listing}_listing" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
    fi
done

# a removal that fails at the start stops the runner before it builds or starts anything
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(FAKE_PS=own FAKE_DOWN=fail bash "${ROOT}/tests/${RUNNER}" 2>&1)
STATUS=$?
if [[ ${STATUS} -ne 0 ]] && ! grep -q -E '^(compose .* )?(up|run|build|exec|tag|save|image)( |$)' "${FAKE_DOCKER_LOG}" && [[ "${OUTPUT}" == *"failed, so it may still stand"* ]]; then
    _pass "runner_does_not_start_after_a_failed_removal"
else
    _fail "runner_does_not_start_after_a_failed_removal" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
fi

# the variables the compose files require are defined before the first compose
# call, with none of them in the environment of the runner; the fake compose
# refuses a missing one like compose does
for variable in E2E_OWNER E2E_IMAGE E2E_TAG; do unset "${variable}"; done
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(FAKE_PS=own FAKE_DOWN=fail bash "${ROOT}/tests/${RUNNER}" 2>&1)
if [[ "${OUTPUT}" != *"required variable"* ]] && grep -q -E '^compose .* down ' "${FAKE_DOCKER_LOG}"; then
    _pass "runner_defines_the_required_variables_before_the_first_compose_call"
else
    _fail "runner_defines_the_required_variables_before_the_first_compose_call" "${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
fi
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(FAKE_PS=own bash "${ROOT}/tests/image-check.sh" image 2>&1)
if [[ "${OUTPUT}" != *"required variable"* ]] && grep -q -E '^compose .* build ' "${FAKE_DOCKER_LOG}"; then
    _pass "image_check_defines_the_required_variables_before_the_build"
else
    _fail "image_check_defines_the_required_variables_before_the_build" "${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
fi

# the lock of the stack is held: the runner touches nothing
mkdir -p "${E2E_LOCK_DIR}"
exec 8> "${E2E_LOCK_DIR}/e2e-${STACK}.lock"
flock -n 8
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(FAKE_PS=own bash "${ROOT}/tests/${RUNNER}" 2>&1)
STATUS=$?
if [[ ${STATUS} -ne 0 ]] && [[ ! -s "${FAKE_DOCKER_LOG}" ]] && [[ "${OUTPUT}" == *"another command of the stack ${STACK}"* ]]; then
    _pass "runner_changes_nothing_while_the_lock_is_held"
else
    _fail "runner_changes_nothing_while_the_lock_is_held" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
fi
# the image check takes the same lock before it builds anything
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(FAKE_PS=own bash "${ROOT}/tests/image-check.sh" image 2>&1)
STATUS=$?
if [[ ${STATUS} -ne 0 ]] && [[ ! -s "${FAKE_DOCKER_LOG}" ]] && [[ "${OUTPUT}" == *"another command of the stack ${STACK}"* ]]; then
    _pass "image_check_builds_nothing_while_the_lock_is_held"
else
    _fail "image_check_builds_nothing_while_the_lock_is_held" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
fi
exec 8>&-

# _contract <name> <script> <image>...: the real contract script under the fake docker
# (environment of the call: FAKE_*); its output in OUTPUT, its status in STATUS
_contract() {
    : > "${FAKE_DOCKER_LOG}"
    rm -f "${FAKE_DOCKER_LOG}.ids" "${FAKE_DOCKER_LOG}.pending" "${FAKE_DOCKER_LOG}.rmfailed" "${FAKE_DOCKER_LOG}.built"
    OUTPUT=$(bash "${ROOT}/tests/$1" "${@:2}" 2>&1)
    STATUS=$?
}
# _expect_fail <case> <name-in-the-output>: the contract exits red and names the failed case
_expect_fail() {
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  $2"* ]]; then
        _pass "$1"
    else
        _fail "$1" "exit ${STATUS}, no FAIL for $2: ${OUTPUT: -400}"
    fi
}

# the check of unprivileged helpers, on fixtures of its own
_fixture() {
    rm -rf "${WORK}/fx" && mkdir -p "${WORK}/fx/$1"
    printf '%b' "$2" > "${WORK}/fx/$1/$3"
}
_unprivileged() {
    OUTPUT=$(bash "${ROOT}/tests/unprivileged-contract.sh" "${WORK}/fx" 2>&1)
    STATUS=$?
}
_fixture a 'FROM python:3.12-slim\nRUN true\n' Dockerfile
_unprivileged
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  dockerfile_a_Dockerfile_ends_with_a_non_root_user"* ]]; then _pass "dockerfile_without_user_fails"; else _fail "dockerfile_without_user_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'FROM python:3.12-slim\nUSER root\n' Dockerfile
_unprivileged
if [[ ${STATUS} -ne 0 ]]; then _pass "dockerfile_with_root_user_fails"; else _fail "dockerfile_with_root_user_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'FROM python:3.12-slim\nUSER app:app\n' Dockerfile
_unprivileged
if [[ ${STATUS} -eq 0 ]]; then _pass "dockerfile_with_non_root_user_passes"; else _fail "dockerfile_with_non_root_user_passes" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'services:\n  helper:\n    image: alpine\n' docker-compose.yml
_unprivileged
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  compose_a_docker-compose.yml_helper_sets_user"* ]]; then _pass "compose_foreign_image_without_user_fails"; else _fail "compose_foreign_image_without_user_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'services:\n  helper:\n    image: alpine\n    user: "10001:10001"\n' docker-compose.yml
_unprivileged
if [[ ${STATUS} -eq 0 ]]; then _pass "compose_foreign_image_with_user_passes"; else _fail "compose_foreign_image_with_user_passes" "exit ${STATUS}: ${OUTPUT}"; fi

# the images of this checkout are found by reference first; an absent one is left alone,
# a listing or a removal that fails fails, and nothing is pruned
_image_rm() {
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(FAKE_IMAGE_LS="$1" FAKE_RM="$2" bash -c 'source "$1/tests/stack.sh"; stack_image_rm img:1' _ "${ROOT}" 2>&1)
    STATUS=$?
}
_image_rm present ok
if [[ ${STATUS} -eq 0 ]] && grep -q "^image ls --quiet --filter reference=img:1" "${FAKE_DOCKER_LOG}" && grep -q "^image rm img:1" "${FAKE_DOCKER_LOG}" && ! grep -q "prune" "${FAKE_DOCKER_LOG}"; then _pass "image_is_listed_by_reference_then_removed"; else _fail "image_is_listed_by_reference_then_removed" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
_image_rm absent ok
if [[ ${STATUS} -eq 0 ]] && ! grep -q "^image rm" "${FAKE_DOCKER_LOG}"; then _pass "absent_image_is_not_removed"; else _fail "absent_image_is_not_removed" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
_image_rm fail ok
if [[ ${STATUS} -ne 0 ]] && ! grep -q "^image rm" "${FAKE_DOCKER_LOG}"; then _pass "failed_image_listing_fails_and_removes_nothing"; else _fail "failed_image_listing_fails_and_removes_nothing" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
_image_rm present fail
if [[ ${STATUS} -ne 0 ]]; then _pass "failed_image_removal_fails"; else _fail "failed_image_removal_fails" "exit ${STATUS}: ${OUTPUT}"; fi

# an explicit user: decides over the Dockerfile and the image; a later USER decides in a Dockerfile
_fixture a 'FROM python:3.12-slim\nUSER app\nUSER root\n' Dockerfile
_unprivileged
if [[ ${STATUS} -ne 0 ]]; then _pass "dockerfile_with_a_later_root_user_fails"; else _fail "dockerfile_with_a_later_root_user_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'FROM mwaeckerlin/product\nUSER root\n' Dockerfile
_unprivileged
if [[ ${STATUS} -ne 0 ]]; then _pass "product_dockerfile_with_root_user_fails"; else _fail "product_dockerfile_with_root_user_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'services:\n  helper:\n    build: .\n    user: root\n' docker-compose.yml
printf 'FROM python:3.12-slim\nUSER tester\n' > "${WORK}/fx/a/Dockerfile"
_unprivileged
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  compose_a_docker-compose.yml_helper_sets_user"* ]]; then _pass "built_helper_with_user_tester_and_user_root_fails"; else _fail "built_helper_with_user_tester_and_user_root_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'services:\n  helper:\n    image: alpine\n    user: "0:0"\n' docker-compose.yml
_unprivileged
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  compose_a_docker-compose.yml_helper_sets_user"* ]]; then _pass "foreign_image_with_user_0_0_fails"; else _fail "foreign_image_with_user_0_0_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'services:\n  helper:\n    image: ${E2E_IMAGE}\n    user: 0\n' docker-compose.yml
_unprivileged
if [[ ${STATUS} -ne 0 ]]; then _pass "product_image_with_user_0_fails"; else _fail "product_image_with_user_0_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'services:\n  helper:\n    build: .\n    user: "10001:10001"\n' docker-compose.yml
_unprivileged
if [[ ${STATUS} -eq 0 ]]; then _pass "built_helper_with_user_10001_passes"; else _fail "built_helper_with_user_10001_passes" "exit ${STATUS}: ${OUTPUT}"; fi

# the probe of an interpreter shows its absence only with status 127
for pair in "127:pass" "126:fail" "125:fail" "0:fail"; do
    status="${pair%%:*}"
    FAKE_RUN_STATUS="${status}" _contract image-contract.sh img:1
    if [[ "${pair##*:}" == pass ]]; then
        if [[ "${OUTPUT}" == *"PASS  img:1_no_sh"* && "${OUTPUT}" == *"PASS  img:1_no_perl"* ]]; then _pass "probe_status_${status}_shows_absence"; else _fail "probe_status_${status}_shows_absence" "${OUTPUT: -300}"; fi
    elif [[ "${status}" == 0 ]]; then
        if [[ "${OUTPUT}" == *"FAIL  img:1_no_sh: /bin/sh exists — image is not headless"* ]]; then _pass "probe_status_0_fails_as_not_headless"; else _fail "probe_status_0_fails_as_not_headless" "${OUTPUT: -300}"; fi
    else
        if [[ "${OUTPUT}" == *"FAIL  img:1_no_sh: docker run of /bin/sh ended with status ${status}"* && "${OUTPUT}" == *"FAIL  img:1_no_perl: docker run of /usr/bin/perl ended with status ${status}"* ]]; then _pass "probe_status_${status}_fails_naming_the_status"; else _fail "probe_status_${status}_fails_naming_the_status" "${OUTPUT: -300}"; fi
    fi
done


# the volumes and networks of the project are owner-checked as the containers are: with no
# container listed, a missing, foreign or mixed owner or a failed listing keeps everything
for kind in volume network; do
    var=FAKE_VOLUMES
    [[ "${kind}" == network ]] && var=FAKE_NETWORKS
    for state in unlabelled foreign mixed fail; do
        : > "${FAKE_DOCKER_LOG}"
        OUTPUT=$(env FAKE_PS=empty "${var}=${state}" bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); stack_down' _ "${ROOT}" "${STACK}" 2>&1)
        STATUS=$?
        if [[ ${STATUS} -ne 0 ]] && ! grep -q -E '^compose .* down ' "${FAKE_DOCKER_LOG}" && [[ "${OUTPUT}" == *"another owner or without an owner label"* || "${OUTPUT}" == *"could not be listed"* ]]; then
            _pass "empty_containers_with_${state}_${kind}s_keep_the_stack"
        else
            _fail "empty_containers_with_${state}_${kind}s_keep_the_stack" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"
        fi
    done
done
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(env FAKE_PS=empty FAKE_VOLUMES=own FAKE_NETWORKS=own bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); stack_down' _ "${ROOT}" "${STACK}" 2>&1)
STATUS=$?
if [[ ${STATUS} -eq 0 ]] && grep -q "^compose -f x.yml down --volumes --remove-orphans \[project=${STACK}-${OWNER}\]" "${FAKE_DOCKER_LOG}" && grep -q "^volume ls --filter name=${STACK}-${OWNER}_" "${FAKE_DOCKER_LOG}" && grep -q "^network ls --filter label=com.docker.compose.project=${STACK}-${OWNER}" "${FAKE_DOCKER_LOG}"; then _pass "owned_volumes_and_networks_are_removed_with_the_stack"; else _fail "owned_volumes_and_networks_are_removed_with_the_stack" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
for var in FAKE_VOLUMES FAKE_NETWORKS; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env FAKE_PS=empty "${var}=foreign" bash "${ROOT}/tests/${RUNNER}" 2>&1)
    STATUS=$?
    if [[ ${STATUS} -ne 0 ]] && ! _changed && [[ "${OUTPUT}" == *"another owner or without an owner label"* ]]; then _pass "runner_keeps_a_stack_with_foreign_${var#FAKE_}"; else _fail "runner_keeps_a_stack_with_foreign_${var#FAKE_}" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"; fi
done

# the name query alone: the label query is listed successfully and empty, and only the name
# query (the prefix `<project>_`) names a resource of another owner, without one, mixed or fails
for kind in volume network; do
    var=FAKE_VOLUMES
    [[ "${kind}" == network ]] && var=FAKE_NETWORKS
    for via in name label; do
        for state in unlabelled foreign mixed fail; do
            : > "${FAKE_DOCKER_LOG}"
            OUTPUT=$(env FAKE_PS=empty FAKE_VIA="${via}" "${var}=${state}" bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); stack_down' _ "${ROOT}" "${STACK}" 2>&1)
            STATUS=$?
            if [[ ${STATUS} -ne 0 ]] && ! grep -q -E '^compose .* down ' "${FAKE_DOCKER_LOG}" && [[ "${OUTPUT}" == *"another owner or without an owner label"* || "${OUTPUT}" == *"could not be listed"* ]]; then
                _pass "via_${via}_${state}_${kind}s_keep_the_stack"
            else
                _fail "via_${via}_${state}_${kind}s_keep_the_stack" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"
            fi
        done
    done
    # green control: a name that only contains the project name is no resource of the project
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env FAKE_PS=empty FAKE_VIA=name "${var}=substring" bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); stack_down' _ "${ROOT}" "${STACK}" 2>&1)
    STATUS=$?
    if [[ ${STATUS} -eq 0 ]] && grep -q -E '^compose .* down ' "${FAKE_DOCKER_LOG}"; then _pass "unrelated_substring_${kind}_name_does_not_block_the_removal"; else _fail "unrelated_substring_${kind}_name_does_not_block_the_removal" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
done

# negative in a copy: without the volume and network check, the same foreign volume is removed with the stack
mkdir -p "${WORK}/idle/tests"
IDLE=$(<"${ROOT}/tests/stack.sh")
LOOP='for kind in volume network; do'
NOLOOP='for kind in; do'
IDLE="${IDLE/"${LOOP}"/"${NOLOOP}"}"
if [[ "${IDLE}" != *"${LOOP}"* ]]; then
    printf '%s\n' "${IDLE}" > "${WORK}/idle/tests/stack.sh"
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env FAKE_PS=empty FAKE_VOLUMES=foreign bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); stack_down' _ "${WORK}/idle" "${STACK}" 2>&1)
    STATUS=$?
    if [[ ${STATUS} -eq 0 ]] && grep -q -E '^compose .* down ' "${FAKE_DOCKER_LOG}"; then _pass "mutant_without_the_volume_and_network_check_removes_the_foreign_volume"; else _fail "mutant_without_the_volume_and_network_check_removes_the_foreign_volume" "exit ${STATUS}: ${OUTPUT}"; fi
else
    _fail "mutant_of_the_volume_check_was_built" "the loop of stack_owned has another form"
fi


# image contract: the containers are named by their id, carry both labels, and a removal that fails is a failure
ZEROS=0000000000000000000000000000000000000000000000000000000000000000
OWNER_HASH="$(printf '%s' "${ROOT}" | sha256sum | cut -c1-8)"
HEALTH_TEST='["CMD","/usr/bin/run-git-proxy","--health"]'
for mode in fail conflict; do
    FAKE_IMAGE_INSPECT_OUT="${HEALTH_TEST}" FAKE_CREATE="${mode}" _contract image-contract.sh img:1
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  img:1_configuration_written: the container could not be created"* ]] && ! grep -q -E '^(start|cp) ' "${FAKE_DOCKER_LOG}"; then _pass "create_${mode}_fails_the_case_and_starts_nothing"; else _fail "create_${mode}_fails_the_case_and_starts_nothing" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"; fi
done
FAKE_IMAGE_INSPECT_OUT="${HEALTH_TEST}" FAKE_CREATE=ok _contract image-contract.sh img:1
if grep -q -E "^create --pull=never --label claude.machine-run= --label git-proxy.e2e-owner=${OWNER_HASH} --label git-proxy.invocation=[^ ]+ img:1" "${FAKE_DOCKER_LOG}" && grep -q "^start -a ${ZEROS}" "${FAKE_DOCKER_LOG}" && grep -q "^cp ${ZEROS}:/etc/nginx/nginx.conf" "${FAKE_DOCKER_LOG}" && grep -q "^rm -f ${ZEROS}" "${FAKE_DOCKER_LOG}"; then _pass "created_container_carries_both_labels_and_is_started_copied_and_removed_by_its_id"; else _fail "created_container_carries_both_labels_and_is_started_copied_and_removed_by_its_id" "$(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_IMAGE_INSPECT_OUT="${HEALTH_TEST}" FAKE_CREATE=ok FAKE_CONTAINER_RM=fail _contract image-contract.sh img:1
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  img:1_mode_0600_container_removed: container ${ZEROS} could not be removed"* ]]; then _pass "failed_container_removal_fails_the_mode_case"; else _fail "failed_container_removal_fails_the_mode_case" "exit ${STATUS}: ${OUTPUT: -300}"; fi
FAKE_IMAGE_INSPECT_OUT="${HEALTH_TEST}" FAKE_CREATE=ok FAKE_START=fail _contract image-contract.sh img:1
if [[ "${OUTPUT}" == *"FAIL  img:1_configuration_written: run-git-proxy -t failed"* ]] && grep -q "^rm -f ${ZEROS}" "${FAKE_DOCKER_LOG}"; then _pass "failed_start_fails_the_case_and_removes_the_container_by_its_id"; else _fail "failed_start_fails_the_case_and_removes_the_container_by_its_id" "${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_IMAGE_INSPECT_OUT="${HEALTH_TEST}" FAKE_RUN_D=fail _contract image-contract.sh img:1
if [[ "${OUTPUT}" == *"FAIL  img:1_turns_healthy: the container could not be started"* ]]; then _pass "failed_health_container_start_fails_the_case"; else _fail "failed_health_container_start_fails_the_case" "${OUTPUT: -300}"; fi
# an interrupt while the health container runs removes it by its id and keeps the status of the interrupt
: > "${FAKE_DOCKER_LOG}"
FAKE_IMAGE_INSPECT_OUT="${HEALTH_TEST}" FAKE_RUN_D=ok FAKE_CREATE=ok FAKE_INSPECT_SLEEP=5 timeout --preserve-status --signal=TERM 2 bash "${ROOT}/tests/image-contract.sh" img:1 > "${WORK}/interrupted.out" 2>&1
STATUS=$?
if [[ ${STATUS} -eq 143 ]] && [[ "$(grep -c "^rm -f ${ZEROS}" "${FAKE_DOCKER_LOG}")" -ge 2 ]]; then _pass "interrupt_removes_the_health_container_by_its_id"; else _fail "interrupt_removes_the_health_container_by_its_id" "exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
# the config contract creates no stack, runs no `compose down`, and fails when the image of the token files stays
FAKE_IMAGE_PRIOR= FAKE_IMAGE_LS=present _contract config-contract.sh img:1
if ! grep -q " down " "${FAKE_DOCKER_LOG}" && grep -q "^image rm git-proxy-config-tokens-" "${FAKE_DOCKER_LOG}" && grep -q "^image ls --quiet --filter reference=git-proxy-config-tokens-" "${FAKE_DOCKER_LOG}"; then _pass "config_cleanup_runs_no_compose_down_and_removes_the_tokens_image_by_reference"; else _fail "config_cleanup_runs_no_compose_down_and_removes_the_tokens_image_by_reference" "$(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_IMAGE_PRIOR= FAKE_IMAGE_LS=present FAKE_RM=fail _contract config-contract.sh img:1
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"the image git-proxy-config-tokens-"*"could not be removed"* ]]; then _pass "failed_tokens_image_removal_fails_the_contract"; else _fail "failed_tokens_image_removal_fails_the_contract" "exit ${STATUS}: ${OUTPUT: -300}"; fi
FAKE_IMAGE_LS=absent _contract config-contract.sh img:1
if [[ "${OUTPUT}" != *"could not be"* ]] && ! grep -q "^image rm git-proxy-config-tokens-" "${FAKE_DOCKER_LOG}"; then _pass "absent_tokens_image_is_no_error"; else _fail "absent_tokens_image_is_no_error" "${OUTPUT: -300}"; fi

# the other runners take a lock of their own, keep a stack they cannot list or that holds a resource of another
# owner, and stop before they build when the removal at the start fails
for entry in "run-e2e.sh@@git-proxy-e2e-gitlab@@gitlab"; do
    runner="${entry%%@@*}"
    rest="${entry#*@@}"
    stack="${rest%%@@*}"
    arguments="${rest#*@@}"
    [[ "${arguments}" == "${rest}" ]] && arguments=""
    for listing in fail foreign unlabelled mixed; do
        : > "${FAKE_DOCKER_LOG}"
        OUTPUT=$(FAKE_PS="${listing}" bash "${ROOT}/tests/${runner}" ${arguments} 2>&1)
        STATUS=$?
        if [[ ${STATUS} -ne 0 ]] && ! _changed && [[ "${OUTPUT}" == *"could not be listed"* || "${OUTPUT}" == *"another owner or without an owner label"* ]]; then
            _pass "${runner%.sh}${arguments:+_${arguments}}_keeps_the_stack_on_a_${listing}_listing"
        else
            _fail "${runner%.sh}${arguments:+_${arguments}}_keeps_the_stack_on_a_${listing}_listing" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
        fi
    done
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(FAKE_PS=own FAKE_DOWN=fail bash "${ROOT}/tests/${runner}" ${arguments} 2>&1)
    STATUS=$?
    if [[ ${STATUS} -ne 0 ]] && ! grep -q -E '^(compose .* )?(up|run|build|exec|tag|save|image)( |$)' "${FAKE_DOCKER_LOG}" && [[ "${OUTPUT}" == *"failed, so it may still stand"* ]]; then
        _pass "${runner%.sh}${arguments:+_${arguments}}_does_not_start_after_a_failed_removal"
    else
        _fail "${runner%.sh}${arguments:+_${arguments}}_does_not_start_after_a_failed_removal" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
    fi
    mkdir -p "${E2E_LOCK_DIR}"
    exec 8> "${E2E_LOCK_DIR}/e2e-${stack}.lock"
    flock -n 8
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(FAKE_PS=own bash "${ROOT}/tests/${runner}" ${arguments} 2>&1)
    STATUS=$?
    if [[ ${STATUS} -ne 0 ]] && [[ ! -s "${FAKE_DOCKER_LOG}" ]] && [[ "${OUTPUT}" == *"another command of the stack ${stack}"* ]]; then
        _pass "${runner%.sh}${arguments:+_${arguments}}_changes_nothing_while_the_lock_is_held"
    else
        _fail "${runner%.sh}${arguments:+_${arguments}}_changes_nothing_while_the_lock_is_held" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
    fi
    exec 8>&-
done

# green control through the real config contract: the fake answers every accepted call as the image
# does and every refused call with its message, so the contract ends green; a tokens image that
# cannot be listed or removed then turns it red, and a copy that ignores the cleanup stays green
_config() { FAKE_RUN=gitproxy _contract config-contract.sh img:1; }
FAKE_IMAGE_PRIOR= FAKE_IMAGE_LS=present _config
if [[ ${STATUS} -eq 0 && "${OUTPUT}" == *", 0 failed"* && "${OUTPUT}" != *"FAIL "* ]]; then _pass "config_contract_is_green_with_a_clean_cleanup"; else _fail "config_contract_is_green_with_a_clean_cleanup" "exit ${STATUS}: ${OUTPUT: -400}"; fi
FAKE_IMAGE_LS=absent _config
if [[ ${STATUS} -eq 0 && "${OUTPUT}" == *", 0 failed"* ]]; then _pass "config_contract_stays_green_when_the_tokens_image_is_absent"; else _fail "config_contract_stays_green_when_the_tokens_image_is_absent" "exit ${STATUS}: ${OUTPUT: -400}"; fi
FAKE_IMAGE_PRIOR= FAKE_IMAGE_LS=present FAKE_RM=fail _config
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *", 0 failed"* && "${OUTPUT}" == *"could not be removed"* && "${OUTPUT}" == *"the final cleanup failed"* ]]; then _pass "green_config_contract_turns_red_on_a_failed_tokens_image_removal"; else _fail "green_config_contract_turns_red_on_a_failed_tokens_image_removal" "exit ${STATUS}: ${OUTPUT: -400}"; fi
FAKE_LS_FAIL_AFTER=built FAKE_IMAGE_PRIOR= FAKE_IMAGE_LS=fail _config
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *", 0 failed"* && "${OUTPUT}" == *"could not be listed"* && "${OUTPUT}" == *"the final cleanup failed"* ]]; then _pass "green_config_contract_turns_red_on_a_failed_tokens_image_listing"; else _fail "green_config_contract_turns_red_on_a_failed_tokens_image_listing" "exit ${STATUS}: ${OUTPUT: -400}"; fi
mkdir -p "${WORK}/mutant/tests"
MUTANT=$(<"${ROOT}/tests/config-contract.sh")
CALL='if ! cleanup; then'
IGNORED='if ! { cleanup; true; }; then'
MUTANT="${MUTANT/"${CALL}"/"${IGNORED}"}"
if [[ "${MUTANT}" == *"${IGNORED}"* ]]; then
    printf '%s\n' "${MUTANT}" > "${WORK}/mutant/tests/config-contract.sh"
    for failure in "FAKE_RM=fail" "FAKE_IMAGE_LS=fail"; do
        : > "${FAKE_DOCKER_LOG}"
        rm -f "${FAKE_DOCKER_LOG}.built"
        OUTPUT=$(env FAKE_RUN=gitproxy FAKE_IMAGE_PRIOR= FAKE_LS_FAIL_AFTER=built FAKE_IMAGE_LS=present "${failure}" bash "${WORK}/mutant/tests/config-contract.sh" img:1 2>&1)
        STATUS=$?
        if [[ ${STATUS} -eq 0 && "${OUTPUT}" == *", 0 failed"* ]]; then _pass "mutant_ignoring_the_cleanup_return_stays_green_on_${failure%%=*}_${failure##*=}"; else _fail "mutant_ignoring_the_cleanup_return_stays_green_on_${failure%%=*}_${failure##*=}" "exit ${STATUS}: ${OUTPUT: -300}"; fi
    done
else
    _fail "mutant_of_the_cleanup_return_was_built" "the cleanup call of tests/config-contract.sh has another form"
fi

# the image contract on a copy without the exit cleanup: an interrupt leaves the health container behind
mkdir -p "${WORK}/leakyimage/tests"
LEAKY=$(<"${ROOT}/tests/image-contract.sh")
TRAP='trap finish EXIT'
NOTRAP='trap : EXIT'
LEAKY="${LEAKY/"${TRAP}"/"${NOTRAP}"}"
if [[ "${LEAKY}" == *"${NOTRAP}"* ]]; then
    printf '%s\n' "${LEAKY}" > "${WORK}/leakyimage/tests/image-contract.sh"
    : > "${FAKE_DOCKER_LOG}"
    FAKE_IMAGE_INSPECT_OUT="${HEALTH_TEST}" FAKE_RUN_D=ok FAKE_CREATE=ok FAKE_INSPECT_SLEEP=5 timeout --preserve-status --signal=TERM 2 bash "${WORK}/leakyimage/tests/image-contract.sh" img:1 > "${WORK}/leakyimage.out" 2>&1
    if [[ "$(grep -c "^rm -f ${ZEROS}" "${FAKE_DOCKER_LOG}")" -eq 1 ]]; then _pass "mutant_image_contract_without_the_exit_cleanup_leaves_the_health_container_behind"; else _fail "mutant_image_contract_without_the_exit_cleanup_leaves_the_health_container_behind" "$(cat "${FAKE_DOCKER_LOG}")"; fi
else
    _fail "mutant_of_the_image_contract_trap_was_built" "the trap of tests/image-contract.sh has another form"
fi

# the wrapper removes its private tags on every way out: a signal while the build or the contract still
# runs in the foreground ends it with 143 and leaves no tag, also when the lookup or the removal fails;
# a copy without the exit trap leaves the tags behind
for phase in build contract; do
    for failure in none rm ls; do
        : > "${FAKE_DOCKER_LOG}"
        sleeper=FAKE_RUN_SLEEP=5
        [[ "${phase}" == build ]] && sleeper=FAKE_BUILD_SLEEP=5
        injected=FAKE_UNUSED=1
        [[ "${failure}" == rm ]] && injected=FAKE_RM=fail
        [[ "${failure}" == ls ]] && injected=FAKE_IMAGE_LS=fail
        env "${sleeper}" "${injected}" timeout --preserve-status --signal=TERM 2 bash "${ROOT}/tests/image-check.sh" image > "${WORK}/interrupted.out" 2>&1
        STATUS=$?
        lookup="^image ls --quiet --filter reference=.*-test:"
        removal="^image rm .*-test:"
        if [[ ${STATUS} -eq 143 ]] && grep -q -E "${lookup}" "${FAKE_DOCKER_LOG}" && { [[ "${failure}" != none ]] || grep -q -E "${removal}" "${FAKE_DOCKER_LOG}"; }; then
            _pass "signal_during_the_${phase}_removes_the_tags_and_keeps_143_with_failing_${failure}"
        else
            _fail "signal_during_the_${phase}_removes_the_tags_and_keeps_143_with_failing_${failure}" "exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"
        fi
    done
done
mkdir -p "${WORK}/leakywrapper/tests"
LEAKY=$(<"${ROOT}/tests/image-check.sh")
TRAP='trap finish EXIT'
NOTRAP='trap : EXIT'
LEAKY="${LEAKY/"${TRAP}"/"${NOTRAP}"}"
if [[ "${LEAKY}" == *"${NOTRAP}"* ]]; then
    cp "${ROOT}/tests/stack.sh" "${WORK}/leakywrapper/tests/stack.sh"
    mkdir -p "${WORK}/leakywrapper/tests/e2e"
    cp "${ROOT}/tests/e2e/docker-compose.yml" "${WORK}/leakywrapper/tests/e2e/docker-compose.yml"
    printf '%s\n' "${LEAKY}" > "${WORK}/leakywrapper/tests/image-check.sh"
    : > "${FAKE_DOCKER_LOG}"
    env FAKE_BUILD_SLEEP=5 timeout --preserve-status --signal=TERM 2 bash "${WORK}/leakywrapper/tests/image-check.sh" image > "${WORK}/leaky.out" 2>&1
    if ! grep -q -E "^image rm .*-test:" "${FAKE_DOCKER_LOG}"; then _pass "mutant_wrapper_without_the_exit_trap_leaves_the_tags_behind"; else _fail "mutant_wrapper_without_the_exit_trap_leaves_the_tags_behind" "$(cat "${FAKE_DOCKER_LOG}")"; fi
else
    _fail "mutant_of_the_wrapper_trap_was_built" "the trap of tests/image-check.sh has another form"
fi

# a second TERM while the removal of the tag runs does not end the wrapper: the removal is finished, the lock stays
# held until then and is free after, and the status is that of the first signal; a copy that resets INT and TERM
# before the cleanup is ended by the second signal
_twice() {
    : > "${FAKE_DOCKER_LOG}"
    env FAKE_BUILD_SLEEP=2 FAKE_RM_SLEEP=4 timeout --preserve-status --signal=TERM 3 timeout --foreground --preserve-status --signal=TERM 1 bash "${ROOT}/tests/image-check.sh" image > "${WORK}/twice.out" 2>&1 &
    local outer=$!
    for _ in $(seq 1 100); do grep -q "^image rm " "${FAKE_DOCKER_LOG}" && break; sleep 0.1; done
    sleep 1.5
    if flock -n "${E2E_LOCK_DIR}/e2e-${STACK}.lock" true; then DURING=free; else DURING=held; fi
    wait "${outer}"
    STATUS=$?
    echo "wrapper ended" >> "${FAKE_DOCKER_LOG}"
    if flock -n "${E2E_LOCK_DIR}/e2e-${STACK}.lock" true; then AFTER=free; else AFTER=held; fi
    if grep -q "^removal finished" "${FAKE_DOCKER_LOG}"; then FINISHED=yes; else FINISHED=no; fi
    FIN_LINE=$(grep -n "^removal finished" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
    END_LINE=$(grep -n "^wrapper ended" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
}
_twice
if [[ "${DURING}" == held && "${AFTER}" == free && "${FINISHED}" == yes && ${STATUS} -eq 143 && -n "${FIN_LINE}" && -n "${END_LINE}" && ${FIN_LINE} -lt ${END_LINE} ]]; then _pass "second_term_during_the_removal_does_not_end_the_wrapper_and_the_lock_stays_held"; else _fail "second_term_during_the_removal_does_not_end_the_wrapper_and_the_lock_stays_held" "during ${DURING}, after ${AFTER}, removal finished ${FINISHED}, exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
mkdir -p "${WORK}/twicewrapper"
mkdir -p "${WORK}/twicewrapper/tests/e2e"
cp "${ROOT}/tests/stack.sh" "${WORK}/twicewrapper/tests/stack.sh"
cp "${ROOT}/tests/e2e/docker-compose.yml" "${WORK}/twicewrapper/tests/e2e/docker-compose.yml"
OLDTRAP="trap '' INT TERM"
NEWTRAP="trap - INT TERM"
TWICE=$(<"${ROOT}/tests/image-check.sh")
TWICE="${TWICE/"${OLDTRAP}"/"${NEWTRAP}"}"
if [[ "${TWICE}" == *"${NEWTRAP}"* && "${TWICE}" != *"${OLDTRAP}"* ]]; then
    printf '%s\n' "${TWICE}" > "${WORK}/twicewrapper/tests/image-check.sh"
    _twice_mutant() { :; }
    : > "${FAKE_DOCKER_LOG}"
    env FAKE_BUILD_SLEEP=2 FAKE_RM_SLEEP=4 timeout --preserve-status --signal=TERM 3 timeout --foreground --preserve-status --signal=TERM 1 bash "${WORK}/twicewrapper/tests/image-check.sh" image > "${WORK}/twice-mutant.out" 2>&1
    echo "wrapper ended" >> "${FAKE_DOCKER_LOG}"
    # the orphaned removal ends later; the wrapper itself must have ended before it
    sleep 3.5
    FIN_LINE=$(grep -n "^removal finished" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
    END_LINE=$(grep -n "^wrapper ended" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
    if [[ -n "${END_LINE}" && ( -z "${FIN_LINE}" || ${END_LINE} -lt ${FIN_LINE} ) ]]; then _pass "mutant_that_resets_int_and_term_before_the_cleanup_is_ended_by_the_second_signal"; else _fail "mutant_that_resets_int_and_term_before_the_cleanup_is_ended_by_the_second_signal" "$(cat "${FAKE_DOCKER_LOG}")"; fi
else
    _fail "mutant_of_the_signal_reset_was_built" "the reset of the wrapper has another form"
fi

# a second INT while the removal of the tag runs does not end the wrapper: the removal is finished, the lock stays
# held until then and is free after, and the status is that of the first signal; a copy that resets only INT
# before the cleanup is ended by the second signal
_twiceint() {
    : > "${FAKE_DOCKER_LOG}"
    env FAKE_BUILD_SLEEP=2 FAKE_RM_SLEEP=4 timeout --preserve-status --signal=INT 3 timeout --foreground --preserve-status --signal=TERM 1 bash "${ROOT}/tests/image-check.sh" image > "${WORK}/twiceint.out" 2>&1 &
    local outer=$!
    for _ in $(seq 1 100); do grep -q "^image rm " "${FAKE_DOCKER_LOG}" && break; sleep 0.1; done
    sleep 1.5
    if flock -n "${E2E_LOCK_DIR}/e2e-${STACK}.lock" true; then DURING=free; else DURING=held; fi
    wait "${outer}"
    STATUS=$?
    echo "wrapper ended" >> "${FAKE_DOCKER_LOG}"
    if flock -n "${E2E_LOCK_DIR}/e2e-${STACK}.lock" true; then AFTER=free; else AFTER=held; fi
    if grep -q "^removal finished" "${FAKE_DOCKER_LOG}"; then FINISHED=yes; else FINISHED=no; fi
    FIN_LINE=$(grep -n "^removal finished" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
    END_LINE=$(grep -n "^wrapper ended" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
}
_twiceint
if [[ "${DURING}" == held && "${AFTER}" == free && "${FINISHED}" == yes && ${STATUS} -eq 143 && -n "${FIN_LINE}" && -n "${END_LINE}" && ${FIN_LINE} -lt ${END_LINE} ]]; then _pass "second_int_during_the_removal_does_not_end_the_wrapper_and_the_lock_stays_held"; else _fail "second_int_during_the_removal_does_not_end_the_wrapper_and_the_lock_stays_held" "during ${DURING}, after ${AFTER}, removal finished ${FINISHED}, exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
mkdir -p "${WORK}/twiceintwrapper"
mkdir -p "${WORK}/twiceintwrapper/tests/e2e"
cp "${ROOT}/tests/stack.sh" "${WORK}/twiceintwrapper/tests/stack.sh"
cp "${ROOT}/tests/e2e/docker-compose.yml" "${WORK}/twiceintwrapper/tests/e2e/docker-compose.yml"
OLDTRAP="trap '' INT TERM"
NEWTRAP="trap - INT"$'\n'"    trap '' TERM"
TWICE=$(<"${ROOT}/tests/image-check.sh")
TWICE="${TWICE/"${OLDTRAP}"/"${NEWTRAP}"}"
if [[ "${TWICE}" == *"${NEWTRAP}"* && "${TWICE}" != *"${OLDTRAP}"* ]]; then
    printf '%s\n' "${TWICE}" > "${WORK}/twiceintwrapper/tests/image-check.sh"
    _twiceint_mutant() { :; }
    : > "${FAKE_DOCKER_LOG}"
    env FAKE_BUILD_SLEEP=2 FAKE_RM_SLEEP=4 timeout --preserve-status --signal=INT 3 timeout --foreground --preserve-status --signal=TERM 1 bash "${WORK}/twiceintwrapper/tests/image-check.sh" image > "${WORK}/twiceint-mutant.out" 2>&1
    echo "wrapper ended" >> "${FAKE_DOCKER_LOG}"
    # the orphaned removal ends later; the wrapper itself must have ended before it
    sleep 3.5
    FIN_LINE=$(grep -n "^removal finished" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
    END_LINE=$(grep -n "^wrapper ended" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
    if [[ -n "${END_LINE}" && ( -z "${FIN_LINE}" || ${END_LINE} -lt ${FIN_LINE} ) ]]; then _pass "mutant_that_resets_only_int_before_the_cleanup_is_ended_by_the_second_int"; else _fail "mutant_that_resets_only_int_before_the_cleanup_is_ended_by_the_second_int" "$(cat "${FAKE_DOCKER_LOG}")"; fi
else
    _fail "mutant_of_the_int_reset_was_built" "the reset of the wrapper has another form"
fi

# the normal cleanup of the runner, which the EXIT trap starts after a signal, holds the lock and ignores a second INT or
# TERM: the first TERM ends the runner during its build, the second signal arrives while the removal of its image runs;
# the removal is finished before the runner ends, the lock is held until then and free after, and the status is that
# of the first signal; a copy with the old stack_finish is ended by the second signal
_finish_signals() {
    : > "${FAKE_DOCKER_LOG}"
    # a plain `&` starts the job with SIGINT ignored, so the second INT would reach nothing: job control starts it as a terminal does
    set -m
    env FAKE_PS=empty FAKE_BUILD_SLEEP=2 FAKE_RM_SLEEP=4 timeout --preserve-status --signal="$1" 3 timeout --foreground --preserve-status --signal=TERM 1 bash "$2/tests/${RUNNER}" > "${WORK}/finish-$1.out" 2>&1 &
    local outer=$!
    set +m
    for _ in $(seq 1 100); do grep -q "^image rm " "${FAKE_DOCKER_LOG}" && break; sleep 0.1; done
    sleep 1.5
    if flock -n "${E2E_LOCK_DIR}/e2e-git-proxy-e2e.lock" true; then DURING=free; else DURING=held; fi
    wait "${outer}"
    STATUS=$?
    echo "runner ended" >> "${FAKE_DOCKER_LOG}"
    if flock -n "${E2E_LOCK_DIR}/e2e-git-proxy-e2e.lock" true; then AFTER=free; else AFTER=held; fi
    # the orphaned removal of a runner that was ended early finishes later
    sleep "$3"
    REMOVALS=$(grep -c "^image rm " "${FAKE_DOCKER_LOG}")
    FINISHED=$(grep -c "^removal finished" "${FAKE_DOCKER_LOG}")
    FIN_LINE=$(grep -n "^removal finished" "${FAKE_DOCKER_LOG}" | tail -n 1 | cut -d: -f1)
    END_LINE=$(grep -n "^runner ended" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
}
# the copy of the checkout with the old stack_finish: the other entries are links, tests/ is a copy
FINISHROOT="${WORK}/finishroot"
mkdir -p "${FINISHROOT}"
for entry in "${ROOT}"/* "${ROOT}"/.[!.]*; do
    [[ -e "${entry}" ]] || continue
    case "${entry##*/}" in tests | build | node_modules | .git) continue ;; esac
    ln -s "${entry}" "${FINISHROOT}/${entry##*/}"
done
cp -r "${ROOT}/tests" "${FINISHROOT}/tests"
OLDFINISH=$(<"${FINISHROOT}/tests/stack.sh")
IGNORING="    trap '' INT TERM"$'\n'
NOTIGNORING=""
OLDFINISH="${OLDFINISH/"${IGNORING}"/"${NOTIGNORING}"}"
FINISH_MUTANT=1
if [[ "${OLDFINISH}" == *"trap '' INT TERM"* ]]; then
    FINISH_MUTANT=0
    _fail "mutant_of_stack_finish_was_built" "stack_finish has another form"
else
    printf '%s\n' "${OLDFINISH}" > "${FINISHROOT}/tests/stack.sh"
fi
for sig in INT TERM; do
    _finish_signals "${sig}" "${ROOT}" 0
    if [[ "${DURING}" == held && "${AFTER}" == free && ${STATUS} -eq 143 && ${REMOVALS} -ge 1 && ${FINISHED} -eq ${REMOVALS} && -n "${FIN_LINE}" && -n "${END_LINE}" && ${FIN_LINE} -lt ${END_LINE} ]]; then
        _pass "second_${sig}_during_the_runner_cleanup_does_not_end_it_and_the_lock_stays_held"
    else
        _fail "second_${sig}_during_the_runner_cleanup_does_not_end_it_and_the_lock_stays_held" "during ${DURING}, after ${AFTER}, exit ${STATUS}, removals ${REMOVALS}, finished ${FINISHED}: $(cat "${FAKE_DOCKER_LOG}")"
    fi
    if [[ ${FINISH_MUTANT} -eq 1 ]]; then
        _finish_signals "${sig}" "${FINISHROOT}" 3.5
        if [[ -n "${END_LINE}" && ( -z "${FIN_LINE}" || ${END_LINE} -lt ${FIN_LINE} ) ]]; then
            _pass "mutant_with_the_old_stack_finish_is_ended_by_a_second_${sig}"
        else
            _fail "mutant_with_the_old_stack_finish_is_ended_by_a_second_${sig}" "$(cat "${FAKE_DOCKER_LOG}")"
        fi
    fi
done

# a measurement that fails counts: a directory that does not exist, a failed search, an unreadable file and a directory
# without any Dockerfile and any compose file fail the gate
OUTPUT=$(bash "${ROOT}/tests/unprivileged-contract.sh" "${WORK}/no-such-directory" 2>&1)
STATUS=$?
if [[ ${STATUS} -eq 2 && "${OUTPUT}" == *"is not a directory"* && "${OUTPUT}" != *"0 passed, 0 failed"* ]]; then _pass "missing_directory_fails_the_gate_with_status_2"; else _fail "missing_directory_fails_the_gate_with_status_2" "exit ${STATUS}: ${OUTPUT}"; fi
rm -rf "${WORK}/fx" && mkdir -p "${WORK}/fx/empty"
_unprivileged
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  directory_holds_a_dockerfile_or_a_compose_file"* ]]; then _pass "empty_directory_fails_the_gate"; else _fail "empty_directory_fails_the_gate" "exit ${STATUS}: ${OUTPUT}"; fi
mkdir -p "${WORK}/findbin"
printf '#!/usr/bin/env bash\nexit 1\n' > "${WORK}/findbin/find"
chmod +x "${WORK}/findbin/find"
_fixture a 'FROM python:3.12-slim\nUSER app\n' Dockerfile
OUTPUT=$(PATH="${WORK}/findbin:${PATH}" bash "${ROOT}/tests/unprivileged-contract.sh" "${WORK}/fx" 2>&1)
STATUS=$?
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  scan_of_dockerfile_files"* && "${OUTPUT}" == *"FAIL  scan_of_compose_files"* ]]; then _pass "failed_search_fails_the_gate"; else _fail "failed_search_fails_the_gate" "exit ${STATUS}: ${OUTPUT}"; fi
# a file that cannot be read cannot be made unreadable for root, so the two cases need another user
if [[ "$(id -u)" -ne 0 ]]; then
    _fixture a 'FROM python:3.12-slim\nUSER app\n' Dockerfile
    chmod 000 "${WORK}/fx/a/Dockerfile"
    _unprivileged
    chmod 600 "${WORK}/fx/a/Dockerfile"
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  dockerfile_a_Dockerfile_is_read"* ]]; then _pass "unreadable_dockerfile_fails_the_gate"; else _fail "unreadable_dockerfile_fails_the_gate" "exit ${STATUS}: ${OUTPUT}"; fi
    _fixture a 'services:\n  helper:\n    image: alpine\n    user: "10001:10001"\n' docker-compose.yml
    chmod 000 "${WORK}/fx/a/docker-compose.yml"
    _unprivileged
    chmod 600 "${WORK}/fx/a/docker-compose.yml"
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  compose_a_docker-compose.yml_is_read"* ]]; then _pass "unreadable_compose_file_fails_the_gate"; else _fail "unreadable_compose_file_fails_the_gate" "exit ${STATUS}: ${OUTPUT}"; fi
fi

# a service that runs as root needs the decision it rests on: a reason in a comment is no authorization
_fixture a 'services:\n  helper:\n    # root-required: chown of a volume\n    image: alpine\n' docker-compose.yml
_unprivileged
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  compose_a_docker-compose.yml_helper_root_exception_has_a_decision"* ]]; then _pass "root_exception_without_a_decision_fails"; else _fail "root_exception_without_a_decision_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'services:\n  helper:\n    # root-required: chown of a volume (decision: 2026-12-01 recorded in the prompt log)\n    image: alpine\n' docker-compose.yml
_unprivileged
if [[ ${STATUS} -eq 0 && "${OUTPUT}" == *"PASS  compose_a_docker-compose.yml_helper_documented_root_exception_(chown of a volume; decision 2026-12-01 recorded in the prompt log)"* ]]; then _pass "root_exception_with_a_decision_passes_and_names_it"; else _fail "root_exception_with_a_decision_passes_and_names_it" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'services:\n  helper:\n    # root-required: chown of a volume (decision: yesterday)\n    image: alpine\n' docker-compose.yml
_unprivileged
if [[ ${STATUS} -ne 0 ]]; then _pass "root_exception_with_an_undated_decision_fails"; else _fail "root_exception_with_an_undated_decision_fails" "exit ${STATUS}: ${OUTPUT}"; fi

# the gate on a copy of the real e2e stack: every GitLab component passes with the user it sets, and the same stack
# fails once a component runs as root or rests on a root exception without a decision
E2E_COMPOSE=$(<"${ROOT}/tests/e2e/docker-compose.yml")
_e2e_fixture() {
    rm -rf "${WORK}/fx" && mkdir -p "${WORK}/fx/e2e"
    printf '%s\n' "$1" > "${WORK}/fx/e2e/docker-compose.yml"
}
_e2e_fixture "${E2E_COMPOSE}"
_unprivileged
MISSING=""
for service in gitlab-secrets postgres redis gitaly migrations webservice workhorse; do
    [[ "${OUTPUT}" == *"PASS  compose_e2e_docker-compose.yml_${service}_runs_as_the_user_it_sets"* ]] || MISSING+=" ${service}"
done
if [[ ${STATUS} -eq 0 && -z "${MISSING}" && "${OUTPUT}" != *"root_exception"* ]]; then _pass "e2e_stack_passes_the_gate_with_every_gitlab_component_unprivileged"; else _fail "e2e_stack_passes_the_gate_with_every_gitlab_component_unprivileged" "exit ${STATUS}, not passed:${MISSING}: ${OUTPUT: -600}"; fi
AS_GIT='    user: git'
AS_ROOT='    user: root'
_e2e_fixture "${E2E_COMPOSE//"${AS_GIT}"/"${AS_ROOT}"}"
_unprivileged
MISSING=""
for service in gitaly migrations webservice workhorse; do
    [[ "${OUTPUT}" == *"FAIL  compose_e2e_docker-compose.yml_${service}_sets_user"* ]] || MISSING+=" ${service}"
done
if [[ ${STATUS} -ne 0 && -z "${MISSING}" ]]; then _pass "e2e_stack_with_gitlab_components_as_root_fails"; else _fail "e2e_stack_with_gitlab_components_as_root_fails" "exit ${STATUS}, not failed:${MISSING}: ${OUTPUT: -600}"; fi
AS_POSTGRES='    user: postgres'
AS_ZERO='    user: "0:0"'
_e2e_fixture "${E2E_COMPOSE/"${AS_POSTGRES}"/"${AS_ZERO}"}"
_unprivileged
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  compose_e2e_docker-compose.yml_postgres_sets_user"* ]]; then _pass "e2e_stack_with_postgres_as_0_0_fails"; else _fail "e2e_stack_with_postgres_as_0_0_fails" "exit ${STATUS}: ${OUTPUT: -600}"; fi
AS_REDIS='    user: redis'
ROOT_REASON='    # root-required: the image starts as root'
_e2e_fixture "${E2E_COMPOSE/"${AS_REDIS}"/"${ROOT_REASON}"}"
_unprivileged
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  compose_e2e_docker-compose.yml_redis_root_exception_has_a_decision"* ]]; then _pass "e2e_stack_with_a_root_exception_without_a_decision_fails"; else _fail "e2e_stack_with_a_root_exception_without_a_decision_fails" "exit ${STATUS}: ${OUTPUT: -600}"; fi

# every service, volume and network of the e2e stack carries both owner labels: the queue and the cleanup find a
# resource only by them; _unlabelled prints <section>/<name> of each entry without them
_unlabelled() {
    local line section="" name="" labelled=1
    local labels_re='^    (labels: \*labels|<<: \*(proxy|runner))[[:space:]]*$'
    _entry_end() {
        if [[ -n "${name}" && ${labelled} -eq 0 ]]; then echo "${section}/${name}"; fi
        name=""
        labelled=1
    }
    while IFS= read -r line; do
        if [[ "${line}" =~ ^([A-Za-z][A-Za-z0-9_-]*): ]]; then
            _entry_end
            section="${BASH_REMATCH[1]}"
        elif [[ "${line}" =~ ^\ \ ([A-Za-z0-9_-]+):[[:space:]]*$ ]]; then
            _entry_end
            case "${section}" in services | volumes | networks) name="${BASH_REMATCH[1]}"; labelled=0 ;; esac
        elif [[ -n "${name}" && "${line}" =~ ${labels_re} ]]; then
            labelled=1
        fi
    done <<< "$1"
    _entry_end
}
UNLABELLED=$(_unlabelled "${E2E_COMPOSE}")
if [[ -z "${UNLABELLED}" && "${E2E_COMPOSE}" == *'claude.machine-run: ${PACTA_LOCK_HOLDER_MACHINE:-}'* && "${E2E_COMPOSE}" == *'git-proxy.e2e-owner: ${E2E_OWNER:?'* ]]; then _pass "e2e_stack_labels_every_service_volume_and_network"; else _fail "e2e_stack_labels_every_service_volume_and_network" "without labels: ${UNLABELLED}"; fi
WITH_LABELS=$'  webservice:\n    labels: *labels\n'
WITHOUT_LABELS=$'  webservice:\n'
UNLABELLED=$(_unlabelled "${E2E_COMPOSE/"${WITH_LABELS}"/"${WITHOUT_LABELS}"}")
if [[ "${UNLABELLED}" == "services/webservice" ]]; then _pass "e2e_stack_service_without_labels_is_found"; else _fail "e2e_stack_service_without_labels_is_found" "found: «${UNLABELLED}»"; fi

_reset_fake() { rm -f "${FAKE_DOCKER_LOG}.ids" "${FAKE_DOCKER_LOG}.pending" "${FAKE_DOCKER_LOG}.rmfailed" "${FAKE_DOCKER_LOG}.built"; }
NINE="$(printf '%064d' 9)"
ONE="$(printf '%064d' 1)"

# the inspect results count only when the call succeeded
FAKE_INSPECT=failwithoutput FAKE_INSPECT_OUTPUT=somebody _contract image-contract.sh img:1
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  img:1_unprivileged_user"* && "${OUTPUT}" != *"PASS  img:1_unprivileged_user"* ]]; then _pass "failed_inspect_of_the_user_does_not_pass_although_it_prints_a_user"; else _fail "failed_inspect_of_the_user_does_not_pass_although_it_prints_a_user" "exit ${STATUS}: ${OUTPUT: -400}"; fi
FAKE_INSPECT=failwithoutput FAKE_INSPECT_OUTPUT="${HEALTH_TEST}" _contract image-contract.sh img:1
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  img:1_healthcheck_declared"* && "${OUTPUT}" != *"PASS  img:1_healthcheck_declared"* ]]; then _pass "failed_inspect_of_the_healthcheck_does_not_pass_although_it_prints_the_command"; else _fail "failed_inspect_of_the_healthcheck_does_not_pass_although_it_prints_the_command" "exit ${STATUS}: ${OUTPUT: -400}"; fi
FAKE_IMAGE_INSPECT_OUT="${HEALTH_TEST}" FAKE_CONTAINER_INSPECT=fail HEALTH_ATTEMPTS=2 HEALTH_PAUSE=0 FAKE_RUN_D=ok FAKE_CREATE=ok _contract image-contract.sh img:1
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  img:1_turns_healthy"* && "${OUTPUT}" != *"PASS  img:1_turns_healthy"* ]]; then _pass "failed_inspect_of_the_health_status_does_not_pass_although_it_prints_healthy"; else _fail "failed_inspect_of_the_health_status_does_not_pass_although_it_prints_healthy" "exit ${STATUS}: ${OUTPUT: -400}"; fi
# a container the daemon created whose answer never arrived is found again by the label of this invocation
_reset_fake
FAKE_IMAGE_INSPECT_OUT="${HEALTH_TEST}" FAKE_CREATE=partial _contract image-contract.sh img:1
if [[ ${STATUS} -ne 0 ]] && grep -q -E "^ps -a --quiet --no-trunc --filter label=git-proxy.invocation=[^ ]+ --filter label=git-proxy.e2e-owner=${OWNER_HASH}" "${FAKE_DOCKER_LOG}" && grep -q "^rm -f ${NINE}" "${FAKE_DOCKER_LOG}"; then _pass "partial_create_is_found_by_the_label_of_the_invocation_and_removed"; else _fail "partial_create_is_found_by_the_label_of_the_invocation_and_removed" "exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
# the removal of the first container fails, a later one is started: neither id is lost, and the last call removes the first again
FAKE_IDS=distinct FAKE_CONTAINER_RM=first FAKE_IMAGE_INSPECT_OUT="${HEALTH_TEST}" FAKE_CREATE=ok FAKE_RUN_D=ok _contract image-contract.sh img:1
if [[ ${STATUS} -ne 0 && "$(grep -c "^rm -f ${ZEROS}" "${FAKE_DOCKER_LOG}")" -eq 2 && "$(grep -c "^rm -f ${ONE}" "${FAKE_DOCKER_LOG}")" -eq 1 ]]; then _pass "failed_first_removal_is_kept_beside_the_later_container_and_retried"; else _fail "failed_first_removal_is_kept_beside_the_later_container_and_retried" "exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_IMAGE_INSPECT_OUT="${HEALTH_TEST}" FAKE_CREATE=ok FAKE_PS=fail _contract image-contract.sh img:1
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"the containers of this invocation could not be listed"* ]]; then _pass "failed_listing_of_the_invocation_fails_the_contract"; else _fail "failed_listing_of_the_invocation_fails_the_contract" "exit ${STATUS}: ${OUTPUT: -300}"; fi

# the audit holds the lock of its own, removes the image it made on every way out and leaves an image that was there and is
# unchanged; the failure or signal status stays
AUDIT_IMAGE="git-proxy-audit-${OWNER_HASH}"
mkdir -p "${E2E_LOCK_DIR}"
_audit() {
    : > "${FAKE_DOCKER_LOG}"
    _reset_fake
    OUTPUT=$(bash "${ROOT}/tests/audit.sh" 2>&1)
    STATUS=$?
}
FAKE_IMAGE_PRIOR= _audit
if [[ ${STATUS} -eq 0 ]] && grep -q -E "^build --no-cache .* -t ${AUDIT_IMAGE} tests/audit" "${FAKE_DOCKER_LOG}" && grep -q "^image rm ${AUDIT_IMAGE}" "${FAKE_DOCKER_LOG}"; then _pass "audit_builds_under_its_lock_and_removes_the_image_it_made"; else _fail "audit_builds_under_its_lock_and_removes_the_image_it_made" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_IMAGE_PRIOR= FAKE_BUILD_STATUS=1 _audit
if [[ ${STATUS} -eq 1 && "${OUTPUT}" == *"pip-audit reported a vulnerability or failed"* ]] && ! grep -q "^image rm" "${FAKE_DOCKER_LOG}"; then _pass "failed_audit_build_keeps_its_status_and_has_nothing_to_remove"; else _fail "failed_audit_build_keeps_its_status_and_has_nothing_to_remove" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_IMAGE_PRIOR=abc123abc123 FAKE_BUILD_STATUS=1 _audit
if [[ ${STATUS} -eq 1 ]] && ! grep -q "^image rm" "${FAKE_DOCKER_LOG}"; then _pass "unchanged_prior_image_survives_a_failed_audit_build"; else _fail "unchanged_prior_image_survives_a_failed_audit_build" "exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_IMAGE_PRIOR=abc123abc123 _audit
if [[ ${STATUS} -eq 0 ]] && grep -q "^image rm ${AUDIT_IMAGE}" "${FAKE_DOCKER_LOG}"; then _pass "image_the_audit_build_replaced_is_removed"; else _fail "image_the_audit_build_replaced_is_removed" "exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_IMAGE_PRIOR= FAKE_RM=fail _audit
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"could not be removed"* ]]; then _pass "failed_audit_image_removal_turns_a_green_audit_red"; else _fail "failed_audit_image_removal_turns_a_green_audit_red" "exit ${STATUS}: ${OUTPUT}"; fi
FAKE_IMAGE_LS=fail _audit
if [[ ${STATUS} -ne 0 ]] && ! grep -q "^build " "${FAKE_DOCKER_LOG}"; then _pass "failed_listing_before_the_audit_build_builds_nothing"; else _fail "failed_listing_before_the_audit_build_builds_nothing" "exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
exec 8> "${E2E_LOCK_DIR}/e2e-git-proxy-audit.lock"
flock -n 8
FAKE_IMAGE_PRIOR= _audit
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"another command of the stack git-proxy-audit"* ]] && ! grep -q "^build " "${FAKE_DOCKER_LOG}"; then _pass "audit_builds_nothing_while_the_lock_is_held"; else _fail "audit_builds_nothing_while_the_lock_is_held" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
exec 8>&-
for pair in "TERM:143" "INT:130"; do
    : > "${FAKE_DOCKER_LOG}"
    _reset_fake
    FAKE_IMAGE_PRIOR= FAKE_BUILD_SLEEP=5 timeout --preserve-status --signal="${pair%%:*}" 2 bash "${ROOT}/tests/audit.sh" > "${WORK}/audit-interrupted.out" 2>&1
    STATUS=$?
    if [[ ${STATUS} -eq ${pair##*:} ]] && grep -q "^image rm ${AUDIT_IMAGE}" "${FAKE_DOCKER_LOG}"; then _pass "audit_${pair%%:*}_during_the_build_removes_the_image_and_keeps_${pair##*:}"; else _fail "audit_${pair%%:*}_during_the_build_removes_the_image_and_keeps_${pair##*:}" "exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
done
mkdir -p "${WORK}/leakyaudit/tests"
LEAKYAUDIT=$(<"${ROOT}/tests/audit.sh")
TRAP='trap finish EXIT'
NOTRAP='trap : EXIT'
LEAKYAUDIT="${LEAKYAUDIT/"${TRAP}"/"${NOTRAP}"}"
if [[ "${LEAKYAUDIT}" == *"${NOTRAP}"* ]]; then
    printf '%s\n' "${LEAKYAUDIT}" > "${WORK}/leakyaudit/tests/audit.sh"
    cp "${ROOT}/tests/stack.sh" "${WORK}/leakyaudit/tests/stack.sh"
    : > "${FAKE_DOCKER_LOG}"
    _reset_fake
    FAKE_IMAGE_PRIOR= FAKE_BUILD_SLEEP=5 timeout --preserve-status --signal=TERM 2 bash "${WORK}/leakyaudit/tests/audit.sh" > "${WORK}/audit-leaky.out" 2>&1
    if ! grep -q "^image rm " "${FAKE_DOCKER_LOG}"; then _pass "mutant_audit_without_the_exit_trap_leaves_the_image_behind"; else _fail "mutant_audit_without_the_exit_trap_leaves_the_image_behind" "$(cat "${FAKE_DOCKER_LOG}")"; fi
else
    _fail "mutant_of_the_audit_trap_was_built" "the trap of tests/audit.sh has another form"
fi
# the image of the token files: an unchanged prior reference survives, one a build made goes, also when the build was interrupted
_reset_fake
FAKE_IMAGE_PRIOR=abc123abc123 FAKE_BUILD_STATUS=1 _contract config-contract.sh img:1
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  tokens_image_built"* ]] && ! grep -q "^image rm git-proxy-config-tokens-" "${FAKE_DOCKER_LOG}"; then _pass "unchanged_prior_tokens_image_survives_a_failed_build"; else _fail "unchanged_prior_tokens_image_survives_a_failed_build" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"; fi
: > "${FAKE_DOCKER_LOG}"
_reset_fake
FAKE_IMAGE_PRIOR= FAKE_BUILD_SLEEP=5 timeout --preserve-status --signal=TERM 2 bash "${ROOT}/tests/config-contract.sh" img:1 > "${WORK}/config-interrupted.out" 2>&1
STATUS=$?
if [[ ${STATUS} -eq 143 ]] && grep -q "^image rm git-proxy-config-tokens-" "${FAKE_DOCKER_LOG}"; then _pass "tag_made_by_an_interrupted_tokens_build_is_removed"; else _fail "tag_made_by_an_interrupted_tokens_build_is_removed" "exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_IMAGE_LS=fail _contract config-contract.sh img:1
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  tokens_image_listed"* ]] && ! grep -q "^compose .* build" "${FAKE_DOCKER_LOG}"; then _pass "failed_listing_before_the_tokens_build_builds_nothing"; else _fail "failed_listing_before_the_tokens_build_builds_nothing" "exit ${STATUS}: ${OUTPUT: -300}"; fi

# the GitLab part of the runner: the start, the state of the migrations, a status page and a setup count only from
# calls that succeeded, and nothing after a failed step runs the setup or the tests
_gitlab() {
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(GITLAB_WEB_ATTEMPTS=2 GITLAB_POLL_PAUSE=0 GITLAB_SETUP_PAUSE=0 FAKE_PS=empty bash "${ROOT}/tests/run-e2e.sh" gitlab 2>&1)
    STATUS=$?
}
# a command of the fake log that runs the setup of GitLab or the tests
_setup_or_tests() { grep -q -E '^compose .* (exec .*/rails runner|run --rm)' "${FAKE_DOCKER_LOG}"; }
FAKE_UP_STATUS=1 _gitlab
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL: the components of GitLab did not become healthy"* ]] && ! _setup_or_tests; then _pass "failed_start_of_the_gitlab_components_stops_before_the_setup"; else _fail "failed_start_of_the_gitlab_components_stops_before_the_setup" "exit ${STATUS}: ${OUTPUT: -400}; $(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_MIGRATIONS_OUT="exited 1" _gitlab
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL: the migrations of GitLab did not end with 0: exited 1"* ]] && ! _setup_or_tests; then _pass "failed_migrations_stop_before_the_setup"; else _fail "failed_migrations_stop_before_the_setup" "exit ${STATUS}: ${OUTPUT: -400}; $(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_MIGRATIONS_OUT="exited 0" FAKE_MIGRATIONS_STATUS=1 _gitlab
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL: the state of the migrations of GitLab could not be read"* ]] && ! _setup_or_tests; then _pass "unreadable_state_of_the_migrations_is_no_success"; else _fail "unreadable_state_of_the_migrations_is_no_success" "exit ${STATUS}: ${OUTPUT: -400}; $(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_SETUP_OUT="TOKEN=glpat-plausible" FAKE_SETUP_STATUS=1 _gitlab
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL: GitLab setup made no token in five attempts"* ]]; then _pass "token_of_a_failed_gitlab_setup_is_not_taken"; else _fail "token_of_a_failed_gitlab_setup_is_not_taken" "exit ${STATUS}: ${OUTPUT: -400}"; fi
FAKE_WEB_OUT=200 FAKE_WEB_STATUS=1 _gitlab
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL: GitLab answers http://gitlab:8181/users/sign_in with failed: 200"* ]]; then _pass "sign_in_page_of_a_failed_call_is_not_taken_as_200"; else _fail "sign_in_page_of_a_failed_call_is_not_taken_as_200" "exit ${STATUS}: ${OUTPUT: -400}"; fi
FAKE_LOGS_OUT="a line of a proxy" _gitlab
if [[ ${STATUS} -eq 0 && "${OUTPUT}" != *"FAIL"* ]] && grep -q -E '^compose .* exec -T webservice /srv/gitlab/bin/rails runner -e production /srv/gitlab-e2e/gitlab-setup.rb' "${FAKE_DOCKER_LOG}" && grep -q -E '^compose .* run --rm .* runner pytest .* test_gitlab.py' "${FAKE_DOCKER_LOG}"; then _pass "completed_migrations_and_successful_setup_go_on_to_the_tests"; else _fail "completed_migrations_and_successful_setup_go_on_to_the_tests" "exit ${STATUS}: ${OUTPUT: -400}; $(cat "${FAKE_DOCKER_LOG}")"; fi
# the logs of the proxies are read before the search for tokens counts
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(FAKE_PS=empty FAKE_LOGS_OUT='GET /github.com/owner/headers.git/info/refs' FAKE_LOGS_STATUS=1 bash "${ROOT}/tests/run-e2e.sh" 2>&1)
STATUS=$?
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL: the logs of the proxies could not be read"* ]]; then _pass "unreadable_proxy_logs_fail_the_token_search"; else _fail "unreadable_proxy_logs_fail_the_token_search" "exit ${STATUS}: ${OUTPUT: -400}"; fi

# run-all: a missing value of --from or --to ends with the usage status 2 and loops no more
for argument in "--from" "--to" "--from docs --to" "--from ''"; do
    OUTPUT=$(eval timeout 10 bash "${ROOT}/tests/run-all.sh" ${argument} 2>&1)
    STATUS=$?
    if [[ ${STATUS} -eq 2 && "${OUTPUT}" == *"needs a group"* ]]; then _pass "run_all_${argument//[^a-z]/_}_without_a_value_ends_with_status_2"; else _fail "run_all_${argument//[^a-z]/_}_without_a_value_ends_with_status_2" "exit ${STATUS}: ${OUTPUT}"; fi
done
OUTPUT=$(timeout 10 bash "${ROOT}/tests/run-all.sh" --list 2>&1)
STATUS=$?
if [[ ${STATUS} -eq 0 && "$(wc -l <<< "${OUTPUT}")" -eq 10 && "${OUTPUT}" == *"audit"* && "${OUTPUT}" == *"ownership"* && "${OUTPUT}" == *"unprivileged"* && "${OUTPUT}" == *"e2e:gitlab"* ]]; then _pass "run_all_lists_its_ten_groups"; else _fail "run_all_lists_its_ten_groups" "exit ${STATUS}: ${OUTPUT}"; fi
OUTPUT=$(timeout 10 bash "${ROOT}/tests/run-all.sh" --from audit --to docs 2>&1)
STATUS=$?
if [[ ${STATUS} -eq 2 && "${OUTPUT}" == *"comes after"* ]]; then _pass "run_all_refuses_a_range_that_runs_backwards"; else _fail "run_all_refuses_a_range_that_runs_backwards" "exit ${STATUS}: ${OUTPUT}"; fi

echo ""
echo "==> Ownership contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
