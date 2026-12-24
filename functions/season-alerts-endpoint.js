"use strict";

// `seasonAlerts`: a phone turns its season alerts on or off here, and sends its
// list of shows. Nothing stored is ever returned, and the list is never logged.

const {RequestError, errorCode, withDeadline, bearerToken, tokenError, createOutcomeReporter} = require("./account-request");
const {clientPeer} = require("./client-peer");
const {createResetGate} = require("./password-reset-gate");
const {knownZone} = require("./season-alerts-clock");
const {MAX_SHOWS, deviceID} = require("./season-alerts-devices");
const {validShowID} = require("./season-alerts-store");

const MAX_BODY_BYTES = 32 * 1024;
const MINUTE = 60_000;
// Per instance; the limits in Firestore count across them.
const NETWORK_LIMIT = [[MINUTE, 60], [60 * MINUTE, 600]];
const OWN_LIMIT = [[MINUTE, 6], [60 * MINUTE, 30]];
// One refused removal holds up all of a phone's others, so the wait stays short.
const REMOVE_LIMIT = [[MINUTE, 60]];
const REMOVE_CALLS = 3000;
// From the start of the request. The app gives up after 20 seconds and may then
// turn alerts off, so nothing may be saved close to that.
const COMMIT_BY_MS = 12_000;
const ANSWER_BY_MS = 17_000;

const STATUS = Object.freeze({invalid: 400, too_large: 413, unauthenticated: 401, refused: 403, key_used: 409, busy: 429,
  unavailable: 503});
// account-request.js and the limits have their own names for some of these.
const KNOWN_AS = Object.freeze({unauthorized: "unauthenticated", rate_limited: "busy"});

// 32 bytes in base64url, which leaves two unused bits at the end.
const DEVICE_KEY = /^[\w-]{42}[AEIMQUYcgkosw048]$/;
const REGISTRATION = /^[\x21-\x7e]{1,1024}$/;
const SET_FIELDS = ["action", "deviceKey", "registration", "registrationKind", "timeZone", "shows"];

const invalid = () => new RequestError("invalid");
const isKey = value => typeof value === "string" && DEVICE_KEY.test(value);
const isPair = value => Array.isArray(value) && value.length === 2 && value.every(Number.isSafeInteger) &&
  value[0] > 0 && value[1] >= 0;

function readBody(req) {
  const type = req.headers?.["content-type"];
  if (req.method !== "POST" || typeof type !== "string" || type.split(";")[0].trim().toLowerCase() !== "application/json" ||
      req.originalUrl?.includes("?")) throw invalid();
  if (req.rawBody?.length > MAX_BODY_BYTES || Number(req.headers["content-length"]) > MAX_BODY_BYTES) {
    throw new RequestError("too_large");
  }
  const {body} = req;
  if (!body || typeof body !== "object" || Array.isArray(body)) throw invalid();
  return body;
}

function hasExactly(body, fields) {
  return Object.keys(body).length === fields.length && fields.every(field => Object.hasOwn(body, field));
}

/** The fields of a `set`, checked. Shows come out as `[showID, savedAt]`, each show once. */
function readSet(body) {
  const {deviceKey, replaces, registration, registrationKind, shows} = body;
  const timeZone = knownZone(body.timeZone);
  if (!hasExactly(body, Object.hasOwn(body, "replaces") ? [...SET_FIELDS, "replaces"] : SET_FIELDS) || !isKey(deviceKey) ||
      (Object.hasOwn(body, "replaces") && (!isKey(replaces) || replaces === deviceKey)) ||
      typeof registration !== "string" || !REGISTRATION.test(registration) || registrationKind !== "token" ||
      timeZone === null || !Array.isArray(shows) || shows.length > MAX_SHOWS || !shows.every(isPair)) throw invalid();
  const unique = new Map();
  for (const [showID, savedAt] of shows) if (validShowID(showID) && !unique.has(showID)) unique.set(showID, savedAt);
  return {deviceKey, replaces, registration, registrationKind, timeZone, shows: [...unique]};
}

/**
 * `seasonAlerts(req, res)`. `shows` and `devices` are the stores, `auth` returns
 * the Admin Auth instance and `keyHealth` is a probe from caller-identity.js for
 * the ID token keys. `isGenuineApp(req)` resolves to whether App Check accepts
 * the caller, and throws when that can't be told.
 */
function createSeasonAlertsEndpoint({shows, devices, auth, keyHealth, isGenuineApp, acceptTokens = true, log,
  now = Date.now, clock = () => performance.now()}) {
  const reporter = createOutcomeReporter({message: "Season alerts outcomes", log, now});
  // Calls without a valid sign-in don't count towards what the instance takes,
  // and removals have a number of their own.
  const gates = {network: createResetGate({now, windows: NETWORK_LIMIT, instanceCalls: Infinity}),
    owner: createResetGate({now, windows: OWN_LIMIT}), key: createResetGate({now, windows: OWN_LIMIT}),
    remove: createResetGate({now, windows: REMOVE_LIMIT, instanceCalls: REMOVE_CALLS})};
  const failed = (step, error) => log.error("Season alerts step failed", {step, code: errorCode(error)});

  function admit(gate, key) {
    const refusal = gates[gate].admit(key);
    if (refusal) throw new RequestError(refusal.outcome, refusal);
  }

  // Checked for revocation, whatever the catalog's caller checks say.
  async function verifiedOwner(req) {
    const idToken = bearerToken(req);
    // App Check first: it needs no request to Auth.
    if (!acceptTokens || !await isGenuineApp(req)) throw new RequestError("unauthenticated");
    let token;
    try {
      token = await auth().verifyIdToken(idToken, true);
    } catch (error) {
      throw await tokenError(error, keyHealth);
    }
    const provider = token.firebase?.sign_in_provider;
    if (!["password", "anonymous"].includes(provider)) throw new RequestError("refused");
    return {uid: token.uid, guest: provider === "anonymous", authTime: token.auth_time};
  }

  // The record is saved by now. What isn't followed here is tried again with
  // the next call, and by the weekly pass.
  async function follow({fields, owner, isNew, unseen, at}) {
    if (unseen.length) {
      if (!await devices.countLookups({owner, count: unseen.length, now: at})) return reporter.count("shows_refused");
      const {refused} = await shows.follow(unseen, {now: at, limits: devices.followLimits({owner, now: at})});
      if (refused) return reporter.count("shows_refused");
    }
    if (unseen.length || isNew) await devices.listFollowed(fields);
  }

  async function set(req, startedAt) {
    const {network} = clientPeer(req);
    admit("network", network);
    const left = ms => startedAt + ms - clock();
    // Nobody's list is read before the caller is known.
    const owner = await withDeadline(verifiedOwner(req), left(COMMIT_BY_MS));
    const fields = readSet(req.body);
    admit("owner", owner.uid);
    admit("key", deviceID(fields.deviceKey));
    const at = now();
    const {outcome, wait, ...saved} = await withDeadline(devices.set({...fields, owner, network, now: at,
      inTime: () => left(COMMIT_BY_MS) > 0}), left(ANSWER_BY_MS));
    if (outcome !== "on") throw new RequestError(outcome, wait && {retryAfter: Math.ceil(wait / 1000)});
    try {
      await withDeadline(follow({fields, owner, at, ...saved}), left(ANSWER_BY_MS));
    } catch (error) {
      failed("follow", error);
    }
    return "on";
  }

  async function remove(req, body) {
    if (!hasExactly(body, ["action", "deviceKey"]) || !isKey(body.deviceKey)) throw invalid();
    admit("remove", clientPeer(req).network);
    await withDeadline(devices.remove({deviceKey: body.deviceKey, now: now()}), ANSWER_BY_MS);
    return "off";
  }

  return async function seasonAlerts(req, res) {
    const startedAt = clock();
    res.set("Cache-Control", "no-store");
    let step = "request";
    try {
      const body = readBody(req);
      if (body.action !== "set" && body.action !== "remove") throw invalid();
      step = body.action;
      const status = step === "set" ? await set(req, startedAt) : await remove(req, body);
      reporter.count(status);
      return res.status(200).json({status});
    } catch (error) {
      const known = error instanceof RequestError;
      if (!known) failed(step, error);
      const code = known ? KNOWN_AS[error.code] ?? error.code : "unavailable";
      reporter.count(step + "_" + code);
      if (error.fields?.retryAfter) res.set("Retry-After", String(error.fields.retryAfter));
      return res.status(STATUS[code]).json({error: code === "too_large" ? "invalid" : code});
    } finally {
      reporter.flush();
    }
  };
}

module.exports = {createSeasonAlertsEndpoint, readSet, COMMIT_BY_MS, MAX_BODY_BYTES};
