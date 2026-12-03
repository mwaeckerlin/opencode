#!/usr/bin/env bash
# Swarm: OPENCODE_LISTEN_HOST names the alias of the service on the network of
# the agents. In a Swarm that alias resolves to the virtual address of the
# service (endpoint_mode vip) or to the addresses of its tasks (dnsrr), and
# the web interface answers on the address of the task in that network in both
# cases. The script prints what the name resolves to and the addresses of the
# task, then asks the web interface from a container on that network.
#
# Usage: tests/run-swarm.sh   (builds the image under test)
set -uo pipefail
# the stack belongs to the checkout (tests/stack.sh)
source "$(dirname "$0")/stack.sh"
cd "$(dirname "$0")/swarm"
stack_use opencode-swarm

COMPOSE=(docker compose -f docker-compose.yml)
IMAGE="${E2E_IMAGE_SANDBOX}"
PASS=0
FAIL=0
declare -a FAILED_NAMES
_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

stack_start
# the stack and the image are removed at the end, also when the run failed; a
# removal that fails fails a successful run
trap stack_exit EXIT

# the docker command of the daemon of this stack
inner() {
    "${COMPOSE[@]}" exec -T dind docker "$@"
}

echo "==> OpenCode in a Swarm"
# the runner stands in tests/swarm, so the Dockerfile is named by its full path
if ! docker build --quiet --file "${STACK_ROOT}/Dockerfile.sandbox" --tag "${IMAGE}" "${STACK_ROOT}" > /dev/null; then
    _fail "swarm_image_built" "${IMAGE} could not be built"
    exit 1
fi
if ! "${COMPOSE[@]}" up -d --wait --wait-timeout 180 dind; then
    _fail "swarm_daemon_ready" "the daemon of the stack did not answer"
    "${COMPOSE[@]}" logs --tail 40 dind
    exit 1
fi
# the image goes from the daemon of the host to the one of the stack, so no
# registry is asked
if ! docker save "${IMAGE}" | "${COMPOSE[@]}" exec -T dind docker load > /dev/null; then
    _fail "swarm_image_loaded" "${IMAGE} did not reach the daemon of the stack"
    exit 1
fi
inner swarm init > /dev/null || { _fail "swarm_init" "docker swarm init failed"; exit 1; }
inner network create --driver overlay --attachable agents > /dev/null || { _fail "swarm_network" "the overlay network agents was not created"; exit 1; }

# one service per endpoint mode, each with its alias on the network agents
for mode in vip dnsrr; do
    inner service create --detach --name "opencode-${mode}" --endpoint-mode "${mode}" \
        --network "name=agents,alias=opencode-agents-${mode}" \
        --env OPENCODE_LISTEN_HOST="opencode-agents-${mode}" \
        "${IMAGE}" > /dev/null || _fail "swarm_${mode}_service_created" "docker service create failed"
done

# the id of the running container of a service, healthy or not
task() {
    inner ps --filter "label=com.docker.swarm.service.name=$1" --format '{{.ID}}' | head -n 1
}
# the health check of the image waits 60s before it counts and asks every
# 30s; a task that stops with a wrong address is started again and never gets
# healthy, so the wait ends after 300s, a bound for a loaded machine
healthy() {
    for _ in $(seq 1 60); do
        inner ps --filter "label=com.docker.swarm.service.name=$1" --format '{{.Status}}' | grep -q "(healthy)" && return 0
        sleep 5
    done
    return 1
}

for mode in vip dnsrr; do
    service="opencode-${mode}"
    alias="opencode-agents-${mode}"
    if healthy "${service}"; then
        _pass "swarm_${mode}_web_interface_healthy"
    else
        _fail "swarm_${mode}_web_interface_healthy" "$(inner service ps --no-trunc --format '{{.CurrentState}} {{.Error}}' "${service}" | head -n 5)"
        inner service logs --tail 20 "${service}" 2>&1
    fi
    id=$(task "${service}")
    if [[ -n "${id}" ]]; then
        echo "==> ${mode}: ${alias} resolves to: $(inner exec "${id}" getent ahostsv4 "${alias}" | awk '{print $1}' | sort -u | tr '\n' ' ')"
        echo "==> ${mode}: tasks.${service} resolves to: $(inner exec "${id}" getent ahostsv4 "tasks.${service}" | awk '{print $1}' | sort -u | tr '\n' ' ')"
        echo "==> ${mode}: addresses of the task: $(inner exec "${id}" ip -4 -o addr show | awk '{print $2 "=" $4}' | tr '\n' ' ')"
        inner service logs "${service}" 2>&1 | grep -E "OPENCODE_LISTEN_HOST|serving" | tail -n 2
    fi
    # an agent on the network agents reaches the web interface through the alias
    HEALTH=$(inner run --rm --network agents --entrypoint /usr/bin/curl "${IMAGE}" -fsS -m 30 "http://${alias}:4096/global/health" 2>&1)
    if grep -q '"healthy":true' <<< "${HEALTH}"; then
        _pass "swarm_${mode}_reachable_through_the_alias"
    else
        _fail "swarm_${mode}_reachable_through_the_alias" "${HEALTH}"
    fi
done

echo ""
echo "==> OpenCode in a Swarm: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed: ${FAILED_NAMES[*]}"
    exit 1
fi
