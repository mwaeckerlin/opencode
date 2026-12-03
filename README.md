# OpenCode Docker images

Run one OpenCode server for browser users and other agents. The supplied stack connects it to LiteLLM models, Hindsight memory and forge MCP servers through a gateway that holds their access credentials outside the agent container.

- `mwaeckerlin/opencode:sandbox` runs [OpenCode] with its web interface and the tools from [mwaeckerlin/sandbox-base]. Its workspace persists in a Docker volume.
- `mwaeckerlin/opencode:gateway` forwards model, memory and forge requests and adds the corresponding credentials from Docker secrets. The sample sandbox network connects only these two services.

The agent can use the upstream permissions granted to the gateway. The optional password for OpenCode's own server belongs to the sandbox and can be read by the agent. [FEATURES.md](FEATURES.md) lists the capabilities; [TESTS.md](TESTS.md) records their checks.

## Usage

Open the web address supplied by the administrator, or port 4096 of the sandbox in the sample stack. The web interface and delegating agents use the same OpenCode server and workspace. The administrator selects the available LiteLLM models and, with the default bank names, connects shared and agent-specific Hindsight memory banks. An empty bank name disables that connection.

### Delegation API

The central server accepts tasks from Hermes, OpenClaw and other agents on a network that reaches port 4096. To receive the answer in the calling conversation, create a session and post a message through the [server API](https://github.com/anomalyco/opencode/blob/v1.19.4/packages/web/src/content/docs/server.mdx). The message response includes the answer's text parts. This example reads the optional server password from the process environment:

```bash
python3 - <<'PY'
import base64
import json
import os
import urllib.request

server = "http://opencode-sandbox:4096"
headers = {"Content-Type": "application/json"}
password = os.environ.get("OPENCODE_SERVER_PASSWORD")
if password:
    credentials = base64.b64encode(("opencode:" + password).encode()).decode()
    headers["Authorization"] = "Basic " + credentials

def post(path, body):
    request = urllib.request.Request(server + path, json.dumps(body).encode(), headers)
    with urllib.request.urlopen(request) as response:
        return json.load(response)

session = post("/session", {})
answer = post("/session/" + session["id"] + "/message", {
    "model": {"providerID": "litellm", "modelID": "<model>"},
    "parts": [{"type": "text", "text": "<task>"}],
})
print("\n".join(part["text"] for part in answer["parts"] if part["type"] == "text"))
PY
```

`opencode run --attach http://opencode-sandbox:4096 --model litellm/<model> "<task>"` also delegates a task to this server. Use the HTTP API when the caller needs the response text directly. In the referenced OpenCode 1.19.4 [`run.ts`](https://github.com/anomalyco/opencode/blob/v1.19.4/packages/opencode/src/cli/cmd/run.ts), `finish()` returns without awaiting the event loop in attach mode. The attachment check recognizes the CLI's reported model header; the separate HTTP check verifies the returned answer.

With a server password, the API uses HTTP Basic authentication with username `opencode`. `opencode run` reads `OPENCODE_SERVER_PASSWORD`; its `--password` option also exists, but supplying credentials through the environment keeps them out of the command arguments.

### Subscription login

When the administrator sets `LITELLM_SUBSCRIPTION_LOGIN_URL`, the web interface shows a **Subscription login** link in a bar above the OpenCode interface. It opens the LiteLLM subscription page in another window.

A failed subscription model also adds its error and the login link to the session, without asking the model for another response:

```text
The subscription model mysubs/gpt-5 failed: litellm.AuthenticationError: …

Sign in again: https://litellm.example.com/mysubs
```

The plugin identifies subscription models by provider `litellm` and the prefix in `LITELLM_SUBSCRIPTION_MODEL_PREFIX`, which defaults to `mysubs/`. It posts this link for every failure of a matching model. The link is also shown when signing in cannot fix the reported cause. Responses stopped by the user and failures of other models add no link.

### Chat alerts

With the alert relay enabled, Grafana and Alertmanager messages appear in the session named by `OPENCODE_ALERT_SESSION_TITLE`, which defaults to **Alerts**. OpenCode does not generate a model response to an incoming alert. The relay reuses that session after a restart and creates it again if it was deleted. Alerts include the subscription login link when one is configured.

## Administration

### Installation

[docker-compose.yml](docker-compose.yml) defines the sandbox, gateway, persistent workspace and gateway secrets. The sandbox uses the internal `sandbox` network; the gateway also joins `services`. Connect LiteLLM, Hindsight and any configured forge MCP servers to the gateway's upstream network, and set their addresses in the gateway. The sample expects LiteLLM at `http://litellm:4000` and Hindsight at `http://hindsight:8888`.

Provide the sample's `OPENCODE_LITELLM_KEY` and `OPENCODE_HINDSIGHT_KEY` through the process environment used by Compose. It mounts them as secrets in the gateway. Use a LiteLLM virtual key scoped to this agent's models and budget. Keep the master key outside this stack. A deployment that omits credentials must also adjust the sample's secret declarations and configure its upstream services to accept unauthenticated gateway requests.

```bash
docker compose up -d --build
```

Persist the `workspace` volume. A user who can reach the OpenCode API can control the agent and its tools. Configure the [server password](#sandbox) or [OIDC sign-in](#oidc-sign-in), and limit access to the required networks. [Ports](#ports) explains the sample's host bindings.

### Operation

Inspect the sample stack's state and logs with:

```bash
docker compose ps
docker compose logs opencode-sandbox opencode-gateway
```

The [sandbox health check](Dockerfile.sandbox) tests whether its configured TCP port accepts a connection. The [gateway health check](Dockerfile.gateway) requests its local `/health` endpoint, which answers without contacting upstream services. A healthy container therefore confirms its local listener; it does not prove that a model request, memory call or forge operation succeeds. Check those operations through OpenCode with the deployment's configured services.

Keep the `workspace` volume when replacing containers. `docker compose down` stops the sample stack; `docker compose up -d --build` rebuilds and starts it with the existing volume.

### Below a base path

With `OPENCODE_BASE_PATH`, the sandbox itself serves the web interface below that path: the page, its files, every API call, the event stream, the websockets of the terminal and its redirects. The reverse proxy forwards the path unchanged, with no StripPrefix and no rewriting of pages or bundles. The bare path `/opencode` redirects to `/opencode/`. Agents of the stack keep addressing the server at its root, `http://opencode-sandbox:4096`.

```yaml
services:
  opencode-sandbox:
    image: mwaeckerlin/opencode:sandbox
    environment:
      OPENCODE_GATEWAY_URL: http://opencode-gateway:8080
      OPENCODE_MODELS: gpt-4o-mini
      OPENCODE_BASE_PATH: /opencode
      OPENCODE_SERVER_PASSWORD_FILE: /run/secrets/opencode_server_password
    secrets:
      - opencode_server_password
    volumes:
      - workspace:/workspace
    networks:
      - sandbox
      - proxy
    deploy:
      labels:
        traefik.enable: "true"
        traefik.http.routers.opencode.rule: PathPrefix(`/opencode`)
        traefik.http.services.opencode.loadbalancer.server.port: "4096"
```

A stack that strips the path at the proxy drops the StripPrefix middleware when it sets `OPENCODE_BASE_PATH`; a `command` of the stack replaces the start of the image, and OpenCode then serves at the root only.

### GitHub, Gitea and GitLab

OpenCode uses the tools of GitHub, Gitea and GitLab through their MCP servers, such as [mwaeckerlin/mcp-github] and [mwaeckerlin/mcp-gitea], which hold the token of the forge. The gateway forwards `/mcp/github`, `/mcp/gitea` and `/mcp/gitlab` to the server named in `MCP_GITHUB_URL`, `MCP_GITEA_URL` and `MCP_GITLAB_URL`, each only where it is set, and the sandbox names the same servers in `OPENCODE_GATEWAY_MCP_SERVERS`, so OpenCode connects them as the MCP servers `github`, `gitea` and `gitlab`:

```yaml
services:
  opencode-sandbox:
    image: mwaeckerlin/opencode:sandbox
    environment:
      OPENCODE_GATEWAY_MCP_SERVERS: github,gitea
  opencode-gateway:
    image: mwaeckerlin/opencode:gateway
    environment:
      MCP_GITHUB_URL: http://mcp-github:4000
      MCP_GITEA_URL: http://mcp-gitea:4000
```

Forge access tokens stay in their MCP servers. If an MCP server also requires a token for incoming requests, such as `MCP_AUTH_TOKEN` in [mwaeckerlin/mcp-github], the gateway reads it from `MCP_GITHUB_AUTH_TOKEN_FILE`, `MCP_GITEA_AUTH_TOKEN_FILE` or `MCP_GITLAB_AUTH_TOKEN_FILE`. The sandbox holds neither token. An unconfigured forge returns 404 at the gateway and never reaches Hindsight.

### Alert relay

The relay accepts webhooks with its own bearer token. It stores only the token's SHA-256 digest in the sandbox.

| | |
| --- | --- |
| URL | `http://opencode-sandbox:4096/alert` from a network the sender shares with the sandbox; behind a reverse proxy below a base path, such as `https://swarm-01/opencode/alert` |
| Method | `POST` or `PUT` |
| Authentication | `Authorization: Bearer <alert token>`; the sandbox holds the SHA-256 digest of the token alone |
| Payload | the default JSON of a Grafana webhook (its `title` and `message` become the message), the JSON of an Alertmanager webhook (one line per alert: status, `alertname`, `summary` or `description`, `generatorURL`), any other JSON as it stands, or plain text; at most `OPENCODE_ALERT_MAX_BYTES` |
| Answer | `200` with `{"session": "<id>", "message": "<id>"}`; `401` without the right token, `400` for an empty body, `405` for another method, `413` for a larger body, `502` with the cause where OpenCode does not take it |

Generate a token without a trailing line break and calculate its digest. Give the token to the sender and set `OPENCODE_ALERT_TOKEN_SHA256` in the sandbox to the digest:

```bash
openssl rand -hex 32 | tr -d '\n' > opencode-alert-token
sha256sum < opencode-alert-token
```

In Grafana, configure a Webhook contact point with the URL and method `POST`. Set Authentication Header Scheme to `Bearer` and Authentication Header Credentials to the token. In Alertmanager, configure the receiver's token file:

```yaml
receivers:
  - name: opencode
    webhook_configs:
      - url: http://opencode-sandbox:4096/alert
        http_config:
          authorization:
            type: Bearer
            credentials_file: /etc/alertmanager/opencode-alert-token
```

#### Alert port

On the web port, an alert sender can also reach the OpenCode API. Without a server password, that API gives the sender control of the agent. `OPENCODE_ALERT_PORT` provides a separate port for `/alert` and returns 404 for every other path. To restrict access by network, set `OPENCODE_LISTEN_HOST` to an alias on the agents' network and `OPENCODE_ALERT_HOST` to an alias on the alerts' network. The web interface then listens on the agents' network and loopback, while the alert port listens only on the alerts' network:

```yaml
services:
  opencode-sandbox:
    image: mwaeckerlin/opencode:sandbox
    environment:
      OPENCODE_ALERT_TOKEN_SHA256: <digest of the alert token>
      OPENCODE_ALERT_PORT: "4097"
      OPENCODE_ALERT_HOST: opencode-alerts
      OPENCODE_LISTEN_HOST: opencode-agents
    networks:
      agents:
        aliases: [opencode-agents]
      alerts:
        aliases: [opencode-alerts]
  alertmanager:
    image: prom/alertmanager
    networks:
      - alerts
networks:
  agents:
  alerts:
```

In this example, Alertmanager sends to `http://opencode-sandbox:4097/alert`. Agents use `http://opencode-sandbox:4096`, and the image's health check uses loopback.

### Sandbox

| Variable | Default | Description |
| --- | --- | --- |
| `OPENCODE_GATEWAY_URL` | `http://opencode-gateway:8080` | Address of the gateway |
| `OPENCODE_MODELS` | *(empty)* | Comma separated model names of LiteLLM; the first one is the default model |
| `OPENCODE_SMALL_MODEL` | *(empty)* | LiteLLM model for small tasks such as session titles; it is also added to the available models. Empty lets OpenCode choose |
| `HINDSIGHT_SHARED_BANK` | `shared` | Shared memory bank, connected as `hindsight-shared`. Empty disables this connection |
| `HINDSIGHT_OWN_BANK` | `opencode` | This agent's memory bank, connected as `hindsight-own`. Empty disables this connection; the reserved bank IDs `github`, `gitea` and `gitlab` prevent startup |
| `OPENCODE_GATEWAY_MCP_SERVERS` | *(empty)* | Comma separated MCP servers of the forges that the gateway forwards, any of `github`, `gitea` and `gitlab`; empty: none. Another name stops the start |
| `OPENCODE_PORT` | `4096` | Port of the web interface; not `14096`, where OpenCode itself listens behind `OPENCODE_BASE_PATH` |
| `OPENCODE_BASE_PATH` | *(empty)* | Path below which the web interface is served, such as `/opencode`; empty or `/` serves at the root. A value without a leading slash, with a space, or with a `.` or `..` segment stops the start with a message that names the variable |
| `OPENCODE_SERVER_PASSWORD_FILE` | *(empty)* | Docker secret containing the optional server password. Browser users and attaching agents authenticate as `opencode`. A missing, unreadable or empty file prevents startup. Set this or `OPENCODE_SERVER_PASSWORD`, never both |
| `OPENCODE_SERVER_PASSWORD` | *(empty)* | Optional server password supplied directly through the process environment. The agent can read it, including when it was loaded from a file. Without either password setting, the server is open to whoever reaches port 4096 |
| `LITELLM_SUBSCRIPTION_LOGIN_URL` | *(empty)* | Address of the login page of the LiteLLM subscriptions, http or https, such as `https://litellm.example.com/mysubs`; with it, the web interface shows the link «Subscription login», and a failed subscription model posts it into its session. Any other value stops the start with a message that names the variable |
| `LITELLM_SUBSCRIPTION_MODEL_PREFIX` | `mysubs/` | Start of the names of the LiteLLM models that run on a subscription |
| `OPENCODE_ALERT_TOKEN_SHA256` | *(empty)* | SHA-256 digest of the alert token, 64 hexadecimal digits; with it, `/alert` takes alerts into the alert session. Any other value stops the start |
| `OPENCODE_ALERT_SESSION_TITLE` | `Alerts` | Title of the alert session, one line of at most 200 characters |
| `OPENCODE_ALERT_MAX_BYTES` | `1048576` | Largest alert the relay takes, in bytes; a larger one answers 413 |
| `OPENCODE_ALERT_PORT` | *(empty)* | Port of its own for the alert relay, which answers `/alert` alone and 404 for every other path; empty: `/alert` on `OPENCODE_PORT`. Needs `OPENCODE_ALERT_TOKEN_SHA256` |
| `OPENCODE_LISTEN_HOST` | *(empty)* | Host name or address of the container, such as the alias of one network; the web interface answers on the address of the container in each network the name resolves into and on the loopback address; empty: every address. A name without an address, or one in no network of the container, stops the start |
| `OPENCODE_LISTEN_TIMEOUT` | `120` | Seconds the start waits for the name of `OPENCODE_LISTEN_HOST` or `OPENCODE_ALERT_HOST` to resolve, for a service behind the name that starts later, as in a Swarm; after that the start stops with a message that names the setting of the name and this one, and a restart of the container tries again. 1 to 99999 |
| `OPENCODE_ALERT_HOST` | *(empty)* | Host name or address of the container, such as the alias of the network of Grafana and Alertmanager; the alert port answers on the address of the container in each network the name resolves into, and on no other; empty: every address. Needs `OPENCODE_ALERT_PORT`; a name without an address, or one in no network of the container, stops the start |

OpenCode and the configuration wrapper come from [mwaeckerlin/sandbox-base]. With a gateway URL set, its `opencode` command builds `OPENCODE_CONFIG_CONTENT` from these variables unless that JSON configuration is already supplied. A preconfigured `OPENCODE_CONFIG_CONTENT` bypasses this generation and uses the supplied configuration. `/entrypoint.sh --print-config` prints the resulting JSON. OpenCode updates arrive through a new build of the base image. Automatic updates, model-list downloads and language-server downloads are disabled because the sandbox has no internet route.

- `/workspace` — the working directory of the agent; persist it.

### Gateway

| Variable | Default | Description |
| --- | --- | --- |
| `LITELLM_URL` | `http://litellm:4000` | LiteLLM, receives `/v1/…` |
| `HINDSIGHT_URL` | `http://hindsight:8888` | Hindsight, receives `/mcp/…` |
| `LITELLM_API_KEY_FILE` | *(empty)* | File with the LiteLLM key, a Docker secret; a scoped virtual key, never the master key; optional |
| `HINDSIGHT_API_KEY_FILE` | *(empty)* | File with the Hindsight tenant key, a Docker secret; optional |
| `MCP_GITHUB_URL` | *(empty)* | MCP server of GitHub, such as `http://mcp-github:4000`, receives `/mcp/github…` without that part of the path; empty: `/mcp/github` answers 404 |
| `MCP_GITEA_URL` | *(empty)* | MCP server of Gitea, receives `/mcp/gitea…` in the same way; empty: 404 |
| `MCP_GITLAB_URL` | *(empty)* | MCP server of GitLab, receives `/mcp/gitlab…` in the same way; empty: 404 |
| `MCP_GITHUB_AUTH_TOKEN_FILE` | *(empty)* | File with the token the MCP server of GitHub demands, such as its `MCP_AUTH_TOKEN`, a Docker secret; optional, needs `MCP_GITHUB_URL` |
| `MCP_GITEA_AUTH_TOKEN_FILE` | *(empty)* | The same for the MCP server of Gitea; optional, needs `MCP_GITEA_URL` |
| `MCP_GITLAB_AUTH_TOKEN_FILE` | *(empty)* | The same for the MCP server of GitLab; optional, needs `MCP_GITLAB_URL` |
| `OPENCODE_GATEWAY_PORT` | `8080` | Port of the gateway |
| `OPENCODE_GATEWAY_LISTEN_HOST` | *(empty)* | Host name or address of the gateway, such as its alias on the network of the sandboxes; the gateway answers on the address of the container in each network the name resolves into and on the loopback address of its health check, so its other networks, such as the one of LiteLLM, Hindsight and the MCP servers, reach no key through it; empty: every address. A name without an address, or one in no network of the container, stops the start |
| `OPENCODE_LISTEN_TIMEOUT` | `120` | Seconds the gateway waits at its start for the name of `OPENCODE_GATEWAY_LISTEN_HOST` to resolve; after that the start stops with a message that names both settings. 1 to 99999 |

An upstream address may carry a user name and password, such as `https://user:password@litellm:4000`; the gateway sends them to that upstream alone, as basic authentication where the route has no key file, and its log and its answers name the address without them.

Key files are optional. The gateway removes OpenCode's placeholder Authorization header and adds a bearer token only when that route has a key file. Credentials in an upstream URL can still supply Basic authentication. Each route uses only its own configured credentials.

The gateway forwards `/v1/…`, configured forge routes under `/mcp/github`, `/mcp/gitea` and `/mcp/gitlab`, and memory requests under `/mcp/…`. It answers `/health` locally. Other paths and paths containing a `.` or `..` segment return 404. When the sandbox closes a stream, including an MCP event stream, the gateway closes the upstream stream too.

### Ports

The sandbox serves the web interface on port `4096`. [docker-compose.yml](docker-compose.yml) publishes it on every address of the host, IPv4 and IPv6, as long as `BIND_ADDRESS` is unset or empty. `BIND_ADDRESS` limits it to one address of the host: `127.0.0.1` serves the local machine alone, an IPv6 address stands in brackets, such as `[::1]`. `0.0.0.0` publishes on every IPv4 address and on no IPv6 address. The gateway listens on port `8080` for the sandbox only; never publish it.

### OIDC Sign-In

OpenCode's documented server authentication uses HTTP Basic with username `opencode`; it has no documented OIDC configuration. To use an identity provider such as Authentik, put [mwaeckerlin/reverse-proxy] in front of the sandbox. Its `OIDC_AUTH` setting sends requests without a session through oauth2-proxy to the identity provider, using the authorization code flow with PKCE. The reverse-proxy README explains the oauth2-proxy and Authentik configuration. Leave both `OPENCODE_SERVER_PASSWORD_FILE` and `OPENCODE_SERVER_PASSWORD` unset to use identity-provider sign-in as the browser's only login. The sandbox requires no OIDC setting and reads no proxy user header.

Grafana and Alertmanager cannot sign in, so `<host>/alert off` keeps the alert relay outside the sign-in, and the relay checks its alert token as before:

```yaml
services:
  reverse-proxy:
    image: mwaeckerlin/reverse-proxy
    ports:
      - "${BIND_ADDRESS:+${BIND_ADDRESS:-}:}80:8080"
      - "${BIND_ADDRESS:+${BIND_ADDRESS:-}:}443:8443"
    environment:
      FORWARD: |-
        opencode.example.com        opencode-sandbox:4096
        opencode.example.com/alert  opencode-sandbox:4096
      OIDC_AUTH: |-
        opencode.example.com        oauth2-proxy:4180
        opencode.example.com/alert  off
    networks:
      - proxy-oauth2
      - proxy-opencode
  oauth2-proxy:
    image: quay.io/oauth2-proxy/oauth2-proxy
    # environment and secrets as in the README of mwaeckerlin/reverse-proxy
    networks:
      - proxy-oauth2
  opencode-sandbox:
    image: mwaeckerlin/opencode:sandbox
    environment:
      OPENCODE_GATEWAY_URL: http://opencode-gateway:8080
      OPENCODE_MODELS: gpt-4o-mini
      OPENCODE_ALERT_TOKEN_SHA256: <digest of the alert token>
      OPENCODE_LISTEN_HOST: opencode-proxy
    volumes:
      - workspace:/workspace
    networks:
      sandbox: {}
      proxy-opencode:
        aliases: [opencode-proxy]
networks:
  proxy-oauth2:
  proxy-opencode:
    internal: true
  sandbox:
    internal: true
volumes:
  workspace:
```

The gateway stands on the network `sandbox` as in [docker-compose.yml](docker-compose.yml). The network `proxy-opencode` is internal, so the sandbox keeps the gateway as its only way out; the reverse proxy publishes its ports and the oauth2-proxy reaches the identity provider through `proxy-oauth2`. The session cookie of the oauth2-proxy is marked secure, so the users open `https://opencode.example.com`, and the provider in Authentik names the redirect URI `https://opencode.example.com/oauth2/callback`. Grafana and Alertmanager send to `https://opencode.example.com/alert`.

Below a base path, such as `https://swarm.example.com/opencode` with `OPENCODE_BASE_PATH: /opencode`, the entries name the base path, and the senders send to `https://swarm.example.com/opencode/alert`:

```yaml
FORWARD: |-
  swarm.example.com/opencode        opencode-sandbox:4096
  swarm.example.com/opencode/alert  opencode-sandbox:4096
OIDC_AUTH: |-
  swarm.example.com/opencode        oauth2-proxy:4180
  swarm.example.com/opencode/alert  off
```

**Warning:** without the server password, whoever reaches port 4096 controls the agent, its tools and every call the keys of the gateway allow. Port 4096 must be reachable only through the reverse proxy. Publish no port of the sandbox, keep the web interface on the network of the reverse proxy with `OPENCODE_LISTEN_HOST`, as above, and put only the reverse proxy and the agents meant to control OpenCode on that network.

### Security

The supplied stack keeps upstream credentials in the gateway or the forge MCP server. Its generated OpenCode configuration sends a placeholder. An explicitly supplied `OPENCODE_CONFIG_CONTENT` replaces that configuration; keep upstream credentials out of it to preserve the separation. The optional OpenCode server password remains readable by the agent and grants access to its own server.

The gateway limits credential visibility, while the agent can still make every model, memory and forge call those credentials permit. Scope LiteLLM keys to the required models and budget, and forge tokens to the repositories and actions this agent needs. Forge tokens belong in the MCP servers; tokens protecting access to those MCP servers belong in the gateway.

When upstream keys or the server password are omitted, the deployment must restrict who reaches each service through its networks. An encrypted Swarm overlay containing only the intended services is one such deployment arrangement. Configure upstream services to accept the gateway without a key only within that access boundary.

Alert senders retain the bearer token; the sandbox stores its digest. The alert token permits a message in the alert session and does not grant the agent API access that its server password provides. `noReply` prevents an automatic model response to an incoming alert. The alert text remains in the session and can reach the model as conversation context when a user later writes a prompt there.

## Development

### Test groups

```bash
npm test
```

The groups run in this order: `docs`, `compose`, `unit`, `run-all`, `ownership`, `image`, `e2e` and `oidc`. They cover document references, Compose configuration, application units, the group driver, runner ownership, the headless gateway image, browser/HTTP integration and OIDC routing. [TESTS.md](TESTS.md) maps cases to their feature numbers. The image, E2E and OIDC runners each build their own private images; they do not require a preceding shared publication build.

The E2E stack includes LiteLLM with a simulated model provider, Hindsight, the gateway and sandbox, a delegating agent, Grafana and Alertmanager. It exercises prompt responses, memory banks, credential separation, alerts and the subscription login link. GitHub uses the real `mwaeckerlin/mcp-github` image; the Gitea fixture uses recorded MCP responses from `tests/e2e/mcp-simulated/record.mjs`.

Chromium and Firefox run through Playwright in a container. The browser suite covers the root interface, `/opencode` behind Traefik without StripPrefix, and subscription links. The separate OIDC stack tests the [documented reverse-proxy configuration](#oidc-sign-in) at the root and below a base path. It verifies redirects to the identity provider with PKCE and the alert relay's own token checks. That stack contains no identity provider and does not complete a provider sign-in. The reverse-proxy project tests its integration with Authentik.

A red test group does not prevent later groups from running. List the groups or resume at a named group:

```bash
npm test -- --list
npm test -- --from image
```

`npm test -- --from <group> --to <group>` includes both named groups. Unknown groups, a missing group argument and a reversed range are rejected. A failed selected group leaves later selected groups running; the driver returns failure if any selected group failed.

### Test ownership

The E2E, OIDC and Swarm runners use checkout-derived Compose projects, private build tags and locks held through cleanup. Containers, idle volumes and networks carry owner and queue labels. Removal requires successful container discovery and matching ownership, plus independent project-label and exact project-prefix discovery for volumes and networks. Missing, foreign or mixed owners and failed discovery preserve the resources and fail the run. The name-prefix check excludes unrelated names that merely contain the project name.

Default cleanup removes the owned stack, volumes and private images. Failed image discovery cannot count as confirmed absence. Cleanup failure fails an otherwise successful run and preserves an existing failure status. `npm run test:e2e -- --keep` preserves the stack and images for inspection; `--reuse` checks ownership before reusing that stack. The delegated-network address prefix comes from the checkout identity, and the Compose fixture uses that prefix for its subnet and simulated virtual address.

Image checks register cleanup before building and label interpreter probes by check run. Cleanup discovers those probes by full container ID after interruption. Bash performs signal cleanup after its foreground child ends; the lock stays held until cleanup completes. The controlled ownership suite verifies these paths, explicit Compose user precedence, failed JSON measurements and successful/refused/unmeasured observations. It complements the actual image, browser, HTTP and OIDC tests. A second INT or TERM during cleanup is ignored, so the removal ends and the lock is released only after it.

### Dependency audit

```bash
npm run test:audit
```

The audit checks the Python packages of the browser tests with pip-audit in an unprivileged container and keeps the JSON report, the messages and the exit status in `build/audit/`. It runs apart from `npm test` and needs `jq` on the host. A reported vulnerability or a package pip-audit skipped fails it.

### Swarm verification

The separate `tests/run-swarm.sh` builds `Dockerfile.sandbox` through its resolved project path, then exercises `vip` and `dnsrr` aliases inside its test daemon. It checks health and API reachability from the agents' overlay network. It remains outside `npm test` and requires the existing privileged Docker-in-Docker or Sysbox deployment choice. Controlled runner checks establish the selected Dockerfile and invocation; they do not establish a successful native Swarm run.

### Publishing

The shared [publication workflow](https://github.com/mwaeckerlin/scratch#publishing-on-docker-hub) builds and publishes both images for `linux/amd64` and `linux/arm64`.

## Internals

### Base path mechanism

OpenCode embeds its web interface in a compiled Bun executable. Its documented configuration has no base path setting. The interface requests assets and API endpoints from the origin root, such as `/assets/…`, `/session`, `/global/event` and `/pty/…`; its router reads `location.pathname` without a base path. With `OPENCODE_BASE_PATH`, the entrypoint starts a Node.js front process that adapts these requests. The same process provides the subscription login link and alert relay:

- **Front process** (`base-path/serve.mjs`): starts `opencode web` on `127.0.0.1:14096` and listens on `OPENCODE_PORT` once OpenCode answers. It takes the base path off every request and websocket upgrade below it, puts it in front of every root-absolute `Location`, and answers the bare path with a 308 to its slash form. Requests outside the base path reach OpenCode unchanged, for the health check and the agents of the stack. It stops with OpenCode, and OpenCode with it.
- **Page and files** (`base-path/configuration.mjs`): below the base path the front process writes `<script src="/opencode/opencode-base-path.js">` as the first element of the head and puts the base path in front of the `src` and `href` of the page, in front of every `url(/…)` of the stylesheets, and makes the icons of the web manifest relative to it. The content security policy of OpenCode allows only scripts of its own origin and its inline theme script, so the browser script is a file of the origin and the theme script keeps its text and its hash.
- **Requests of the bundle** (`base-path/opencode-base-path.js`): the script, loaded before the bundle, takes the base path from its own address and puts it in front of every root-absolute URL of the own origin in `fetch`, `XMLHttpRequest`, `WebSocket`, `EventSource`, workers, `window.open`, `sendBeacon`, the history, the `src`, `href` and `action` of elements, including those the bundle clones from its templates, and, with the Navigation API, a document navigation.
- **Router** (`base-path/patch-upstream.mjs`): the front process gives the router factory of Solid Router the base path when it serves the bundle, so routes, links and navigations of the interface lie below it. The patch matches the code by a pattern that does not depend on the names the minifier chose; a script that carries it more than once answers 502 with file and text. The image build starts the OpenCode of the image, reads its page, bundle and stylesheet, and stops with file and text when the router code is not there exactly once or the page or a stylesheet keeps a root-absolute address the front process does not adjust.

The browser script contains only the URL adaptation code and is served without the server password. For requests below the base path, the front process asks OpenCode for uncompressed responses so it can adjust the HTML, stylesheets and bundle. A reverse proxy can compress the adapted responses.

### Login link and alerts

The front process also starts without a base path when `LITELLM_SUBSCRIPTION_LOGIN_URL`, `OPENCODE_ALERT_TOKEN_SHA256`, `OPENCODE_ALERT_PORT`, `OPENCODE_ALERT_HOST` or `OPENCODE_LISTEN_HOST` is set. OpenCode then listens behind it on `127.0.0.1:14096`. Requests outside the front process's own endpoints reach OpenCode unchanged.

With `OPENCODE_LISTEN_HOST`, the front process waits up to `OPENCODE_LISTEN_TIMEOUT` seconds for the name to resolve. It binds the container's own address in each network containing a resolved address, plus `127.0.0.1`. A network connected later requires a restart before the web interface becomes reachable there. The Compose integration cases use names resolving to the container itself and to an unused address in the same subnet. They check health and access on the selected network and refusal on other networks. This exercises subnet selection for a Swarm-shaped address; native `vip` and `dnsrr` behavior belongs to the separate Swarm test.

- **Login link** (`base-path/configuration.mjs`, `base-path/opencode-login-link.css`): the front process writes a bar `<nav id="litellm-subscription-bar">` with the link `<a id="litellm-subscription-login">` as the first element of the body of every page, and a stylesheet of its own origin at the end of the head. The content security policy permits that stylesheet; the link needs no script. Its reserved height is 1.75rem plus the device's top safe-area inset, and the interface receives the remaining viewport height. The stylesheet assigns the bar its own space above the interface. Colours and type use OpenCode's tokens for the light and dark schemes. Below a base path the browser script preserves the link's address through `data-opencode-keep-url`, including a login page on the same host outside the base path. At the root, the front process requests uncompressed page content to insert the link; other responses retain their negotiated encoding.
- **Alert relay** (`base-path/serve.mjs`): `/alert`, at the root and below the base path, compares the SHA-256 digest of the bearer token with `OPENCODE_ALERT_TOKEN_SHA256` in constant time, reads at most `OPENCODE_ALERT_MAX_BYTES`, and posts the text to OpenCode's `POST /session/:id/message` with `noReply: true` and the server password. On start it lists the sessions (`GET /session`) and takes the newest top-level session with the title, or creates it (`POST /session`). A 404 from a deleted session triggers one new search. Initial session loading can lag behind the health check. The search repeats after 1, 2, 5, 10 and 30 seconds and then every minute until OpenCode answers. The log reports the session once found; an alert that arrives meanwhile waits for the same search.
- **Plugin** (`plugin/subscription-login.js`, in the image at `/usr/local/lib/opencode-config/plugins/`, selected by `OPENCODE_CONFIG_DIR`): OpenCode loads the plugin from that directory, including when it is read-only. The plugin remembers each session's last assistant model from `message.updated` and reacts to `session.error`. Its recorded APIError fixture includes the session, error message, status, retryability and response body; the model comes from the preceding message update. OpenCode handles retryable upstream failures before the final error event. The plugin uses the supplied client to post the notice with `noReply: true`, including when a server password is configured. The file exports only the plugin because OpenCode invokes every export as a plugin.

## Licence

The MIT licence in [LICENSE](LICENSE) covers this repository. OpenCode 1.19.4 also uses the [MIT licence](https://github.com/anomalyco/opencode/blob/v1.19.4/LICENSE).

[mwaeckerlin/opencode]: https://hub.docker.com/r/mwaeckerlin/opencode "get the image from docker hub"
[OpenCode]: https://opencode.ai
[Hindsight]: https://github.com/mwaeckerlin/hindsight
[mwaeckerlin/sandbox-base]: https://github.com/mwaeckerlin/sandbox-base
[mwaeckerlin/mcp-github]: https://github.com/mwaeckerlin/mcp-github
[mwaeckerlin/mcp-gitea]: https://github.com/mwaeckerlin/mcp-gitea
[mwaeckerlin/reverse-proxy]: https://github.com/mwaeckerlin/reverse-proxy#oidc-authentication
