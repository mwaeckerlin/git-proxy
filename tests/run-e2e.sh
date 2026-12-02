#!/usr/bin/env bash
# Runs the e2e suite on a fresh stack (tests/e2e/docker-compose.yml):
#   bash tests/run-e2e.sh          real Gitea over https and the GitHub simulator
#   bash tests/run-e2e.sh gitlab   real GitLab CE of the Cloud Native GitLab images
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
# the waits for GitLab: the attempts and the pauses between them, with the values the real GitLab needs
WEB_ATTEMPTS="${GITLAB_WEB_ATTEMPTS:-60}"
POLL_PAUSE="${GITLAB_POLL_PAUSE:-5}"
SETUP_PAUSE="${GITLAB_SETUP_PAUSE:-30}"
for argument in "$@"; do
    case "${argument}" in
        gitlab) PROFILE=gitlab ;;
        --keep) KEEP=1 ;;
        *) echo "usage: tests/run-e2e.sh [gitlab] [--keep]" >&2; exit 2 ;;
    esac
done
# the stack of this checkout: its compose project, its image tags and its lock
# belong to the checkout; the stack of another checkout, and a project of
# anybody else, are never touched by the cleanup below. GitLab runs in a stack
# of its own, with a lock of its own, so both parts can run at the same time.
source tests/stack.sh
if [[ "${PROFILE}" == gitlab ]]; then
    stack_use git-proxy-e2e-gitlab
    COMPOSE=(docker compose -f tests/e2e/docker-compose.yml --profile gitlab)
    export E2E_TAG="${E2E_OWNER}-gitlab"
else
    stack_use git-proxy-e2e
    COMPOSE=(docker compose -f tests/e2e/docker-compose.yml)
    export E2E_TAG="${E2E_OWNER}"
fi
# the image under test, built by this run from this checkout under its own tag
export E2E_IMAGE="git-proxy-test:${E2E_TAG}"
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
# stack of an earlier run of this checkout included, then the images this run
# built under the tags of its stack; a stack with a resource of another owner
# stays, and a removal that fails fails the run
IMAGES=("${E2E_IMAGE}" "git-proxy-e2e-runner:${E2E_TAG}" "git-proxy-e2e-certs:${E2E_TAG}"
    "git-proxy-e2e-github:${E2E_TAG}" "git-proxy-e2e-prefix:${E2E_TAG}")
# the components of GitLab, in the order they start; Workhorse is the last
GITLAB_SERVICES=(gitlab-secrets postgres redis gitaly migrations webservice workhorse)
if [[ "${PROFILE}" == gitlab ]]; then
    IMAGES+=("git-proxy-e2e-gitlab-secrets:${E2E_TAG}" "git-proxy-e2e-gitaly:${E2E_TAG}"
        "git-proxy-e2e-gitlab-rails:${E2E_TAG}" "git-proxy-e2e-gitlab-workhorse:${E2E_TAG}")
fi
cleanup() {
    stack_down && stack_image_rm "${IMAGES[@]}"
}
stack_down || exit 1
if [[ -z "${KEEP}" ]]; then
    STACK_CLEANUP=cleanup
    trap stack_finish EXIT
fi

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
    # the state of every GitLab component and the end of its log, after a failure
    gitlab_state() {
        "${COMPOSE[@]}" ps -a "${GITLAB_SERVICES[@]}" 2>&1
        "${COMPOSE[@]}" logs --tail "$1" "${GITLAB_SERVICES[@]}" 2>&1
    }
    # Workhorse is healthy once Rails answers its readiness check, which needs the
    # migrations ended with 0, and Gitaly, PostgreSQL and Redis are healthy
    echo "==> Starting the components of GitLab CE, which takes several minutes..."
    if ! "${COMPOSE[@]}" up -d --wait --wait-timeout 1500 workhorse; then
        echo "FAIL: the components of GitLab did not become healthy"
        gitlab_state 80
        exit 1
    fi
    # the migrations ended with 0; a state that cannot be read is no success
    if ! MIGRATED=$("${COMPOSE[@]}" ps -a --format '{{.State}} {{.ExitCode}}' migrations 2>&1); then
        echo "FAIL: the state of the migrations of GitLab could not be read: ${MIGRATED}"
        gitlab_state 80
        exit 1
    fi
    if [[ "${MIGRATED}" != "exited 0" ]]; then
        echo "FAIL: the migrations of GitLab did not end with 0: ${MIGRATED}"
        gitlab_state 80
        exit 1
    fi
    echo "==> The migrations of GitLab ended with 0, and its components are healthy"
    # the status code of the sign-in page; the answer of a call that failed is no status code
    gitlab_web() {
        local code
        if ! code=$("${COMPOSE[@]}" exec -T workhorse curl -s -o /dev/null -m 10 -w '%{http_code}' http://gitlab:8181/users/sign_in 2>&1); then
            echo "failed: ${code}"
            return 1
        fi
        echo "${code}"
    }
    # `rails runner` boots Rails anew and fails while Gitaly or the database
    # do not answer yet, which sends no event: up to five attempts, 30s apart
    GIT_PROXY_E2E_GITLAB_TOKEN=""
    for attempt in 1 2 3 4 5; do
        if SETUP=$("${COMPOSE[@]}" exec -T webservice /srv/gitlab/bin/rails runner -e production /srv/gitlab-e2e/gitlab-setup.rb 2>&1); then
            GIT_PROXY_E2E_GITLAB_TOKEN=$(grep -oE '^TOKEN=[^[:space:]]+' <<< "${SETUP}" | cut -d= -f2-)
        else
            GIT_PROXY_E2E_GITLAB_TOKEN=""
        fi
        [[ -n "${GIT_PROXY_E2E_GITLAB_TOKEN}" ]] && break
        echo "==> GitLab setup, attempt ${attempt}, made no token:"
        grep -v -E '^[[:space:]]+from /usr/local/lib/ruby/' <<< "${SETUP}"
        [[ ${attempt} -lt 5 ]] && sleep "${SETUP_PAUSE}"
    done
    if [[ -z "${GIT_PROXY_E2E_GITLAB_TOKEN}" ]]; then
        echo "FAIL: GitLab setup made no token in five attempts"
        gitlab_state 40
        exit 1
    fi
    # Workhorse, asked under the name the proxy uses, passes the sign-in page of Rails on; at most 300s
    WEB=""
    for _ in $(seq 1 "${WEB_ATTEMPTS}"); do
        WEB=$(gitlab_web)
        # Rails answers the sign-in page with 200, or with a redirect to a page of its own while its initial setup is open
        [[ "${WEB}" == "200" || "${WEB}" == "302" ]] && break
        sleep "${POLL_PAUSE}"
    done
    if [[ "${WEB}" != "200" && "${WEB}" != "302" ]]; then
        echo "FAIL: GitLab answers http://gitlab:8181/users/sign_in with ${WEB} after $((WEB_ATTEMPTS * POLL_PAUSE))s"
        gitlab_state 80
        exit 1
    fi
    "${COMPOSE[@]}" up -d proxy-gitlab || exit 1
    run_tests runner proxy-gitlab:8080 test_gitlab.py
    if [[ ${EXIT} -ne 0 ]]; then
        echo "==> State of GitLab after the failure..."
        gitlab_state 60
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
if ! LOGS=$("${COMPOSE[@]}" logs --no-color "${PROXIES[@]}" 2>&1); then
    echo "FAIL: the logs of the proxies could not be read: ${LOGS}"
    EXIT=1
    LOGS=""
fi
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
