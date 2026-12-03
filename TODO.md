# Tasks

Tasks appear newest first, with their date, status and requester. Remove an entry once it is implemented, recorded in [FEATURES.md](FEATURES.md), tested successfully and covered in [TESTS.md](TESTS.md).

## Maintainer orders

- 2026-11-04 · implemented, test run waits for the machine (parlwin first) · development/coder, the same on the gateways of opencode, openclaw and hermes: the start waits `OPENCODE_LISTEN_TIMEOUT` seconds (120) for the name of a listen host or an alert host (F6, F18)

- 2026-11-03 · in work · review of development/coder: every listener of the sandbox and the gateway answers in the network it serves alone, such as `OPENCODE_ALERT_PORT` in the network of Alertmanager and Grafana and not in the network of the sandbox (F18)
- 2026-11-03 · code and unit test done (`listenAddresses()`), the Swarm test `tests/run-swarm.sh` waits for the decision on its privileged `docker:dind` and is not part of `npm test` · review of development/coder: `OPENCODE_LISTEN_HOST` in a Swarm, where a service name or alias resolves to the virtual IP of the service, which no container can bind (F18)
- 2026-11-03 · real-image integration pending · review of development/coder: replace `tests/e2e/mcp-simulated` with the real `mwaeckerlin/mcp-gitea` after verifying the published image and its contract (F19)
- 2026-11-02 · implemented, test run and review of development/coder open · Marc through development/coder (prompt log development, 2026-11-02 (5): «GitHub, GitLab, Gitea: Vorschlag → ja»): the gateway forwards `/mcp/github`, `/mcp/gitea` and `/mcp/gitlab`, the sandbox connects them as MCP servers and holds no token (F19)
- 2026-11-02 · implemented, test run open · development/coder: the model list offers the models of LiteLLM alone, no model of OpenCode Zen (F2, through `mwaeckerlin/sandbox-base` 1.0.4)
- 2026-11-01 · implemented, test run and review of development/coder open · development/coder: the alert relay on a port of its own, the web interface on the address of one network (F18)

- 2026-10-31 · implemented, test run and review of development/coder open · Marc through development/coder (prompt log development, 2026-10-31 (6), (7), (10)): the login link of the LiteLLM subscriptions in the web interface (F15), alerts of Grafana and Alertmanager in a fixed alert session (F16), the login link in the chat when a subscription model fails (F17)
- 2026-10-31 · implemented, test run open · session mwaeckerlin: the published port lies on every address of the host again unless `BIND_ADDRESS` names one (F14)
