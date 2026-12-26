"use strict";

// Answers a request by its headers when its body is compressed or declared
// larger than the function accepts, before anything reads that body.
//
// By the time a handler runs, the body has been read. This module is loaded
// before the server is created, so it waits for the server's first request and
// puts one listener in front of the server's own. Node announces every request
// on the channel below just before it emits "request".

const {subscribe} = require("node:diagnostics_channel");
const {createOutcomeReporter} = require("./account-request");

// Documented by Node as experimental, which is why a request that reaches a
// handler unchecked is logged as an error.
const REQUEST_START = "http.server.request.start";
const OUTCOMES = Object.freeze({413: "too_large", 415: "encoded"});

/** The status to refuse a request with, or null. A length that isn't declared is left to the handler. */
function refusalStatus(headers, maxBodyBytes) {
  if ((headers["content-encoding"] || "identity").toLowerCase() !== "identity") return 415;
  return Number(headers["content-length"]) > maxBodyBytes ? 413 : null;
}

/**
 * Returns `early(name, maxBodyBytes, handler)`, which gives back the handler to
 * deploy. `target` is the function this process serves; for any other name
 * nothing is checked. With `deployed`, a request that wasn't checked is still
 * served, and logged once per instance.
 */
function createEarlyChecks({target, deployed, log}) {
  const checked = new WeakSet();
  let reported = false;

  function check(maxBodyBytes) {
    const reporter = createOutcomeReporter({message: "Request refused before its body was read", log});
    const servers = new WeakSet();
    subscribe(REQUEST_START, message => {
      try {
        const {server} = message;
        if (servers.has(server)) return;
        const listeners = server.listeners("request");
        server.removeAllListeners("request");
        server.on("request", (req, res) => {
          const status = refusalStatus(req.headers, maxBodyBytes);
          if (status === null) {
            checked.add(req);
            for (const listener of listeners) listener.call(server, req, res);
            return;
          }
          // The connection stays open: Node discards the unread body, and the
          // answer isn't lost to a reset.
          res.statusCode = status;
          res.end();
          reporter.count(OUTCOMES[status]);
          reporter.flush();
        });
        servers.add(server);
      } catch {
        // An error here would end the process. The handler reports the request.
      }
    });
  }

  return function early(name, maxBodyBytes, handler) {
    if (name === target) check(maxBodyBytes);
    return (req, res) => {
      if (deployed && !reported && !checked.has(req)) {
        reported = true;
        log.error("Early request checks did not run", {function: name});
      }
      return handler(req, res);
    };
  };
}

module.exports = {createEarlyChecks, refusalStatus, REQUEST_START};
