# Open Tasks

One line per task, newest on top: date, status, who asked. An entry is removed when the task is implemented, entered in [FEATURES.md](FEATURES.md), tested green and entered in [TESTS.md](TESTS.md).

## Maintainer orders

- 2026-11-29 · documented, `npm test` green locally on 2026-11-30, adapted on 2026-12-01 to reverse-proxy 2.0.10, which serves `/alert` without the slash; the pipeline of 1.0.5 is the regression and needs `mwaeckerlin/reverse-proxy` 2.0.10 on Docker Hub · Marc: every tool that needs a sign-in offers OIDC; OpenCode through the OIDC sign-in of `mwaeckerlin/reverse-proxy`, the alert relay outside it (F20)

- 2026-11-04 · implemented, test run waits for the machine (parlwin first) · development/coder, the same on the gateways of opencode, openclaw and hermes: the start waits `OPENCODE_LISTEN_TIMEOUT` seconds (120) for the name of a listen host or an alert host (F6, F18)

- 2026-11-03 · in work · review of development/coder: every listener of the sandbox and the gateway answers in the network it serves alone, such as `OPENCODE_ALERT_PORT` in the network of Alertmanager and Grafana and not in the network of the sandbox (F18)
- 2026-11-03 · code and unit test done (`listenAddresses()`), the Swarm test `tests/run-swarm.sh` waits for the decision on its privileged `docker:dind` and is not part of `npm test` · review of development/coder: `OPENCODE_LISTEN_HOST` in a Swarm, where a service name or alias resolves to the virtual IP of the service, which no container can bind (F18)
- 2026-11-03 · waiting for the published image of mwaeckerlin/mcp-gitea · review of development/coder: the end-to-end test runs the real `mwaeckerlin/mcp-gitea` in place of `tests/e2e/mcp-simulated` once its image is published (F19)
- 2026-11-02 · implemented, test run and review of development/coder open · Marc through development/coder (prompt log development, 2026-11-02 (5): «GitHub, GitLab, Gitea: Vorschlag → ja»): the gateway forwards `/mcp/github`, `/mcp/gitea` and `/mcp/gitlab`, the sandbox connects them as MCP servers and holds no token (F19)
- 2026-11-02 · implemented, test run open · development/coder: the model list offers the models of LiteLLM alone, no model of OpenCode Zen (F2, through `mwaeckerlin/sandbox-base` 1.0.4)
- 2026-11-01 · implemented, test run and review of development/coder open · development/coder: the alert relay on a port of its own, the web interface on the address of one network (F18)

- 2026-10-31 · implemented, test run and review of development/coder open · Marc through development/coder (prompt log development, 2026-10-31 (6), (7), (10)): the login link of the LiteLLM subscriptions in the web interface (F15), alerts of Grafana and Alertmanager in a fixed alert session (F16), the login link in the chat when a subscription model fails (F17)
- 2026-10-31 · implemented, test run open · session mwaeckerlin: the published port lies on every address of the host again unless `BIND_ADDRESS` names one (F14)
