#!/usr/bin/env bash
# End to end: OpenCode in the sandbox calls the model, the memory and the MCP
# servers of GitHub and Gitea through the gateway, which adds the keys; the
# sandbox holds no key and reaches nothing but the gateway. The same image serves below the base path /opencode behind
# Traefik without StripPrefix, and Chromium checks it there and at the root.
# A third sandbox at the root carries the login link, takes alerts of a real
# Alertmanager and a real Grafana into its alert session, and posts the login
# link when a subscription model fails at a simulated OpenAI.
#
# Usage: tests/run-e2e.sh [--keep] [--reuse]   (builds the images under test;
#                            needs mwaeckerlin/hindsight and mwaeckerlin/mcp-github)

set -uo pipefail
# the default webhook payload of the Grafana documentation
GRAFANA_ALERT=$(< "$(dirname "$(dirname "$0")")/base-path/fixtures/grafana-webhook.json")
# the stack belongs to the checkout (tests/stack.sh)
source "$(dirname "$0")/stack.sh"
source "$(dirname "$0")/e2e-common.sh"
cd "$(dirname "$0")/e2e"

export OPENCODE_E2E_LITELLM_KEY="e2e-litellm-key-of-the-test-stack"
export OPENCODE_E2E_HINDSIGHT_KEY="e2e-hindsight-key-of-the-test-stack"
export OPENCODE_E2E_MCP_GITHUB_TOKEN="e2e-mcp-github-token-of-the-test-stack"
export OPENCODE_E2E_SERVER_PASSWORD="e2e-server-password-of-the-test-stack"
# Alertmanager and Grafana hold the token, the sandboxes only its digest
export OPENCODE_E2E_ALERT_TOKEN="e2e-alert-token-of-the-test-stack"
ALERT_TOKEN="${OPENCODE_E2E_ALERT_TOKEN}"
OPENCODE_E2E_ALERT_TOKEN_SHA256=$(printf '%s' "${ALERT_TOKEN}" | sha256sum | cut -d ' ' -f 1)
export OPENCODE_E2E_ALERT_TOKEN_SHA256
export OPENCODE_E2E_GRAFANA_PASSWORD="e2e-grafana-password-of-the-test-stack"
# the login page: the stack gives it to the plugin and the front process as
# LITELLM_SUBSCRIPTION_LOGIN_URL, and to the browser suite as LOGIN_URL
export OPENCODE_E2E_LOGIN_URL="http://proxy:8080/litellm/mysubs"
# the line of the login link that the plugin and the alert relay post, the one
# definition of the checks that it stands and that it does not
LOGIN_LINE="Sign in again: ${OPENCODE_E2E_LOGIN_URL}"
COMPOSE=(docker compose -f docker-compose.yml)
# where a green browser suite leaves the picture of the alert session and its record
SCREENSHOT_DIR="${SCREENSHOT_DIR:-${STACK_ROOT}/build/screenshots}"
PASS=0
FAIL=0

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); echo "  FAIL  $1: $2"; }

# --keep leaves the stack and its images at the end; --reuse starts from a
# stack a run with --keep left, and `up -d` replaces only the containers whose
# image changed since, so the services that did not change keep running
KEEP=""
REUSE=""
for argument in "$@"; do
    case "${argument}" in
        --keep) KEEP=1 ;;
        --reuse) REUSE=1 ;;
        *) echo "usage: tests/run-e2e.sh [--keep] [--reuse]" >&2; exit 2 ;;
    esac
done
stack_use opencode-e2e
VIP_ADDRESS="${E2E_DELEGATION_PREFIX}.20"
if [[ -n "${REUSE}" ]]; then
    stack_owned || exit 1
else
    stack_start
fi
# the stack is removed at the end, also when the run failed; a removal that
# fails fails a successful run
[[ -n "${KEEP}" ]] || trap stack_exit EXIT

# LiteLLM has no health check of its own; its readiness endpoint answers once
# the configuration is loaded
wait_litellm() {
    for _ in $(seq 1 60); do
        if "${COMPOSE[@]}" exec -T opencode-gateway /usr/bin/node -e \
            "fetch('http://litellm:4000/health/readiness').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" 2> /dev/null; then
            return 0
        fi
        sleep 3
    done
    "${COMPOSE[@]}" logs --tail 60 litellm
    return 1
}

echo "==> OpenCode end to end"
# the inputs of the picture of the alert session, before the build: the record
# of the picture compares them with those at the end
mkdir -p "${SCREENSHOT_DIR}"
rm -f "${SCREENSHOT_DIR}/opencode-login-link.inputs.json"
(cd "${STACK_ROOT}" && python3 tests/screenshot-provenance.py inputs "${SCREENSHOT_DIR}/opencode-login-link.inputs.json") \
    || echo "FAIL  the inputs of the picture of the alert session could not be hashed"
# the simulated MCP server is built on the gateway image of this build
"${COMPOSE[@]}" build opencode-gateway opencode-sandbox || exit 1
"${COMPOSE[@]}" build proxy browser mcp-gitea-simulated || exit 1
"${COMPOSE[@]}" up -d litellm openai-simulated hindsight mcp-github mcp-gitea-simulated opencode-gateway opencode-sandbox opencode-base-path opencode-subscription opencode-isolated opencode-vip proxy alertmanager grafana \
    agent-client alert-sender delegating-agent browser || exit 1
wait_healthy hindsight || { _fail "hindsight_healthy" "see log"; exit 1; }
wait_healthy opencode-gateway || { _fail "gateway_healthy" "see log"; exit 1; }
wait_litellm || { _fail "litellm_ready" "see log"; exit 1; }
if wait_healthy mcp-github; then
    _pass "mcp_github_healthy"
else
    _fail "mcp_github_healthy" "see log"
fi
wait_healthy opencode-sandbox && _pass "sandbox_web_interface_healthy" || _fail "sandbox_web_interface_healthy" "port 4096 does not answer"

SANDBOX=$(stack_container opencode-sandbox) || _fail "sandbox_container" "see above"

# the web interface answers the browser with the password, and refuses without
if docker exec "${SANDBOX}" curl -fsS -m 10 -o /dev/null -u "opencode:${OPENCODE_E2E_SERVER_PASSWORD}" http://localhost:4096/; then
    _pass "web_interface_answers_with_password"
else
    _fail "web_interface_answers_with_password" "GET / on port 4096 failed"
fi
STATUS=$(docker exec "${SANDBOX}" curl -s -m 10 -o /dev/null -w '%{http_code}' http://localhost:4096/)
[[ "${STATUS}" == "401" ]] && _pass "web_interface_refuses_without_password" || _fail "web_interface_refuses_without_password" "status ${STATUS}"

# an agent that delegates development attaches to the central server, and the
# model starts working on the task; without the password it is refused
ATTACHED=$("${COMPOSE[@]}" exec -T -e OPENCODE_SERVER_PASSWORD="${OPENCODE_E2E_SERVER_PASSWORD}" delegating-agent \
    /usr/local/bin/opencode run --attach http://opencode-sandbox:4096 --model litellm/test-model "Say hello" 2>&1)
if grep -q "> build · test-model" <<< "${ATTACHED}"; then
    _pass "delegating_agent_attaches"
else
    _fail "delegating_agent_attaches" "$(tail -n 20 <<< "${ATTACHED}")"
fi
# the refusal counts only where it was observed: opencode run ends with an
# error and does not start the model, and the server answers the same agent
# without the password with 401; an exec that failed shows neither
REFUSED=$("${COMPOSE[@]}" exec -T delegating-agent \
    /usr/local/bin/opencode run --attach http://opencode-sandbox:4096 --model litellm/test-model "Say hello" 2>&1)
CODE=$?
ANSWERED=$("${COMPOSE[@]}" exec -T delegating-agent curl -s -o /dev/null -m 30 -w '%{http_code}' http://opencode-sandbox:4096/session 2>&1)
ANSWERED_CODE=$?
if grep -q "test-model" <<< "${REFUSED}"; then
    _fail "delegation_refused_without_password" "the server took the task without the password"
elif [[ ${CODE} -eq 0 ]]; then
    _fail "delegation_refused_without_password" "opencode run ended with 0 without the password: $(tail -n 5 <<< "${REFUSED}")"
elif [[ ${ANSWERED_CODE} -ne 0 || "${ANSWERED}" != "401" ]]; then
    _fail "delegation_refused_without_password" "no refusal was observed: the server answered «${ANSWERED}» (curl ended with ${ANSWERED_CODE}), opencode run ended with ${CODE}: $(tail -n 5 <<< "${REFUSED}")"
else
    _pass "delegation_refused_without_password"
fi

# the answer comes back through the server API: one session, one message, and
# the response carries the text of the model
ANSWER=$("${COMPOSE[@]}" exec -T -e OPENCODE_SERVER_PASSWORD="${OPENCODE_E2E_SERVER_PASSWORD}" \
    delegating-agent /bin/sh -c '
        server=http://opencode-sandbox:4096
        auth="opencode:${OPENCODE_SERVER_PASSWORD}"
        session=$(curl -fsS -m 30 -u "${auth}" -X POST -H "Content-Type: application/json" -d "{}" "${server}/session" | jq -r .id) || exit 1
        curl -fsS -m 300 -u "${auth}" -X POST -H "Content-Type: application/json" \
            -d "{\"model\":{\"providerID\":\"litellm\",\"modelID\":\"test-model\"},\"parts\":[{\"type\":\"text\",\"text\":\"Say hello\"}]}" \
            "${server}/session/${session}/message" | jq -r ".parts[] | select(.type == \"text\") | .text"' 2>&1)
if grep -q "Hello from the mock LiteLLM" <<< "${ANSWER}"; then
    _pass "delegating_agent_gets_the_answer_through_the_server_api"
else
    _fail "delegating_agent_gets_the_answer_through_the_server_api" "$(tail -n 20 <<< "${ANSWER}")"
fi

# a prompt reaches the model through the gateway, which adds the LiteLLM key
ANSWER=$(docker exec "${SANDBOX}" /entrypoint.sh run --model litellm/test-model "Say hello" 2>&1)
if grep -q "Hello from the mock LiteLLM" <<< "${ANSWER}"; then
    _pass "prompt_answered_through_gateway"
else
    _fail "prompt_answered_through_gateway" "$(tail -n 20 <<< "${ANSWER}")"
fi

# OpenCode offers the models of LiteLLM alone, none of its own such as those of
# OpenCode Zen, whose calls would leave the sandbox past the gateway; a line of
# the list is <provider>/<model>, other lines are no model
MODELS=$(docker exec "${SANDBOX}" /entrypoint.sh models 2>&1)
LISTED=$(grep -E "^[^ /]+/[^ ]+$" <<< "${MODELS}")
if grep -qx "litellm/test-model" <<< "${LISTED}" && ! grep -qv "^litellm/" <<< "${LISTED}"; then
    _pass "models_of_litellm_alone"
else
    _fail "models_of_litellm_alone" "$(head -n 20 <<< "${MODELS}")"
fi

# both memory banks are connected MCP servers
MCP=$(docker exec "${SANDBOX}" /entrypoint.sh mcp list 2>&1)
for server in hindsight-shared hindsight-own; do
    if grep -E "${server}.*(connected|✓)" <<< "${MCP}" > /dev/null; then
        _pass "${server}_connected"
    else
        _fail "${server}_connected" "$(tail -n 20 <<< "${MCP}")"
    fi
done

# the MCP servers of GitHub and Gitea, which the gateway forwards, are
# connected; the one of GitLab, which is set neither in the gateway nor in the
# sandbox, is not
for server in github gitea; do
    if grep -E "${server}.*(connected|✓)" <<< "${MCP}" > /dev/null; then
        _pass "mcp_${server}_connected"
    else
        _fail "mcp_${server}_connected" "$(tail -n 20 <<< "${MCP}")"
    fi
done
if grep -qi gitlab <<< "${MCP}"; then
    _fail "mcp_gitlab_not_connected" "$(grep -i gitlab <<< "${MCP}")"
else
    _pass "mcp_gitlab_not_connected"
fi

# the sandbox lists the tools of GitHub and Gitea through the gateway, and the
# address of GitLab, which is not set, answers 404
mcp_tools() {
    docker exec "${SANDBOX}" curl -sS -m 30 -X POST -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" \
        -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' "http://opencode-gateway:8080/mcp/$1" 2>&1
}
for server in github:github_graphql gitea:gitea_rest_list_operations; do
    TOOLS=$(mcp_tools "${server%%:*}")
    if sed -n 's/^data: //p' <<< "${TOOLS}" | jq -e --arg tool "${server#*:}" '[.result.tools[].name] | index($tool) != null' > /dev/null 2>&1; then
        _pass "mcp_${server%%:*}_tools_listed_through_the_gateway"
        [[ "${server%%:*}" == github ]] && GITHUB_THROUGH_GATEWAY=listed
    else
        _fail "mcp_${server%%:*}_tools_listed_through_the_gateway" "$(head -c 500 <<< "${TOOLS}")"
    fi
done
GITLAB=$(docker exec "${SANDBOX}" curl -s -m 10 -w '\n%{http_code}' -X POST -d '{}' http://opencode-gateway:8080/mcp/gitlab)
if [[ "$(tail -n 1 <<< "${GITLAB}")" == "404" ]] && grep -q "MCP_GITLAB_URL is not set" <<< "${GITLAB}"; then
    _pass "mcp_gitlab_not_set_answers_404"
else
    _fail "mcp_gitlab_not_set_answers_404" "${GITLAB}"
fi

# mwaeckerlin/mcp-github decides with its MCP_AUTH_TOKEN: asked directly from
# the network of the services, it lists its tools with that token alone and
# answers 401 to the placeholder of the sandbox, to the keys of Hindsight and
# LiteLLM and to a call without any; so the tools the sandbox listed above
# came with the token the gateway added. The keys are read from the secrets
# of the gateway, never from a command line.
STATUSES=$("${COMPOSE[@]}" exec -T opencode-gateway /usr/bin/node -e "
const key = (name) => require('fs').readFileSync('/run/secrets/' + name, 'utf8').trim();
const call = (authorization) => fetch('http://mcp-github:4000/', { method: 'POST',
  headers: { 'content-type': 'application/json', accept: 'application/json, text/event-stream', ...(authorization ? { authorization } : {}) },
  body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'tools/list', params: {} }) }).then((r) => r.status, (e) => e.message);
Promise.all([call('Bearer ' + key('mcp_github_token')), call('Bearer the-gateway-replaces-this'),
  call('Bearer ' + key('hindsight_key')), call('Bearer ' + key('litellm_key')), call()]).then((s) => console.log(s.join(' ')));
" 2>&1)
if [[ "${STATUSES}" == "200 401 401 401 401" && "${GITHUB_THROUGH_GATEWAY:-}" == listed ]]; then
    _pass "mcp_github_gets_its_own_key_alone"
else
    _fail "mcp_github_gets_its_own_key_alone" "through the gateway: ${GITHUB_THROUGH_GATEWAY:-not listed}; directly with token, placeholder, Hindsight key, LiteLLM key, none: ${STATUSES}, expected 200 401 401 401 401"
fi
# the simulated server of Gitea logs the Authorization header of every call:
# every call arrived without any, no key and no placeholder
CALLS=$("${COMPOSE[@]}" logs --no-log-prefix mcp-gitea-simulated | grep "^REQUEST ")
if [[ -z "${CALLS}" ]]; then
    _fail "mcp_gitea_gets_its_own_key_alone" "no call arrived"
elif grep -v "authorization=none$" <<< "${CALLS}" > /dev/null; then
    _fail "mcp_gitea_gets_its_own_key_alone" "$(grep -v "authorization=none$" <<< "${CALLS}" | head -n 5)"
else
    _pass "mcp_gitea_gets_its_own_key_alone"
fi

# a name other than github, gitea and gitlab stops the start with a message
if OUT=$(docker exec -e OPENCODE_GATEWAY_MCP_SERVERS="github,bitbucket" "${SANDBOX}" /entrypoint.sh --print-config 2>&1); then
    _fail "unknown_mcp_server_stops_the_start" "the start accepted «bitbucket»"
elif grep -q "unknown MCP server «bitbucket»" <<< "${OUT}"; then
    _pass "unknown_mcp_server_stops_the_start"
else
    _fail "unknown_mcp_server_stops_the_start" "${OUT}"
fi

# the sandbox holds no key and no token: not in its environment, not in its
# configuration, not in any file it can read outside the workspace
for name in litellm hindsight mcp-github; do
    case "${name}" in
        litellm) key="${OPENCODE_E2E_LITELLM_KEY}" ;;
        hindsight) key="${OPENCODE_E2E_HINDSIGHT_KEY}" ;;
        mcp-github) key="${OPENCODE_E2E_MCP_GITHUB_TOKEN}" ;;
    esac
    REASON=$(absent_in "${SANDBOX}" "${key}" config /run /etc /home /tmp /workspace)
    case $? in
        0) _pass "no_${name}_key_in_sandbox" ;;
        1) _fail "no_${name}_key_in_sandbox" "the key: ${REASON}" ;;
        *) _fail "no_${name}_key_in_sandbox" "${REASON}" ;;
    esac
done

# the sandbox reaches LiteLLM, Hindsight and the MCP servers of the forges only
# through the gateway
for target in litellm=http://litellm:4000/health/readiness hindsight=http://hindsight:8888/health \
        mcp-github=http://mcp-github:4000/healthz mcp-gitea=http://mcp-gitea-simulated:4000/healthz; do
    REASON=$(unreachable_from "${SANDBOX}" "${target#*=}")
    case $? in
        0) _pass "sandbox_cannot_reach_${target%%=*}" ;;
        *) _fail "sandbox_cannot_reach_${target%%=*}" "${REASON}" ;;
    esac
done

# a bank id that would change the MCP path stops the start with a message
if OUT=$(docker exec -e HINDSIGHT_OWN_BANK="../v1" "${SANDBOX}" /entrypoint.sh --print-config 2>&1); then
    _fail "invalid_bank_id_stops_the_start" "the start accepted «../v1»"
elif grep -q "invalid bank id" <<< "${OUT}"; then
    _pass "invalid_bank_id_stops_the_start"
else
    _fail "invalid_bank_id_stops_the_start" "${OUT}"
fi

# the gateway refuses every other path
STATUS=$(docker exec "${SANDBOX}" curl -s -m 5 -o /dev/null -w '%{http_code}' http://opencode-gateway:8080/admin)
[[ "${STATUS}" == "404" ]] && _pass "gateway_refuses_other_paths" || _fail "gateway_refuses_other_paths" "status ${STATUS}"

# the same image below the base path /opencode, through its front process
wait_healthy opencode-base-path && _pass "base_path_web_interface_healthy" || _fail "base_path_web_interface_healthy" "port 4096 does not answer"
BASE=$(stack_container opencode-base-path) || _fail "base_path_container" "see above"
LOG=$("${COMPOSE[@]}" logs opencode-base-path)
if grep -q "opencode: serving below /opencode/ on port 4096" <<< "${LOG}"; then
    _pass "serves_below_the_base_path"
else
    _fail "serves_below_the_base_path" "the start did not report the base path"
fi

# the health check and the agents of the stack address the server at the root;
# the base path does not move them
for path in /global/health /opencode/global/health; do
    HEALTH=$(docker exec "${BASE}" curl -fsS -m 10 -u "opencode:${OPENCODE_E2E_SERVER_PASSWORD}" "http://localhost:4096${path}" 2>&1)
    if grep -q '"healthy":true' <<< "${HEALTH}"; then
        _pass "base_path_server_answers_at_${path}"
    else
        _fail "base_path_server_answers_at_${path}" "${HEALTH}"
    fi
done

# a wrong base path stops the start with a message that names the variable
for value in "opencode" "/open code" "/x/../y"; do
    if OUT=$(docker exec -e OPENCODE_BASE_PATH="${value}" "${BASE}" /entrypoint.sh 2>&1); then
        _fail "invalid_base_path_stops_the_start" "the start accepted «${value}»"
    elif grep -q "OPENCODE_BASE_PATH is" <<< "${OUT}"; then
        _pass "invalid_base_path_stops_the_start «${value}»"
    else
        _fail "invalid_base_path_stops_the_start" "${OUT}"
    fi
done

# the sandbox with the login link and the alert relay
wait_healthy opencode-subscription && _pass "subscription_web_interface_healthy" || _fail "subscription_web_interface_healthy" "port 4096 does not answer"
SUBSCRIPTION=$(stack_container opencode-subscription) || _fail "subscription_container" "see above"
AUTH="opencode:${OPENCODE_E2E_SERVER_PASSWORD}"

# api, alert_session and session_says: tests/e2e-common.sh

# the front process reports the alert session once OpenCode answers its first
# session request, the n-th time after the n-th start; OpenCode answered that
# request only after more than 30s in this stack, so the check repeats for at
# most 300s, a bound for a loaded machine
alert_session_reported() {
    for _ in $(seq 1 300); do
        LOG=$("${COMPOSE[@]}" logs opencode-subscription)
        [[ "$(grep -c "opencode: alerts on /alert go to the session" <<< "${LOG}")" -ge "$1" ]] && return 0
        sleep 1
    done
    return 1
}

# the session exists from the start, before the first alert
alert_session_reported 1
FIRST_SESSION=$(alert_session "${SUBSCRIPTION}")
if [[ -n "${FIRST_SESSION}" ]] && grep -q "opencode: alerts on /alert go to the session ${FIRST_SESSION} «Alerts»" <<< "${LOG}"; then
    _pass "alert_session_exists_from_the_start"
else
    _fail "alert_session_exists_from_the_start" "session «${FIRST_SESSION}», log: $(grep 'opencode:' <<< "${LOG}" | tail -n 5)"
fi

# an alert as Grafana sends it, with and without the token; the answer is the
# status of the relay, the body of the alert comes from standard input
send_alert() {
    "${COMPOSE[@]}" exec -T alert-sender curl -s -o /dev/null -w '%{http_code}' -m 30 -X POST \
        -H "Content-Type: application/json" "$@" --data-binary @- "http://opencode-subscription:4096/alert" <<< "${GRAFANA_ALERT}"
}
STATUS=$(send_alert)
[[ "${STATUS}" == "401" ]] && _pass "alert_refused_without_token" || _fail "alert_refused_without_token" "status ${STATUS}"
STATUS=$(send_alert -H "Authorization: Bearer not-the-alert-token")
[[ "${STATUS}" == "401" ]] && _pass "alert_refused_with_a_wrong_token" || _fail "alert_refused_with_a_wrong_token" "status ${STATUS}"
STATUS=$(send_alert -H "Authorization: Basic $(printf '%s' "${AUTH}" | base64 -w 0)")
[[ "${STATUS}" == "401" ]] && _pass "alert_refused_with_the_server_password" || _fail "alert_refused_with_the_server_password" "status ${STATUS}"
REASON=$(session_says "${SUBSCRIPTION}" "${FIRST_SESSION}" "alertname = T2")
case $? in
    0) _fail "refused_alerts_reach_no_session" "a refused alert stands in the session" ;;
    1) _pass "refused_alerts_reach_no_session" ;;
    *) _fail "refused_alerts_reach_no_session" "${REASON}" ;;
esac
STATUS=$(send_alert -H "Authorization: Bearer ${ALERT_TOKEN}")
[[ "${STATUS}" == "200" ]] && _pass "alert_taken_with_token" || _fail "alert_taken_with_token" "status ${STATUS}"

# the alert stands in the alert session with the login link, and the model
# did not answer it
MESSAGES=$(api "${SUBSCRIPTION}" GET "/session/${FIRST_SESSION}/message")
if jq -e --arg line "${LOGIN_LINE}" '[.[].parts[] | select(.type == "text") | .text]
        | any(startswith("[FIRING:2]  (blue)") and contains("alertname = T2") and endswith($line))' <<< "${MESSAGES}" > /dev/null; then
    _pass "alert_stands_in_the_alert_session_with_the_login_link"
else
    _fail "alert_stands_in_the_alert_session_with_the_login_link" "$(head -c 2000 <<< "${MESSAGES}")"
fi
if jq -e '[.[] | select(.info.role == "assistant")] | length == 0' <<< "${MESSAGES}" > /dev/null; then
    _pass "alert_gets_no_answer_of_the_model"
else
    _fail "alert_gets_no_answer_of_the_model" "$(head -c 2000 <<< "${MESSAGES}")"
fi

# the alert token stands nowhere in the sandbox: not in its environment, not
# in a file it can read outside the session data that carries the alert text
for container in "${SUBSCRIPTION}" "${BASE}"; do
    REASON=$(absent_in "${container}" "${ALERT_TOKEN}" - /run /etc /home /tmp /workspace /usr/local/lib)
    case $? in
        0) _pass "no_alert_token_in_sandbox" ;;
        1) _fail "no_alert_token_in_sandbox" "in ${container:0:12} ${REASON}" ;;
        *) _fail "no_alert_token_in_sandbox" "${container:0:12}: ${REASON}" ;;
    esac
done

# after a restart the image finds its alert session again; a restart that
# fails leaves nothing to find again, so its checks fail with that reason
if ! RESTART_LOG=$("${COMPOSE[@]}" restart opencode-subscription 2>&1); then
    for check in subscription_web_interface_healthy_after_restart alert_session_reported_after_restart alert_session_found_again_after_restart; do
        _fail "${check}" "the restart of opencode-subscription failed: ${RESTART_LOG}"
    done
else
    if wait_healthy opencode-subscription; then
        _pass "subscription_web_interface_healthy_after_restart"
    else
        _fail "subscription_web_interface_healthy_after_restart" "port 4096 does not answer"
    fi
    if alert_session_reported 2; then
        _pass "alert_session_reported_after_restart"
    else
        _fail "alert_session_reported_after_restart" "$(grep 'opencode:' <<< "${LOG}" | tail -n 5)"
    fi
    STATUS=$(send_alert -H "Authorization: Bearer ${ALERT_TOKEN}")
    SESSIONS=$(api "${SUBSCRIPTION}" GET /session | jq '[.[] | select(.title == "Alerts")] | length')
    if [[ "${STATUS}" == "200" && "$(alert_session "${SUBSCRIPTION}")" == "${FIRST_SESSION}" && "${SESSIONS}" == "1" ]]; then
        _pass "alert_session_found_again_after_restart"
    else
        _fail "alert_session_found_again_after_restart" "status ${STATUS}, ${SESSIONS} sessions «Alerts», first ${FIRST_SESSION}, now $(alert_session "${SUBSCRIPTION}")"
    fi
fi

# an alert session that carries a text; the senders deliver on their own
# schedule, so the check repeats for at most 60s, a bound for a loaded machine
alert_arrives() {
    for _ in $(seq 1 60); do
        session_says "${SUBSCRIPTION}" "$(alert_session "${SUBSCRIPTION}")" "$1" > /dev/null && return 0
        sleep 1
    done
    return 1
}
# the request of a sender on the network of Alertmanager and Grafana; prints
# the body of the answer, then its status
sender() {
    "${COMPOSE[@]}" exec -T alert-sender curl -sS -m 60 -w '\n%{http_code}' "$@"
}

# Alertmanager sends an alert it received to the relay, with the token from
# its file; it reaches the alert session with the login link
AM_ALERT="SubscriptionModelFailing-e2e"
AM_STATUS=$(sender -X POST -H "Content-Type: application/json" \
    -d "[{\"labels\":{\"alertname\":\"${AM_ALERT}\",\"model_group\":\"mysubs/test-model\"},\"annotations\":{\"summary\":\"mysubs/test-model fails its requests\"}}]" \
    http://alertmanager:9093/api/v2/alerts | tail -n 1)
if [[ "${AM_STATUS}" == "200" ]] && alert_arrives "- firing: ${AM_ALERT}: mysubs/test-model fails its requests" \
        && session_says "${SUBSCRIPTION}" "$(alert_session "${SUBSCRIPTION}")" "${LOGIN_LINE}"; then
    _pass "alertmanager_alert_reaches_the_alert_session"
else
    _fail "alertmanager_alert_reaches_the_alert_session" "status ${AM_STATUS}; $("${COMPOSE[@]}" logs --tail 20 alertmanager 2>&1)"
fi

# Grafana tests a webhook contact point with the token, the call its own form
# makes; the alert reaches the alert session, and a wrong token is refused
for _ in $(seq 1 60); do
    sender -u "admin:${OPENCODE_E2E_GRAFANA_PASSWORD}" http://grafana:3000/api/health | grep -q '"database": *"ok"' && break
    sleep 2
done
grafana_test() {
    sender -u "admin:${OPENCODE_E2E_GRAFANA_PASSWORD}" -X POST -H "Content-Type: application/json" \
        -d "{\"integration\":{\"type\":\"webhook\",\"settings\":{\"url\":\"http://opencode-subscription:4096/alert\",\"httpMethod\":\"POST\",\"authorization_scheme\":\"Bearer\",\"authorization_credentials\":\"$1\"},\"disableResolveMessage\":false},\"alert\":{\"labels\":{\"alertname\":\"$2\",\"model_group\":\"mysubs/test-model\"},\"annotations\":{\"summary\":\"Grafana reached the alert session\"}}}" \
        http://grafana:3000/apis/notifications.alerting.grafana.app/v1beta1/namespaces/default/receivers/-/test
}
GRAFANA_ANSWER=$(grafana_test "${ALERT_TOKEN}" GrafanaSubscriptionCheck-e2e)
if jq -e '.status == "success"' <<< "$(sed '$d' <<< "${GRAFANA_ANSWER}")" > /dev/null && alert_arrives "GrafanaSubscriptionCheck-e2e"; then
    _pass "grafana_contact_point_reaches_the_alert_session"
else
    _fail "grafana_contact_point_reaches_the_alert_session" "${GRAFANA_ANSWER}"
fi
GRAFANA_ANSWER=$(grafana_test "not-the-alert-token" GrafanaWrongToken-e2e)
if jq -e '.status == "failure" and (.error | contains("401"))' <<< "$(sed '$d' <<< "${GRAFANA_ANSWER}")" > /dev/null; then
    _pass "grafana_contact_point_with_a_wrong_token_is_refused"
else
    _fail "grafana_contact_point_with_a_wrong_token_is_refused" "${GRAFANA_ANSWER}"
fi

# below the base path, through the proxy, the relay of the second sandbox
BASE_ALERT=$("${COMPOSE[@]}" exec -T -e ALERT_TOKEN="${ALERT_TOKEN}" browser /opt/venv/bin/python -c '
import os, sys, requests
answer = requests.post("http://proxy:8080/opencode/alert", data=sys.stdin.buffer.read(), timeout=30,
                       headers={"Content-Type": "application/json", "Authorization": "Bearer " + os.environ["ALERT_TOKEN"]})
print(answer.status_code)' <<< "${GRAFANA_ALERT}" 2>&1)
if [[ "${BASE_ALERT}" == "200" ]] && session_says "${BASE}" "$(alert_session "${BASE}")" "alertname = T2"; then
    _pass "alert_taken_below_the_base_path"
else
    _fail "alert_taken_below_the_base_path" "${BASE_ALERT}"
fi

# a failed subscription model gets the login link in its session; the plugin
# posts it on session.error, which OpenCode sends with the failed answer, so
# the check repeats for at most 30s, a bound for a loaded machine. A failing
# model outside the subscriptions and a model that answers are asked first:
# the plugin handles the events in their order, so once the link of the
# subscription model stands, a link for either of them would stand as well.
prompt_session() {
    local session
    session=$(api "${SUBSCRIPTION}" POST /session 30 '{}' | jq -r .id) || return 1
    api "${SUBSCRIPTION}" POST "/session/${session}/message" 300 \
        "{\"model\":{\"providerID\":\"litellm\",\"modelID\":\"$1\"},\"parts\":[{\"type\":\"text\",\"text\":\"Say hello\"}]}" > /dev/null
    echo "${session}"
}
link_posted() {
    for _ in $(seq 1 30); do
        session_says "${SUBSCRIPTION}" "$1" "${LOGIN_LINE}" > /dev/null && return 0
        sleep 1
    done
    return 1
}
declare -A OTHER
for model in broken-model test-model; do
    OTHER[${model}]=$(prompt_session "${model}")
done
FAILED=$(prompt_session mysubs/test-model)
if [[ -n "${FAILED}" ]] && link_posted "${FAILED}" && session_says "${SUBSCRIPTION}" "${FAILED}" "The subscription model mysubs/test-model failed: "; then
    _pass "failed_subscription_model_gets_the_login_link"
else
    _fail "failed_subscription_model_gets_the_login_link" "$(api "${SUBSCRIPTION}" GET "/session/${FAILED}/message" | head -c 2000)"
fi
# the failure is LiteLLM's own answer, and the model did not answer the link
if api "${SUBSCRIPTION}" GET "/session/${FAILED}/message" | jq -e '[.[] | select(.info.role == "assistant")]
        | length == 1 and (.[0].info.error.data.statusCode == 401) and (.[0].info.error.data.message | test("AuthenticationError"))' > /dev/null; then
    _pass "subscription_failure_is_the_answer_of_litellm"
else
    _fail "subscription_failure_is_the_answer_of_litellm" "$(api "${SUBSCRIPTION}" GET "/session/${FAILED}/message" | head -c 2000)"
fi
# a failing model outside the subscriptions, and a model that answers, get none
for model in broken-model test-model; do
    SESSION="${OTHER[${model}]}"
    if [[ -z "${SESSION}" ]]; then
        _fail "no_login_link_for_${model}" "the session did not answer"
        continue
    fi
    REASON=$(session_says "${SUBSCRIPTION}" "${SESSION}" "${LOGIN_LINE}")
    case $? in
        0) _fail "no_login_link_for_${model}" "the login link was posted" ;;
        1) _pass "no_login_link_for_${model}" ;;
        *) _fail "no_login_link_for_${model}" "${REASON}" ;;
    esac
done
# the failure of broken-model was a failure, so its missing link says something
if api "${SUBSCRIPTION}" GET "/session/${OTHER[broken-model]}/message" | jq -e '[.[] | select(.info.role == "assistant" and .info.error != null)] | length == 1' > /dev/null; then
    _pass "broken_model_failed"
else
    _fail "broken_model_failed" "the answer of broken-model carries no error"
fi

# the alert port of its own: the network of the alerts reaches /alert on port
# 4097 and nothing else of the sandbox, the network of the agents reaches the
# web interface and its API on port 4096
wait_healthy opencode-isolated && _pass "isolated_web_interface_healthy" || _fail "isolated_web_interface_healthy" "port 4096 does not answer on the loopback address"
ISOLATED=$(stack_container opencode-isolated) || _fail "isolated_container" "see above"
# OpenCode answers its first session request late, as above; at most 300s
for _ in $(seq 1 300); do
    LOG=$("${COMPOSE[@]}" logs opencode-isolated)
    grep -q "opencode: alerts on port 4097/alert go to the session" <<< "${LOG}" && break
    sleep 1
done
STATUS=$(sender -o /dev/null -X POST -H "Content-Type: application/json" -H "Authorization: Bearer ${ALERT_TOKEN}" \
    --data-binary "${GRAFANA_ALERT}" http://opencode-isolated:4097/alert | tail -n 1)
ISOLATED_SESSION=$(docker exec "${ISOLATED}" curl -fsS -m 30 http://localhost:4096/session \
    | jq -r '[.[] | select(.title == "Alerts" and (.parentID == null))] | sort_by(.time.updated) | last | .id // empty')
if [[ "${STATUS}" == "200" ]] && docker exec "${ISOLATED}" curl -fsS -m 30 "http://localhost:4096/session/${ISOLATED_SESSION}/message" \
        | jq -e '[.[].parts[] | select(.type == "text") | .text | contains("alertname = T2")] | any' > /dev/null; then
    _pass "alert_port_takes_alerts_from_the_alert_network"
else
    _fail "alert_port_takes_alerts_from_the_alert_network" "status ${STATUS}, session «${ISOLATED_SESSION}»"
fi
STATUS=$(sender -o /dev/null http://opencode-isolated:4097/session | tail -n 1)
[[ "${STATUS}" == "404" ]] && _pass "alert_port_answers_alert_alone" || _fail "alert_port_answers_alert_alone" "GET /session on port 4097: ${STATUS}"
# no answer at all on port 4096 from the network of the alerts: curl reports
# the connection as refused (7) or as timed out (28), and no status
REACHED=$("${COMPOSE[@]}" exec -T alert-sender curl -s -o /dev/null -m 10 -w '%{http_code}' http://opencode-isolated:4096/global/health)
CODE=$?
if [[ "${CODE}" == "7" || "${CODE}" == "28" ]] && [[ "${REACHED}" == "000" ]]; then
    _pass "api_unreachable_from_the_alert_network"
else
    _fail "api_unreachable_from_the_alert_network" "curl exit ${CODE}, status ${REACHED}"
fi
HEALTH=$("${COMPOSE[@]}" exec -T agent-client curl -fsS -m 30 http://opencode-isolated:4096/global/health 2>&1)
if grep -q '"healthy":true' <<< "${HEALTH}"; then
    _pass "api_reachable_from_the_agent_network"
else
    _fail "api_reachable_from_the_agent_network" "${HEALTH}"
fi
# the alert port answers in the network of the alerts alone: from the network
# of the sandboxes and from the one of the agents it answers nothing, the
# connection refused (7) or timed out (28)
REACHED=$(docker exec "${SANDBOX}" curl -s -o /dev/null -m 10 -w '%{http_code}' -X POST http://opencode-isolated:4097/alert)
CODE=$?
if [[ "${CODE}" == "7" || "${CODE}" == "28" ]] && [[ "${REACHED}" == "000" ]]; then
    _pass "alert_port_unreachable_from_the_sandbox_network"
else
    _fail "alert_port_unreachable_from_the_sandbox_network" "curl exit ${CODE}, status ${REACHED}"
fi
REACHED=$("${COMPOSE[@]}" exec -T agent-client curl -s -o /dev/null -m 10 -w '%{http_code}' -X POST http://opencode-isolated:4097/alert)
CODE=$?
if [[ "${CODE}" == "7" || "${CODE}" == "28" ]] && [[ "${REACHED}" == "000" ]]; then
    _pass "alert_port_unreachable_from_the_agent_network"
else
    _fail "alert_port_unreachable_from_the_agent_network" "curl exit ${CODE}, status ${REACHED}"
fi
# the connections a bound container opens itself still work: the sandbox on
# the address of the network agents reaches the gateway on the network
# sandbox, and the gateway on the address of the network sandbox reaches
# LiteLLM on the network services
if docker exec "${ISOLATED}" curl -fsS -m 10 -o /dev/null http://opencode-gateway:8080/health 2> /dev/null; then
    _pass "outgoing_connection_of_the_sandbox_under_its_listen_host"
else
    _fail "outgoing_connection_of_the_sandbox_under_its_listen_host" "opencode-isolated reached no gateway"
fi
OUTGOING=$("${COMPOSE[@]}" exec -T opencode-gateway /usr/bin/node -e \
    "fetch('http://litellm:4000/health/readiness', { signal: AbortSignal.timeout(10000) }).then((r) => console.log('status ' + r.status), (e) => console.log('unreachable ' + (e.cause?.code ?? e.name)))" 2>&1)
if [[ "${OUTGOING}" == "status 200" ]]; then
    _pass "outgoing_connection_of_the_gateway_under_its_listen_host"
else
    _fail "outgoing_connection_of_the_gateway_under_its_listen_host" "${OUTGOING}"
fi

# a listen host that resolves to another address of its network, as the name
# of a Swarm service with endpoint_mode vip resolves to the virtual address:
# opencode-vip binds its own address <prefix>.20 in that network and gets
# healthy, answers there from the network of the delegation, and answers
# nothing on the network of the alerts
if wait_healthy opencode-vip && grep -q -F "opencode: serving at the root on port 4096 on ${VIP_ADDRESS}, 127.0.0.1" \
        <<< "$("${COMPOSE[@]}" logs opencode-vip 2>&1)"; then
    _pass "listen_host_on_a_foreign_address_binds_its_own"
else
    _fail "listen_host_on_a_foreign_address_binds_its_own" "$("${COMPOSE[@]}" logs --tail 20 opencode-vip 2>&1)"
fi
VIP=$("${COMPOSE[@]}" exec -T delegating-agent curl -fsS -m 30 "http://${VIP_ADDRESS}:4096/global/health" 2>&1)
if grep -q '"healthy":true' <<< "${VIP}"; then
    _pass "listen_host_on_a_foreign_address_reachable_from_the_delegation"
else
    _fail "listen_host_on_a_foreign_address_reachable_from_the_delegation" "${VIP}"
fi
REACHED=$("${COMPOSE[@]}" exec -T alert-sender curl -s -o /dev/null -m 10 -w '%{http_code}' http://opencode-vip:4096/global/health)
CODE=$?
if [[ "${CODE}" == "7" || "${CODE}" == "28" ]] && [[ "${REACHED}" == "000" ]]; then
    _pass "listen_host_on_a_foreign_address_unreachable_from_the_alert_network"
else
    _fail "listen_host_on_a_foreign_address_unreachable_from_the_alert_network" "curl exit ${CODE}, status ${REACHED}"
fi

# a listen host that resolves only after the start: the sandbox waits for the
# name of late-peer, which starts once the sandbox reports the wait, and then
# gets healthy and answers on the network agents
# a stack of an earlier run with --keep holds both already, so the case starts
# from neither
# where they cannot be removed, the case cannot start from neither and fails
if ! LATE_RESET=$("${COMPOSE[@]}" rm -sf late-peer opencode-late 2>&1); then
    _fail "listen_host_resolving_after_the_start_gets_healthy" "late-peer and opencode-late of an earlier run could not be removed: ${LATE_RESET}"
else
"${COMPOSE[@]}" up -d opencode-late || _fail "listen_host_resolving_after_the_start_gets_healthy" "opencode-late did not start"
# OpenCode itself answers first, then the front process asks for the name; at
# most 300s for a loaded machine, the bound of the first answer above
for _ in $(seq 1 300); do
    LOG=$("${COMPOSE[@]}" logs opencode-late 2>&1)
    grep -q "waiting for OPENCODE_LISTEN_HOST late-peer" <<< "${LOG}" && break
    sleep 1
done
if grep -q "waiting for OPENCODE_LISTEN_HOST late-peer for at most 300 seconds (OPENCODE_LISTEN_TIMEOUT)" <<< "${LOG}"; then
    if "${COMPOSE[@]}" up -d late-peer && wait_healthy opencode-late; then
        LATE=$("${COMPOSE[@]}" exec -T agent-client curl -fsS -m 30 http://opencode-late:4096/global/health 2>&1)
    else
        LATE="late-peer did not start, or opencode-late did not get healthy"
    fi
    if grep -q '"healthy":true' <<< "${LATE}"; then
        _pass "listen_host_resolving_after_the_start_gets_healthy"
    else
        _fail "listen_host_resolving_after_the_start_gets_healthy" "${LATE}"
    fi
else
    _fail "listen_host_resolving_after_the_start_gets_healthy" "opencode-late reported no wait for late-peer: $("${COMPOSE[@]}" logs --tail 20 opencode-late 2>&1)"
fi
fi
# a listen host that never resolves stops the start after
# OPENCODE_LISTEN_TIMEOUT with a message that names both settings
NEVER=$("${COMPOSE[@]}" run --rm -T -e OPENCODE_LISTEN_HOST=never-there -e OPENCODE_LISTEN_TIMEOUT=5 opencode-late 2>&1)
CODE=$?
if [[ "${CODE}" == "1" ]] && grep -q 'OPENCODE_LISTEN_HOST is "never-there", which names no address of this container within OPENCODE_LISTEN_TIMEOUT=5 seconds' <<< "${NEVER}"; then
    _pass "listen_host_never_resolving_stops_the_start"
else
    _fail "listen_host_never_resolving_stops_the_start" "exit ${CODE}: $(tail -n 5 <<< "${NEVER}")"
fi

# the gateway answers in the network of the sandboxes alone: from the network
# of the services, where LiteLLM, Hindsight and the MCP servers stand, its
# port answers nothing
REACHED=$("${COMPOSE[@]}" exec -T mcp-gitea-simulated /usr/bin/node -e \
    "fetch('http://opencode-gateway:8080/health', { signal: AbortSignal.timeout(10000) }).then((r) => console.log('status ' + r.status), (e) => console.log('unreachable ' + (e.cause?.code ?? e.name)))" 2>&1)
if [[ "${REACHED}" == "unreachable ECONNREFUSED" || "${REACHED}" == "unreachable TimeoutError" ]]; then
    _pass "gateway_unreachable_from_the_services_network"
else
    _fail "gateway_unreachable_from_the_services_network" "${REACHED}"
fi

# Chromium below /opencode through Traefik, and at the root; the login link in
# Chromium and Firefox; the alert session with its login link in Chromium:
# one container, one call of pytest, each browser opened once
# (tests/e2e/browser/conftest.py)
rm -f "${SCREENSHOT_DIR}/opencode-login-link.png" "${SCREENSHOT_DIR}/opencode-login-link.json"
if "${COMPOSE[@]}" exec -T -e ENGINES=chromium,firefox browser /opt/venv/bin/pytest -v --tb=short -W error -p no:cacheprovider \
        test_base_path.py test_root.py test_login_link.py test_alert_session.py; then
    _pass "browser_suite"
    # the picture of the alert session, with the container of opencode-subscription
    # the browser talked to, its image, the test and the inputs it shows
    mkdir -p "${SCREENSHOT_DIR}"
    if BROWSER=$(stack_container browser) \
        && docker cp "${BROWSER}:/tmp/screenshots/opencode-login-link.png" "${SCREENSHOT_DIR}/opencode-login-link.png" > /dev/null; then
        OBSERVED=()
        if ! APP=$(docker ps -a --no-trunc --quiet --filter "label=${E2E_LABEL}=${E2E_OWNER}" \
                --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" --filter "label=com.docker.compose.service=opencode-subscription"); then
            OBSERVED+=("the container of opencode-subscription could not be listed")
        elif [[ ! "${APP}" =~ ^[0-9a-f]{64}$ ]]; then
            OBSERVED+=("the listing of the container of opencode-subscription printed «${APP}», not one container id")
        fi
        if REASON=$(cd "${STACK_ROOT}" && python3 tests/screenshot-provenance.py record "${SCREENSHOT_DIR}/opencode-login-link.png" \
                "${SCREENSHOT_DIR}/opencode-login-link.inputs.json" "${E2E_IMAGE_SANDBOX}" "${APP:-none}" tests/e2e/browser/test_alert_session.py \
                --viewport 1280x800 --browser chromium "${OBSERVED[@]}"); then
            _pass "alert_session_picture_copied"
        else
            _fail "alert_session_picture_copied" "${REASON}"
        fi
    else
        _fail "alert_session_picture_copied" "the picture of the alert session could not be copied out of the browser container"
    fi
else
    _fail "browser_suite" "see the pytest output above"
fi

echo ""
echo "==> OpenCode end to end: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    "${COMPOSE[@]}" logs --tail 40 opencode-gateway opencode-sandbox opencode-base-path opencode-subscription opencode-isolated mcp-github mcp-gitea-simulated proxy
    exit 1
fi
