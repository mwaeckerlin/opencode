# Shared by the end-to-end scripts, which set COMPOSE to their compose command,
# define _pass, _fail and failure_logs, and source tests/stack.sh.

# job_budget <reserve>: one budget for the whole run of a runner, the
# OPENCODE_E2E_JOB_SECONDS seconds from its start, by default 900 (TESTS.md,
# «Pipeline jobs», derives it). Once the budget is spent no further docker
# call runs before the removal (tests/stack.sh). JOB_UNTIL is its end;
# WAIT_UNTIL, <reserve> seconds before it, ends every wait for the stack and
# every call that takes its bound from time_left. A value that is no number
# above <reserve> exits 2 before anything starts.
job_budget() {
    JOB_SECONDS="${OPENCODE_E2E_JOB_SECONDS:-900}"
    if [[ ! "${JOB_SECONDS}" =~ ^[0-9]+$ || ${JOB_SECONDS} -le $1 ]]; then
        echo "FAIL  OPENCODE_E2E_JOB_SECONDS «${JOB_SECONDS}» is no number of seconds above $1"
        exit 2
    fi
    # SECONDS counts from the start of the runner; the budget replaces
    # OPENCODE_TEST_DEADLINE and its end of the removals (tests/stack.sh)
    JOB_UNTIL=${JOB_SECONDS}
    unset REMOVAL_END
    WAIT_UNTIL=$((JOB_UNTIL - $1))
}

# within_budget: whether the waits of the job budget may go on
within_budget() {
    [[ -z "${WAIT_UNTIL:-}" || ${SECONDS} -lt ${WAIT_UNTIL} ]]
}

# time_left <most>: the seconds until WAIT_UNTIL, at most <most> and at least 1,
# the bound of one call
time_left() {
    local left=$((${WAIT_UNTIL:-$((SECONDS + $1))} - SECONDS))
    ((left > $1)) && left=$1
    ((left < 1)) && left=1
    echo "${left}"
}

# within_the_budget <most> <what> <command>…: runs the command for at most
# <most> seconds and at most until the end of the waits of the job budget, and
# names <what> when it ends there, with the status 124 of timeout, or 137 for a
# command that ignored TERM and got KILL 10 s later (-k 10); --foreground keeps
# the command in the process group of the runner, so a signal to the group
# reaches it, and lets it read from the terminal
within_the_budget() {
    local bound status what="$2"
    bound=$(time_left "$1")
    shift 2
    timeout -k 10 --foreground "${bound}" "$@"
    status=$?
    [[ ${status} -ne 124 && ${status} -ne 137 ]] || echo "FAIL  ${what} did not end within ${bound} s, the time OPENCODE_E2E_JOB_SECONDS=${JOB_SECONDS:-unset} left for it"
    return "${status}"
}

# waiting <command>…: one step of a wait, such as a docker inspect or a look
# into a log, ends after 30s at most and at the end of the waits of the job
# budget, so a daemon that stalls does not hold the wait past its end; every
# other docker call ends at the end of the job budget (tests/stack.sh)
waiting() {
    timeout -k 10 --foreground "$(time_left 30)" "$@"
}

# job_left <most>: the seconds until the end of the job budget, at most <most>
# and at least 1, the bound of a call after the waits, such as the record of a
# picture after the browser suite
job_left() {
    local left=$((${JOB_UNTIL:-$((SECONDS + $1))} - SECONDS))
    ((left > $1)) && left=$1
    ((left < 1)) && left=1
    echo "${left}"
}

# service_logs <service>…: the last 40 lines of the logs of the services, which
# the runners print when a check failed; 15 s at most and 5 s more for a call
# that ignores TERM, also once the job budget is spent, so the logs of a run
# that ran out of time still show
service_logs() {
    timeout -k 5 --foreground 15 "${COMPOSE[@]}" logs --tail 40 "$@"
}

# job_checkpoint <what>: once fewer than 30 s of the waits of the job budget
# are left, the 30 s a call takes at most, the check job_budget fails with what
# comes next, so no section starts with calls cut short to look like a failure
# of the product; the runner prints the logs of its services with its function
# failure_logs, and the run ends; the EXIT trap of the runner removes the stack
job_checkpoint() {
    [[ -z "${WAIT_UNTIL:-}" || $((WAIT_UNTIL - SECONDS)) -ge 30 ]] && return 0
    _fail "job_budget" "fewer than 30 s of the waits of OPENCODE_E2E_JOB_SECONDS=${JOB_SECONDS} were left before $1"
    echo "==> the job budget is spent: ${PASS} passed, ${FAIL} failed"
    failure_logs
    exit 1
}

# waits until a service is healthy, or running where it has no health check;
# prints the end of its log and fails when it gets unhealthy, or at the value
# of SECONDS given as second argument, by default the end of the waits of the
# job budget, or 600s from now without one
wait_healthy() {
    local service="$1" until="${2:-${WAIT_UNTIL:-$((SECONDS + 600))}}" id
    id=$(stack_container "${service}") || return 1
    while :; do
        case "$(waiting docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}running{{end}}' "${id}" 2>/dev/null)" in
            healthy|running) return 0 ;;
            unhealthy) break ;;
        esac
        [[ ${SECONDS} -ge ${until} ]] && break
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

# the server API of a sandbox, from inside it, with the server password of AUTH;
# a call ends after the given seconds, by default after 30s or at the end of
# the waits of the job budget
api() {
    docker exec "$1" curl -fsS -m "${4:-$(time_left 30)}" -u "${AUTH}" -X "$2" -H "Content-Type: application/json" ${5:+-d "$5"} "http://localhost:4096$3"
}

# the id of the alert session, as the server lists it: the newest session
# titled «Alerts» that is no child of another session
alert_session() {
    api "$1" GET "/api/session?search=Alerts&archived=false&limit=50" | jq -r '[.data[] | select(.title == "Alerts" and (.parentID == null))] | sort_by(.time.updated) | last | .id // empty'
}

# finished <container> <session>: the run a prompt started has ended. The wait
# of OpenCode returns at once while the agent has not started yet, so the
# check repeats until the session holds the end of a run, for at most 600s in
# all, a bound for a loaded machine and the retries of a failing model, and at
# most until the end of the waits of the job budget
finished() {
    local messages deadline=$((SECONDS + $(time_left 600)))
    while ((SECONDS < deadline)); do
        api "$1" POST "/api/experimental/session/$2/wait" "$((deadline - SECONDS + 1))" '{}' > /dev/null || return 1
        messages=$(api "$1" GET "/api/session/$2/message?limit=200") || return 1
        jq -e '[.data[] | select(.type == "idle")] | length > 0' <<< "${messages}" > /dev/null 2>&1 && return 0
        sleep 1
    done
    return 1
}

# session_texts <container> <session>: every text the session holds, one JSON
# string per line: the texts of its messages, the text parts of the answers
# of the agent, and the texts in its inbox, which the agent has not taken yet
session_texts() {
    local messages inbox
    messages=$(api "$1" GET "/api/session/$2/message?limit=200") || return 2
    inbox=$(api "$1" GET "/api/session/$2/inbox") || return 2
    jq -c '.data[] | (.text // empty), (.content // [] | .[] | select(.type == "text") | .text // empty)' <<< "${messages}" || return 2
    jq -c '.data[] | .payload.text // empty' <<< "${inbox}" || return 2
}

# session_says <container> <session> <text>: a text of the session carries the
# text (0), none does (1), or the session could not be read or parsed (2)
session_says() {
    local texts
    if ! texts=$(session_texts "$1" "$2" 2>&1); then
        echo "the messages of the session «$2» could not be read: $(tail -c 200 <<< "${texts}")"
        return 2
    fi
    jq -e -s --arg text "$3" 'map(contains($text)) | any' <<< "${texts}" > /dev/null 2>&1
    case $? in
        0) return 0 ;;
        1) return 1 ;;
        *) echo "the messages of the session «$2» could not be parsed"; return 2 ;;
    esac
}
