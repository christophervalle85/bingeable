"use strict";

// Runs one function as it runs when deployed, in its own process: index.js is
// loaded first, then the body parsers of Google's functions framework 3.5.1 are
// set up in the same order, and only then is the server created. body-parser and
// express are the ones firebase-functions brings. Started by
// early-request-checks.test.js with FUNCTION_TARGET set.
//
// Tells the parent its port and exports, and answers "events" with what happened
// since it was last asked: a body parsed, what was in it, the function called,
// a request that failed on the way, Firestore reads and log lines.

require("./loopback-only.cjs");
const Module = require("node:module");
const path = require("node:path");
const {memoryAuth, memoryFirestore} = require("./password-reset-fixture.cjs");

const INDEX = path.join(__dirname, "..", "index.js");
const target = process.env.FUNCTION_TARGET;
const db = memoryFirestore();
let events = [];
let bodies = [];
let logs = [];
const log = level => (message, fields) => logs.push({level, message, fields});
const stubs = {
  "firebase-admin/app": {initializeApp: () => ({})},
  "firebase-admin/firestore": {getFirestore: () => db},
  "firebase-admin/auth": {getAuth: () => memoryAuth([])},
  "firebase-functions/logger": {info: log("info"), warn: log("warn"), error: log("error")},
};
const load = Module._load;
Module._load = function stubbed(name, parent, isMain) {
  return parent?.filename === INDEX && Object.hasOwn(stubs, name) ? stubs[name] : load.call(this, name, parent, isMain);
};

const functions = require(INDEX);
const triggers = Object.fromEntries(Object.entries(functions).map(([name, fn]) => [name, fn.__endpoint.httpsTrigger ? "https" : "event"]));

const http = require("node:http");
const bodyParser = require("body-parser");
const express = require("express");

const app = express();
const options = {limit: "1mb", verify: (req, res, body) => { events.push("parsed"); bodies.push(body.toString()); req.rawBody = body; }};
app.use(bodyParser.json({...options, type: "application/cloudevents+json"}));
app.use(bodyParser.json(options));
app.use(bodyParser.text(options));
app.use(bodyParser.urlencoded({...options, extended: true}));
app.use(bodyParser.raw({...options, type: "*/*"}));
app.all("/*", (req, res) => {
  events.push("called");
  // An event function isn't run here, only the body it would get is returned.
  if (triggers[target] === "https") return functions[target](req, res);
  return Buffer.isBuffer(req.body) ? res.send(req.body) : res.json(req.body);
});
app.use((error, req, res, next) => {
  events.push("failed");
  req.socket.destroy();
});

const server = http.createServer(app).listen(0, "127.0.0.1", () => {
  logs = [];
  process.send({port: server.address().port, triggers,
    listening: require("node:diagnostics_channel").hasSubscribers("http.server.request.start")});
});
process.on("message", () => {
  process.send({events, bodies, reads: db.reads.splice(0), logs});
  events = [];
  bodies = [];
  logs = [];
});
process.on("disconnect", () => process.exit());
