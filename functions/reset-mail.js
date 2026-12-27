"use strict";

// The password reset emails and the adapter that sends them. The adapter is
// `{sendResetCode({to, code, expiresMinutes, signal}), sendPasswordChanged({to, signedOut, signal})}`.
// A transport is `async ({from, to, subject, text, html}, {signal}) => void`. It
// rejects when the provider didn't accept the message, and stops trying when
// `signal` aborts. resend-transport.js is the real one.

const MAX_ADDRESS_LENGTH = 254;
// One plain address: no display name, list, quoting, whitespace, control or
// invisible characters.
const ADDRESS = /^[^\s\p{C}@<>()[\]\\,;:"]+@[^\s\p{C}@<>()[\]\\,;:"./?#]+(?:\.[^\s\p{C}@<>()[\]\\,;:"./?#]+)*\.[^\s\p{C}@<>()[\]\\,;:"./?#]{2,}$/u;

function isAddress(value) {
  return typeof value === "string" && value.length <= MAX_ADDRESS_LENGTH && value.isWellFormed() && ADDRESS.test(value);
}

const page = paragraphs => "<!DOCTYPE html><html lang=\"en\"><body>" +
  paragraphs.map(text => "<p>" + text + "</p>").join("") + "</body></html>";

function resetCodeMessage({code, expiresMinutes}) {
  if (!/^\d{8}$/.test(code) || !Number.isSafeInteger(expiresMinutes) || expiresMinutes < 1) {
    throw new TypeError("A reset email needs an 8-digit code and its minutes");
  }
  const intro = "Use this code to reset your Bingeable password:";
  const validity = `It works for ${expiresMinutes} ${expiresMinutes === 1 ? "minute" : "minutes"}. Enter it only in the ` +
    "Bingeable app, and don't share it with anyone.";
  const ignore = "If you didn't ask for this, you can ignore this email. Your password hasn't changed.";
  return {subject: "Your Bingeable code", text: [intro, code, validity, ignore].join("\n\n") + "\n",
    html: page([intro, `<strong style="font-size:28px">${code}</strong>`, validity, ignore])};
}

// `signedOut` is true only when the account's other sessions were revoked.
function passwordChangedMessage({signedOut}) {
  const lines = ["Your Bingeable password was changed.", ...(signedOut === true ? ["Your other devices were signed out."] : []),
    "If this wasn't you, open Bingeable, choose Forgot password and set a new one."];
  return {subject: "Your password was changed", text: lines.join("\n\n") + "\n", html: page(lines)};
}

/**
 * `send(to, message, signal)` over a transport, or null without a transport or
 * a usable From address. `onInvalidFrom` is called, without the value, when the
 * From address is the problem.
 */
function createSender({from, transport, onInvalidFrom}) {
  if (!isAddress(from)) {
    onInvalidFrom?.();
    return null;
  }
  if (typeof transport !== "function") return null;
  return (to, message, signal) => {
    if (!isAddress(to)) throw new TypeError("An email needs one plain recipient");
    return transport({from, to, ...message}, {signal});
  };
}

/**
 * The adapter over a transport, or null without a transport or a usable From
 * address ("not configured").
 */
function createResetMailer({from, transport, onInvalidFrom} = {}) {
  const send = createSender({from, transport, onInvalidFrom});
  if (!send) return null;
  return {
    sendResetCode: async ({to, code, expiresMinutes, signal}) => {
      await send(to, resetCodeMessage({code, expiresMinutes}), signal);
    },
    sendPasswordChanged: async ({to, signedOut, signal}) => { await send(to, passwordChangedMessage({signedOut}), signal); },
  };
}

/** For tests: keeps messages in `outbox` instead of sending them. */
function createMemoryMailer({from = "codes@example.test"} = {}) {
  const outbox = [];
  const mailer = createResetMailer({from, transport: async message => { outbox.push(message); }});
  return {...mailer, outbox};
}

module.exports = {createResetMailer, createMemoryMailer, createSender, isAddress, page};
