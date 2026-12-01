// The addresses on which a listener of the sandbox or the gateway answers when
// a setting names a host name of the container, such as the alias that only
// one network carries: OPENCODE_LISTEN_HOST and OPENCODE_ALERT_HOST of the
// front process, OPENCODE_GATEWAY_LISTEN_HOST of the gateway, each waiting at
// most OPENCODE_LISTEN_TIMEOUT seconds for its name. Both images
// carry this file beside a package.json that maps #listen-addresses to it.
import dns from "node:dns/promises";
import os from "node:os";

export class ListenHostError extends Error {}

// "" where the listener answers on every address of the container, otherwise
// a host name or an address of the container
export function parseListenHost(setting, value) {
  const raw = (value ?? "").trim();
  if (raw === "") return "";
  if (!/^[A-Za-z0-9._:-]+$/.test(raw) || raw.length > 253) {
    throw new ListenHostError(
      `${setting} is ${JSON.stringify(value)}; it must be a host name or an address of the container, such as opencode-agents`,
    );
  }
  return raw;
}

const ipv4 = (address) => address.split(".").reduce((value, part) => (value << 8) + Number(part), 0) >>> 0;
const isIpv4 = (address) => /^\d{1,3}(\.\d{1,3}){3}$/.test(address);

// The addresses of this container for the IPv4 addresses `resolved` that the
// name `listenHost` resolves to; `interfaces` is the table of
// os.networkInterfaces(). Docker Compose resolves a network alias to the
// address of the container itself, a Swarm service with endpoint_mode vip to
// the virtual address of the service and one with dnsrr to the addresses of
// every task. So a name stands for the network it lies in: the address of this
// container in that network. A loopback address, which every container
// holds, stays as it is.
export function listenAddresses(setting, listenHost, resolved, interfaces) {
  const own = Object.values(interfaces).flat()
    .filter((entry) => entry && !entry.internal && (entry.family === "IPv4" || entry.family === 4) && isIpv4(entry.netmask ?? ""));
  const chosen = new Set();
  for (const address of resolved.filter(isIpv4)) {
    if (address.startsWith("127.")) {
      chosen.add(address);
      continue;
    }
    for (const entry of own) {
      const mask = ipv4(entry.netmask);
      if ((ipv4(address) & mask) === (ipv4(entry.address) & mask)) chosen.add(entry.address);
    }
  }
  if (chosen.size === 0) {
    throw new ListenHostError(
      `${setting} is ${JSON.stringify(listenHost)}, which resolves to ${resolved.join(", ") || "no IPv4 address"}, in no network of this container`,
    );
  }
  return [...chosen];
}

export const TIMEOUT_SETTING = "OPENCODE_LISTEN_TIMEOUT";
export const DEFAULT_TIMEOUT = 120;

// OPENCODE_LISTEN_TIMEOUT: the seconds a start waits for the name of a
// listener to resolve, 1 to 99999, 120 where unset or empty
export function parseListenTimeout(value) {
  const raw = (value ?? "").trim();
  if (raw === "") return DEFAULT_TIMEOUT;
  if (!/^[1-9][0-9]{0,4}$/.test(raw)) {
    throw new ListenHostError(`${TIMEOUT_SETTING} is ${JSON.stringify(value)}; it must be a number of seconds from 1 to 99999, such as ${DEFAULT_TIMEOUT}`);
  }
  return Number(raw);
}

// Resolves the name and returns { resolved, addresses }. A service behind the
// name can start after this container, in a Swarm often does, so the name is
// looked up again every second for at most `timeout` seconds; then the start
// stops with a message that names the setting of the name, the setting of the
// time and the code of the resolver.
export async function resolveListenAddresses(setting, listenHost, timeout = DEFAULT_TIMEOUT) {
  const deadline = Date.now() + timeout * 1000;
  let waiting = false;
  for (;;) {
    try {
      const resolved = (await dns.lookup(listenHost, { all: true, family: 4 })).map((entry) => entry.address);
      if (resolved.length === 0) throw Object.assign(new Error("no IPv4 address"), { code: "NOIPV4" });
      return { resolved, addresses: listenAddresses(setting, listenHost, resolved, os.networkInterfaces()) };
    } catch (error) {
      if (error instanceof ListenHostError) throw error;
      if (Date.now() >= deadline) {
        throw new ListenHostError(
          `${setting} is ${JSON.stringify(listenHost)}, which names no address of this container within ${TIMEOUT_SETTING}=${timeout} seconds: ${error.code ?? error.message}`,
        );
      }
      if (!waiting) {
        console.error(`opencode: waiting for ${setting} ${listenHost} for at most ${timeout} seconds (${TIMEOUT_SETTING}): ${error.code ?? error.message}`);
        waiting = true;
      }
    }
    await new Promise((resolve) => setTimeout(resolve, 1000));
  }
}
