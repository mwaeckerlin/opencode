# pip-audit for tests/audit.sh: the requirements of the browser suite of
# tests/e2e, which pip resolves at the build of its image on the Python of
# python:slim. The audit runs when a container of this image starts, so its
# advisories are those of that moment; it runs as an unprivileged user.
FROM python:slim
RUN pip install --no-cache-dir pip-audit
RUN useradd --create-home auditor
USER auditor
WORKDIR /audit
COPY --from=browser requirements.txt browser.txt
