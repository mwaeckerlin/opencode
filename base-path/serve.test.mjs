// Tests of base-path/serve.mjs against real HTTP servers of node standing in
// for OpenCode: requests, answers and websocket upgrades below the base path,
// the bare base path, the root, the login link, the alert relay, and the
// start of the front process.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import test from "node:test";
import { fileURLToPath } from "node:url";
import zlib from "node:zlib";

import crypto from "node:crypto";

import { UPSTREAM_PORT } from "./configuration.mjs";
import { alertSession, createAlertServer, createFrontServer, kindOf, prepareAlertSession } from "./serve.mjs";

const SERVE = fileURLToPath(new URL("./serve.mjs", import.meta.url));
const fixture = (name) => fs.readFileSync(new URL(`./fixtures/${name}`, import.meta.url), "utf8");
const PAGE = fixture("index.html");
const ROUTER = fixture("router.js");
const CSP = "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'";

// OpenCode as the front process sees it: the page for every unknown path, the
// bundle, a stylesheet, the manifest, JSON with the path it saw, redirects, an
// event stream, and websocket upgrades that echo or refuse.
function opencode(request, response) {
  const url = request.url;
  if (url === "/assets/index-BVEDUzgq.js") {
    response.writeHead(200, { "content-type": "text/javascript" });
    response.end(ROUTER);
  } else if (url === "/assets/twice.js") {
    response.writeHead(200, { "content-type": "text/javascript" });
    response.end(ROUTER + ROUTER);
  } else if (url === "/assets/index-DLiUNAg_.css") {
    const body = zlib.gzipSync("@font-face{src:url(/assets/Inter.ttf)}");
    response.writeHead(200, { "content-type": "text/css", "content-encoding": "gzip", "content-length": body.length });
    response.end(body);
  } else if (url === "/site.webmanifest") {
    response.writeHead(200, { "content-type": "application/manifest+json" });
    response.end(fixture("site.webmanifest"));
  } else if (url === "/redirect") {
    response.writeHead(302, { location: "/session?x=1" });
    response.end();
  } else if (url === "/redirect-away") {
    response.writeHead(302, { location: "https://opencode.ai/auth" });
    response.end();
  } else if (url === "/global/event") {
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.write("data: first\n\n");
  } else if (url.startsWith("/global/") || url.startsWith("/session")) {
    response.writeHead(200, { "content-type": "application/json", "x-encoding": request.headers["accept-encoding"] ?? "none" });
    response.end(JSON.stringify({ url, method: request.method, authorization: request.headers.authorization ?? null }));
  } else {
    response.writeHead(200, { "content-type": "text/html", "content-security-policy": CSP });
    response.end(PAGE);
  }
}

async function stack(t, basePath = "/opencode", loginUrl = "") {
  const upstream = http.createServer(opencode);
  upstream.on("upgrade", (request, socket) => {
    if (request.url.startsWith("/pty/")) {
      socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nX-Path: ${request.url}\r\n\r\n`);
      socket.on("data", (chunk) => socket.write(`echo ${chunk}`));
      socket.on("end", () => socket.end());
    } else {
      socket.end("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"Secure Area\"\r\nContent-Length: 4\r\n\r\nnope");
    }
  });
  await new Promise((resolve) => upstream.listen(0, "127.0.0.1", resolve));
  const front = createFrontServer({ basePath, loginUrl, port: upstream.address().port });
  await new Promise((resolve) => front.listen(0, "127.0.0.1", resolve));
  t.after(() => {
    front.closeAllConnections();
    upstream.closeAllConnections();
    front.close();
    upstream.close();
  });
  return { url: `http://127.0.0.1:${front.address().port}`, port: front.address().port };
}

function upgrade(port, path, send) {
  return new Promise((resolve, reject) => {
    const socket = net.connect(port, "127.0.0.1", () => {
      socket.write(`GET ${path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n` +
        "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n");
    });
    let answer = "";
    socket.on("data", (chunk) => {
      answer += chunk;
      if (send && answer.includes("\r\n\r\n") && !answer.includes("echo")) socket.write(send);
      if (answer.includes("echo")) socket.end();
    });
    socket.on("end", () => resolve(answer));
    socket.on("close", () => resolve(answer));
    socket.on("error", reject);
  });
}

test("below the base path OpenCode sees the path of its own routes, outside it sees the path as it is", async (t) => {
  const { url } = await stack(t);
  assert.equal((await (await fetch(`${url}/opencode/global/health?x=1`)).json()).url, "/global/health?x=1");
  const post = await fetch(`${url}/opencode/session`, { method: "POST", body: "{}", headers: { authorization: "Basic b3BlbmNvZGU6cHc=" } });
  assert.deepEqual(await post.json(), { url: "/session", method: "POST", authorization: "Basic b3BlbmNvZGU6cHc=" });
  // the agents of the stack address the server at the root
  assert.equal((await (await fetch(`${url}/session`)).json()).url, "/session");
  assert.equal((await (await fetch(`${url}/global/opencodex`)).json()).url, "/global/opencodex");
});

test("the bare base path redirects to its slash form, with the query", async (t) => {
  const { url } = await stack(t);
  for (const [request, location] of [["/opencode", "/opencode/"], ["/opencode?x=%2F", "/opencode/?x=%2F"]]) {
    const response = await fetch(url + request, { redirect: "manual" });
    assert.equal(response.status, 308);
    assert.equal(response.headers.get("location"), location);
  }
  assert.equal((await fetch(`${url}/opencode`, { method: "POST", body: "x", redirect: "manual" })).status, 308);
});

test("a root-absolute redirect below the base path keeps the base path, a foreign one and one at the root stay", async (t) => {
  const { url } = await stack(t);
  const location = async (request) => (await fetch(url + request, { redirect: "manual" })).headers.get("location");
  assert.equal(await location("/opencode/redirect"), "/opencode/session?x=1");
  assert.equal(await location("/opencode/redirect-away"), "https://opencode.ai/auth");
  assert.equal(await location("/redirect"), "/session?x=1");
});

test("the page below the base path loads the browser script first and keeps its security policy", async (t) => {
  const { url } = await stack(t);
  for (const path of ["/opencode/", "/opencode/L3dvcmtzcGFjZQ/session"]) {
    const response = await fetch(url + path);
    assert.equal(response.headers.get("content-security-policy"), CSP);
    const html = await response.text();
    assert.equal(Number(response.headers.get("content-length")), Buffer.byteLength(html));
    assert.match(html, /<head>\n<script src="\/opencode\/opencode-base-path.js"><\/script>/);
    assert.match(html, /src="\/opencode\/assets\/index-BVEDUzgq.js"/);
    assert.match(html, /href="\/opencode\/assets\/index-DLiUNAg_.css"/);
  }
  // at the root the page is the one of OpenCode
  assert.equal(await (await fetch(`${url}/`)).text(), PAGE);
});

test("the browser script is served below the base path", async (t) => {
  const { url } = await stack(t);
  const response = await fetch(`${url}/opencode/opencode-base-path.js`);
  assert.equal(response.status, 200);
  assert.match(response.headers.get("content-type"), /^text\/javascript/);
  assert.equal(await response.text(), fs.readFileSync(new URL("./opencode-base-path.js", import.meta.url), "utf8"));
});

test("the bundle gives its router the base path, the stylesheet its fonts and the manifest its icons", async (t) => {
  const { url } = await stack(t);
  assert.match(await (await fetch(`${url}/opencode/assets/index-BVEDUzgq.js`)).text(), /const\{base:n=globalThis\.__opencodeBasePath\}=t/);
  const css = await fetch(`${url}/opencode/assets/index-DLiUNAg_.css`);
  assert.equal(css.headers.get("content-encoding"), null);
  assert.equal(await css.text(), "@font-face{src:url(/opencode/assets/Inter.ttf)}");
  assert.deepEqual((await (await fetch(`${url}/opencode/site.webmanifest`)).json()).icons.map((icon) => icon.src),
    ["./web-app-manifest-192x192.png", "./web-app-manifest-512x512.png"]);
  // the root serves the bundle of OpenCode unchanged
  assert.equal(await (await fetch(`${url}/assets/index-BVEDUzgq.js`)).text(), ROUTER);
});

test("below the base path OpenCode is asked for plain text, at the root the client decides", async (t) => {
  const { url } = await stack(t);
  const below = await fetch(`${url}/opencode/global/health`, { headers: { "accept-encoding": "gzip" } });
  assert.equal(below.headers.get("x-encoding"), "none");
  const root = await fetch(`${url}/global/health`, { headers: { "accept-encoding": "gzip" } });
  assert.equal(root.headers.get("x-encoding"), "gzip");
});

test("a bundle with the router code twice answers 502 and names file and text", async (t) => {
  const { url } = await stack(t);
  const response = await fetch(`${url}/opencode/assets/twice.js`);
  assert.equal(response.status, 502);
  assert.match((await response.json()).detail, /\/assets\/twice.js carries the router factory of Solid Router 2 times instead of once/);
});

test("the event stream arrives while it is open", async (t) => {
  const { url } = await stack(t);
  const controller = new AbortController();
  const response = await fetch(`${url}/opencode/global/event`, { signal: controller.signal });
  const reader = response.body.getReader();
  const { value } = await reader.read();
  assert.equal(Buffer.from(value).toString(), "data: first\n\n");
  controller.abort();
});

test("a websocket below the base path reaches OpenCode with the path of its routes and carries data both ways", { timeout: 10000 }, async (t) => {
  const { port } = await stack(t);
  const below = await upgrade(port, "/opencode/pty/abc/connect?ticket=1", "hello");
  assert.match(below, /^HTTP\/1\.1 101 Switching Protocols\r\n/);
  assert.match(below, /X-Path: \/pty\/abc\/connect\?ticket=1\r\n/);
  assert.match(below, /echo hello/);
  assert.match(await upgrade(port, "/pty/abc/connect", "hello"), /X-Path: \/pty\/abc\/connect\r\n/);
  // a refused upgrade comes back as OpenCode wrote it, the bare base path has none
  const refused = await upgrade(port, "/opencode/global/x");
  assert.match(refused, /^HTTP\/1\.1 401 Unauthorized\r\n/);
  assert.match(refused, /WWW-Authenticate: Basic realm="Secure Area"\r\n/);
  assert.match(refused, /nope$/);
  assert.match(await upgrade(port, "/opencode"), /^HTTP\/1\.1 404 Not Found\r\n/);
});

test("an OpenCode that does not answer gives 502 with its address", async (t) => {
  const server = createFrontServer({ basePath: "/opencode", port: 1 });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  const response = await fetch(`http://127.0.0.1:${server.address().port}/opencode/`);
  assert.equal(response.status, 502);
  assert.deepEqual(await response.json(), { error: "OpenCode does not answer", upstream: "http://127.0.0.1:1", detail: "ECONNREFUSED" });
});

test("only page, stylesheet, script and manifest are adjusted", () => {
  assert.equal(kindOf("/", "text/html; charset=utf-8"), "html");
  assert.equal(kindOf("/assets/x.css", "text/css"), "css");
  assert.equal(kindOf("/assets/x.js", "application/javascript"), "script");
  assert.equal(kindOf("/assets/x.js", "text/javascript;charset=utf-8"), "script");
  assert.equal(kindOf("/site.webmanifest", "application/manifest+json"), "manifest");
  assert.equal(kindOf("/site.webmanifest", "application/octet-stream"), "manifest");
  assert.equal(kindOf("/global/event", "text/event-stream"), undefined);
  assert.equal(kindOf("/session", "application/json"), undefined);
  assert.equal(kindOf("/assets/x.png", "image/png"), undefined);
});

const LOGIN = "https://swarm-01/litellm/mysubs";

test("with a login address the page carries the link at the root, and its stylesheet comes from the front process", async (t) => {
  const { url } = await stack(t, "", LOGIN);
  const page = await fetch(`${url}/`, { headers: { accept: "text/html", "accept-encoding": "gzip" } });
  assert.equal(page.headers.get("content-security-policy"), CSP);
  const html = await page.text();
  assert.equal(Number(page.headers.get("content-length")), Buffer.byteLength(html));
  assert.match(html, /<a id="litellm-subscription-login" data-opencode-keep-url href="https:\/\/swarm-01\/litellm\/mysubs" target="_blank" rel="noopener noreferrer">Subscription login<\/a>/);
  assert.match(html, /<link rel="stylesheet" href="\/opencode-login-link.css">/);
  assert.doesNotMatch(html, /opencode-base-path.js/);
  const style = await fetch(`${url}/opencode-login-link.css`);
  assert.equal(style.status, 200);
  assert.match(style.headers.get("content-type"), /^text\/css/);
  assert.equal(await style.text(), fs.readFileSync(new URL("./opencode-login-link.css", import.meta.url), "utf8"));
  // at the root the front process adjusts the page alone, and the API keeps its encoding
  assert.equal(await (await fetch(`${url}/assets/index-BVEDUzgq.js`)).text(), ROUTER);
  assert.equal((await fetch(`${url}/global/health`, { headers: { "accept-encoding": "gzip" } })).headers.get("x-encoding"), "gzip");
});

test("below the base path the page carries the browser script first and the login link", async (t) => {
  const { url } = await stack(t, "/opencode", LOGIN);
  const html = await (await fetch(`${url}/opencode/`)).text();
  assert.match(html, /<head>\n<script src="\/opencode\/opencode-base-path.js"><\/script>/);
  assert.match(html, /<link rel="stylesheet" href="\/opencode\/opencode-login-link.css">/);
  assert.match(html, /href="https:\/\/swarm-01\/litellm\/mysubs"/);
  assert.equal((await fetch(`${url}/opencode/opencode-login-link.css`)).status, 200);
});

// OpenCode for the alert relay: the sessions it lists, the sessions it
// creates, and the messages it takes, with the authorization it saw.
async function alertStack(t, { basePath = "", sessions = [], password = "pw", loginUrl = "", maxBytes = 1048576 } = {}) {
  const seen = { created: [], messages: [], authorization: [] };
  const upstream = http.createServer((request, response) => {
    let body = "";
    request.on("data", (chunk) => (body += chunk));
    request.on("end", () => {
      seen.authorization.push(request.headers.authorization ?? null);
      const json = (status, value) => {
        response.writeHead(status, { "content-type": "application/json" });
        response.end(JSON.stringify(value));
      };
      const message = /^\/session\/([^/]+)\/message$/.exec(request.url);
      if (request.method === "GET" && request.url === "/session") return json(200, sessions);
      if (request.method === "POST" && request.url === "/session") {
        const session = { id: `ses_${seen.created.length + 1}`, title: JSON.parse(body).title, time: { updated: Date.now() } };
        seen.created.push(session);
        sessions.push(session);
        return json(200, session);
      }
      if (request.method === "POST" && message) {
        if (!sessions.some((session) => session.id === message[1])) return json(404, { name: "NotFoundError", data: { message: `Session not found: ${message[1]}` } });
        seen.messages.push({ session: message[1], body: JSON.parse(body) });
        return json(200, { info: { id: `msg_${seen.messages.length}`, role: "user" } });
      }
      json(404, {});
    });
  });
  await new Promise((resolve) => upstream.listen(0, "127.0.0.1", resolve));
  const authorization = `Basic ${Buffer.from(`opencode:${password}`).toString("base64")}`;
  const digest = crypto.createHash("sha256").update("alert-token-of-the-test").digest("hex");
  const session = alertSession({ port: upstream.address().port, title: "Alerts", authorization });
  const front = createFrontServer({ basePath, loginUrl, alerts: { digest, maxBytes, session }, port: upstream.address().port });
  await new Promise((resolve) => front.listen(0, "127.0.0.1", resolve));
  t.after(() => {
    front.closeAllConnections();
    upstream.closeAllConnections();
    front.close();
    upstream.close();
  });
  return { url: `http://127.0.0.1:${front.address().port}`, seen, sessions, session, authorization, upstream };
}

const BEARER = { authorization: "Bearer alert-token-of-the-test", "content-type": "application/json" };
const GRAFANA = fixture("grafana-webhook.json");

test("an alert with the token goes into the alert session without an answer of the model, the session created once", async (t) => {
  const { url, seen, authorization } = await alertStack(t, { loginUrl: LOGIN });
  for (let round = 0; round < 2; round++) {
    const response = await fetch(`${url}/alert`, { method: "POST", headers: BEARER, body: GRAFANA });
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), { session: "ses_1", message: `msg_${round + 1}` });
  }
  assert.deepEqual(seen.created.map((session) => session.title), ["Alerts"]);
  assert.equal(seen.messages.length, 2);
  const { noReply, parts } = seen.messages[0].body;
  assert.equal(noReply, true);
  assert.equal(parts.length, 1);
  assert.equal(parts[0].type, "text");
  assert.match(parts[0].text, /^\[FIRING:2\]  \(blue\)\n\n\*\*Firing\*\*/);
  assert.match(parts[0].text, /\n\nSign in to the subscriptions again: https:\/\/swarm-01\/litellm\/mysubs$/);
  // the front process calls OpenCode with the server password, never with the alert token
  assert.ok(seen.authorization.every((value) => value === authorization), seen.authorization);
});

test("the alert session is found again by its title, and a deleted one is created anew", async (t) => {
  const { url, seen, sessions } = await alertStack(t, { sessions: [
    { id: "ses_old", title: "Alerts", time: { updated: 1 } },
    { id: "ses_new", title: "Alerts", time: { updated: 2 } },
    { id: "ses_child", title: "Alerts", parentID: "ses_new", time: { updated: 3 } },
    { id: "ses_other", title: "Work", time: { updated: 4 } },
  ] });
  assert.deepEqual(await (await fetch(`${url}/alert`, { method: "POST", headers: BEARER, body: GRAFANA })).json(), { session: "ses_new", message: "msg_1" });
  assert.equal(seen.created.length, 0);
  sessions.splice(0, sessions.length);
  assert.deepEqual(await (await fetch(`${url}/alert`, { method: "POST", headers: BEARER, body: GRAFANA })).json(), { session: "ses_1", message: "msg_2" });
  assert.deepEqual(seen.messages.map((entry) => entry.session), ["ses_new", "ses_1"]);
});

test("an alert without the token, with a wrong token or another method is refused and reaches no session", async (t) => {
  const { url, seen } = await alertStack(t);
  for (const headers of [{}, { authorization: "Bearer wrong" }, { authorization: "Basic b3BlbmNvZGU6cHc=" }, { authorization: "alert-token-of-the-test" }]) {
    const response = await fetch(`${url}/alert`, { method: "POST", headers: { "content-type": "application/json", ...headers }, body: GRAFANA });
    assert.equal(response.status, 401, JSON.stringify(headers));
    assert.equal(response.headers.get("www-authenticate"), 'Bearer realm="opencode-alerts"');
  }
  const get = await fetch(`${url}/alert`, { headers: BEARER });
  assert.equal(get.status, 405);
  assert.equal(get.headers.get("allow"), "POST, PUT");
  assert.equal(seen.messages.length, 0);
});

test("an empty alert answers 400, one above the limit 413, and neither reaches the session", async (t) => {
  const { url, seen } = await alertStack(t, { maxBytes: 64 });
  const empty = await fetch(`${url}/alert`, { method: "POST", headers: BEARER, body: " \n" });
  assert.equal(empty.status, 400);
  assert.equal((await empty.json()).error, "the alert is empty");
  const large = await fetch(`${url}/alert`, { method: "POST", headers: BEARER, body: "x".repeat(65) });
  assert.equal(large.status, 413);
  assert.equal((await large.json()).error, "the alert is larger than 64 bytes");
  assert.equal(seen.messages.length, 0);
});

test("the relay answers at the root and below the base path, and the rest of the page stays OpenCode's", async (t) => {
  const { url, seen } = await alertStack(t, { basePath: "/opencode" });
  assert.equal((await fetch(`${url}/opencode/alert`, { method: "POST", headers: BEARER, body: "below" })).status, 200);
  assert.equal((await fetch(`${url}/alert`, { method: "POST", headers: BEARER, body: "root" })).status, 200);
  assert.deepEqual(seen.messages.map((entry) => entry.body.parts[0].text), ["below", "root"]);
  assert.equal((await fetch(`${url}/opencode/alerts`)).status, 404);
});

test("an alert while OpenCode does not answer gives 502 with the cause", async (t) => {
  const digest = crypto.createHash("sha256").update("alert-token-of-the-test").digest("hex");
  const front = createFrontServer({ basePath: "", alerts: { digest, maxBytes: 1048576, session: alertSession({ port: 1, authorization: "" }) }, port: 1 });
  await new Promise((resolve) => front.listen(0, "127.0.0.1", resolve));
  t.after(() => front.close());
  const response = await fetch(`http://127.0.0.1:${front.address().port}/alert`, { method: "POST", headers: BEARER, body: GRAFANA });
  assert.equal(response.status, 502);
  assert.deepEqual(await response.json(), { error: "OpenCode does not answer", detail: "ECONNREFUSED" });
});

test("the alert port answers /alert and 404 for every other path, which never reaches OpenCode", async (t) => {
  const { seen, session } = await alertStack(t);
  const digest = crypto.createHash("sha256").update("alert-token-of-the-test").digest("hex");
  const alertServer = createAlertServer({ alerts: { digest, maxBytes: 1048576, session }, loginUrl: LOGIN });
  await new Promise((resolve) => alertServer.listen(0, "127.0.0.1", resolve));
  t.after(() => alertServer.close());
  const url = `http://127.0.0.1:${alertServer.address().port}`;
  assert.equal((await fetch(`${url}/alert`, { method: "POST", headers: BEARER, body: GRAFANA })).status, 200);
  assert.equal((await fetch(`${url}/alert`, { method: "POST", body: GRAFANA })).status, 401);
  const before = seen.authorization.length;
  for (const [method, path] of [["GET", "/session"], ["POST", "/session"], ["GET", "/global/health"], ["GET", "/"], ["GET", "/opencode/alert"], ["GET", "/alerts"]]) {
    const response = await fetch(url + path, { method, headers: BEARER, body: method === "POST" ? "{}" : undefined });
    assert.equal(response.status, 404, `${method} ${path}`);
    assert.deepEqual(await response.json(), { error: "this port answers /alert alone" });
  }
  assert.equal(seen.authorization.length, before, "a path other than /alert reached OpenCode");
  assert.match(seen.messages[0].body.parts[0].text, /Sign in to the subscriptions again: https:\/\/swarm-01\/litellm\/mysubs$/);
});

test("the front process with an alert port serves alerts there, and the port of the web interface passes /alert on to OpenCode", async (t) => {
  const [port, alertPort] = [await freePort(), await freePort()];
  const front = startFront({ OPENCODE_ALERT_TOKEN_SHA256: crypto.createHash("sha256").update("x").digest("hex"), OPENCODE_PORT: String(port), OPENCODE_ALERT_PORT: String(alertPort) });
  t.after(() => front.child.kill("SIGTERM"));
  const answer = await until(async () => (await fetch(`http://127.0.0.1:${port}/alert`, { method: "POST", body: "x" })).json(), "no answer on the port of the web interface");
  assert.equal(answer.url, "/alert");
  assert.equal((await until(() => fetch(`http://127.0.0.1:${alertPort}/alert`, { method: "POST", body: "x" }), "no answer on the alert port")).status, 401);
  assert.equal((await fetch(`http://127.0.0.1:${alertPort}/session`)).status, 404);
});

test("with a listen host the web interface answers on its addresses and the loopback address, and on no other", async (t) => {
  // every address of 127.0.0.0/8 belongs to the loopback interface: 127.0.0.2
  // stands for the network of the agents, 127.0.0.3 for another network
  const port = await freePort();
  const front = startFront({ OPENCODE_LISTEN_HOST: "127.0.0.2", OPENCODE_PORT: String(port) });
  t.after(() => front.child.kill("SIGTERM"));
  const answer = await until(async () => (await fetch(`http://127.0.0.2:${port}/session`)).json(), "no answer on 127.0.0.2");
  assert.equal(answer.url, "/session");
  assert.equal((await (await fetch(`http://127.0.0.1:${port}/session`)).json()).url, "/session");
  await assert.rejects(fetch(`http://127.0.0.3:${port}/session`), /fetch failed/);
  assert.match(front.output(), new RegExp(`opencode: serving at the root on port ${port} on 127\\.0\\.0\\.2, 127\\.0\\.0\\.1`));
});

test("with an alert host the alert port answers on its addresses alone, and the web interface stays on every address", async (t) => {
  // 127.0.0.2 stands for the network of Alertmanager and Grafana, 127.0.0.1
  // and 127.0.0.3 for the networks of the sandbox and the agents
  const [port, alertPort] = [await freePort(), await freePort()];
  const front = startFront({
    OPENCODE_ALERT_TOKEN_SHA256: crypto.createHash("sha256").update("x").digest("hex"),
    OPENCODE_PORT: String(port), OPENCODE_ALERT_PORT: String(alertPort), OPENCODE_ALERT_HOST: "127.0.0.2",
  });
  t.after(() => front.child.kill("SIGTERM"));
  const refused = await until(() => fetch(`http://127.0.0.2:${alertPort}/alert`, { method: "POST", body: "x" }), "no answer on 127.0.0.2");
  assert.equal(refused.status, 401);
  for (const other of ["127.0.0.1", "127.0.0.3"]) {
    await assert.rejects(fetch(`http://${other}:${alertPort}/alert`, { method: "POST", body: "x" }), /fetch failed/, other);
  }
  assert.equal((await (await fetch(`http://127.0.0.3:${port}/session`)).json()).url, "/session");
  assert.match(front.output(), new RegExp(`opencode: the alert port ${alertPort} answers on 127\\.0\\.0\\.2`));
});

test("the alert session is searched again until OpenCode answers its first session request", async (t) => {
  // OpenCode as it starts: the health check answers, the first session
  // requests do not, then the sessions answer
  let calls = 0;
  const upstream = http.createServer((request, response) => {
    calls += 1;
    if (calls <= 2) {
      response.writeHead(503, { "content-type": "application/json" });
      response.end("{}");
      return;
    }
    response.writeHead(200, { "content-type": "application/json" });
    response.end(JSON.stringify(request.method === "GET" ? [] : { id: "ses_ready", title: "Alerts" }));
  });
  await new Promise((resolve) => upstream.listen(0, "127.0.0.1", resolve));
  t.after(() => upstream.close());
  const session = alertSession({ port: upstream.address().port, authorization: "" });
  assert.equal(await prepareAlertSession(session, "/alert", [1, 1], 1), "ses_ready");
  assert.equal(calls, 4);
  assert.equal(await session.id(), "ses_ready");
});

// OpenCode for the start of the front process: it answers on the port it is
// given, with the arguments it got.
const FAKE = `
import http from "node:http";
const args = process.argv.slice(1);
const port = Number(args[args.indexOf("--port") + 1]);
const host = args[args.indexOf("--hostname") + 1];
http.createServer((request, response) => {
  response.setHeader("content-type", "application/json");
  response.end(JSON.stringify({ url: request.url, args }));
}).listen(port, host);
process.on("SIGTERM", () => process.exit(0));
`;

function freePort() {
  return new Promise((resolve) => {
    const server = net.createServer().listen(0, "127.0.0.1", () => {
      const { port } = server.address();
      server.close(() => resolve(port));
    });
  });
}

function startFront(env) {
  const child = spawn(process.execPath, [SERVE, process.execPath, "--input-type=module", "-e", FAKE, "--"], {
    env: { PATH: process.env.PATH, ...env },
    stdio: ["ignore", "pipe", "pipe"],
  });
  let output = "";
  child.stdout.on("data", (chunk) => (output += chunk));
  child.stderr.on("data", (chunk) => (output += chunk));
  const exit = new Promise((resolve) => child.on("exit", (code) => resolve({ code, output })));
  return { child, exit, output: () => output };
}

async function until(check, what) {
  const deadline = Date.now() + 15000;
  while (Date.now() < deadline) {
    const result = await check().catch(() => undefined);
    if (result) return result;
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  throw new Error(`${what} within 15s`);
}

test("the front process starts OpenCode behind it and serves it below the base path", async (t) => {
  const port = await freePort();
  const front = startFront({ OPENCODE_BASE_PATH: "/opencode", OPENCODE_PORT: String(port) });
  t.after(() => front.child.kill("SIGTERM"));
  const answer = await until(async () => (await fetch(`http://127.0.0.1:${port}/opencode/session`)).json(), "no answer below the base path");
  assert.equal(answer.url, "/session");
  assert.deepEqual(answer.args.slice(-5), ["web", "--hostname", "127.0.0.1", "--port", String(UPSTREAM_PORT)]);
  assert.match(front.output(), new RegExp(`opencode: serving below /opencode/ on port ${port}`));
  // a stop of the container stops OpenCode and the front process
  front.child.kill("SIGTERM");
  assert.equal((await front.exit).code, 0);
});

test("with / as base path OpenCode itself listens on the port, at the root", async (t) => {
  const port = await freePort();
  const front = startFront({ OPENCODE_BASE_PATH: "/", OPENCODE_PORT: String(port) });
  t.after(() => front.child.kill("SIGTERM"));
  const answer = await until(async () => (await fetch(`http://127.0.0.1:${port}/session`)).json(), "no answer at the root");
  assert.deepEqual(answer.args.slice(-5), ["web", "--hostname", "0.0.0.0", "--port", String(port)]);
  assert.doesNotMatch(front.output(), /serving below/);
});

test("with a login address alone the front process serves OpenCode at the root, behind it", async (t) => {
  const port = await freePort();
  const front = startFront({ LITELLM_SUBSCRIPTION_LOGIN_URL: LOGIN, OPENCODE_PORT: String(port) });
  t.after(() => front.child.kill("SIGTERM"));
  const answer = await until(async () => (await fetch(`http://127.0.0.1:${port}/session`)).json(), "no answer at the root");
  assert.equal(answer.url, "/session");
  assert.deepEqual(answer.args.slice(-5), ["web", "--hostname", "127.0.0.1", "--port", String(UPSTREAM_PORT)]);
  assert.match(front.output(), new RegExp(`opencode: serving at the root on port ${port}`));
  assert.match(front.output(), /opencode: the web interface links to the subscription login https:\/\/swarm-01\/litellm\/mysubs/);
});

test("with an alert token digest alone the front process serves OpenCode at the root, behind it", async (t) => {
  const port = await freePort();
  const front = startFront({ OPENCODE_ALERT_TOKEN_SHA256: crypto.createHash("sha256").update("x").digest("hex"), OPENCODE_PORT: String(port) });
  t.after(() => front.child.kill("SIGTERM"));
  const answer = await until(async () => (await fetch(`http://127.0.0.1:${port}/session`)).json(), "no answer at the root");
  assert.deepEqual(answer.args.slice(-5), ["web", "--hostname", "127.0.0.1", "--port", String(UPSTREAM_PORT)]);
  const refused = await fetch(`http://127.0.0.1:${port}/alert`, { method: "POST", body: "x" });
  assert.equal(refused.status, 401);
});

test("a wrong setting stops the start with a message that names it", async () => {
  for (const [env, message] of [
    [{ LITELLM_SUBSCRIPTION_LOGIN_URL: "litellm/mysubs" }, /opencode: configuration error: LITELLM_SUBSCRIPTION_LOGIN_URL is "litellm\/mysubs"; it must be an http or https address/],
    [{ OPENCODE_ALERT_TOKEN_SHA256: "the token itself" }, /opencode: configuration error: OPENCODE_ALERT_TOKEN_SHA256 is "the token itself"; it must be the SHA-256 digest/],
    [{ OPENCODE_BASE_PATH: "/opencode", OPENCODE_ALERT_SESSION_TITLE: "a\nb" }, /OPENCODE_ALERT_SESSION_TITLE is "a\\nb"/],
    [{ OPENCODE_BASE_PATH: "/opencode", OPENCODE_ALERT_MAX_BYTES: "1MB" }, /OPENCODE_ALERT_MAX_BYTES is "1MB"/],
    [{ OPENCODE_ALERT_PORT: "4097" }, /OPENCODE_ALERT_PORT is set without OPENCODE_ALERT_TOKEN_SHA256/],
    [{ OPENCODE_BASE_PATH: "/opencode", OPENCODE_ALERT_PORT: "4096" }, /OPENCODE_ALERT_PORT is 4096, the port of the web interface/],
    [{ OPENCODE_LISTEN_HOST: "open code" }, /OPENCODE_LISTEN_HOST is "open code"/],
    [{ OPENCODE_LISTEN_HOST: "no-such-host.invalid", OPENCODE_LISTEN_TIMEOUT: "1" }, /OPENCODE_LISTEN_HOST is "no-such-host.invalid", which names no address of this container within OPENCODE_LISTEN_TIMEOUT=1 seconds/],
    [{ OPENCODE_LISTEN_HOST: "opencode-agents", OPENCODE_LISTEN_TIMEOUT: "2m" }, /OPENCODE_LISTEN_TIMEOUT is "2m"; it must be a number of seconds from 1 to 99999/],
    [{ OPENCODE_BASE_PATH: "/opencode", OPENCODE_ALERT_HOST: "opencode-alerting" }, /OPENCODE_ALERT_HOST is set without OPENCODE_ALERT_PORT/],
    [{ OPENCODE_BASE_PATH: "/opencode", OPENCODE_ALERT_HOST: "open code" }, /OPENCODE_ALERT_HOST is "open code"/],
    [{ OPENCODE_ALERT_TOKEN_SHA256: "0".repeat(64), OPENCODE_ALERT_PORT: "4097", OPENCODE_ALERT_HOST: "no-such-host.invalid", OPENCODE_LISTEN_TIMEOUT: "1" }, /OPENCODE_ALERT_HOST is "no-such-host.invalid", which names no address of this container within OPENCODE_LISTEN_TIMEOUT=1 seconds/],
    [{ OPENCODE_BASE_PATH: "opencode" }, /opencode: configuration error: OPENCODE_BASE_PATH is "opencode"; it must be a path such as \/opencode/],
    [{ OPENCODE_BASE_PATH: "/open code" }, /OPENCODE_BASE_PATH is "\/open code"/],
    [{ OPENCODE_BASE_PATH: "/x/../y" }, /OPENCODE_BASE_PATH is "\/x\/..\/y"/],
    [{ OPENCODE_BASE_PATH: "/opencode", OPENCODE_PORT: String(UPSTREAM_PORT) }, /OPENCODE_PORT is 14096, the port OpenCode itself listens on/],
  ]) {
    // A setting that is not refused starts the front process, which then runs
    // on and sends no event; it gets 5s to stop, far above the 2.7s twelve
    // refusals took together (measured 2026-11-03) and the 1 to 2s of a name
    // that never resolves within OPENCODE_LISTEN_TIMEOUT=1, so the test fails
    // on its own instead of holding the whole file in its limit of 30s.
    const front = startFront(env);
    let timer;
    const result = await Promise.race([front.exit, new Promise((resolve) => { timer = setTimeout(() => resolve(undefined), 5000); })]);
    clearTimeout(timer);
    if (!result) {
      front.child.kill("SIGTERM");
      assert.fail(`the start went on with ${JSON.stringify(env)} instead of stopping with ${message}: ${front.output()}`);
    }
    assert.equal(result.code, 1, result.output);
    assert.match(result.output, message);
  }
});
