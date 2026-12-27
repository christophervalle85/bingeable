"use strict";

// Sets an account's address, confirmed flag or password with one direct call to
// Firebase, which has a time limit and is sent once.
// https://cloud.google.com/identity-platform/docs/reference/rest/v1/projects.accounts/update

const {withDeadline} = require("./account-request");

const API = "https://identitytoolkit.googleapis.com";
const WRITE_TIMEOUT_MS = 8_000;
// As in the Admin SDK: a token is replaced five minutes before it ends.
const TOKEN_MARGIN_MS = 5 * 60_000;
const MAX_REPLY_BYTES = 8192;
const FIELDS = new Set(["email", "emailVerified", "password"]);

// Firebase's names for a refusal, as the Admin SDK's codes.
const CODES = new Map([["EMAIL_EXISTS", "auth/email-already-exists"], ["DUPLICATE_EMAIL", "auth/email-already-exists"],
  ["INVALID_EMAIL", "auth/invalid-email"], ["USER_NOT_FOUND", "auth/user-not-found"], ["USER_DISABLED", "auth/user-disabled"],
  ["WEAK_PASSWORD", "auth/invalid-password"], ["INVALID_PASSWORD", "auth/invalid-password"],
  ["PASSWORD_DOES_NOT_MEET_REQUIREMENTS", "auth/password-does-not-meet-requirements"]]);

/** `refused` says that the account is certainly unchanged. Nothing from the reply is kept. */
const writeError = (code, refused) => Object.assign(new Error("The account was not updated"), {code, refused});

/** The code for a refusal. The reply's text starts with Firebase's name for it. */
async function refusalCode(response) {
  let text = "";
  for await (const chunk of response.body ?? []) {
    text += Buffer.from(chunk).toString("latin1");
    if (text.length > MAX_REPLY_BYTES) break;
  }
  try {
    const name = /^[A-Z_]+/.exec(JSON.parse(text).error.message)?.[0];
    return CODES.get(name) ?? "auth/internal-error";
  } catch {
    return "auth/internal-error";
  }
}

/**
 * Returns `updateAccount(uid, properties, {timeoutMs})`. `credential` returns
 * the Admin SDK's own credential. With `emulatorHost` the call goes to the Auth
 * emulator, as the SDK's do. `api` is for tests.
 *
 * It rejects with a `code` and `refused`. Without `refused` the write may have
 * been made, or may still be made by a server that already has it.
 */
function createAccountWriter({projectID, credential, emulatorHost, api = API, now = Date.now}) {
  const base = emulatorHost ? `http://${emulatorHost}/identitytoolkit.googleapis.com` : api;
  let cached = null;

  async function accessToken() {
    if (emulatorHost) return "owner";
    if (!cached || cached.until - now() <= TOKEN_MARGIN_MS) {
      const {access_token: value, expires_in: seconds} = await credential().getAccessToken();
      cached = {value, until: now() + seconds * 1000};
    }
    return cached.value;
  }

  return async function updateAccount(uid, properties, {timeoutMs = WRITE_TIMEOUT_MS} = {}) {
    if (!projectID || !uid || Object.keys(properties).some(name => !FIELDS.has(name))) throw writeError("app/invalid-argument", true);
    const limit = Math.min(timeoutMs, WRITE_TIMEOUT_MS);
    const startedAt = performance.now();
    // Getting the token changes nothing, so failing here is a refusal.
    const token = await withDeadline(accessToken(), limit).catch(() => { throw writeError("app/invalid-credential", true); });
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), Math.max(1, startedAt + limit - performance.now()));
    try {
      const response = await fetch(`${base}/v1/projects/${projectID}/accounts:update`, {
        method: "POST",
        headers: {"Authorization": "Bearer " + token, "Content-Type": "application/json", "x-goog-user-project": projectID},
        body: JSON.stringify({...properties, localId: uid}),
        redirect: "manual",
        signal: controller.signal,
      });
      if (response.ok) {
        response.body?.cancel().catch(() => {});
        return;
      }
      const refused = response.status >= 400 && response.status < 500 && response.status !== 408;
      throw writeError(refused ? await refusalCode(response).catch(() => "auth/internal-error") : "auth/internal-error", refused);
    } catch (error) {
      if (typeof error.refused === "boolean") throw error;
      throw writeError(controller.signal.aborted ? "ETIMEDOUT" : "app/network-error", false);
    } finally {
      clearTimeout(timer);
    }
  };
}

module.exports = {createAccountWriter, WRITE_TIMEOUT_MS};
