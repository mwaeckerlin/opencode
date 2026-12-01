// Records the answers of mwaeckerlin/mcp-github or mwaeckerlin/mcp-gitea to the
// calls an MCP client makes when it lists the tools: initialize,
// notifications/initialized, tools/list, a GET and a DELETE on the MCP address,
// another path and /healthz, without a token of the forge. mcp-github.json and
// mcp-gitea.json beside it are its output, which server.cjs answers with.
//
// Usage: node record.mjs mcp-github.json <mcp-github>/dist/server.js GITHUB
//        node --import <mcp-gitea>/node_modules/tsx/dist/loader.mjs record.mjs mcp-gitea.json <mcp-gitea>/src/server.ts GITEA
import { writeFileSync } from "node:fs";

setTimeout(() => { console.error("no answer within 30s"); process.exit(2); }, 30000);
const [out, module, forge] = process.argv.slice(2);
process.env[`MCP_${forge}_HOST`] = "127.0.0.1";
process.env[`MCP_${forge}_PORT`] = "47123";
delete process.env[`${forge}_TOKEN`];
delete process.env.MCP_AUTH_TOKEN;
if (forge === "GITEA") process.env.GITEA_URL = "http://127.0.0.1:1";
const { main } = await import(module);
await main();

const base = "http://127.0.0.1:47123/";
const headers = { "content-type": "application/json", accept: "application/json, text/event-stream" };
const record = {};
const call = async (name, url, init) => {
  try {
    const response = await fetch(url, { ...init, signal: AbortSignal.timeout(5000) });
    record[name] = { status: response.status, headers: Object.fromEntries(response.headers) };
    record[name].body = await response.text();
  } catch (error) {
    record[name] = { ...record[name], error: String(error) };
  }
  console.error(name, JSON.stringify(record[name]).slice(0, 300));
};
await call("initialize", base, { method: "POST", headers, body: JSON.stringify({ jsonrpc: "2.0", id: 0, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "opencode", version: "1.19.4" } } }) });
await call("initialize_unknown_version", base, { method: "POST", headers, body: JSON.stringify({ jsonrpc: "2.0", id: 0, method: "initialize", params: { protocolVersion: "2099-01-01", capabilities: {}, clientInfo: { name: "opencode", version: "1.19.4" } } }) });
await call("initialized", base, { method: "POST", headers, body: JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) });
await call("tools_list", base, { method: "POST", headers, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/list", params: {} }) });
await call("get", base, { method: "GET", headers: { accept: "text/event-stream" } });
await call("delete", base, { method: "DELETE", headers });
await call("other_path", base + "other", { method: "POST", headers, body: "{}" });
await call("healthz", base + "healthz", { method: "GET" });
writeFileSync(out, JSON.stringify(record, null, 2));
process.exit(0);
