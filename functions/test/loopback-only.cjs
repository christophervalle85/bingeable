"use strict";

// Requiring this file stops the test process from connecting to anything but
// this machine, so a test can't reach a real service by mistake. fetch, https
// and gRPC all connect through net.Socket. The code under test may take the
// refusal for an ordinary network error, so the process also exits with an
// error unless the test empties `refused`.

const net = require("node:net");

const LOOPBACK = new Set(["localhost", "127.0.0.1", "::1"]);
// Google's client library looks for its cloud here and carries on without it.
// That is refused too, but it isn't a mistake in a test.
const METADATA = new Set(["169.254.169.254", "metadata.google.internal."]);
const refused = [];
const connect = net.Socket.prototype.connect;

net.Socket.prototype.connect = function guarded(...args) {
  // net.connect passes its arguments on already normalized, as [options, callback].
  const [first, second] = Array.isArray(args[0]) ? args[0] : args;
  const options = first !== null && typeof first === "object" ? first
    : typeof first === "string" && !/^\d+$/.test(first) ? {path: first} : {port: first, host: second};
  const host = typeof options.host === "string" ? options.host : "localhost";
  if (LOOPBACK.has(host)) return connect.apply(this, args);
  if (!METADATA.has(host)) refused.push(host);
  process.nextTick(() => this.destroy(Object.assign(new Error("Tests may only connect to this machine"), {code: "ECONNREFUSED"})));
  return this;
};

process.on("exit", () => {
  if (refused.length === 0) return;
  console.error("A test tried to connect to " + [...new Set(refused)].join(", "));
  process.exitCode = 1;
});

module.exports = {refused};
