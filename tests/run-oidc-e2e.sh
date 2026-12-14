#!/usr/bin/env bash
# Sign-in at Authentik in front of OpenCode, through two front ends, at the
# root and below the base path /opencode:
#   - mwaeckerlin/reverse-proxy sends every request without a session through
#     an oauth2-proxy to Authentik (OIDC_AUTH), and <host>/alert off keeps the
#     alert relay outside the sign-in;
#   - Traefik asks the embedded Authentik outpost through its forward auth, and
#     routes the alert relay past it.
# The alert relay checks its own token. Chromium and Firefox sign in at
# Authentik and reach the interface and the API of OpenCode without a second
# login, a password prompt or a consent page.
#
# Usage: tests/run-oidc-e2e.sh [reverse-proxy|traefik]
#            starts and checks the front end named, without a name both;
#            builds the images under test, or with E2E_IMAGE tests
#            <E2E_IMAGE>:sandbox and :gateway as they are; needs
#            mwaeckerlin/reverse-proxy with OIDC_AUTH

set -uo pipefail
# the stack belongs to the checkout (tests/stack.sh)
source "$(dirname "$0")/stack.sh"
source "$(dirname "$0")/e2e-common.sh"
case "${1:-}" in
    "") FRONT_ENDS=(reverse-proxy traefik) ;;
    reverse-proxy|traefik) FRONT_ENDS=("$1") ;;
    *) echo "usage: tests/run-oidc-e2e.sh [reverse-proxy|traefik]" >&2; exit 2 ;;
esac
# front <name>: whether the run checks the front end
front() {
    [[ " ${FRONT_ENDS[*]} " == *" $1 "* ]]
}
# one budget for the whole run from its start (tests/e2e-common.sh): every
# wait, the builds and the start of the stack included, ends SUITE_SECONDS
# before its end; the browser suite starts no test in its last TEST_SECONDS
# and ends with the budget. So a stack that does not start, or a suite that
# does not end, fails with its cause before the job does. Each browser test
# ends after TEST_SECONDS less 10 s, although its own limits add up to several
# minutes. TESTS.md, «Pipeline jobs», derives both values from the phases of
# the run.
SUITE_SECONDS=300
TEST_SECONDS=180
job_budget "${SUITE_SECONDS}"
SUITE_UNTIL=$((JOB_UNTIL - TEST_SECONDS))
# Authentik in its newest release: its image carries no tag latest, so the
# version comes from GitHub before anything starts
AUTHENTIK_VERSION=$(python3 "$(dirname "$0")/authentik-release.py") || exit 1
export AUTHENTIK_VERSION
# the default webhook payload of the Grafana documentation
GRAFANA_ALERT=$(< "$(dirname "$(dirname "$0")")/base-path/fixtures/grafana-webhook.json")
cd "$(dirname "$0")/e2e-oidc"
stack_use opencode-e2e-oidc

# the senders hold the token, the sandboxes only its digest
ALERT_TOKEN="e2e-alert-token-of-the-oidc-stack"
OPENCODE_E2E_ALERT_TOKEN_SHA256=$(printf '%s' "${ALERT_TOKEN}" | sha256sum | cut -d ' ' -f 1)
export OPENCODE_E2E_ALERT_TOKEN_SHA256
# the secrets and passwords of Authentik, its database, its test user and the
# client of the oauth2-proxy, made for this run; the oauth2-proxy takes a
# cookie secret of exactly 16, 24 or 32 bytes
OPENCODE_E2E_AUTHENTIK_SECRET_KEY=$(openssl rand -hex 32)
OPENCODE_E2E_AUTHENTIK_DB_PASSWORD=$(openssl rand -hex 16)
OPENCODE_E2E_OIDC_USER_PASSWORD=$(openssl rand -hex 16)
OPENCODE_E2E_OIDC_CLIENT_SECRET=$(openssl rand -hex 24)
OPENCODE_E2E_OIDC_COOKIE_SECRET=$(openssl rand -hex 16)
export OPENCODE_E2E_AUTHENTIK_SECRET_KEY OPENCODE_E2E_AUTHENTIK_DB_PASSWORD OPENCODE_E2E_OIDC_USER_PASSWORD \
    OPENCODE_E2E_OIDC_CLIENT_SECRET OPENCODE_E2E_OIDC_COOKIE_SECRET
# both front ends send a browser without a session here
LOGIN_URL="http://authentik:9000/application/o/authorize/"
# the sandboxes of the stack have no server password; the front process puts
# the password of its start on every request, whatever the client sends
AUTH="opencode:none"
COMPOSE=(docker compose -f docker-compose.yml)
PASS=0
FAIL=0

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); echo "  FAIL  $1: $2"; }
# the services, images and public addresses of the front ends the run checks:
# Authentik and the sandboxes for all, the reverse proxy with its two
# oauth2-proxy services, Traefik with the image E2E_IMAGE_PROXY
SERVICES=(opencode-gateway opencode-root opencode-below authentik-db authentik authentik-worker client browser)
BUILDS=(authentik)
LOGGED=(authentik authentik-worker opencode-root opencode-below)
PUBLIC=()
if front reverse-proxy; then
    SERVICES+=(reverse-proxy oauth2-proxy oauth2-proxy-unverified)
    LOGGED=(reverse-proxy oauth2-proxy oauth2-proxy-unverified "${LOGGED[@]}")
    PUBLIC+=(http://opencode.example.com:8080 http://swarm.example.com:8080/opencode)
fi
if front traefik; then
    SERVICES+=(traefik)
    BUILDS+=(traefik)
    LOGGED=(traefik "${LOGGED[@]}")
    PUBLIC+=(http://traefik.example.com:8080 http://traefik.example.com:8080/opencode)
fi
BUILDS+=(browser)
# the end of the logs of the services, printed when a check failed
failure_logs() {
    service_logs "${LOGGED[@]}"
}

stack_start
# the stack is removed at the end, also when the run failed; a removal that
# fails fails a successful run
trap stack_exit EXIT

# a request of a sender, which reaches the front ends and Authentik alone; it
# ends at the end of the waits of the job budget, after 30s at most
client() {
    waiting "${COMPOSE[@]}" exec -T client curl -s -m "$(time_left 30)" "$@"
}

echo "==> OpenCode behind the sign-in at Authentik ${AUTHENTIK_VERSION}, front ends: ${FRONT_ENDS[*]}"
# the build and the start of the stack, the pull of its images included, end
# with the waits of the job budget; with E2E_IMAGE the images under test are
# built already (tests/stack.sh)
stack_tag_pushed || BUILDS=(opencode-gateway opencode-root "${BUILDS[@]}")
within_the_budget "${JOB_SECONDS}" "the build of the stack" "${COMPOSE[@]}" build "${BUILDS[@]}" || exit 1
echo "==> the build took ${SECONDS} s since the start of the run"
STARTED=${SECONDS}
within_the_budget "${JOB_SECONDS}" "the start of the stack" "${COMPOSE[@]}" up -d "${SERVICES[@]}" || exit 1
for service in opencode-root opencode-below; do
    wait_healthy "${service}" && _pass "${service}_healthy" || _fail "${service}_healthy" "port 4096 does not answer"
done
# Authentik migrates its database at the first start, the worker applies the
# blueprint after it, and the oauth2-proxy and the embedded outpost then send
# a browser without a session to Authentik. A page that answers 200 needs no
# sign-in at all, which the checks below report at once.
NOT_READY=""
for public in "${PUBLIC[@]}"; do
    while :; do
        READY=$(client -o /dev/null -w '%{http_code} %{redirect_url}' "${public}/")
        [[ "${READY}" == "302 ${LOGIN_URL}"* || "${READY}" == "200 "* ]] && break
        within_budget || break
        sleep 2
    done
    [[ "${READY}" == "302 ${LOGIN_URL}"* || "${READY}" == "200 "* ]] || NOT_READY+=" ${public}/ answered «${READY}»;"
done
if [[ -z "${NOT_READY}" ]]; then
    _pass "sign_in_ready_within_the_job_budget"
else
    _fail "sign_in_ready_within_the_job_budget" "not ready within OPENCODE_E2E_JOB_SECONDS=${JOB_SECONDS}:${NOT_READY}"
fi
# the first start of Authentik, its migrations and its blueprint included
echo "==> the sign-in was ready $((SECONDS - STARTED)) s after the start of the stack"
CASES=${SECONDS}

# case: name, front end (reverse-proxy or traefik), public address of the web
# interface, path of the alert relay there, sandbox, path the sandbox reports
# for its alert relay
for entry in "root reverse-proxy http://opencode.example.com:8080 /alert opencode-root /alert" \
        "base_path reverse-proxy http://swarm.example.com:8080/opencode /opencode/alert opencode-below /opencode/alert" \
        "forward_auth_root traefik http://traefik.example.com:8080 /alert opencode-root /alert" \
        "forward_auth_base_path traefik http://traefik.example.com:8080/opencode /opencode/alert opencode-below /opencode/alert"; do
    read -r name front public alert service reported <<< "${entry}"
    front "${front}" || continue
    job_checkpoint "the case ${name}"
    host="${public%/opencode}"
    sandbox=$(stack_container "${service}") || _fail "${name}_container" "see above"

    # the page and the API of OpenCode send the browser to Authentik with the
    # authorization code flow: the oauth2-proxy as its client opencode, with
    # PKCE; the outpost with its own callback and no code_challenge (TESTS.md)
    SIGN_IN=""
    for target in page=/ api=/api/session; do
        ANSWER=$(client -o /dev/null -w '%{http_code} %{redirect_url}' "${public}${target#*=}")
        if [[ "${front}" == reverse-proxy ]]; then
            [[ "${ANSWER}" == *"client_id=opencode&"* && "${ANSWER}" == *"code_challenge_method=S256"* ]]
        else
            [[ "${ANSWER}" == *"outpost.goauthentik.io"* ]]
        fi
        FORM=$?
        if [[ ${FORM} -eq 0 && "${ANSWER}" == "302 ${LOGIN_URL}"* && "${ANSWER}" == *"response_type=code"* ]]; then
            _pass "${name}_${target%%=*}_needs_the_sign_in"
            [[ "${target}" == page=/ ]] && SIGN_IN=yes
        else
            _fail "${name}_${target%%=*}_needs_the_sign_in" "${ANSWER}"
        fi
    done
    # the alert checks below count only on a host whose page needs the
    # sign-in, since without one every path answers without a sign-in anyway
    NO_SIGN_IN_ON_THE_HOST="the page of the host needs no sign-in"

    # OpenCode answers its first session request late, and the alert session
    # stands only after it
    while :; do
        LOG=$(waiting "${COMPOSE[@]}" logs "${service}")
        grep -q "opencode: alerts on ${reported} go to the session" <<< "${LOG}" && break
        within_budget || break
        sleep 1
    done

    # the alert relay answers on the address the senders use, without a
    # sign-in: OpenCode itself refuses an alert without its token
    HEAD=$(client -o /dev/null -D - -X POST -H "Content-Type: application/json" --data-binary "${GRAFANA_ALERT}" "${host}${alert}")
    if [[ -z "${SIGN_IN}" ]]; then
        _fail "${name}_alert_without_token_refused_by_the_relay" "${NO_SIGN_IN_ON_THE_HOST}"
    elif grep -q "^HTTP/[0-9.]* 401" <<< "${HEAD}" && grep -qi '^www-authenticate: Bearer realm="opencode-alerts"' <<< "${HEAD}"; then
        _pass "${name}_alert_without_token_refused_by_the_relay"
    else
        _fail "${name}_alert_without_token_refused_by_the_relay" "$(head -n 12 <<< "${HEAD}")"
    fi

    # with its token the alert reaches the alert session, without a sign-in
    TAKEN=$(client -w '\n%{http_code}' -X POST -H "Content-Type: application/json" \
        -H "Authorization: Bearer ${ALERT_TOKEN}" --data-binary "${GRAFANA_ALERT}" "${host}${alert}")
    SESSION=$(sed '$d' <<< "${TAKEN}" | jq -r '.session // empty' 2> /dev/null)
    if [[ -z "${SIGN_IN}" ]]; then
        _fail "${name}_alert_with_token_reaches_the_alert_session" "${NO_SIGN_IN_ON_THE_HOST}"
    elif [[ "$(tail -n 1 <<< "${TAKEN}")" == "200" && -n "${SESSION}" ]] && session_says "${sandbox}" "${SESSION}" "alertname = T2"; then
        _pass "${name}_alert_with_token_reaches_the_alert_session"
    else
        _fail "${name}_alert_with_token_reaches_the_alert_session" "${TAKEN}"
    fi
done

echo "==> the cases of the alert relay took $((SECONDS - CASES)) s"
SUITE=${SECONDS}

# Chromium and Firefox sign in at Authentik and use OpenCode through the front
# ends of the run at the root and below the base path, with no second login
# (tests/e2e-oidc/browser); the tests of the forward auth carry forward_auth in
# their name, oauth2-proxy-unverified stands behind the reverse proxy
SELECTION=(test_sign_in.py)
front reverse-proxy && SELECTION+=(test_oauth2_proxy_settings.py)
[[ ${#FRONT_ENDS[@]} -eq 1 ]] && front reverse-proxy && SELECTION+=(-k "not forward_auth")
[[ ${#FRONT_ENDS[@]} -eq 1 ]] && front traefik && SELECTION+=(-k forward_auth)
READY_SECONDS=$((WAIT_UNTIL - SECONDS))
[[ ${READY_SECONDS} -gt 0 ]] || READY_SECONDS=0
SUITE_LEFT=$((SUITE_UNTIL - SECONDS))
[[ ${SUITE_LEFT} -gt 0 ]] || SUITE_LEFT=0
JOB_LEFT=$((JOB_UNTIL - SECONDS))
[[ ${JOB_LEFT} -gt 0 ]] || JOB_LEFT=1
# pytest ends 15 s before the budget with INT inside the container, so it
# prints the summary of its tests, and gets KILL 5 s later; the timeout around
# docker compose exec ends the call with the budget where that does not work,
# with KILL 10 s later; each test ends after TEST_LIMIT_SECONDS
# (tests/e2e/browser/time_limit.py), 25 s less than TEST_SECONDS, so a test
# that starts at the end of SUITE_SECONDS reaches its limit 10 s before the INT
SUITE_END=$((JOB_LEFT - 15))
[[ ${SUITE_END} -gt 0 ]] || SUITE_END=1
timeout -k 10 --foreground "${JOB_LEFT}" "${COMPOSE[@]}" exec -T -e ENGINES=chromium,firefox -e READY_SECONDS="${READY_SECONDS}" \
    -e SUITE_SECONDS="${SUITE_LEFT}" -e JOB_SECONDS="${JOB_SECONDS}" -e TEST_LIMIT_SECONDS=$((TEST_SECONDS - 25)) \
    -e FRONT_ENDS="${FRONT_ENDS[*]}" browser \
    timeout -s INT -k 5 "${SUITE_END}" /opt/venv/bin/pytest -v --tb=short -W error -p no:cacheprovider "${SELECTION[@]}"
case $? in
    0) _pass "browser_signs_in_at_the_identity_provider_alone" ;;
    124|137) _fail "browser_signs_in_at_the_identity_provider_alone" "the browser suite did not end within OPENCODE_E2E_JOB_SECONDS=${JOB_SECONDS}" ;;
    *) _fail "browser_signs_in_at_the_identity_provider_alone" "see the pytest output above" ;;
esac
echo "==> the browser suite took $((SECONDS - SUITE)) s"
# the cause of the refusal at the callback of oauth2-proxy-unverified, which
# its error page does not show: the email of Authentik counts as not verified
if front reverse-proxy; then
    # after a suite that ended inside the budget, with a bound of its own like
    # service_logs, so a suite that ends in the last seconds still gets this
    # check
    if [[ ${SECONDS} -ge ${JOB_UNTIL} ]]; then
        _fail "sign_in_without_unverified_email_allowed_refused_for_the_email" "OPENCODE_E2E_JOB_SECONDS=${JOB_SECONDS} was spent before the check"
    elif REFUSED=$(timeout -k 5 --foreground 15 "${COMPOSE[@]}" logs oauth2-proxy-unverified) \
        && grep -q "email in id_token (developer@[^)]*) isn't verified" <<< "${REFUSED}"; then
        _pass "sign_in_without_unverified_email_allowed_refused_for_the_email"
    else
        _fail "sign_in_without_unverified_email_allowed_refused_for_the_email" "$(tail -n 5 <<< "${REFUSED}")"
    fi
fi

echo ""
echo "==> OpenCode behind the sign-in at Authentik: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    failure_logs
    exit 1
fi
