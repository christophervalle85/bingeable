"use strict";

// Refresh failures are logged as a code from a fixed list, never as the
// error's own message: a message can hold a URL (with the API key), a response
// fragment or database details.

// Coded refresh errors. A response that is too large, too slow or never
// arrived is an upstream failure; one for another show or an unreadable one is
// invalid data. SEASON_BATCH_INVALID is a local bug and is left out of both, so
// the verification campaign aborts on it.
const INVALID_CODES = new Set(["INCOMPLETE_INVENTORY", "SEASON_BATCH_MISMATCH", "SEASON_BATCH_MALFORMED",
  "TMDB_RESPONSE_MALFORMED"]);
const TRANSPORT_CODES = new Set(["SEASON_BATCH_TOO_LARGE", "SEASON_BATCH_TIMEOUT", "TMDB_RESPONSE_TOO_LARGE",
  "TMDB_TIMEOUT", "TMDB_TRANSPORT"]);
const FIXED_CODES = new Set([...TRANSPORT_CODES, ...INVALID_CODES, "SEASON_BATCH_INVALID"]);

// The catalog job's and the source's own fixed messages.
const MESSAGE_CODES = new Map([
  ["Invalid series season numbers", "INVALID_SEASON_NUMBERS"],
  ["Missing staged season evidence", "MISSING_STAGED_EVIDENCE"],
  ["Missing staged series evidence", "MISSING_STAGED_EVIDENCE"],
  ["TMDB request budget unavailable", "BUDGET_EXHAUSTED"],
  ["Catalog worker lease lost", "LEASE_LOST"],
]);
// compactDetail appends the show's ID to this one.
const INVALID_INVENTORY = /^Invalid series inventory for \d{1,16}$/;

const REFRESH_PHASES = Object.freeze(["history", "show", "seasons", "readEvidence", "publish"]);
const MAX_REFRESH_FAILURES = 10;

// The first of these that applies: a fixed code; HTTP_<status> for an error
// the TMDB source tagged; one of the job's own messages; STORE_ERROR for any
// other error with a status or numeric code (Firestore and gRPC errors carry
// one); UNKNOWN.
function refreshErrorCode(error) {
  const code = error?.code;
  if (typeof code === "string" && FIXED_CODES.has(code)) return code;
  const status = error?.status;
  if (error?.source === "tmdb" && Number.isInteger(status) && status >= 100 && status <= 599) return "HTTP_" + status;
  const message = error?.message;
  if (typeof message === "string") {
    if (MESSAGE_CODES.has(message)) return MESSAGE_CODES.get(message);
    if (INVALID_INVENTORY.test(message)) return "INVALID_SERIES_INVENTORY";
  }
  if (error?.source !== "tmdb" && (Number.isInteger(status) || Number.isInteger(code))) return "STORE_ERROR";
  return "UNKNOWN";
}

module.exports = {refreshErrorCode, INVALID_CODES, TRANSPORT_CODES, REFRESH_PHASES, MAX_REFRESH_FAILURES};
