# Bugs

Fixed defects with their causes, corrections and regression tests. [FEATURES.md](FEATURES.md) records capabilities; [TESTS.md](TESTS.md) lists their tests.

- **2026-12-01 · F7 · Credentials of an upstream address in the log and in answers.** Cause: the gateway printed every upstream address as set in its start message, returned it in the 502 answer of an unreachable upstream, and repeated a wrong value in its start error, so a user name and password in `LITELLM_URL`, `HINDSIGHT_URL` or `MCP_*_URL` reached the container log and the sandbox. Fix: `withoutCredentials()` removes the user information from every address the gateway prints or answers, and `upstreamUrl()` names the setting and the reason without the value; the request to the upstream keeps the credentials. Test: `gateway/gateway.test.mjs` › credentials in an upstream address reach the upstream alone, never the log or the client; a wrong upstream address stops the start and names the setting, never the value.
