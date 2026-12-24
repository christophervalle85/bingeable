"use strict";

// Phones, people and shows for the season alerts tests: the real stores, endpoint
// and hourly run over `db`, with a clock that is set by hand and a sender that
// only keeps what it is given.

require("./loopback-only.cjs");
const {createHash} = require("node:crypto");
const {checkedFields} = require("../season-alerts-check");
const {createDeviceStore, deviceID, DEVICES} = require("../season-alerts-devices");
const {createSeasonAlertsEndpoint} = require("../season-alerts-endpoint");
const {runSeasonAlerts} = require("../season-alerts-run");
const {createSeasonAlertsStore, SWITCH} = require("../season-alerts-store");
const {HOUR, DAY, at, sameDay, weekly, tmdbShow} = require("./season-alerts-fixture.cjs");

const PATIENT = {attempts: 1000, budgetMs: 3_600_000, retryBudget: null};
const NEW_YORK = "America/New_York";
// The hourly run at 10:03 AM in New York on March 10.
const MORNING = at("2027-03-10T15:03:00Z");

const failure = code => Object.assign(new Error("secret detail"), {code});
/** A device key made from a name. */
const keyOf = name => createHash("sha256").update("key " + name).digest("base64url");

/** An Admin Auth with `people`, by uid. Times are whole seconds. */
function fakeAuth() {
  const people = new Map();
  return {
    people,
    add: (uid, {guest = false, validAfter = 0, disabled = false} = {}) => people.set(uid, {uid, guest, validAfter, disabled}),
    async verifyIdToken(token, checkRevoked) {
      const {uid, provider, authTime} = JSON.parse(Buffer.from(token.split(".")[1], "base64url"));
      const user = people.get(uid);
      if (!user) throw failure("auth/user-not-found");
      if (checkRevoked && user.disabled) throw failure("auth/user-disabled");
      if (checkRevoked && authTime < user.validAfter) throw failure("auth/id-token-revoked");
      return {uid, auth_time: authTime, firebase: {sign_in_provider: provider}};
    },
    async getUsers(ids) {
      return {users: ids.flatMap(({uid}) => people.get(uid) ?? []).map(({uid, disabled, validAfter}) =>
        ({uid, disabled, tokensValidAfterTime: new Date(validAfter * 1000).toUTCString()})), notFound: []};
    },
    async deleteUser(uid) { people.delete(uid); },
  };
}

function captureLogs() {
  const logs = [];
  return {logs, log: Object.fromEntries(["info", "warn", "error"].map(level =>
    [level, (message, fields) => logs.push({level, message, fields})]))};
}

function response() {
  return {headers: {}, set(key, value) { this.headers[key] = value; return this; },
    status(code) { this.code = code; return this; }, json(body) { this.body = body; return this; }};
}

const bearer = (uid, provider = "password", authTime = 1_700_000_000) =>
  "Bearer e30." + Buffer.from(JSON.stringify({uid, provider, authTime})).toString("base64url") + ".c2ln";

/** A request to seasonAlerts, as Cloud Functions hands it over. */
function request(body, {authorization, network = "198.51.100.20", headers = {}, rawBody, ...rest} = {}) {
  return {method: "POST", originalUrl: "/", body, rawBody: rawBody ?? Buffer.from(JSON.stringify(body) ?? ""),
    socket: {remoteAddress: "169.254.1.1"}, headers: {"content-type": "application/json", "x-forwarded-for": network,
      ...(authorization && {authorization}), ...headers}, ...rest};
}

function phoneHarness(db, {start = MORNING, auth = fakeAuth(), storeOptions, ...endpointOptions} = {}) {
  const clock = {now: start};
  const {logs, log} = captureLogs();
  const shows = createSeasonAlertsStore(db, storeOptions);
  const devices = createDeviceStore(db, {retry: PATIENT,
    onLimitReached: limit => log.warn("Season alerts limit reached", {limit})});
  // `answers` holds what the next sends come back with; everything else goes out.
  // `beforeSend` runs first and may throw.
  const sender = {sent: [], tried: [], answers: [], answerFor: () => null, beforeSend: async () => {},
    async send(alert) {
      sender.tried.push(alert);
      await sender.beforeSend(alert);
      const answer = sender.answers.shift() ?? sender.answerFor(alert) ?? {ok: true};
      if (answer.ok) sender.sent.push(alert);
      return answer;
    }};
  // Each call gets its own instance, so the limits in memory don't add up.
  const endpoint = () => createSeasonAlertsEndpoint({shows, devices, auth: () => auth, keyHealth: {healthy: async () => true},
    isGenuineApp: async () => true, log, now: () => clock.now, clock: () => 0, ...endpointOptions});

  async function call(body, options, via = endpoint()) {
    const res = response();
    await via(request(body, options), res);
    return res;
  }
  /**
   * One phone's `set`. `phone` names its key and registration, and `shows` maps
   * show IDs to when they were saved.
   */
  function set(phone, {uid = "guest", guest = uid === "guest", authTime, shows: list = {}, timeZone = NEW_YORK, network,
    registration = "registration-" + phone, via, ...fields} = {}) {
    if (!auth.people?.has(uid)) auth.add?.(uid, {guest});
    return call({action: "set", deviceKey: keyOf(phone), registration, registrationKind: "token", timeZone,
      shows: Object.entries(list).map(([id, savedAt]) => [Number(id), savedAt]), ...fields},
    {authorization: bearer(uid, guest ? "anonymous" : "password", authTime), network}, via);
  }
  const remove = (phone, options) => call({action: "remove", deviceKey: keyOf(phone)}, options);
  const ref = phone => db.collection(DEVICES).doc(deviceID(keyOf(phone)));
  const record = async phone => (await ref(phone).get()).data();

  /** Follows show `id` and saves a check of it made at `checkedAt`. */
  async function follow(id, options, checkedAt = clock.now - 60_000) {
    await shows.follow([id], {now: checkedAt});
    const saved = (await db.doc("alertShows/" + id).get()).data();
    const {show, seasons} = tmdbShow({id, ...options});
    await shows.saveCheck(id, checkedFields({record: saved, show, seasons, now: checkedAt}).fields);
  }
  const startsOn = (id, day, name) => follow(id, {name, next: [3, 1, day], seasons: [{number: 3, days: weekly(day, 8)}]});
  const allOn = (id, day, name) => follow(id, {name, next: [2, 1, day], seasons: [{number: 2, days: sameDay(day, 8)}]});
  /** A season whose last episode was on `day`, last checked just now. */
  async function endedOn(id, day, name) {
    const week = new Date(at(day) - 7 * DAY).toISOString().slice(0, 10);
    await follow(id, {name, seasons: [{number: 3, days: [week, day]}]}, at(day) + HOUR);
    await shows.saveCheck(id, {checkedAt: clock.now - 60_000});
  }

  async function saveToLibrary(uid, list) {
    for (const [id, savedAt] of Object.entries(list)) {
      await db.doc(`users/${uid}/library/${id}`).set({showID: Number(id), addedAt: new Date(savedAt), name: "from the phone"});
    }
  }
  /** The hourly run, without the checks with TMDB. */
  async function run({now = clock.now, ...overrides} = {}) {
    clock.now = now;
    const from = logs.length;
    const already = sender.sent.length;
    await runSeasonAlerts({shows, devices, sender, auth: () => auth, checkShows: async () => {}, log, clock: () => clock.now,
      ...overrides});
    return {report: logs.slice(from).find(line => /^Season alerts /.test(line.message)), sent: sender.sent.slice(already)};
  }
  return {db, clock, auth, logs, log, shows, devices, sender, endpoint, call, set, remove, ref, record, follow, startsOn, allOn, endedOn,
    saveToLibrary, run, turnOn: (fields = {}) => db.doc(SWITCH).set({enabled: true, ...fields})};
}

const textOf = ({title, body}) => title + " | " + body;

module.exports = {phoneHarness, fakeAuth, captureLogs, response, request, bearer, keyOf, failure, textOf, MORNING, NEW_YORK, PATIENT};
