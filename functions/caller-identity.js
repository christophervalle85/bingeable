"use strict";

const {createHash} = require("node:crypto");

// Caller identity for the catalog functions: an App Check token proves the
// request came from the genuine app, and a Firebase ID token (anonymous or
// signed in) gives each install its own identity. See
// docs/specs/catalog-abuse-protection.md, Layers 1 and 2.
//
// Token values are never logged, returned or passed to the error hook. Only
// one-way hashes leave this module, and only for tokens that verified.

const MODES = new Set(["enforce", "monitor", "off"]);

// Real tokens are around 1 KB. Anything far larger is rejected before it is
// hashed or handed to a verifier.
const MAX_TOKEN_LENGTH = 4096;

// Three base64url segments. ID tokens from the Auth emulator are unsigned, so
// the signature segment may be empty; the verifier decides whether that's ok.
const JWT_SHAPE = /^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*$/;

const BEARER = /^Bearer ([^\s]+)$/i;

// Firebase error codes look like "auth/id-token-expired". Anything else is
// reported as "unknown" so a message can't carry a token into a log.
const ERROR_CODE = /^[a-z-]+\/[a-z0-9-]+$/;

const hash = value => createHash("sha256").update(value).digest("hex");

// The public key URLs firebase-admin 12.7.0 itself fetches to verify tokens:
// lib/app-check/token-verifier.js JWKS_URL and lib/auth/token-verifier.js
// CLIENT_CERT_URL (used by createIdTokenVerifier).
const APP_CHECK_JWKS_URL = "https://firebaseappcheck.googleapis.com/v1/jwks";
const ID_TOKEN_CERT_URL = "https://www.googleapis.com/robot/v1/metadata/x509/securetoken@system.gserviceaccount.com";
const PROBE_INTERVAL_MS = 30_000;
const PROBE_TIMEOUT_MS = 2_000;

// firebase-admin reports a failed key fetch with the same codes as a forged
// or malformed token (invalid-argument / argument-error), or as an internal
// error. Only these, and errors that aren't Firebase errors at all, could be
// an outage; anything else (expired, revoked, wrong project) is the token.
const AMBIGUOUS_CODES = new Set(["app-check/invalid-argument", "app-check/internal-error", "auth/argument-error",
  "auth/internal-error", "unknown"]);

/**
 * The check mode in force. `CALLER_CHECK_MODE` unset or unknown means
 * "enforce". "off" is honored only inside the Functions emulator
 * (`FUNCTIONS_EMULATOR === "true"`); anywhere else it means "enforce".
 *
 * @param {unknown} raw The configured value, usually env.CALLER_CHECK_MODE.
 * @param {Record<string, string | undefined>} env
 * @returns {"enforce" | "monitor" | "off"}
 */
function resolveCallerCheckMode(raw, env) {
  // Case-insensitive, matching scripts/check-functions-env.sh.
  const mode = typeof raw === "string" ? raw.trim().toLowerCase() : "";
  if (!MODES.has(mode)) return "enforce";
  if (mode === "off" && env?.FUNCTIONS_EMULATOR !== "true") return "enforce";
  return /** @type {"enforce" | "monitor" | "off"} */ (mode);
}

/**
 * True when firebase-admin would accept unsigned ID tokens (Auth emulator host
 * set) outside the Functions emulator. Every request is rejected then.
 *
 * @param {Record<string, string | undefined>} env
 */
function authEmulatorOutsideEmulator(env) {
  return Boolean(env?.FIREBASE_AUTH_EMULATOR_HOST) && env?.FUNCTIONS_EMULATOR !== "true";
}

// A single header value as a string, or null. Node joins most repeated headers
// with ", ", which then fails the token shape check.
function headerValue(headers, name) {
  const value = headers?.[name];
  return typeof value === "string" ? value : null;
}

function tokenOrNull(value) {
  if (typeof value !== "string" || value.length === 0 || value.length > MAX_TOKEN_LENGTH) return null;
  return JWT_SHAPE.test(value) ? value : null;
}

function bearerToken(header) {
  if (header === null) return null;
  const match = BEARER.exec(header.trim());
  return match ? tokenOrNull(match[1]) : null;
}

function errorCode(error) {
  const code = error?.code ?? error?.errorInfo?.code;
  return typeof code === "string" && ERROR_CODE.test(code) ? code : "unknown";
}

/**
 * Builds the two verifiers from firebase-admin. Nothing is loaded until a
 * verifier is called, so tests and modules that only import this file don't
 * need an initialized app. `initializeApp()` must have run before the first call.
 *
 * - `verifyAppCheck(token)` wraps `getAppCheck().verifyToken(token)` (not
 *   replay-protected) and resolves to `{appId, token}`.
 * - `verifyIdToken(token)` wraps `getAuth().verifyIdToken(token)` without
 *   `checkRevoked` and resolves to the decoded token.
 *
 * @returns {{
 *   verifyAppCheck: (token: string) => Promise<{appId: string}>,
 *   verifyIdToken: (token: string) => Promise<{uid: string, auth_time?: number}>,
 * }}
 */
function defaultVerifiers() {
  return {
    verifyAppCheck: token => require("firebase-admin/app-check").getAppCheck().verifyToken(token),
    verifyIdToken: token => require("firebase-admin/auth").getAuth().verifyIdToken(token),
  };
}

/**
 * A per-instance health check for one public key URL. `healthy()` resolves to
 * whether the last fetch of `url` succeeded (an HTTP 2xx within `timeoutMs`).
 * It fetches at most once per `intervalMs`, with one fetch in flight; calls in
 * between answer from the last result, and a call made while the first fetch
 * runs waits for it. Never throws.
 *
 * @param {object} deps
 * @param {string} deps.url
 * @param {typeof fetch} [deps.fetchImpl]
 * @param {() => number} [deps.now]
 * @param {number} [deps.intervalMs]
 * @param {number} [deps.timeoutMs]
 */
function createKeyHealthProbe({url, fetchImpl = globalThis.fetch, now = Date.now, intervalMs = PROBE_INTERVAL_MS,
  timeoutMs = PROBE_TIMEOUT_MS} = {}) {
  if (typeof url !== "string" || !url.startsWith("https://")) throw new TypeError("probe url must be https");
  if (typeof fetchImpl !== "function") throw new TypeError("probe needs fetch");
  let last = null;
  let checkedAt = -Infinity;
  let inflight = null;

  function check(at) {
    checkedAt = at;
    inflight = (async () => {
      try {
        const response = await fetchImpl(url, {signal: AbortSignal.timeout(timeoutMs), redirect: "error"});
        await response.body?.cancel?.();
        last = response.ok === true;
      } catch {
        last = false;
      }
    })().finally(() => {
      inflight = null;
    });
    return inflight;
  }

  return {
    async healthy() {
      const at = now();
      if (!inflight && (at - checkedAt >= intervalMs || at < checkedAt)) check(at);
      if (last === null && inflight) await inflight;
      return last === true;
    },
  };
}

/** Probes for the two URLs firebase-admin fetches keys from. */
function defaultKeyHealth({fetchImpl = globalThis.fetch, now = Date.now} = {}) {
  return {
    appCheck: createKeyHealthProbe({url: APP_CHECK_JWKS_URL, fetchImpl, now}),
    auth: createKeyHealthProbe({url: ID_TOKEN_CERT_URL, fetchImpl, now}),
  };
}

/**
 * @typedef {object} CallerVerdict
 * @property {boolean} ok Serve the request. In "enforce" mode, true only when
 *   both tokens verified. In "monitor" mode, true even when a token failed (the
 *   caller is then limited by network only), except when the Auth emulator host
 *   is set outside the emulator. In "off" mode, always true.
 * @property {"enforce" | "monitor" | "off"} mode The resolved mode.
 * @property {string | null} installKey sha256 hex of the verified uid
 *   (domain-separated, opaque). Null unless the ID token verified, so random
 *   tokens never produce a key or a fresh limiter bucket.
 * @property {string | null} appCheckKey sha256 hex of the verified App Check
 *   token (domain-separated, opaque). Null unless the token verified and its
 *   appId matched.
 * @property {number | null} authTime The ID token's `auth_time` in seconds
 *   since the epoch (when the user first signed in for this session), or null.
 *   Used for the new-install pool.
 * @property {"app_check" | "auth" | null} reason The first check that failed,
 *   for aggregated internal counts only. The HTTP layer must send one identical
 *   401 body whatever the reason. Null when nothing failed.
 */

/**
 * Creates `verifyCaller(req)`, which reads `X-Firebase-AppCheck` and
 * `Authorization: Bearer <ID token>` from `req.headers` (Node lowercases header
 * names), verifies App Check first, checks the token's appId against `appId`,
 * then verifies the ID token. It never throws for a bad token. It throws only
 * in enforce mode when a verifier failed ambiguously and keyHealth shows the
 * public keys can't be fetched (an outage, answered 503 by the guard).
 *
 * @param {object} deps
 * @param {string} [deps.mode] Overrides env.CALLER_CHECK_MODE when given.
 * @param {string} deps.appId The iOS app's Firebase app ID (APP_CHECK_APP_ID).
 *   Empty or missing means no App Check token can pass (fails closed).
 * @param {(token: string) => Promise<{appId: string}>} deps.verifyAppCheck
 * @param {(token: string) => Promise<{uid: string, auth_time?: number}>} deps.verifyIdToken
 * @param {Record<string, string | undefined>} [deps.env] Defaults to process.env.
 *   The mode is resolved once; the Auth emulator check runs on every call.
 * @param {(event: {stage: "app_check" | "auth", code: string}) => void} [deps.onVerifierError]
 *   Called when a verifier rejects or throws, with the Firebase error code only
 *   ("unknown" for anything else), never a token or a message. The code alone
 *   can't tell a forged token from a key-fetch outage: firebase-admin reports
 *   both as invalid-argument / argument-error. keyHealth does that.
 * @param {{appCheck: {healthy: () => Promise<boolean>}, auth: {healthy: () => Promise<boolean>}}} [deps.keyHealth]
 *   Probes for the public key URLs (defaultKeyHealth()). When a verifier fails
 *   with an ambiguous code (invalid-argument, argument-error, internal-error,
 *   or a non-Firebase error) in enforce mode, the stage's probe is consulted:
 *   if the keys can't be fetched, verifyCaller throws so the guard answers 503
 *   (verifyFailed) instead of telling every genuine caller 401. A healthy
 *   probe means the token itself was bad: the normal rejection. Outside
 *   enforce mode a failure never throws (monitor serves under the network
 *   limit). Without keyHealth, every failure is a rejection.
 * @returns {(req: {headers?: Record<string, unknown>}) => Promise<CallerVerdict>}
 */
function createCallerVerifier({mode, appId, verifyAppCheck, verifyIdToken, env = process.env, onVerifierError,
  keyHealth} = {}) {
  if (typeof verifyAppCheck !== "function" || typeof verifyIdToken !== "function") {
    throw new TypeError("createCallerVerifier needs verifyAppCheck and verifyIdToken");
  }
  const resolved = resolveCallerCheckMode(mode === undefined ? env?.CALLER_CHECK_MODE : mode, env);
  const expectedAppId = typeof appId === "string" && appId.length > 0 ? appId : null;

  if (keyHealth !== undefined && (typeof keyHealth?.appCheck?.healthy !== "function" ||
      typeof keyHealth?.auth?.healthy !== "function")) {
    throw new TypeError("keyHealth needs appCheck.healthy and auth.healthy");
  }

  const report = (stage, code) => {
    if (typeof onVerifierError !== "function") return;
    try {
      onVerifierError({stage, code});
    } catch {
      // A failing log hook must not change the verdict.
    }
  };

  // Throws when a failure may be an outage of the stage's public keys.
  async function checkOutage(stage, code) {
    if (resolved !== "enforce" || !keyHealth || !AMBIGUOUS_CODES.has(code)) return;
    let healthy;
    try {
      healthy = await keyHealth[stage === "app_check" ? "appCheck" : "auth"].healthy();
    } catch {
      healthy = false;
    }
    if (!healthy) throw new Error("Token verification unavailable");
  }

  async function checkAppCheck(token) {
    if (token === null || expectedAppId === null) return null;
    try {
      const result = await verifyAppCheck(token);
      return result?.appId === expectedAppId ? hash("appcheck:" + token) : null;
    } catch (error) {
      const code = errorCode(error);
      report("app_check", code);
      await checkOutage("app_check", code);
      return null;
    }
  }

  async function checkIdToken(token) {
    if (token === null) return null;
    try {
      const decoded = await verifyIdToken(token);
      const uid = decoded?.uid;
      if (typeof uid !== "string" || uid.length === 0 || uid.length > 128) return null;
      const authTime = Number.isSafeInteger(decoded.auth_time) && decoded.auth_time > 0 ? decoded.auth_time : null;
      return {installKey: hash("install:" + uid), authTime};
    } catch (error) {
      const code = errorCode(error);
      report("auth", code);
      await checkOutage("auth", code);
      return null;
    }
  }

  /**
   * @param {{headers?: Record<string, unknown>}} req
   * @returns {Promise<CallerVerdict>}
   */
  return async function verifyCaller(req) {
    const verdict = (ok, reason, appCheckKey = null, identity = null) => ({
      ok,
      mode: resolved,
      installKey: identity?.installKey ?? null,
      appCheckKey,
      authTime: identity?.authTime ?? null,
      reason,
    });

    if (authEmulatorOutsideEmulator(env)) return verdict(false, "auth");
    if (resolved === "off") return verdict(true, null);

    const appCheckToken = tokenOrNull(headerValue(req?.headers, "x-firebase-appcheck"));
    const idToken = bearerToken(headerValue(req?.headers, "authorization"));

    const appCheckKey = await checkAppCheck(appCheckToken);
    if (appCheckKey === null && resolved === "enforce") return verdict(false, "app_check");

    // Monitor mode still checks the ID token, so a verified install keeps its
    // own limits while App Check rolls out.
    const identity = await checkIdToken(idToken);
    const reason = appCheckKey === null ? "app_check" : identity === null ? "auth" : null;
    const ok = resolved === "monitor" || reason === null;
    return verdict(ok, reason, appCheckKey, identity);
  };
}

module.exports = {
  createCallerVerifier,
  createKeyHealthProbe,
  defaultKeyHealth,
  defaultVerifiers,
  resolveCallerCheckMode,
  MAX_TOKEN_LENGTH,
  APP_CHECK_JWKS_URL,
  ID_TOKEN_CERT_URL,
};
