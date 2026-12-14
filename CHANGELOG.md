- 2026-12-14 **1.0.7**
    - Fix: the image builds again with OpenCode 2, which `mwaeckerlin/sandbox-base` now carries; the web interface works at the root and below a base path, with its server API under `/api/`
    - Agents that delegate tasks use the API of OpenCode 2: they create a session with `POST /api/session`, post the task to `/api/session/<id>/prompt`, wait with `/api/experimental/session/<id>/wait` and read the answer from `/api/session/<id>/message`; the health check of the server is `/api/info`, and `opencode run --server` replaces `opencode run --attach`, which OpenCode 2 no longer offers. The README shows the new example, which reads every page of the messages, ends each request after 30 seconds and the wait after 600 seconds, and exits with an error when the run does not end in time or does not succeed
    - Behind the sign-in at the identity provider, OpenCode asks for no second login: without a server password the sandbox lets every request in that reaches it, as before, although OpenCode 2 itself always demands a password
    - A configured server password still protects the web interface, its files and the API; `OPENCODE_PASSWORD`, the name OpenCode 2 reads, works as well as `OPENCODE_SERVER_PASSWORD`, and setting both stops the start
    - Alerts reach the alert session through the API of OpenCode 2, and the login link reaches the session of a failed subscription model; the web interface shows both in the session, and neither starts an answer of the model. The next run of the session, or one that is running, takes them as input to the agent; the README describes what that means for the text of an alert
    - `OPENCODE_RETRY_DELAYS` (default `1,2,5,10,30,60` seconds) sets the pauses before the alert relay searches the alert session again, which were fixed at 1, 2, 5, 10 and 30 seconds and then every minute, and before the plugin of the login link subscribes again to an event stream of OpenCode that ended or failed, which it now does after the same pauses; the front process hands the pauses it takes to OpenCode, and the plugin, started without it and with a value that is no list of seconds, logs the value and does not subscribe again
    - `opencode models` and `opencode mcp list` work in the sandbox: OpenCode 2 writes the file of their background service into `OPENCODE_CONFIG_DIR`, where the user of the image may now create files; the plugin and every other name OpenCode loads from there belong to root, so the user can neither replace the plugin nor add a plugin, an agent, a command, a skill, a configuration or instructions there; its own configuration directory and the `.opencode` directory of a project in `/workspace` stay the user's, and OpenCode loads plugins from them as before
    - README: OpenCode behind Traefik with the forward auth of an Authentik outpost, at the root and below `/opencode`, with the alert relay outside the sign-in; the oauth2-proxy example sets `OAUTH2_PROXY_INSECURE_OIDC_ALLOW_UNVERIFIED_EMAIL: "true"`, since Authentik sends `email_verified: false`; it names when that setting is safe and the scope mapping that replaces it, and sets `OAUTH2_PROXY_EMAIL_DOMAINS: "*"` beside it; the Traefik example names when `trustForwardHeader` is safe
    - Every published image passed the sign-in tests: Chromium and Firefox sign in at a real Authentik in its newest release and then use the web interface and the API at the root and below `/opencode` without a second login or a consent page, behind the reverse proxy with oauth2-proxy and behind Traefik with the forward auth of an Authentik outpost; the tests also show that oauth2-proxy signs in with Authentik only with `OAUTH2_PROXY_INSECURE_OIDC_ALLOW_UNVERIFIED_EMAIL: "true"`
    - For developers of the image: the pipeline tests the pushed images in four jobs per architecture, and a test run that hangs ends with its cause before its job reaches 20 minutes; `npm test` prints the duration of each group, and the README names the settings of the test runs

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
