"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {createConfirmationMailer} = require("../confirmation-mail");

function mailer(options = {}) {
  const sent = [];
  const problems = [];
  const built = createConfirmationMailer({from: "codes@example.test", transport: async message => { sent.push(message); },
    onInvalidFrom: () => problems.push("from"), onInvalidSupport: () => problems.push("support"), ...options});
  return {built, sent, problems};
}
const to = "someone@example.test";

test("the emails say what they're for, and a code is written without a space", async () => {
  const {built, sent} = mailer({supportAddress: "help@example.test"});
  await built.sendConfirmCode({to, code: "04821936", expiresMinutes: 10});
  await built.sendChangeCode({to, code: "04821936", expiresMinutes: 1});
  await built.sendEmailChanged({to});
  await built.sendChangeUnclear({to});
  assert.deepEqual(sent.map(({subject}) => subject), ["Confirm your email for Bingeable", "Confirm your new email for Bingeable",
    "Your Bingeable email was changed", "A change to your Bingeable email"]);
  assert.equal(sent[3].text, "Someone signed in to your Bingeable account asked to change its email address. We couldn\u2019t tell whether the " +
    "change went through.\n\nIf this wasn\u2019t you, use Forgot password in the app. If that doesn\u2019t work, write to us at help@example.test.\n");
  assert.equal(sent[0].text, "Enter this code in the Bingeable app to confirm your email:\n\n04821936\n\nIt works for 10 minutes.\n\n" +
    "If you didn\u2019t sign up for Bingeable, you can ignore this email. Never give this code to anyone.\n");
  assert.equal(sent[1].text, "Enter this code in the Bingeable app to confirm your new email:\n\n04821936\n\nIt works for 1 minute.\n\n" +
    "If you didn\u2019t ask for this, you can ignore this email. Never give this code to anyone.\n");
  assert.equal(sent[2].text, "Your account now uses a different email address. This address no longer works for signing in.\n\n" +
    "If you did this, there\u2019s nothing to do.\n\nIf you didn\u2019t, write to us at help@example.test as soon as you can.\n");
  for (const {html, from, to: recipient} of sent) {
    assert.deepEqual([from, recipient], ["codes@example.test", to]);
    assert.doesNotMatch(html, /<a |<img|http/);
  }
  assert.equal(sent[0].html.replace(/<[^>]+>/g, "").includes("04821936"), true);
});

test("the support address is left out of both notices without a usable support address", async () => {
  for (const [supportAddress, problems] of [[undefined, []], ["", []], ["not an address", ["support"]], ["<b>@example.test", ["support"]]]) {
    const h = mailer({supportAddress});
    await h.built.sendEmailChanged({to});
    assert.match(h.sent[0].text, /there\u2019s nothing to do\.\n$/);
    assert.doesNotMatch(h.sent[0].text + h.sent[0].html, /write to us/);
    await h.built.sendChangeUnclear({to});
    assert.match(h.sent[1].text, /use Forgot password in the app\.\n$/);
    assert.deepEqual(h.problems, problems);
  }
});

test("a support address that is needed is asked for once when it's missing", () => {
  assert.deepEqual(mailer({needsSupport: true}).problems, ["support"]);
  assert.deepEqual(mailer({needsSupport: true, supportAddress: "nobody"}).problems, ["support"]);
  assert.deepEqual(mailer({needsSupport: true, supportAddress: "help@example.test"}).problems, []);
});

test("without a From address or a transport there is no mailer, and a malformed code isn't sent", async () => {
  const h = mailer({from: "Bingeable <codes@example.test>"});
  assert.deepEqual([h.built, h.problems], [null, ["from"]]);
  assert.equal(mailer({transport: null}).built, null);
  const {built, sent} = mailer();
  for (const bad of [{code: "1234567"}, {code: "1234 5678"}, {expiresMinutes: 0}]) {
    await assert.rejects(built.sendConfirmCode({to, code: "12345678", expiresMinutes: 10, ...bad}), TypeError);
  }
  await assert.rejects(built.sendConfirmCode({to: "a@example.test, b@example.test", code: "12345678", expiresMinutes: 10}), TypeError);
  assert.deepEqual(sent, []);
});
