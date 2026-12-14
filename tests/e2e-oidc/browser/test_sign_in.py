"""The sign-in at Authentik is the only login of OpenCode, behind both front
ends: the reverse proxy with its oauth2-proxy at the root of one host and below
the base path /opencode of another, and Traefik with the forward auth of the
Authentik outpost at the root and below /opencode of one host. After Authentik
the browser reaches the interface and its API without a second prompt, without
a password form of the browser and without a 401 of OpenCode. Behind Traefik
one sign-in opens both the root and /opencode."""
from urllib.parse import urlparse

import pytest
from playwright.sync_api import TimeoutError as PlaywrightTimeoutError

from conftest import AUTHENTIK_URL, BELOW_URL, ROOT_URL, SIGN_IN_PATHS, TRAEFIK_BELOW_URL, TRAEFIK_ROOT_URL, own, record, sign_in

# the server information as the page reads it, with the cookies of the sign-in,
# within 30s
SERVER_INFO = """async (url) => {
    const answer = await fetch(url, { headers: { accept: "application/json" }, signal: AbortSignal.timeout(30000) });
    return { status: answer.status, body: await answer.text() };
}"""


def api_answer(base):
    """An answer the interface got from the API of OpenCode on its own: of its
    host below /api/ with status 200."""
    api = urlparse(base).path + "/api/"
    return lambda response: own(response.url, base) and urlparse(response.url).path.startswith(api) and response.status == 200


@pytest.mark.parametrize("base", [ROOT_URL, BELOW_URL, TRAEFIK_ROOT_URL, TRAEFIK_BELOW_URL],
                         ids=["root", "base_path", "forward_auth_root", "forward_auth_base_path"])
def test_sign_in_at_the_identity_provider_opens_opencode_without_a_second_login(browser, base):
    context = browser.new_context()
    page = context.new_page()
    requested, answers, dialogs = record(page)
    # the interface reads its API once its bundle has run after the sign-in;
    # at most 120s for the sign-in and the first answer on a loaded machine
    try:
        with page.expect_response(api_answer(base), timeout=120000):
            sign_in(page, base + "/")
    except PlaywrightTimeoutError as error:
        raise AssertionError([entry for entry in answers if own(entry[0], base)]) from error
    page.wait_for_function("document.readyState === 'complete'", timeout=60000)
    info = page.evaluate(SERVER_INFO, base + "/api/info")
    assert info["status"] == 200, info
    assert '"version"' in info["body"], info
    # no second login: no 401 of the host, no dialog, and the page stays on the host
    refused = [entry for entry in answers if own(entry[0], base) and entry[1] == 401]
    assert refused == [], refused
    assert dialogs == [], dialogs
    assert own(page.url, base) and urlparse(page.url).path.startswith(urlparse(base).path + "/"), page.url
    # below the base path every request of the page stays below it, apart from
    # the paths of the sign-in
    if urlparse(base).path == "/opencode":
        outside = [url for url in requested if own(url, base) and not urlparse(url).path.startswith("/opencode/")
                   and not urlparse(url).path.startswith(SIGN_IN_PATHS)]
        assert outside == [], outside
    context.close()


@pytest.mark.parametrize("first, second", [(TRAEFIK_ROOT_URL, TRAEFIK_BELOW_URL), (TRAEFIK_BELOW_URL, TRAEFIK_ROOT_URL)],
                         ids=["root_then_base_path", "base_path_then_root"])
def test_one_sign_in_at_the_forward_auth_host_opens_root_and_base_path(browser, first, second):
    """Root and /opencode share the host behind Traefik: after the sign-in on
    one path the other opens without a visit to Authentik."""
    context = browser.new_context()
    page = context.new_page()
    sign_in(page, first + "/")
    requested, answers, dialogs = record(page)
    page.goto(second + "/")
    page.wait_for_function("document.readyState === 'complete'", timeout=60000)
    authentik = urlparse(AUTHENTIK_URL).netloc
    assert [url for url in requested if urlparse(url).netloc == authentik] == [], requested
    assert own(page.url, second) and urlparse(page.url).path.startswith(urlparse(second).path + "/"), page.url
    info = page.evaluate(SERVER_INFO, second + "/api/info")
    assert info["status"] == 200, info
    assert '"version"' in info["body"], info
    assert dialogs == [], dialogs
    context.close()
