// OpenCode plugin of the sandbox: when a model of the LiteLLM subscriptions
// fails, the session gets the link to the login page as a message, without an
// answer of the model.
//
// OpenCode 2.5.1 announces every step of the agent as `session.step.started`
// with the session and the model, `{ id, providerID }`, and a failed run as
// `session.execution.failed` with the session and the error, `{ type,
// message, status, response }`, after it retried a retryable error. A run the
// user stops ends with `session.execution.interrupted` instead. A model counts
// as a subscription model when its provider is LiteLLM and its name starts
// with LITELLM_SUBSCRIPTION_MODEL_PREFIX.
//
// The plugin posts the notice as a prompt with `resume: false`, so the web
// interface shows it in the session and it starts no new run of the agent; a
// run started by the notice would fail again and post the next notice. A
// synthetic message would start no run either, but the web interface does not
// show it.
//
//   LITELLM_SUBSCRIPTION_LOGIN_URL      login page; without it the plugin does nothing
//   LITELLM_SUBSCRIPTION_MODEL_PREFIX   start of the model names, default mysubs/
//   OPENCODE_RETRY_DELAYS               pauses in seconds before the plugin
//                                       subscribes again to an event stream that
//                                       ended or failed, separated by commas; the
//                                       last one repeats; the image sets its
//                                       default (Dockerfile.sandbox)
//
// OpenCode loads the default export of plugins/<name>/index.js in its
// configuration directory; the file exports the plugin alone.

const PROVIDER = "litellm";

// The pauses of OPENCODE_RETRY_DELAYS in milliseconds, or nothing for a value
// that is no list of seconds from 1 to 99999, which is logged. The front
// process of the image stops the start on such a value and gives OpenCode the
// pauses it takes (base-path/serve.mjs); the plugin meets one only in a command
// of OpenCode started without the front process.
function retryDelays(value) {
  const entries = String(value ?? "").split(",").map((each) => each.trim());
  if (entries.every((each) => /^\d{1,5}$/.test(each) && Number(each) >= 1)) return entries.map((each) => Number(each) * 1000);
  console.error(`subscription-login: OPENCODE_RETRY_DELAYS is ${JSON.stringify(value)}, no list of seconds from 1 to 99999; the plugin does not subscribe again to events that end`);
  return undefined;
}

function loginUrl(value) {
  try {
    const url = new URL(value ?? "");
    return url.protocol === "http:" || url.protocol === "https:" ? url.href : "";
  } catch {
    return "";
  }
}

// The text of the message, or nothing when the failure is no failure of a
// subscription model.
function notice(error, model, url, prefix) {
  if (!model || model.providerID !== PROVIDER || !String(model.id ?? "").startsWith(prefix)) return "";
  const cause = typeof error?.message === "string" && error.message ? `: ${error.message}` : "";
  return `The subscription model ${model.id} failed${cause}\n\nSign in again: ${url}`;
}

export default {
  id: "subscription-login",
  async setup(ctx) {
    const url = loginUrl(process.env.LITELLM_SUBSCRIPTION_LOGIN_URL);
    const prefix = process.env.LITELLM_SUBSCRIPTION_MODEL_PREFIX || "mysubs/";
    if (!url) return undefined;
    const delays = retryDelays(process.env.OPENCODE_RETRY_DELAYS);
    // the model of the last step per session
    const models = new Map();
    const handle = async (event) => {
      const data = event?.data ?? {};
      if (!data.sessionID) return;
      if (event.type === "session.step.started") {
        models.set(data.sessionID, data.model);
        return;
      }
      if (event.type === "session.deleted") {
        models.delete(data.sessionID);
        return;
      }
      if (event.type !== "session.execution.failed") return;
      const text = notice(data.error, models.get(data.sessionID), url, prefix);
      if (!text) return;
      try {
        await ctx.session.prompt({ sessionID: data.sessionID, text, resume: false });
      } catch (error) {
        console.error(`subscription-login: the login link could not be posted into the session ${data.sessionID}: ${error?.message ?? error}`);
      }
    };
    const controller = new AbortController();
    // a pause before the next subscription that ends at once on dispose
    const pause = (ms) =>
      new Promise((resolve) => {
        const aborted = () => {
          clearTimeout(timer);
          resolve();
        };
        const timer = setTimeout(() => {
          controller.signal.removeEventListener("abort", aborted);
          resolve();
        }, ms);
        controller.signal.addEventListener("abort", aborted, { once: true });
      });
    // an event stream that ends or fails is subscribed again, after a pause
    // that grows with every failure in a row, so no failure of a subscription
    // model goes unnoticed until the next start of OpenCode
    const listening = (async () => {
      let failures = 0;
      while (!controller.signal.aborted) {
        try {
          for await (const event of ctx.event.subscribe({ signal: controller.signal })) {
            failures = 0;
            await handle(event);
          }
          if (controller.signal.aborted) break;
          console.error(`subscription-login: the events of OpenCode ended${delays ? "; subscribing again" : ""}`);
        } catch (error) {
          if (controller.signal.aborted) break;
          console.error(`subscription-login: the events of OpenCode could not be read: ${error?.message ?? error}${delays ? "; subscribing again" : ""}`);
        }
        if (!delays) break;
        await pause(delays[Math.min(failures++, delays.length - 1)]);
      }
    })();
    return async () => {
      controller.abort();
      await listening;
    };
  },
};
