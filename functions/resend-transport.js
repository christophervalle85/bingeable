"use strict";

// Sends one email through Resend: https://resend.com/docs/api-reference/emails/send-email
// This is the transport for createResetMailer in reset-mail.js.

const {randomUUID} = require("node:crypto");
const {setTimeout: pause} = require("node:timers/promises");

const RESEND_URL = "https://api.resend.com/emails";
const ATTEMPT_TIMEOUT_MS = 8_000;
const RETRY_WAIT_MS = 1_000;
const LONGEST_SEND_MS = 2 * ATTEMPT_TIMEOUT_MS + RETRY_WAIT_MS;
const MAX_REPLY_BYTES = 8192;

// Printable ASCII only. fetch puts a header value it refuses in its error message.
const KEY = /^[\x21-\x7e]{1,256}$/;

const KEY_ERRORS = new Set(["restricted_api_key", "suspended_api_key", "invalid_permission"]);
const QUOTA_ERRORS = new Map([["daily_quota_exceeded", "mail/daily-quota"], ["monthly_quota_exceeded", "mail/monthly-quota"]]);
// The failures that may pass within a second.
const RETRIED = new Set(["mail/timeout", "mail/connection", "mail/provider-error", "mail/rate-limited"]);
// The ones after which the email certainly wasn't sent, whoever it was for.
// "mail/refused" can be about the address, or an unusual reply.
const REFUSALS = new Set(["mail/key-refused", "mail/sender-refused", "mail/daily-quota", "mail/monthly-quota", "mail/rate-limited"]);

/** The start of an error reply as an object, or {} when it can't be read. */
async function readError(response) {
  try {
    const chunks = [];
    let size = 0;
    for await (const chunk of response.body ?? []) {
      size += chunk.length;
      if (size > MAX_REPLY_BYTES) return {};
      chunks.push(chunk);
    }
    return JSON.parse(Buffer.concat(chunks).toString()) ?? {};
  } catch {
    return {};
  }
}

/** A fixed code for a reply that isn't a success. Nothing else from the reply is kept. */
async function failureCode(response) {
  const {status} = response;
  const {name, message} = await readError(response);
  if (status >= 500) return "mail/provider-error";
  // The first attempt of a retried email is still being handled, so it probably went out.
  if (status === 409 && name === "concurrent_idempotent_requests") return "mail/in-progress";
  if (status === 429) return QUOTA_ERRORS.get(name) ?? "mail/rate-limited";
  // A key in the wrong format gets 400, with the same name as a refused field.
  if (status === 401 || (status === 403 && KEY_ERRORS.has(name)) || (status === 400 && message === "API key is invalid")) {
    return "mail/key-refused";
  }
  if (status === 403 && name === "validation_error") return "mail/sender-refused";
  return "mail/refused";
}

/**
 * A transport `async ({from, to, subject, text, html}, {signal}) => void`, or
 * null without a usable key. `onInvalidKey` is then called, without the value.
 * `url` and the times are for tests.
 *
 * It rejects with a fixed `code` and never with the provider's own error, which
 * can repeat the address. `refused` says that the email certainly wasn't sent,
 * for a reason that has nothing to do with the address. A failure that may pass
 * is tried once more with the same idempotency key, so Resend doesn't send the
 * email twice if it had accepted the first attempt. Nothing is tried after
 * `signal` aborts.
 */
function createResendTransport({apiKey, onInvalidKey, url = RESEND_URL, attemptTimeoutMs = ATTEMPT_TIMEOUT_MS,
  retryWaitMs = RETRY_WAIT_MS} = {}) {
  const key = typeof apiKey === "string" ? apiKey.trim() : "";
  if (!KEY.test(key)) {
    onInvalidKey?.();
    return null;
  }

  /** Null when Resend accepted the email, or the code of what went wrong. */
  async function attempt(request, signal) {
    // Not AbortSignal.any: some Node 22 releases can lose a timeout inside it.
    const controller = new AbortController();
    const stop = () => controller.abort();
    const timer = setTimeout(stop, attemptTimeoutMs);
    signal?.addEventListener("abort", stop);
    if (signal?.aborted) stop();
    try {
      // A redirect is a failure: the message goes to this address only.
      const response = await fetch(url, {...request, redirect: "manual", signal: controller.signal});
      if (!response.ok) return await failureCode(response);
      // Accepted, whatever the body says.
      response.body?.cancel().catch(() => {});
      return null;
    } catch {
      return controller.signal.aborted ? "mail/timeout" : "mail/connection";
    } finally {
      clearTimeout(timer);
      signal?.removeEventListener("abort", stop);
    }
  }

  return async ({from, to, subject, text, html}, {signal} = {}) => {
    const request = {
      method: "POST",
      headers: {"Authorization": "Bearer " + key, "Content-Type": "application/json", "User-Agent": "password-reset/1.0",
        "Idempotency-Key": randomUUID()},
      body: JSON.stringify({from, to: [to], subject, text, html}),
    };
    let code = await attempt(request, signal);
    let refused = REFUSALS.has(code);
    if (RETRIED.has(code) && !signal?.aborted) {
      await pause(retryWaitMs, undefined, {signal}).catch(() => {});
      if (!signal?.aborted) {
        code = await attempt(request, signal);
        refused &&= REFUSALS.has(code);
      }
    }
    if (code) throw Object.assign(new Error("The email was not accepted"), {code, refused});
  };
}

module.exports = {createResendTransport, LONGEST_SEND_MS};
