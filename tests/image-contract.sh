#!/usr/bin/env bash
# Image contract: every shipped image must be headless.
#
# A production image must contain nothing that lets an attacker who reaches
# code execution pivot: no shell, no perl, no busybox. The image ships the
# service binary, its libraries and its configuration — nothing else.
#
# The check runs the interpreter as the container entrypoint instead of asking
# the image to look at its own filesystem: a headless image has no `ls` either,
# so a missing tool must be detected from outside. `--pull=never` keeps docker
# from silently pulling a stale image from the registry when the local build is
# missing; that would test the wrong artefact.
#
# Usage: tests/image-contract.sh IMAGE...

set -uo pipefail
source "$(dirname "$0")/stack.sh"

PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

# every probe container carries the owner and the id of this check run, the one
# of tests/images.sh or one of its own, so the end of the run finds a probe
# that an interruption left running and removes it by its id
CHECK_RUN="${E2E_CHECK_RUN:-${E2E_OWNER}-$$}"
LABELS=(--label "claude.machine-run=${PACTA_LOCK_HOLDER_MACHINE:-}" --label "${E2E_LABEL}=${E2E_OWNER}" --label "opencode.check-run=${CHECK_RUN}")
finish() {
    local status="$1"
    # no second run of finish, and a further INT or TERM does not end the cleanup
    trap - EXIT
    trap '' INT TERM
    if ! check_run_down "${CHECK_RUN}"; then
        echo "  FAIL  probe_containers_removed: the containers of the check run ${CHECK_RUN} could not be removed"
        [[ ${status} -ne 0 ]] || status=1
    fi
    exit "${status}"
}
trap 'finish $?' EXIT
trap 'finish 130' INT
trap 'finish 143' TERM

# Absence of the interpreter is the pass condition, so the image itself must be
# present — otherwise every check would "pass" on a nonexistent image.
_image_exists() {
    local image="$1"
    if docker image inspect "${image}" > /dev/null 2>&1; then
        return 0
    fi
    _fail "${image}_image_exists" "image not built — run the contract through 'npm run test:image'"
    return 1
}

_no_interpreter() {
    local image="$1" path="$2" name="$3" status
    shift 3
    docker run --rm --pull=never "${LABELS[@]}" --entrypoint "${path}" "${image}" "$@" > /dev/null 2>&1
    status=$?
    # docker reports 127 when the program is not found; 126 can be a file that
    # exists but cannot be run, and 125 is a failure of docker itself, so only
    # 127 shows that the program is absent
    case "${status}" in
        0) _fail "${image}_no_${name}" "${path} exists — image is not headless" ;;
        127) _pass "${image}_no_${name}" ;;
        *) _fail "${image}_no_${name}" "docker run ended with status ${status}, so the absence of ${path} was not shown" ;;
    esac
}

echo "==> Image contract: headless images"

for image in "$@"; do
    _image_exists "${image}" || continue
    _no_interpreter "${image}" /bin/sh      sh      -c :
    _no_interpreter "${image}" /bin/bash    bash    -c :
    _no_interpreter "${image}" /bin/busybox busybox ls /
    _no_interpreter "${image}" /usr/bin/perl perl   -e 1
done

echo ""
echo "==> Image contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
