#!/usr/bin/env bash
# Runs the test commands of the pipeline locally, as the pipeline runs them.
# The pipeline names them in `test-jobs` of .github/workflows/docker.yml and
# runs them on the pushed images sandbox and gateway. This script builds those
# two images from the checkout under the repository opencode-ci-<owner>, runs
# every command with that repository as E2E_IMAGE, prints the duration of each
# command, and removes the two images at the end. A red command does not stop
# the commands after it; any red command fails the run.
#
# Usage: tests/ci-ranges.sh
set -uo pipefail
cd "$(dirname "$0")/.."
source tests/stack.sh
# the lock of this checkout: a second run would remove the images of the first
stack_use opencode-ci
# the commands set the project and the tags of their own stacks
unset COMPOSE_PROJECT_NAME E2E_IMAGE_SANDBOX E2E_IMAGE_GATEWAY E2E_IMAGE_MCP_SIMULATED E2E_IMAGE_PROXY E2E_IMAGE_BROWSER E2E_IMAGE_AUTHENTIK

E2E_IMAGE="opencode-ci-${E2E_OWNER}"
export E2E_IMAGE
# the commands of the pipeline, one per line
COMMANDS=$(python3 -c 'import json, re, sys
text = open(sys.argv[1]).read()
match = re.search(r"^\s*test-jobs:\s*\x27(.*)\x27\s*$", text, re.M)
print("\n".join(json.loads(match.group(1))) if match else "")' .github/workflows/docker.yml)
if [[ -z "${COMMANDS}" ]]; then
    echo "FAIL  .github/workflows/docker.yml names no test-jobs"
    exit 1
fi

# remove_images <status>: removes the two images and exits; an image is absent
# only when its listing succeeded and printed nothing, and a failed listing or
# removal turns status 0 into 1
remove_images() {
    local status="$1" name listing
    trap - EXIT
    trap '' INT TERM
    for name in sandbox gateway; do
        if ! listing=$(docker image ls --quiet --filter "reference=${E2E_IMAGE}:${name}"); then
            echo "FAIL  the image ${E2E_IMAGE}:${name} could not be looked up, so it stays" >&2
            [[ ${status} -ne 0 ]] || status=1
        elif [[ -n "${listing}" ]] && ! docker image rm "${E2E_IMAGE}:${name}" > /dev/null; then
            echo "FAIL  the image ${E2E_IMAGE}:${name} could not be removed" >&2
            [[ ${status} -ne 0 ]] || status=1
        fi
    done
    exit "${status}"
}
trap 'remove_images $?' EXIT
trap 'remove_images 130' INT
trap 'remove_images 143' TERM
for name in sandbox gateway; do
    if ! docker build --quiet --file "Dockerfile.${name}" --tag "${E2E_IMAGE}:${name}" . > /dev/null; then
        echo "FAIL  the image ${name} of this checkout could not be built"
        exit 1
    fi
done

FAILED=()
while IFS= read -r command; do
    echo "==> ${command}"
    started=${SECONDS}
    # stdin stays with the list of commands
    bash -c "${command}" < /dev/null || FAILED+=("${command}")
    took=$((SECONDS - started))
    printf '==> %s took %d:%02d\n' "${command}" $((took / 60)) $((took % 60))
done <<< "${COMMANDS}"
if [[ ${#FAILED[@]} -gt 0 ]]; then
    echo "==> red: ${FAILED[*]}"
    exit 1
fi
echo "==> every command of the pipeline green"
