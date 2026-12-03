#!/usr/bin/env bash
# Audit of the Python packages of the browser suite of tests/e2e with pip-audit
# in a throwaway container: tests/e2e/browser/requirements.txt, as pip resolves
# it at the time of the audit. The images of OpenCode carry no Python package
# of their own. build/audit/ keeps the complete JSON report, the messages and
# the exit status. The audit image has a tag of this checkout and is removed at
# the end with its containers, also after INT or TERM; a removal that fails
# turns a passed audit red, a failed audit keeps its status.
# Usage: npm run test:audit
set -uo pipefail
cd "$(dirname "$0")/.."
source tests/stack.sh

stack_use opencode-audit
STACK_IMAGES=("$(stack_image opencode-audit pip-audit)")
AUDIT_IMAGE="${STACK_IMAGES[0]}"
OUT=build/audit
RUN="${E2E_OWNER}-$$"
LABELS=(--label "claude.machine-run=${PACTA_LOCK_HOLDER_MACHINE:-}" --label "${E2E_LABEL}=${E2E_OWNER}" --label "opencode.check-run=${RUN}")

finish() {
    local status="$1"
    # no second run of finish, and a further INT or TERM neither ends the
    # cleanup nor frees the lock before it ended
    trap - EXIT
    trap '' INT TERM
    if ! check_run_down "${RUN}"; then
        echo "==> Audit results: the containers of the audit ${RUN} could not be removed" >&2
        [[ ${status} -ne 0 ]] || status=1
    fi
    if ! stack_images_down; then
        echo "==> Audit results: the audit image ${AUDIT_IMAGE} could not be removed" >&2
        [[ ${status} -ne 0 ]] || status=1
    fi
    exit "${status}"
}
trap 'finish $?' EXIT
trap 'finish 130' INT
trap 'finish 143' TERM

mkdir -p "${OUT}"
rm -f "${OUT}"/*.json "${OUT}"/*.log "${OUT}"/*.status
echo "==> Audit: pip-audit over tests/e2e/browser/requirements.txt"
if ! docker build --quiet --build-context browser=tests/e2e/browser -f tests/audit/Dockerfile -t "${AUDIT_IMAGE}" tests/audit > /dev/null; then
    echo "==> Audit results: the audit image could not be built"
    exit 1
fi
docker run --rm "${LABELS[@]}" "${AUDIT_IMAGE}" pip-audit --format json --progress-spinner off -r browser.txt \
    > "${OUT}/browser.json" 2> "${OUT}/browser.log"
STATUS=$?
echo "${STATUS}" > "${OUT}/browser.status"
# pip-audit ends with 1 where it found a vulnerability; a report counts only when it is JSON
if ! jq -e '.dependencies | type == "array"' "${OUT}/browser.json" > /dev/null 2>&1; then
    echo "  FAIL  browser: no report, pip-audit ended with ${STATUS}: $(tail -c 400 "${OUT}/browser.log")"
    exit 1
elif [[ ${STATUS} -ne 0 ]]; then
    echo "  FAIL  browser: $(jq -r '[.dependencies[] | select(.vulns | length > 0) | "\(.name) \(.version): \([.vulns[].id] | join(","))"] | join("; ")' "${OUT}/browser.json")"
    exit 1
fi
# a package pip-audit skipped, such as one it could not find, was not audited
if ! SKIPPED=$(jq -r '[.dependencies[] | select(has("skip_reason")) | "\(.name): \(.skip_reason)"] | join("; ")' "${OUT}/browser.json"); then
    echo "  FAIL  browser: the report could not be read"
    exit 1
elif [[ -n "${SKIPPED}" ]]; then
    echo "  FAIL  browser: not audited: ${SKIPPED}"
    exit 1
fi
echo "  PASS  browser: $(jq '.dependencies | length' "${OUT}/browser.json") packages without a known vulnerability"
echo "==> Audit results in ${OUT}/"
