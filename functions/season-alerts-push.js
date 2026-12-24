"use strict";

// The only file that knows how an alert reaches a phone: Firebase Cloud
// Messaging, by registration token.

const GONE = new Set(["messaging/registration-token-not-registered", "messaging/invalid-registration-token"]);
// Google said to try later.
const TEMPORARY = new Set(["messaging/server-unavailable", "messaging/message-rate-exceeded",
  "messaging/device-message-rate-exceeded"]);
// There was no connection. The SDK repeats a broken send by itself, so this and
// the codes above are about the last try only.
const NEVER_CONNECTED = /Error code: (?:ENOTFOUND|EAI_AGAIN|ECONNREFUSED)$/;
// Apple refused our key, or Google our own credentials.
const REFUSED = new Set(["messaging/third-party-auth-error", "messaging/authentication-error", "app/invalid-credential"]);
const CODE = /^(?:messaging|app)\/[a-z-]{1,60}$/;

function failureOf(error) {
  const code = typeof error?.code === "string" && CODE.test(error.code) ? error.code : "unknown";
  const failed = kind => ({ok: false, kind, code});
  if (GONE.has(code)) return failed("gone");
  // Google uses this code for any mistake in a request and names the token when that is the one.
  if (code === "messaging/invalid-argument" && /registration token/i.test(String(error.message))) return failed("gone");
  // Also the answer when our own project lacks permission, so the caller decides.
  if (code === "messaging/mismatched-credential") return failed("wrong_sender");
  if (TEMPORARY.has(code) || (code === "app/network-error" && NEVER_CONNECTED.test(error.message))) return failed("temporary");
  return failed(REFUSED.has(code) ? "refused" : "unknown");
}

/**
 * `send(alert)` hands one alert to Google and never rejects. It resolves to
 * `{ok: true}` or `{ok: false, kind, code}`, where `kind` is "gone" (the phone
 * can't be reached any more), "wrong_sender", "temporary", "refused" or
 * "unknown" (it may have arrived), and `code` is safe to log. `messaging` is a
 * function returning the Admin Messaging instance.
 *
 * An alert is `{registration, to, id, thread, title, body, data, expiresAt}`. The
 * same `id` replaces an alert that is still on the phone, and the same `thread`
 * puts it in one pile with those.
 */
function createAlertSender({messaging}) {
  return {
    async send({registration, to, id, thread, title, body, data, expiresAt}) {
      try {
        // One at a time: in this SDK version a dropped connection during
        // sendEach is thrown where nobody can catch it, which ends the process.
        await messaging().send({token: registration, notification: {title, body}, data: {...data, to}, apns: {
          headers: {"apns-push-type": "alert", "apns-priority": "10", "apns-collapse-id": id,
            "apns-expiration": String(Math.floor(expiresAt / 1000))},
          payload: {aps: {sound: "default", "thread-id": thread}},
        }});
        return {ok: true};
      } catch (error) {
        return failureOf(error);
      }
    },
  };
}

module.exports = {createAlertSender};
