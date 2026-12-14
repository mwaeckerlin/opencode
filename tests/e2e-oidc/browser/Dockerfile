# pytest with Playwright, Chromium and Firefox for tests/run-oidc-e2e.sh, the
# same packages and the same time limit of one test (time_limit.py) as the
# browser of tests/e2e (build context e2e-browser), run as an unprivileged
# user; the Python packages live in a virtual environment of their own
FROM python:slim
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/playwright
ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/opt/venv/bin
WORKDIR /tests
# the Node.js of the Playwright driver links libatomic, which python:slim lacks
RUN apt-get update && apt-get install -y --no-install-recommends libatomic1 && rm -rf /var/lib/apt/lists/*
RUN python -m venv /opt/venv
RUN /opt/venv/bin/pip install --no-cache-dir --upgrade pip
COPY --from=e2e-browser requirements.txt ./
RUN /opt/venv/bin/pip install --no-cache-dir -r requirements.txt
RUN /opt/venv/bin/playwright install --with-deps chromium firefox
RUN useradd --create-home tester
COPY --from=e2e-browser time_limit.py ./
COPY conftest.py test_*.py ./
USER tester
CMD ["/opt/venv/bin/pytest", "-v", "--tb=short", "-W", "error", "-p", "no:cacheprovider"]
