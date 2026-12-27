"use strict";

// The confirmation endpoints over a pretend or real Firestore, with a settable
// clock, a pretend Auth, a pretend DNS, a mailer that keeps what it's given and
// captured logs.

require("./loopback-only.cjs");
const {createConfirmationMailer} = require("../confirmation-mail");
const {createEmailConfirmation} = require("../email-confirmation");
const {SWITCH_DOC} = require("../email-confirmation-store");
const {createEndEmailChanges} = require("../end-email-changes");
const {memoryAuth, memoryFirestore, token, failure, START, PATIENT} = require("./password-reset-fixture.cjs");

const CONFIRM_KEY = "confirm-key-confirm-key-confirm-key-confirm";
const HOUR = 3_600_000;
// Nothing here gives up because of the time it took.
const PATIENT_TIMES = {checkMs: HOUR, endMs: HOUR, writeMs: HOUR, settleMs: HOUR, stepMs: HOUR};
const ANA = "ana@example.test";
const OTHER = "someone@example.test";

const people = () => [
  {uid: "ana", email: ANA, emailVerified: false},
  {uid: "ben", email: "ben@example.test", emailVerified: true},
  {uid: "guest", email: undefined, providerData: []},
  {uid: "apple", email: "apple@example.test", emailVerified: true, providerData: [{providerId: "apple.com"}]},
];

/** `memoryAuth` whose sign-outs work by the second, as Firebase's do. */
function signOutBySecond(auth, clock) {
  const {getUser, getUserByEmail, revokeRefreshTokens, verifyIdToken} = auth;
  const ended = new Map();
  const withTime = user => (ended.has(user.uid) ? {...user, tokensValidAfterTime: new Date(ended.get(user.uid)).toUTCString()} : user);
  auth.getUser = async uid => withTime(await getUser(uid));
  auth.getUserByEmail = async email => withTime(await getUserByEmail(email));
  auth.revokeRefreshTokens = async uid => {
    await revokeRefreshTokens(uid);
    auth.accounts.get(uid).revoked = false;
    ended.set(uid, Math.floor(clock.now / 1000) * 1000);
  };
  auth.verifyIdToken = async (value, checkRevoked) => {
    const decoded = await verifyIdToken(value, checkRevoked);
    if (checkRevoked && ended.has(decoded.uid) && decoded.auth_time * 1000 < ended.get(decoded.uid)) throw failure("auth/id-token-revoked");
    return decoded;
  };
}

/**
 * `db` is an in-memory Firestore unless one is given. `steps` lists what was done
 * to an account and which emails were sent, in order. Changing the clock is what
 * makes time pass; `sleep` moves it.
 */
async function harness({db = memoryFirestore(), users = people(), real = false, ...options} = {}) {
  const clock = {now: START};
  const logs = [];
  const log = Object.fromEntries(["info", "warn", "error"].map(level => [level, (message, fields) => logs.push({level, message, fields})]));
  const auth = memoryAuth(users);
  signOutBySecond(auth, clock);
  const steps = [];
  for (const name of ["revokeRefreshTokens", "generateVerifyAndChangeEmailLink", "getUserByEmail"]) {
    const run = auth[name];
    auth[name] = async (...args) => { steps.push([name, ...args.slice(0, name === "getUserByEmail" ? 1 : 2)]); return run(...args); };
  }
  // Firebase refuses an address another account has.
  const updateAccount = async (uid, properties) => {
    steps.push(["write", properties]);
    if (properties.email && [...auth.accounts.values()].some(user => user.uid !== uid && user.email === properties.email)) {
      throw failure("auth/email-already-exists");
    }
    return auth.updateUser(uid, properties);
  };
  const outbox = [];
  const domains = new Map();
  const mailer = createConfirmationMailer({from: "codes@example.test", supportAddress: "help@example.test",
    transport: async message => { steps.push(["mail", message.subject]); outbox.push(message); }});
  await db.doc(SWITCH_DOC).set({enabled: true});
  const build = extra => createEmailConfirmation({db, auth: () => auth, updateAccount, hashKey: CONFIRM_KEY, mailer,
    keyHealth: {healthy: async () => true}, isGenuineApp: async () => true, checkDomain: async email => domains.get(email.split("@")[1]) ?? "ok",
    recipients: "*", dailySends: "1000", development: false, log, now: () => clock.now, sleep: async ms => { clock.now += ms; },
    retry: real ? PATIENT : {...PATIENT, sleep: async () => {}}, sendDeadlines: {prepareMs: HOUR}, confirmDeadlines: PATIENT_TIMES, ...options, ...extra});
  const api = {...build(), endEmailChanges: createEndEmailChanges({auth: () => auth, keyHealth: {healthy: async () => true},
    isGenuineApp: async () => true, log, now: () => clock.now})};

  async function post(name, body, {uid = "ana", signedInAt = Math.floor(clock.now / 1000), provider, headers = {}, network = "198.51.100.20",
    via = api, ...rest} = {}) {
    const res = {headers: {}, set(key, value) { this.headers[key] = value; return this; },
      status(code) { this.code = code; return this; }, json(reply) { this.body = reply; return this; }};
    await via[name]({method: "POST", originalUrl: "/", body, socket: {remoteAddress: "169.254.1.1"},
      headers: {"content-type": "application/json", "x-forwarded-for": network, authorization: token(uid, provider, signedInAt), ...headers},
      ...rest}, res);
    return [res.code, res.body, res.headers];
  }
  const send = async (body, options) => (await post("sendEmailConfirmation", body, options)).slice(0, 2);
  const confirm = async (body, options) => (await post("confirmEmail", body, options)).slice(0, 2);
  const lastCode = () => /^\d{8}$/m.exec(outbox.at(-1).text)[0];
  /** Asks for a code and resolves to what confirming it needs. With `email` it's for changing to it. */
  async function start(options = {}, email) {
    const [code, body] = await send(email ? {purpose: "change", email} : {purpose: "confirm"}, options);
    if (code !== 202) throw new Error("not sent: " + JSON.stringify(body));
    return {challengeId: body.challengeId, code: lastCode(), ...(email && {email})};
  }
  const named = level => logs.filter(entry => entry.level === level).map(({fields}) => fields);
  return {db, auth, api, build, clock, logs, steps, outbox, mailer, domains, post, send, confirm, start, lastCode,
    account: auth.accounts.get("ana"), errors: () => named("error"), all: name => db.collection(name).get().then(({docs}) => docs.map(doc => doc.data()))};
}

module.exports = {harness, people, failure, CONFIRM_KEY, ANA, OTHER, PATIENT_TIMES, HOUR};
