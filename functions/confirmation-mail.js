"use strict";

// The emails about an account's address, and the adapter that sends them:
// `{sendConfirmCode({to, code, expiresMinutes, signal}), sendChangeCode(...),
// sendEmailChanged({to, signal}), sendChangeUnclear({to, signal})}`. The
// transport is the one of reset-mail.js.

const {createSender, isAddress, page} = require("./reset-mail");

const NEVER_SHARE = "Never give this code to anyone.";

function codeMessage({subject, intro, ignore, code, expiresMinutes}) {
  if (!/^\d{8}$/.test(code) || !Number.isSafeInteger(expiresMinutes) || expiresMinutes < 1) {
    throw new TypeError("A code email needs an 8-digit code and its minutes");
  }
  const validity = `It works for ${expiresMinutes} ${expiresMinutes === 1 ? "minute" : "minutes"}.`;
  const last = `${ignore} ${NEVER_SHARE}`;
  // The gap is only drawn, so a copied code has no space in it.
  const shown = `<strong style="font-size:28px"><span style="margin-right:0.5em">${code.slice(0, 4)}</span>${code.slice(4)}</strong>`;
  return {subject, text: [intro, code, validity, last].join("\n\n") + "\n", html: page([intro, shown, validity, last])};
}

const confirmMessage = options => codeMessage({...options, subject: "Confirm your email for Bingeable",
  intro: "Enter this code in the Bingeable app to confirm your email:",
  ignore: "If you didn’t sign up for Bingeable, you can ignore this email."});

const changeMessage = options => codeMessage({...options, subject: "Confirm your new email for Bingeable",
  intro: "Enter this code in the Bingeable app to confirm your new email:",
  ignore: "If you didn’t ask for this, you can ignore this email."});

function changedMessage(supportAddress) {
  const lines = ["Your account now uses a different email address. This address no longer works for signing in.",
    "If you did this, there’s nothing to do.",
    ...(supportAddress ? [`If you didn’t, write to us at ${supportAddress} as soon as you can.`] : [])];
  return {subject: "Your Bingeable email was changed", text: lines.join("\n\n") + "\n", html: page(lines)};
}

// Sent instead when Firebase didn't say whether the address was changed.
function unclearMessage(supportAddress) {
  const lines = ["Someone signed in to your Bingeable account asked to change its email address. " +
    "We couldn’t tell whether the change went through.",
    "If this wasn’t you, use Forgot password in the app." +
      (supportAddress ? ` If that doesn’t work, write to us at ${supportAddress}.` : "")];
  return {subject: "A change to your Bingeable email", text: lines.join("\n\n") + "\n", html: page(lines)};
}

/**
 * The adapter over a transport, or null without a transport or a usable From
 * address. The support address is left out of the email when it isn't set.
 * `onInvalidFrom` and `onInvalidSupport` are called, without the value, when
 * one of them can't be used; with `needsSupport`, also when there is no support
 * address.
 */
function createConfirmationMailer({from, supportAddress, needsSupport = false, transport, onInvalidFrom, onInvalidSupport} = {}) {
  const send = createSender({from, transport, onInvalidFrom});
  if (!send) return null;
  // It goes into HTML as it is, so only the plainest addresses will do.
  const support = isAddress(supportAddress) && /^[\w.+@-]+$/.test(supportAddress) ? supportAddress : null;
  if (!support && (supportAddress || needsSupport)) onInvalidSupport?.();
  return {
    sendConfirmCode: async ({to, signal, ...code}) => { await send(to, confirmMessage(code), signal); },
    sendChangeCode: async ({to, signal, ...code}) => { await send(to, changeMessage(code), signal); },
    sendEmailChanged: async ({to, signal}) => { await send(to, changedMessage(support), signal); },
    sendChangeUnclear: async ({to, signal}) => { await send(to, unclearMessage(support), signal); },
  };
}

module.exports = {createConfirmationMailer};
