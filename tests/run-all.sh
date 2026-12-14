#!/usr/bin/env bash
# Runs every test group of package.json in turn; a red group does not stop
# the groups after it, so one run names everything there is to repair.
#
# Usage: tests/run-all.sh [--list] [--from <group>] [--to <group>]
#   --list           prints the groups in their order
#   --from, --to     runs the groups from one to another, both included, such
#                    as the rest of a run that was interrupted
set -uo pipefail
cd "$(dirname "$0")/.."

# the OIDC tests run as two groups, one per front end, so each fits a pipeline
# job of its own
GROUPS_IN_ORDER=(docs compose unit run-all ownership image e2e oidc-reverse-proxy oidc-traefik)
FROM="${GROUPS_IN_ORDER[0]}"
TO="${GROUPS_IN_ORDER[-1]}"
# value <option> <number of arguments left>: an option without its group stops the run
value() {
    if [[ $2 -lt 2 ]]; then
        echo "tests/run-all.sh: $1 needs a group, the groups are: ${GROUPS_IN_ORDER[*]}" >&2
        exit 2
    fi
}
while [[ $# -gt 0 ]]; do
    case "$1" in
        --list) printf '%s\n' "${GROUPS_IN_ORDER[@]}"; exit 0 ;;
        --from) value "$1" $#; FROM="$2"; shift 2 ;;
        --to) value "$1" $#; TO="$2"; shift 2 ;;
        *) echo "usage: tests/run-all.sh [--list] [--from <group>] [--to <group>]" >&2; exit 2 ;;
    esac
done
index() {
    local i
    for i in "${!GROUPS_IN_ORDER[@]}"; do
        [[ "${GROUPS_IN_ORDER[$i]}" == "$1" ]] && { echo "$i"; return 0; }
    done
    echo "tests/run-all.sh: unknown group «$1», the groups are: ${GROUPS_IN_ORDER[*]}" >&2
    return 1
}
FIRST=$(index "${FROM}") || exit 2
LAST=$(index "${TO}") || exit 2
if [[ ${FIRST} -gt ${LAST} ]]; then
    echo "tests/run-all.sh: --from ${FROM} comes after --to ${TO}" >&2
    exit 2
fi

FAILED=()
# an INT or TERM, such as the one of `timeout` around a range, reaches the
# group that runs as well; the driver starts no further group after it
STOPPED=""
trap 'STOPPED=130' INT
trap 'STOPPED=143' TERM
for group in "${GROUPS_IN_ORDER[@]:${FIRST}:$((LAST - FIRST + 1))}"; do
    echo "==> npm run test:${group}"
    started=${SECONDS}
    npm run --silent "test:${group}" || FAILED+=("test:${group}")
    if [[ -n "${STOPPED}" ]]; then
        echo "==> test:${group} was interrupted, so no further group runs"
        exit "${STOPPED}"
    fi
    # the duration of each group, from which the ranges of the pipeline are cut
    took=$((SECONDS - started))
    printf '==> test:%s took %d:%02d\n' "${group}" $((took / 60)) $((took % 60))
done
if [[ ${#FAILED[@]} -gt 0 ]]; then
    echo "==> red: ${FAILED[*]}"
    exit 1
fi
echo "==> every group from ${FROM} to ${TO} green"
