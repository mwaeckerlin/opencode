"""The setting of the oauth2-proxy for Authentik that the README names is
needed: the same oauth2-proxy with OAUTH2_PROXY_INSECURE_OIDC_ALLOW_UNVERIFIED_EMAIL
at its default, opened directly by the browser, does not let the account in.
test_sign_in.py shows that the oauth2-proxy with the setting lets it in, and
tests/run-oidc-e2e.sh reads the cause from the log of this oauth2-proxy."""
from urllib.parse import urlparse

from conftest import UNVERIFIED_URL, enter_credentials, own, page_text


def test_the_sign_in_needs_unverified_email_allowed(browser):
    """Without OAUTH2_PROXY_INSECURE_OIDC_ALLOW_UNVERIFIED_EMAIL the
    oauth2-proxy refuses the email_verified false of Authentik at its callback,
    and the account gets no session."""
    context = browser.new_context()
    page = context.new_page()
    chain = enter_credentials(page, UNVERIFIED_URL + "/")
    page.wait_for_url(lambda current: own(current, UNVERIFIED_URL), timeout=60000)
    page.wait_for_load_state("load", timeout=60000)
    callbacks = [(url, status) for url, status in chain
                 if own(url, UNVERIFIED_URL) and urlparse(url).path == "/oauth2/callback"]
    assert callbacks and all(status >= 400 for _, status in callbacks), (chain, page_text(page))
    # the upstream static://202 answers only with a session
    assert not [entry for entry in chain if own(entry[0], UNVERIFIED_URL) and entry[1] == 202], chain
    context.close()
