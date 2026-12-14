#!/usr/bin/env python3
"""Prints the version of the newest release of Authentik, such as 2026.11.2.

Authentik tags its server image with the version of each release and carries no
tag `latest`, so tests/run-oidc-e2e.sh builds its Authentik on the image of the
newest release that GitHub names. AUTHENTIK_RELEASES_URL names the address of
that release, https, or a local file as in the ownership tests (default: the
GitHub API); a redirect is followed to an https address alone. GITHUB_TOKEN,
where it is set and not empty, authenticates the request to the GitHub API; it
goes to api.github.com alone, also when an answer redirects elsewhere.

Usage: tests/authentik-release.py
"""
import http.client
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

GITHUB = "api.github.com"
RELEASES = os.environ.get("AUTHENTIK_RELEASES_URL") or f"https://{GITHUB}/repos/goauthentik/authentik/releases/latest"


class HttpsRedirects(urllib.request.HTTPRedirectHandler):
    """Follows a redirect to an https address alone."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if urllib.parse.urlsplit(newurl).scheme != "https":
            raise urllib.error.HTTPError(newurl, code, f"redirect to {newurl}, which is no https address", headers, fp)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def main():
    address = urllib.parse.urlsplit(RELEASES)
    if address.scheme not in ("https", "file"):
        sys.exit(f"AUTHENTIK_RELEASES_URL {RELEASES} is no https address and no file")
    request = urllib.request.Request(RELEASES, headers={"Accept": "application/vnd.github+json",
                                                        "User-Agent": "authentik-release-check"})
    token = os.environ.get("GITHUB_TOKEN")
    if token and address.scheme == "https" and address.hostname == GITHUB:
        # a redirect does not carry the header
        request.add_unredirected_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.build_opener(HttpsRedirects).open(request, timeout=30) as response:
            tag = json.load(response)["tag_name"]
    except (OSError, http.client.HTTPException, ValueError, KeyError, TypeError) as error:
        sys.exit(f"GitHub does not name the newest release of Authentik at {RELEASES}: {error}")
    # the releases are tagged version/<version>
    version = tag.rpartition("/")[2] if isinstance(tag, str) else ""
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        sys.exit(f"the newest release of Authentik at {RELEASES} carries the tag {tag}, which names no version")
    print(version)


if __name__ == "__main__":
    main()
