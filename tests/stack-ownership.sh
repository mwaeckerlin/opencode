#!/usr/bin/env bash
# Ownership contract of tests/stack.sh and the scripts that use it, with a fake
# `docker` first in PATH: a stack is changed only when its containers were
# listed and every one carries this checkout's owner label, only while the lock
# of the stack is free, and a failed removal at the start stops the run before
# it starts the stack; a failed removal at the end turns a green run red, and a
# red run keeps its status. The images under test and the helper images have
# tags of the stack and the checkout, every service carries the owner label and
# the label of the machine queue, and no helper runs as root. The fake docker
# records its calls and answers the OIDC run as its stack would; no stack is
# started. The rendered compose files come from the real `docker compose
# config`, which starts nothing.
#
# Usage: tests/stack-ownership.sh

set -uo pipefail
ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
OWNER="$(printf '%s' "${ROOT}" | sha256sum | cut -c1-8)"
E2E_FILE="${ROOT}/tests/e2e/docker-compose.yml"
OIDC_FILE="${ROOT}/tests/e2e-oidc/docker-compose.yml"
SWARM_FILE="${ROOT}/tests/swarm/docker-compose.yml"
RUNNERS=(run-e2e.sh run-oidc-e2e.sh run-swarm.sh)
declare -A STACK_OF=([run-e2e.sh]=opencode-e2e [run-oidc-e2e.sh]=opencode-e2e-oidc [run-swarm.sh]=opencode-swarm)
REAL_DOCKER="$(command -v docker)"
# far above the seconds a run with the fake docker takes, far below a hang
LIMIT=120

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
# FAKE_HANG=<words>: the first call whose arguments hold the words waits
# FAKE_HANG_SECONDS (8), the work during which a first signal arrives;
# FAKE_SLOW_CLEANUP=<dir>: the first removal of an image, a container or a stack
# after it takes FAKE_SLOW_SECONDS (10) and leaves the times it started and
# ended in <dir>, so a second signal meets it
if [[ -n "${FAKE_HANG:-}" && " $* " == *" ${FAKE_HANG} "* && ! -e "${FAKE_SLOW_CLEANUP}/hanging" ]]; then
    : > "${FAKE_SLOW_CLEANUP}/hanging"
    sleep "${FAKE_HANG_SECONDS:-8}"
    exit 0
fi
if [[ -n "${FAKE_SLOW_CLEANUP:-}" && -e "${FAKE_SLOW_CLEANUP}/hanging" && ! -e "${FAKE_SLOW_CLEANUP}/started" ]] \
    && [[ "$1 $2" == "image rm" || "$1 $2" == "rm -fv" || ( "$1" == compose && " $* " == *" down "* ) ]]; then
    date +%s%N > "${FAKE_SLOW_CLEANUP}/started"
    sleep "${FAKE_SLOW_SECONDS:-10}"
    date +%s%N > "${FAKE_SLOW_CLEANUP}/ended"
fi
# compose refuses a file whose required variable ${VAR:?message} is unset or empty
if [[ "$1" == compose ]]; then
    previous=""
    for argument in "$@"; do
        if [[ "${previous}" == -f && -f "${argument}" ]]; then
            for required in $(grep -o -E '\$\{[A-Za-z_0-9]+:\?' "${argument}"); do
                required="${required#\$\{}"
                required="${required%:\?}"
                if [[ -z "${!required:-}" ]]; then
                    echo "required variable ${required} is missing a value" >&2
                    exit 1
                fi
            done
        fi
        previous="${argument}"
    done
fi
# compose commands that fail where a case names their verb
if [[ "$1" == compose ]]; then
    for verb in ${FAKE_COMPOSE_FAILS:-}; do
        if [[ " $* " == *" ${verb} "* ]]; then
            echo "Error response from daemon: ${verb} failed"
            exit 1
        fi
    done
fi
# the delegating agent without the password: opencode run refused by the server,
# an exec that failed without any answer, or a server that took the task
if [[ "$1" == compose && " $* " == *" exec -T delegating-agent "* && " $* " != *"OPENCODE_SERVER_PASSWORD"* ]]; then
    case "${FAKE_DELEGATION:-refused}:$*" in
        refused:*opencode\ run*) echo "Error: Unexpected error, the server refused the request"; exit 1 ;;
        refused:*curl*) echo 401; exit 0 ;;
        failed:*) echo "Error response from daemon: container is not running" >&2; exit 1 ;;
        took:*opencode\ run*) echo "> build · test-model"; exit 0 ;;
        took:*curl*) echo 200; exit 0 ;;
    esac
    exit 0
fi
# the containers of one check run of tests/images.sh
if [[ "$1" == ps && " $* " == *"label=opencode.check-run="* ]]; then
    case "${FAKE_CHECK_LEFTOVER:-}" in
        fail) exit 1 ;;
        one) printf '%064d\n' 4 ;;
    esac
    exit 0
fi
if [[ "$1" == rm ]]; then
    [[ "${FAKE_CONTAINER_RM:-}" == fail ]] && exit 1
    exit 0
fi
# the volumes and networks of the stack, as listed by project label or by name;
# FAKE_VIA=label or name answers only that query, the other one lists nothing;
# substring is a volume or network of another owner that the name filter finds
# because docker matches it anywhere in a name
if [[ "$1 $2" == "volume ls" || "$1 $2" == "network ls" ]]; then
    if [[ "$1" == volume ]]; then mode="${FAKE_VOLUMES:-}" name="${COMPOSE_PROJECT_NAME:-x}_docker"; else mode="${FAKE_NETWORKS:-}" name="${COMPOSE_PROJECT_NAME:-x}_default"; fi
    if [[ " $* " == *" label=com.docker.compose.project="* ]]; then query=label; else query=name; fi
    [[ -n "${FAKE_VIA:-}" && "${FAKE_VIA}" != "${query}" ]] && exit 0
    case "${mode}" in
        fail) exit 1 ;;
        own) echo "${name} ${FAKE_OWNER}" ;;
        foreign) echo "${name} ffffffff" ;;
        unlabelled) echo "${name} " ;;
        mixed) echo "${name} ${FAKE_OWNER}"; echo "${name}2 " ;;
        substring) [[ "${query}" == name ]] && echo "backup_${name} ffffffff" ;;
    esac
    exit 0
fi
# tests/run-e2e.sh: the container of opencode-subscription the browser talked to
if [[ "$1" == ps && " $* " == *" label=com.docker.compose.service=opencode-subscription "* ]]; then
    case "${FAKE_APP:-one}" in
        fail) exit 1 ;;
        one) printf '%064d\n' 2 ;;
    esac
    exit 0
fi
if [[ "$1" == ps ]]; then
    case "${FAKE_PS:-own}" in
        fail) exit 1 ;;
        own) echo "a1 ${FAKE_OWNER}" ;;
        foreign) echo "a1 ffffffff" ;;
        unlabelled) echo "a1 " ;;
        mixed) echo "a1 ${FAKE_OWNER}"; echo "a2 ${FAKE_OWNER}"; echo "a3 " ;;
    esac
    exit 0
fi
if [[ "$1" == build || ( "$1" == compose && " $* " == *" build "* ) ]]; then
    [[ "${FAKE_BUILD:-}" == fail ]] && exit 1
    # docker build reads the Dockerfile of --file relative to the directory it runs in
    if [[ "$1" == build ]]; then
        previous=""
        for argument in "$@"; do
            if [[ "${previous}" == --file && ! -f "${argument}" ]]; then
                echo "ERROR: failed to read dockerfile: open ${argument}: no such file or directory" >&2
                exit 1
            fi
            previous="${argument}"
        done
        [[ "${FAKE_BUILD:-}" == hang ]] && sleep 60
    fi
    # slow: a build of compose that takes longer than the job budget leaves
    [[ "${FAKE_BUILD:-}" == slow ]] && exec sleep 30
    exit 0
fi
if [[ "$1" == compose && " $* " == *" down "* ]]; then
    case "${FAKE_DOWN:-}" in
        fail) exit 1 ;;
        second) [[ $(grep -c ' down ' "${FAKE_DOCKER_LOG}") -ge 2 ]] && exit 1 ;;
    esac
    exit 0
fi
# late: only once the stack was started, at the removal of the end
started() { grep -q -E '^compose .* up ' "${FAKE_DOCKER_LOG}"; }
if [[ "$1 $2" == "image rm" ]]; then
    [[ "${FAKE_RM:-}" == fail ]] && exit 1
    [[ "${FAKE_RM:-}" == late ]] && started && exit 1
    exit 0
fi
if [[ "$1 $2" == "image ls" ]]; then
    case "${FAKE_LS:-}" in
        fail) exit 1 ;;
        late) started && exit 1 ;;
        absent) ;;
        *) echo "0123456789ab" ;;
    esac
    exit 0
fi
# docker run ends with the status the case sets, as docker reports it for the
# program, or still runs when the case interrupts the contract
if [[ "$1" == run ]]; then
    [[ "${FAKE_RUN_STATUS:-}" == hang ]] && { sleep 60; exit 0; }
    exit "${FAKE_RUN_STATUS:-127}"
fi
# tests/run-e2e.sh: the image of the container of opencode-subscription
if [[ "$1" == inspect && " $* " == *" --format {{.Image}} "* ]]; then
    case "${FAKE_INSPECT:-}" in
        fail) echo "Error: No such object" >&2; exit 1 ;;
        short) echo "sha256:abc"; exit 0 ;;
    esac
    echo "sha256:$(printf '%064d' 3)"
    exit 0
fi
# FAKE_HEALTH=starting: a container that does not get healthy
if [[ "$1" == inspect ]]; then
    echo "${FAKE_HEALTH:-healthy}"
    exit 0
fi
# tests/run-e2e.sh: the picture of the alert session out of the browser container
if [[ "$1" == cp ]]; then
    [[ "${FAKE_CP:-}" == fail ]] && exit 1
    echo "picture of ${2%%:*}" > "${@: -1}"
    exit 0
fi
# the daemon of the Swarm stack as tests/run-swarm.sh sees it
if [[ "$1" == compose && " $* " == *" exec -T dind docker "* ]]; then
    if [[ " $* " == *" ps "*"{{.Status}}"* ]]; then
        echo "Up 2 minutes (healthy)"
    elif [[ " $* " == *" ps "* ]]; then
        echo "c0ffee"
    elif [[ " $* " == *" run "* ]]; then
        echo '{"version":"2.5.1"}'
    fi
    exit 0
fi
# the OIDC stack as tests/run-oidc-e2e.sh sees it
if [[ "$1" == compose && " $* " == *" ps -q "* ]]; then
    printf '%064d\n' 0
elif [[ "$1" == compose && " $* " == *" logs "* ]]; then
    # every line a wait of the runners looks for, so no wait runs out its bound
    echo "opencode: alerts on /alert go to the session s1 «Alerts»"
    echo "opencode: alerts on /alert go to the session s1 «Alerts»"
    echo "opencode: alerts on /opencode/alert go to the session s1 «Alerts»"
    echo "opencode: alerts on port 4097/alert go to the session s1 «Alerts»"
    echo "opencode: waiting for OPENCODE_LISTEN_HOST late-peer for at most 300 seconds (OPENCODE_LISTEN_TIMEOUT)"
    echo "Error redeeming code during OAuth2 callback: email not verified: email in id_token (developer@e2e.example) isn't verified"
elif [[ "$1" == compose && " $* " == *" exec -T alert-sender curl "* && "$*" == *"/api/health"* ]]; then
    printf '{"database": "ok"}\n200\n'
elif [[ "$1" == compose && " $* " == *" exec -T client curl "* ]]; then
    if [[ "$*" == *"%{redirect_url}"* ]]; then
        [[ "${FAKE_OIDC:-}" == red ]] && echo "200 " && exit 0
        # never: a front end whose sign-in never gets ready
        [[ "${FAKE_OIDC:-}" == never ]] && echo "502 " && exit 0
        # what the oauth2-proxy and the outpost send, in one address
        echo "302 http://authentik:9000/application/o/authorize/?client_id=opencode&response_type=code&code_challenge_method=S256&redirect_uri=http%3A%2F%2Ftraefik.example.com%3A8080%2Foutpost.goauthentik.io%2Fcallback"
    elif [[ " $* " == *" -D - "* ]]; then
        printf 'HTTP/1.1 401 Unauthorized\nWWW-Authenticate: Bearer realm="opencode-alerts"\n'
    elif [[ "$*" == *"Authorization: Bearer "* ]]; then
        printf '{"session":"s1"}\n200\n'
    else
        echo 302
    fi
elif [[ "$1" == exec && " $* " == *" -X POST "* && " $* " == *"localhost:4096/api/session "* ]]; then
    echo '{"data":{"id":"s2"}}'
elif [[ "$1" == exec && "$*" == *"localhost:4096/api/session?"* ]]; then
    echo '{"data":[{"id":"s1","title":"Alerts","parentID":null,"time":{"updated":1}}],"cursor":{}}'
elif [[ "$1" == exec ]]; then
    # every session carries this text in its inbox, and a run that ended;
    # FAKE_SESSION_TEXT replaces the text
    text="${FAKE_SESSION_TEXT:-alertname = T2 Sign in again: http://proxy:8080/litellm/mysubs - firing: SubscriptionModelFailing-e2e: mysubs/test-model fails its requests GrafanaSubscriptionCheck-e2e The subscription model mysubs/test-model failed: }"
    if [[ "$*" == *"/inbox"* ]]; then
        echo "{\"data\":[{\"type\":\"user\",\"payload\":{\"text\":\"${text}\"}}]}"
    else
        echo '{"data":[{"type":"user","text":"Say hello"},{"type":"idle","outcome":"succeeded"}],"cursor":{}}'
    fi
fi
exit 0
FAKE
chmod +x "${WORK}/bin/docker"
export PATH="${WORK}/bin:${PATH}"
export FAKE_DOCKER_LOG="${WORK}/docker.log"
export FAKE_OWNER="${OWNER}"
export E2E_LOCK_DIR="${WORK}/locks"
# E2E_IMAGE of the range of the pipeline that runs this group as well
unset E2E_IMAGE
unset OPENCODE_E2E_JOB_SECONDS OPENCODE_TEST_DEADLINE FAKE_HEALTH FAKE_PS FAKE_DOWN FAKE_BUILD FAKE_RM FAKE_LS FAKE_RUN_STATUS FAKE_OIDC FAKE_CHECK_LEFTOVER FAKE_CONTAINER_RM FAKE_VOLUMES FAKE_NETWORKS FAKE_COMPOSE_FAILS FAKE_DELEGATION FAKE_VIA FAKE_SESSION_TEXT FAKE_CP FAKE_APP FAKE_INSPECT
# the picture of the alert session that a green browser suite of tests/run-e2e.sh copies out
export SCREENSHOT_DIR="${WORK}/screenshots"
# the newest release of Authentik, as the GitHub API names it, for
# tests/run-oidc-e2e.sh
echo '{"tag_name": "version/2099.1.0"}' > "${WORK}/authentik-release.json"
export AUTHENTIK_RELEASES_URL="file://${WORK}/authentik-release.json"

# a command of the fake log that changes a stack
_changed() { grep -q -E '^compose .* (down|up|run|build|create|rm|kill|start|restart|exec)( |$)' "${FAKE_DOCKER_LOG}"; }
# a command of the fake log that starts a stack
_started() { grep -q -E '^compose .* (up|run|build|create|start|exec)( |$)' "${FAKE_DOCKER_LOG}"; }
_downs() { grep -c -E '^compose .* down ' "${FAKE_DOCKER_LOG}"; }
_log() { tail -n 30 "${FAKE_DOCKER_LOG}"; }

# _runner <runner> [argument...]: runs a runner of tests/ with the FAKE_*
# settings of the caller; sets STATUS and OUTPUT
_runner() {
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(timeout "${LIMIT}" bash "${ROOT}/tests/$1" "${@:2}" 2>&1)
    STATUS=$?
}

echo "==> Ownership contract: tests/stack.sh"

# the helper itself: the own stack is removed under the project of the checkout
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); stack_down' _ "${ROOT}" opencode-e2e 2>&1)
if [[ $? -eq 0 ]] && grep -q "^compose -f x.yml down --volumes --remove-orphans \[project=opencode-e2e-${OWNER}\]" "${FAKE_DOCKER_LOG}"; then
    _pass "own_stack_is_removed_under_the_project_of_the_checkout"
else
    _fail "own_stack_is_removed_under_the_project_of_the_checkout" "${OUTPUT}; $(_log)"
fi

# once the job budget is spent, a docker call of a runner ends with 124 and does
# not run, while a call of a removal still runs
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(bash -c 'source "$1/tests/stack.sh"; JOB_SECONDS=1; JOB_UNTIL=1; SECONDS=5; docker ps --quiet; echo "spent $?"; REMOVAL_UNTIL=20; docker image ls --quiet; echo "removal $?"' _ "${ROOT}" 2>&1)
if [[ "${OUTPUT}" == *"spent 124"* && "${OUTPUT}" == *"removal 0"* && "${OUTPUT}" == *"OPENCODE_E2E_JOB_SECONDS=1 is spent"* ]] \
    && ! grep -q '^ps ' "${FAKE_DOCKER_LOG}" && grep -q '^image ls ' "${FAKE_DOCKER_LOG}"; then
    _pass "docker_call_after_the_job_budget_does_not_run_and_the_removal_does"
else
    _fail "docker_call_after_the_job_budget_does_not_run_and_the_removal_does" "${OUTPUT}; $(_log)"
fi
# OPENCODE_TEST_DEADLINE bounds the docker calls of a runner without a job
# budget, such as the image contracts: past it a call ends with 124 and does not
# run; a value that is no time stops the runner with 2
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(OPENCODE_TEST_DEADLINE=$(($(date +%s) - 5)) bash -c 'source "$1/tests/stack.sh"; docker ps --quiet; echo "spent $?"' _ "${ROOT}" 2>&1)
if [[ "${OUTPUT}" == *"spent 124"* && "${OUTPUT}" == *"the job budget OPENCODE_TEST_DEADLINE="*" is spent"* ]] && ! grep -q '^ps ' "${FAKE_DOCKER_LOG}"; then
    _pass "docker_call_after_the_test_deadline_does_not_run"
else
    _fail "docker_call_after_the_test_deadline_does_not_run" "${OUTPUT}; $(_log)"
fi
OUTPUT=$(OPENCODE_TEST_DEADLINE=yesterday bash -c 'source "$1/tests/stack.sh"; docker ps --quiet' _ "${ROOT}" 2>&1)
STATUS=$?
if [[ ${STATUS} -eq 2 && "${OUTPUT}" == *"OPENCODE_TEST_DEADLINE «yesterday» is no time in seconds since 1970"* ]] && ! grep -q '^ps ' "${FAKE_DOCKER_LOG}"; then
    _pass "test_deadline_that_is_no_time_starts_nothing"
else
    _fail "test_deadline_that_is_no_time_starts_nothing" "exit ${STATUS}: ${OUTPUT}; $(_log)"
fi
# before OPENCODE_TEST_DEADLINE a call runs, under timeout: the fake hangs 10 s,
# the deadline is 5 s away, so a late start on a loaded machine still leaves
# time for the call, and timeout ends the call with 124
: > "${FAKE_DOCKER_LOG}"
mkdir -p "${WORK}/deadline"
OUTPUT=$(FAKE_HANG=ps FAKE_HANG_SECONDS=10 FAKE_SLOW_CLEANUP="${WORK}/deadline" OPENCODE_TEST_DEADLINE=$(($(date +%s) + 5)) \
    bash -c 'source "$1/tests/stack.sh"; docker ps --quiet; echo "ended $?"' _ "${ROOT}" 2>&1)
if [[ "${OUTPUT}" == *"ended 124"* ]] && grep -q '^ps --quiet ' "${FAKE_DOCKER_LOG}"; then
    _pass "docker_call_before_the_test_deadline_runs_and_ends_at_it"
else
    _fail "docker_call_before_the_test_deadline_runs_and_ends_at_it" "${OUTPUT}; $(_log)"
fi
# a call of a removal whose time is over does not run, and neither does one
# after the end of the removals of OPENCODE_TEST_DEADLINE, which every runner of
# the range shares, although its own removal started just now
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(bash -c 'source "$1/tests/stack.sh"; SECONDS=5; REMOVAL_UNTIL=5; docker image ls --quiet; echo "over $?"' _ "${ROOT}" 2>&1)
if [[ "${OUTPUT}" == *"over 124"* && "${OUTPUT}" == *"the removal time is over, so the call docker image ls --quiet does not run"* ]] \
    && ! grep -q '^image ls ' "${FAKE_DOCKER_LOG}"; then
    _pass "docker_call_after_the_removal_time_does_not_run"
else
    _fail "docker_call_after_the_removal_time_does_not_run" "${OUTPUT}; $(_log)"
fi
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(OPENCODE_E2E_REMOVAL_SECONDS=60 OPENCODE_TEST_DEADLINE=$(($(date +%s) - 65)) \
    bash -c 'source "$1/tests/stack.sh"; REMOVAL_UNTIL=$((SECONDS + 60)); docker image ls --quiet; echo "over $?"' _ "${ROOT}" 2>&1)
if [[ "${OUTPUT}" == *"over 124"* && "${OUTPUT}" == *"the removal time is over"* ]] && ! grep -q '^image ls ' "${FAKE_DOCKER_LOG}"; then
    _pass "removal_after_the_end_of_the_removals_of_the_test_deadline_does_not_run"
else
    _fail "removal_after_the_end_of_the_removals_of_the_test_deadline_does_not_run" "${OUTPUT}; $(_log)"
fi

# every runner keeps a stack it cannot list, or one with a container of another owner or of none
for runner in "${RUNNERS[@]}"; do
    for listing in fail foreign unlabelled mixed; do
        FAKE_PS="${listing}" _runner "${runner}"
        if [[ ${STATUS} -ne 0 ]] && ! _changed && [[ "${OUTPUT}" == *"could not be listed"* || "${OUTPUT}" == *"another owner"* ]]; then
            _pass "${runner%.sh}_keeps_the_stack_on_a_${listing}_listing"
        else
            _fail "${runner%.sh}_keeps_the_stack_on_a_${listing}_listing" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
        fi
    done
done
# a stack that --reuse would start from is listed first as well
FAKE_PS=foreign _runner run-e2e.sh --reuse
if [[ ${STATUS} -ne 0 ]] && ! _changed && [[ "${OUTPUT}" == *"another owner"* ]]; then
    _pass "run-e2e_reuse_keeps_a_stack_with_a_foreign_container"
else
    _fail "run-e2e_reuse_keeps_a_stack_with_a_foreign_container" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi

# a removal that fails at the start stops the run before it starts the stack
for runner in "${RUNNERS[@]}"; do
    FAKE_DOWN=fail _runner "${runner}"
    if [[ ${STATUS} -ne 0 && $(_downs) -eq 1 && "${OUTPUT}" == *"nothing starts"* ]] && ! _started; then
        _pass "${runner%.sh}_does_not_start_after_a_failed_removal"
    else
        _fail "${runner%.sh}_does_not_start_after_a_failed_removal" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
    fi
done

# an image an earlier run left and that cannot be removed stops the run as well
FAKE_RM=fail _runner run-oidc-e2e.sh
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"nothing starts"* ]] && grep -q '^image rm ' "${FAKE_DOCKER_LOG}" && ! _started; then
    _pass "run-oidc-e2e_does_not_start_when_a_leftover_image_cannot_be_removed"
else
    _fail "run-oidc-e2e_does_not_start_when_a_leftover_image_cannot_be_removed" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi

# the OIDC run, green with the fake stack: it builds the images under the tags
# of the stack, removes the stack at the start and at the end, and the images
# of the stack after it
SANDBOX_TAG="opencode-e2e-oidc:sandbox-${OWNER}"
GATEWAY_TAG="opencode-e2e-oidc:gateway-${OWNER}"
_runner run-oidc-e2e.sh
if [[ ${STATUS} -eq 0 && $(_downs) -eq 2 && "${OUTPUT}" == *"Authentik 2099.1.0"* ]] \
    && grep -q -E "^compose -f docker-compose.yml build opencode-gateway opencode-root authentik traefik browser \[project=opencode-e2e-oidc-${OWNER}\]" "${FAKE_DOCKER_LOG}" \
    && grep -q -F "image ls --quiet --filter reference=${SANDBOX_TAG} " "${FAKE_DOCKER_LOG}" \
    && grep -q -F "image rm ${SANDBOX_TAG} " "${FAKE_DOCKER_LOG}" && grep -q -F "image rm ${GATEWAY_TAG} " "${FAKE_DOCKER_LOG}" \
    && grep -q -F "image rm opencode-e2e-oidc:authentik-${OWNER} " "${FAKE_DOCKER_LOG}" && grep -q -F "image rm opencode-e2e-oidc:proxy-${OWNER} " "${FAKE_DOCKER_LOG}" \
    && grep -q -F "image rm opencode-e2e-oidc:browser-${OWNER} " "${FAKE_DOCKER_LOG}"; then
    _pass "run-oidc-e2e_green_run_removes_its_stack_and_its_images"
else
    _fail "run-oidc-e2e_green_run_removes_its_stack_and_its_images" "exit ${STATUS}: $(tail -c 500 <<< "${OUTPUT}"); $(_log)"
fi

# without the newest release of Authentik the OIDC run stops before it touches
# a stack, and names the address it read
AUTHENTIK_RELEASES_URL="file://${WORK}/no-such-release.json" _runner run-oidc-e2e.sh
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"newest release of Authentik at file://${WORK}/no-such-release.json"* && ! -s "${FAKE_DOCKER_LOG}" ]]; then
    _pass "run-oidc-e2e_stops_without_the_newest_release_of_Authentik"
else
    _fail "run-oidc-e2e_stops_without_the_newest_release_of_Authentik" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi
# an address of the release that is neither https nor a file stops the run
# before any request, so GITHUB_TOKEN never travels without TLS
AUTHENTIK_RELEASES_URL="http://127.0.0.1:9/releases/latest" GITHUB_TOKEN=probe _runner run-oidc-e2e.sh
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"AUTHENTIK_RELEASES_URL http://127.0.0.1:9/releases/latest is no https address and no file"* && ! -s "${FAKE_DOCKER_LOG}" ]]; then
    _pass "run-oidc-e2e_refuses_a_release_address_without_https"
else
    _fail "run-oidc-e2e_refuses_a_release_address_without_https" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi

# the job budget of OPENCODE_E2E_JOB_SECONDS counts from the start of a runner:
# with five seconds left for the waits, which a slow fake docker call on a
# loaded machine does not use up before the start of the stack, front ends that
# never send a browser to Authentik fail the run within seconds and name the
# readiness check, and a stack that does not get healthy fails the E2E run the
# same way; a budget no longer than the reserve of the runner stops it before
# it calls docker
for runner in run-oidc-e2e.sh:300:FAKE_OIDC=never:sign_in_ready_within_the_job_budget \
        run-e2e.sh:300:FAKE_HEALTH=starting:hindsight_healthy; do
    IFS=: read -r script reserve setting check <<< "${runner}"
    name="${script%.sh}"
    : > "${FAKE_DOCKER_LOG}"
    BEGIN=${SECONDS}
    OUTPUT=$(env OPENCODE_E2E_JOB_SECONDS=$((reserve + 5)) "${setting}" timeout "${LIMIT}" bash "${ROOT}/tests/${script}" 2>&1)
    STATUS=$?
    TOOK=$((SECONDS - BEGIN))
    if [[ ${STATUS} -eq 1 && ${TOOK} -lt 30 && "${OUTPUT}" == *"FAIL  ${check}: "* ]] && grep -q -E '^compose .* up -d ' "${FAKE_DOCKER_LOG}"; then
        _pass "${name}_ends_within_its_job_budget_and_names_${check}"
    else
        _fail "${name}_ends_within_its_job_budget_and_names_${check}" "exit ${STATUS} after ${TOOK}s: $(tail -c 400 <<< "${OUTPUT}")"
    fi
    OPENCODE_E2E_JOB_SECONDS="${reserve}" _runner "${script}"
    if [[ ${STATUS} -eq 2 && "${OUTPUT}" == *"OPENCODE_E2E_JOB_SECONDS «${reserve}» is no number of seconds above ${reserve}"* && ! -s "${FAKE_DOCKER_LOG}" ]]; then
        _pass "${name}_job_budget_of_its_reserve_starts_nothing"
    else
        _fail "${name}_job_budget_of_its_reserve_starts_nothing" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
    fi
done
# one front end per run, as one pipeline job runs it: the run builds, starts
# and checks that front end alone; any other name stops it before docker
COMMON="opencode-gateway opencode-root opencode-below authentik-db authentik authentik-worker client browser"
for entry in "reverse-proxy|authentik browser|${COMMON} reverse-proxy oauth2-proxy oauth2-proxy-unverified|-k not forward_auth|yes" \
        "traefik|authentik traefik browser|${COMMON} traefik|-k forward_auth|no"; do
    IFS='|' read -r front builds services selection unverified <<< "${entry}"
    _runner run-oidc-e2e.sh "${front}"
    checked=no
    [[ "${OUTPUT}" == *"PASS  sign_in_without_unverified_email_allowed_refused_for_the_email"* ]] && checked=yes
    if [[ ${STATUS} -eq 0 && "${checked}" == "${unverified}" ]] \
        && grep -q -F "compose -f docker-compose.yml build opencode-gateway opencode-root ${builds} [project=" "${FAKE_DOCKER_LOG}" \
        && grep -q -F "compose -f docker-compose.yml up -d ${services} [project=" "${FAKE_DOCKER_LOG}" \
        && grep -q -E "TEST_LIMIT_SECONDS=155 -e FRONT_ENDS=${front} browser timeout -s INT -k 5 [0-9]+ /opt/venv/bin/pytest " "${FAKE_DOCKER_LOG}" \
        && grep -q -F " ${selection} [project=" "${FAKE_DOCKER_LOG}"; then
        _pass "run-oidc-e2e_${front}_starts_and_checks_its_front_end_alone"
    else
        _fail "run-oidc-e2e_${front}_starts_and_checks_its_front_end_alone" "exit ${STATUS}, unverified check ${checked}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
    fi
done
_runner run-oidc-e2e.sh nginx
if [[ ${STATUS} -eq 2 && "${OUTPUT}" == *"usage: tests/run-oidc-e2e.sh [reverse-proxy|traefik]"* && ! -s "${FAKE_DOCKER_LOG}" ]]; then
    _pass "run-oidc-e2e_refuses_an_unknown_front_end"
else
    _fail "run-oidc-e2e_refuses_an_unknown_front_end" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi
# a removal bound that is no number of seconds from 1 stops a runner before docker
OPENCODE_E2E_REMOVAL_SECONDS=0 _runner run-oidc-e2e.sh
if [[ ${STATUS} -eq 2 && "${OUTPUT}" == *"OPENCODE_E2E_REMOVAL_SECONDS «0» is no number of seconds from 1"* && ! -s "${FAKE_DOCKER_LOG}" ]]; then
    _pass "run-oidc-e2e_removal_seconds_of_0_starts_nothing"
else
    _fail "run-oidc-e2e_removal_seconds_of_0_starts_nothing" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi

# the builds count in the job budget: a build of compose that takes 30 s, with
# five seconds left for the waits, fails the run, names the build, and the
# stack does not start
for runner in "run-oidc-e2e.sh:300:the build of the stack" "run-e2e.sh:300:the build of the images under test"; do
    IFS=: read -r script reserve what <<< "${runner}"
    name="${script%.sh}"
    OPENCODE_E2E_JOB_SECONDS=$((reserve + 5)) FAKE_BUILD=slow _runner "${script}"
    if [[ ${STATUS} -eq 1 && "${OUTPUT}" == *"FAIL  ${what} did not end within"* ]] && ! grep -q -E '^compose .* up ' "${FAKE_DOCKER_LOG}"; then
        _pass "${name}_ends_a_build_that_outlasts_its_job_budget"
    else
        _fail "${name}_ends_a_build_that_outlasts_its_job_budget" "exit ${STATUS}: $(tail -c 400 <<< "${OUTPUT}"); $(_log)"
    fi
done

# a removal that fails at the end fails the green run
FAKE_DOWN=second _runner run-oidc-e2e.sh
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *", 0 failed"* && "${OUTPUT}" == *"could not be removed"* ]]; then
    _pass "run-oidc-e2e_green_run_fails_when_the_final_removal_fails"
else
    _fail "run-oidc-e2e_green_run_fails_when_the_final_removal_fails" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}")"
fi
# an image of the stack that cannot be removed or looked up at the end fails the green run
for entry in FAKE_RM:removed FAKE_LS:looked_up; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env "${entry%%:*}=late" timeout "${LIMIT}" bash "${ROOT}/tests/run-oidc-e2e.sh" 2>&1)
    STATUS=$?
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *", 0 failed"* && "${OUTPUT}" == *"could not be removed"* ]]; then
        _pass "run-oidc-e2e_green_run_fails_when_an_image_cannot_be_${entry#*:}"
    else
        _fail "run-oidc-e2e_green_run_fails_when_an_image_cannot_be_${entry#*:}" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}")"
    fi
done
# an image that is absent needs no removal, after a listing that succeeded
FAKE_LS=absent _runner run-oidc-e2e.sh
if [[ ${STATUS} -eq 0 ]] && grep -q -F "image ls --quiet --filter reference=${SANDBOX_TAG} " "${FAKE_DOCKER_LOG}" && ! grep -q '^image rm ' "${FAKE_DOCKER_LOG}"; then
    _pass "run-oidc-e2e_removes_no_image_that_is_absent"
else
    _fail "run-oidc-e2e_removes_no_image_that_is_absent" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi
# a red run keeps red when the final removal fails as well
FAKE_OIDC=red FAKE_DOWN=second _runner run-oidc-e2e.sh
if [[ ${STATUS} -eq 1 && "${OUTPUT}" == *"needs_the_sign_in"* && "${OUTPUT}" == *"could not be removed"* ]]; then
    _pass "run-oidc-e2e_red_run_stays_red_when_the_final_removal_fails"
else
    _fail "run-oidc-e2e_red_run_stays_red_when_the_final_removal_fails" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}")"
fi

# the end-to-end run defines every variable of its compose file before the
# first compose command, stops red at a failed build, and its EXIT trap
# reports a failed final removal; with --keep the stack stays
FAKE_BUILD=fail FAKE_DOWN=second _runner run-e2e.sh
if [[ ${STATUS} -eq 1 && $(_downs) -eq 2 && "${OUTPUT}" == *"could not be removed"* ]] \
    && grep -q -E "^compose -f docker-compose.yml build opencode-gateway opencode-sandbox \[project=opencode-e2e-${OWNER}\]" "${FAKE_DOCKER_LOG}"; then
    _pass "run-e2e_red_run_stays_red_when_the_final_removal_fails"
else
    _fail "run-e2e_red_run_stays_red_when_the_final_removal_fails" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi
FAKE_BUILD=fail _runner run-e2e.sh --keep
if [[ ${STATUS} -eq 1 && $(_downs) -eq 1 ]] && ! sed -n '/ build /,$p' "${FAKE_DOCKER_LOG}" | grep -q -E '( down |^image rm )'; then
    _pass "run-e2e_keep_leaves_the_stack_and_its_images"
else
    _fail "run-e2e_keep_leaves_the_stack_and_its_images" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi
FAKE_BUILD=fail _runner run-e2e.sh --reuse --keep
if [[ ${STATUS} -eq 1 && $(_downs) -eq 0 ]] && grep -q '^ps -a ' "${FAKE_DOCKER_LOG}" && grep -q -E '^compose .* build ' "${FAKE_DOCKER_LOG}"; then
    _pass "run-e2e_reuse_starts_from_the_own_stack"
else
    _fail "run-e2e_reuse_starts_from_the_own_stack" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi
# with E2E_IMAGE the end-to-end run and the OIDC run test the images built
# already, as the pipeline pulls them: they take the tags of the stack, the run
# builds the helper images alone, and it removes the tags of the stack, never
# the images of E2E_IMAGE
for runner in run-e2e.sh run-oidc-e2e.sh; do
    stack="opencode-e2e"
    [[ "${runner}" == run-oidc-e2e.sh ]] && stack="opencode-e2e-oidc"
    FAKE_BUILD=fail E2E_IMAGE=probe/opencode _runner "${runner}"
    if [[ ${STATUS} -eq 1 ]] && grep -q -F "tag probe/opencode:sandbox ${stack}:sandbox-${OWNER} " "${FAKE_DOCKER_LOG}" \
        && grep -q -F "tag probe/opencode:gateway ${stack}:gateway-${OWNER} " "${FAKE_DOCKER_LOG}" \
        && grep -q -E '^compose .* build ' "${FAKE_DOCKER_LOG}" && ! grep -q -E '^compose .* build .*(opencode-gateway|opencode-sandbox|opencode-root)' "${FAKE_DOCKER_LOG}" \
        && ! grep -q -F "image rm probe/opencode" "${FAKE_DOCKER_LOG}"; then
        _pass "${runner%.sh}_with_E2E_IMAGE_tests_the_images_as_they_are"
    else
        _fail "${runner%.sh}_with_E2E_IMAGE_tests_the_images_as_they_are" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
    fi
done

# the Swarm run, green with the fake daemon: it builds the sandbox under the tag
# of the stack, hands that tag to the daemon of the stack, and removes the stack
# at the start and at the end and the image after it; a removal that fails at
# the end fails the green run, and a red run stays red
SWARM_TAG="opencode-swarm:sandbox-${OWNER}"
_runner run-swarm.sh
if [[ ${STATUS} -eq 0 && $(_downs) -eq 2 ]] \
    && grep -q -F "build --quiet --file ${ROOT}/Dockerfile.sandbox --tag ${SWARM_TAG} ${ROOT} " "${FAKE_DOCKER_LOG}" \
    && grep -q -F "save ${SWARM_TAG} " "${FAKE_DOCKER_LOG}" && grep -q -F "image rm ${SWARM_TAG} " "${FAKE_DOCKER_LOG}" \
    && ! grep -q -F "mwaeckerlin/opencode:" "${FAKE_DOCKER_LOG}"; then
    _pass "run-swarm_green_run_uses_and_removes_its_own_stack_and_image"
else
    _fail "run-swarm_green_run_uses_and_removes_its_own_stack_and_image" "exit ${STATUS}: $(tail -c 500 <<< "${OUTPUT}"); $(_log)"
fi
FAKE_DOWN=second _runner run-swarm.sh
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *", 0 failed"* && "${OUTPUT}" == *"could not be removed"* ]]; then
    _pass "run-swarm_green_run_fails_when_the_final_removal_fails"
else
    _fail "run-swarm_green_run_fails_when_the_final_removal_fails" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}")"
fi
FAKE_RM=late _runner run-swarm.sh
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *", 0 failed"* && "${OUTPUT}" == *"could not be removed"* ]]; then
    _pass "run-swarm_green_run_fails_when_its_image_cannot_be_removed"
else
    _fail "run-swarm_green_run_fails_when_its_image_cannot_be_removed" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}")"
fi
FAKE_BUILD=fail FAKE_DOWN=second _runner run-swarm.sh
if [[ ${STATUS} -eq 1 && $(_downs) -eq 2 && "${OUTPUT}" == *"swarm_image_built"* && "${OUTPUT}" == *"could not be removed"* ]] && ! _started; then
    _pass "run-swarm_red_run_stays_red_when_the_final_removal_fails"
else
    _fail "run-swarm_red_run_stays_red_when_the_final_removal_fails" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi

# the EXIT trap of the runners: a green run fails when the removal fails, a red run keeps its status
_stack_exit() {
    : > "${FAKE_DOCKER_LOG}"
    FAKE_DOWN="$2" FAKE_LS="${3:-}" bash -c 'source "$1/tests/stack.sh"; stack_use opencode-e2e; COMPOSE=(docker compose -f x.yml); trap stack_exit EXIT; exit "$2"' _ "${ROOT}" "$1" > /dev/null 2>&1
    STATUS=$?
}
_stack_exit 0 fail
if [[ ${STATUS} -ne 0 ]]; then _pass "stack_exit_fails_a_green_run_when_the_removal_fails"; else _fail "stack_exit_fails_a_green_run_when_the_removal_fails" "exit ${STATUS}"; fi
_stack_exit 7 fail
if [[ ${STATUS} -eq 7 ]]; then _pass "stack_exit_keeps_the_status_of_a_red_run"; else _fail "stack_exit_keeps_the_status_of_a_red_run" "exit ${STATUS}"; fi
_stack_exit 0 ""
if [[ ${STATUS} -eq 0 ]]; then _pass "stack_exit_passes_a_green_run_with_a_removed_stack"; else _fail "stack_exit_passes_a_green_run_with_a_removed_stack" "exit ${STATUS}"; fi
_stack_exit 7 "" fail
if [[ ${STATUS} -eq 7 ]]; then _pass "stack_exit_keeps_the_status_of_a_red_run_when_an_image_cannot_be_looked_up"; else _fail "stack_exit_keeps_the_status_of_a_red_run_when_an_image_cannot_be_looked_up" "exit ${STATUS}"; fi

# the compose files need the variables of tests/stack.sh; the fake compose
# refuses a missing one as compose does, and accepts both files after stack_use
for file in "${E2E_FILE}" "${OIDC_FILE}" "${SWARM_FILE}"; do
    name="${file#"${ROOT}"/tests/}"
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env -u E2E_OWNER -u E2E_IMAGE_SANDBOX -u E2E_IMAGE_GATEWAY docker compose -f "${file}" down 2>&1)
    if [[ $? -ne 0 && "${OUTPUT}" == *"is missing a value"* ]]; then
        _pass "${name//\//_}_refuses_a_missing_required_variable"
    else
        _fail "${name//\//_}_refuses_a_missing_required_variable" "${OUTPUT}"
    fi
done

# the image contract checks a private build of this checkout, under the lock of
# the stack opencode-image, and removes it; a failed contract keeps its status
IMAGE_TAG="opencode-image:gateway-${OWNER}"
_images() {
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(timeout "${LIMIT}" bash "${ROOT}/tests/images.sh" run image-contract gateway 2>&1)
    STATUS=$?
}
_images
if [[ ${STATUS} -eq 0 ]] && grep -q -F "build --quiet --file Dockerfile.gateway --tag ${IMAGE_TAG} . " "${FAKE_DOCKER_LOG}" \
    && grep -q -E "^run --rm --pull=never .*--label opencode.check-run=${OWNER}-[0-9]+ --entrypoint /bin/sh ${IMAGE_TAG} " "${FAKE_DOCKER_LOG}" \
    && grep -q -F "image rm ${IMAGE_TAG} " "${FAKE_DOCKER_LOG}"; then
    _pass "image_contract_checks_and_removes_a_private_build"
else
    _fail "image_contract_checks_and_removes_a_private_build" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi
# with E2E_IMAGE the contract checks the image built already, as it is: it tags
# <E2E_IMAGE>:gateway, builds nothing, and removes the tag of the stack alone
E2E_IMAGE=probe/opencode _images
if [[ ${STATUS} -eq 0 ]] && grep -q -F "tag probe/opencode:gateway ${IMAGE_TAG} " "${FAKE_DOCKER_LOG}" \
    && ! grep -q -E '^build ' "${FAKE_DOCKER_LOG}" && grep -q -F "image rm ${IMAGE_TAG} " "${FAKE_DOCKER_LOG}" \
    && grep -q -E "^run --rm --pull=never .* ${IMAGE_TAG} " "${FAKE_DOCKER_LOG}" && ! grep -q -F "image rm probe/opencode" "${FAKE_DOCKER_LOG}"; then
    _pass "image_contract_checks_the_image_of_E2E_IMAGE_as_it_is"
else
    _fail "image_contract_checks_the_image_of_E2E_IMAGE_as_it_is" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi
FAKE_RUN_STATUS=0 _images
if [[ ${STATUS} -eq 1 ]] && grep -q -F "image rm ${IMAGE_TAG} " "${FAKE_DOCKER_LOG}"; then
    _pass "image_contract_keeps_its_red_status_and_removes_the_build"
else
    _fail "image_contract_keeps_its_red_status_and_removes_the_build" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi
FAKE_RM=fail _images
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"could not be removed"* ]]; then
    _pass "image_contract_fails_when_the_removal_fails"
else
    _fail "image_contract_fails_when_the_removal_fails" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}")"
fi
FAKE_LS=absent _images
if [[ ${STATUS} -eq 0 ]] && grep -q -F "image ls --quiet --filter reference=${IMAGE_TAG} " "${FAKE_DOCKER_LOG}" && ! grep -q '^image rm ' "${FAKE_DOCKER_LOG}"; then
    _pass "image_contract_removes_no_image_that_is_absent"
else
    _fail "image_contract_removes_no_image_that_is_absent" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi
FAKE_BUILD=fail _images
if [[ ${STATUS} -ne 0 ]] && ! grep -q '^run ' "${FAKE_DOCKER_LOG}"; then
    _pass "image_contract_checks_nothing_after_a_failed_build"
else
    _fail "image_contract_checks_nothing_after_a_failed_build" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi
# past OPENCODE_TEST_DEADLINE the check does not start: no docker call, no
# removal of its own
OPENCODE_TEST_DEADLINE=$(($(date +%s) - 5)) _images
if [[ ${STATUS} -eq 124 && "${OUTPUT}" == *"has passed, so the check image-contract does not start"* && ! -s "${FAKE_DOCKER_LOG}" ]]; then
    _pass "image_check_after_the_test_deadline_does_not_start"
else
    _fail "image_check_after_the_test_deadline_does_not_start" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi
if ! grep -q -E '"test:image":.*(mwaeckerlin/opencode|npm run build)' "${ROOT}/package.json"; then
    _pass "test_image_builds_no_product_tag"
else
    _fail "test_image_builds_no_product_tag" "$(grep '"test:image"' "${ROOT}/package.json")"
fi

# image-contract.sh takes only the status 127 of docker run as the proof that a
# program is absent; 0 means the program ran, 126 can be a file that exists but
# cannot be run, and 125 is a failure of docker itself; the contract ends 0 for
# 127 alone, and every probe carries the owner and the run label
for status in 127 126 125 0; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(FAKE_RUN_STATUS="${status}" timeout "${LIMIT}" bash "${ROOT}/tests/image-contract.sh" probe-image 2>&1)
    RESULT=$?
    case "${status}" in
        127) expected="  PASS  probe-image_no_sh"; result_ok=$([[ ${RESULT} -eq 0 ]] && echo yes) ;;
        126|125) expected="  FAIL  probe-image_no_sh: docker run ended with status ${status}"; result_ok=$([[ ${RESULT} -ne 0 ]] && echo yes) ;;
        0) expected="  FAIL  probe-image_no_sh: /bin/sh exists"; result_ok=$([[ ${RESULT} -ne 0 ]] && echo yes) ;;
    esac
    if [[ "${OUTPUT}" == *"${expected}"* && -n "${result_ok}" ]] \
        && [[ $(grep -c -E "^run --rm --pull=never --label claude.machine-run=[^ ]* --label opencode.e2e-owner=${OWNER} --label opencode.check-run=${OWNER}-" "${FAKE_DOCKER_LOG}") -eq 4 ]]; then
        _pass "image_contract_reads_status_${status}_of_docker_run_correctly_and_exits_${RESULT}"
    else
        _fail "image_contract_reads_status_${status}_of_docker_run_correctly" "exit ${RESULT}: $(tail -c 400 <<< "${OUTPUT}")"
    fi
done
# a probe left by an interruption is found by the owner and the check run and
# removed by its id, and the status of the interruption stays; a listing or a
# removal that fails turns a green contract red; 10 s is far above the time the
# contract needs to reach its first probe, and far below the 60 s it hangs
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(FAKE_RUN_STATUS=hang FAKE_CHECK_LEFTOVER=one timeout --preserve-status -s TERM 10 bash "${ROOT}/tests/image-contract.sh" probe-image 2>&1)
RESULT=$?
if [[ ${RESULT} -eq 143 ]] && grep -q -E "^ps -a --no-trunc --quiet --filter label=opencode.e2e-owner=${OWNER} --filter label=opencode.check-run=${OWNER}-" "${FAKE_DOCKER_LOG}" \
    && grep -q -E "^rm -fv $(printf '%064d' 4) " "${FAKE_DOCKER_LOG}"; then
    _pass "image_contract_interrupted_removes_its_probe_by_id_and_exits_143"
else
    _fail "image_contract_interrupted_removes_its_probe_by_id_and_exits_143" "exit ${RESULT}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
fi
for setting in FAKE_CHECK_LEFTOVER=fail "FAKE_CHECK_LEFTOVER=one FAKE_CONTAINER_RM=fail"; do
    OUTPUT=$(env FAKE_RUN_STATUS=127 ${setting} timeout "${LIMIT}" bash "${ROOT}/tests/image-contract.sh" probe-image 2>&1)
    RESULT=$?
    name="green_image_contract_fails_when_${setting// /_}"
    name="${name//[^A-Za-z0-9_]/_}"
    if [[ ${RESULT} -eq 1 && "${OUTPUT}" == *"Image contract results: 4 passed, 0 failed"* && "${OUTPUT}" == *"FAIL  probe_containers_removed"* ]]; then
        _pass "${name}"
    else
        _fail "${name}" "exit ${RESULT}: $(tail -c 300 <<< "${OUTPUT}")"
    fi
done
# tests/images.sh interrupted by TERM during its build or during the contract:
# the containers of the run are looked up by owner and run label, the private
# tag is removed, and the status of the interruption stays
for entry in "FAKE_BUILD=hang FAKE_RUN_STATUS=127:build" "FAKE_RUN_STATUS=hang:contract"; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env ${entry%%:*} timeout --preserve-status -s TERM 10 bash "${ROOT}/tests/images.sh" run image-contract gateway 2>&1)
    RESULT=$?
    if [[ ${RESULT} -eq 143 ]] && grep -q -E "^ps -a --no-trunc --quiet --filter label=opencode.e2e-owner=${OWNER} --filter label=opencode.check-run=${OWNER}-" "${FAKE_DOCKER_LOG}" \
        && grep -q -F "image rm ${IMAGE_TAG} " "${FAKE_DOCKER_LOG}"; then
        _pass "images_interrupted_during_the_${entry#*:}_removes_its_run_and_exits_143"
    else
        _fail "images_interrupted_during_the_${entry#*:}_removes_its_run_and_exits_143" "exit ${RESULT}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
    fi
done

# a stack without containers whose volume or network belongs to another owner,
# to none, to both, or cannot be listed, is kept: nothing is removed and the run
# refuses; found by the project label alone or by the name alone
for runner in "${RUNNERS[@]}"; do
    for kind in VOLUMES NETWORKS; do
        for via in label name; do
            for mode in foreign unlabelled mixed fail; do
                name="${runner%.sh}_keeps_a_stack_with_a_${mode}_${kind,,}"
                name="${name%s}_by_${via}"
                : > "${FAKE_DOCKER_LOG}"
                OUTPUT=$(env FAKE_PS=none "FAKE_${kind}=${mode}" FAKE_VIA="${via}" timeout "${LIMIT}" bash "${ROOT}/tests/${runner}" 2>&1)
                STATUS=$?
                if [[ ${STATUS} -ne 0 ]] && ! _changed && [[ "${OUTPUT}" == *"could not be listed"* || "${OUTPUT}" == *"another owner, or of none"* ]]; then
                    _pass "${name}"
                else
                    _fail "${name}" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
                fi
            done
        done
    done
done
for runner in run-oidc-e2e.sh run-swarm.sh; do
    FAKE_PS=none FAKE_VOLUMES=own FAKE_NETWORKS=own _runner "${runner}"
    if [[ ${STATUS} -eq 0 && $(_downs) -eq 2 ]] && grep -q -E "^volume ls --filter name=${STACK_OF[${runner}]}-${OWNER}_ " "${FAKE_DOCKER_LOG}"; then
        _pass "${runner%.sh}_removes_a_stack_of_own_volumes_and_networks"
    else
        _fail "${runner%.sh}_removes_a_stack_of_own_volumes_and_networks" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
    fi
    # the name filter of docker also finds backup_<project>_… of another owner,
    # which is no part of the stack: the run removes its stack
    FAKE_PS=none FAKE_VOLUMES=substring FAKE_NETWORKS=substring _runner "${runner}"
    if [[ ${STATUS} -eq 0 && $(_downs) -eq 2 ]]; then
        _pass "${runner%.sh}_ignores_volumes_and_networks_that_only_contain_the_project_name"
    else
        _fail "${runner%.sh}_ignores_volumes_and_networks_that_only_contain_the_project_name" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
    fi
done

# the negative checks of tests/e2e-common.sh tell a measured absence (0) from a
# finding (1) and from a measurement that failed (2), with a fake docker whose
# docker exec answers as the case sets: the command of the exec ends with
# FAKE_EXEC_<command>, docker itself with 125, 126 or 127
mkdir -p "${WORK}/measure-bin"
cat > "${WORK}/measure-bin/docker" << 'MEASURE'
#!/usr/bin/env bash
[[ "$1" == exec ]] || exit 0
shift 2
case "$1" in
    env) echo "PATH=/usr/bin${FAKE_ENV_VALUE:+ VALUE=${FAKE_ENV_VALUE}}"; exit "${FAKE_EXEC_ENV:-0}" ;;
    /entrypoint.sh) echo "{\"model\":\"litellm/test-model\"${FAKE_CONFIG_VALUE:+,\"key\":\"${FAKE_CONFIG_VALUE}\"}}"; exit "${FAKE_EXEC_CONFIG:-0}" ;;
    # grep -c: a count line per readable file; FAKE_EXEC_GREP sets the lines and the status
    grep)
        case "${FAKE_EXEC_GREP:-none}" in
            none) printf '/run/a:0\n/etc/b:0\n'; exit 1 ;;
            unreadable) printf '/run/a:0\n'; exit 2 ;;
            match) printf '/run/a:0\n/etc/b:1\n'; exit 0 ;;
            match-unreadable) printf '/etc/b:2\n'; exit 2 ;;
            silent) exit 1 ;;
            daemon) echo "Error response from daemon: container c1 is not running"; exit 1 ;;
            mixed) printf '/run/a:0\ngrep: warning: recursive directory loop\n'; exit 1 ;;
            zero) printf '/run/a:0\n'; exit 0 ;;
            *) exit "${FAKE_EXEC_GREP}" ;;
        esac ;;
    curl)
        if [[ "$*" == *"localhost:4096"* ]]; then
            [[ "${FAKE_EXEC_API:-0}" == 0 ]] || exit "${FAKE_EXEC_API}"
            echo "${FAKE_MESSAGES:-[]}"
            exit 0
        fi
        exit "${FAKE_EXEC_CURL:-7}" ;;
esac
exit 0
MEASURE
chmod +x "${WORK}/measure-bin/docker"
# _measure <function> <argument>…: the helper of tests/e2e-common.sh with the
# measuring fake; sets RESULT and OUTPUT
_measure() {
    OUTPUT=$(PATH="${WORK}/measure-bin:${PATH}" AUTH=opencode:probe bash -c 'source "$1/tests/e2e-common.sh"; shift; "$@"' _ "${ROOT}" "$@" 2>&1)
    RESULT=$?
}
for entry in ":0:measured_absence" "FAKE_EXEC_GREP=unreadable:0:unreadable_files_left_out" \
        "FAKE_ENV_VALUE=probe-key:1:value_in_the_environment" "FAKE_CONFIG_VALUE=probe-key:1:value_in_the_configuration" \
        "FAKE_EXEC_GREP=match:1:value_in_a_file" "FAKE_EXEC_GREP=match-unreadable:1:value_in_a_file_beside_unreadable_ones" \
        "FAKE_EXEC_ENV=125:2:environment_not_read" "FAKE_EXEC_CONFIG=126:2:configuration_not_printed" "FAKE_EXEC_GREP=127:2:files_not_searched" \
        "FAKE_EXEC_GREP=silent:2:status_1_without_count_lines" "FAKE_EXEC_GREP=daemon:2:docker_failure_with_status_1" \
        "FAKE_EXEC_GREP=mixed:2:count_lines_beside_other_output" "FAKE_EXEC_GREP=zero:2:status_0_without_a_match"; do
    IFS=: read -r setting expected name <<< "${entry}"
    OUTPUT=$(env ${setting} PATH="${WORK}/measure-bin:${PATH}" bash -c 'source "$1/tests/e2e-common.sh"; absent_in c1 probe-key config /run /etc' _ "${ROOT}" 2>&1)
    RESULT=$?
    if [[ ${RESULT} -eq ${expected} ]]; then
        _pass "absent_in_${name}_gives_${expected}"
    else
        _fail "absent_in_${name}_gives_${expected}" "returned ${RESULT}: ${OUTPUT}"
    fi
done
for entry in "6:0" "7:0" "28:0" "0:1" "22:1" "125:2" "126:2" "127:2" "35:2"; do
    IFS=: read -r code expected <<< "${entry}"
    OUTPUT=$(FAKE_EXEC_CURL="${code}" PATH="${WORK}/measure-bin:${PATH}" bash -c 'source "$1/tests/e2e-common.sh"; unreachable_from c1 http://litellm:4000/health' _ "${ROOT}" 2>&1)
    RESULT=$?
    if [[ ${RESULT} -eq ${expected} ]]; then
        _pass "unreachable_from_reads_curl_or_docker_status_${code}_as_${expected}"
    else
        _fail "unreachable_from_reads_curl_or_docker_status_${code}_as_${expected}" "returned ${RESULT}: ${OUTPUT}"
    fi
done
for entry in "text_found|0|FAKE_MESSAGES={\"data\":[{\"type\":\"user\",\"text\":\"alertname = T2\"}]}" \
        "text_found_in_an_answer|0|FAKE_MESSAGES={\"data\":[{\"type\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"alertname = T2\"}]}]}" \
        "text_found_in_the_inbox|0|FAKE_MESSAGES={\"data\":[{\"type\":\"user\",\"payload\":{\"text\":\"alertname = T2\"}}]}" \
        "text_absent|1|FAKE_MESSAGES={\"data\":[{\"type\":\"user\",\"text\":\"other\"}]}" \
        "api_failed|2|FAKE_EXEC_API=22" "docker_failed|2|FAKE_EXEC_API=125" "answer_not_json|2|FAKE_MESSAGES=not-json"; do
    IFS='|' read -r name expected setting <<< "${entry}"
    OUTPUT=$(env "${setting}" PATH="${WORK}/measure-bin:${PATH}" AUTH=opencode:probe bash -c 'source "$1/tests/e2e-common.sh"; session_says c1 s1 "alertname = T2"' _ "${ROOT}" 2>&1)
    RESULT=$?
    if [[ ${RESULT} -eq ${expected} ]]; then
        _pass "session_says_${name}_gives_${expected}"
    else
        _fail "session_says_${name}_gives_${expected}" "returned ${RESULT}: ${OUTPUT}"
    fi
done

# tests/screenshot-provenance.py on a repository of its own, with the fake
# docker: a record is current only with unchanged inputs, a container id of 64
# hex digits and an image id of sha256: and 64 hex digits; two edits of one
# changed file give two records; secrets are never read
PROVENANCE="${ROOT}/tests/screenshot-provenance.py"
SOURCE="${WORK}/provenance-source"
mkdir -p "${SOURCE}"
git -C "${SOURCE}" init -q
printf 'one\n' > "${SOURCE}/app.txt"
printf 'the test\n' > "${SOURCE}/test.py"
git -C "${SOURCE}" add app.txt test.py
git -C "${SOURCE}" -c user.name=probe -c user.email=probe@example.invalid commit -q -m probe
printf 'TOKEN=probe\n' > "${SOURCE}/.env"
printf 'png\n' > "${WORK}/frame.png"
FRAME="${WORK}/frame.json"
APP_ID=$(printf '%064d' 2)
_inputs() { (cd "${SOURCE}" && python3 "${PROVENANCE}" inputs "$1"); }
# _record <inputs> <container> [<failure>…]: the record of frame.png; sets RESULT
_record() {
    (cd "${SOURCE}" && python3 "${PROVENANCE}" record "${WORK}/frame.png" "$1" probe:reference "$2" test.py "${@:3}") > /dev/null
    RESULT=$?
}
printf 'two\n' > "${SOURCE}/app.txt"
_inputs "${WORK}/start-1.json"
_record "${WORK}/start-1.json" "${APP_ID}"
if [[ ${RESULT} -eq 0 ]] && jq -e --arg app "${APP_ID}" --arg id "sha256:$(printf '%064d' 3)" --arg two "$(sha256sum "${SOURCE}/app.txt" | cut -d' ' -f1)" \
        '.current == true and .reasons == [] and .container_id == $app and .image_id == $id and .image_reference == "probe:reference"
         and .inputs["app.txt"] == $two and (.inputs | has(".env") | not) and .inputs_changed == []' "${FRAME}" > /dev/null; then
    _pass "provenance_green_record_is_current"
else
    _fail "provenance_green_record_is_current" "exit ${RESULT}: $(cat "${FRAME}" 2>&1)"
fi
STATUS_BEFORE=$(git -C "${SOURCE}" status --porcelain)
printf 'twO\n' > "${SOURCE}/app.txt"
_inputs "${WORK}/start-2.json"
if [[ "$(git -C "${SOURCE}" status --porcelain)" == "${STATUS_BEFORE}" ]] \
    && jq -e -n --slurpfile one "${WORK}/start-1.json" --slurpfile two "${WORK}/start-2.json" \
        '$one[0].combined != $two[0].combined and $one[0].files["app.txt"] != $two[0].files["app.txt"]' > /dev/null; then
    _pass "provenance_a_byte_changed_in_a_changed_file_gives_another_record"
else
    _fail "provenance_a_byte_changed_in_a_changed_file_gives_another_record" "$(cat "${WORK}/start-1.json" "${WORK}/start-2.json" 2>&1)"
fi
_inputs "${WORK}/start-3.json"
printf 'three\n' > "${SOURCE}/app.txt"
_record "${WORK}/start-3.json" "${APP_ID}"
if [[ ${RESULT} -ne 0 && -s "${WORK}/frame.png" ]] \
    && jq -e '.current == false and .inputs_changed == ["app.txt"] and any(.reasons[]; contains("the inputs changed during the run"))' "${FRAME}" > /dev/null; then
    _pass "provenance_inputs_changed_during_the_run_are_not_current_and_red"
else
    _fail "provenance_inputs_changed_during_the_run_are_not_current_and_red" "exit ${RESULT}: $(cat "${FRAME}" 2>&1)"
fi
_inputs "${WORK}/start-4.json"
for entry in "fail:docker inspect of the container" "short:which is no sha256: id"; do
    FAKE_INSPECT="${entry%%:*}" _record "${WORK}/start-4.json" "${APP_ID}"
    if [[ ${RESULT} -ne 0 ]] && jq -e --arg reason "${entry#*:}" '.current == false and .image_id == null and any(.reasons[]; contains($reason))' "${FRAME}" > /dev/null; then
        _pass "provenance_image_inspect_${entry%%:*}_is_not_current_and_red"
    else
        _fail "provenance_image_inspect_${entry%%:*}_is_not_current_and_red" "exit ${RESULT}: $(cat "${FRAME}" 2>&1)"
    fi
done
_record "${WORK}/start-4.json" "0123456789ab"
if [[ ${RESULT} -ne 0 ]] && jq -e '.current == false and .container_id == null and .image_id == null' "${FRAME}" > /dev/null; then
    _pass "provenance_short_container_id_is_rejected"
else
    _fail "provenance_short_container_id_is_rejected" "exit ${RESULT}: $(cat "${FRAME}" 2>&1)"
fi
_record "${WORK}/start-4.json" "${APP_ID}" "the container could not be listed"
if [[ ${RESULT} -ne 0 ]] && jq -e '.current == false and .reasons == ["the container could not be listed"]' "${FRAME}" > /dev/null; then
    _pass "provenance_failed_observation_of_the_runner_is_not_current_and_red"
else
    _fail "provenance_failed_observation_of_the_runner_is_not_current_and_red" "exit ${RESULT}: $(cat "${FRAME}" 2>&1)"
fi
# the browser and the viewport of a record: a phone frame names 400x800 and the
# browser its caller gives, a record without them names 1280x800 and chromium,
# and a missing or invalid value is refused with exit 2 and no record
_record "${WORK}/start-4.json" "${APP_ID}" --viewport 400x800 --browser firefox
if [[ ${RESULT} -eq 0 ]] && jq -e '.current == true and .viewport == {"width": 400, "height": 800} and .browser == "firefox"' "${FRAME}" > /dev/null; then
    _pass "provenance_phone_frame_records_its_viewport_and_browser"
else
    _fail "provenance_phone_frame_records_its_viewport_and_browser" "exit ${RESULT}: $(cat "${FRAME}" 2>&1)"
fi
_record "${WORK}/start-4.json" "${APP_ID}"
if [[ ${RESULT} -eq 0 ]] && jq -e '.viewport == {"width": 1280, "height": 800} and .browser == "chromium"' "${FRAME}" > /dev/null; then
    _pass "provenance_record_without_viewport_and_browser_names_1280x800_and_chromium"
else
    _fail "provenance_record_without_viewport_and_browser_names_1280x800_and_chromium" "exit ${RESULT}: $(cat "${FRAME}" 2>&1)"
fi
for entry in "viewport_with_a_colon:--viewport 400:800" "viewport_of_width_zero:--viewport 0x800" "viewport_without_its_value:--viewport" \
    "unknown_browser:--browser safari" "browser_without_its_value:--browser --viewport 400x800"; do
    rm -f "${FRAME}"
    # shellcheck disable=SC2086 # the options of the entry are words of their own
    _record "${WORK}/start-4.json" "${APP_ID}" ${entry#*:}
    if [[ ${RESULT} -eq 2 && ! -e "${FRAME}" ]]; then
        _pass "provenance_${entry%%:*}_is_refused"
    else
        _fail "provenance_${entry%%:*}_is_refused" "exit ${RESULT}: $(cat "${FRAME}" 2>&1)"
    fi
done
# the end-to-end runner: a restart of opencode-subscription that fails fails the
# checks after it with that reason, and a removal of late-peer and opencode-late
# that fails fails their case before it starts; the controls run both
for verb in restart rm; do
    FAKE_COMPOSE_FAILS="${verb}" _runner run-e2e.sh
    case "${verb}" in
        restart) ok=$([[ "${OUTPUT}" == *"FAIL  alert_session_found_again_after_restart: the restart of opencode-subscription failed"* && "${OUTPUT}" != *"PASS  alert_session_found_again_after_restart"* ]] && echo yes) ;;
        rm) ok=$([[ "${OUTPUT}" == *"FAIL  listen_host_resolving_after_the_start_gets_healthy: late-peer and opencode-late of an earlier run could not be removed"* ]] \
            && ! grep -q -E '^compose .* up -d opencode-late ' "${FAKE_DOCKER_LOG}" && echo yes) ;;
    esac
    if [[ ${STATUS} -ne 0 && -n "${ok}" ]]; then
        _pass "run-e2e_failed_${verb}_fails_its_dependent_checks"
    else
        _fail "run-e2e_failed_${verb}_fails_its_dependent_checks" "exit ${STATUS}: $(grep -E 'after_restart|listen_host_resolving' <<< "${OUTPUT}")"
    fi
done
_runner run-e2e.sh
if [[ "${OUTPUT}" != *"the restart of opencode-subscription failed"* && "${OUTPUT}" != *"could not be removed: "*"late-peer"* ]] \
    && grep -q -E '^compose .* restart opencode-subscription ' "${FAKE_DOCKER_LOG}" && grep -q -E '^compose .* up -d opencode-late ' "${FAKE_DOCKER_LOG}"; then
    _pass "run-e2e_runs_its_restart_and_its_late_case_when_both_steps_succeed"
else
    _fail "run-e2e_runs_its_restart_and_its_late_case_when_both_steps_succeed" "$(grep -E 'after_restart|listen_host_resolving' <<< "${OUTPUT}")"
fi
# the readiness of mcp-github and the checks after the restart report their pass
if [[ "${OUTPUT}" == *"PASS  mcp_github_healthy"* && "${OUTPUT}" == *"PASS  alert_session_reported_after_restart"* \
    && "${OUTPUT}" == *"PASS  subscription_web_interface_healthy_after_restart"* ]]; then
    _pass "run-e2e_reports_the_pass_of_mcp_github_healthy_and_of_the_checks_after_the_restart"
else
    _fail "run-e2e_reports_the_pass_of_mcp_github_healthy_and_of_the_checks_after_the_restart" "$(grep -E 'mcp_github_healthy|after_restart' <<< "${OUTPUT}")"
fi
# delegation without the password: green only where the refusal was observed
# (the run ended with an error, the server answered 401); an exec that failed
# without any answer and a server that took the task are red
if [[ "${OUTPUT}" == *"PASS  delegation_refused_without_password"* ]]; then
    _pass "delegation_observed_refused_is_green"
else
    _fail "delegation_observed_refused_is_green" "$(grep delegation_refused <<< "${OUTPUT}")"
fi
# no_login_link_for_<model> looks for the line of the login link, the one the
# positive checks look for: every session of the fake carries that line, so
# the positive check passes and the negative one fails; the bare words
# without the address fail neither negative check
if [[ "${OUTPUT}" == *"PASS  failed_subscription_model_gets_the_login_link"* \
    && "${OUTPUT}" == *"FAIL  no_login_link_for_test-model: the login link was posted"* \
    && "${OUTPUT}" == *"FAIL  no_login_link_for_broken-model: the login link was posted"* ]]; then
    _pass "no_login_link_fails_on_the_line_of_the_login_link"
else
    _fail "no_login_link_fails_on_the_line_of_the_login_link" "$(grep -E 'login_link' <<< "${OUTPUT}")"
fi
FAKE_SESSION_TEXT="Sign in again, then the model answers. The subscription model mysubs/test-model failed: " _runner run-e2e.sh
if [[ "${OUTPUT}" == *"PASS  no_login_link_for_test-model"* && "${OUTPUT}" == *"PASS  no_login_link_for_broken-model"* \
    && "${OUTPUT}" == *"FAIL  failed_subscription_model_gets_the_login_link"* ]]; then
    _pass "no_login_link_passes_on_the_bare_words_without_the_address"
else
    _fail "no_login_link_passes_on_the_bare_words_without_the_address" "$(grep -E 'login_link' <<< "${OUTPUT}")"
fi
# a green browser suite runs the alert session case and copies its picture out
# of the browser container, with a record of the image under test, the sha256
# of the test and the commit; a copy that fails is red and leaves no record
_runner run-e2e.sh
RECORD="${SCREENSHOT_DIR}/opencode-login-link.json"
if [[ "${OUTPUT}" == *"PASS  alert_session_picture_copied"* && -s "${SCREENSHOT_DIR}/opencode-login-link.png" ]] \
    && grep -q -E "^compose .* exec -T -e ENGINES=chromium,firefox -e TEST_LIMIT_SECONDS=170 browser timeout -s INT -k 5 [0-9]+ /opt/venv/bin/pytest .* test_alert_session\.py" "${FAKE_DOCKER_LOG}" \
    && grep -q -E "^cp $(printf '%064d' 0):/tmp/screenshots/opencode-login-link\.png " "${FAKE_DOCKER_LOG}" \
    && jq -e --arg test "$(sha256sum "${ROOT}/tests/e2e/browser/test_alert_session.py" | cut -d' ' -f1)" --arg commit "$(git -C "${ROOT}" rev-parse HEAD)" \
        --arg image "opencode-e2e:sandbox-${OWNER}" --arg id "sha256:$(printf '%064d' 3)" --arg app "$(printf '%064d' 2)" \
        '.current == true and .reasons == [] and .test_sha256 == $test and .commit == $commit and .image_reference == $image
         and .image_id == $id and .container_id == $app and .test == "tests/e2e/browser/test_alert_session.py"
         and .inputs_combined_at_start == .inputs_combined_at_end and (.inputs | has("tests/e2e/browser/test_alert_session.py"))' \
        "${RECORD}" > /dev/null \
    && grep -q -E "^ps -a --no-trunc --quiet --filter label=opencode\.e2e-owner=${OWNER} --filter label=com\.docker\.compose\.project=opencode-e2e-${OWNER} --filter label=com\.docker\.compose\.service=opencode-subscription " "${FAKE_DOCKER_LOG}"; then
    _pass "run-e2e_green_browser_suite_copies_the_picture_of_the_alert_session_with_its_record"
else
    _fail "run-e2e_green_browser_suite_copies_the_picture_of_the_alert_session_with_its_record" "$(grep -E 'browser_suite|picture' <<< "${OUTPUT}"); $(cat "${RECORD}" 2>&1)"
fi
FAKE_CP=fail _runner run-e2e.sh
if [[ "${OUTPUT}" == *"FAIL  alert_session_picture_copied: "* && ! -e "${RECORD}" ]]; then
    _pass "run-e2e_picture_that_cannot_be_copied_is_red"
else
    _fail "run-e2e_picture_that_cannot_be_copied_is_red" "$(grep -E 'browser_suite|picture' <<< "${OUTPUT}")"
fi
# a container of opencode-subscription that cannot be listed, or an image that
# cannot be inspected, leaves the picture with a record that is not current,
# and is red
for entry in "FAKE_APP=fail:the container of opencode-subscription could not be listed" "FAKE_INSPECT=fail:docker inspect of the container"; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env "${entry%%:*}" timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" 2>&1)
    name="run-e2e_${entry%%:*}"
    name="${name//[^A-Za-z0-9_-]/_}_leaves_a_picture_that_is_not_current_and_is_red"
    if [[ "${OUTPUT}" == *"FAIL  alert_session_picture_copied: "*"is not current"* && -s "${SCREENSHOT_DIR}/opencode-login-link.png" ]] \
        && jq -e --arg reason "${entry#*:}" '.current == false and any(.reasons[]; contains($reason))' "${RECORD}" > /dev/null; then
        _pass "${name}"
    else
        _fail "${name}" "$(grep -E 'browser_suite|picture' <<< "${OUTPUT}"); $(cat "${RECORD}" 2>&1)"
    fi
done
for entry in "failed:no refusal was observed" "took:the server took the task without the password"; do
    FAKE_DELEGATION="${entry%%:*}" _runner run-e2e.sh
    if [[ "${OUTPUT}" == *"FAIL  delegation_refused_without_password: ${entry#*:}"* ]]; then
        _pass "delegation_${entry%%:*}_is_red"
    else
        _fail "delegation_${entry%%:*}_is_red" "$(grep delegation_refused <<< "${OUTPUT}")"
    fi
done

# the lock of a stack is held: no runner of that stack touches it
mkdir -p "${E2E_LOCK_DIR}"
for runner in "${RUNNERS[@]}" images.sh; do
    stack="${STACK_OF[${runner}]:-opencode-image}"
    exec 8> "${E2E_LOCK_DIR}/opencode-e2e-${stack}-${OWNER}.lock"
    flock -n 8
    if [[ "${runner}" == images.sh ]]; then _images; else _runner "${runner}"; fi
    if [[ ${STATUS} -ne 0 ]] && [[ ! -s "${FAKE_DOCKER_LOG}" ]] && [[ "${OUTPUT}" == *"another command of the stack ${stack}"* ]]; then
        _pass "${runner%.sh}_changes_nothing_while_the_lock_is_held"
    else
        _fail "${runner%.sh}_changes_nothing_while_the_lock_is_held" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(_log)"
    fi
    exec 8>&-
done

# the rendered stacks: every service carries the owner label and the label of
# the machine queue, the images under test are the tags of the stack, no helper
# runs as root, and the subnet of the network delegation and the two fixed
# addresses in it come from the prefix of the checkout
EMPTY_ENV="${WORK}/empty.env"
: > "${EMPTY_ENV}"
# rendered.js <rendered JSON> <owner> <stack> <directory of the compose file>:
# prints the findings, separated by "; ". An explicit user decides alone and is
# neither 0, 0:<group>, root nor root:<group>; only a service without one
# inherits the USER of the final stage of the Dockerfile that builds its image,
# inline or from the repository, which is not root either, or runs an image
# under test, whose USER the image contract of tests/images.sh covers.
cat > "${WORK}/rendered.js" << 'NODE'
const fs = require("fs")
const path = require("path")
const [file, owner, stack, directory] = process.argv.slice(2)
const config = JSON.parse(fs.readFileSync(file, "utf8"))
const underTest = [`${stack}:sandbox-${owner}`, `${stack}:gateway-${owner}`]
const root = (user) => /^(root|0)(:.*)?$/.test(user)
// the USER of the final stage, empty where that stage sets none
const finalUser = (text) => {
    let user = ""
    for (const line of text.split("\n")) {
        if (/^\s*FROM\s/i.test(line)) user = ""
        const match = line.match(/^\s*USER\s+(\S+)/i)
        if (match) user = match[1]
    }
    return user
}
const findings = []
// a service that runs an image another service of the stack builds
const builtBy = Object.fromEntries(Object.values(config.services).filter((service) => service.build).map((service) => [service.image, service.build]))
for (const [name, service] of Object.entries(config.services)) {
    if (service.labels?.["claude.machine-run"] !== "probe-run" || service.labels?.["opencode.e2e-owner"] !== owner) findings.push(`${name}: without both labels`)
    if ((service.image ?? "").startsWith("mwaeckerlin/opencode")) findings.push(`${name}: shared tag ${service.image}`)
    if (service.build && !(service.image ?? "").startsWith(`${stack}:`)) findings.push(`${name}: builds ${service.image}, no tag of the stack`)
    if (service.user != null) {
        const user = String(service.user).trim()
        if (user === "" || root(user)) findings.push(`${name}: user «${user}» is root`)
        continue
    }
    if (underTest.includes(service.image)) continue
    const build = builtBy[service.image]
    if (!build) {
        findings.push(`${name}: runs ${service.image} without a user of its own`)
        continue
    }
    let text
    try {
        text = build.dockerfile_inline ?? fs.readFileSync(path.resolve(directory, build.context, build.dockerfile ?? "Dockerfile"), "utf8")
    } catch (error) {
        findings.push(`${name}: the Dockerfile of ${service.image} could not be read: ${error.message}`)
        continue
    }
    const user = finalUser(text)
    if (user === "" || root(user)) findings.push(`${name}: the final stage of the Dockerfile of ${service.image} has USER «${user}»`)
}
// every volume and network carries both labels as well
for (const kind of ["volumes", "networks"]) {
    for (const [name, resource] of Object.entries(config[kind] ?? {})) {
        if (resource.labels?.["claude.machine-run"] !== "probe-run" || resource.labels?.["opencode.e2e-owner"] !== owner) findings.push(`${kind}/${name}: without both labels`)
    }
}
process.stdout.write(findings.join("; "))
NODE
_render() {
    # $1 compose file, $2 stack; prints the rendered configuration as JSON
    env -u COMPOSE_PROJECT_NAME bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; shift 2; "$@"' _ "${ROOT}" "$2" \
        env PACTA_LOCK_HOLDER_MACHINE=probe-run OPENCODE_E2E_ALERT_TOKEN_SHA256=probe OPENCODE_E2E_MCP_GITHUB_TOKEN=probe OPENCODE_E2E_LOGIN_URL=http://probe/login \
        OPENCODE_E2E_GRAFANA_PASSWORD=probe OPENCODE_E2E_SERVER_PASSWORD=probe OPENCODE_E2E_OIDC_CLIENT_SECRET=probe \
        OPENCODE_E2E_OIDC_USER_PASSWORD=probe OPENCODE_E2E_OIDC_COOKIE_SECRET=probe OPENCODE_E2E_AUTHENTIK_SECRET_KEY=probe OPENCODE_E2E_AUTHENTIK_DB_PASSWORD=probe AUTHENTIK_VERSION=probe \
        "${REAL_DOCKER}" compose --env-file "${EMPTY_ENV}" -f "$1" config --format json
}
for entry in "${E2E_FILE}:opencode-e2e" "${OIDC_FILE}:opencode-e2e-oidc"; do
    file="${entry%:*}"
    stack="${entry##*:}"
    name="${file#"${ROOT}"/tests/}"
    name="${name//\//_}"
    if ! _render "${file}" "${stack}" > "${WORK}/rendered.json" 2> "${WORK}/rendered.err"; then
        _fail "${name}_renders" "$(< "${WORK}/rendered.err")"
        continue
    fi
    if ! FINDINGS=$(node "${WORK}/rendered.js" "${WORK}/rendered.json" "${OWNER}" "${stack}" "$(dirname "${file}")"); then
        _fail "${name}_services_carry_owner_and_queue_labels_and_run_unprivileged" "the rendered configuration could not be measured: ${FINDINGS}"
    elif [[ -z "${FINDINGS}" ]]; then
        _pass "${name}_services_carry_owner_and_queue_labels_and_run_unprivileged"
    else
        _fail "${name}_services_carry_owner_and_queue_labels_and_run_unprivileged" "${FINDINGS}"
    fi
    if [[ "${stack}" == opencode-e2e ]]; then
        PREFIX=$(bash -c 'source "$1/tests/stack.sh"; echo "${E2E_DELEGATION_PREFIX}"' _ "${ROOT}")
        ADDRESSES=$(jq -r '[(.networks[] | select(.name | endswith("_delegation")) | .ipam.config[0] | .subnet, .ip_range),
            .services["opencode-vip"].networks.delegation.ipv4_address, (.services["opencode-vip"].extra_hosts | tostring)] | join(" ")' "${WORK}/rendered.json")
        if [[ "${PREFIX}" =~ ^10\.(1[2-9][0-9])\.[0-9]{1,3}$ && "${ADDRESSES}" == "${PREFIX}.0/24 ${PREFIX}.128/25 ${PREFIX}.20 "*"opencode-vip-service"*"${PREFIX}.2\""* ]] \
            && ! grep -q -E '10\.250\.77' "${E2E_FILE}" "${ROOT}/tests/run-e2e.sh"; then
            _pass "delegation_subnet_and_its_addresses_come_from_the_prefix_of_the_checkout"
        else
            _fail "delegation_subnet_and_its_addresses_come_from_the_prefix_of_the_checkout" "prefix ${PREFIX}: ${ADDRESSES}"
        fi
    fi
done

# the Swarm stack: its one service, the daemon, carries both labels; it runs
# privileged and as root, as tests/swarm/docker-compose.yml explains
if _render "${SWARM_FILE}" opencode-swarm > "${WORK}/rendered.json" 2> "${WORK}/rendered.err" \
    && jq -e --arg owner "${OWNER}" '(.services | length == 1) and ([.services[], .volumes[], .networks[]] | length == 3)
        and all(.services[], .volumes[], .networks[]; .labels["claude.machine-run"] == "probe-run" and .labels["opencode.e2e-owner"] == $owner)' "${WORK}/rendered.json" > /dev/null; then
    _pass "swarm_docker-compose.yml_service_volume_and_network_carry_owner_and_queue_labels"
else
    _fail "swarm_docker-compose.yml_service_volume_and_network_carry_owner_and_queue_labels" "$(cat "${WORK}/rendered.err")"
fi

# the user rule on rendered stacks of one service: helper Dockerfiles whose final
# stage runs as 1000:1000, ends with USER root after USER app, or sets no USER
# in its final stage after an earlier stage set one
mkdir -p "${WORK}/helper" "${WORK}/helper-late-root" "${WORK}/helper-stages"
printf 'FROM alpine\nUSER 1000:1000\n' > "${WORK}/helper/Dockerfile"
printf 'FROM alpine\nUSER app\nRUN true\nUSER root\n' > "${WORK}/helper-late-root/Dockerfile"
printf 'FROM alpine AS build\nUSER app\nFROM alpine\nRUN true\n' > "${WORK}/helper-stages/Dockerfile"
HELPER="opencode-e2e:helper-${OWNER}"
UNDER_TEST="opencode-e2e:sandbox-${OWNER}"
for entry in \
    "red|explicit_0:0_over_a_non_root_helper|{\"image\":\"${HELPER}\",\"user\":\"0:0\",\"build\":{\"context\":\"${WORK}/helper\"}}" \
    "red|explicit_root_on_the_image_under_test|{\"image\":\"${UNDER_TEST}\",\"user\":\"root\"}" \
    "red|inline_USER_root:100|{\"image\":\"${HELPER}\",\"build\":{\"context\":\"${WORK}/helper\",\"dockerfile_inline\":\"FROM alpine\\nUSER root:100\\n\"}}" \
    "red|inline_later_final_USER_root|{\"image\":\"${HELPER}\",\"build\":{\"context\":\"${WORK}/helper\",\"dockerfile_inline\":\"FROM alpine\\nUSER app\\nUSER root\\n\"}}" \
    "red|Dockerfile_later_final_USER_root|{\"image\":\"${HELPER}\",\"build\":{\"context\":\"${WORK}/helper-late-root\"}}" \
    "red|Dockerfile_final_stage_without_USER|{\"image\":\"${HELPER}\",\"build\":{\"context\":\"${WORK}/helper-stages\"}}" \
    "red|foreign_image_without_user|{\"image\":\"alpine\"}" \
    "green|explicit_non_root_user|{\"image\":\"alpine\",\"user\":\"1000:1000\"}" \
    "green|explicit_non_root_user_over_a_root_helper|{\"image\":\"${HELPER}\",\"user\":\"app\",\"build\":{\"context\":\"${WORK}/helper-late-root\"}}" \
    "green|inherited_non_root_Dockerfile_USER|{\"image\":\"${HELPER}\",\"build\":{\"context\":\"${WORK}/helper\"}}" \
    "green|inherited_non_root_inline_USER|{\"image\":\"${HELPER}\",\"build\":{\"context\":\"${WORK}/helper\",\"dockerfile_inline\":\"FROM alpine\\nUSER app\\n\"}}" \
    "green|image_under_test_without_user|{\"image\":\"${UNDER_TEST}\"}"; do
    IFS='|' read -r expected name service <<< "${entry}"
    name="user_rule_${name//:/_}_is_${expected}"
    if ! jq -n --arg owner "${OWNER}" --argjson service "${service}" \
            '{services: {probe: ($service + {labels: {"claude.machine-run": "probe-run", "opencode.e2e-owner": $owner}})}}' > "${WORK}/fixture.json" \
        || ! FINDINGS=$(node "${WORK}/rendered.js" "${WORK}/fixture.json" "${OWNER}" opencode-e2e "${WORK}"); then
        _fail "${name}" "no measurement: ${FINDINGS:-}"
    elif [[ ( "${expected}" == red && -n "${FINDINGS}" ) || ( "${expected}" == green && -z "${FINDINGS}" ) ]]; then
        _pass "${name}"
    else
        _fail "${name}" "findings «${FINDINGS}»"
    fi
done

# every Dockerfile of the test stacks ends with a final stage whose USER is not root
_final_user() {
    local line user=""
    while IFS= read -r line; do
        if [[ "${line}" =~ ^[[:space:]]*FROM[[:space:]] ]]; then
            user=""
        elif [[ "${line}" =~ ^[[:space:]]*USER[[:space:]]+([^[:space:]]+) ]]; then
            user="${BASH_REMATCH[1]}"
        fi
    done < "$1"
    printf '%s' "${user}"
}
while IFS= read -r dockerfile; do
    user=$(_final_user "${dockerfile}")
    name="${dockerfile#"${ROOT}"/tests/}"
    if [[ -n "${user}" && "${user}" != root && "${user}" != root:* && "${user}" != 0 && "${user}" != 0:* ]]; then
        _pass "test_image_${name//\//_}_runs_unprivileged"
    else
        _fail "test_image_${name//\//_}_runs_unprivileged" "the final stage has USER «${user}»"
    fi
done < <(find "${ROOT}/tests" -name Dockerfile)

# _second_signal <name> <hang words> [--no-lock] <command>…: TERM reaches the
# command at SIGNAL_FIRST (5 s) while the fake call with the hang words waits
# (FAKE_HANG_SECONDS, 8 s), and its whole process group at SIGNAL_SECOND (12 s)
# while the first removal after that call runs (FAKE_SLOW_SECONDS, 10 s);
# FAKE_HANG and FAKE_SLOW_CLEANUP of the fake. The inner timeout, with
# --foreground, sends the first TERM to the command alone; the outer one owns
# the group and sends the second, as a timeout that has signalled its group
# passes no further signal on. The margins cover a slow start of the command on
# a loaded machine. The case passes when the second TERM changed nothing: the
# removal ran when it came, the lock of the command is held during the removal
# (not checked with --no-lock, for a command without a lock), the removal ends,
# the command ends with 143 after it, and the lock is free afterwards
_second_signal() {
    local name="$1" hang="$2" marks="${WORK}/signal-$1" locks="${WORK}/signal-locks-$1" pid status lock held="" start ended=no
    local first="${SIGNAL_FIRST:-5}" second="${SIGNAL_SECOND:-12}" locking=yes
    shift 2
    if [[ "${1:-}" == --no-lock ]]; then
        locking=""
        shift
    fi
    mkdir -p "${marks}" "${locks}"
    : > "${FAKE_DOCKER_LOG}"
    start=$(date +%s%N)
    (cd "${ROOT}" && exec env FAKE_HANG="${hang}" FAKE_SLOW_CLEANUP="${marks}" E2E_LOCK_DIR="${locks}" \
        timeout --preserve-status -s TERM "${second}" timeout --foreground --preserve-status -s TERM "${first}" "$@") > "${marks}/output" 2>&1 &
    pid=$!
    for _ in $(seq 1 $(( second * 10 ))); do
        [[ -e "${marks}/started" ]] && break
        sleep 0.1
    done
    lock=$(printf '%s\n' "${locks}"/*.lock)
    if [[ -z "${locking}" ]]; then
        held=unchecked
    elif [[ -e "${marks}/started" && ! -e "${marks}/ended" ]] && ! flock -n "${lock}" true; then
        held=yes
    fi
    wait "${pid}"
    status=$?
    [[ -e "${marks}/ended" ]] && ended=yes
    if [[ -n "${held}" && "${ended}" == yes && ${status} -eq 143 ]] \
        && (( $(< "${marks}/started") - start < second * 1000000000 && $(< "${marks}/ended") - start > second * 1000000000 )) \
        && { [[ -z "${locking}" ]] || flock -n "${lock}" true; }; then
        _pass "${name}_ends_its_cleanup_and_keeps_the_lock_through_a_second_signal"
    else
        _fail "${name}_ends_its_cleanup_and_keeps_the_lock_through_a_second_signal" \
            "exit ${status}, lock held during the removal: ${held:-no}, removal ended: ${ended}; $(tail -c 300 "${marks}/output")"
    fi
}
# images.sh while it builds, the image contract while a probe runs with a probe
# container left, and run-oidc-e2e.sh while its stack starts
_second_signal images "build --quiet --file Dockerfile.gateway" bash tests/images.sh run image-contract gateway
_second_signal image-contract "--entrypoint /bin/sh" env FAKE_CHECK_LEFTOVER=one bash tests/images.sh run image-contract gateway
_second_signal run-oidc-e2e "up -d" bash tests/run-oidc-e2e.sh

echo ""
echo "==> Ownership contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
