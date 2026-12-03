# Shared by the end-to-end scripts, which set COMPOSE to their compose command
# and source tests/stack.sh.

# waits until a service is healthy, or running where it has no health check;
# prints the end of its log and fails when it gets unhealthy or after 600s
wait_healthy() {
    local service="$1" id
    id=$(stack_container "${service}") || return 1
    for _ in $(seq 1 120); do
        case "$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}running{{end}}' "${id}" 2>/dev/null)" in
            healthy|running) return 0 ;;
            unhealthy) break ;;
        esac
        sleep 5
    done
    "${COMPOSE[@]}" logs --tail 60 "${service}"
    return 1
}

# The negative checks below tell a measured absence from a measurement that
# failed: they return 0 for the absence, 1 for a finding and 2 where nothing was
# measured, and print the reason of 1 and 2. docker exec ends with 126 when the
# command could not be started and 127 when it was not found, and a failure of
# docker itself, such as a container that does not run, ends with 125 or with 1,
# the code grep also gives for no match; so an absence counts only where the
# output shows that the command ran to its end.

# absent_in <container> <value> <config|-> <directory>…: the value stands
# nowhere in the container: not in its environment, not in its configuration
# where <config> is given, not in a file it can read below the directories
absent_in() {
    local container="$1" value="$2" config="$3" output status
    shift 3
    output=$(docker exec "${container}" env 2>&1)
    status=$?
    if [[ ${status} -ne 0 ]]; then
        echo "the environment could not be read, docker exec ended with ${status}: $(tail -c 200 <<< "${output}")"
        return 2
    fi
    if grep -qF -- "${value}" <<< "${output}"; then
        echo "it stands in the environment"
        return 1
    fi
    if [[ "${config}" == config ]]; then
        output=$(docker exec "${container}" /entrypoint.sh --print-config 2>&1)
        status=$?
        if [[ ${status} -ne 0 ]]; then
            echo "the configuration could not be printed, docker exec ended with ${status}"
            return 2
        fi
        if grep -qF -- "${value}" <<< "${output}"; then
            echo "it stands in the configuration"
            return 1
        fi
    fi
    # grep -c with -H prints <file>:<count> for every readable file, also for a
    # count of 0; -s leaves out the files it cannot read and then ends with 2
    output=$(docker exec "${container}" grep -rcsHF -- "${value}" "$@" 2>&1)
    status=$?
    local line files=0 other=0
    while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        if [[ ! "${line}" =~ :([0-9]+)$ ]]; then
            other=$((other + 1))
        elif [[ ${BASH_REMATCH[1]} -ne 0 ]]; then
            echo "it stands in the file ${line%:*}"
            return 1
        else
            files=$((files + 1))
        fi
    done <<< "${output}"
    if [[ ${files} -eq 0 || ${other} -ne 0 || ( ${status} -ne 1 && ${status} -ne 2 ) ]]; then
        echo "the files could not be searched, docker exec ended with ${status} after ${files} counted files: $(tail -c 200 <<< "${output}")"
        return 2
    fi
    return 0
}

# unreachable_from <container> <address>: curl in the container reaches nothing
# at the address, and ends with 6 (name not resolved), 7 (connection refused)
# or 28 (timeout)
unreachable_from() {
    docker exec "$1" curl -fsS -m 5 -o /dev/null "$2" > /dev/null 2>&1
    local status=$?
    case ${status} in
        6|7|28) return 0 ;;
        0|22) echo "$2 answered"; return 1 ;;
        125|126|127) echo "curl could not be run in the container, docker exec ended with ${status}"; return 2 ;;
        *) echo "curl ended with ${status}, which shows no blocked connection"; return 2 ;;
    esac
}

# the server API of a sandbox, from inside it, with the server password of AUTH
api() {
    docker exec "$1" curl -fsS -m "${4:-30}" -u "${AUTH}" -X "$2" -H "Content-Type: application/json" ${5:+-d "$5"} "http://localhost:4096$3"
}

# the id of the alert session, as the server lists it
alert_session() {
    api "$1" GET /session | jq -r '[.[] | select(.title == "Alerts" and (.parentID == null))] | sort_by(.time.updated) | last | .id // empty'
}

# session_says <container> <session> <text>: a text part of the session carries
# the text (0), none does (1), or the messages could not be read or parsed (2)
session_says() {
    local messages status
    if ! messages=$(api "$1" GET "/session/$2/message"); then
        echo "the messages of the session «$2» could not be read"
        return 2
    fi
    jq -e --arg text "$3" '[.[].parts[] | select(.type == "text") | .text | contains($text)] | any' <<< "${messages}" > /dev/null 2>&1
    status=$?
    case ${status} in
        0) return 0 ;;
        1) return 1 ;;
        *) echo "the messages of the session «$2» could not be parsed"; return 2 ;;
    esac
}
