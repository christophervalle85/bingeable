"use strict";

const {isIP} = require("node:net");

// Cloud Functions (2nd gen) run on Cloud Run behind Google's front end. The
// socket address is the front end's, shared by every caller. The front end
// appends the address it received the request from to X-Forwarded-For. Any
// entries before it were sent by the caller and can be forged, so only the
// entry this many places from the end is trusted (0 means the last entry).
const TRUSTED_FORWARD_INDEX_FROM_END = 0;

/**
 * Splits an X-Forwarded-For value into its entries. Node joins repeated
 * headers with ", ", and an array is accepted for other request shapes.
 */
function forwardedEntries(header) {
  const value = Array.isArray(header) ? header.join(",") : header;
  if (typeof value !== "string" || !value.trim()) return [];
  return value.split(",").map(entry => entry.trim());
}

/**
 * The network a caller is limited as: an IPv4 address as is, an IPv6 address
 * as its /64 (one subscriber usually holds a whole /64, so rotating inside it
 * must not buy fresh limits), an IPv4-mapped IPv6 address as its IPv4 address.
 * Returns null for anything that is not an IP address.
 */
function callerNetwork(address) {
  if (typeof address !== "string") return null;
  const version = isIP(address);
  if (version === 4) return address;
  if (version !== 6) return null;
  // A zone ID (fe80::1%en0) names a local interface, not part of the network.
  const bare = address.split("%")[0].toLowerCase();
  const groups = ipv6Groups(bare);
  if (groups.slice(0, 5).every(g => g === 0) && groups[5] === 0xffff) {
    return [groups[6] >> 8, groups[6] & 0xff, groups[7] >> 8, groups[7] & 0xff].join(".");
  }
  return groups.slice(0, 4).map(g => g.toString(16)).join(":") + "::/64";
}

// The eight 16-bit groups of a valid IPv6 address (isIP already checked it).
function ipv6Groups(address) {
  const groupsOf = part => (part ? part.split(":").flatMap(group => {
    if (!group.includes(".")) return [parseInt(group, 16)];
    const [a, b, c, d] = group.split(".").map(Number);
    return [(a << 8) | b, (c << 8) | d];
  }) : []);
  if (!address.includes("::")) return groupsOf(address);
  const [head, tail] = address.split("::");
  const h = groupsOf(head);
  const t = groupsOf(tail);
  return [...h, ...Array(8 - h.length - t.length).fill(0), ...t];
}

// Google has written IPv6 entries as "[2001:db8::1]", sometimes with a port.
// Only the trusted entry is unwrapped; Google wrote it, not the caller.
function unbracketed(entry) {
  const match = typeof entry === "string" ? /^\[([^\]]+)\](?::\d{1,5})?$/.exec(entry) : null;
  return match ? match[1] : entry;
}

/**
 * The caller's network for admission limits, and where it came from:
 * `{network, source}` with source "forwarded" (the trusted X-Forwarded-For
 * entry), "socket" (no usable header; the front end's address) or "unknown".
 * `entries` is the header's entry count, for logging; never log the network.
 */
function clientPeer(req) {
  const entries = forwardedEntries(req?.headers?.["x-forwarded-for"]);
  const trusted = entries[entries.length - 1 - TRUSTED_FORWARD_INDEX_FROM_END];
  const forwarded = callerNetwork(unbracketed(trusted));
  if (forwarded) return {network: forwarded, source: "forwarded", entries: entries.length};
  const socket = callerNetwork(req?.socket?.remoteAddress);
  if (socket) return {network: socket, source: "socket", entries: entries.length};
  return {network: null, source: "unknown", entries: entries.length};
}

/**
 * The /48 holding an IPv6 network from callerNetwork ("2001:db8:1::/48" for
 * "2001:db8:1:2::/64"), or null for IPv4 and anything else. One site or
 * provider customer usually holds a whole /48, so it is a wider limit tier
 * for callers who rotate through /64s.
 */
function wideNetwork(network) {
  if (typeof network !== "string" || !network.endsWith("::/64")) return null;
  const groups = network.slice(0, -"::/64".length).split(":");
  if (groups.length !== 4 || !groups.every(group => /^[0-9a-f]{1,4}$/.test(group))) return null;
  return groups.slice(0, 3).join(":") + "::/48";
}

module.exports = {clientPeer, callerNetwork, forwardedEntries, wideNetwork, TRUSTED_FORWARD_INDEX_FROM_END};
