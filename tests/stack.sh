# Sourced by the runners of tests/: every compose stack and every image of a
# runner belongs to the checkout. The project name of a stack carries the hash
# of the path of the checkout, each of its containers carries that hash as the
# label opencode.e2e-owner and the run of the machine queue as
# claude.machine-run, one command of a stack runs at a time under its flock,
# and a stack is removed only after its containers were listed and every one of
# them carries this checkout; a listing that fails keeps the stack. The images
# under test and the helper images are built by the runner under tags of the
# stack and the checkout, so no other checkout and no other stack of this
# checkout can replace or remove them.

STACK_ROOT="$(dirname "$(dirname "$(realpath "${BASH_SOURCE[0]}")")")"
E2E_OWNER="$(printf '%s' "${STACK_ROOT}" | sha256sum | cut -c1-8)"
export E2E_OWNER
E2E_LABEL="opencode.e2e-owner"
# the network delegation of tests/e2e/docker-compose.yml takes <prefix>.0/24, so
# the stacks of two checkouts get two subnets; docker refuses a subnet that
# overlaps the one of another network
export E2E_DELEGATION_PREFIX="10.$((128 + 0x${E2E_OWNER:0:2} % 64)).$((0x${E2E_OWNER:2:2}))"

# stack_image <stack> <image>: the tag of an image of the stack of this checkout
stack_image() {
    echo "$1:$2-${E2E_OWNER}"
}

# stack_use <name>: the project, the lock and the image tags of the stack <name>
# of this checkout; the lock is held until the runner ends
stack_use() {
    export COMPOSE_PROJECT_NAME="$1-${E2E_OWNER}"
    E2E_IMAGE_SANDBOX="$(stack_image "$1" sandbox)"
    E2E_IMAGE_GATEWAY="$(stack_image "$1" gateway)"
    E2E_IMAGE_MCP_SIMULATED="$(stack_image "$1" mcp-simulated)"
    E2E_IMAGE_PROXY="$(stack_image "$1" proxy)"
    E2E_IMAGE_BROWSER="$(stack_image "$1" browser)"
    export E2E_IMAGE_SANDBOX E2E_IMAGE_GATEWAY E2E_IMAGE_MCP_SIMULATED E2E_IMAGE_PROXY E2E_IMAGE_BROWSER
    # the images built on another image of the list come before it
    STACK_IMAGES=("${E2E_IMAGE_BROWSER}" "${E2E_IMAGE_PROXY}" "${E2E_IMAGE_MCP_SIMULATED}" "${E2E_IMAGE_SANDBOX}" "${E2E_IMAGE_GATEWAY}")
    local lock="${E2E_LOCK_DIR:-${TMPDIR:-/tmp}}/opencode-e2e-$1-${E2E_OWNER}.lock"
    mkdir -p "$(dirname "${lock}")"
    exec 9> "${lock}"
    if ! flock -n 9; then
        echo "FAIL  another command of the stack $1 of this checkout runs"
        exit 1
    fi
}

# owned_rows <what> <listing>: every line of a listing of "<id or name> <owner
# label>" carries the owner of this checkout; an empty label is none
owned_rows() {
    local line
    while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        if [[ "${line}" != *" "* || "${line#* }" != "${E2E_OWNER}" ]]; then
            echo "the stack ${COMPOSE_PROJECT_NAME} holds a $1 of another owner, or of none (${line%% *}), and stays" >&2
            return 1
        fi
    done <<< "$2"
}

# check_run_down <run>: removes the containers of one run of tests/images.sh,
# found by the owner and the label opencode.check-run of that run alone, by
# their ids; a listing that fails, a line that is no id, and a removal that
# fails all fail
check_run_down() {
    local ids id
    if ! ids=$(docker ps -a --no-trunc --quiet --filter "label=${E2E_LABEL}=${E2E_OWNER}" --filter "label=opencode.check-run=$1"); then
        echo "the containers of the check run $1 could not be listed" >&2
        return 1
    fi
    for id in ${ids}; do
        if [[ ! "${id}" =~ ^[0-9a-f]{64}$ ]]; then
            echo "the listing of the check run $1 printed «${id}», which is no container id" >&2
            return 1
        fi
        docker rm -fv "${id}" > /dev/null || return 1
    done
}

# stack_prefixed <listing>: the lines whose name starts with the project name
# and "_"; docker matches the filter name=<project>_ anywhere in a name, so
# backup_<project>_data is found as well and is no part of the stack
stack_prefixed() {
    local line
    while IFS= read -r line; do
        if [[ "${line}" == "${COMPOSE_PROJECT_NAME}_"* ]]; then
            printf '%s\n' "${line}"
        fi
    done <<< "$1"
}

# stack_owned: the containers, volumes and networks of the stack were listed,
# and every one carries the owner label of this checkout; an empty listing
# counts as empty only after a successful listing. Volumes and networks are
# listed by the project label of compose and by the name prefix of the project,
# so one that compose would take as its own without that label counts too.
stack_owned() {
    local listing kind filter
    if ! listing=$(docker ps -a --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" --format "{{.ID}} {{.Label \"${E2E_LABEL}\"}}"); then
        echo "the containers of the stack ${COMPOSE_PROJECT_NAME} could not be listed, so the stack stays" >&2
        return 1
    fi
    owned_rows container "${listing}" || return 1
    for kind in volume network; do
        for filter in "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" "name=${COMPOSE_PROJECT_NAME}_"; do
            if ! listing=$(docker "${kind}" ls --filter "${filter}" --format "{{.Name}} {{.Label \"${E2E_LABEL}\"}}"); then
                echo "the ${kind}s of the stack ${COMPOSE_PROJECT_NAME} could not be listed, so the stack stays" >&2
                return 1
            fi
            if [[ "${filter}" == name=* ]]; then
                listing=$(stack_prefixed "${listing}")
            fi
            owned_rows "${kind}" "${listing}" || return 1
        done
    done
    return 0
}

# stack_images_down: removes the images of STACK_IMAGES that exist; an image is
# absent only when the listing succeeded and printed nothing, so a failed
# listing and a failed removal both fail
stack_images_down() {
    local image listing
    for image in "${STACK_IMAGES[@]}"; do
        if ! listing=$(docker image ls --quiet --filter "reference=${image}"); then
            echo "the image ${image} could not be looked up, so it stays" >&2
            return 1
        fi
        if [[ -n "${listing}" ]]; then
            docker image rm "${image}" > /dev/null || return 1
        fi
    done
    return 0
}

# stack_down: removes the stack of COMPOSE with its volumes and then the images
# of the stack, when the stack is this checkout's; a failed stack removal keeps
# the images, and a failed removal of the stack or of an image is the result
stack_down() {
    stack_owned || return 1
    "${COMPOSE[@]}" down --volumes --remove-orphans || return 1
    stack_images_down
}

# stack_start: removes what an earlier run of this checkout left of the stack;
# when that fails, nothing starts
stack_start() {
    if ! stack_down; then
        echo "FAIL  the stack ${COMPOSE_PROJECT_NAME} could not be removed before the start, so nothing starts"
        exit 1
    fi
}

# stack_exit: the EXIT trap of a runner; it removes the stack, a failed cleanup
# turns a green run red, and a red run keeps its status
stack_exit() {
    local status=$? output
    # a further INT or TERM neither ends the removal nor frees the lock before it ended
    trap - EXIT
    trap '' INT TERM
    if ! output=$(stack_down 2>&1); then
        echo "FAIL  the test stack ${COMPOSE_PROJECT_NAME} of this checkout could not be removed: ${output}" >&2
        [[ ${status} -ne 0 ]] || status=1
    fi
    exit "${status}"
}

# stack_container <service>: prints the id of the one container of a service
# of the stack; anything but one 64-digit id fails
stack_container() {
    local id
    id=$("${COMPOSE[@]}" ps -q "$1") || return 1
    if [[ ! "${id}" =~ ^[0-9a-f]{64}$ ]]; then
        echo "the service $1 has no single container, compose printed «${id}»" >&2
        return 1
    fi
    echo "${id}"
}
