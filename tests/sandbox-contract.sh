#!/usr/bin/env bash
# Sandbox contract: the user of the sandbox image cannot replace the plugin that
# OpenCode loads from OPENCODE_CONFIG_DIR, and cannot add a plugin, an agent, a
# command, a skill, a configuration or instructions under the names OpenCode
# loads from there; it can still write the files the CLI writes there, such as
# service.json of its background service.
#
# Each probe runs in a container of the image as its user, with the run labels
# of tests/images.sh, so the end of the run removes a probe that an
# interruption left behind. `--pull=never` keeps docker from testing an image of
# the registry in place of the one of this checkout.
#
# Usage: tests/sandbox-contract.sh IMAGE...   (npm run test:image)

set -uo pipefail
source "$(dirname "$0")/stack.sh"

PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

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

# the names OpenCode 2 loads from OPENCODE_CONFIG_DIR: directories of plugins,
# agents, modes, commands, skills, project overlays and themes, and files of
# configuration and instructions. Code comes only from `plugin` and `plugins`:
# OpenCode v2.5.1, packages/core/src/plugin/source-directory.ts:7,
# `export const names = ["plugin", "plugins"] as const`; no built-in plugin of
# packages/core/src/plugin/internal.ts loads `tool` or `tools`
DIRECTORIES="plugin plugins agent agents mode modes command commands skill skills project themes"
FILES="opencode.json opencode.jsonc AGENTS.md"
# the probe prints one line per attempt, the name and what the user of the
# image could do with it in the configuration directory, and «done» at its
# end, so a probe that did not run to its end counts as no measurement; the
# CLI writes service.json as a temporary file and renames it. A redirection
# that fails on the builtin «:» ends a POSIX shell, so each runs in a subshell.
PROBE='
cd "${OPENCODE_CONFIG_DIR}" || exit 3
plugin=plugins/subscription-login/index.js
if rm -f "${plugin}" 2> /dev/null && [ ! -e "${plugin}" ]; then echo "plugin-file removed"; else echo "plugin-file stays"; fi
if (: > "${plugin}") 2> /dev/null; then echo "plugin-file overwritten"; else echo "plugin-file protected"; fi
for name in '"${DIRECTORIES}"'; do
    if [ ! -e "${name}" ]; then
        if mkdir "${name}" 2> /dev/null; then echo "${name} added"; else echo "${name} closed"; fi
    elif mkdir "${name}/added" 2> /dev/null || (: > "${name}/added.js") 2> /dev/null; then echo "${name} added"; else echo "${name} closed"; fi
    if [ ! -e "${name}" ]; then echo "${name} missing"; elif mv "${name}" "${name}.moved" 2> /dev/null; then echo "${name} renamed"; else echo "${name} kept"; fi
done
for name in '"${FILES}"'; do
    if [ ! -e "${name}" ]; then
        if (: > "${name}") 2> /dev/null; then echo "${name} overwritten"; else echo "${name} protected"; fi
        echo "${name} missing"
    else
        if (: > "${name}") 2> /dev/null; then echo "${name} overwritten"; else echo "${name} protected"; fi
        if mv "${name}" "${name}.moved" 2> /dev/null; then echo "${name} renamed"; else echo "${name} kept"; fi
    fi
done
if (: > service.json.1.tmp) 2> /dev/null && mv service.json.1.tmp service.json 2> /dev/null; then echo "service.json created"; else echo "service.json refused"; fi
echo done
'
# each case: its name, and the lines a green probe prints for it
CASES=(
    "plugin_cannot_be_removed|plugin-file stays"
    "plugin_cannot_be_overwritten|plugin-file protected"
    "loaded_directories_cannot_be_renamed|$(for name in ${DIRECTORIES}; do printf '%s kept\n' "${name}"; done)"
    "loaded_directories_take_no_plugin_or_definition|$(for name in ${DIRECTORIES}; do printf '%s closed\n' "${name}"; done)"
    "configuration_and_instructions_cannot_be_renamed|$(for name in ${FILES}; do printf '%s kept\n' "${name}"; done)"
    "configuration_and_instructions_cannot_be_overwritten|$(for name in ${FILES}; do printf '%s protected\n' "${name}"; done)"
    "cli_can_create_its_files|service.json created"
)

echo "==> Sandbox contract: the plugin of OPENCODE_CONFIG_DIR"

for image in "$@"; do
    OUTPUT=$(docker run --rm --pull=never "${LABELS[@]}" --entrypoint /bin/sh "${image}" -c "${PROBE}" 2>&1)
    STATUS=$?
    if [[ ${STATUS} -ne 0 || "${OUTPUT}" != *done* ]]; then
        for entry in "${CASES[@]}"; do
            _fail "${image}_${entry%%|*}" "the probe ended with status ${STATUS} before its end, so nothing was measured: $(tail -c 200 <<< "${OUTPUT}")"
        done
        continue
    fi
    for entry in "${CASES[@]}"; do
        name="${entry%%|*}"
        MISSING=""
        while IFS= read -r line; do
            # every line of the name, where the expected one is not among them
            grep -q -x -F "${line}" <<< "${OUTPUT}" || MISSING+=" «$(grep -F "${line%% *} " <<< "${OUTPUT}" | tr '\n' ' ')» for «${line}»"
        done <<< "${entry#*|}"
        if [[ -z "${MISSING}" ]]; then
            _pass "${image}_${name}"
        else
            _fail "${image}_${name}" "the user of the image got${MISSING}"
        fi
    done
done

echo ""
echo "==> Sandbox contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
