"use strict";

// What the account endpoints (password-reset.js and account-deletion.js) share:
// reading a request, its ID token, and logging without personal data.

const {MAX_TOKEN_LENGTH} = require("./caller-identity");

const MAX_BODY_BYTES = 8192;
const REPORT_INTERVAL_MS = 60_000;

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

module.exports = {MAX_BODY_BYTES, RequestError, invalid, errorCode, withDeadline, parseBody, bearerToken, tokenError, createOutcomeReporter};
