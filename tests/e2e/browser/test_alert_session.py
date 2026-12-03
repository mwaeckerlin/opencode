"""The alert session in the web interface of the sandbox with the login link:
the alert the relay posted shows its whole line «Sign in again: <login page>»,
in Chromium. tests/run-e2e.sh posts the alerts before it runs this suite, and
copies the picture of the session out of the browser container."""
import base64
import os

import requests
from playwright.sync_api import Page, expect

from conftest import AUTH, SUBSCRIPTION_URL, record, settled

ENGINES = ["chromium"]
LOGIN_URL = os.environ["LOGIN_URL"]
# the line the alert relay ends an alert with (base-path/configuration.mjs)
LOGIN_LINE = f"Sign in again: {LOGIN_URL}"
SCREENSHOT = "/tmp/screenshots/opencode-login-link.png"


def alert_session():
    """The alert session of the sandbox, as the server lists it."""
    response = requests.get(SUBSCRIPTION_URL + "/session", auth=AUTH, timeout=30)
    response.raise_for_status()
    alerts = [session for session in response.json() if session.get("title") == "Alerts" and session.get("parentID") is None]
    assert alerts, f"no alert session: {response.text[:500]}"
    return max(alerts, key=lambda session: session["time"]["updated"])


def test_alert_session_shows_the_login_link(page: Page):
    session = alert_session()
    response = requests.get(f"{SUBSCRIPTION_URL}/session/{session['id']}/message", auth=AUTH, timeout=30)
    response.raise_for_status()
    texts = [part.get("text", "") for message in response.json() for part in message["parts"] if part.get("type") == "text"]
    assert any(text.endswith(LOGIN_LINE) for text in texts), texts[-3:]

    page.set_viewport_size({"width": 1280, "height": 800})
    requested, _ = record(page)
    # the interface names a session below the base64url form of its directory
    directory = base64.urlsafe_b64encode(session["directory"].encode()).decode().rstrip("=")
    page.goto(f"{SUBSCRIPTION_URL}/{directory}/session/{session['id']}")
    settled(page, requested)
    # OpenCode shows a user message as plain text without links, so the line
    # carries the bare address; the bar above the interface links the login page
    expect(page.locator("#root").get_by_text(LOGIN_LINE).last).to_be_visible()

    # the session as the README shows it
    os.makedirs(os.path.dirname(SCREENSHOT), exist_ok=True)
    page.screenshot(path=SCREENSHOT)
