"use strict";

require("./loopback-only.cjs");
const {Timestamp} = require("firebase-admin/firestore");
const {createMemoryMailer} = require("../reset-mail");
const {createPasswordReset} = require("../password-reset");
const {SWITCH_DOC, JOBS} = require("../password-reset-store");

const HASH_KEY = "test-hash-key-test-hash-key-test-hash-key";
const START = Date.UTC(2026, 0, 1);

// Only what password-reset-store.js and account-deletion.js use. Transactions overlap: each read lets
// the others run, and a commit is refused with ABORTED (10) when anything it
// read has changed since, so calls made together always collide. `db.hooks`
// holds functions for the next transactions, called with "before" and "after"
// the commit; they may throw. `db.reads` lists the paths read. Dates are read
// back as Timestamps, as from Firestore.
function memoryFirestore() {
  const docs = new Map();
  const snapshot = ref => {
    const data = docs.get(ref.path);
    return {id: ref.id, ref, exists: data !== undefined, data: () => data && Object.fromEntries(Object.entries(structuredClone(data))
      .map(([field, value]) => [field, value instanceof Date ? Timestamp.fromDate(value) : value]))};
  };
  const ref = path => ({path, id: path.split("/").pop(), get: async () => { db.check(); db.reads.push(path); return snapshot(ref(path)); },
    set: async data => { docs.set(path, structuredClone(data)); }, delete: async () => { db.check(); docs.delete(path); },
    collection: name => db.collection(path + "/" + name)});
  const query = (name, field, value) => ({query: () => {
    const found = [...docs.keys()].filter(path => path.startsWith(name + "/") && docs.get(path)[field] === value);
    return {empty: !found.length, docs: found.map(path => snapshot(ref(path)))};
  }});
  const db = {
    docs, hooks: [], reads: [], failure: null, aborted: 0,
    check() { if (db.failure) throw db.failure; },
    doc: ref,
    collection: name => ({path: name, doc: id => ref(name + "/" + id), where: (field, _, value) => query(name, field, value),
      get: async () => ({docs: [...docs.keys()].filter(path => path.startsWith(name + "/")).map(path => snapshot(ref(path)))})}),
    async recursiveDelete({path: root}) {
      db.check();
      for (const path of [...docs.keys()]) if (path === root || path.startsWith(root + "/")) docs.delete(path);
    },
    async runTransaction(body) {
      db.check();
      const hook = db.hooks.shift();
      hook?.("before");
      const writes = [];
      const seen = [];
      // Stored data is replaced, never changed in place, so identity is its version.
      const versions = target => (target.query ? target.query().docs.map(doc => doc.ref) : [target])
        .flatMap(({path}) => [path, docs.get(path)]);
      const read = async target => {
        if (writes.length) throw new Error("reads must come before writes");
        if (!target.query) db.reads.push(target.path);
        const result = target.query ? target.query() : snapshot(target);
        seen.push([target, versions(target)]);
        await new Promise(resolve => setImmediate(resolve));
        return result;
      };
      const value = await body({
        get: read, getAll: (...refs) => Promise.all(refs.map(read)),
        set: (target, data, options) => writes.push(() => docs.set(target.path,
          structuredClone(options?.merge ? {...docs.get(target.path), ...data} : data))),
        delete: target => writes.push(() => docs.delete(target.path)),
      });
      const changed = ([target, before]) => {
        const after = versions(target);
        return after.length !== before.length || after.some((part, i) => part !== before[i]);
      };
      if (seen.some(changed)) {
        db.aborted++;
        throw failure(10);
      }
      for (const write of writes) write();
      hook?.("after");
      return value;
    },
  };
  return db;
}

const failure = code => Object.assign(new Error("secret detail"), {code});

/**
 * An in-memory Admin Auth. `calls` lists each method used; `fail[method]` makes
 * it reject. `changes` holds each address's newest unconfirmed change,
 * and `links` every link made.
 */
function memoryAuth(users) {
  const accounts = new Map(users.map(user => [user.uid, {disabled: false, password: "old password",
    providerData: [{providerId: "password"}], revoked: false, ...user}]));
  const find = test => {
    const user = [...accounts.values()].find(test);
    if (!user) throw failure("auth/user-not-found");
    return user;
  };
  const auth = {accounts, calls: [], fail: {}, changes: new Map(), links: []};
  const methods = {
    // Copies, as from Firebase: an account read earlier doesn't change.
    getUser: uid => ({...find(user => user.uid === uid)}),
    getUserByEmail: email => ({...find(user => user.email === email)}),
    updateUser: (uid, properties) => { Object.assign(find(user => user.uid === uid), properties); },
    generateVerifyAndChangeEmailLink: (email, newEmail) => {
      if (![...accounts.values()].some(user => user.email === email)) throw failure("auth/email-not-found");
      auth.changes.set(email, newEmail);
      auth.links.push(`https://auth.example.test/action?oobCode=link-code-${auth.links.length}`);
      return auth.links.at(-1);
    },
    revokeRefreshTokens: uid => { find(user => user.uid === uid).revoked = true; },
    deleteUser: uid => { accounts.delete(find(user => user.uid === uid).uid); },
    verifyIdToken: (token, checkRevoked) => {
      const [uid, provider, signedInAt] = Buffer.from(token.split(".")[1], "base64url").toString().split(" ");
      const user = find(account => account.uid === uid);
      if (checkRevoked && user.disabled) throw failure("auth/user-disabled");
      if (checkRevoked && user.revoked) throw failure("auth/id-token-revoked");
      return {uid, email: "stale@example.test", firebase: {sign_in_provider: provider}, ...(signedInAt && {auth_time: Number(signedInAt)})};
    },
  };
  for (const [name, run] of Object.entries(methods)) {
    auth[name] = async (...args) => {
      auth.calls.push(name);
      if (auth.fail[name]) throw auth.fail[name];
      return run(...args);
    };
  }
  return auth;
}

// `signedInAt` is in seconds, as in a real token.
const token = (uid, provider = "password", signedInAt = null) => "Bearer e30." +
  Buffer.from([uid, provider, ...(signedInAt === null ? [] : [signedInAt])].join(" ")).toString("base64url") + ".c2ln";

// Nothing here gives up on contention because of the time it took, so results
// don't depend on how busy the machine is.
const PATIENT = {attempts: 1000, budgetMs: 3_600_000, retryBudget: null};
const NO_WAIT = {...PATIENT, sleep: async () => {}};
const PATIENT_DEADLINES = {updateMs: 3_600_000, stepMs: 3_600_000, cleanUpMs: 3_600_000, queueMs: 3_600_000};

/** The endpoints and worker over `db` and `auth`, with a settable clock, a fake mailer and captured logs. */
async function resetHarness({db, auth, ...options}) {
  const clock = {now: START};
  const logs = [];
  const log = Object.fromEntries(["info", "warn", "error"].map(level =>
    [level, (message, fields) => logs.push({level, message, fields})]));
  const mailer = createMemoryMailer();
  await db.doc(SWITCH_DOC).set({enabled: true});
  // Goes through `auth`, so that tests see and replace every call in one place.
  const updateAccount = (uid, properties) => auth.updateUser(uid, properties);
  const build = extra => createPasswordReset({db, auth: () => auth, updateAccount, hashKey: HASH_KEY, keyHealth: {healthy: async () => true},
    retry: db.docs ? NO_WAIT : PATIENT, storeTimeoutMs: 3_600_000,
    completeDeadlines: PATIENT_DEADLINES, sleep: async () => {}, mailer, recipients: "*",
    dailySends: "1000", development: false, log, now: () => clock.now, ...options, ...extra});
  const api = build();
  async function post(name, body, {network = "198.51.100.20", headers = {}, via = api, ...rest} = {}) {
    const res = {headers: {}, set(key, value) { this.headers[key] = value; return this; },
      status(code) { this.code = code; return this; }, json(reply) { this.body = reply; return this; }};
    await via[name]({method: "POST", originalUrl: "/", body, socket: {remoteAddress: "169.254.1.1"},
      headers: {"content-type": "application/json", "x-forwarded-for": network, ...headers}, ...rest}, res);
    return res;
  }
  const jobs = async () => (await db.collection(JOBS).get()).docs;
  const work = async () => { for (const job of await jobs()) await api.sendPasswordResetCode(job.id); };
  const lastCode = () => /^\d{8}$/m.exec(mailer.outbox.at(-1).text)[0];
  /** Requests a code for `email` and has it sent. */
  async function start(email, options) {
    const {body} = await post("requestPasswordReset", {email}, options);
    await work();
    return {challengeId: body.challengeId, code: lastCode()};
  }
  const verify = (challengeId, code, options) => post("verifyPasswordResetCode", {challengeId, code}, options);
  const complete = (challengeId, ticket, newPassword = "a new password", options) =>
    post("completePasswordReset", {challengeId, ticket, newPassword}, options);
  return {api, build, clock, logs, mailer, post, jobs, work, lastCode, start, verify, complete, db, auth};
}

const wrong = code => String((Number(code) + 1) % 1e8).padStart(8, "0");

module.exports = {memoryFirestore, memoryAuth, resetHarness, token, failure, wrong, HASH_KEY, START, PATIENT, PATIENT_DEADLINES};
