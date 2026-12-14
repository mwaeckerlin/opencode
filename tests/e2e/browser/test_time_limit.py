"""The time limit of one browser test (time_limit.py, TEST_LIMIT_SECONDS): a test
that waits inside a call of Playwright past its limit fails with its name,
pytest starts no further test and prints the summary of its tests."""
import os
import pathlib
import subprocess
import sys

# a test that waits 5 s in Playwright under a limit of 2 s, and one after it
# on the same browser
TESTS = '''
ENGINES = ["chromium"]


def test_waits_past_the_limit(page):
    page.wait_for_timeout(5000)


def test_after_the_limit(page):
    page.goto("about:blank")
'''


def test_a_test_past_its_limit_fails_with_its_name_and_stops_the_suite(tmp_path):
    for name in ("conftest.py", "time_limit.py"):
        (tmp_path / name).write_text(pathlib.Path(__file__).with_name(name).read_text())
    (tmp_path / "test_limited.py").write_text(TESTS)
    environment = dict(os.environ, TEST_LIMIT_SECONDS="2", ENGINES="chromium")
    run = subprocess.run(
        [sys.executable, "-m", "pytest", "-v", "--tb=short", "-W", "error", "-p", "no:cacheprovider", str(tmp_path)],
        cwd=tmp_path, env=environment, capture_output=True, text=True, timeout=120)
    output = run.stdout + run.stderr
    assert run.returncode != 0, output
    assert ("LimitExceeded: test_limited.py::test_waits_past_the_limit[chromium] "
            "did not end within TEST_LIMIT_SECONDS=2") in output, output
    assert "test_after_the_limit" not in output, output
    assert "short test summary info" in output and "1 failed" in output, output
