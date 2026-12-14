"""Shared settings of the browser suite of tests/run-oidc-e2e.sh: the addresses
of both front ends and of Authentik, the account of the blueprint, the sign-in,
and what the page requested."""
import os
import time
from urllib.parse import urlparse

import pytest
import requests
from playwright.sync_api import Error as PlaywrightError, TimeoutError as PlaywrightTimeoutError, sync_playwright

from time_limit import limit_fixture

# OpenCode at the root of one host and below the base path of another, both
# behind the reverse proxy with its oauth2-proxy
ROOT_URL = os.environ.get("ROOT_URL", "http://opencode.example.com:8080").rstrip("/")
BELOW_URL = os.environ.get("BELOW_URL", "http://swarm.example.com:8080/opencode").rstrip("/")
# the same at the root and below /opencode of one host behind Traefik with the
# forward auth of the Authentik outpost
TRAEFIK_ROOT_URL = os.environ.get("TRAEFIK_ROOT_URL", "http://traefik.example.com:8080").rstrip("/")
TRAEFIK_BELOW_URL = os.environ.get("TRAEFIK_BELOW_URL", "http://traefik.example.com:8080/opencode").rstrip("/")
# the oauth2-proxy with OAUTH2_PROXY_INSECURE_OIDC_ALLOW_UNVERIFIED_EMAIL at its
# default, opened directly (test_oauth2_proxy_settings.py)
UNVERIFIED_URL = "http://oauth2-proxy-unverified:4180"
# FRONT_ENDS: the front ends tests/run-oidc-e2e.sh started, separated by
# spaces; the suite waits for their addresses alone
FRONT_ENDS = os.environ.get("FRONT_ENDS", "reverse-proxy traefik").split()
BASES = (([ROOT_URL, BELOW_URL, UNVERIFIED_URL] if "reverse-proxy" in FRONT_ENDS else [])
         + ([TRAEFIK_ROOT_URL, TRAEFIK_BELOW_URL] if "traefik" in FRONT_ENDS else []))
AUTHENTIK_URL = os.environ.get("AUTHENTIK_URL", "http://authentik:9000").rstrip("/")
# the account of tests/e2e-oidc/authentik/blueprints/opencode.yaml; tests/run-oidc-e2e.sh
# generates its password for the run
USERNAME = "developer"
PASSWORD = os.environ["OPENCODE_E2E_OIDC_USER_PASSWORD"]
# the paths of the sign-in on the host of OpenCode: the callback of the
# oauth2-proxy and the paths of the Authentik outpost
SIGN_IN_PATHS = ("/oauth2/", "/outpost.goauthentik.io/")


def wait_for(check, what, timeout=300):
    """Checks at least once, then every 2s until timeout."""
    deadline = time.time() + timeout
    while True:
        try:
            result = check()
            if result is True:
                return
            last = result
        except requests.RequestException as error:
            last = error
        if time.time() >= deadline:
            break
        time.sleep(2)
    raise TimeoutError(f"{what} within {timeout}s: {last}")


def record(page):
    """Every request and websocket of the page, and every answer as its URL and
    status, from now on; every dialog the browser opened."""
    requested, answers, dialogs = [], [], []
    page.on("request", lambda request: requested.append(request.url))
    page.on("websocket", lambda websocket: requested.append(websocket.url))
    page.on("response", lambda response: answers.append((response.url, response.status)))
    page.on("dialog", lambda dialog: (dialogs.append(dialog.message), dialog.dismiss()))
    return requested, answers, dialogs


def own(url, base):
    return urlparse(url).netloc == urlparse(base).netloc


def enter_credentials(page, url):
    """Opens url without a session, follows the front end to the sign-in flow
    of Authentik and enters the user name and the password of the account
    there; returns every answer since, as URL and status, growing as the
    browser goes on."""
    chain = []
    page.on("response", lambda response: chain.append((response.url, response.status)))
    page.goto(url)
    authentik = urlparse(AUTHENTIK_URL).netloc
    page.wait_for_url(lambda current: urlparse(current).netloc == authentik, timeout=60000)
    uid = page.locator('input[name="uidField"]')
    uid.fill(USERNAME, timeout=60000)
    uid.press("Enter")
    password = page.locator('ak-stage-password input[type="password"]')
    password.fill(PASSWORD, timeout=60000)
    password.press("Enter")
    return chain


def page_text(page):
    try:
        return page.locator("body").inner_text(timeout=5000)[:800]
    except PlaywrightError:
        return "<no text of the page within 5s>"


def sign_in(page, url):
    """Opens url without a session: the front end sends the browser to the
    sign-in flow of Authentik, which signs the account in and returns to url.
    Where the browser does not return, the failure names the page it stays on
    and every answer since the sign-in."""
    chain = enter_credentials(page, url)
    try:
        page.wait_for_url(lambda current: own(current, url) and not urlparse(current).path.startswith(SIGN_IN_PATHS),
                          timeout=60000)
    except PlaywrightTimeoutError as error:
        raise AssertionError(f"after Authentik the browser stays on {page.url}; answers: {chain}; page: {page_text(page)}") from error


# the engines every test that opens a page runs in; ENGINES of the browser
# container names them, comma separated
ENGINES = [engine for engine in os.environ.get("ENGINES", "chromium,firefox").split(",") if engine]


def pytest_generate_tests(metafunc):
    if "browser" in metafunc.fixturenames:
        metafunc.parametrize("browser", ENGINES, indirect=True, scope="session")


@pytest.fixture(scope="session")
def playwright_driver():
    with sync_playwright() as driver:
        yield driver


# one browser per engine for the whole session, opened once
@pytest.fixture(scope="session")
def browser(request, playwright_driver):
    engine = getattr(playwright_driver, request.param).launch()
    yield engine
    engine.close()


# SUITE_SECONDS: what the job budget of tests/run-oidc-e2e.sh leaves for the
# suite before the start of its last test; no test starts after it
SUITE_UNTIL = time.time() + int(os.environ.get("SUITE_SECONDS", "900"))


@pytest.fixture(autouse=True)
def within_the_job_budget():
    if time.time() > SUITE_UNTIL:
        pytest.fail(f"the job budget OPENCODE_E2E_JOB_SECONDS={os.environ.get('JOB_SECONDS', '')} "
                    "of tests/run-oidc-e2e.sh is spent before this test")


# TEST_LIMIT_SECONDS (time_limit.py, copied from the E2E browser suite):
# tests/run-oidc-e2e.sh sets it 25 s below the time in which the suite starts
# no test, 155 s, so a test that waits out its own limits fails before pytest
# gets INT 15 s before the end of the job budget
within_the_test_limit = limit_fixture(155)


@pytest.fixture(scope="session", autouse=True)
def services_ready():
    """Every base of the front ends of the run, oauth2-proxy-unverified with the
    reverse proxy, sends a browser without a session to the sign-in at
    Authentik, which applies its blueprint after the start of its worker."""
    authorize = AUTHENTIK_URL + "/application/o/authorize/"

    def redirected(base):
        answer = requests.get(base + "/", timeout=5, allow_redirects=False)
        location = answer.headers.get("location", "")
        return location.startswith(authorize) or f"{answer.status_code} {location}"

    # READY_SECONDS: what the job budget of tests/run-oidc-e2e.sh leaves for
    # the waits, for all bases together
    deadline = time.time() + int(os.environ.get("READY_SECONDS", "900"))
    for base in BASES:
        wait_for(lambda: redirected(base), f"{base}/ sent no redirect to the sign-in at Authentik",
                 timeout=max(round(deadline - time.time()), 0))
