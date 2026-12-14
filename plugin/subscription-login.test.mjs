// Unit tests of plugin/subscription-login.js with a context that hands the
// plugin a fixed list of events and records what it posts. The events are the
// ones OpenCode 2.5.1 sent when LiteLLM answered 401, as measured in the
// image of sandbox-base.
import assert from "node:assert/strict";
import test from "node:test";

import * as plugin from "./subscription-login.js";

const LOGIN = "https://litellm.example.com/mysubs";

const ERROR = {
  type: "provider.auth",
  message: "litellm.AuthenticationError: token expired",
  status: 401,
  response: { body: "{\"error\":{\"message\":\"litellm.AuthenticationError: token expired\",\"type\":\"auth_error\",\"code\":\"401\"}}" },
};

const step = (sessionID, providerID, id) => ({
  id: `evt_step_${sessionID}`,
  created: 1797104561173,
  type: "session.step.started",
  location: { directory: "/workspace" },
  data: { sessionID, agent: "build", model: { id, providerID, variant: "default" }, assistantMessageID: `msg_${sessionID}`, started: 1797104561162 },
});
const failure = (sessionID, error = ERROR) => ({ id: `evt_failed_${sessionID}`, created: 1797104561176, type: "session.execution.failed", data: { sessionID, error } });
const interrupted = (sessionID) => ({ id: `evt_interrupted_${sessionID}`, type: "session.execution.interrupted", data: { sessionID } });
const deleted = (sessionID) => ({ id: `evt_deleted_${sessionID}`, type: "session.deleted", data: { sessionID } });

// Runs the plugin over the events, with the pauses the front process hands to
// OpenCode; `refuse` makes posting fail.
async function run(env, events, refuse) {
  const saved = { ...process.env };
  Object.assign(process.env, { OPENCODE_RETRY_DELAYS: "1" }, env);
  for (const [name, value] of Object.entries(env)) if (value === undefined) delete process.env[name];
  const posted = [];
  const errors = [];
  const consoleError = console.error;
  console.error = (text) => errors.push(String(text));
  let subscribed = false;
  const ctx = {
    event: {
      subscribe: ({ signal }) => {
        subscribed = true;
        assert.ok(signal instanceof AbortSignal);
        // the stream stays open after its events, as the one of OpenCode does,
        // until the plugin is disposed
        return (async function* () {
          for (const event of events) yield event;
          if (!signal.aborted) await new Promise((resolve) => signal.addEventListener("abort", resolve, { once: true }));
        })();
      },
    },
    session: {
      prompt: async (input) => {
        posted.push(input);
        if (refuse) throw new Error("Session not found: " + input.sessionID);
        return { id: "msg_1", sessionID: input.sessionID, type: "user", payload: { text: input.text }, delivery: "steer" };
      },
    },
  };
  try {
    const dispose = await plugin.default.setup(ctx);
    if (dispose) await dispose();
    return { dispose, posted, errors, subscribed };
  } finally {
    console.error = consoleError;
    process.env = saved;
  }
}

test("the file exports the plugin alone, with its id", () => {
  assert.deepEqual(Object.keys(plugin), ["default"]);
  assert.equal(plugin.default.id, "subscription-login");
  assert.equal(typeof plugin.default.setup, "function");
});

test("a failed subscription model gets the login link in its session, without a new run of the agent", async () => {
  const { posted, errors } = await run({ LITELLM_SUBSCRIPTION_LOGIN_URL: LOGIN, LITELLM_SUBSCRIPTION_MODEL_PREFIX: undefined }, [
    step("ses_a", "litellm", "mysubs/gpt-5"),
    failure("ses_a"),
  ]);
  assert.deepEqual(posted, [{
    sessionID: "ses_a",
    text: `The subscription model mysubs/gpt-5 failed: ${ERROR.message}\n\nSign in again: ${LOGIN}`,
    resume: false,
  }]);
  assert.deepEqual(errors, []);
});

test("another model, another provider, a run the user stopped and an error without its model get no link", async () => {
  const { posted } = await run({ LITELLM_SUBSCRIPTION_LOGIN_URL: LOGIN }, [
    step("ses_b", "litellm", "gpt-4o-mini"),
    failure("ses_b"),
    step("ses_c", "openai", "mysubs/gpt-5"),
    failure("ses_c"),
    step("ses_d", "litellm", "mysubs/gpt-5"),
    interrupted("ses_d"),
    failure("ses_unknown"),
    { type: "session.execution.failed", data: { error: ERROR } },
    { type: "server.connected", data: { stream: "x" } },
  ]);
  assert.deepEqual(posted, []);
});

test("the prefix of the subscription models is a setting", async () => {
  const { posted } = await run({ LITELLM_SUBSCRIPTION_LOGIN_URL: LOGIN, LITELLM_SUBSCRIPTION_MODEL_PREFIX: "chatgpt-" }, [
    step("ses_e", "litellm", "mysubs/gpt-5"),
    failure("ses_e"),
    step("ses_f", "litellm", "chatgpt-5"),
    failure("ses_f"),
  ]);
  assert.deepEqual(posted.map((input) => input.sessionID), ["ses_f"]);
});

test("the model of the last step of a session decides, and a deleted session is forgotten", async () => {
  const { posted } = await run({ LITELLM_SUBSCRIPTION_LOGIN_URL: LOGIN }, [
    step("ses_g", "litellm", "mysubs/gpt-5"),
    step("ses_g", "litellm", "gpt-4o-mini"),
    failure("ses_g"),
    step("ses_g", "litellm", "mysubs/gpt-5"),
    failure("ses_g"),
    deleted("ses_g"),
    failure("ses_g"),
  ]);
  assert.equal(posted.length, 1);
});

test("a failure without a message names the model and the link alone", async () => {
  const { posted } = await run({ LITELLM_SUBSCRIPTION_LOGIN_URL: LOGIN }, [
    step("ses_i", "litellm", "mysubs/gpt-5"),
    failure("ses_i", { type: "provider.unknown" }),
  ]);
  assert.equal(posted[0].text, `The subscription model mysubs/gpt-5 failed\n\nSign in again: ${LOGIN}`);
});

test("without a login address, or with one that is not http or https, the plugin does nothing", async () => {
  for (const value of [undefined, "", "javascript:alert(1)", "litellm/mysubs"]) {
    const { dispose, subscribed, posted } = await run({ LITELLM_SUBSCRIPTION_LOGIN_URL: value }, [step("ses_j", "litellm", "mysubs/gpt-5"), failure("ses_j")]);
    assert.equal(dispose, undefined, String(value));
    assert.equal(subscribed, false, String(value));
    assert.deepEqual(posted, [], String(value));
  }
});

test("an event stream that ends or fails is subscribed again, and the next failure still gets its link", { timeout: 10000 }, async () => {
  const saved = { ...process.env };
  process.env.LITELLM_SUBSCRIPTION_LOGIN_URL = LOGIN;
  process.env.OPENCODE_RETRY_DELAYS = "1,2";
  const errors = [];
  const posted = [];
  const consoleError = console.error;
  console.error = (text) => errors.push(String(text));
  // the first stream ends at once, the second fails, the third carries the failure
  const streams = [
    async function* () {},
    async function* () {
      throw new Error("socket hang up");
    },
    async function* (signal) {
      yield step("ses_k", "litellm", "mysubs/gpt-5");
      yield failure("ses_k");
      if (!signal.aborted) await new Promise((resolve) => signal.addEventListener("abort", resolve, { once: true }));
    },
  ];
  let subscriptions = 0;
  const ctx = {
    event: { subscribe: ({ signal }) => streams[Math.min(subscriptions++, streams.length - 1)](signal) },
    session: { prompt: async (input) => posted.push(input) },
  };
  try {
    const dispose = await plugin.default.setup(ctx);
    // the pauses before the second and third subscription are 1s and 2s; at
    // most 8s in all, in steps of 50ms
    for (let waited = 0; posted.length === 0 && waited < 8000; waited += 50) await new Promise((resolve) => setTimeout(resolve, 50));
    await dispose();
    assert.equal(subscriptions, 3);
    assert.deepEqual(posted.map((input) => input.sessionID), ["ses_k"]);
    assert.deepEqual(errors, [
      "subscription-login: the events of OpenCode ended; subscribing again",
      "subscription-login: the events of OpenCode could not be read: socket hang up; subscribing again",
    ]);
  } finally {
    console.error = consoleError;
    process.env = saved;
  }
});

// Subscribes with OPENCODE_RETRY_DELAYS set to `value`; the first stream ends
// at once, every later one stays open. Returns the subscriptions after `ms`.
async function subscriptionsAfter(value, ms) {
  const saved = { ...process.env };
  process.env.LITELLM_SUBSCRIPTION_LOGIN_URL = LOGIN;
  process.env.OPENCODE_RETRY_DELAYS = value;
  const errors = [];
  const consoleError = console.error;
  console.error = (text) => errors.push(String(text));
  let subscriptions = 0;
  const ctx = {
    event: {
      subscribe: ({ signal }) =>
        (async function* () {
          if (subscriptions++ === 0) return;
          if (!signal.aborted) await new Promise((resolve) => signal.addEventListener("abort", resolve, { once: true }));
        })(),
    },
    session: { prompt: async () => {} },
  };
  try {
    const dispose = await plugin.default.setup(ctx);
    await new Promise((resolve) => setTimeout(resolve, ms));
    await dispose();
    return { subscriptions, errors };
  } finally {
    console.error = consoleError;
    process.env = saved;
  }
}

test("the pause before a new subscription is the setting OPENCODE_RETRY_DELAYS", { timeout: 10000 }, async () => {
  // a pause of 3s: the second subscription is not there after 2s, as it
  // would be with a pause of 1s, and is there after 4s
  assert.equal((await subscriptionsAfter("3", 2000)).subscriptions, 1);
  assert.equal((await subscriptionsAfter("3", 4000)).subscriptions, 2);
});

test("a value of OPENCODE_RETRY_DELAYS that is no list of seconds is logged, and the plugin does not subscribe again", { timeout: 10000 }, async () => {
  for (const value of ["0", "1,x", ""]) {
    const { subscriptions, errors } = await subscriptionsAfter(value, 2000);
    assert.equal(subscriptions, 1, JSON.stringify(value));
    assert.deepEqual(errors, [
      `subscription-login: OPENCODE_RETRY_DELAYS is ${JSON.stringify(value)}, no list of seconds from 1 to 99999; the plugin does not subscribe again to events that end`,
      "subscription-login: the events of OpenCode ended",
    ]);
  }
});

test("a link OpenCode refuses to take is logged with the session", async () => {
  const { posted, errors } = await run({ LITELLM_SUBSCRIPTION_LOGIN_URL: LOGIN }, [step("ses_h", "litellm", "mysubs/gpt-5"), failure("ses_h")], true);
  assert.equal(posted.length, 1);
  assert.deepEqual(errors, ["subscription-login: the login link could not be posted into the session ses_h: Session not found: ses_h"]);
});
