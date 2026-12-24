"use strict";

const {wideNetwork} = require("./client-peer");
const {limited, waitFor} = require("./password-reset-store");

const MINUTE = 60_000;
// Per instance. Each endpoint is deployed as its own service, so in production
// each has its own gate. The Firestore limits stay the authority across them.
const NETWORK = [[MINUTE, 30], [60 * MINUTE, 120]];
const INSTANCE_CALLS = 300;
const MAX_NETWORKS = 2000;

/**
 * An in-memory limit that answers before Firestore or Auth is called.
 * `admit(network)` counts the call and returns null, or returns the refusal:
 * "rate_limited" for a network over its limit, "unavailable" when only the
 * instance is full. `windows` replaces the usual limits, as [length, calls
 * allowed], callers can be counted by any other key than their network, and
 * `instanceCalls` is how many calls the instance takes in a minute.
 * Holds at most `maxNetworks` networks, dropping the least recently admitted.
 */
function createResetGate({now = Date.now, maxNetworks = MAX_NETWORKS, windows = NETWORK, instanceCalls = INSTANCE_CALLS} = {}) {
  const wideWindows = windows.map(([ms, max]) => [ms, max * 3]);
  const networks = new Map();
  let instance = [];
  return {
    admit(network) {
      const at = now();
      const wide = wideNetwork(network);
      const limits = [[network ?? "unknown", windows], ...(wide ? [[wide, wideWindows]] : [])];
      const wait = Math.max(...limits.map(([key, allowed]) => waitFor(networks.get(key) ?? [], allowed, at)));
      if (wait > 0) return limited(wait);
      if (instanceCalls !== Infinity) {
        if (waitFor(instance, [[MINUTE, instanceCalls]], at) > 0) return {outcome: "unavailable"};
        instance = [...instance.filter(time => time > at - MINUTE), at];
      }
      for (const [key] of limits) {
        const events = (networks.get(key) ?? []).filter(time => time > at - 60 * MINUTE);
        networks.delete(key);
        networks.set(key, [...events, at]);
      }
      while (networks.size > maxNetworks) networks.delete(networks.keys().next().value);
      return null;
    },
    get size() { return networks.size; },
  };
}

module.exports = {createResetGate};
