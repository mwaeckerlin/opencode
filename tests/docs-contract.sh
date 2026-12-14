#!/usr/bin/env bash
# Docs contract: the feature and test registers stay consistent, and tests
# are never skipped.
#
# FEATURES.md numbers every end-user feature (`- **F<n> — ...`), TESTS.md
# maps every test to the feature number it covers (`- **F<n>** ...`). This
# guard fails when:
#   1. a feature number is defined more than once in FEATURES.md,
#   2. a feature has no test entry in TESTS.md (untested feature),
#   3. TESTS.md references a feature number that does not exist,
#   4. a test carries a skip or todo marker — tests are never skipped.
#
# Usage: tests/docs-contract.sh

set -uo pipefail
cd "$(dirname "$0")/.."

PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

echo "==> Docs contract: feature/test registers"

for f in FEATURES.md TESTS.md; do
    if [[ -f "$f" ]]; then
        _pass "${f}_exists"
    else
        _fail "${f}_exists" "file missing"
    fi
done

if [[ -f FEATURES.md && -f TESTS.md ]]; then
    DEFINED=$(grep -oE '^- \*\*F[0-9]+' FEATURES.md | grep -oE 'F[0-9]+')
    REFERENCED=$(grep -oE '^- \*\*F[0-9]+' TESTS.md | grep -oE 'F[0-9]+' | sort -u)

    DUPES=$(echo "${DEFINED}" | sort | uniq -d | tr '\n' ' ')
    if [[ -n "${DUPES// /}" ]]; then
        _fail "unique_feature_numbers" "defined more than once: ${DUPES}"
    else
        _pass "unique_feature_numbers"
    fi

    UNTESTED=""
    for n in ${DEFINED}; do
        echo "${REFERENCED}" | grep -qx "${n}" || UNTESTED="${UNTESTED} ${n}"
    done
    if [[ -n "${UNTESTED}" ]]; then
        _fail "every_feature_tested" "no test entry for:${UNTESTED}"
    else
        _pass "every_feature_tested"
    fi

    UNDEFINED=""
    for n in ${REFERENCED}; do
        echo "${DEFINED}" | grep -qx "${n}" || UNDEFINED="${UNDEFINED} ${n}"
    done
    if [[ -n "${UNDEFINED}" ]]; then
        _fail "no_dangling_references" "TESTS.md references unknown:${UNDEFINED}"
    else
        _pass "no_dangling_references"
    fi
fi

# the OIDC example of the README is the configuration tests/run-oidc-e2e.sh
# runs: the FORWARD and OIDC_AUTH entries of the section and of its stack are
# the same, with the sandbox of the stack as target, both alert relays are
# exempted, and the section warns about port 4096
_entries() { grep -E '^ *[a-z.]+\.example\.com(/[a-z/]*)? +[^ ]+$' | tr -s ' ' | sed -E 's/^ //; s/ [a-z-]+:4096/ :4096/' | sort; }
OIDC_SECTION=$(awk '/^### OIDC Sign-In$/ { inside = 1; next } /^##/ { inside = 0 } inside' README.md)
OIDC_ENTRIES=$(_entries <<< "${OIDC_SECTION}")
TESTED=$(_entries < tests/e2e-oidc/docker-compose.yml)
if [[ -z "${OIDC_SECTION}" ]]; then
    _fail "readme_oidc_example_is_the_tested_one" "README.md has no section «### OIDC Sign-In»"
elif [[ "${OIDC_ENTRIES}" != "${TESTED}" ]]; then
    _fail "readme_oidc_example_is_the_tested_one" "the README names «$(paste -sd ';' <<< "${OIDC_ENTRIES}")», tests/e2e-oidc/docker-compose.yml «$(paste -sd ';' <<< "${TESTED}")»"
elif ! grep -qx "opencode.example.com/alert off" <<< "${OIDC_ENTRIES}" || ! grep -qx "swarm.example.com/opencode/alert off" <<< "${OIDC_ENTRIES}"; then
    _fail "readme_oidc_example_is_the_tested_one" "the example does not exempt the alert relay at the root and below the base path"
elif ! grep -q '^\*\*Warning:\*\* without the server password, whoever reaches port 4096' <<< "${OIDC_SECTION}"; then
    _fail "readme_oidc_example_is_the_tested_one" "the section does not warn that port 4096 is reachable only through the reverse proxy"
else
    _pass "readme_oidc_example_is_the_tested_one"
fi

# the Traefik configuration of the README is the one tests/run-oidc-e2e.sh runs,
# apart from the comments, the entry point and the names the stack needs beside
# the reverse proxy: its host traefik.example.com and its root sandbox
# opencode-root-proxy
TRAEFIK_SECTION=$(awk '/^#### Traefik forward auth$/ { inside = 1; next } /^##/ { inside = 0 } inside' README.md)
TRAEFIK_DOCUMENTED=$(awk '/^```yaml$/ { block = 1; next } /^```$/ { block = 0 } block' <<< "${TRAEFIK_SECTION}")
TRAEFIK_TESTED=$(grep -v -E '^ *(#|entryPoints:)' tests/e2e-oidc/traefik/dynamic.yml | sed -e 's/traefik\.example\.com/opencode.example.com/g' -e 's/opencode-root-proxy/opencode-proxy/g')
if [[ -z "${TRAEFIK_DOCUMENTED}" ]]; then
    _fail "readme_traefik_forward_auth_is_the_tested_one" "README.md has no YAML block in «#### Traefik forward auth»"
elif [[ "${TRAEFIK_DOCUMENTED}" != "${TRAEFIK_TESTED}" ]]; then
    _fail "readme_traefik_forward_auth_is_the_tested_one" "$(diff <(echo "${TRAEFIK_DOCUMENTED}") <(echo "${TRAEFIK_TESTED}"))"
else
    _pass "readme_traefik_forward_auth_is_the_tested_one"
fi

# the pipeline runs the tests in the ranges of `test-jobs`: every command is
# `npm run <script>` of package.json, each script runs tests/run-all.sh over a
# range of groups on the image of the pipeline (E2E_IMAGE), within a deadline
# and a timeout where the range has no job budget of its own, and the ranges
# together hold every group of `npm test` once
PIPELINE=$(python3 - "$(bash tests/run-all.sh --list)" 2>&1 << 'PYTHON'
import json, re, sys
groups = sys.argv[1].split()
text = open(".github/workflows/docker.yml").read()
match = re.search(r"^\s*test-jobs:\s*'(.*)'\s*$", text, re.M)
if not match:
    sys.exit(".github/workflows/docker.yml sets no test-jobs")
scripts = json.load(open("package.json"))["scripts"]
covered = []
for command in json.loads(match.group(1)):
    name = re.fullmatch(r"npm run (\S+)", command)
    if not name or name.group(1) not in scripts:
        sys.exit(f"«{command}» is no npm script of package.json")
    script = scripts[name.group(1)]
    if not re.match(r"E2E_IMAGE=\S+ (OPENCODE_TEST_DEADLINE=\$\(\(\$\(date \+%s\) \+ \d+\)\) timeout -k \d+ \d+ )?bash tests/run-all\.sh( |$)", script):
        sys.exit(f"«{command}» does not run tests/run-all.sh on E2E_IMAGE: {script}")
    first = re.search(r"--from (\S+)", script)
    last = re.search(r"--to (\S+)", script)
    for option in (first, last):
        if option and option.group(1) not in groups:
            sys.exit(f"«{command}» names the group {option.group(1)}, which npm test does not run")
    begin = groups.index(first.group(1)) if first else 0
    end = groups.index(last.group(1)) if last else len(groups) - 1
    covered += groups[begin:end + 1]
if covered != groups:
    sys.exit(f"the ranges hold {' '.join(covered)}, npm test runs {' '.join(groups)}")
PYTHON
)
if [[ $? -eq 0 ]]; then
    _pass "pipeline_test_jobs_cover_every_group_once"
else
    _fail "pipeline_test_jobs_cover_every_group_once" "${PIPELINE}"
fi

SKIPS=$(grep -rnE '\bskip:|\btodo:|\.(skip|todo|only)\(|pytest\.skip|mark\.(skip|skipif|xfail)' gateway base-path plugin tests --include='*.test.mjs' --include='*.sh' --include='*.py' 2>/dev/null | grep -v 'tests/docs-contract.sh')
if [[ -n "${SKIPS}" ]]; then
    _fail "no_skipped_tests" "skip/todo markers found: ${SKIPS}"
else
    _pass "no_skipped_tests"
fi

echo ""
echo "==> Docs contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
