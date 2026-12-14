// Unit tests of base-path/configuration.mjs: the settings and the helpers the
// front process uses, against the page and the web manifest OpenCode 2.5.1
// serves and the default webhook payload of the Grafana documentation
// (fixtures/).
import assert from "node:assert/strict";
import fs from "node:fs";
import test from "node:test";

import crypto from "node:crypto";

import {
  DEFAULT_RETRY_DELAYS,
  UPSTREAM_PORT,
  alertText,
  basicAuthorization,
  isApiPath,
  withoutAuthToken,
  parseAlertPort,
  parseBasePath,
  parseByteLimit,
  listenAddresses,
  parseListenHost,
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

const fixture = (name) => fs.readFileSync(new URL(`./fixtures/${name}`, import.meta.url), "utf8");

test("the base path is a path, unset, empty or / is the root", () => {
  assert.equal(parseBasePath(undefined), "");
  assert.equal(parseBasePath(""), "");
  assert.equal(parseBasePath("/"), "");
  assert.equal(parseBasePath("/opencode"), "/opencode");
  assert.equal(parseBasePath("/opencode/"), "/opencode");
  assert.equal(parseBasePath("/tools/open-code_1.x~"), "/tools/open-code_1.x~");
});

test("a base path that is no path stops the start and names the variable", () => {
  for (const value of ["opencode", " /opencode", "/opencode ", "/a b", "//evil.example", "/x/../y", "/..", "/x/./y", "/a<script>", "https://host/opencode", "/%2e%2e", " "]) {
    assert.throws(() => parseBasePath(value), /OPENCODE_BASE_PATH is .*; it must be a path such as \/opencode/, JSON.stringify(value));
  }
});

test("the port of the front process is a port other than the one of OpenCode behind it", () => {
  assert.equal(parsePort(undefined), 4096);
  assert.equal(parsePort(""), 4096);
  assert.equal(parsePort("8080"), 8080);
  for (const value of ["0", "65536", "http", "80a", "-1", "1.5"]) {
    assert.throws(() => parsePort(value), /OPENCODE_PORT is .*; it must be a port number from 1 to 65535/, value);
  }
  assert.throws(() => parsePort(String(UPSTREAM_PORT)), new RegExp(`OPENCODE_PORT is ${UPSTREAM_PORT}, the port OpenCode itself listens on behind the front process`));
});

test("a configured server password is required, without one the server gets a random password of this start", () => {
  assert.deepEqual(serverPassword({ OPENCODE_SERVER_PASSWORD: "secret" }), { password: "secret", required: true });
  assert.deepEqual(serverPassword({ OPENCODE_PASSWORD: "secret" }), { password: "secret", required: true });
  assert.deepEqual(serverPassword({ OPENCODE_SERVER_PASSWORD: "", OPENCODE_PASSWORD: "" }, () => "random"), { password: "random", required: false });
  const first = serverPassword({});
  const second = serverPassword({});
  assert.equal(first.required, false);
  assert.match(first.password, /^[A-Za-z0-9_-]{43}$/);
  assert.notEqual(first.password, second.password);
  assert.throws(() => serverPassword({ OPENCODE_SERVER_PASSWORD: "a", OPENCODE_PASSWORD: "b" }), /OPENCODE_SERVER_PASSWORD and OPENCODE_PASSWORD are both set; set one of them/);
});

test("the server password is the password of the user opencode, in Basic authentication or as auth_token", () => {
  assert.equal(basicAuthorization("pw"), "Basic b3BlbmNvZGU6cHc=");
  const token = encodeURIComponent(Buffer.from("opencode:pw").toString("base64"));
  assert.equal(presentsPassword("/", "Basic b3BlbmNvZGU6cHc=", "pw"), true);
  assert.equal(presentsPassword("/", "basic   b3BlbmNvZGU6cHc=", "pw"), true);
  assert.equal(presentsPassword(`/x?a=1&auth_token=${token}#y`, undefined, "pw"), true);
  for (const [url, header] of [
    ["/", undefined], ["/", ""], ["/", basicAuthorization("other")], ["/", "Basic b3RoZXI6cHc="], ["/", "Bearer pw"], ["/", "Basic"],
    [`/?auth_token=${encodeURIComponent(Buffer.from("opencode:no").toString("base64"))}`, undefined], ["/?auth_token=", undefined],
  ]) {
    assert.equal(presentsPassword(url, header, "pw"), false, `${url} ${header}`);
  }
  // OpenCode reads auth_token first: a wrong one is not made good by a right Basic header
  assert.equal(presentsPassword(`/?auth_token=${encodeURIComponent(Buffer.from("opencode:no").toString("base64"))}`, basicAuthorization("pw"), "pw"), false);
  assert.equal(presentsPassword(`/?auth_token=${token}`, basicAuthorization("other"), "pw"), true);
});

test("the API of OpenCode lies below /api", () => {
  for (const path of ["/api", "/api/", "/api/session", "/api/session/ses_1/message"]) assert.equal(isApiPath(path), true, path);
  for (const path of ["/", "/apis", "/_assets/index.js", "/session", "/x/api/session"]) assert.equal(isApiPath(path), false, path);
  // a path a server could resolve to a place outside the API counts as none
  for (const path of ["/api/../x", "/api/./x", "/api/..", "/api/%2e%2e/x", "/api/%2E%2E/x", "/api%2f..%2fx", "/api/x%5c..", "/api\\..\\x"]) {
    assert.equal(isApiPath(path), false, path);
  }
});

test("the address keeps everything but the auth_token of the client", () => {
  assert.equal(withoutAuthToken("/api/event"), "/api/event");
  assert.equal(withoutAuthToken("/api/event?auth_token=b3BlbmNvZGU6eA%3D%3D"), "/api/event");
  assert.equal(withoutAuthToken("/api/session?search=Alerts&auth_token=x&limit=5#top"), "/api/session?search=Alerts&limit=5#top");
  assert.equal(withoutAuthToken("/api/pty/1/connect?auth%5Ftoken=x&auth_token=y&cursor=2"), "/api/pty/1/connect?cursor=2");
  assert.equal(withoutAuthToken("/x?auth_tokens=1&%E0%A4%A=2"), "/x?auth_tokens=1&%E0%A4%A=2");
});

test("a request below the base path loses the base path, the bare base path goes to its slash form", () => {
  assert.deepEqual(routeRequestUrl("/opencode/global/health?x=1", "/opencode"), { kind: "inside", url: "/global/health?x=1" });
  assert.deepEqual(routeRequestUrl("/opencode/", "/opencode"), { kind: "inside", url: "/" });
  assert.deepEqual(routeRequestUrl("/opencode", "/opencode"), { kind: "bare", url: "/opencode/" });
  assert.deepEqual(routeRequestUrl("/opencode?next=%2F", "/opencode"), { kind: "bare", url: "/opencode/?next=%2F" });
  assert.deepEqual(routeRequestUrl("/opencodex/session", "/opencode"), { kind: "outside", url: "/opencodex/session" });
  assert.deepEqual(routeRequestUrl("/session", "/opencode"), { kind: "outside", url: "/session" });
  assert.deepEqual(routeRequestUrl("/opencode/session", ""), { kind: "outside", url: "/opencode/session" });
  assert.deepEqual(routeRequestUrl("http://host/opencode/session", "/opencode"), { kind: "outside", url: "http://host/opencode/session" });
});

test("a root-absolute redirect gets the base path, any other stays", () => {
  assert.equal(prefixLocation("/session?x=1", "/opencode"), "/opencode/session?x=1");
  assert.equal(prefixLocation("/", "/opencode"), "/opencode/");
  assert.equal(prefixLocation("https://opencode.ai/auth", "/opencode"), "https://opencode.ai/auth");
  assert.equal(prefixLocation("//cdn.example.org/x", "/opencode"), "//cdn.example.org/x");
  assert.equal(prefixLocation("/\\evil.example", "/opencode"), "/\\evil.example");
  assert.equal(prefixLocation("relative", "/opencode"), "relative");
  assert.equal(prefixLocation("/session", ""), "/session");
});

test("the page loads the browser script first and names its files below the base path", () => {
  const html = rewriteHtml(fixture("index.html"), "/opencode");
  assert.match(html, /<head>\n<script src="\/opencode\/opencode-base-path.js"><\/script>\n\s*<meta charset="utf-8" \/>/);
  assert.ok(html.indexOf("opencode-base-path.js") < html.indexOf("oc-theme-preload-script"));
  assert.match(html, /<script type="module" crossorigin src="\/opencode\/_assets\/index-mjZ1NlsZ.js"><\/script>/);
  assert.match(html, /<link rel="modulepreload" crossorigin href="\/opencode\/_assets\/solid-DqNkeKnl.js">/);
  assert.match(html, /<link rel="stylesheet" crossorigin href="\/opencode\/_assets\/index-f1dDlslT.css">/);
  assert.match(html, /href="\/opencode\/icons\/prod\/favicon.ico"/);
  assert.match(html, /href="\/opencode\/site.webmanifest"/);
  assert.deepEqual([...html.matchAll(/\s(?:src|href)="\/(?!opencode\/)[^"]*"/g)].map((match) => match[0]), []);
  // the inline theme script keeps its text, so its hash in the content security policy still holds
  const theme = (text) => text.match(/<script id="oc-theme-preload-script">[\s\S]*?<\/script>/)[0];
  assert.equal(theme(html), theme(fixture("index.html")));
  assert.equal(rewriteHtml(fixture("index.html"), ""), fixture("index.html"));
});

test("a protocol-relative, foreign or relative URL of the page stays", () => {
  const html = '<head><script src="//cdn.example.org/x.js"></script><a href="https://opencode.ai/">x</a><img src=\'relative.png\'><img src=\'/a.png\'>';
  assert.equal(rewriteHtml(html, "/opencode"),
    '<head>\n<script src="/opencode/opencode-base-path.js"></script><script src="//cdn.example.org/x.js"></script><a href="https://opencode.ai/">x</a><img src=\'relative.png\'><img src=\'/opencode/a.png\'>');
});

test("the stylesheet names its fonts below the base path", () => {
  const css = "@font-face{src:url(/assets/Inter.ttf)}@font-face{src:url(\"/assets/KaTeX_Main-Regular-B22Nviop.woff2\") format(\"woff2\"),url('/assets/x.woff')}a{background:url(data:image/png;base64,AA)}b{background:url(//cdn.example.org/x.png)}";
  assert.equal(rewriteCss(css, "/opencode"),
    "@font-face{src:url(/opencode/assets/Inter.ttf)}@font-face{src:url(\"/opencode/assets/KaTeX_Main-Regular-B22Nviop.woff2\") format(\"woff2\"),url('/opencode/assets/x.woff')}a{background:url(data:image/png;base64,AA)}b{background:url(//cdn.example.org/x.png)}");
  assert.equal(rewriteCss(css, ""), css);
});

const LOGIN = "https://swarm-01/litellm/mysubs?next=/a&b=\"c\"";

test("the login address is an http or https address, unset or empty shows no link", () => {
  assert.equal(parseLoginUrl(undefined), "");
  assert.equal(parseLoginUrl(""), "");
  assert.equal(parseLoginUrl("https://litellm.example.com/mysubs"), "https://litellm.example.com/mysubs");
  assert.equal(parseLoginUrl("http://litellm:4000/mysubs/"), "http://litellm:4000/mysubs/");
  for (const value of ["litellm/mysubs", "/mysubs", "javascript:alert(1)", "ftp://host/x", "https://", "https://host/a b", " https://host/", "data:text/html,x"]) {
    assert.throws(() => parseLoginUrl(value), /LITELLM_SUBSCRIPTION_LOGIN_URL is .*; it must be an http or https address/, JSON.stringify(value));
  }
});

test("the page carries the bar with the login link before the interface, at the root and below the base path, with its address escaped", () => {
  const url = parseLoginUrl(LOGIN);
  for (const base of ["", "/opencode"]) {
    const html = rewriteHtml(fixture("index.html"), base, url);
    assert.match(html, new RegExp(`<link rel="stylesheet" href="${base}/opencode-login-link.css">\\n</head>`));
    assert.match(html, /<body\s[^>]*>\n<nav id="litellm-subscription-bar" aria-label="LiteLLM subscriptions"><a id="litellm-subscription-login" data-opencode-keep-url href="https:\/\/swarm-01\/litellm\/mysubs\?next=\/a&amp;b=%22c%22" target="_blank" rel="noopener noreferrer">Subscription login<\/a><\/nav>\n\s*<noscript>/);
    assert.ok(html.indexOf("litellm-subscription-bar") < html.indexOf('id="root"'));
    // the link is markup; the page gets no script of its own for it
    assert.equal(html.match(/<script/g).length, fixture("index.html").match(/<script/g).length + (base ? 1 : 0));
  }
  assert.equal(rewriteHtml(fixture("index.html"), "", ""), fixture("index.html"));
});

test("the alert token is given as its SHA-256 digest", () => {
  const digest = crypto.createHash("sha256").update("token of the test", "utf8").digest("hex");
  assert.equal(parseTokenDigest(undefined), "");
  assert.equal(parseTokenDigest(""), "");
  assert.equal(parseTokenDigest(digest.toUpperCase()), digest);
  assert.equal(parseTokenDigest(` ${digest}\n`), digest);
  for (const value of ["token of the test", digest.slice(1), `${digest}0`, "g".repeat(64)]) {
    assert.throws(() => parseTokenDigest(value), /OPENCODE_ALERT_TOKEN_SHA256 is .*; it must be the SHA-256 digest of the token/, value);
  }
  assert.equal(tokenMatches("Bearer token of the test", digest), false);
  assert.equal(tokenMatches("Bearer tokenofthetest", crypto.createHash("sha256").update("tokenofthetest").digest("hex")), true);
  assert.equal(tokenMatches("bearer  tokenofthetest ", crypto.createHash("sha256").update("tokenofthetest").digest("hex")), true);
  for (const header of [undefined, "", "Bearer", "Bearer wrong", "Basic dG9rZW5vZnRoZXRlc3Q=", "tokenofthetest"]) {
    assert.equal(tokenMatches(header, crypto.createHash("sha256").update("tokenofthetest").digest("hex")), false, String(header));
  }
  assert.equal(tokenMatches("Bearer tokenofthetest", ""), false);
});

test("the alert session has a title of one line, the body a limit", () => {
  assert.equal(parseSessionTitle(undefined), "Alerts");
  assert.equal(parseSessionTitle("  "), "Alerts");
  assert.equal(parseSessionTitle(" Grafana alerts "), "Grafana alerts");
  for (const value of ["two\nlines", "tab\there", "x".repeat(201)]) {
    assert.throws(() => parseSessionTitle(value), /OPENCODE_ALERT_SESSION_TITLE is .*; it must be one line of at most 200 characters/);
  }
  assert.equal(parseByteLimit(undefined), 1048576);
  assert.equal(parseByteLimit(""), 1048576);
  assert.equal(parseByteLimit("4096"), 4096);
  for (const value of ["0", "-1", "1.5", "1MB", "9007199254740993"]) {
    assert.throws(() => parseByteLimit(value), /OPENCODE_ALERT_MAX_BYTES is .*; it must be a number of bytes from 1/, value);
  }
});

test("the pauses before a new try are seconds separated by commas, 1,2,5,10,30,60 by default", () => {
  assert.deepEqual(parseRetryDelays(undefined), [1000, 2000, 5000, 10000, 30000, 60000]);
  assert.deepEqual(parseRetryDelays(" "), [1000, 2000, 5000, 10000, 30000, 60000]);
  assert.deepEqual(parseRetryDelays("3, 7"), [3000, 7000]);
  for (const value of ["0", "-1", "1.5", "1,,2", "1,x", "100000"]) {
    assert.throws(() => parseRetryDelays(value), /OPENCODE_RETRY_DELAYS is .*; it must be seconds from 1 to 99999 separated by commas/, value);
  }
});

// the image sets the same default in its environment for the commands of
// OpenCode that run without the front process, such as the plugin
test("the image sets the default pauses of the front process in its environment", () => {
  const dockerfile = fs.readFileSync(new URL("../Dockerfile.sandbox", import.meta.url), "utf8");
  const set = dockerfile.match(/^\s*OPENCODE_RETRY_DELAYS="([^"]*)"/m);
  assert.ok(set, "Dockerfile.sandbox sets no OPENCODE_RETRY_DELAYS");
  assert.equal(set[1], DEFAULT_RETRY_DELAYS);
});

test("a Grafana webhook becomes its title and message, with the login link last", () => {
  const body = fixture("grafana-webhook.json");
  const payload = JSON.parse(body);
  assert.equal(alertText(body, "application/json"), `${payload.title}\n\n${payload.message.trim()}`);
  assert.equal(alertText(body, "application/json", "https://litellm.example.com/mysubs"),
    `${payload.title}\n\n${payload.message.trim()}\n\nSign in again: https://litellm.example.com/mysubs`);
});

test("an alert without a message lists its alerts, other JSON and plain text stay as they are", () => {
  const { title, message, ...payload } = JSON.parse(fixture("grafana-webhook.json"));
  assert.equal(alertText(JSON.stringify(payload), "application/json"), [
    "[FIRING:2] My Super Webhook",
    "",
    "- firing: High memory usage: This alert was triggered for zone us-1 (https://play.grafana.org/alerting/1afz29v7z/edit)",
    "- firing: High CPU usage: This alert was triggered for zone eu-1 (https://play.grafana.org/alerting/d1rdpdv7k/edit)",
  ].join("\n"));
  assert.equal(alertText('{"metric":"litellm_deployment_failure_responses","value":3}', ""), '{\n  "metric": "litellm_deployment_failure_responses",\n  "value": 3\n}');
  assert.equal(alertText("[1,2]", "application/json"), "[\n  1,\n  2\n]");
  assert.equal(alertText("  the login of mysubs/gpt-5 failed  \n", "text/plain"), "the login of mysubs/gpt-5 failed");
  assert.equal(alertText("{not json", "application/json"), "{not json");
  assert.equal(alertText("  \n", "text/plain", "https://litellm.example.com/mysubs"), "");
});

test("the alert port is a port of its own, unset or empty keeps the alerts on the port of the web interface", () => {
  assert.equal(parseAlertPort(undefined, 4096), undefined);
  assert.equal(parseAlertPort(" ", 4096), undefined);
  assert.equal(parseAlertPort("4097", 4096), 4097);
  for (const value of ["0", "65536", "http", "80a", "-1", "1.5"]) {
    assert.throws(() => parseAlertPort(value, 4096), /OPENCODE_ALERT_PORT is .*; it must be a port number from 1 to 65535/, value);
  }
  assert.throws(() => parseAlertPort("4096", 4096), /OPENCODE_ALERT_PORT is 4096, the port of the web interface \(OPENCODE_PORT\); choose another port/);
  assert.throws(() => parseAlertPort(String(UPSTREAM_PORT), 4096), /OPENCODE_ALERT_PORT is 14096, the port of OpenCode behind the front process/);
});

test("the listen host is a host name or an address, unset or empty listens on every address", () => {
  assert.equal(parseListenHost(undefined), "");
  assert.equal(parseListenHost(" "), "");
  assert.equal(parseListenHost(" opencode-agents "), "opencode-agents");
  assert.equal(parseListenHost("10.0.0.5"), "10.0.0.5");
  for (const value of ["open code", "host/path", "http://opencode", "a;b", "x".repeat(254)]) {
    assert.throws(() => parseListenHost(value), /OPENCODE_LISTEN_HOST is .*; it must be a host name or an address of the container/, value);
  }
});

test("the listen host stands for the address of this container in its network, also where it resolves to the virtual address of a service", () => {
  // the shape of os.networkInterfaces() in a container on three networks
  const interfaces = {
    lo: [{ address: "127.0.0.1", netmask: "255.0.0.0", family: "IPv4", internal: true }, { address: "::1", netmask: "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", family: "IPv6", internal: true }],
    eth0: [{ address: "10.0.1.5", netmask: "255.255.255.0", family: "IPv4", internal: false }],
    eth1: [{ address: "172.18.0.3", netmask: "255.255.0.0", family: "IPv4", internal: false }],
    eth2: [{ address: "10.0.2.7", netmask: "255.255.255.0", family: "IPv4", internal: false }],
  };
  // Compose: the alias resolves to the address of the container itself
  assert.deepEqual(listenAddresses("opencode-agents", ["10.0.1.5"], interfaces), ["10.0.1.5"]);
  // Swarm with endpoint_mode vip: the virtual address of the service, which
  // no container holds, lies in the same network
  assert.deepEqual(listenAddresses("opencode-agents", ["10.0.1.2"], interfaces), ["10.0.1.5"]);
  // Swarm with endpoint_mode dnsrr: the addresses of every task
  assert.deepEqual(listenAddresses("opencode-agents", ["10.0.1.9", "10.0.1.5"], interfaces), ["10.0.1.5"]);
  // a loopback address stays, every container holds it
  assert.deepEqual(listenAddresses("127.0.0.2", ["127.0.0.2"], interfaces), ["127.0.0.2"]);
  // never the networks the name does not lie in
  assert.deepEqual(listenAddresses("x", ["172.18.200.1"], interfaces), ["172.18.0.3"]);
  assert.throws(() => listenAddresses("elsewhere", ["192.168.7.1"], interfaces),
    /OPENCODE_LISTEN_HOST is "elsewhere", which resolves to 192\.168\.7\.1, in no network of this container/);
  assert.throws(() => listenAddresses("none", [], interfaces), /resolves to no IPv4 address, in no network of this container/);
});

test("the web manifest names its icons and its start relative to itself", () => {
  const manifest = JSON.parse(rewriteManifest(fixture("site.webmanifest")));
  assert.equal(manifest.id, "./");
  assert.equal(manifest.start_url, "./");
  assert.equal(manifest.scope, "./");
  assert.deepEqual(manifest.icons.map((icon) => icon.src), [
    "./icons/prod/web-app-manifest-192x192.png",
    "./icons/prod/web-app-manifest-512x512.png",
    "./icons/prod/web-app-manifest-192x192.png",
    "./icons/prod/web-app-manifest-512x512.png",
  ]);
  assert.equal(manifest.name, "OpenCode");
});
