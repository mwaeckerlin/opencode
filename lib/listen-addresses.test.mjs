// The addresses a listener of the sandbox or the gateway opens for a host
// name of the container, on the table of the networks of a Swarm task as
// tests/run-swarm.sh measured it on 2026-11-03: the alias of a service with
// endpoint_mode vip resolved to 10.0.1.2, the task held 10.0.1.3/24 in the
// overlay network and 172.18.0.4/16 in docker_gwbridge.
import assert from "node:assert/strict";
import test from "node:test";

import { ListenHostError, listenAddresses, parseListenHost, parseListenTimeout, resolveListenAddresses } from "#listen-addresses";

const task = {
  lo: [{ address: "127.0.0.1", netmask: "255.0.0.0", family: "IPv4", internal: true }],
  eth0: [{ address: "10.0.1.3", netmask: "255.255.255.0", family: "IPv4", internal: false }],
  eth1: [{ address: "172.18.0.4", netmask: "255.255.0.0", family: "IPv4", internal: false }],
};

test("a name stands for the address of the container in its network, for every setting that names one", () => {
  for (const setting of ["OPENCODE_LISTEN_HOST", "OPENCODE_ALERT_HOST", "OPENCODE_GATEWAY_LISTEN_HOST"]) {
    // the virtual address of a service, measured
    assert.deepEqual(listenAddresses(setting, "opencode-agents", ["10.0.1.2"], task), ["10.0.1.3"]);
    // the address of the task itself, as dnsrr and Docker Compose resolve it
    assert.deepEqual(listenAddresses(setting, "opencode-agents", ["10.0.1.3"], task), ["10.0.1.3"]);
    assert.throws(() => listenAddresses(setting, "elsewhere", ["192.168.7.1"], task),
      (error) => error instanceof ListenHostError && error.message === `${setting} is "elsewhere", which resolves to 192.168.7.1, in no network of this container`);
    assert.equal(parseListenHost(setting, " opencode-agents "), "opencode-agents");
    assert.equal(parseListenHost(setting, undefined), "");
    assert.throws(() => parseListenHost(setting, "a;b"),
      (error) => error instanceof ListenHostError && error.message.startsWith(`${setting} is "a;b"; it must be a host name or an address of the container`));
  }
});

test("a name is resolved once, a loopback address stays and a name without an address stops the start", async () => {
  assert.deepEqual((await resolveListenAddresses("OPENCODE_ALERT_HOST", "127.0.0.2")).addresses, ["127.0.0.2"]);
  const started = Date.now();
  await assert.rejects(resolveListenAddresses("OPENCODE_ALERT_HOST", "no-such-host.invalid", 2),
    /OPENCODE_ALERT_HOST is "no-such-host.invalid", which names no address of this container within OPENCODE_LISTEN_TIMEOUT=2 seconds/);
  // the name was asked again until the limit, and not much longer
  const waited = Date.now() - started;
  assert.ok(waited >= 2000 && waited < 5000, `waited ${waited}ms`);
});

test("the time a start waits for a name is a number of seconds, 120 by default", () => {
  assert.equal(parseListenTimeout(undefined), 120);
  assert.equal(parseListenTimeout(""), 120);
  assert.equal(parseListenTimeout(" 7 "), 7);
  for (const value of ["0", "-1", "1.5", "2m", "100000"]) {
    assert.throws(() => parseListenTimeout(value),
      (error) => error instanceof ListenHostError && error.message.startsWith(`OPENCODE_LISTEN_TIMEOUT is ${JSON.stringify(value)}; it must be a number of seconds from 1 to 99999`), value);
  }
});
