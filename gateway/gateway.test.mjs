// The gateway against real HTTP servers standing in for LiteLLM and Hindsight:
// it replaces the key, forwards path, body and stream, and refuses the rest.
import { test, after } from "node:test";
import assert from "node:assert/strict";
import { createServer, request as httpRequest } from "node:http";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import { createGateway, loadConfig, readSecret, upstreamUrl } from "./gateway.mjs";

const directory = mkdtempSync(join(tmpdir(), "opencode-gateway-"));
const secret = (name, value) => {
  const path = join(directory, name);
  writeFileSync(path, value);
  return path;
};

// an upstream that answers with what it received, and keeps the paths it got
const echo = () => new Promise((resolve) => {
  const server = createServer((request, response) => {
    let body = "";
    server.seen.push(request.url);
    request.on("data", (chunk) => (body += chunk));
    request.on("end", () => {
      // a stream that stays open and silent, as the GET stream of an MCP server
      if (request.url.endsWith("/hold")) {
        response.writeHead(200, { "content-type": "text/event-stream" });
        response.flushHeaders();
        server.held = new Promise((resolve) => response.on("close", resolve));
        return;
      }
      if (request.url.endsWith("/stream")) {
        response.writeHead(200, { "content-type": "text/event-stream" });
        response.write("data: one\n\n");
        setTimeout(() => response.end("data: two\n\n"), 50);
        return;
      }
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ method: request.method, url: request.url, authorization: request.headers.authorization, host: request.headers.host, body }));
    });
  });
  server.seen = [];
  server.listen(0, "127.0.0.1", () => resolve(server));
});

const litellm = await echo();
const hindsight = await echo();
const github = await echo();
const gitea = await echo();
const address = (server) => `http://127.0.0.1:${server.address().port}`;
const environment = {
  LITELLM_URL: address(litellm),
  HINDSIGHT_URL: address(hindsight) + "/",
  LITELLM_API_KEY_FILE: secret("litellm", "real-litellm-key\n"),
  HINDSIGHT_API_KEY_FILE: secret("hindsight", "real-hindsight-key"),
  // mcp-github behind the gateway with the token it demands, mcp-gitea without
  // any, GitLab not set
  MCP_GITHUB_URL: address(github) + "/",
  MCP_GITHUB_AUTH_TOKEN_FILE: secret("github", "real-mcp-github-token\n"),
  MCP_GITEA_URL: address(gitea)
};
const gateway = createGateway(loadConfig(environment));
await new Promise((resolve) => gateway.listen(0, "127.0.0.1", resolve));
const url = address(gateway);
// closeAllConnections ends a stream a failed test left open as well
after(() => [gateway, litellm, hindsight, github, gitea].forEach((server) => { server.close(); server.closeAllConnections(); }));

test("model call reaches LiteLLM with the real key instead of the placeholder", async () => {
  const response = await fetch(`${url}/v1/chat/completions`, {
    method: "POST", headers: { authorization: "Bearer placeholder", "content-type": "application/json" },
    body: '{"model":"m"}'
  });
  const seen = await response.json();
  assert.equal(response.status, 200);
  assert.equal(seen.url, "/v1/chat/completions");
  assert.equal(seen.method, "POST");
  assert.equal(seen.body, '{"model":"m"}');
  assert.equal(seen.authorization, "Bearer real-litellm-key");
  assert.equal(seen.host, new URL(environment.LITELLM_URL).host);
});

test("memory call reaches Hindsight with the Hindsight key", async () => {
  const seen = await (await fetch(`${url}/mcp/shared/`, { method: "POST", body: "{}" })).json();
  assert.equal(seen.url, "/mcp/shared/");
  assert.equal(seen.authorization, "Bearer real-hindsight-key");
});

test("the LiteLLM key never reaches Hindsight and the other way round", async () => {
  const toHindsight = await (await fetch(`${url}/mcp/own/`, { method: "POST", body: "{}" })).json();
  const toLitellm = await (await fetch(`${url}/v1/models`)).json();
  assert.notEqual(toHindsight.authorization, "Bearer real-litellm-key");
  assert.notEqual(toLitellm.authorization, "Bearer real-hindsight-key");
});

test("a stream arrives as a stream", async () => {
  const response = await fetch(`${url}/v1/stream`);
  assert.equal(response.headers.get("content-type"), "text/event-stream");
  assert.equal(await response.text(), "data: one\n\ndata: two\n\n");
});

const post = async (path) => (await fetch(`${url}${path}`, {
  method: "POST", headers: { authorization: "Bearer the-gateway-replaces-this", "content-type": "application/json" }, body: '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
})).json();

test("a git MCP call reaches its server with its own key, below /mcp/<forge>", async () => {
  const bare = await post("/mcp/github");
  assert.equal(bare.url, "/");
  assert.equal(bare.authorization, "Bearer real-mcp-github-token");
  assert.equal(bare.host, new URL(environment.MCP_GITHUB_URL).host);
  assert.equal(bare.body, '{"jsonrpc":"2.0","id":1,"method":"tools/list"}');
  assert.equal((await post("/mcp/github/")).url, "/");
  assert.equal((await post("/mcp/github/x?y=1")).url, "/x?y=1");
  assert.equal((await post("/mcp/github?y=1")).url, "/?y=1");
  const toGitea = await post("/mcp/gitea");
  assert.equal(toGitea.url, "/");
  assert.equal(toGitea.authorization, undefined, "without a key file the placeholder is removed and no key added");
  const stream = await fetch(`${url}/mcp/github/stream`);
  assert.equal(stream.headers.get("content-type"), "text/event-stream");
  assert.equal(await stream.text(), "data: one\n\ndata: two\n\n");
});

test("a stream the sandbox leaves is closed at the server too", async () => {
  // A head that never arrives and a stream the server keeps are failures that
  // send no event, so each waits 5s at most, far above the milliseconds both
  // take, and the test fails on its own instead of holding the whole file in
  // its limit of 30s, which would leave the tests after it unrun.
  const LIMIT = 5000;
  const abort = new AbortController();
  const response = await fetch(`${url}/mcp/github/hold`, { signal: AbortSignal.any([abort.signal, AbortSignal.timeout(LIMIT)]) })
    .catch((error) => assert.fail(`the head of the stream did not arrive within ${LIMIT}ms: ${error.name}`));
  assert.equal(response.headers.get("content-type"), "text/event-stream");
  abort.abort();
  let timer;
  const kept = new Promise((resolve) => { timer = setTimeout(() => resolve(true), LIMIT); });
  const stillOpen = await Promise.race([github.held.then(() => false), kept]);
  clearTimeout(timer);
  assert.equal(stillOpen, false, `the server still holds its stream ${LIMIT}ms after the sandbox left it`);
});

test("no key of Hindsight or LiteLLM reaches a git MCP server, and no git MCP call reaches Hindsight", async () => {
  const before = hindsight.seen.length;
  for (const path of ["/mcp/github", "/mcp/github/", "/mcp/github/x", "/mcp/gitea", "/mcp/gitea/x"]) {
    const seen = await post(path);
    assert.notEqual(seen.authorization, "Bearer real-hindsight-key", path);
    assert.notEqual(seen.authorization, "Bearer real-litellm-key", path);
    assert.notEqual(seen.authorization, "Bearer the-gateway-replaces-this", path);
  }
  for (const path of ["/mcp/gitlab", "/mcp/gitlab/", "/mcp/gitlab/x", "/mcp/gitlab?x=1"]) {
    const response = await fetch(`${url}${path}`, { method: "POST", body: "{}" });
    assert.equal(response.status, 404, path);
    assert.match(await response.text(), /MCP_GITLAB_URL is not set/, path);
  }
  assert.deepEqual(hindsight.seen.slice(before), []);
  // a gateway without any git MCP server sends none of their paths to Hindsight
  const plain = createGateway(loadConfig({ LITELLM_URL: environment.LITELLM_URL, HINDSIGHT_URL: environment.HINDSIGHT_URL }));
  await new Promise((resolve) => plain.listen(0, "127.0.0.1", resolve));
  for (const forge of ["github", "gitea", "gitlab"]) {
    const response = await fetch(`${address(plain)}/mcp/${forge}/`, { method: "POST", body: "{}" });
    assert.equal(response.status, 404, forge);
    assert.match(await response.text(), new RegExp(`MCP_${forge.toUpperCase()}_URL is not set`), forge);
  }
  plain.close();
  assert.deepEqual(hindsight.seen.slice(before), []);
});

test("a bank whose name only starts like a forge stays a bank of Hindsight", async () => {
  const seen = await post("/mcp/githubx/");
  assert.equal(seen.url, "/mcp/githubx/");
  assert.equal(seen.authorization, "Bearer real-hindsight-key");
});

test("a wrong git MCP setting stops the start and names it", () => {
  assert.throws(() => loadConfig({ MCP_GITHUB_URL: "ftp://x" }), /MCP_GITHUB_URL/);
  assert.throws(() => loadConfig({ MCP_GITLAB_AUTH_TOKEN_FILE: environment.MCP_GITHUB_AUTH_TOKEN_FILE }), /MCP_GITLAB_AUTH_TOKEN_FILE is set, but MCP_GITLAB_URL is not/);
  assert.throws(() => loadConfig({ MCP_GITEA_URL: "http://gitea", MCP_GITEA_AUTH_TOKEN_FILE: join(directory, "absent") }), /MCP_GITEA_AUTH_TOKEN_FILE names .*absent/);
  assert.deepEqual(loadConfig({}).routes.filter((route) => route.strip).map((route) => route.target), [undefined, undefined, undefined]);
});

test("the listen host of the gateway is a host name or an address, unset or empty listens on every address", () => {
  assert.equal(loadConfig({}).listenHost, "");
  assert.equal(loadConfig({ OPENCODE_GATEWAY_LISTEN_HOST: " opencode-gateway-sandbox " }).listenHost, "opencode-gateway-sandbox");
  for (const value of ["open code", "host/path", "a;b"]) {
    assert.throws(() => loadConfig({ OPENCODE_GATEWAY_LISTEN_HOST: value }), /OPENCODE_GATEWAY_LISTEN_HOST is .*; it must be a host name or an address of the container/, value);
  }
});

test("with a listen host the gateway answers on its addresses and the loopback address of the health check, and on no other", async (t) => {
  // 127.0.0.2 stands for the network of the sandbox, 127.0.0.3 for the
  // network of the services
  const port = await new Promise((resolve) => {
    const probe = createServer().listen(0, "127.0.0.1", () => {
      const { port: free } = probe.address();
      probe.close(() => resolve(free));
    });
  });
  const child = spawn(process.execPath, [fileURLToPath(new URL("./gateway.mjs", import.meta.url))], {
    env: { PATH: process.env.PATH, OPENCODE_GATEWAY_PORT: String(port), OPENCODE_GATEWAY_LISTEN_HOST: "127.0.0.2" },
    stdio: ["ignore", "pipe", "pipe"],
  });
  let output = "";
  child.stdout.on("data", (chunk) => (output += chunk));
  child.stderr.on("data", (chunk) => (output += chunk));
  t.after(() => child.kill("SIGTERM"));
  // the gateway opens its ports within milliseconds; 10s is the bound for a
  // loaded machine, and no event of the child says when they are open
  const deadline = Date.now() + 10000;
  let health;
  while (!health && Date.now() < deadline) {
    health = await fetch(`http://127.0.0.2:${port}/health`).catch(() => undefined);
    if (!health) await new Promise((resolve) => setTimeout(resolve, 100));
  }
  assert.equal(health?.status, 200, output);
  assert.equal((await fetch(`http://127.0.0.1:${port}/health`)).status, 200);
  await assert.rejects(fetch(`http://127.0.0.3:${port}/health`), /fetch failed/);
  assert.match(output, new RegExp(`opencode gateway on port ${port} on 127\\.0\\.0\\.2, 127\\.0\\.0\\.1`));
});

test("a listen host of the gateway in no network of the container stops the start and names it", async () => {
  const child = spawn(process.execPath, [fileURLToPath(new URL("./gateway.mjs", import.meta.url))], {
    env: { PATH: process.env.PATH, OPENCODE_GATEWAY_PORT: "0", OPENCODE_GATEWAY_LISTEN_HOST: "no-such-host.invalid", OPENCODE_LISTEN_TIMEOUT: "1" },
    stdio: ["ignore", "pipe", "pipe"],
  });
  let output = "";
  child.stderr.on("data", (chunk) => (output += chunk));
  // a gateway that does not stop runs on and sends no event; 5s is far above
  // the milliseconds the refusal takes, so the test fails on its own
  let timer;
  const code = await Promise.race([new Promise((resolve) => child.on("exit", resolve)),
    new Promise((resolve) => { timer = setTimeout(() => resolve("running"), 5000); })]);
  clearTimeout(timer);
  if (code === "running") child.kill("SIGTERM");
  assert.equal(code, 1, output);
  assert.match(output, /opencode gateway: OPENCODE_GATEWAY_LISTEN_HOST is "no-such-host.invalid", which names no address of this container within OPENCODE_LISTEN_TIMEOUT=1 seconds/);
  assert.match(output, /waiting for OPENCODE_GATEWAY_LISTEN_HOST no-such-host.invalid for at most 1 seconds \(OPENCODE_LISTEN_TIMEOUT\)/);
});

test("the time the gateway waits for its listen host is a number of seconds, 120 by default", () => {
  assert.equal(loadConfig({}).listenTimeout, 120);
  assert.equal(loadConfig({ OPENCODE_LISTEN_TIMEOUT: " 5 " }).listenTimeout, 5);
  for (const value of ["0", "-1", "1.5", "2m", "100000"]) {
    assert.throws(() => loadConfig({ OPENCODE_LISTEN_TIMEOUT: value }), /OPENCODE_LISTEN_TIMEOUT is .*; it must be a number of seconds from 1 to 99999/, value);
  }
});

test("every other path is refused", async () => {
  for (const path of ["/", "/admin", "/v2/x", "/mcpx", "/v1", "/mcp"]) {
    const response = await fetch(`${url}${path}`);
    assert.equal(response.status, 404, path);
  }
});

// a raw request line, which fetch would normalise before sending
const raw = (path) => new Promise((resolve, reject) => {
  const call = httpRequest({ host: "127.0.0.1", port: new URL(url).port, path, method: "GET" }, (response) => {
    response.resume();
    resolve(response.statusCode);
  });
  call.on("error", reject);
  call.end();
});

test("a dot segment cannot leave the route it came in on", async () => {
  for (const path of ["/mcp/../v1/default/banks", "/mcp/shared/../../v1/models", "/v1/../mcp/x/", "/mcp/%2e%2e/v1/default/banks", "/v1/%2E%2E/admin", "/mcp/github/../shared/", "/mcp/gitea/%2e%2e/healthz", "/mcp/github/./"]) {
    assert.equal(await raw(path), 404, path);
  }
});

test("health answers from the gateway itself", async () => {
  const response = await fetch(`${url}/health`);
  assert.equal(response.status, 200);
});

test("an unreachable upstream answers 502 and names it", async () => {
  const broken = createGateway({ port: 0, routes: [{ prefix: "/v1/", target: "http://127.0.0.1:9", key: "k" }] });
  await new Promise((resolve) => broken.listen(0, "127.0.0.1", resolve));
  const response = await fetch(`${address(broken)}/v1/models`);
  broken.close();
  assert.equal(response.status, 502);
  assert.match(await response.text(), /upstream unreachable/);
});

test("without a key file the call goes out without any key, the placeholder removed", async () => {
  const open = createGateway(loadConfig({ LITELLM_URL: environment.LITELLM_URL, HINDSIGHT_URL: environment.HINDSIGHT_URL }));
  await new Promise((resolve) => open.listen(0, "127.0.0.1", resolve));
  const seen = await (await fetch(`${address(open)}/v1/models`, { headers: { authorization: "Bearer placeholder" } })).json();
  open.close();
  assert.equal(seen.authorization, undefined);
});

test("a missing or empty key file stops the start and names it", () => {
  assert.throws(() => readSecret("K", { K: join(directory, "absent") }), /absent/);
  assert.throws(() => readSecret("K", { K: secret("empty", "\n") }), /empty/);
  assert.equal(readSecret("K", {}), undefined);
});

test("an upstream address must be http or https", () => {
  assert.throws(() => upstreamUrl("LITELLM_URL", "", { LITELLM_URL: "ftp://x" }), /LITELLM_URL/);
  assert.equal(upstreamUrl("LITELLM_URL", "http://litellm:4000/", {}), "http://litellm:4000");
});

// synthetic credentials in the user information of an upstream address
const CREDENTIAL_USER = "synthetic-user";
const CREDENTIAL_TOKEN = "synthetic-token";
const withCredentials = (target) => target.replace("://", `://${CREDENTIAL_USER}:${CREDENTIAL_TOKEN}@`);
const assertNoCredentials = (text, context) => {
  assert.doesNotMatch(text, new RegExp(CREDENTIAL_USER), context);
  assert.doesNotMatch(text, new RegExp(CREDENTIAL_TOKEN), context);
};

// the gateway as the image starts it, with its standard output and error
const startGateway = (env) => {
  const child = spawn(process.execPath, [fileURLToPath(new URL("./gateway.mjs", import.meta.url))], {
    env: { PATH: process.env.PATH, ...env },
    stdio: ["ignore", "pipe", "pipe"],
  });
  child.output = "";
  child.stdout.on("data", (chunk) => (child.output += chunk));
  child.stderr.on("data", (chunk) => (child.output += chunk));
  return child;
};

const freePort = () => new Promise((resolve) => {
  const probe = createServer().listen(0, "127.0.0.1", () => {
    const { port } = probe.address();
    probe.close(() => resolve(port));
  });
});

test("credentials in an upstream address reach the upstream alone, never the log or the client", async (t) => {
  const port = await freePort();
  const child = startGateway({
    OPENCODE_GATEWAY_PORT: String(port),
    LITELLM_URL: withCredentials(address(litellm)),
    // nothing listens on port 9, so every call of this route fails
    HINDSIGHT_URL: withCredentials("http://127.0.0.1:9"),
  });
  t.after(() => child.kill("SIGTERM"));
  // the gateway opens its port within milliseconds; 10s is the bound for a
  // loaded machine, and no event of the child says when it is open
  const deadline = Date.now() + 10000;
  let health;
  while (!health && Date.now() < deadline) {
    health = await fetch(`http://127.0.0.1:${port}/health`).catch(() => undefined);
    if (!health) await new Promise((resolve) => setTimeout(resolve, 100));
  }
  assert.equal(health?.status, 200, child.output);
  // the route works, and the upstream gets the credentials of its address
  const seen = await (await fetch(`http://127.0.0.1:${port}/v1/models`)).json();
  assert.equal(seen.authorization, `Basic ${Buffer.from(`${CREDENTIAL_USER}:${CREDENTIAL_TOKEN}`).toString("base64")}`);
  // a failing upstream names its address without the credentials
  const failed = await fetch(`http://127.0.0.1:${port}/mcp/shared/`);
  const answer = await failed.text();
  assert.equal(failed.status, 502);
  assert.match(answer, /"upstream":"http:\/\/127\.0\.0\.1:9"/);
  assertNoCredentials(answer, "answer of the failing upstream");
  assert.match(child.output, new RegExp(`/v1/ → ${address(litellm)}`));
  assertNoCredentials(child.output, "start of the gateway");
});

test("a wrong upstream address stops the start and names the setting, never the value", async () => {
  for (const value of [withCredentials("ftp://gateway.invalid"), withCredentials("https://gateway.invalid:99999"), `https://${CREDENTIAL_USER}:${CREDENTIAL_TOKEN}@`]) {
    assert.throws(() => upstreamUrl("LITELLM_URL", "", { LITELLM_URL: value }), (error) => {
      assert.match(error.message, /^LITELLM_URL /, value);
      assertNoCredentials(error.message, value);
      return true;
    });
    const child = startGateway({ OPENCODE_GATEWAY_PORT: "0", LITELLM_URL: value });
    // a gateway that does not stop runs on and sends no event; 5s is far above
    // the milliseconds the refusal takes, so the test fails on its own
    let timer;
    const code = await Promise.race([new Promise((resolve) => child.on("exit", resolve)),
      new Promise((resolve) => { timer = setTimeout(() => resolve("running"), 5000); })]);
    clearTimeout(timer);
    if (code === "running") child.kill("SIGTERM");
    assert.equal(code, 1, child.output);
    assert.match(child.output, /opencode gateway: LITELLM_URL /, value);
    assertNoCredentials(child.output, value);
  }
});
