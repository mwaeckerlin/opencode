// Unit tests of base-path/patch-upstream.mjs: the router patch on the code
// OpenCode 2.5.1 carries (fixtures/router.js, cut from its bundle), and the
// build check against the page it serves (fixtures/index.html).
import assert from "node:assert/strict";
import fs from "node:fs";
import test from "node:test";

import { PatchError, countAnchor, moduleScripts, patchScript, stylesheets, verifyInterface } from "./patch-upstream.mjs";

const fixture = (name) => fs.readFileSync(new URL(`./fixtures/${name}`, import.meta.url), "utf8");
const ROUTER = fixture("router.js");
const PAGE = fixture("index.html");
const BUNDLE = "/_assets/index-mjZ1NlsZ.js";
const STYLESHEETS = stylesheets(PAGE);
const files = (html, script) => Object.fromEntries([["/", html], [BUNDLE, script], ...STYLESHEETS.map((name) => [name, ""])]);

test("the router factory takes the base path of the browser script when the application passes none", () => {
  assert.equal(countAnchor(ROUTER), 1);
  const patched = patchScript(BUNDLE, ROUTER);
  assert.ok(patched.startsWith(
    "tl=e=>t=>{let{base:n=globalThis.__opencodeBasePath}=t,r=D(()=>t.children),i=N(()=>ut(r(),n||``)),a,o=Kn(e,i,()=>a,{base:n,",
  ), patched);
  assert.equal(countAnchor(patched), 0);
});

test("the patch does not depend on the names, the keyword and the quotes the minifier chose", () => {
  const renamed = ROUTER.replaceAll("D(", "a$(").replaceAll("ut(", "Q_(").replace("{let{base:n}=t,", "{const{base:z}=p,").replaceAll("t.children", "p.children").replace("t.base||``", 'p.base||""');
  assert.equal(countAnchor(renamed), 1);
  assert.match(patchScript("x.js", renamed), /const\{base:z=globalThis\.__opencodeBasePath\}=p,r=a\$\(\(\)=>p\.children\),i=N\(\(\)=>Q_\(r\(\),z\|\|""\)\)/);
  const single = ROUTER.replace("t.base||``", "t.base||''");
  assert.match(patchScript("x.js", single), /ut\(r\(\),n\|\|''\)\)/);
});

test("a script without the router stays as it is, the code twice stops with file and text", () => {
  assert.equal(patchScript("/_assets/abap-BdImnpbu.js", "export default 1"), "export default 1");
  assert.throws(() => patchScript("/_assets/index.js", ROUTER + ROUTER),
    (error) => error instanceof PatchError && /\/_assets\/index.js carries the router factory of Solid Router 2 times instead of once; upstream changed this code/.test(error.message));
});

test("the build check passes on the interface of OpenCode", () => {
  assert.deepEqual(moduleScripts(PAGE), [BUNDLE]);
  assert.equal(STYLESHEETS.length, 17);
  assert.ok(STYLESHEETS.includes("/_assets/index-f1dDlslT.css"));
  assert.deepEqual(verifyInterface({
    ...files(PAGE, `import("./abap-BdImnpbu.js");${ROUTER}`),
    "/_assets/index-f1dDlslT.css": "@font-face{src:url(/_assets/KaTeX_AMS-Regular-BQhdFMY1.woff2)}",
  }), []);
});

test("the build check stops when upstream changed the router or the page", () => {
  const changed = ROUTER.replace("t.base||``", "t.base??``");
  assert.match(verifyInterface(files(PAGE, changed)).join("\n"),
    /the module scripts \/_assets\/index-mjZ1NlsZ.js carry the router factory of Solid Router 0 times instead of once/);
  assert.match(verifyInterface(files(PAGE.replace("<head>", ""), ROUTER)).join("\n"),
    /the page \/ has no single <head>/);
  assert.match(verifyInterface(files(PAGE.replace("<title data-sm>", '<img srcset="/x.png 1x"><title data-sm>'), ROUTER)).join("\n"),
    /the page \/ keeps root-absolute URLs below a base path: srcset="\/x.png 1x/);
  assert.deepEqual(verifyInterface(files(PAGE.replace("<title data-sm>", '<img src = "/x.png"><title data-sm>'), ROUTER)), []);
  assert.deepEqual(verifyInterface({}), ["the page / is missing"]);
  assert.match(verifyInterface({ "/": "<html><head></head></html>" }).join("\n"), /the page \/ loads no module script/);
});
