"use strict";

// What the account endpoints share: reading a request, its ID token, answering,
// and logging without personal data.

const {MAX_TOKEN_LENGTH} = require("./caller-identity");

const MAX_BODY_BYTES = 8192;
const REPORT_INTERVAL_MS = 60_000;
// How long ago a sign-in may be to count as recent.
const RECENT_MS = 5 * 60_000;

const BEARER = /^Bearer ([\w-]+\.[\w-]+\.[\w-]*)$/i;
// Firebase's own answers about a token; anything else means it couldn't be
// checked. firebase-admin also reports a failed key fetch as argument-error,
// so that one is settled by the key probe, as in caller-identity.js.
const AMBIGUOUS_TOKEN = "auth/argument-error";
const REFUSED_TOKENS = new Set(["auth/invalid-id-token", "auth/id-token-expired",
  "auth/id-token-revoked", "auth/user-disabled", "auth/user-not-found"]);

/** A refusal with a fixed code, sent to the caller with `fields`. */
class RequestError extends Error {
  constructor(code, fields = {}) {
    super(code);
    this.code = code;
    this.fields = fields;
  }
}

const invalid = () => new RequestError("invalid_request");

// A code safe to log. Messages, and codes in any other shape, can carry an address.
function errorCode(error) {
  const code = error?.code;
  if (Number.isSafeInteger(code)) return code;
  return typeof code === "string" && (/^(?:auth|app|mail)\/[a-z-]{1,60}$/.test(code) || /^E[A-Z]{2,20}$/.test(code)) ? code : "unknown";
}

async function withDeadline(promise, ms) {
  let timer;
  const deadline = new Promise((_, reject) => {
    timer = setTimeout(() => reject(Object.assign(new Error("Timed out"), {code: "ETIMEDOUT"})), ms);
  });
  try {
    return await Promise.race([promise, deadline]);
  } finally {
    clearTimeout(timer);
  }
}

/** The body, when it's a JSON object whose fields are exactly one of `shapes`, all strings. */
function parseBody(req, shapes) {
  if (req.method !== "POST") throw new RequestError("method_not_allowed");
  const type = req.headers?.["content-type"];
  if (typeof type !== "string" || type.split(";")[0].trim().toLowerCase() !== "application/json") {
    throw new RequestError("unsupported_media_type");
  }
  if (req.rawBody?.length > MAX_BODY_BYTES || Number(req.headers["content-length"]) > MAX_BODY_BYTES ||
      req.originalUrl?.includes("?")) throw invalid();
  const body = req.body;
  if (!body || typeof body !== "object" || Array.isArray(body)) throw invalid();
  const keys = Object.keys(body);
  if (!shapes.some(shape => shape.length === keys.length && shape.every(key => Object.hasOwn(body, key))) ||
      keys.some(key => typeof body[key] !== "string" || !body[key].isWellFormed())) throw invalid();
  return body;
}

/** The ID token in the Authorization header. It still has to be verified. */
function bearerToken(req) {
  const header = req.headers?.authorization;
  const match = typeof header === "string" && header.length <= MAX_TOKEN_LENGTH ? BEARER.exec(header) : null;
  if (!match) throw new RequestError("unauthorized");
  return match[1];
}

/** What to throw when verifying a token failed: "unauthorized" if Firebase refused it, else the error itself. */
async function tokenError(error, keyHealth) {
  const refused = REFUSED_TOKENS.has(error?.code) || (error?.code === AMBIGUOUS_TOKEN && await keyHealth.healthy());
  return refused ? new RequestError("unauthorized") : error;
}

/**
 * Returns `callerOf(req, {recent})`, which resolves to `{uid, authTime}` of the
 * account that calls: the genuine app, an ID token that hasn't been revoked, and
 * a sign-in with email and password. With `recent` that sign-in must have
 * happened in the last five minutes. `isGenuineApp(req)` resolves to whether App
 * Check accepts the caller, and throws when that can't be told.
 */
function createCallerCheck({auth, keyHealth, isGenuineApp, acceptTokens, now}) {
  return async (req, {recent = false} = {}) => {
    const idToken = bearerToken(req);
    // App Check first: it needs no request to Auth.
    if (!acceptTokens || !await isGenuineApp(req)) throw new RequestError("unauthorized");
    let token;
    try {
      token = await auth().verifyIdToken(idToken, true);
    } catch (error) {
      throw await tokenError(error, keyHealth);
    }
    if (token.firebase?.sign_in_provider !== "password") throw new RequestError("not_allowed");
    if (recent && !(now() - token.auth_time * 1000 <= RECENT_MS)) throw new RequestError("sign_in_again");
    return {uid: token.uid, authTime: token.auth_time};
  };
}

/**
 * Returns `endpoint(name, shapes, act)`, a handler. `act(body, req)` resolves to
 * `[status, reply]` or throws. A RequestError becomes its code with the status
 * from `statuses`; anything else is reported to `stepFailed` and answered 503.
 */
function createEndpoints({statuses, reporter, stepFailed}) {
  return (name, shapes, act) => async (req, res) => {
    res.set("Cache-Control", "no-store");
    try {
      const [status, reply] = await act(parseBody(req, shapes), req);
      reporter.count(name + ".ok");
      return res.status(status).json(reply);
    } catch (error) {
      const known = error instanceof RequestError;
      if (!known) stepFailed(name, error);
      const {code, fields} = known ? error : {code: "unavailable", fields: {}};
      reporter.count(name + "." + code);
      if (code === "method_not_allowed") res.set("Allow", "POST");
      if (fields.retryAfter) res.set("Retry-After", String(fields.retryAfter));
      return res.status(statuses[code]).json({error: code, ...fields});
    } finally {
      reporter.flush();
    }
  };
}

/**
 * Counts by fixed outcome name and logs them at most once a minute per
 * instance. No addresses, codes, IDs or uids.
 */
function createOutcomeReporter({message, log, now = Date.now, intervalMs = REPORT_INTERVAL_MS}) {
  const counts = new Map();
  let lastAt = -Infinity;
  return {
    count: outcome => counts.set(outcome, (counts.get(outcome) ?? 0) + 1),
    flush() {
      const at = now();
      if (at - lastAt < intervalMs && at >= lastAt) return;
      lastAt = at;
      for (const [outcome, count] of counts) log.info(message, {outcome, count});
      counts.clear();
    },
  };
}

module.exports = {MAX_BODY_BYTES, RequestError, invalid, errorCode, withDeadline, parseBody, bearerToken, tokenError,
  createCallerCheck, createEndpoints, createOutcomeReporter};
