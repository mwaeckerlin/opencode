# OpenCode Docker images

Run one OpenCode server for browser users and other agents. The supplied stack connects it to LiteLLM models, Hindsight memory and forge MCP servers through a gateway that holds their access credentials outside the agent container.

- `mwaeckerlin/opencode:sandbox` runs [OpenCode] with its web interface and the tools from [mwaeckerlin/sandbox-base]. Its workspace persists in a Docker volume.
- `mwaeckerlin/opencode:gateway` forwards model, memory and forge requests and adds the corresponding credentials from Docker secrets. The sample sandbox network connects only these two services.

The agent can use the upstream permissions granted to the gateway. The optional password for OpenCode's own server belongs to the sandbox and can be read by the agent. [FEATURES.md](FEATURES.md) lists the capabilities; [TESTS.md](TESTS.md) records their checks.

## Usage

Open the web address supplied by the administrator, or port 4096 of the sandbox in the sample stack. The web interface and delegating agents use the same OpenCode server and workspace. The administrator selects the available LiteLLM models and, with the default bank names, connects shared and agent-specific Hindsight memory banks. An empty bank name disables that connection.

### Delegation API

The central server accepts tasks from Hermes, OpenClaw and other agents on a network that reaches port 4096. OpenCode 2 serves its API below `/api/`. To receive the answer in the calling conversation, create a session with the model, post the task as a prompt, wait until the run ends and read the assistant messages. The wait call returns at once while a session is idle, so the example repeats it until the session holds the `idle` message that ends the run, for at most 600 seconds. It reads the messages page by page along `cursor.next`, ends each request after 30 seconds, and exits with an error when the run does not end in time or ends with an outcome other than `succeeded`. It reads the optional server password from the process environment:

```bash
python3 - <<'PY'
import base64
import json
import os
import sys
import time
import urllib.parse
import urllib.request

server = "http://opencode-sandbox:4096"
headers = {"Content-Type": "application/json"}
password = os.environ.get("OPENCODE_SERVER_PASSWORD")
if password:
    credentials = base64.b64encode(("opencode:" + password).encode()).decode()
    headers["Authorization"] = "Basic " + credentials

def call(path, body=None, seconds=30):
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(server + path, data, headers)
    with urllib.request.urlopen(request, timeout=seconds) as response:
        return json.load(response) if response.status != 204 else None

def messages_of(session):
    # every message of the session, oldest first, page by page
    messages, query = [], "order=asc&limit=100"
    while query:
        page = call("/api/session/" + session + "/message?" + query)
        messages += page["data"]
        following = (page.get("cursor") or {}).get("next")
        query = "cursor=" + urllib.parse.quote(following) if following else ""
    return messages

session = call("/api/session", {"model": {"providerID": "litellm", "id": "<model>"}})["data"]["id"]
call("/api/session/" + session + "/prompt", {"text": "<task>"})
deadline = time.monotonic() + 600
while True:
    left = deadline - time.monotonic()
    if left <= 0:
        sys.exit("the run of session " + session + " did not end within 600 s")
    call("/api/experimental/session/" + session + "/wait", {}, left + 1)
    messages = messages_of(session)
    ends = [message for message in messages if message["type"] == "idle"]
    if ends:
        break
    time.sleep(1)
if ends[-1].get("outcome") != "succeeded":
    sys.exit("the run of session " + session + " ended with " + str(ends[-1].get("outcome")))
for message in messages:
    if message["type"] == "assistant":
        print("\n".join(part["text"] for part in message["content"] if part["type"] == "text"))
PY
```

`opencode run --server http://opencode-sandbox:4096 --model litellm/<model> "<task>"` also delegates a task to this server and prints the model header and the answer. OpenCode 2 has no `run --attach` any more.

With a server password, the API uses HTTP Basic authentication with username `opencode`. `opencode run --server` reads the password from `OPENCODE_PASSWORD`, or from `OPENCODE_SERVER_PASSWORD` when the first is not set; a wrong password ends it with «Server at … rejected the password».

### Subscription login

When the administrator sets `LITELLM_SUBSCRIPTION_LOGIN_URL`, the web interface shows a **Subscription login** link in a bar above the OpenCode interface. It opens the LiteLLM subscription page in another window.

A failed subscription model also adds its error and the login link to the session, without asking the model for another response:

```text
The subscription model mysubs/gpt-5 failed: litellm.AuthenticationError: …

Sign in again: https://litellm.example.com/mysubs
```

The plugin identifies subscription models by provider `litellm` and the prefix in `LITELLM_SUBSCRIPTION_MODEL_PREFIX`, which defaults to `mysubs/`. It posts this link for every failure of a matching model. The link is also shown when signing in cannot fix the reported cause. Responses stopped by the user and failures of other models add no link.

### Chat alerts

With the alert relay enabled, Grafana and Alertmanager messages appear in the session named by `OPENCODE_ALERT_SESSION_TITLE`, which defaults to **Alerts**. An incoming alert starts no run of the model. The relay reuses that session after a restart and creates it again if it was deleted. Alerts include the subscription login link when one is configured.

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
| `OPENCODE_PORT` | `4096` | Port of the web interface; not `14096`, where OpenCode itself listens on the loopback address behind the front process of the image |
| `OPENCODE_BASE_PATH` | *(empty)* | Path below which the web interface is served, such as `/opencode`; empty or `/` serves at the root. A value without a leading slash, with a space, or with a `.` or `..` segment stops the start with a message that names the variable |
| `OPENCODE_SERVER_PASSWORD_FILE` | *(empty)* | Docker secret containing the optional server password. Browser users and delegating agents authenticate as `opencode`. A missing, unreadable or empty file prevents startup. Set only one of this, `OPENCODE_SERVER_PASSWORD` and `OPENCODE_PASSWORD` |
| `OPENCODE_SERVER_PASSWORD` | *(empty)* | Optional server password supplied directly through the process environment. OpenCode receives it as `OPENCODE_PASSWORD`, also when it was loaded from a file, and the agent can read it from the environment of OpenCode. Without a password setting, the server is open to whoever reaches port 4096 |
| `OPENCODE_PASSWORD` | *(empty)* | The same server password under the name OpenCode 2 reads; set it or `OPENCODE_SERVER_PASSWORD`, never both, and never together with `OPENCODE_SERVER_PASSWORD_FILE` |
| `LITELLM_SUBSCRIPTION_LOGIN_URL` | *(empty)* | Address of the login page of the LiteLLM subscriptions, http or https, such as `https://litellm.example.com/mysubs`; with it, the web interface shows the link «Subscription login», and a failed subscription model posts it into its session. Any other value stops the start with a message that names the variable |
| `LITELLM_SUBSCRIPTION_MODEL_PREFIX` | `mysubs/` | Start of the names of the LiteLLM models that run on a subscription |
| `OPENCODE_ALERT_TOKEN_SHA256` | *(empty)* | SHA-256 digest of the alert token, 64 hexadecimal digits; with it, `/alert` takes alerts into the alert session. Any other value stops the start |
| `OPENCODE_ALERT_SESSION_TITLE` | `Alerts` | Title of the alert session, one line of at most 200 characters |
| `OPENCODE_ALERT_MAX_BYTES` | `1048576` | Largest alert the relay takes, in bytes; a larger one answers 413 |
| `OPENCODE_ALERT_PORT` | *(empty)* | Port of its own for the alert relay, which answers `/alert` alone and 404 for every other path; empty: `/alert` on `OPENCODE_PORT`. Needs `OPENCODE_ALERT_TOKEN_SHA256` |
| `OPENCODE_LISTEN_HOST` | *(empty)* | Host name or address of the container, such as the alias of one network; the web interface answers on the address of the container in each network the name resolves into and on the loopback address; empty: every address. A name without an address, or one in no network of the container, stops the start |
| `OPENCODE_LISTEN_TIMEOUT` | `120` | Seconds the start waits for the name of `OPENCODE_LISTEN_HOST` or `OPENCODE_ALERT_HOST` to resolve, for a service behind the name that starts later, as in a Swarm; after that the start stops with a message that names the setting of the name and this one, and a restart of the container tries again. 1 to 99999 |
| `OPENCODE_ALERT_HOST` | *(empty)* | Host name or address of the container, such as the alias of the network of Grafana and Alertmanager; the alert port answers on the address of the container in each network the name resolves into, and on no other; empty: every address. Needs `OPENCODE_ALERT_PORT`; a name without an address, or one in no network of the container, stops the start |
| `OPENCODE_RETRY_DELAYS` | `1,2,5,10,30,60` | Seconds, separated by commas, that the alert relay waits before it searches the alert session again while OpenCode does not answer, and that the plugin of the login notice waits before it subscribes again to the events of OpenCode; the last value repeats. Each value 1 to 99999; any other value stops the start. The front process hands the pauses it takes to OpenCode, where the plugin reads them |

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

OpenCode's documented server authentication uses HTTP Basic with username `opencode`; it has no documented OIDC configuration. To use an identity provider such as Authentik, put a front end in front of the sandbox that signs every request in: [mwaeckerlin/reverse-proxy] with an oauth2-proxy, as below, or Traefik with the forward auth of an Authentik outpost, as in [Traefik forward auth](#traefik-forward-auth). The `OIDC_AUTH` setting of the reverse proxy sends requests without a session through oauth2-proxy to the identity provider, using the authorization code flow with PKCE. The reverse-proxy README explains the oauth2-proxy and Authentik configuration. Leave `OPENCODE_SERVER_PASSWORD_FILE`, `OPENCODE_SERVER_PASSWORD` and `OPENCODE_PASSWORD` unset to use identity-provider sign-in as the browser's only login: the sandbox then lets every request through that reaches port 4096, and the browser shows no password prompt after the sign-in. The sandbox requires no OIDC setting and reads no proxy user header.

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
    # the other environment and the secrets as in the README of
    # mwaeckerlin/reverse-proxy
    environment:
      OAUTH2_PROXY_EMAIL_DOMAINS: "*"
      OAUTH2_PROXY_INSECURE_OIDC_ALLOW_UNVERIFIED_EMAIL: "true"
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

The gateway stands on the network `sandbox` as in [docker-compose.yml](docker-compose.yml). The network `proxy-opencode` is internal, so the sandbox keeps the gateway as its only way out; the reverse proxy publishes its ports and the oauth2-proxy reaches the identity provider through `proxy-oauth2`. The session cookie of the oauth2-proxy is marked secure, so the users open `https://opencode.example.com`, and the provider in Authentik names the redirect URI `https://opencode.example.com/oauth2/callback`. So that the sign-in is the only page the users see, the provider in Authentik uses the authorization flow `default-provider-authorization-implicit-consent`, which asks for no consent. Authentik sends `email_verified: false` for its users, and the oauth2-proxy refuses such a sign-in unless `OAUTH2_PROXY_INSECURE_OIDC_ALLOW_UNVERIFIED_EMAIL` is `true`. The OIDC tests run a second oauth2-proxy with `false` beside the documented one and show the refusal. Grafana and Alertmanager send to `https://opencode.example.com/alert`.

`OAUTH2_PROXY_INSECURE_OIDC_ALLOW_UNVERIFIED_EMAIL: "true"` makes the oauth2-proxy accept an email address that nobody has verified. That is safe only with `OAUTH2_PROXY_EMAIL_DOMAINS: "*"`, where Authentik alone decides who signs in, through the bindings or groups of the application. With a domain in `OAUTH2_PROXY_EMAIL_DOMAINS` or an address in `OAUTH2_PROXY_AUTHENTICATED_EMAILS_FILE`, every Authentik user who can give his account an address in that domain or on that list signs in, for example in the user settings of Authentik when its system setting «Allow users to change email» is on. An installation with such an allowlist leaves the setting at `false` and gives the provider in Authentik a scope mapping for the scope `email` that sends `email_verified: true`. That claim is correct only where Authentik verifies the addresses, for example with an email stage in its enrollment flow, and where «Allow users to change email» stays off, its default.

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

#### Traefik forward auth

Traefik asks the Authentik outpost about every request through its forward auth middleware. The outpost sends a browser without a session to the sign-in flow of Authentik and answers its callback below `/outpost.goauthentik.io/` on the host of OpenCode. In Authentik a proxy provider in the mode `forward_single` with the external host `https://opencode.example.com` and the authorization flow `default-provider-authorization-implicit-consent` belongs to an application and to the outpost, here the embedded outpost of the Authentik server `authentik:9000`. The routes of the alert relay pass without the middleware. The dynamic configuration of Traefik for OpenCode at the root and below `/opencode` of one host follows. Add `entryPoints` with the HTTPS entry point of the Traefik installation to every router; the example leaves it out:

```yaml
http:
  middlewares:
    authentik:
      forwardAuth:
        address: "http://authentik:9000/outpost.goauthentik.io/auth/traefik"
        trustForwardHeader: true
        authResponseHeaders:
          - X-authentik-username
          - X-authentik-groups
          - X-authentik-email
          - X-authentik-name
          - X-authentik-uid
  routers:
    outpost:
      rule: "Host(`opencode.example.com`) && PathPrefix(`/outpost.goauthentik.io/`)"
      priority: 40
      service: authentik
    alert-root:
      rule: "Host(`opencode.example.com`) && Path(`/alert`)"
      priority: 30
      service: opencode-root
    alert-below:
      rule: "Host(`opencode.example.com`) && Path(`/opencode/alert`)"
      priority: 30
      service: opencode-below
    below:
      rule: "Host(`opencode.example.com`) && PathPrefix(`/opencode`)"
      priority: 20
      middlewares: [authentik]
      service: opencode-below
    root:
      rule: "Host(`opencode.example.com`)"
      priority: 10
      middlewares: [authentik]
      service: opencode-root
  services:
    authentik:
      loadBalancer:
        servers:
          - url: "http://authentik:9000"
    opencode-root:
      loadBalancer:
        servers:
          - url: "http://opencode-proxy:4096"
    opencode-below:
      loadBalancer:
        servers:
          - url: "http://opencode-below-proxy:4096"
```

`trustForwardHeader: true` hands the `X-Forwarded-*` headers of the request to the outpost, which takes the host and path of the request from them. That is safe only while the entry point does not trust such headers from clients: Traefik then replaces them with its own values. An entry point with `forwardedHeaders.insecure` or with client addresses in `forwardedHeaders.trustedIPs` lets a client choose the host and path the outpost checks.

The sandbox below `/opencode` sets `OPENCODE_BASE_PATH: /opencode` and `OPENCODE_LISTEN_HOST: opencode-below-proxy`. Neither sandbox sets a server password, and Traefik reaches them on an internal network, as `proxy-opencode` above.

### Security

The supplied stack keeps upstream credentials in the gateway or the forge MCP server. Its generated OpenCode configuration sends a placeholder. An explicitly supplied `OPENCODE_CONFIG_CONTENT` replaces that configuration; keep upstream credentials out of it to preserve the separation. The optional OpenCode server password remains readable by the agent and grants access to its own server.

OpenCode 2 always demands a password on its API. Without a configured server password, the front process of the image starts OpenCode with a random password of 32 bytes, made anew at every start, and puts it on every request it forwards; whatever a client sends in its Authorization header or its `auth_token` query parameter is replaced. The agent can read this password in the environment of OpenCode. It grants nothing beyond what port 4096 grants to everybody who reaches it in that setup. With a configured server password, the front process demands it for the page and its files, in the forms OpenCode reads: HTTP Basic with user `opencode`, or the `auth_token` query parameter. OpenCode itself checks every request under `/api/`; a path there with a `.` or `..` segment, a backslash or an encoded `.`, `/` or `\` needs the password at the front process as well.

The gateway limits credential visibility, while the agent can still make every model, memory and forge call those credentials permit. Scope LiteLLM keys to the required models and budget, and forge tokens to the repositories and actions this agent needs. Forge tokens belong in the MCP servers; tokens protecting access to those MCP servers belong in the gateway.

When upstream keys or the server password are omitted, the deployment must restrict who reaches each service through its networks. An encrypted Swarm overlay containing only the intended services is one such deployment arrangement. Configure upstream services to accept the gateway without a key only within that access boundary.

Alert senders retain the bearer token; the sandbox stores its digest. The alert token permits a message in the alert session and does not grant the agent API access that its server password provides. The relay posts an alert as a prompt with `resume: false`, which the web interface shows in the session and which starts no model response. OpenCode keeps such a prompt in the inbox of the session. The next run of the session takes every prompt of the inbox, and a run that is busy at that moment takes it as well. So the text of an alert, with the label and annotation values that the monitored systems put into it, reaches the agent as an instruction of the user. Until a run takes them, the alerts stay in the inbox, which grows with every alert. Limit who can send alerts, and what the monitored systems write into labels and annotations, accordingly. The login notice of the plugin is such a prompt too and behaves the same in the session of the failed model.

## Development

### Test groups

```bash
npm test
```

The groups run in this order: `docs`, `compose`, `unit`, `run-all`, `ownership`, `image`, `e2e`, `oidc-reverse-proxy` and `oidc-traefik`. They cover document references, Compose configuration, application units, the group driver, runner ownership, the headless gateway image, browser/HTTP integration and the OIDC sign-in behind the reverse proxy and behind Traefik. `npm run test:oidc` runs both OIDC groups. [TESTS.md](TESTS.md) maps cases to their feature numbers. The image, E2E and OIDC runners each build their own private images; they do not require a preceding shared publication build.

The E2E stack includes LiteLLM with a simulated model provider, Hindsight, the gateway and sandbox, a delegating agent, Grafana and Alertmanager. It exercises prompt responses, memory banks, credential separation, alerts and the subscription login link. GitHub uses the real `mwaeckerlin/mcp-github` image; the Gitea fixture uses recorded MCP responses from `tests/e2e/mcp-simulated/record.mjs`.

Chromium and Firefox run through Playwright in a container. The browser suite covers the root interface, `/opencode` behind Traefik without StripPrefix, and subscription links. The separate OIDC stack tests both [documented front ends](#oidc-sign-in), the reverse proxy with its oauth2-proxy and [Traefik forward auth](#traefik-forward-auth), each at the root and below a base path. Its identity provider is a real Authentik in its newest release, with its worker, its database and a blueprint, which creates the test user, the OAuth2 provider of the oauth2-proxy, the proxy provider in the mode `forward_single` and the embedded outpost. The stack verifies the redirects to Authentik, with PKCE behind the oauth2-proxy, and the alert relay's own token checks. Chromium and Firefox sign in through the login flow of Authentik with the test user and must then reach the OpenCode interface and its API at the root and below `/opencode` behind both front ends, without a second login, a password prompt or a consent page.

The Authentik image has no tag `latest`, so `tests/authentik-release.py` reads the version of the newest release before the build. These variables set up the OIDC run:

| Variable | Default | Effect |
| --- | --- | --- |
| `AUTHENTIK_RELEASES_URL` | `https://api.github.com/repos/goauthentik/authentik/releases/latest` | Address of the newest Authentik release, https or a local `file:` address, in the JSON of the GitHub API; the run stops at any other address and when it names no release |
| `GITHUB_TOKEN` | *(empty)* | Token for the request to `api.github.com`, sent to no other address; empty: the request goes without one |
| `OPENCODE_E2E_JOB_SECONDS` | `900` | Seconds an E2E or OIDC run may take from its start, builds and the start of its stack included. Every wait and every call without a bound of its own ends a reserve before: 300 seconds in the E2E and in the OIDC run, whose browser suite starts no test in the last 180; each browser test ends after 170 seconds in the E2E run and after 155 in the OIDC run, and the suite then starts no further test; the browser suite ends 15 seconds before the budget and prints the summary of its tests, and every docker call ends with the budget, and after it only the logs of the services, for at most 20 seconds, and the removal follow. So a stack that does not start, or a call that hangs, fails with its cause. With the setup steps and the teardown of a pipeline job, a run that hangs ends its job before 20 minutes; [TESTS.md](TESTS.md#pipeline-jobs) derives the default. A number above the reserve |
| `OPENCODE_TEST_DEADLINE` | *(empty)* | Time in seconds since 1970 after which no docker call of a runner without a job budget of its own runs, such as the image checks, and no image check starts; every removal of those runners ends `OPENCODE_E2E_REMOVAL_SECONDS` after it. `npm run test:contracts` sets it 750 seconds after its start. The E2E and OIDC runners replace it with `OPENCODE_E2E_JOB_SECONDS`. Empty: those docker calls have no deadline |
| `OPENCODE_E2E_REMOVAL_SECONDS` | `60` | Seconds the removal of a stack and of its images may take, before the start and at the end of an E2E, OIDC, Swarm or image run; every docker call of the removal ends then. A number from 1 |

A red test group does not prevent later groups from running. List the groups or resume at a named group:

```bash
npm test -- --list
npm test -- --from image
```

`npm test -- --from <group> --to <group>` includes both named groups. Unknown groups, a missing group argument and a reversed range are rejected. A failed selected group leaves later selected groups running; the driver returns failure if any selected group failed. After each group the driver prints its duration.

### Test jobs of the pipeline

The pipeline builds and pushes the images in one job and then runs the tests in four jobs per architecture, the ranges of `test-jobs` in [.github/workflows/docker.yml](.github/workflows/docker.yml). Together the ranges run every group of `npm test` once:

| Command | Groups |
| --- | --- |
| `npm run test:contracts` | `docs` to `image` |
| `npm run test:e2e:image` | `e2e` |
| `npm run test:oidc-reverse-proxy:image` | `oidc-reverse-proxy` |
| `npm run test:oidc-traefik:image` | `oidc-traefik` |

Each OIDC job builds and starts only its own front end with Authentik and the sandboxes, and runs only the cases of that front end: `tests/run-oidc-e2e.sh reverse-proxy` or `tests/run-oidc-e2e.sh traefik`. Without an argument the runner checks both front ends in one stack. The four commands test the images that the job build pushed, as they are. `E2E_IMAGE` names their repository, by default `mwaeckerlin/opencode`: the image contract and the E2E and OIDC runners then tag `<E2E_IMAGE>:sandbox` and `<E2E_IMAGE>:gateway` for their stacks in place of building them, and remove only those tags. Run locally, the four commands test whatever images carry these names on the host. Without `E2E_IMAGE`, as in `npm test`, the runners build their own images from the checkout.

The groups of `npm run test:contracts` have no job budget of their own. The command sets `OPENCODE_TEST_DEADLINE` 750 seconds after its start: from then on no image check starts and no docker call of the image checks runs, and a check that has not ended fails and removes its containers and images. Every removal ends `OPENCODE_E2E_REMOVAL_SECONDS` after `OPENCODE_TEST_DEADLINE`, so the range ends before 840 seconds. For a group that hangs without a docker call, `timeout` sends TERM to every process of the range after 840 seconds and KILL 80 seconds later, and the driver starts no further group. [TESTS.md](TESTS.md#pipeline-jobs) derives both limits.

```bash
npm run test:ci-ranges
```

`tests/ci-ranges.sh` builds the sandbox and the gateway of the checkout under a repository of the checkout, runs every command of `test-jobs` on them with that repository as `E2E_IMAGE`, prints the duration of each command and removes the two images at the end.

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

OpenCode embeds its web interface in a compiled Bun executable. Its documented configuration has no base path setting. The interface requests assets and API endpoints from the origin root, such as `/_assets/…`, `/icons/…`, `/api/session`, `/api/event` and `/api/pty/…`; its router reads `location.pathname` without a base path. The entrypoint of the image always starts a Node.js front process, which adapts these requests below `OPENCODE_BASE_PATH` and provides the server password handling, the subscription login link and the alert relay:

- **Front process** (`base-path/serve.mjs`): starts `opencode serve` on `127.0.0.1:14096` with the effective server password in `OPENCODE_PASSWORD` and listens on `OPENCODE_PORT` once `/api/info` answers. Without a configured password, it puts the random password of [Security](#security) on every request and websocket upgrade it forwards. With one, it answers a request outside `/api/` with 401 unless the request carries the password, and forwards `/api/` unchanged to OpenCode, which checks it. Below a base path it takes the path off every request and upgrade, puts it in front of every root-absolute `Location`, and answers the bare path with a 308 to its slash form. Requests outside the base path reach OpenCode as well, for the health check and the agents of the stack. It stops with OpenCode, and OpenCode with it.
- **Page and files** (`base-path/configuration.mjs`): below the base path the front process writes `<script src="/opencode/opencode-base-path.js">` as the first element of the head and puts the base path in front of the `src` and `href` of the page, in front of every `url(/…)` of the stylesheets, and makes the icons of the web manifest relative to it. The content security policy of OpenCode allows only scripts of its own origin and its inline theme script, so the browser script is a file of the origin and the theme script keeps its text and its hash.
- **Requests of the bundle** (`base-path/opencode-base-path.js`): the script, loaded before the bundle, takes the base path from its own address and puts it in front of every root-absolute URL of the own origin in `fetch`, `XMLHttpRequest`, `WebSocket`, `EventSource`, workers, `window.open`, `sendBeacon`, the history, the `src`, `href` and `action` of elements, including those the bundle clones from its templates, and, with the Navigation API, a document navigation.
- **Router** (`base-path/patch-upstream.mjs`): the front process gives the router factory of Solid Router the base path when it serves the bundle, so routes, links and navigations of the interface lie below it. The patch matches the code by a pattern that does not depend on the names the minifier chose; a script that carries it more than once answers 502 with file and text. The image build starts the OpenCode of the image, reads its page, bundle and stylesheet, and stops with file and text when the router code is not there exactly once or the page or a stylesheet keeps a root-absolute address the front process does not adjust.

The browser script contains only the URL adaptation code and is served without the server password. For requests below the base path, the front process asks OpenCode for uncompressed responses so it can adjust the HTML, stylesheets and bundle. A reverse proxy can compress the adapted responses.

### Login link and alerts

The front process also serves the root without a base path. Requests outside its own endpoints reach OpenCode on `127.0.0.1:14096`, with the password handling described above.

With `OPENCODE_LISTEN_HOST`, the front process waits up to `OPENCODE_LISTEN_TIMEOUT` seconds for the name to resolve. It binds the container's own address in each network containing a resolved address, plus `127.0.0.1`. A network connected later requires a restart before the web interface becomes reachable there. The Compose integration cases use names resolving to the container itself and to an unused address in the same subnet. They check health and access on the selected network and refusal on other networks. This exercises subnet selection for a Swarm-shaped address; native `vip` and `dnsrr` behavior belongs to the separate Swarm test.

- **Login link** (`base-path/configuration.mjs`, `base-path/opencode-login-link.css`): the front process writes a bar `<nav id="litellm-subscription-bar">` with the link `<a id="litellm-subscription-login">` as the first element of the body of every page, and a stylesheet of its own origin at the end of the head. The content security policy permits that stylesheet; the link needs no script. Its reserved height is 1.75rem plus the device's top safe-area inset, and the interface receives the remaining viewport height. The stylesheet assigns the bar its own space above the interface. Colours and type use OpenCode's tokens for the light and dark schemes. Below a base path the browser script preserves the link's address through `data-opencode-keep-url`, including a login page on the same host outside the base path. At the root, the front process requests uncompressed page content to insert the link; other responses retain their negotiated encoding.
- **Alert relay** (`base-path/serve.mjs`): `/alert`, at the root and below the base path, compares the SHA-256 digest of the bearer token with `OPENCODE_ALERT_TOKEN_SHA256` in constant time, reads at most `OPENCODE_ALERT_MAX_BYTES`, and posts the text to OpenCode's `POST /api/session/:id/prompt` with `resume: false` and the server password. OpenCode keeps such a prompt in the inbox of the session until the next run delivers it, and the web interface shows it in the session meanwhile. A synthetic message (`POST /api/session/:id/synthetic`) would also start no run, but the web interface of OpenCode 2.5.1 does not show it. On start the relay searches the sessions that are not archived for the title (`GET /api/session?search=…`, at most 20 pages of 50) and takes the most recently updated top-level session with exactly that title, or creates it (`POST /api/session`). A 404 from a deleted session triggers one new search. Initial session loading can lag behind the first answer of `/api/info`. The search repeats after the pauses of `OPENCODE_RETRY_DELAYS`, by default 1, 2, 5, 10 and 30 seconds and then every minute, until OpenCode answers. The log reports the session once found; an alert that arrives meanwhile waits for the same search.
- **Plugin** (`plugin/subscription-login.js`, in the image at `/usr/local/lib/opencode-config/plugins/subscription-login/index.js`, selected by `OPENCODE_CONFIG_DIR`): OpenCode 2 loads `plugins/<name>/index.js` from that directory. The CLI commands `opencode models` and `opencode mcp list` write the file `service.json` of their background service into that directory, through a temporary file and a rename, so the group of the image user may create files in it. The directory belongs to root, and the sticky bit keeps the image user from renaming or removing what root owns. Every name OpenCode 2 loads from that directory exists and belongs to root: the plugin, the empty directories `plugin`, `plugins`, `agent`, `agents`, `mode`, `modes`, `command`, `commands`, `skill`, `skills`, `project` and `themes`, and the files `opencode.json` and `opencode.jsonc`, each holding `{}`, and an empty `AGENTS.md`. So the user of the sandbox can neither replace the plugin nor add a plugin, an agent, a command, a skill, a configuration or instructions there. OpenCode 2.5.1 loads code only from the directories `plugin` and `plugins`. The image user keeps his own configuration directory below its home and the `.opencode` directory of each project in `/workspace`, from which OpenCode also loads plugins and configuration; the root ownership keeps the plugin and the configuration of the image unchanged, and an agent in the sandbox can still load a plugin of its own from those directories. `/workspace` is a volume, so a plugin an agent writes to `/workspace/.opencode` stays when the container is created again, and OpenCode runs it in its server process in every later session of that project. The default export carries the id `subscription-login` and its `setup`. The plugin subscribes to the events of OpenCode, remembers each session's model from `session.step.started` and reacts to `session.execution.failed`, which OpenCode sends after its retry handling. Its test events have the form OpenCode 2.5.1 sends, with the session, the provider and model and the error message. The plugin posts the notice through `session.prompt` with `resume: false`, which the web interface shows in the session and which starts no new run of the agent, including when a server password is configured. An event stream that ends or fails is subscribed again after the pauses of `OPENCODE_RETRY_DELAYS`, by default 1, 2, 5, 10 and 30 seconds and then every minute, and the log names each case. A command of OpenCode started without the front process, whose `OPENCODE_RETRY_DELAYS` is no list of seconds, logs the value and does not subscribe again. Without a valid `LITELLM_SUBSCRIPTION_LOGIN_URL` it subscribes to nothing.

## Licence

The MIT licence in [LICENSE](LICENSE) covers this repository. OpenCode 2.5.1 also uses the [MIT licence](https://github.com/anomalyco/opencode/blob/v2.5.1/LICENSE).

[mwaeckerlin/opencode]: https://hub.docker.com/r/mwaeckerlin/opencode "get the image from docker hub"
[OpenCode]: https://opencode.ai
[Hindsight]: https://github.com/mwaeckerlin/hindsight
[mwaeckerlin/sandbox-base]: https://github.com/mwaeckerlin/sandbox-base
[mwaeckerlin/mcp-github]: https://github.com/mwaeckerlin/mcp-github
[mwaeckerlin/mcp-gitea]: https://github.com/mwaeckerlin/mcp-gitea
[mwaeckerlin/reverse-proxy]: https://github.com/mwaeckerlin/reverse-proxy#oidc-authentication
