#!/usr/bin/env bash
# The images that the image contract checks. They are built from the
# Dockerfiles of this checkout under tags of the stack opencode-image and the
# checkout (tests/stack.sh), so no other checkout can replace an image between
# its build and its check, and a run holds the lock of that stack from the
# build to the removal of the images. The build for publication stays
# `npm run build`.
#
# Usage: tests/images.sh run <contract> <name>...   builds the images, runs
#            tests/<contract>.sh with their tags, removes them, and exits with
#            the status of the contract; a failed build or removal fails too.
#            With E2E_IMAGE it tags <E2E_IMAGE>:<name> in place of the build
#        tests/images.sh tag <name>                 prints the tag of the image
#            <name>: gateway or sandbox
set -uo pipefail

cd "$(dirname "$0")/.."
source tests/stack.sh
STACK=opencode-image

_tag() {
    case "$1" in
        gateway|sandbox) stack_image "${STACK}" "$1" ;;
        *) echo "usage: tests/images.sh tag gateway|sandbox" >&2; return 2 ;;
    esac
}

case "${1:-}" in
    run)
        contract="${2:?usage: tests/images.sh run <contract> <name>...}"
        shift 2
        tags=()
        for name in "$@"; do
            tag=$(_tag "${name}") || exit 2
            tags+=("${tag}")
        done
        # past OPENCODE_TEST_DEADLINE no docker call runs (tests/stack.sh), so
        # the check does not start and opens no removal of its own
        if [[ -n "${JOB_UNTIL:-}" ]] && ((SECONDS >= JOB_UNTIL)); then
            echo "FAIL  OPENCODE_TEST_DEADLINE=${OPENCODE_TEST_DEADLINE} has passed, so the check ${contract} does not start"
            exit 124
        fi
        stack_use "${STACK}"
        # the id of this run: the contract labels its containers with it
        export E2E_CHECK_RUN="${E2E_OWNER}-$$"
        # finish <status>: removes the containers of this run and the images,
        # and exits; a cleanup that fails turns status 0 into 1, every other
        # status, that of an interruption included, stays
        finish() {
            # one deadline for the whole cleanup, OPENCODE_E2E_REMOVAL_SECONDS,
            # or the end of the removals of OPENCODE_TEST_DEADLINE where that
            # comes first (tests/stack.sh)
            local status="$1" REMOVAL_UNTIL=$((SECONDS + REMOVAL_SECONDS))
            # no second run of finish, and a further INT or TERM neither ends
            # the cleanup nor frees the lock before it ended
            trap - EXIT
            trap '' INT TERM
            if ! check_run_down "${E2E_CHECK_RUN}"; then
                echo "FAIL  the containers of the check run ${E2E_CHECK_RUN} could not be removed" >&2
                [[ ${status} -ne 0 ]] || status=1
            fi
            if ! stack_images_down; then
                echo "FAIL  the test images of this checkout could not be removed" >&2
                [[ ${status} -ne 0 ]] || status=1
            fi
            exit "${status}"
        }
        # registered before the build; a signal reaches this script after its
        # foreground command ended, and the lock stays held until the cleanup ends
        trap 'finish $?' EXIT
        trap 'finish 130' INT
        trap 'finish 143' TERM
        for name in "$@"; do
            # with E2E_IMAGE the image is built already, such as the one the
            # pipeline pulls, and the contract checks it as it is
            if [[ -n "${E2E_IMAGE:-}" ]]; then
                if ! docker tag "${E2E_IMAGE}:${name}" "$(_tag "${name}")"; then
                    echo "FAIL  the image ${E2E_IMAGE}:${name} could not be tagged"
                    exit 1
                fi
            elif ! docker build --quiet --file "Dockerfile.${name}" --tag "$(_tag "${name}")" . > /dev/null; then
                echo "FAIL  the image ${name} of this checkout could not be built"
                exit 1
            fi
        done
        bash "${IMAGES_CONTRACT_DIR:-tests}/${contract}.sh" "${tags[@]}"
        exit $?
        ;;
    tag)
        _tag "${2:-}"
        ;;
    *)
        echo "usage: tests/images.sh run <contract> <name>... | tag <name>" >&2
        exit 2
        ;;
esac
