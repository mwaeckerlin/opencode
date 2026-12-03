- 2026-12-03 **1.0.6**
    - Tests build private images and keep checkout locks through cleanup. Ownership checks preserve foreign or unlabelled containers, idle volumes and networks, and report failed discovery or cleanup.
    - Negative checks distinguish measured credential, network and session absence from failed commands. Delegation refusal requires an independently observed authentication response, and failed restarts or DNS resets fail their dependent checks.
    - Image probes are cleaned up after interruption, and interpreter failures no longer count as proof that a program is missing. The separate Swarm runner selects the project's sandbox Dockerfile explicitly.
    - The guide separates agent use, administration and development, preserves the alert-context and credential-scope requirements, and documents the actual test groups and server API.
    - Alerts and the message after a failed subscription model end with «Sign in again:» and the address of the login page; before, the line read «Sign in to the subscriptions again:».
    - Tests: a browser test opens the alert session in the web interface, checks that the whole line with the login address is visible, and saves a picture of it with a record of the image, the test and the sources it shows; a picture whose sources changed during the run is marked as not current and fails the test.
    - Tests: `npm run test:audit` checks the Python packages of the browser tests with pip-audit and keeps the report.
    - Tests: a second interruption no longer stops the removal of the test containers and images, and another test run of the same checkout is refused until that removal has ended.

- 2026-12-01 **1.0.5**
    - OpenCode works with the tools of GitHub, Gitea and GitLab through their MCP servers: the gateway forwards `/mcp/github`, `/mcp/gitea` and `/mcp/gitlab` where `MCP_GITHUB_URL`, `MCP_GITEA_URL` or `MCP_GITLAB_URL` is set, with the token of that MCP server where one is set, and the sandbox names them in `OPENCODE_GATEWAY_MCP_SERVERS`; the sandbox holds no token, and a forge that is not set answers 404 and never reaches Hindsight
    - Fix: the model list offers the models of LiteLLM alone; the models of OpenCode Zen, whose calls went from the sandbox straight to opencode.ai past the gateway, no longer stand in it; the sandbox is built on `mwaeckerlin/sandbox-base` 1.0.4, which carries the correction
    - Fix: a stream the sandbox closes, such as the event stream of an MCP server, is closed behind the gateway as well, and the head of a stream reaches the sandbox before its first event
    - `OPENCODE_ALERT_PORT` serves the alert relay on a port of its own, which answers `/alert` and nothing else; without it the alerts stay on the port of the web interface
    - `OPENCODE_LISTEN_HOST` keeps the web interface and its API on the address of one network, such as the network of the agents, so a network that carries only the alert senders reaches the alert port alone; the web interface answers on the address of the container in the network the name resolves into, also where the name resolves to another address of that network which no container holds, as the name of a Swarm service with `endpoint_mode: vip` resolves to its virtual address
    - `OPENCODE_ALERT_HOST` keeps the alert port on the address of the network of Grafana and Alertmanager, so the sandboxes and the agents reach no alert port; without it the alert port answers on every address, as before
    - `OPENCODE_GATEWAY_LISTEN_HOST` keeps the gateway on the address of the network of the sandboxes and its loopback address, so LiteLLM, Hindsight and the MCP servers on its other network reach no key through it; without it the gateway answers on every address, as before
    - `OPENCODE_LISTEN_TIMEOUT` (default 120 seconds): the sandbox and the gateway wait at their start for the name of `OPENCODE_LISTEN_HOST`, `OPENCODE_ALERT_HOST` or `OPENCODE_GATEWAY_LISTEN_HOST` when the service behind it starts later, as in a Swarm, and then stop with a message that names both settings
    - Tests: a red test group no longer stops the groups after it, and `npm test -- --from <group> --to <group>` runs a part of them
    - Fix: a user name and password in an upstream address of the gateway reach that upstream alone; the start message, the log and the answer of an unreachable upstream leave them out, and a wrong address stops the start with a message that names the setting and never its value
    - Build: a push stops the running build of an earlier commit of the same branch; a build started by hand runs to its end
    - Tests: the image of the browser tests installs libatomic, which the Playwright driver needs and `python:slim` no longer carries
    - README: users sign in at an OpenID Connect identity provider such as Authentik through the OIDC sign-in of `mwaeckerlin/reverse-proxy` in front of the web interface, at the root and below a base path, while the alert relay stays outside the sign-in with its own token; the example is tested with the reverse proxy and an oauth2-proxy

- 2026-11-01 **1.0.4**
    - `BIND_ADDRESS` limits the port that the sample stack publishes to one address of the host, `127.0.0.1` for the local machine alone; without it the port stays on every address, IPv4 and IPv6, as before
    - With the address of the login page of the LiteLLM subscriptions, the web interface shows the link «Subscription login» in a narrow bar above the interface, at the root and below a base path
    - When a subscription model fails, its session gets a message with the error and the login link, which the model does not answer
    - Alerts of Grafana and Alertmanager arrive in a session «Alerts» of their own, authenticated by a token whose digest alone the sandbox holds, with the login link at their end

- 2026-10-27 **1.0.3**
    - README: `OPENCODE_SMALL_MODEL` of `mwaeckerlin/sandbox-base` names the model of LiteLLM for small tasks such as session titles

- 2026-10-27 **1.0.2**
    - The web interface can be served below a path such as `/opencode`, with its page, files, server calls, live updates and terminal connections; the reverse proxy forwards the path unchanged, `/opencode` leads to `/opencode/`, agents of the stack keep reaching the server at its root, and a wrong path stops the start with a message that names the setting

- 2026-10-27 **1.0.1**
    - OpenCode and the configuration from the environment come with `mwaeckerlin/sandbox-base`, so the agents Hermes and OpenClaw run the same release in their own sandboxes; this image runs it as the central server with the web interface, unchanged for its users

- 2026-09-29 **1.0.0**
    - OpenCode with its web interface in a sandbox that holds no key, and a gateway that holds the keys and adds them to every model and memory call
    - Models through LiteLLM and two Hindsight memory banks, one shared with the other agents and one of its own, all configured from the environment
    - One central server for the web interface and for other agents such as Hermes and OpenClaw, which send it development tasks and get the answer back; every key and the server password are optional
    - Published for amd64 and arm64, built, tested and published automatically on every change and every week
