"use strict";

// Request-guard stand-ins for handler tests. The handler factories require a
// guard (steps 1-5) with admit() (step 6); these let a test choose the
// decisions without the real limiters.
const {clientPeer} = require("../client-peer");

const ADMIT = Object.freeze({ok: true});

/**
 * A guard from a decision function. `admit` defaults to always admitting; a
 * test can pass its own to exercise the per-instance caps; it gets the cap's
 * name. `guard.admits` counts admit() calls.
 */
function guardOf(decide, admit = () => ADMIT) {
  const guard = async req => decide(req);
  guard.admits = 0;
  guard.admit = cap => {
    guard.admits += 1;
    return admit(cap);
  };
  return guard;
}

// Lets every request through as an unverified caller (monitor/off mode
// without a uid): only the network bucket applies, as before the guard.
const allowAll = guardOf(req => ({ok: true, mode: "off", installKey: null, authTime: null, newInstall: true,
  peer: clientPeer(req)}));

// Lets every request through as one verified install.
const allowInstall = (installKey, {newInstall = false} = {}) => guardOf(req => ({ok: true, mode: "enforce", installKey,
  authTime: 1, newInstall, peer: clientPeer(req)}));

module.exports = {allowAll, allowInstall, guardOf};
