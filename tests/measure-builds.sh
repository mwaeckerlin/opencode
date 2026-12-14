#!/usr/bin/env bash
# Measures what the pipeline jobs of the end to end tests build without a
# cache: the images proxy, browser and mcp-simulated of tests/e2e, and the
# images authentik, traefik and browser of tests/e2e-oidc. Each is built with
# --no-cache under a tag of the stack opencode-measure and this checkout
# (tests/stack.sh), and removed at the end. It prints the seconds of each
# build and the size of each image the stacks pull or build on, from which
# TESTS.md estimates the duration of the jobs. The base images already on the
# machine are not pulled again, so their download is not in the measured
# seconds. mcp-simulated is built on <E2E_IMAGE>:gateway, as in the pipeline,
# with mwaeckerlin/opencode as the default of E2E_IMAGE.
#
# Usage: tests/measure-builds.sh   (npm run measure:builds)
set -uo pipefail
cd "$(dirname "$0")/.."
source tests/stack.sh
# the lock of this checkout and the tags of the measured images
stack_use opencode-measure
E2E_IMAGE="${E2E_IMAGE:-mwaeckerlin/opencode}"
AUTHENTIK_VERSION=$(python3 tests/authentik-release.py) || exit 1
E2E_PROXY=$(stack_image opencode-measure e2e-proxy)
E2E_BROWSER=$(stack_image opencode-measure e2e-browser)
E2E_MCP_SIMULATED=$(stack_image opencode-measure e2e-mcp-simulated)
STACK_IMAGES=("${E2E_PROXY}" "${E2E_BROWSER}" "${E2E_MCP_SIMULATED}" "${E2E_IMAGE_AUTHENTIK}" "${E2E_IMAGE_PROXY}" "${E2E_IMAGE_BROWSER}")
# the measured images go, also after a failed build or a signal; a further
# INT or TERM does not end the removal
finish() {
    local status="$1"
    trap - EXIT
    trap '' INT TERM
    if ! stack_images_down; then
        echo "FAIL  the measured images could not be removed" >&2
        [[ ${status} -ne 0 ]] || status=1
    fi
    exit "${status}"
}
trap 'finish $?' EXIT
trap 'finish 130' INT
trap 'finish 143' TERM

STATUS=0
# measure <name> <docker build argument>…: builds the image without a cache and
# prints its seconds
measure() {
    local name="$1" started=${SECONDS}
    shift
    if docker build --no-cache --quiet --label "${E2E_LABEL}=${E2E_OWNER}" "$@" > /dev/null; then
        echo "==> build of ${name} without a cache took $((SECONDS - started)) s"
    else
        echo "FAIL  the image ${name} could not be built"
        STATUS=1
    fi
}
measure e2e/proxy --tag "${E2E_PROXY}" tests/e2e/proxy
measure e2e/browser --tag "${E2E_BROWSER}" tests/e2e/browser
measure e2e/mcp-simulated --build-arg "GATEWAY_IMAGE=${E2E_IMAGE}:gateway" --tag "${E2E_MCP_SIMULATED}" tests/e2e/mcp-simulated
measure e2e-oidc/authentik --build-arg "AUTHENTIK_VERSION=${AUTHENTIK_VERSION}" --tag "${E2E_IMAGE_AUTHENTIK}" tests/e2e-oidc/authentik
measure e2e-oidc/traefik --tag "${E2E_IMAGE_PROXY}" tests/e2e-oidc/traefik
measure e2e-oidc/browser --build-context e2e-browser=tests/e2e/browser --tag "${E2E_IMAGE_BROWSER}" tests/e2e-oidc/browser

# the size of each image a job pulls, as the machine holds it, in MB
for image in "${E2E_IMAGE}:sandbox" "${E2E_IMAGE}:gateway" traefik python:slim \
        ghcr.io/berriai/litellm:main-latest mwaeckerlin/hindsight mwaeckerlin/mcp-github prom/alertmanager:latest grafana/grafana:latest \
        "ghcr.io/goauthentik/server:${AUTHENTIK_VERSION}" postgres:latest quay.io/oauth2-proxy/oauth2-proxy:latest mwaeckerlin/reverse-proxy \
        "${E2E_BROWSER}" "${E2E_IMAGE_BROWSER}"; do
    if size=$(docker image inspect --format '{{.Size}}' "${image}" 2> /dev/null); then
        echo "==> size of ${image}: $((size / 1000000)) MB"
    else
        echo "==> size of ${image}: not on this machine"
    fi
done
exit "${STATUS}"
