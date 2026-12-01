// mwaeckerlin/mcp-github or mwaeckerlin/mcp-gitea as an MCP client sees it
// while it lists the tools, answering with what the real server answered
// (mcp-github.json, mcp-gitea.json, recorded by record.mjs): the MCP address
// is /, a call there demands the bearer token of MCP_AUTH_TOKEN where one is
// set, /healthz answers without it, every other path 404. Every request is
// logged with the Authorization header it carried, so the test reads which key
// reached the server.
import { createServer } from "node:http";
import { readFileSync } from "node:fs";

const forge = process.env.MCP_SIMULATED_FORGE;
const port = Number(process.env.MCP_SIMULATED_PORT || 4000);
const recorded = JSON.parse(readFileSync(new URL(`mcp-${forge}.json`, import.meta.url), "utf8"));
const token = process.env.MCP_AUTH_TOKEN_FILE ? readFileSync(process.env.MCP_AUTH_TOKEN_FILE, "utf8").trim() : undefined;
// the JSON-RPC message of a recorded event stream
const message = (name) => JSON.parse(recorded[name].body.split("\n").find((line) => line.startsWith("data: ")).slice(6));
const initialize = message("initialize").result;
const tools = message("tools_list").result;
// the protocol versions of the MCP SDK the real servers are built with
const SUPPORTED = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05", "2024-10-07"];

const json = (response, status, body) => {
  response.writeHead(status, { "content-type": "application/json" });
  response.end(JSON.stringify(body));
};
const event = (response, body) => {
  response.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache" });
  response.end(`event: message\ndata: ${JSON.stringify(body)}\n\n`);
};

createServer((request, response) => {
  let body = "";
  request.on("data", (chunk) => (body += chunk));
  request.on("end", () => {
    let call;
    try { call = JSON.parse(body); } catch {}
    console.log(`REQUEST ${request.method} ${request.url} rpc=${call?.method ?? "-"} authorization=${request.headers.authorization ?? "none"}`);
    const path = new URL(request.url, "http://simulated").pathname;
    if (path === "/healthz" && request.method === "GET") return json(response, recorded.healthz.status, JSON.parse(recorded.healthz.body));
    if (token !== undefined && request.headers.authorization !== `Bearer ${token}`) {
      return json(response, 401, { error: "unauthorized", message: "Valid MCP_AUTH_TOKEN required" });
    }
    if (path !== "/") return json(response, 404, JSON.parse(recorded.other_path.body));
    if (request.method === "GET") {
      // the stream for messages of the server, which stays open and silent
      response.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache, no-transform" });
      response.flushHeaders();
      return;
    }
    if (request.method === "DELETE") return response.writeHead(200).end();
    if (request.method !== "POST" || !call) return json(response, 400, { jsonrpc: "2.0", error: { code: -32700, message: "Parse error" }, id: null });
    if (call.id === undefined) return response.writeHead(202).end();
    switch (call.method) {
      case "initialize": {
        const requested = call.params?.protocolVersion;
        return event(response, { result: { ...initialize, protocolVersion: SUPPORTED.includes(requested) ? requested : SUPPORTED[0] }, jsonrpc: "2.0", id: call.id });
      }
      case "tools/list":
        return event(response, { result: tools, jsonrpc: "2.0", id: call.id });
      case "ping":
        return event(response, { result: {}, jsonrpc: "2.0", id: call.id });
      default:
        return event(response, { jsonrpc: "2.0", id: call.id, error: { code: -32601, message: "Method not found" } });
    }
  });
}).listen(port, () => console.log(`simulated mcp-${forge} on port ${port}${token ? " with MCP_AUTH_TOKEN" : ""}`));
