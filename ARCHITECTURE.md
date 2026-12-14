# Architecture of mwaeckerlin/opencode

| Entry | Value |
| --- | --- |
| Reader | Administrators who run the two images, developers who change them |
| Subject | The images `mwaeckerlin/opencode:sandbox` and `mwaeckerlin/opencode:gateway`, their sample stack and their build |
| Basis | [FEATURES.md](FEATURES.md), [TESTS.md](TESTS.md), `Dockerfile.sandbox`, `Dockerfile.gateway`, `docker-compose.yml`, `gateway/gateway.mjs`, `base-path/`, `plugin/` |
| Date | 2026-12-01 |

This document follows [arc42](https://arc42.org/). Section 12.2 maps external products' functions to their suppliers.

## 1. Introduction and Goals

### 1.1 Requirements Overview

The [coding agent](#coding-agent) and its web interface run in a [sandbox](#sandbox). A separate [gateway](#gateway) holds model, memory and forge MCP credentials. The optional password for the agent's own server belongs to the sandbox and is readable by its tools. The main workflows are:

1. The administrator provides the [LLM proxy](#llm-proxy) and [memory service](#memory-service) keys as [container orchestrator](#container-orchestrator) secrets mounted in the gateway (F5, F12).
2. The administrator selects models through `OPENCODE_MODELS` and an optional base path through `OPENCODE_BASE_PATH` (F2, F13).
3. The developer opens the web interface on port 4096, authenticates if a server password is configured, and works with the agent in `/workspace` (F1, F11).
4. Model and memory requests pass through the gateway, which adds the configured upstream key (F2, F3, F5, F6).
5. Other agents submit tasks to the same server API (F10).
6. For subscription models, the administrator configures the [LLM proxy](#llm-proxy) login URL. The web interface displays it, and failed subscription models add it to their sessions (F15, F17).
7. The [alerting service](#alerting-service) posts alerts with its token to a dedicated session, which the developer reads in the web interface (F16, F18).
8. The administrator configures each [code forge](#code-forge) MCP URL in the gateway and selects the same forge in the sandbox. The agent uses its tools through the gateway while tokens stay outside the sandbox (F19).

![opencode user story](opencode-user-story.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml opencode-user-story
hide empty description
state "Keys in the gateway" as keys
state "Stack started" as started
state "Start refused" as refused
state "Web interface" as web
state "Task answered" as answered
state "Login link in the session" as link
state "Alert in the alert session" as alert
[*] --> keys
keys --> started : npm start
keys --> refused : invalid base path, login address,\nbank id, forge, token digest or key file
started --> web : port 4096, password
web --> answered : prompt
answered --> web
web --> link : subscription model failed
link --> web : login page in a window of its own
started --> answered : task from another agent\nthrough the server API
started --> alert : alert with the token
alert --> web
refused --> [*]
@enduml
```

</details>

### 1.2 Quality Goals

| # | Goal | Measured by |
| --- | --- | --- |
| 1 | Model and memory keys stay outside the sandbox | successful environment/configuration observations and zero-match counts for readable files in the selected sandbox directories (F4) |
| 2 | The sandbox reaches its gateway and nothing else | the internal network and the paths the gateway refuses (F6) |
| 3 | The web interface works below any path of a shared address | the browser suite below `/opencode` (F13) |
| 4 | The gateway carries no shell | the image contract (F8) |
| 5 | The alert token stays outside the sandbox | the sandbox holds only its digest (F16) |

### 1.3 Stakeholders

| Who | Expects |
| --- | --- |
| Administrator | upstream credentials confined to the gateway; settings supplied through environment variables |
| Developer | the agent in the browser, with its tools in the sandbox |
| Other agents of the stack | one central server that takes tasks over its API |
| [Alerting service](#alerting-service) | one address with a token for its alerts |
| Maintainer | a build that stops when a release of the [coding agent](#coding-agent) changes what the front process adjusts |

## 2. Architecture Constraints

| Constraint | Consequence |
| --- | --- |
| The [coding agent](#coding-agent) runs its tools in the process that talks to the model | the agent and tools run in the [sandbox](#sandbox), which contains no upstream keys and is not [headless](#headless) |
| Images of the family come from `mwaeckerlin/…` | sandbox on `mwaeckerlin/sandbox-base`, gateway on `mwaeckerlin/nodejs` |
| The [coding agent](#coding-agent) ships as one compiled executable without a setting for a base path | a [front process](#front-process) serves it below the path |
| Images are built and published by the [shared workflow](#shared-workflow) | the caller sets `free-disk: true`, which removes the preinstalled SDKs of the runner before the build |

## 3. Context and Scope

### 3.1 Business Context

![opencode context](opencode-context.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml opencode-context
left to right direction
actor "Developer" as dev
actor "Other agent" as agent
node "[[#alerting-service Alerting service]]" as alerting
node "opencode:sandbox" as sandbox
node "opencode:gateway" as gateway
node "[[#llm-proxy LLM proxy]]" as llm
node "[[#memory-service Memory service]]" as memory
node "[[#code-forge Code forge]]" as forge
dev --> sandbox : HTTP 4096
dev --> llm : login page of the subscriptions
agent --> sandbox : server API
alerting --> sandbox : /alert with the token
sandbox --> gateway : /v1, /mcp with a placeholder
gateway --> llm : /v1 with the key
gateway --> memory : /mcp with the key
gateway --> forge : /mcp/github, /mcp/gitea, /mcp/gitlab\nwith the token of its MCP server
@enduml
```

</details>

| Partner | Exchanged |
| --- | --- |
| Developer | web interface, terminal, live updates; the link to the login page of the subscriptions of the [LLM proxy](#llm-proxy) |
| Other agent | sessions, prompts and messages over the server API below `/api/`, or `opencode run --server` |
| [Alerting service](#alerting-service) | webhooks with the alert token below `/alert` |
| [LLM proxy](#llm-proxy) | model calls `/v1/…`, streamed answers |
| [Memory service](#memory-service) | the MCP servers `hindsight-shared` and `hindsight-own` below `/mcp/…` |
| [Code forge](#code-forge) | the MCP servers `github`, `gitea` and `gitlab` below `/mcp/github`, `/mcp/gitea` and `/mcp/gitlab`, each reached through the MCP server of the forge, which holds its token |

### 3.2 Technical Context

| Interface | Protocol | Default |
| --- | --- | --- |
| Web interface and server API | HTTP, websockets, event stream | port 4096, `OPENCODE_PORT` |
| Alert relay | HTTP `POST` or `PUT`, `Authorization: Bearer` | `/alert` on port 4096, or on `OPENCODE_ALERT_PORT` alone; `OPENCODE_ALERT_TOKEN_SHA256` |
| [Coding agent](#coding-agent) behind the [front process](#front-process) | HTTP | `127.0.0.1:14096` |
| Gateway | HTTP | port 8080, `OPENCODE_GATEWAY_PORT` |
| Upstreams of the gateway | HTTP or HTTPS | `LITELLM_URL`, `HINDSIGHT_URL`; `MCP_GITHUB_URL`, `MCP_GITEA_URL`, `MCP_GITLAB_URL` where set |

## 4. Solution Strategy

| Goal | Answer |
| --- | --- |
| No upstream key in the sandbox | the [coding agent](#coding-agent) sends a placeholder; the gateway replaces the Authorization header with the key read from a secret file |
| One way out | the network `sandbox` is internal and holds the two containers alone; the gateway forwards `/v1/…`, the paths of the [code forges](#code-forge) that are set and `/mcp/…`, and answers every other path with 404; the [LLM proxy](#llm-proxy) is the only provider of the agent, so no model call of its own leaves the sandbox |
| Interface below a path | the [front process](#front-process) takes the path off every request and puts it in front of every root-absolute address of the page, the bundle and the redirects |
| A release that changes the interface | `base-path/patch-upstream.mjs verify` stops the image build with file and text |
| Login link in an interface without a plugin point | the [front process](#front-process) writes the link as markup in a bar above the interface, with a stylesheet of the origin and no script |
| Alerts from a sender that cannot open a session | the [alert relay](#alert-relay) keeps one [alert session](#alert-session) and posts into it a prompt with `resume: false`, which the web interface shows and which starts no run of the agent |
| Login link in the chat | the [plugin](#plugin) posts it on `session.execution.failed` of a [subscription model](#subscription-model) |
| Identity-provider sign-in as the only login | without a configured server password the [front process](#front-process) starts the agent with a random password of this start and adds it to every request it forwards, so the browser behind the sign-in of the reverse proxy sees no second prompt |
| A configured server password | the [front process](#front-process) demands it for the page and its files; the agent checks it on its API |

## 5. Building Block View

### 5.1 Whitebox Overall System

![opencode building blocks](opencode-building-blocks.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml opencode-building-blocks
package "mwaeckerlin" {
  package "opencode:sandbox" {
    component "[[#front-process Front process]]" as front
    component "[[#coding-agent Coding agent]]" as agent
    component "Browser script" as script
    component "[[#plugin Plugin]]" as plugin
    database "volume /workspace" as workspace
  }
  package "opencode:gateway" {
    component "[[#gateway Gateway]]" as gateway
  }
}
package "LLM proxy" {
  component "[[#llm-proxy models]]" as llm
}
package "Memory service" {
  component "[[#memory-service memory banks]]" as memory
}
package "Code forge" {
  component "[[#code-forge MCP servers of the forges]]" as forge
}
front --> agent : server password,\nbelow the base path,\nalerts with resume false
front --> script : serves
agent --> plugin : session.execution.failed
plugin --> agent : login link with resume false
agent --> workspace
agent --> gateway
gateway --> llm
gateway --> memory
gateway --> forge
@enduml
```

</details>

| Block | Responsibility |
| --- | --- |
| [Front process](#front-process), `base-path/serve.mjs` and `base-path/configuration.mjs` | starts the agent on loopback with the server password, adds the random password of this start or demands the configured one, adapts requests below `OPENCODE_BASE_PATH`, adds the login link and provides the [alert relay](#alert-relay). The entrypoint always starts it when no other command is given |
| Login link stylesheet, `base-path/opencode-login-link.css` | sets the bar of the link above the interface and shortens the interface by its height, in the tokens of the interface |
| [Plugin](#plugin), `plugin/subscription-login.js` | posts the login link into a session whose [subscription model](#subscription-model) failed |
| Browser script, `base-path/opencode-base-path.js` | puts the base path in front of every root-absolute request of the bundle |
| Router patch, `base-path/patch-upstream.mjs` | gives the router of the interface the base path, and checks at build time that the code is still there exactly once |
| [Coding agent](#coding-agent) | the agent, its tools and its web interface; configuration from the environment through `mwaeckerlin/sandbox-base` |
| [Gateway](#gateway), `gateway/gateway.mjs` | holds upstream credentials, forwards model, memory and [code forge](#code-forge) MCP requests, and streams responses |

## 6. Runtime View

### 6.1 A Model Call

![opencode model call](opencode-model-call.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml opencode-model-call
actor Developer
participant "[[#coding-agent Coding agent]]" as agent
participant "[[#gateway Gateway]]" as gateway
participant "[[#llm-proxy LLM proxy]]" as llm
Developer -> agent : prompt
agent -> gateway : POST /v1/chat/completions\nAuthorization: placeholder
gateway -> gateway : path below /v1?\nno . or .. segment?
gateway -> llm : the same request\nAuthorization: key from the secret file
llm -> gateway : streamed answer
gateway -> agent : streamed answer
agent -> Developer : answer
@enduml
```

</details>

### 6.2 A Request Below the Base Path

For `/opencode/api/session`, the [front process](#front-process) removes `/opencode` and requests `/api/session` from the agent. Page, stylesheets, bundle and web manifest are requested without response compression, so it can adjust them. It prefixes root-absolute `Location` headers with `/opencode`. The bare path `/opencode` redirects with 308 to `/opencode/`. Requests outside the base path reach the agent with their path unchanged, preserving root access for health checks and other agents.

### 6.3 An Alert

![opencode alert](opencode-alert.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml opencode-alert
participant "[[#alerting-service Alerting service]]" as alerting
participant "[[#front-process Front process]]" as front
participant "[[#coding-agent Coding agent]]" as agent
actor Developer
front -> agent : at start: GET /api/session?search=<title>,\nPOST /api/session {title} where no session carries the title
alerting -> front : POST /alert\nAuthorization: Bearer <token>
front -> front : SHA-256 of the token\nequals OPENCODE_ALERT_TOKEN_SHA256?
front -> agent : POST /api/session/<alert session>/prompt\n{text, resume: false}, server password
agent -> front : 200, the message
front -> alerting : 200 {session, message}
Developer -> agent : opens the session «Alerts»
@enduml
```

</details>

A missing token or a digest mismatch returns 401 before the relay reads the body. If the agent returns 404 for a deleted [alert session](#alert-session), the front process finds or recreates the session and retries once.

### 6.4 A Failed Subscription Model

![opencode subscription failure](opencode-subscription-failure.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml opencode-subscription-failure
actor Developer
participant "[[#coding-agent Coding agent]]" as agent
participant "[[#plugin Plugin]]" as plugin
participant "[[#llm-proxy LLM proxy]]" as llm
Developer -> agent : prompt to mysubs/gpt-5
agent -> plugin : session.step.started: litellm, mysubs/gpt-5
agent -> llm : POST /v1/chat/completions, through the gateway
llm -> agent : 401 AuthenticationError
agent -> plugin : session.execution.failed {sessionID, error}
plugin -> agent : session.prompt {resume: false}\nmodel, error, login link
agent -> Developer : the message in the session
Developer -> llm : login page, in a window of its own
@enduml
```

</details>

The plugin receives `session.execution.failed` after OpenCode's retry handling. Retryable upstream failures can therefore delay the notice; the plugin sets no retry count or fixed elapsed-time guarantee.

## 7. Deployment View

### 7.1 Sample Stack

| Service | Networks | Published |
| --- | --- | --- |
| `opencode-sandbox` | `sandbox` (internal) | port 4096 on every address of the host, or on `BIND_ADDRESS` where it names one |
| `opencode-gateway` | `sandbox`, `services` | nothing |

The [LLM proxy](#llm-proxy) and the [memory service](#memory-service) join the network `services` from stacks of their own. Behind a [reverse proxy](#reverse-proxy) the sandbox also joins the network of the proxy, as the example in the README shows. The [alerting service](#alerting-service) reaches `/alert` over a network it shares with the sandbox, or through the reverse proxy below the base path; the sample stack carries neither.

### 7.2 Build and Publishing

The [shared workflow](#shared-workflow) builds both images on every push to `master`, on a schedule when a parent image changed, and once a week, pushes them under a tag of the run, tests the pushed images per architecture in the three ranges of `test-jobs`, which together run every group of `npm test`, and publishes `sandbox`, `gateway` and their dated and versioned tags to the [image registry](#image-registry).

## 8. Cross-cutting Concepts

### 8.1 Security

- Upstream keys are mounted as secret files in the gateway. An empty or missing configured file stops startup. Without a key-file variable, the gateway removes incoming authorization and adds no bearer token; credentials in an upstream URL can still supply Basic authentication.
- The server password is optional. Without it, anyone reaching port 4096 controls the agent. The sample publishes this port on every host address unless `BIND_ADDRESS` restricts it. `BIND_ADDRESS=127.0.0.1` confines publication to the local machine.
- The gateway can pass on only the keys it holds; a scoped key of the [LLM proxy](#llm-proxy) limits what the agent can spend.
- The [alerting service](#alerting-service) holds the alert token; the sandbox holds its SHA-256 digest. The relay compares digests in constant time. The server password alone does not authenticate an alert: it grants access to the agent API and should stay outside the alert sender.
- An alert and the login notice of the plugin wait as prompts with `resume: false` in the inbox of their session. The next run of the session, or one that is running, takes them as input to the agent, so the text of an alert, with the label and annotation values of the monitored systems, reaches the agent as an instruction of the user. The inbox grows with every alert until a run takes them.
- A container listens with its ports on every network it stands in. With `OPENCODE_ALERT_PORT` and `OPENCODE_LISTEN_HOST` the web interface answers on the address of one network and the loopback address, and a network that carries only the [alerting service](#alerting-service) reaches the alert port alone. With `OPENCODE_ALERT_HOST` the alert port answers on the address of the network of the alerting service alone, and with `OPENCODE_GATEWAY_LISTEN_HOST` the gateway answers on the address of the network of the sandboxes and its loopback address alone, so no other network of either container reaches the alert port or a key.
- The token of a [code forge](#code-forge) lies in its MCP server, the token of that MCP server in the gateway. The gateway takes the route of a forge before the route of the memory, so no key of the [memory service](#memory-service) reaches a forge, and the path of a forge that is not set answers 404 instead of reaching the memory service.
- The login link is markup with a stylesheet of the origin; the content security policy of the [coding agent](#coding-agent) stays as it is, and the page gets no script for the link.

### 8.2 Configuration

The README lists environment settings and their defaults. Upstream keys use files named by `*_FILE` variables. The server password accepts a file or a direct environment value. The configuration wrapper generates `OPENCODE_CONFIG_CONTENT` when a gateway URL is set and that JSON configuration is unset or empty; an explicitly supplied non-empty JSON configuration bypasses generation. Keep upstream credentials outside that custom configuration to preserve the supplied stack's separation.

### 8.3 Tests

`npm test` runs `docs`, `compose`, `unit`, `run-all`, `ownership`, `image`, `e2e` and `oidc`. A failed group leaves later selected groups running, and an inclusive `--from`/`--to` range selects part of that sequence. The application units use real HTTP servers as counterparts. The E2E stack combines a real [LLM proxy](#llm-proxy), simulated model provider, memory service, forge fixtures, alerting services and browsers. The OIDC stack runs a real Authentik in its newest release and checks both documented front ends, the reverse proxy with an oauth2-proxy and Traefik with the forward auth of the Authentik outpost: the redirects, the alert-token routing, and a browser that completes the login at Authentik and then uses OpenCode at the root and below a base path without a second login. With `E2E_IMAGE` the image, E2E and OIDC runners test images built already, as the pipeline does. [TESTS.md](TESTS.md) maps the checks to their features.

### 8.4 Test ownership

The image, E2E, OIDC and Swarm runners build private images for their checkout under held locks. Test stacks label containers, volumes and networks by checkout owner and queue run. Cleanup checks successful discovery and owner labels, including separate project-label and exact project-prefix discovery for idle volumes and networks. Foreign, missing or mixed ownership and failed discovery preserve the resources. Cleanup failure fails an otherwise successful run and retains an earlier failure status.

Image wrappers register cleanup before building. Labelled interpreter probes are discovered and removed by full checked container IDs after interruption. Bash defers its signal cleanup until the foreground child finishes, so the lock remains held through that cleanup. The rendered-user rule gives an explicit Compose user precedence over inherited final-stage users. The existing privileged/root Swarm daemon remains a separate deployment choice.

### 8.5 Observation scope

Negative checks require a successful observation. Credential searches require readable environment/configuration output and parsed per-file counts for readable files. Network refusal accepts only the selected curl outcomes for failed resolution, refusal or timeout. A missing session message requires a successful API request and a valid parsed response with no match. Failed commands cannot establish those absences.

The unauthenticated delegation check combines a non-zero CLI result without model output with a successful HTTP 401 observation from the same agent. It does not assert the CLI's exact refusal wording. Restart and late-DNS-reset failures fail their dependent checks. Controlled ownership cases verify these paths, including successful controls; they do not establish a completed native product, browser, OIDC or Swarm run.

## 9. Architecture Decisions

| # | Decision | Reason | Cost |
| --- | --- | --- | --- |
| 9.1 | Two images, upstream keys in the gateway | the agent runs arbitrary tools and must not read upstream credentials | one more container, one more network |
| 9.2 | The base path in a front process of the sandbox | the reverse proxy needs no StripPrefix and no rewriting of pages | a patch of the router that is checked on every build |
| 9.3 | The build fails when the interface changed | a silent break of the base path would only show in the browser | a release of the agent can stop the build until the patch follows |
| 9.4 | Published port on every address unless `BIND_ADDRESS` names one | earlier versions published it on every address, and a stack that sets nothing stays reachable | without a server password and without `BIND_ADDRESS` the web interface is open to the network |
| 9.5 | An alert token of its own, held by the sender, its digest in the sandbox | the token allows one message into one session; the server password would allow the sender the whole agent, and a token file in the sandbox would put a secret where none belongs | the administrator computes the digest once |
| 9.6 | The login link as markup in a bar above the interface | the interface has no plugin point, and the security policy allows scripts of the origin only; markup needs no script, and the bar receives reserved space above the interface | the reserved height is 1.75rem plus the device's top safe-area inset |
| 9.7 | A subscription model recognised by its name | the error text of a failed subscription depends on the subscription and its provider; the model name is set by the administrator of the [LLM proxy](#llm-proxy) | every failure of such a model posts the link, also one that a new login does not cure |
| 9.8 | The alert port of its own, and the web interface bound to the address of one network | a port of its own separates no network, and the listener of the web interface on the address of the network of the agents keeps the API out of reach of the network of the alerts without a further container | the address is resolved at start; a network connected later reaches the web interface after a restart |
| 9.9 | The MCP servers of the [code forges](#code-forge) as routes of the gateway, named in the sandbox by `OPENCODE_GATEWAY_MCP_SERVERS` | the sandbox reaches the gateway alone, and the token of a forge stays in its MCP server | the administrator names each forge twice, in the gateway and in the sandbox; a memory bank cannot be called `github`, `gitea` or `gitlab` |

## 10. Quality Requirements

### 10.1 Quality Scenarios

| # | Stimulus | Expected reaction | Test |
| --- | --- | --- | --- |
| 10.1.1 | a search for both keys in the sandbox | neither key in environment, configuration or file | `no_litellm_key_in_sandbox`, `no_hindsight_key_in_sandbox` |
| 10.1.2 | the sandbox calls the [LLM proxy](#llm-proxy) directly | not reachable | `sandbox_cannot_reach_litellm` |
| 10.1.3 | a path with a `..` segment at the gateway | 404 | `gateway/gateway.test.mjs` |
| 10.1.4 | the interface below `/opencode` in a browser | every request stays below the path | `test_page_renders_and_every_request_stays_below_the_base_path` |
| 10.1.5 | an alert without the token, with another token or with the server password | 401, nothing in the alert session | `alert_refused_without_token`, `alert_refused_with_a_wrong_token`, `alert_refused_with_the_server_password` |
| 10.1.6 | a subscription model gets an AuthenticationError | the login link in its session, no answer of the model | `failed_subscription_model_gets_the_login_link` |
| 10.1.7 | the login link in Chromium and Firefox, on a phone, in a session and below `/opencode` | visible, inside the window, over no control of the interface, the interface down to the bottom edge, address unchanged | `test_login_link.py` |
| 10.1.8 | a container on the network of the alerts asks the sandbox | the alert port answers `/alert`, port 4096 answers nothing | `api_unreachable_from_the_alert_network` |
| 10.1.9 | the agent lists the tools of GitHub and Gitea, GitLab not set | both connected through the gateway, each with its own token alone, GitLab 404 and not connected | `mcp_github_tools_listed_through_the_gateway`, `mcp_github_gets_its_own_key_alone`, `mcp_gitlab_not_set_answers_404` |
| 10.1.10 | the model list of the agent | the models of the [LLM proxy](#llm-proxy) alone | `models_of_litellm_alone` |

## 11. Risks and Technical Debt

### 11.1 Risks

| Risk | Effect | What reduces it |
| --- | --- | --- |
| A new release of the [coding agent](#coding-agent) changes its router or page | the base path breaks | the build check stops the build with file and text |
| Whoever controls the agent uses the keys within their limits | model and memory calls on the account of the operator | scoped keys; the split hides the keys and does not limit their use |
| A new release of the [coding agent](#coding-agent) changes its plugin events, the plugin directory or the layout of its window | no login link in the chat, or a link over a control of the interface | the end-to-end test of the plugin and the browser test of the link fail |

### 11.2 Technical Debt

- The sandbox intentionally includes the shell and tools used by the agent. The headless contract applies to the gateway image.

## 12. Glossary

### 12.1 Terms

| Term | Meaning |
| --- | --- |
| <a id="sandbox"></a>Sandbox | `mwaeckerlin/opencode:sandbox`, which runs the agent and its tools without upstream credentials |
| <a id="gateway"></a>Gateway | `mwaeckerlin/opencode:gateway`, which holds the model, memory and forge MCP credentials |
| <a id="front-process"></a>Front process | `base-path/serve.mjs`, which serves the agent below `OPENCODE_BASE_PATH` |
| <a id="headless"></a>Headless | an image without a shell, without busybox and without perl |
| <a id="alert-relay"></a>Alert relay | the path `/alert` of the [front process](#front-process), which takes a webhook with the alert token into the [alert session](#alert-session) |
| <a id="alert-session"></a>Alert session | the session of the [coding agent](#coding-agent) titled `OPENCODE_ALERT_SESSION_TITLE`, «Alerts» by default |
| <a id="plugin"></a>Plugin | `plugin/subscription-login.js`, which the [coding agent](#coding-agent) loads from `OPENCODE_CONFIG_DIR` |
| <a id="subscription-model"></a>Subscription model | a model of the provider `litellm` whose name starts with `LITELLM_SUBSCRIPTION_MODEL_PREFIX`, `mysubs/` by default |
| <a id="shared-workflow"></a>Shared workflow | `mwaeckerlin/scratch/.github/workflows/docker-image.yml`, called by `.github/workflows/docker.yml`, running on the [CI service](#ci-service) |

### 12.2 Logical Designations

<table>
<thead><tr><th>Logical designation</th><th>Description</th><th>Company in the UK</th><th>Company in Switzerland</th></tr></thead>
<tbody>
<tr><td><a id="coding-agent"></a>Coding agent</td><td>OpenCode, the agent with its web interface and server API</td><td colspan="2">Anomaly Innovations, Inc.</td></tr>
<tr><td><a id="llm-proxy"></a>LLM proxy</td><td>LiteLLM, which offers the models behind <code>/v1</code> and, with the plugin litellm-mysubs, the login page of the subscriptions</td><td colspan="2">BerriAI, Inc.</td></tr>
<tr><td><a id="alerting-service"></a>Alerting service</td><td>Grafana or Alertmanager, which send alerts as webhooks</td><td colspan="2">Grafana Labs; Alertmanager of the Prometheus project, Cloud Native Computing Foundation</td></tr>
<tr><td><a id="memory-service"></a>Memory service</td><td>Hindsight, run as <code>mwaeckerlin/hindsight</code>, with one MCP endpoint per memory bank</td><td colspan="2">Vectorize, Inc.</td></tr>
<tr><td><a id="code-forge"></a>Code forge</td><td>GitHub, Gitea and GitLab, reached through their MCP servers, such as <code>mwaeckerlin/mcp-github</code> and <code>mwaeckerlin/mcp-gitea</code>, which hold the token of the forge</td><td colspan="2">GitHub, Inc.; Gitea Ltd.; GitLab Inc.</td></tr>
<tr><td><a id="reverse-proxy"></a>Reverse proxy</td><td>Traefik for the base-path fixture; mwaeckerlin/reverse-proxy with oauth2-proxy for the OIDC example and suite</td><td colspan="2">Traefik Labs; mwaeckerlin; the OAuth2 Proxy project</td></tr>
<tr><td><a id="container-orchestrator"></a>Container orchestrator</td><td>Docker Swarm or Docker Compose, which hand the secrets to the gateway</td><td colspan="2">Docker, Inc.</td></tr>
<tr><td><a id="image-registry"></a>Image registry</td><td>Docker Hub, where the images are published</td><td colspan="2">Docker, Inc.</td></tr>
<tr><td><a id="ci-service"></a>CI service</td><td>GitHub Actions, which runs the shared workflow</td><td colspan="2">GitHub, Inc.</td></tr>
</tbody>
</table>
