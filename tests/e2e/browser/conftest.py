"""Shared settings of the browser suite: addresses, the server password,
readiness, and what the page requested."""
import os
import time
from urllib.parse import urlparse

import pytest
import requests
from playwright.sync_api import sync_playwright

from time_limit import limit_fixture

PROXY_URL = os.environ.get("PROXY_URL", "http://proxy:8080").rstrip("/")
PREFIX = os.environ.get("PREFIX", "/opencode")
ROOT_URL = os.environ.get("ROOT_URL", "http://opencode-sandbox:4096").rstrip("/")
SUBSCRIPTION_URL = os.environ.get("SUBSCRIPTION_URL", "http://opencode-subscription:4096").rstrip("/")
PASSWORD = os.environ["OPENCODE_E2E_SERVER_PASSWORD"]
AUTH = ("opencode", PASSWORD)
APP = PROXY_URL + PREFIX + "/"

# every root-absolute URL the rendered document names, in any element
ROOT_ABSOLUTE_URLS = """() => [...document.querySelectorAll('[src],[href],[action]')]
    .flatMap(element => ['src', 'href', 'action'].map(name => element.getAttribute(name)))
    .filter(value => value && value.startsWith('/') && !value.startsWith('//'))"""


def wait_for(url, timeout=300):
    """The server information of OpenCode at the address names its version."""
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        try:
            response = requests.get(url, auth=AUTH, timeout=5)
            if response.status_code == 200 and isinstance(response.json().get("version"), str):
                return
            last = f"status {response.status_code}: {response.text[:200]}"
        except (requests.RequestException, ValueError) as error:
            last = error
        time.sleep(2)
    raise TimeoutError(f"{url} named no version within {timeout}s: {last}")


def below(url, prefix=PREFIX):
    path = urlparse(url).path
    return path == prefix or path.startswith(prefix + "/")


def own(urls, origin):
    netloc = urlparse(origin).netloc
    return [url for url in urls if urlparse(url).scheme in ("http", "https", "ws", "wss") and urlparse(url).netloc == netloc]


def outside(urls, origin=PROXY_URL):
    return [url for url in own(urls, origin) if not below(url)]


def record(page):
    """Every request, websocket and answer of the page, from now on; an answer
    as its status and content type."""
    requested, responses = [], {}
    page.on("request", lambda request: requested.append(request.url))
    page.on("websocket", lambda websocket: requested.append(websocket.url))
    page.on("response", lambda response: responses.__setitem__(
        response.url, (response.status, response.headers.get("content-type", ""))))
    return requested, responses


def settled(page, requested, timeout=60):
    """The page has drawn the interface, and neither its address nor the
    number of its requests changed over four samples half a second apart. The
    event stream stays open, so the page never becomes idle on the network."""
    page.wait_for_function("document.getElementById('root') && document.getElementById('root').children.length > 0",
                           timeout=timeout * 1000)
    deadline = time.time() + timeout
    samples = []
    while time.time() < deadline:
        samples = (samples + [(page.evaluate("location.pathname"), len(requested))])[-4:]
        if len(samples) == 4 and len(set(samples)) == 1:
            return samples[0][0]
        page.wait_for_timeout(500)
    raise TimeoutError(f"the page did not settle within {timeout}s: {samples}")


def open_session(page, url, title, requested):
    """Opens the session with the title the way a user does: the start page of
    the interface at the address lists the sessions, and a click on the title
    opens its view."""
    page.goto(url)
    settled(page, requested)
    page.locator("#root").get_by_text(title, exact=True).first.click()
    page.wait_for_url(lambda address: "/session/" in urlparse(address).path, timeout=60000)
    return settled(page, requested)


# the engines every test that opens a page runs in; ENGINES of the browser
# container names them, comma separated; a test module that names ENGINES of
# its own runs in those of them alone, so one call of pytest runs every module
# and every engine starts once
ENGINES = [engine for engine in os.environ.get("ENGINES", "chromium,firefox").split(",") if engine]


def pytest_generate_tests(metafunc):
    if "browser" in metafunc.fixturenames:
        wanted = getattr(metafunc.module, "ENGINES", ENGINES)
        metafunc.parametrize("browser", [engine for engine in ENGINES if engine in wanted], indirect=True, scope="session")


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


@pytest.fixture
def context(browser):
    # the server password, as the browser asks for it at the challenge of OpenCode
    fresh = browser.new_context(http_credentials={"username": AUTH[0], "password": AUTH[1]})
    yield fresh
    fresh.close()


@pytest.fixture
def page(context):
    return context.new_page()


@pytest.fixture(scope="session", autouse=True)
def services_ready():
    wait_for(PROXY_URL + PREFIX + "/api/info")
    wait_for(ROOT_URL + "/api/info")


# TEST_LIMIT_SECONDS (time_limit.py): tests/run-e2e.sh sets it to 170 s
within_the_test_limit = limit_fixture(170)
