"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const {clientPeer, callerNetwork, forwardedEntries, TRUSTED_FORWARD_INDEX_FROM_END, wideNetwork} = require("../client-peer");

test("Google's appended X-Forwarded-For entry is the last one", () => {
  assert.equal(TRUSTED_FORWARD_INDEX_FROM_END, 0);
});

test("IPv4 addresses are their own network", () => {
  assert.equal(callerNetwork("203.0.113.7"), "203.0.113.7");
});

test("IPv6 addresses are limited by their /64, however they are written", () => {
  const network = "2001:db8:abcd:12::/64";
  for (const address of ["2001:db8:abcd:12:1:2:3:4", "2001:DB8:ABCD:12::9", "2001:0db8:abcd:0012::",
    "2001:db8:abcd:12:ffff:ffff:ffff:ffff"]) {
    assert.equal(callerNetwork(address), network, address);
  }
  assert.notEqual(callerNetwork("2001:db8:abcd:13::1"), network);
  assert.equal(callerNetwork("::1"), "0:0:0:0::/64");
  assert.equal(callerNetwork("fe80::1%en0"), "fe80:0:0:0::/64");
  // Only IPv6 carries a zone ID; anything else with "%" is not an address.
  assert.equal(callerNetwork("1.2.3.4%x"), null);
  assert.equal(callerNetwork("2001:db8::1%"), null);
  assert.equal(callerNetwork("64:ff9b::1.2.3.4"), "64:ff9b:0:0::/64");
});

test("IPv4-mapped IPv6 addresses count as the IPv4 address", () => {
  for (const address of ["::ffff:198.51.100.9", "::FFFF:c633:6409", "0:0:0:0:0:ffff:198.51.100.9"]) {
    assert.equal(callerNetwork(address), "198.51.100.9", address);
  }
});

test("anything that is not an IP address has no network", () => {
  for (const value of ["", "not-an-ip", "[2001:db8::1]", "203.0.113.7:443", "1.2.3", undefined, null, 7]) {
    assert.equal(callerNetwork(value), null, String(value));
  }
});

test("X-Forwarded-For splits on commas, trims, and accepts repeated headers", () => {
  assert.deepEqual(forwardedEntries("1.2.3.4, 5.6.7.8 ,9.9.9.9"), ["1.2.3.4", "5.6.7.8", "9.9.9.9"]);
  assert.deepEqual(forwardedEntries(["1.2.3.4", "5.6.7.8"]), ["1.2.3.4", "5.6.7.8"]);
  assert.deepEqual(forwardedEntries("  "), []);
  assert.deepEqual(forwardedEntries(undefined), []);
});

test("a caller can't choose their network by adding entries in front", () => {
  const req = value => ({headers: {"x-forwarded-for": value}, socket: {remoteAddress: "169.254.8.1"}});
  assert.deepEqual(clientPeer(req("198.51.100.20")), {network: "198.51.100.20", source: "forwarded", entries: 1});
  assert.deepEqual(clientPeer(req("10.0.0.1, 1.2.3.4, 198.51.100.20")),
    {network: "198.51.100.20", source: "forwarded", entries: 3});
  // A broken trusted entry never promotes an earlier, caller-supplied one.
  assert.deepEqual(clientPeer(req("1.2.3.4, ")), {network: "169.254.8.1", source: "socket", entries: 2});
  assert.deepEqual(clientPeer({headers: {}, socket: {remoteAddress: "::ffff:169.254.8.1"}}),
    {network: "169.254.8.1", source: "socket", entries: 0});
  assert.deepEqual(clientPeer({}), {network: null, source: "unknown", entries: 0});
  // Google's own entry may be a bracketed IPv6 address with a port; caller
  // entries are never unwrapped or used.
  assert.deepEqual(clientPeer(req("1.2.3.4, [2001:db8:1:2::5]:443")),
    {network: "2001:db8:1:2::/64", source: "forwarded", entries: 2});
  assert.deepEqual(clientPeer(req("[2001:db8:1:2::5]")), {network: "2001:db8:1:2::/64", source: "forwarded", entries: 1});
  assert.deepEqual(clientPeer(req("[1.2.3.4]:80, [bad")), {network: "169.254.8.1", source: "socket", entries: 2});
});

test("wideNetwork maps an IPv6 /64 to its /48 and leaves IPv4 alone", () => {
  assert.equal(wideNetwork("2001:db8:1:2::/64"), "2001:db8:1::/48");
  assert.equal(wideNetwork(callerNetwork("2001:db8:abcd:12:ffff::9")), "2001:db8:abcd::/48");
  assert.equal(wideNetwork(callerNetwork("::ffff:198.51.100.7")), null);
  for (const value of ["198.51.100.20", null, undefined, "", "unknown-peer", "2001:db8::/48", "x:y:z:w::/64"]) {
    assert.equal(wideNetwork(value), null, String(value));
  }
});
