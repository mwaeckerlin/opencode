"""The time limit of one browser test, shared by the conftest.py of the E2E and
of the OIDC browser suite; the OIDC browser image copies this file from the
E2E one.

TEST_LIMIT_SECONDS is the longest one test may take, its function fixtures
included, such as the context and the page. The session fixtures are set up
before the limit starts and count for no test: services_ready, which waits for
the services, and the launch of the browser of each engine. The runner sets the
limit, so a test that waits out its own limits fails with its name and its
trace. The exception arrives inside the call the test waits in, mostly one of
Playwright, whose connection to the browser may not survive it, so pytest
starts no further test and prints its summary."""
import os
import signal

import pytest


class LimitExceeded(Exception):
    """A test ran past TEST_LIMIT_SECONDS."""


def limit_fixture(default):
    """The autouse fixture within_the_test_limit, with TEST_LIMIT_SECONDS or
    <default> seconds when it is unset."""
    limit = int(os.environ.get("TEST_LIMIT_SECONDS", str(default)))

    @pytest.fixture(autouse=True)
    def within_the_test_limit(request):
        def expired(signum, frame):
            message = f"{request.node.nodeid} did not end within TEST_LIMIT_SECONDS={limit}"
            request.session.shouldstop = message
            raise LimitExceeded(message)

        previous = signal.signal(signal.SIGALRM, expired)
        signal.alarm(limit)
        yield
        signal.alarm(0)
        signal.signal(signal.SIGALRM, previous)

    return within_the_test_limit
