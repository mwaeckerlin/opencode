#!/usr/bin/env bash
# OIDC sign-in in front of OpenCode: mwaeckerlin/reverse-proxy sends every
# request without a session through an oauth2-proxy to the identity provider
# (OIDC_AUTH), and <host>/alert off keeps the alert relay outside the sign-in,
# where it checks its own token; at the root and below the base path
# /opencode. The stack holds no identity provider, so the test ends where the
# oauth2-proxy sends the browser to it.
#
# Usage: tests/run-oidc-e2e.sh   (builds the images under test; needs
#                                 mwaeckerlin/reverse-proxy with OIDC_AUTH)

set -uo pipefail
# the default webhook payload of the Grafana documentation
GRAFANA_ALERT=$(< "$(dirname "$(dirname "$0")")/base-path/fixtures/grafana-webhook.json")
# the stack belongs to the checkout (tests/stack.sh)
source "$(dirname "$0")/stack.sh"
source "$(dirname "$0")/e2e-common.sh"
cd "$(dirname "$0")/e2e-oidc"
stack_use opencode-e2e-oidc

# the senders hold the token, the sandboxes only its digest
ALERT_TOKEN="e2e-alert-token-of-the-oidc-stack"
OPENCODE_E2E_ALERT_TOKEN_SHA256=$(printf '%s' "${ALERT_TOKEN}" | sha256sum | cut -d ' ' -f 1)
export OPENCODE_E2E_ALERT_TOKEN_SHA256
export OPENCODE_E2E_OIDC_CLIENT_SECRET="e2e-oidc-client-secret-of-the-test-stack"
OPENCODE_E2E_OIDC_COOKIE_SECRET=$(openssl rand -hex 16)
export OPENCODE_E2E_OIDC_COOKIE_SECRET
LOGIN_URL="http://auth.example.com/application/o/authorize"
COMPOSE=(docker compose -f docker-compose.yml)
PASS=0
FAIL=0

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); echo "  FAIL  $1: $2"; }

stack_start
# the stack is removed at the end, also when the run failed; a removal that
# fails fails a successful run
trap stack_exit EXIT

# a request of the browser or of a sender, which reach the reverse proxy alone
client() {
    "${COMPOSE[@]}" exec -T client curl -s -m 30 "$@"
}

echo "==> OpenCode behind the OIDC sign-in of mwaeckerlin/reverse-proxy"
"${COMPOSE[@]}" build opencode-gateway opencode-root || exit 1
"${COMPOSE[@]}" up -d || exit 1
for service in opencode-root opencode-below; do
    wait_healthy "${service}" && _pass "${service}_healthy" || _fail "${service}_healthy" "port 4096 does not answer"
done
# the reverse proxy renders its configuration and generates its DH parameters
# at the start and has no health check; at most 120s for a loaded machine
for _ in $(seq 1 120); do
    [[ "$(client -o /dev/null -w '%{http_code}' http://opencode.example.com:8080/)" != "000" ]] && break
    sleep 1
done

# case: name, public address of the web interface, path of the alert relay
# there, sandbox, path the sandbox reports for its alert relay
for entry in "root http://opencode.example.com:8080 /alert opencode-root /alert" \
        "base_path http://swarm.example.com:8080/opencode /opencode/alert opencode-below /opencode/alert"; do
    read -r name public alert service reported <<< "${entry}"
    host="${public%/opencode}"
    sandbox=$(stack_container "${service}") || _fail "${name}_container" "see above"

    # the page and the API of OpenCode send the browser to the identity
    # provider, with the authorization code flow and PKCE
    SIGN_IN=""
    for target in page=/ api=/session; do
        ANSWER=$(client -o /dev/null -w '%{http_code} %{redirect_url}' "${public}${target#*=}")
        if [[ "${ANSWER}" == "302 ${LOGIN_URL}"* && "${ANSWER}" == *"client_id=opencode"* \
                && "${ANSWER}" == *"response_type=code"* && "${ANSWER}" == *"code_challenge_method=S256"* ]]; then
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
    # stands only after it; at most 300s for a loaded machine
    for _ in $(seq 1 300); do
        LOG=$("${COMPOSE[@]}" logs "${service}")
        grep -q "opencode: alerts on ${reported} go to the session" <<< "${LOG}" && break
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
    elif [[ "$(tail -n 1 <<< "${TAKEN}")" == "200" && -n "${SESSION}" ]] \
            && docker exec "${sandbox}" curl -fsS -m 30 "http://localhost:4096/session/${SESSION}/message" \
            | jq -e '[.[].parts[] | select(.type == "text") | .text | contains("alertname = T2")] | any' > /dev/null; then
        _pass "${name}_alert_with_token_reaches_the_alert_session"
    else
        _fail "${name}_alert_with_token_reaches_the_alert_session" "${TAKEN}"
    fi
done

echo ""
echo "==> OpenCode behind the OIDC sign-in: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    "${COMPOSE[@]}" logs --tail 40 reverse-proxy oauth2-proxy opencode-root opencode-below
    exit 1
fi
