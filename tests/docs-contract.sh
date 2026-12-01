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
