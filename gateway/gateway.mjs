// The only container of an OpenCode stack that holds keys.
//
// OpenCode runs its tools (bash, edit, write) in the process that talks to the
// model, so the sandbox must hold no secret. It sends every model call and
// every memory call here, with whatever placeholder key it needs; this gateway
// replaces the Authorization header with the real key, read from a Docker
// secret, and forwards the request:
//
//   /v1/…         → LITELLM_URL/v1/…     with the key of LITELLM_API_KEY_FILE
//   /mcp/github/… → MCP_GITHUB_URL/…     with the key of MCP_GITHUB_AUTH_TOKEN_FILE
//   /mcp/gitea/…  → MCP_GITEA_URL/…      with the key of MCP_GITEA_AUTH_TOKEN_FILE
//   /mcp/gitlab/… → MCP_GITLAB_URL/…     with the key of MCP_GITLAB_AUTH_TOKEN_FILE
//   /mcp/<bank>/  → HINDSIGHT_URL/mcp/…  with the key of HINDSIGHT_API_KEY_FILE
//   /health       → 200 from the gateway itself
//
// A git MCP server whose address is not set answers 404 and never reaches
// Hindsight. Every other path is answered with 404, so the sandbox reaches
// nothing else through it. Responses stream through unchanged, server-sent
// events included. With OPENCODE_GATEWAY_LISTEN_HOST, the alias of the
// gateway on the network of the sandbox, the gateway answers in that network
// and on the loopback address alone, so the other networks of the gateway,
// such as the one of the services, reach no key through it.
import { createServer, request as httpRequest } from "node:http";
import { request as httpsRequest } from "node:https";
import { readFileSync } from "node:fs";
import { parseListenHost, parseListenTimeout, resolveListenAddresses } from "#listen-addresses";

// headers that describe one connection and must not be forwarded (RFC 9110 7.6.1)
const HOP_BY_HOP = new Set([
  "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
  "te", "trailer", "transfer-encoding", "upgrade", "host", "authorization"
]);

export function readSecret(name, environment = process.env) {
  const path = environment[name];
  if (!path) return undefined;
  let value;
  try {
    value = readFileSync(path, "utf8").trim();
  } catch (error) {
    throw new Error(`${name} names ${path}, which cannot be read: ${error.code}`);
  }
  if (!value) throw new Error(`${name} names ${path}, which is empty`);
  return value;
}

// An upstream address may carry user information, which the request to the
// upstream uses; a message names the setting and never repeats the value.
export function upstreamUrl(name, fallback, environment = process.env) {
  const value = (environment[name] || fallback).replace(/\/+$/, "");
  let parsed;
  try {
    parsed = new URL(value);
  } catch {
    throw new Error(`${name} is no valid address; it must be an http or https address`);
  }
  if (!/^https?:\/\/[^\s/]+/.test(value) || !parsed.hostname) throw new Error(`${name} must be an http or https address with a host`);
  return value;
}

// The address of an upstream without its user information, for the log and
// for an answer to the sandbox.
export function withoutCredentials(target) {
  const url = new URL(target);
  url.username = "";
  url.password = "";
  return url.href.replace(/\/$/, "");
}

export const GIT_MCP_SERVERS = ["github", "gitea", "gitlab"];

// The MCP server of a forge under /mcp/<forge>, which the gateway takes off
// the path; off, and answered with 404, where its address is not set.
function gitMcpRoute(forge, environment) {
  const name = `MCP_${forge.toUpperCase()}_URL`;
  const keyName = `MCP_${forge.toUpperCase()}_AUTH_TOKEN_FILE`;
  const target = environment[name] ? upstreamUrl(name, "", environment) : undefined;
  if (!target && environment[keyName]) throw new Error(`${keyName} is set, but ${name} is not`);
  return { prefix: `/mcp/${forge}`, strip: true, setting: name, target, key: target ? readSecret(keyName, environment) : undefined };
}

export function loadConfig(environment = process.env) {
  return {
    port: Number(environment.OPENCODE_GATEWAY_PORT || 8080),
    listenHost: parseListenHost("OPENCODE_GATEWAY_LISTEN_HOST", environment.OPENCODE_GATEWAY_LISTEN_HOST),
    listenTimeout: parseListenTimeout(environment.OPENCODE_LISTEN_TIMEOUT),
    routes: [
      { prefix: "/v1/", target: upstreamUrl("LITELLM_URL", "http://litellm:4000", environment), key: readSecret("LITELLM_API_KEY_FILE", environment) },
      ...GIT_MCP_SERVERS.map((forge) => gitMcpRoute(forge, environment)),
      { prefix: "/mcp/", target: upstreamUrl("HINDSIGHT_URL", "http://hindsight:8888", environment), key: readSecret("HINDSIGHT_API_KEY_FILE", environment) }
    ]
  };
}

// A stripping route takes its prefix as a whole path segment: /mcp/github,
// /mcp/github/… and /mcp/github?…, never /mcp/githubx.
function matches({ prefix, strip }, path) {
  if (!strip) return path.startsWith(prefix);
  return path === prefix || path.startsWith(prefix + "/") || path.startsWith(prefix + "?");
}

// /mcp/github itself is MCP_GITHUB_URL as it is set, /mcp/github/x is
// MCP_GITHUB_URL/x
function upstreamPath({ prefix, strip }, path) {
  return strip ? path.slice(prefix.length) : path;
}

function decodeSegment(segment) {
  try {
    return decodeURIComponent(segment);
  } catch {
    return segment;
  }
}

function forwardHeaders(incoming, target, key) {
  const headers = {};
  for (const [name, value] of Object.entries(incoming)) {
    if (!HOP_BY_HOP.has(name.toLowerCase())) headers[name] = value;
  }
  headers.host = new URL(target).host;
  if (key) headers.authorization = `Bearer ${key}`;
  return headers;
}

export function createGateway(config) {
  return createServer((request, response) => {
    const path = request.url || "/";
    if (path === "/health") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end('{"ok":true}');
      return;
    }
    // A dot segment, plain or percent-encoded, would let a request that
    // matched /mcp/ reach another path of the upstream once the URL is
    // resolved, with the key of this route; such a path is refused outright.
    const segments = path.split("?")[0].split("/").map((segment) => decodeSegment(segment));
    const route = segments.includes("..") || segments.includes(".")
      ? undefined
      : config.routes.find((candidate) => matches(candidate, path));
    if (!route) {
      response.writeHead(404, { "content-type": "application/json" });
      response.end('{"error":"not found"}');
      return;
    }
    if (!route.target) {
      response.writeHead(404, { "content-type": "application/json" });
      response.end(JSON.stringify({ error: "not found", detail: `${route.setting} is not set in the gateway` }));
      return;
    }
    let target;
    try {
      target = new URL(route.target + upstreamPath(route, path));
    } catch {
      // the error of the parser carries the whole address, credentials included
      response.writeHead(400, { "content-type": "application/json" });
      response.end('{"error":"the path makes no valid upstream address"}');
      return;
    }
    const send = target.protocol === "https:" ? httpsRequest : httpRequest;
    const upstream = send(target, {
      method: request.method,
      headers: forwardHeaders(request.headers, route.target, route.key)
    }, (answer) => {
      const headers = {};
      for (const [name, value] of Object.entries(answer.headers)) {
        if (HOP_BY_HOP.has(name.toLowerCase())) continue;
        headers[name] = value;
      }
      response.writeHead(answer.statusCode || 502, headers);
      // the head goes out at once, also for a stream whose first event is late
      response.flushHeaders();
      answer.pipe(response);
    });
    upstream.on("error", (error) => {
      if (response.destroyed) return;
      if (!response.headersSent) response.writeHead(502, { "content-type": "application/json" });
      response.end(JSON.stringify({ error: "upstream unreachable", upstream: withoutCredentials(route.target), detail: error.code || error.message }));
    });
    // a stream the sandbox leaves, such as the open GET stream of an MCP
    // server, is closed at the upstream as well
    response.on("close", () => {
      if (!response.writableFinished) upstream.destroy();
    });
    request.pipe(upstream);
  });
}

if (import.meta.url === `file://${process.argv[1]}`) {
  if (process.argv[2] === "--health") {
    const port = Number(process.env.OPENCODE_GATEWAY_PORT || 8080);
    fetch(`http://127.0.0.1:${port}/health`).then((r) => process.exit(r.ok ? 0 : 1)).catch(() => process.exit(1));
  } else {
    try {
      const config = loadConfig();
      // every address, or the addresses of this container in the networks of
      // OPENCODE_GATEWAY_LISTEN_HOST and the loopback address of the health
      // check, so another network of the container reaches no key
      const listenHost = config.listenHost && (await resolveListenAddresses("OPENCODE_GATEWAY_LISTEN_HOST", config.listenHost, config.listenTimeout));
      const addresses = listenHost ? [...new Set([...listenHost.addresses, "127.0.0.1"])] : ["0.0.0.0"];
      for (const address of addresses) {
        createGateway(config).on("error", (error) => {
          console.error(`opencode gateway: port ${config.port} on ${address} cannot be opened: ${error.message}`);
          process.exit(1);
        }).listen(config.port, address);
      }
      console.log(`opencode gateway on port ${config.port}${config.listenHost ? ` on ${addresses.join(", ")}` : ""}: ${config.routes.map((r) => r.target ? `${r.prefix} → ${withoutCredentials(r.target)}${r.key ? " with key" : ""}` : `${r.prefix} off`).join(", ")}`);
    } catch (error) {
      console.error(`opencode gateway: ${error.message}`);
      process.exit(1);
    }
  }
}
