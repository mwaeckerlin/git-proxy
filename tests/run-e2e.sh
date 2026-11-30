#!/usr/bin/env bash
# Runs the e2e suite on a fresh stack (tests/e2e/docker-compose.yml):
#   bash tests/run-e2e.sh          real Gitea over https and the GitHub simulator
#   bash tests/run-e2e.sh gitlab   real GitLab CE
# The tokens are made here and reach the containers as Docker secrets from the
# environment of this script, never on a command line. After the tests, the
# output of the runner and the operator and every log of the proxies are
# searched for each token and its Basic credentials: none may appear.
# A failed step does not stop the steps that do not depend on it.
set -uo pipefail
cd "$(dirname "$0")/.."

# gitlab runs in a compose project of its own, so both parts can run at the
# same time; --keep leaves the stack running at the end, for checks that
# follow on the same stack, and the next run without it removes it
PROFILE=""
KEEP=""
for argument in "$@"; do
    case "${argument}" in
        gitlab) PROFILE=gitlab ;;
        --keep) KEEP=1 ;;
        *) echo "usage: tests/run-e2e.sh [gitlab] [--keep]" >&2; exit 2 ;;
    esac
done
# the compose project of this checkout: the stack of another checkout, and a
# project of anybody else, are never touched by the cleanup below
PROJECT="git-proxy-e2e-$(printf '%s' "${PWD}" | sha256sum | cut -c1-8)"
COMPOSE=(docker compose -p "${PROJECT}" -f tests/e2e/docker-compose.yml)
if [[ "${PROFILE}" == gitlab ]]; then
    COMPOSE=(docker compose -p "${PROJECT}-gitlab" -f tests/e2e/docker-compose.yml --profile gitlab)
fi
EXIT=0

random_token() {
    printf '%s%s' "$1" "$(od -An -tx1 -N20 /dev/urandom | tr -d ' \n')"
}

export GIT_PROXY_E2E_GITHUB_TOKEN GIT_PROXY_E2E_WRONG_TOKEN GIT_PROXY_E2E_GITEA_TOKEN GIT_PROXY_E2E_GITLAB_TOKEN
GIT_PROXY_E2E_GITHUB_TOKEN="$(random_token ghs_)"
GIT_PROXY_E2E_WRONG_TOKEN="$(random_token wrong_)"
GIT_PROXY_E2E_GITEA_TOKEN="not-made-yet"
GIT_PROXY_E2E_GITLAB_TOKEN="not-made-yet"

# removes the containers, networks and volumes of this run's project, the
# stack of an earlier run of this checkout included; the images stay, they are
# tagged by name and the next build replaces them
cleanup() {
    "${COMPOSE[@]}" down -v --remove-orphans > /dev/null 2>&1 || true
}
[[ -n "${KEEP}" ]] || trap cleanup EXIT
cleanup

echo "==> Building test stack..."
"${COMPOSE[@]}" build --quiet || exit 1

OUTPUT=""
run_tests() {
    local service="$1" wait_for="$2" out rc
    shift 2
    out=$("${COMPOSE[@]}" run --rm -T -e "WAIT_FOR=${wait_for}" "${service}" pytest -v --tb=short -p no:cacheprovider "$@" 2>&1)
    rc=$?
    echo "${out}"
    OUTPUT+="${out}"$'\n'
    if [[ ${rc} -ne 0 ]]; then
        echo "FAIL: ${service} $* ended with ${rc}"
        EXIT=1
    fi
}

# waits, at most 30 seconds, for a line of service $1 that holds $2 and was
# written after the time $3
wait_for_log() {
    local service="$1" text="$2" since="$3"
    if grep -m1 -qF -- "${text}" < <(timeout 30 "${COMPOSE[@]}" logs -f --no-log-prefix --since "${since}" "${service}" 2>&1); then
        echo "==> ${service} logged «${text}»"
        return 0
    fi
    echo "FAIL: ${service} logged no «${text}» within 30 seconds"
    EXIT=1
    return 1
}

if [[ "${PROFILE}" == gitlab ]]; then
    echo "==> Starting GitLab CE, which takes several minutes..."
    if ! "${COMPOSE[@]}" up -d --wait --wait-timeout 1500 gitlab; then
        echo "FAIL: GitLab did not become healthy"
        "${COMPOSE[@]}" logs --tail 80 gitlab
        exit 1
    fi
    # GitLab reports healthy while its reconfigure still runs and restarts
    # its services; the end of the reconfigure is a line of its log. The log is
    # read into a variable first: `grep -q` in a pipe ends at the first match,
    # the writer then dies of SIGPIPE, and `pipefail` makes the whole pipe fail
    # although the line is there. Where the line never comes, as in the first
    # pipeline run on arm64, which waited 25 minutes while GitLab was serving,
    # the sign-in page answering 200 after 10 minutes ends the wait; the setup
    # below tries up to five times and the web server is awaited again.
    gitlab_reconfigured() {
        local log
        log=$("${COMPOSE[@]}" logs --no-log-prefix gitlab 2>&1)
        grep -q -E "gitlab Reconfigured!|Running handlers complete" <<< "${log}"
    }
    gitlab_web() {
        "${COMPOSE[@]}" exec -T gitlab curl -s -o /dev/null -m 10 -w '%{http_code}' http://gitlab/users/sign_in 2>&1
    }
    RECONFIGURED=""
    for attempt in $(seq 1 300); do
        if gitlab_reconfigured; then
            RECONFIGURED=1
            break
        fi
        if [[ ${attempt} -ge 120 && "$(gitlab_web)" == "200" ]]; then
            echo "==> The log of GitLab shows no end of the reconfigure after 10 minutes; GitLab answers the sign-in page with 200, the setup goes on"
            RECONFIGURED=1
            break
        fi
        sleep 5
    done
    if [[ -z "${RECONFIGURED}" ]]; then
        echo "FAIL: the reconfigure of GitLab did not end"
        "${COMPOSE[@]}" logs --tail 80 gitlab
        exit 1
    fi
    "${COMPOSE[@]}" cp tests/e2e/gitlab-setup.rb gitlab:/tmp/gitlab-setup.rb > /dev/null || exit 1
    # `gitlab-rails runner` stops while Rails still boots, and the boot sends
    # no event: up to five attempts, 30s apart
    GIT_PROXY_E2E_GITLAB_TOKEN=""
    for attempt in 1 2 3 4 5; do
        SETUP=$("${COMPOSE[@]}" exec -T gitlab gitlab-rails runner /tmp/gitlab-setup.rb 2>&1)
        GIT_PROXY_E2E_GITLAB_TOKEN=$(grep -oE '^TOKEN=[^[:space:]]+' <<< "${SETUP}" | cut -d= -f2-)
        [[ -n "${GIT_PROXY_E2E_GITLAB_TOKEN}" ]] && break
        echo "==> GitLab setup, attempt ${attempt}, made no token:"
        grep -v -E '^[[:space:]]+from /opt/gitlab/embedded/lib/ruby/' <<< "${SETUP}"
        [[ ${attempt} -lt 5 ]] && sleep 30
    done
    if [[ -z "${GIT_PROXY_E2E_GITLAB_TOKEN}" ]]; then
        echo "FAIL: GitLab setup made no token in five attempts"
        exit 1
    fi
    # the web server of GitLab, asked under the name the proxy uses, refuses
    # connections for a while after the setup; at most 300s
    WEB=""
    for _ in $(seq 1 60); do
        WEB=$("${COMPOSE[@]}" exec -T gitlab curl -s -o /dev/null -m 10 -w '%{http_code}' http://gitlab/users/sign_in 2>&1)
        [[ "${WEB}" == "200" ]] && break
        sleep 5
    done
    if [[ "${WEB}" != "200" ]]; then
        echo "FAIL: GitLab answers http://gitlab/users/sign_in with ${WEB} after 300s"
        "${COMPOSE[@]}" exec -T gitlab gitlab-ctl status 2>&1
        "${COMPOSE[@]}" logs --tail 80 gitlab
        exit 1
    fi
    "${COMPOSE[@]}" up -d proxy-gitlab || exit 1
    run_tests runner proxy-gitlab:8080 test_gitlab.py
    if [[ ${EXIT} -ne 0 ]]; then
        echo "==> State of GitLab after the failure..."
        "${COMPOSE[@]}" exec -T gitlab gitlab-ctl status 2>&1
        "${COMPOSE[@]}" logs --tail 60 gitlab
    fi
    PROXIES=(proxy-gitlab)
else
    echo "==> Starting Gitea, the reverse proxy in front of it and the GitHub simulator..."
    if ! "${COMPOSE[@]}" up -d --wait --wait-timeout 300 gitea prefix github; then
        echo "FAIL: Gitea, the reverse proxy or the GitHub simulator did not become healthy"
        "${COMPOSE[@]}" logs --tail 80 certs gitea prefix github
        exit 1
    fi
    GITEA=("${COMPOSE[@]}" exec -T gitea gitea --config /etc/gitea/app.ini admin user)
    "${GITEA[@]}" create --admin --username tester --email tester@example.org --random-password --must-change-password=false > /dev/null || exit 1
    GIT_PROXY_E2E_GITEA_TOKEN=$("${GITEA[@]}" generate-access-token --username tester --token-name git-proxy --scopes write:repository,write:user --raw) || exit 1
    "${COMPOSE[@]}" run --rm -T setup || exit 1
    PROXIES=(proxy proxy-wrong proxy-noca proxy-off proxy-limits proxy-rotating)
    "${COMPOSE[@]}" up -d "${PROXIES[@]}" || exit 1
    run_tests runner proxy:8080,proxy-wrong:8080,proxy-noca:8080,proxy-off:8080,proxy-limits:8080 \
        test_gitea.py test_github.py test_prefix.py test_refusals.py test_headers_and_request_forms.py test_isolation.py test_limits.py
    run_tests operator proxy-rotating:8080 \
        test_rotation.py::test_new_token_is_used_without_restart test_rotation.py::test_deleted_token_file_removes_the_host
    SINCE=$(date -u +%Y-%m-%dT%H:%M:%S.%NZ)
    run_tests operator proxy-rotating:8080 test_rotation.py::test_broken_token_file_step_1_write
    if wait_for_log proxy-rotating "the running configuration stays" "${SINCE}"; then
        run_tests operator proxy-rotating:8080 test_rotation.py::test_broken_token_file_step_2_configuration_stays
    fi
fi

echo "==> Searching what the sandbox received and the logs of the proxies for the tokens..."
LOGS=$("${COMPOSE[@]}" logs --no-color "${PROXIES[@]}" 2>&1)
if [[ -z "${OUTPUT}" || -z "${LOGS}" ]]; then
    echo "FAIL: nothing to search"
    EXIT=1
fi
for name in GIT_PROXY_E2E_GITEA_TOKEN GIT_PROXY_E2E_GITHUB_TOKEN GIT_PROXY_E2E_GITLAB_TOKEN GIT_PROXY_E2E_WRONG_TOKEN; do
    token="${!name}"
    [[ "${token}" == not-made-yet ]] && continue
    for user in git x-access-token oauth2; do
        for needle in "${token}" "$(printf '%s:%s' "${user}" "${token}" | base64 -w0)"; do
            if grep -qF -- "${needle}" <<< "${OUTPUT}${LOGS}"; then
                echo "FAIL: ${name} appears in what the sandbox received or in a log of a proxy"
                EXIT=1
            fi
        done
    done
done
echo "==> Token search done"

# the access log holds the path of a request and never its query: the request
# of test_query_reaches_the_server_and_marks_the_log_check carries marker=Q123
if [[ "${PROFILE}" != gitlab ]]; then
    if ! grep -qF -- 'GET /github.com/owner/headers.git/info/refs' <<< "${LOGS}"; then
        echo "FAIL: the log of the proxy holds no line for the path of the marked request"
        EXIT=1
    elif grep -qF -- 'Q123' <<< "${LOGS}"; then
        echo "FAIL: the query of a request, marker=Q123, appears in a log of a proxy"
        EXIT=1
    else
        echo "==> The logs hold the path of the marked request and not its query"
    fi
fi

if [[ ${EXIT} -ne 0 ]]; then
    echo "==> Logs on failure..."
    echo "${LOGS}" | tail -80
fi
exit ${EXIT}
