#!/usr/bin/env node
// Front process of the sandbox: starts OpenCode on the loopback interface and
// serves it on OPENCODE_PORT.
//
// OpenCode 2 has no server without a password: where none is given, it makes
// up a random one at every start. With a configured server password
// (OPENCODE_SERVER_PASSWORD or OPENCODE_PASSWORD), OpenCode receives it and
// guards its API with it, and this process asks for it on every other path,
// the page and its assets, which OpenCode 2 serves to everybody. Without one,
// this process takes a random password of this start, hands it to
// OpenCode and puts it on every request and websocket upgrade it forwards, so
// the port is open to whoever reaches it, and behind a reverse proxy with OIDC
// sign-in the identity provider is the only login.
//
// OpenCode is one compiled executable; no module can be loaded ahead of its
// server. Below a base path, this process takes the base path off every
// request and websocket upgrade below it, puts it in front of every
// root-absolute Location, answers the bare base path with a redirect to its
// slash form, and adjusts what the browser needs below the base path: the page
// loads the browser script first and names its files below the base path, the
// stylesheets name their fonts there, the web manifest names its icons
// relative to itself, and the bundle gives its router the base path
// (patch-upstream.mjs). Requests outside the base path reach OpenCode
// unchanged, for the health check and for the agents that address the server
// inside the stack.
//
// With a login address, the page carries a link to the login page of the
// LiteLLM subscriptions. With the digest of an alert token, POST /alert puts
// the body of a Grafana or Alertmanager webhook into a fixed session of
// OpenCode, without an answer of the model.
//
//   serve.mjs [<opencode command>...]   default /usr/local/bin/opencode
import { spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import { pathToFileURL } from "node:url";
import zlib from "node:zlib";

import {
  ALERT_PATH,
  ConfigurationError,
  LOGIN_STYLE_NAME,
  SCRIPT_NAME,
  SERVER_REALM,
  UPSTREAM_PORT,
  alertText,
  basicAuthorization,
  isApiPath,
  withoutAuthToken,
  parseBasePath,
  parseByteLimit,
  parseAlertPort,
  parseListenHost,
  parseListenTimeout,
  resolveListenAddresses,
  parseLoginUrl,
  parsePort,
  parseRetryDelays,
  parseSessionTitle,
  parseTokenDigest,
  prefixLocation,
  presentsPassword,
  rewriteCss,
  rewriteHtml,
  rewriteManifest,
  routeRequestUrl,
  serverPassword,
  tokenMatches,
} from "./configuration.mjs";
import { PatchError, patchScript } from "./patch-upstream.mjs";

// OpenCode answered its first request after about two seconds in the image
// (measured 2026-10-27); the limit leaves room for a slow volume.
const START_TIMEOUT = 120000;

// headers that describe one connection and are not forwarded (RFC 9110 7.6.1)
const HOP_BY_HOP = new Set(["connection", "keep-alive", "proxy-connection", "te", "trailer", "transfer-encoding", "upgrade"]);

const SCRIPT = fs.readFileSync(new URL(`./${SCRIPT_NAME}`, import.meta.url));
const LOGIN_STYLE = fs.readFileSync(new URL(`./${LOGIN_STYLE_NAME}`, import.meta.url));

function pathOf(url) {
  const end = url.search(/[?#]/);
  return end < 0 ? url : url.slice(0, end);
}

// What the front process adjusts in an answer below the base path.
export function kindOf(url, contentType = "") {
  const type = String(contentType).toLowerCase();
  if (type.startsWith("text/html")) return "html";
  if (type.startsWith("text/css")) return "css";
  if (type.includes("javascript")) return "script";
  if (type.includes("manifest+json") || pathOf(url).endsWith(".webmanifest")) return "manifest";
  return undefined;
}

function transform(kind, url, text, basePath, loginUrl) {
  if (kind === "html") return rewriteHtml(text, basePath, loginUrl);
  if (kind === "css") return rewriteCss(text, basePath);
  if (kind === "script") return patchScript(pathOf(url), text);
  return rewriteManifest(text);
}

function decode(body, encoding = "identity") {
  if (encoding === "gzip" || encoding === "x-gzip") return zlib.gunzipSync(body);
  if (encoding === "deflate") return zlib.inflateSync(body);
  if (encoding === "br") return zlib.brotliDecompressSync(body);
  return body;
}

function forwardedHeaders(headers) {
  const copy = {};
  for (const [name, value] of Object.entries(headers)) {
    if (!HOP_BY_HOP.has(name.toLowerCase())) copy[name] = value;
  }
  return copy;
}

function answerHeaders(answer, inside, basePath) {
  const headers = forwardedHeaders(answer.headers);
  if (inside && headers.location !== undefined) headers.location = prefixLocation(headers.location, basePath);
  return headers;
}

function sendJson(response, status, body) {
  const text = JSON.stringify(body);
  response.writeHead(status, { "content-type": "application/json", "content-length": Buffer.byteLength(text) });
  response.end(text);
}

const REFUSAL = JSON.stringify({ error: "OpenCode needs its server password: user opencode with HTTP Basic authentication" });

// Whether a request outside OpenCode's API lacks the configured server
// password. OpenCode 2 serves its page and assets to everybody and guards its
// API alone; the front process asks for the password on every other path, so
// the browser asks its user for it when he opens the page and sends it with
// the requests of the interface, as with OpenCode 1. OpenCode decides on the
// API itself.
function lacksPassword(request, url, password) {
  return Boolean(password) && !isApiPath(pathOf(url)) && !presentsPassword(request.url, request.headers.authorization, password);
}

// A JSON call of the front process to OpenCode.
function call({ host, port, authorization }, method, path, body) {
  return new Promise((resolve, reject) => {
    const text = body === undefined ? "" : JSON.stringify(body);
    const headers = { accept: "application/json" };
    if (body !== undefined) Object.assign(headers, { "content-type": "application/json", "content-length": Buffer.byteLength(text) });
    if (authorization) headers.authorization = authorization;
    const request = http.request({ host, port, method, path, headers, timeout: 30000 }, (answer) => {
      const chunks = [];
      answer.on("data", (chunk) => chunks.push(chunk));
      answer.on("error", reject);
      answer.on("end", () => {
        const raw = Buffer.concat(chunks).toString("utf8");
        let json;
        try {
          json = raw ? JSON.parse(raw) : undefined;
        } catch {
          json = undefined;
        }
        resolve({ status: answer.statusCode, json, raw });
      });
    });
    request.on("timeout", () => request.destroy(new Error(`${method} ${path} got no answer within 30s`)));
    request.on("error", reject);
    request.end(text);
  });
}

export class AlertError extends Error {
  constructor(status, message, detail) {
    super(message);
    this.status = status;
    this.detail = detail;
  }
}

// The pages of sessions the search for the alert session reads at most; one
// page holds 50 sessions whose title contains the title of the alert session.
const SESSION_PAGES = 20;

const ok = (status) => status === 200 || status === 201;

// The session that collects the alerts: found again by its title among the
// sessions of OpenCode that are not archived, created where none carries it.
// OpenCode 2 lists its sessions at /api/session in pages of
// { data: [...], cursor: { next } } and takes a message without an answer of
// the model as a prompt with resume false: the web interface shows it in the
// session, and it waits in the inbox of the session until a run takes it. A
// synthetic message would wait there as well, but the web interface does not
// show it.
export function alertSession({ host = "127.0.0.1", port = UPSTREAM_PORT, title = "Alerts", authorization }) {
  const target = { host, port, authorization };
  let pending;
  const unreachable = (error) => new AlertError(502, "OpenCode does not answer", error.code || error.message);
  async function find() {
    let own;
    let query = `search=${encodeURIComponent(title)}&archived=false&limit=50`;
    for (let page = 0; page < SESSION_PAGES && query; page++) {
      const path = `/api/session?${query}`;
      const listed = await call(target, "GET", path).catch((error) => {
        throw unreachable(error);
      });
      if (listed.status !== 200 || !Array.isArray(listed.json?.data)) {
        throw new AlertError(502, "OpenCode did not list its sessions", `GET ${path} answered ${listed.status}: ${listed.raw.slice(0, 200)}`);
      }
      for (const session of listed.json.data) {
        if (session?.title !== title || session.parentID || typeof session.id !== "string") continue;
        if (!own || (session.time?.updated ?? 0) > (own.time?.updated ?? 0)) own = session;
      }
      const next = listed.json.cursor?.next;
      query = typeof next === "string" && next ? `cursor=${encodeURIComponent(next)}` : "";
    }
    if (own) return own.id;
    const created = await call(target, "POST", "/api/session", { title }).catch((error) => {
      throw unreachable(error);
    });
    if (!ok(created.status) || typeof created.json?.data?.id !== "string") {
      throw new AlertError(502, "OpenCode did not create the alert session", `POST /api/session answered ${created.status}: ${created.raw.slice(0, 200)}`);
    }
    return created.json.data.id;
  }
  async function post(sessionID, text) {
    return call(target, "POST", `/api/session/${encodeURIComponent(sessionID)}/prompt`, { text, resume: false }).catch((error) => {
      throw unreachable(error);
    });
  }
  return {
    title,
    // one search at a time, so two alerts at the start create one session
    id() {
      pending ??= find().catch((error) => {
        pending = undefined;
        throw error;
      });
      return pending;
    },
    // a session deleted in the web interface is found or created anew, once
    async post(text) {
      let sessionID = await this.id();
      let answer = await post(sessionID, text);
      if (answer.status === 404) {
        pending = undefined;
        sessionID = await this.id();
        answer = await post(sessionID, text);
      }
      if (!ok(answer.status)) {
        throw new AlertError(502, "OpenCode did not take the alert", `POST /api/session/${sessionID}/prompt answered ${answer.status}: ${answer.raw.slice(0, 200)}`);
      }
      return { session: sessionID, message: answer.json?.data?.id ?? null };
    },
  };
}

// Reads a request body up to a limit; a larger one stops with 413.
function readBody(request, limit) {
  return new Promise((resolve, reject) => {
    const declared = Number(request.headers["content-length"]);
    if (Number.isFinite(declared) && declared > limit) {
      reject(new AlertError(413, `the alert is larger than ${limit} bytes`, `content-length ${declared}`));
      request.resume();
      return;
    }
    const chunks = [];
    let size = 0;
    const collect = (chunk) => {
      size += chunk.length;
      if (size > limit) {
        // the rest is read and dropped, so the answer reaches the sender
        request.off("data", collect);
        request.resume();
        reject(new AlertError(413, `the alert is larger than ${limit} bytes`, `more than ${limit} bytes arrived`));
        return;
      }
      chunks.push(chunk);
    };
    request.on("data", collect);
    request.on("end", () => resolve(Buffer.concat(chunks).toString("utf8")));
    request.on("error", reject);
  });
}

async function relayAlert(request, response, { alerts, loginUrl }) {
  if (request.method !== "POST" && request.method !== "PUT") {
    response.writeHead(405, { allow: "POST, PUT", "content-type": "application/json" });
    response.end(JSON.stringify({ error: "an alert is sent with POST or PUT" }));
    return;
  }
  if (!tokenMatches(request.headers.authorization, alerts.digest)) {
    request.resume();
    response.writeHead(401, { "www-authenticate": 'Bearer realm="opencode-alerts"', "content-type": "application/json" });
    response.end(JSON.stringify({ error: "the alert needs the alert token as Authorization: Bearer <token>" }));
    return;
  }
  try {
    const body = await readBody(request, alerts.maxBytes);
    const text = alertText(body, request.headers["content-type"], loginUrl);
    if (!text) throw new AlertError(400, "the alert is empty", "the body carries no text");
    sendJson(response, 200, await alerts.session.post(text));
  } catch (error) {
    if (!(error instanceof AlertError)) throw error;
    if (error.status >= 500) console.error(`opencode: alert not delivered: ${error.message}: ${error.detail}`);
    if (!response.headersSent) sendJson(response, error.status, { error: error.message, detail: error.detail });
  }
}

// The listener of OPENCODE_ALERT_PORT: /alert and nothing else, so a sender
// on that port reaches no other route of OpenCode.
export function createAlertServer({ alerts, loginUrl = "" }) {
  return http.createServer((request, response) => {
    if (pathOf(request.url) !== ALERT_PATH) {
      request.resume();
      sendJson(response, 404, { error: "this port answers /alert alone" });
      return;
    }
    relayAlert(request, response, { alerts, loginUrl }).catch((error) => {
      console.error(`opencode: alert failed: ${error.stack ?? error}`);
      if (!response.headersSent) sendJson(response, 500, { error: "the alert could not be relayed", detail: error.message });
    });
  });
}

// The headers of a request to OpenCode: with `authorization`, the password of
// this start replaces whatever the client sent.
function upstreamHeaders(headers, authorization) {
  return authorization ? { ...headers, authorization } : headers;
}

// The address of a request to OpenCode: with `authorization`, without the
// auth_token of the client, which OpenCode would read first.
function upstreamPath(url, authorization) {
  return authorization ? withoutAuthToken(url) : url;
}

// basePath "" serves at the root; loginUrl "" shows no link; alerts, where
// given, is { digest, maxBytes, session } and switches the alert relay on;
// authorization, where given, goes to OpenCode on every forwarded request and
// upgrade in place of the one of the client; password, where given, is the
// configured server password every request outside the API carries.
export function createFrontServer({ basePath, loginUrl = "", alerts, authorization, password, host = "127.0.0.1", port = UPSTREAM_PORT }) {
  const upstream = `http://${host}:${port}`;

  function forward(request, response, route) {
    const inside = route.kind === "inside";
    // at the root, a page the browser asks for carries the login link
    const page = !basePath && loginUrl && /text\/html/i.test(request.headers.accept ?? "");
    const headers = upstreamHeaders(forwardedHeaders(request.headers), authorization);
    // an answer the front process adjusts has to arrive as plain text
    if (inside || page) delete headers["accept-encoding"];
    const proxied = http.request({ host, port, method: request.method, path: upstreamPath(route.url, authorization), headers }, (answer) => {
      const out = answerHeaders(answer, inside, basePath);
      const adjusted = request.method !== "HEAD" && answer.statusCode === 200;
      const found = adjusted && (inside || page) ? kindOf(route.url, answer.headers["content-type"]) : undefined;
      const kind = inside || found === "html" ? found : undefined;
      if (!kind) {
        response.writeHead(answer.statusCode ?? 502, out);
        answer.pipe(response);
        return;
      }
      const chunks = [];
      answer.on("data", (chunk) => chunks.push(chunk));
      answer.on("error", (error) => response.destroy(error));
      answer.on("end", () => {
        let body;
        try {
          const text = decode(Buffer.concat(chunks), answer.headers["content-encoding"]).toString("utf8");
          body = Buffer.from(transform(kind, route.url, text, basePath, loginUrl), "utf8");
        } catch (error) {
          const detail = error instanceof PatchError ? error.message : `${pathOf(route.url)} could not be adjusted below ${basePath || "/"}: ${error.message}`;
          console.error(`opencode: ${detail}`);
          sendJson(response, 502, { error: "the interface of OpenCode cannot be served below the base path", detail });
          return;
        }
        delete out["content-encoding"];
        delete out["content-length"];
        out["content-length"] = body.length;
        response.writeHead(answer.statusCode, out);
        response.end(body);
      });
    });
    proxied.on("error", (error) => {
      if (response.headersSent) {
        response.destroy(error);
        return;
      }
      sendJson(response, 502, { error: "OpenCode does not answer", upstream, detail: error.code || error.message });
    });
    request.pipe(proxied);
  }

  function serveFile(request, response, type, content) {
    response.writeHead(200, { "content-type": `${type}; charset=utf-8`, "content-length": content.length, "cache-control": "no-cache" });
    response.end(request.method === "HEAD" ? undefined : content);
  }

  const server = http.createServer((request, response) => {
    const route = routeRequestUrl(request.url, basePath);
    if (route.kind === "bare") {
      response.writeHead(308, { location: route.url, "content-length": "0" });
      response.end();
      return;
    }
    // the path of the request where the page lies: below the base path, or
    // anywhere without one
    const local = route.kind === "inside" || !basePath ? pathOf(route.url) : undefined;
    const read = request.method === "GET" || request.method === "HEAD";
    if (alerts && (local ?? pathOf(request.url)) === ALERT_PATH) {
      relayAlert(request, response, { alerts, loginUrl }).catch((error) => {
        console.error(`opencode: alert failed: ${error.stack ?? error}`);
        if (!response.headersSent) sendJson(response, 500, { error: "the alert could not be relayed", detail: error.message });
      });
      return;
    }
    if (basePath && local === `/${SCRIPT_NAME}` && read) {
      serveFile(request, response, "text/javascript", SCRIPT);
      return;
    }
    if (loginUrl && local === `/${LOGIN_STYLE_NAME}` && read) {
      serveFile(request, response, "text/css", LOGIN_STYLE);
      return;
    }
    if (lacksPassword(request, route.url, password)) {
      request.resume();
      response.writeHead(401, { "www-authenticate": SERVER_REALM, "content-type": "application/json", "content-length": Buffer.byteLength(REFUSAL) });
      response.end(REFUSAL);
      return;
    }
    forward(request, response, route);
  });

  server.on("upgrade", (request, socket, head) => {
    const route = routeRequestUrl(request.url, basePath);
    if (route.kind === "bare") {
      socket.end("HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
      return;
    }
    if (lacksPassword(request, route.url, password)) {
      socket.end(
        `HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: ${SERVER_REALM}\r\nContent-Type: application/json\r\n` +
          `Content-Length: ${Buffer.byteLength(REFUSAL)}\r\nConnection: close\r\n\r\n${REFUSAL}`,
      );
      return;
    }
    const inside = route.kind === "inside";
    const proxied = http.request({ host, port, method: request.method, path: upstreamPath(route.url, authorization), headers: upstreamHeaders(request.headers, authorization) });
    const lines = (answer, drop) => {
      let text = "";
      for (let index = 0; index < answer.rawHeaders.length; index += 2) {
        const name = answer.rawHeaders[index];
        let value = answer.rawHeaders[index + 1];
        if (drop.has(name.toLowerCase())) continue;
        if (inside && name.toLowerCase() === "location") value = prefixLocation(value, basePath);
        text += `${name}: ${value}\r\n`;
      }
      return text;
    };
    proxied.on("upgrade", (answer, upstreamSocket, upstreamHead) => {
      socket.write(`HTTP/1.1 ${answer.statusCode} ${answer.statusMessage}\r\n${lines(answer, new Set())}\r\n`);
      if (upstreamHead.length) socket.write(upstreamHead);
      if (head.length) upstreamSocket.write(head);
      upstreamSocket.on("error", () => socket.destroy());
      socket.on("error", () => upstreamSocket.destroy());
      upstreamSocket.pipe(socket);
      socket.pipe(upstreamSocket);
    });
    // OpenCode refused the upgrade: its answer goes back as it is, and the
    // connection ends with the body
    proxied.on("response", (answer) => {
      socket.write(`HTTP/1.1 ${answer.statusCode} ${answer.statusMessage}\r\n${lines(answer, HOP_BY_HOP)}Connection: close\r\n\r\n`);
      answer.pipe(socket);
    });
    proxied.on("error", () => socket.end("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"));
    socket.on("error", () => proxied.destroy());
    proxied.end();
  });

  return server;
}

// Whether OpenCode answers its server information with the password of this
// start; OpenCode 2 serves it at /api/info.
async function answers(url, authorization) {
  const response = await fetch(url, { headers: { authorization }, signal: AbortSignal.timeout(5000) }).catch(() => undefined);
  return response?.ok === true;
}

// The environment of OpenCode: the server password under the name OpenCode 2
// reads, and no second name beside it; with the pauses the front process takes
// from OPENCODE_RETRY_DELAYS, in milliseconds, the same pauses in seconds for
// the plugin of the sandbox, also where the setting was unset or blank.
export function upstreamEnvironment(env, password, retryDelays) {
  const copy = { ...env, OPENCODE_PASSWORD: password };
  delete copy.OPENCODE_SERVER_PASSWORD;
  if (retryDelays) copy.OPENCODE_RETRY_DELAYS = retryDelays.map((ms) => ms / 1000).join(",");
  return copy;
}

async function main() {
  let basePath;
  let port;
  let loginUrl;
  let digest;
  let maxBytes;
  let title;
  let alertPort;
  let listenHost;
  let alertHost;
  let listenTimeout;
  let retryDelays;
  let password;
  try {
    password = serverPassword(process.env);
    basePath = parseBasePath(process.env.OPENCODE_BASE_PATH);
    port = parsePort(process.env.OPENCODE_PORT);
    loginUrl = parseLoginUrl(process.env.LITELLM_SUBSCRIPTION_LOGIN_URL);
    digest = parseTokenDigest(process.env.OPENCODE_ALERT_TOKEN_SHA256);
    maxBytes = parseByteLimit(process.env.OPENCODE_ALERT_MAX_BYTES);
    title = parseSessionTitle(process.env.OPENCODE_ALERT_SESSION_TITLE);
    alertPort = parseAlertPort(process.env.OPENCODE_ALERT_PORT, port);
    listenHost = parseListenHost(process.env.OPENCODE_LISTEN_HOST);
    alertHost = parseListenHost(process.env.OPENCODE_ALERT_HOST, "OPENCODE_ALERT_HOST");
    listenTimeout = parseListenTimeout(process.env.OPENCODE_LISTEN_TIMEOUT);
    retryDelays = parseRetryDelays(process.env.OPENCODE_RETRY_DELAYS);
    if (alertPort && !digest) {
      throw new ConfigurationError("OPENCODE_ALERT_PORT is set without OPENCODE_ALERT_TOKEN_SHA256; the alert relay needs the digest of its token");
    }
    if (alertHost && !alertPort) {
      throw new ConfigurationError("OPENCODE_ALERT_HOST is set without OPENCODE_ALERT_PORT; it names the network of the alert port of its own");
    }
  } catch (error) {
    if (!(error instanceof ConfigurationError)) throw error;
    console.error(`opencode: configuration error: ${error.message}`);
    process.exit(1);
  }

  const [command, ...prefix] = process.argv.length > 2 ? process.argv.slice(2) : ["/usr/local/bin/opencode"];
  const listen = ["--hostname", "127.0.0.1", "--port", String(UPSTREAM_PORT)];
  const child = spawn(command, [...prefix, "serve", ...listen], { stdio: "inherit", env: upstreamEnvironment(process.env, password.password, retryDelays) });
  const authorization = basicAuthorization(password.password);
  let server;
  for (const signal of ["SIGTERM", "SIGINT", "SIGHUP"]) process.on(signal, () => child.kill(signal));
  child.on("error", (error) => {
    console.error(`opencode: ${command} cannot be started: ${error.message}`);
    process.exit(1);
  });
  child.on("exit", (code, signal) => {
    server?.close();
    process.exit(code ?? 128 + (os.constants.signals[signal] ?? 0));
  });
  const deadline = Date.now() + START_TIMEOUT;
  while (!(await answers(`http://127.0.0.1:${UPSTREAM_PORT}/api/info`, authorization))) {
    if (Date.now() > deadline) {
      console.error(`opencode: OpenCode did not answer on 127.0.0.1:${UPSTREAM_PORT} within ${START_TIMEOUT / 1000}s`);
      child.kill("SIGTERM");
      process.exit(1);
    }
    await new Promise((resolve) => setTimeout(resolve, 250));
  }
  const alerts = digest ? { digest, maxBytes, session: alertSession({ title, authorization }) } : undefined;
  // the addresses of this container in the networks of a name, resolved once;
  // a name that resolves to nothing or into no network stops the start
  const addressesOf = async (name, setting) => {
    try {
      const { resolved, addresses } = await resolveListenAddresses(name, setting, listenTimeout);
      console.log(`opencode: ${setting} ${name} resolves to ${resolved.join(", ")}`);
      return addresses;
    } catch (error) {
      if (!(error instanceof ConfigurationError)) throw error;
      console.error(`opencode: configuration error: ${error.message}`);
      child.kill("SIGTERM");
      process.exit(1);
    }
  };
  // the web interface on every address, or on the addresses of this container
  // in the networks of OPENCODE_LISTEN_HOST and the loopback address of the
  // health check; the alert port on every address, or on the addresses of
  // this container in the networks of OPENCODE_ALERT_HOST alone
  const addresses = listenHost ? [...new Set([...(await addressesOf(listenHost, "OPENCODE_LISTEN_HOST")), "127.0.0.1"])] : ["0.0.0.0"];
  const alertAddresses = alertHost ? await addressesOf(alertHost, "OPENCODE_ALERT_HOST") : ["0.0.0.0"];
  // without a configured server password, the password of this start goes on
  // every forwarded request; with one, every client presents it
  const guard = password.required ? { password: password.password } : { authorization };
  const servers = addresses.map(() => createFrontServer({ basePath, loginUrl, alerts: alertPort ? undefined : alerts, ...guard }));
  const alertServers = alertPort ? alertAddresses.map(() => createAlertServer({ alerts, loginUrl })) : [];
  server = { close: () => [...servers, ...alertServers].forEach((each) => each.close()) };
  const opened = (each, what) =>
    each.on("error", (error) => {
      console.error(`opencode: ${what} cannot be opened: ${error.message}`);
      child.kill("SIGTERM");
      process.exit(1);
    });
  servers.forEach((each, index) => opened(each, `port ${port} on ${addresses[index]}`).listen(port, addresses[index]));
  const where = listenHost ? ` on ${addresses.join(", ")}` : "";
  console.log(basePath ? `opencode: serving below ${basePath}/ on port ${port}${where}` : `opencode: serving at the root on port ${port}${where}`);
  console.log(password.required ? "opencode: clients need the server password" : "opencode: no server password is configured; the port is open to whoever reaches it");
  if (loginUrl) console.log(`opencode: the web interface links to the subscription login ${loginUrl}`);
  alertServers.forEach((each, index) => opened(each, `the alert port ${alertPort} on ${alertAddresses[index]}`).listen(alertPort, alertAddresses[index]));
  if (alertHost) console.log(`opencode: the alert port ${alertPort} answers on ${alertAddresses.join(", ")}`);
  if (alerts) await prepareAlertSession(alerts.session, alertPort ? `port ${alertPort}${ALERT_PATH}` : `${basePath}${ALERT_PATH}`, retryDelays);
}

// The alert session exists from the start. OpenCode answers its server
// information before its first session request, which loads the project and its plugins
// and took longer than the 30s of one call in the end-to-end stack; so the
// search repeats until OpenCode answers, after the pauses of
// OPENCODE_RETRY_DELAYS in milliseconds, the last one repeating. An alert in
// between waits for the same search.
export async function prepareAlertSession(session, path, delays) {
  for (let attempt = 0; ; attempt++) {
    try {
      const id = await session.id();
      console.log(`opencode: alerts on ${path} go to the session ${id} «${session.title}»`);
      return id;
    } catch (error) {
      const wait = delays[Math.min(attempt, delays.length - 1)];
      console.error(`opencode: the alert session «${session.title}» is not ready, next try in ${wait / 1000}s: ${error.message}: ${error.detail ?? ""}`);
      await new Promise((resolve) => setTimeout(resolve, wait));
    }
  }
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) main();
