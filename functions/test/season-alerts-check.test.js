"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {setTimeout: sleep} = require("node:timers/promises");
const {createCatalogSource} = require("../catalog-source");
const {createTMDBLimiter} = require("../tmdb-limiter");
const {runSeasonAlertChecks, checkedFields, failedFields, FIRST_LOOK, BATCH, MAX_NOT_FOUND, MAX_NEVER_FOUND} = require("../season-alerts-check");
const {CHECK_INTERVAL, NO_DAY} = require("../season-alerts-events");
const {HOUR, DAY, at, weekly, tmdbShow, tmdbAnswer} = require("./season-alerts-fixture.cjs");

const NOW = at("2027-03-05T00:00:00Z");
const range = count => Array.from({length: count}, (_, i) => i + 1);
const upcoming = id => tmdbShow({id, next: [2, 1, "2027-03-10"], seasons: [{number: 1, days: weekly("2026-01-01", 3)},
  {number: 2, days: weekly("2027-03-10", 4)}]});

// Runs the loop over an in-memory list. `answers` maps a show ID to a tmdbShow,
// an HTTP status, or a function that throws; shows without one answer 404.
async function run({records, answers = new Map(), deadline = Infinity, store: overrides = {}, clock = () => NOW, granted = 200,
  limiter = createTMDBLimiter({perSecond: 1000, inFlight: 1, sleep})}) {
  const saved = new Map();
  const calls = [];
  const logs = [];
  const requests = [];
  const store = {
    readSwitch: async () => ({enabled: true, reason: null, blocked: new Set()}),
    tmdbPaused: async () => false,
    startChecks: async () => ({granted, reason: null, reservation: "r1"}),
    finishChecks: async ({now: _now, ...result}) => { calls.push(["finish", result]); },
    pauseTMDB: async () => { calls.push(["pause"]); },
    dueShows: async ({limit}) => records.slice(0, limit),
    saveCheck: async (id, fields) => { saved.set(id, fields); return true; },
    health: async () => ({followed: records.length, overdue: 0, nearLimit: false}),
    ...overrides,
  };
  const createSource = budget => createCatalogSource({apiKey: "fixture", ...budget, fetchImpl: async url => {
    const id = Number(url.pathname.split("/").at(-1));
    const asked = (url.searchParams.get("append_to_response") ?? "").split(",").filter(Boolean)
        .map(key => Number(key.split("/")[1]));
    requests.push({id, asked});
    const answer = answers.get(id) ?? 404;
    if (typeof answer === "function") return answer();
    return typeof answer === "number" ? new Response("{}", {status: answer}) :
      new Response(JSON.stringify(tmdbAnswer(answer, asked)));
  }});
  const log = Object.fromEntries(["info", "warn", "error"].map(level => [level, (...line) => logs.push([level, ...line])]));
  const report = await runSeasonAlertChecks({store, createSource, limiter, deadline, log, clock});
  return {report, saved, calls, logs, requests};
}

test("a new show gets its events from one request, and later checks ask only for what matters", async () => {
  const answers = new Map([[7, upcoming(7)]]);
  const first = await run({records: [{showID: 7}], answers});
  assert.deepEqual(first.requests, [{id: 7, asked: FIRST_LOOK}]);
  const fields = first.saved.get(7);
  assert.equal(fields.name, "Harbor Nine");
  assert.equal(fields.checkedAt, NOW);
  assert.equal(fields.nextCheckAt, NOW + DAY);
  assert.equal(fields.eventDay, "2027-03-10");
  assert.deepEqual(fields.tracked.map(row => [row.season, row.startsOn, row.endsOn]), [[2, "2027-03-10", "2027-03-31"]]);
  const second = await run({records: [{showID: 7, ...fields}], answers});
  assert.deepEqual(second.requests, [{id: 7, asked: [2, 3]}]);
  assert.deepEqual(second.report, {attempted: 1, checked: 1, incomplete: 0, failed: 0, requests: 1, failures: {},
    stopped: null, followed: 1, overdue: 0, nearLimit: false, reasons: []});
  assert.equal(second.logs[0][0], "info");
});

test("a season that wasn't asked for is asked for in the next run, without counting as a check", async () => {
  const show = tmdbShow({next: [34, 1, "2027-03-10"], seasons: [{number: 34, days: weekly("2027-03-10", 4)}]});
  const {saved, report} = await run({records: [{showID: 7}], answers: new Map([[7, show]])});
  assert.deepEqual(saved.get(7), {ask: [34, 35], nextCheckAt: NOW});
  assert.equal(report.incomplete, 1);
  const again = await run({records: [{showID: 7, ...saved.get(7)}], answers: new Map([[7, show]])});
  assert.equal(again.saved.get(7).tracked[0].season, 34);
});

test("a season TMDB left out just before it starts, or a show without a season list, is a failed check that changes no dates", () => {
  const {show, seasons} = upcoming(7);
  const record = {showID: 7, tracked: [{season: 2, startsOn: "2027-03-10", endsOn: "2027-03-31"}]};
  const withSeasons = (body, map) => () => checkedFields({record, show: body, seasons: map, now: at("2027-03-08T00:00:00Z")});
  assert.throws(withSeasons(show, new Map([...seasons, [2, null]])), {code: "INCOMPLETE_INVENTORY"});
  assert.throws(withSeasons({...show, seasons: null}, seasons), {code: "TMDB_RESPONSE_MALFORMED"});
});

test("a season far ahead without a list doesn't hold up the show's other alerts", () => {
  // Season 2 starts in five days; season 3 is listed for `third`, without a list.
  const check = (third, record = {}, options = {}) => {
    const {show, seasons} = tmdbShow({next: [2, 1, "2027-03-10"], seasons: [{number: 2, days: weekly("2027-03-10", 4)},
      {number: 3, days: [third]}], ...options});
    return checkedFields({record, show, seasons: new Map([...seasons, [3, null]]), now: NOW});
  };
  const {complete, fields} = check("2028-03-10");
  assert.equal(complete, true);
  assert.deepEqual(fields.tracked.map(row => [row.season, row.startsOn]), [[2, "2027-03-10"]]);
  assert.equal(fields.checkedAt, NOW);
  assert.deepEqual(fields.ask, [2, 3, 4], "asked for again next time");
  assert.equal(check("2027-03-09").complete, true, "four days ahead");
  assert.throws(() => check("2027-03-08"), {code: "INCOMPLETE_INVENTORY"}, "three days ahead");
  // Tracked already: it keeps what was known, unless that is near or under way.
  const row = (startsOn, endsOn = startsOn) => ({season: 3, startsOn, endsOn, learnedAt: 0, oneDay: true, listComplete: true,
    finaleMarked: false, readyFrom: null});
  const kept = check("2028-03-10", {tracked: [row("2028-03-10")]});
  assert.equal(kept.complete, true);
  assert.deepEqual(kept.fields.tracked.map(({season, startsOn}) => [season, startsOn]), [[2, "2027-03-10"], [3, "2028-03-10"]]);
  assert.deepEqual(kept.fields.tracked[1], row("2028-03-10"));
  for (const near of [row("2027-03-08"), row("2027-02-20", "2027-04-10"), row(null, "2027-03-06")]) {
    assert.throws(() => check("2028-03-10", {tracked: [near]}), {code: "INCOMPLETE_INVENTORY"}, JSON.stringify(near));
  }
  // It is still a date to come back for, also when the show has ended.
  const ended = tmdbShow({status: "Ended", seasons: [{number: 3, days: ["2028-03-10"]}]}).show;
  assert.equal(checkedFields({record: {}, show: ended, seasons: new Map([[3, null]]), now: NOW}).fields.nextCheckAt, NOW + DAY);
});

test("a show that has ended is checked within 6 hours while its last season may still be finished", () => {
  const show = second => tmdbShow({status: "Ended", last: [1, 3, "2027-03-03"],
    seasons: [{number: 1, days: ["2027-02-17", second, "2027-03-03"]}]});
  const waiting = show(null);
  const {fields} = checkedFields({record: {}, ...waiting, now: NOW});
  assert.equal(fields.nextCheckAt, NOW + CHECK_INTERVAL.near);
  const later = NOW + CHECK_INTERVAL.near;
  assert.equal(checkedFields({record: fields, ...show("2027-02-24"), now: later}).fields.tracked[0].readyFrom, later);
});

test("a run stops when the limiter has no turn left", async () => {
  const answers = new Map(range(3).map(id => [id, upcoming(id)]));
  const {report, requests, saved, calls} = await run({records: range(3).map(showID => ({showID})), answers,
    limiter: {acquire: async () => ({ok: false})}});
  assert.equal(report.stopped, "limiter");
  assert.deepEqual([requests.length, saved.size, report.attempted], [0, 0, 0]);
  assert.deepEqual(calls, [["finish", {reservation: "r1", used: 0, throttled: false}]]);
});

test("one bad show never stops the rest", async () => {
  const records = range(8).map(showID => ({showID}));
  const answers = new Map(range(8).map(id => [id, upcoming(id)]));
  answers.set(1, 404).set(2, 500);
  answers.set(3, () => { throw new TypeError("secret https://api.themoviedb.org/3/tv/3?api_key=fixture"); });
  answers.set(4, () => new Response("{"));
  records[4].tracked = "not a list";
  const saved = new Map();
  const {report, logs} = await run({records, answers, store: {saveCheck: async (id, fields) => {
    if (id === 6) throw Object.assign(new Error("secret"), {code: 14});
    saved.set(id, fields);
    return true;
  }}});
  assert.deepEqual([report.attempted, report.checked, report.failed], [8, 2, 6]);
  assert.deepEqual(report.failures, {HTTP_404: 1, HTTP_500: 1, TMDB_TRANSPORT: 1, SEASON_BATCH_MALFORMED: 1, UNKNOWN: 1,
    STORE_ERROR: 1});
  assert.deepEqual([...saved.keys()], [1, 2, 3, 4, 5, 7, 8]);
  assert.deepEqual(saved.get(1), {failures: 1, notFound: 1, nextCheckAt: NOW + HOUR, eventDay: NO_DAY});
  assert.deepEqual(report.reasons, ["checks_failed"]);
  assert.equal(logs[0][0], "warn");
  const text = JSON.stringify(logs);
  for (const secret of ["secret", "themoviedb", "Harbor", "showID"]) assert.ok(!text.includes(secret), secret);
});

test("a failing show waits longer each time, but never longer than its normal checks", () => {
  const wait = record => failedFields({record, code: "HTTP_500", now: NOW}).nextCheckAt - NOW;
  assert.deepEqual([0, 1, 2, 7, 50].map(failures => wait({failures})), [HOUR, 2 * HOUR, 4 * HOUR, 128 * HOUR, 7 * DAY]);
  const {show, seasons} = tmdbShow({next: [1, 1, "2027-03-06"], seasons: [{number: 1, days: weekly("2027-03-06", 4)}]});
  const near = checkedFields({record: {}, show, seasons, now: NOW}).fields;
  assert.equal(near.nextCheckAt, NOW + CHECK_INTERVAL.near);
  assert.equal(wait({...near, failures: 9}), CHECK_INTERVAL.near);
});

test("a new show whose check fails goes behind the dated ones, and a known one keeps its place", () => {
  const code = "HTTP_500";
  assert.equal(failedFields({record: {eventDay: "2027-03-13"}, code, now: NOW}).eventDay, NO_DAY);
  assert.equal("eventDay" in failedFields({record: {checkedAt: NOW - DAY, eventDay: "2027-03-13", tracked: []}, code, now: NOW}), false);
});

test("a show TMDB no longer has is asked about once a week", () => {
  const {show, seasons} = tmdbShow({next: [1, 1, "2027-03-06"], seasons: [{number: 1, days: weekly("2027-03-06", 4)}]});
  let record = checkedFields({record: {}, show, seasons, now: NOW}).fields;
  const fail = code => {
    const fields = failedFields({record, code, now: NOW});
    record = {...record, ...fields};
    return fields.nextCheckAt - NOW;
  };
  for (let i = 1; i < MAX_NOT_FOUND; i++) assert.ok(fail("HTTP_404") <= CHECK_INTERVAL.near, String(i));
  assert.equal(fail("HTTP_404"), 7 * DAY);
  // Another kind of failure, or a good check, starts the count again.
  assert.equal(fail("HTTP_500"), CHECK_INTERVAL.near);
  assert.equal(fail("HTTP_404"), CHECK_INTERVAL.near);
  // One that was never found gets there sooner, and other failures don't count.
  const waits = codes => {
    let unknown = {};
    return codes.map(code => {
      unknown = {...unknown, ...failedFields({record: unknown, code, now: NOW})};
      return unknown.nextCheckAt - NOW;
    });
  };
  assert.equal(MAX_NEVER_FOUND, 2);
  assert.deepEqual(waits(["HTTP_404", "HTTP_404"]), [HOUR, 7 * DAY]);
  assert.deepEqual(waits(["HTTP_404", "HTTP_500", "HTTP_404"]), [HOUR, 2 * HOUR, 4 * HOUR]);
  assert.deepEqual([record.notFound, checkedFields({record, show, seasons, now: NOW}).fields.notFound], [1, 0]);
});

test("a show too big for a first look is looked at alone next time", () => {
  const code = "SEASON_BATCH_TOO_LARGE";
  assert.deepEqual(failedFields({record: {}, code, now: NOW}).ask, []);
  assert.equal(failedFields({record: {ask: [2, 3]}, code, now: NOW}).ask, undefined);
});

test("the first 429 ends the run, pauses TMDB for everyone and isn't the show's fault", async () => {
  const records = range(5).map(showID => ({showID}));
  const answers = new Map(range(5).map(id => [id, upcoming(id)])).set(3, 429);
  const {report, saved, calls, requests, logs} = await run({records, answers});
  assert.equal(requests.length, 3);
  assert.deepEqual([...saved.keys()], [1, 2]);
  assert.deepEqual(calls, [["pause"], ["finish", {reservation: "r1", used: 3, throttled: true}]]);
  assert.equal(report.stopped, "throttled");
  assert.deepEqual(report.reasons, ["throttled"]);
  assert.equal(logs[0][0], "warn");
});

test("a pause that can't be saved still records the 429", async () => {
  const {report, calls} = await run({records: [{showID: 1}], answers: new Map([[1, 429]]),
    store: {pauseTMDB: async () => { throw new Error("secret"); }}});
  assert.deepEqual(calls, [["finish", {reservation: "r1", used: 1, throttled: true}]]);
  assert.equal(report.stopped, "store_failed");
});

test("no request starts after the deadline", async () => {
  let time = NOW;
  const records = range(5).map(showID => ({showID}));
  const answers = new Map(range(5).map(id => [id, () => {
    time += 1000;
    return new Response(JSON.stringify(tmdbAnswer(upcoming(id), FIRST_LOOK)));
  }]));
  const {report, requests} = await run({records, answers, clock: () => time, deadline: NOW + 2000});
  assert.equal(requests.length, 2);
  assert.equal(report.stopped, "deadline");
  await assert.rejects(run({records, answers, deadline: null}), TypeError);
});

test("the off switch and TMDB's shared pause stop a run", async () => {
  const records = range(50).map(showID => ({showID}));
  const answers = new Map(range(50).map(id => [id, upcoming(id)]));
  const off = {enabled: false, reason: "off", blocked: new Set()};
  const never = await run({records, answers, store: {readSwitch: async () => off}});
  assert.equal(never.requests.length, 0);
  assert.equal(never.report.stopped, "off");
  assert.deepEqual(never.calls, []);
  let reads = 0;
  const later = await run({records, answers, store: {readSwitch: async () => reads++ ? off : {enabled: true, reason: null}}});
  assert.equal(later.requests.length, BATCH);
  let looks = 0;
  const paused = await run({records, answers, store: {tmdbPaused: async () => ++looks > 3}});
  assert.equal(paused.requests.length, 3);
  assert.equal(paused.report.stopped, "paused");
  assert.deepEqual(paused.report.reasons, []);
  const unreadable = await run({records, store: {readSwitch: async () => ({enabled: false, reason: "switch_unreadable"})}});
  assert.equal(unreadable.logs[0][0], "warn");
});

test("a run asks for no more than it was granted", async () => {
  const records = range(5).map(showID => ({showID}));
  const answers = new Map(range(5).map(id => [id, upcoming(id)]));
  assert.equal((await run({records, answers, granted: 2})).requests.length, 2);
  const none = await run({records, answers, store: {startChecks: async () => ({granted: 0, reason: "waiting"})}});
  assert.equal(none.requests.length, 0);
  assert.equal(none.report.stopped, "waiting");
});

test("a failing database is reported by code, and what was used is still recorded", async () => {
  const broken = async () => { throw Object.assign(new Error("secret"), {code: 14}); };
  const {report, calls, logs} = await run({records: [], store: {dueShows: broken}});
  assert.deepEqual(calls, [["finish", {reservation: "r1", used: 0, throttled: false}]]);
  assert.equal(report.stopped, "store_failed");
  assert.deepEqual(report.failures, {STORE_ERROR: 1});
  assert.equal(logs[0][0], "error");
  assert.ok(!JSON.stringify(logs).includes("secret"));
});

test("late checks and a nearly full list are warnings", async () => {
  const {report, logs} = await run({records: [], store: {health: async () => ({followed: 4000, overdue: 3, nearLimit: true})}});
  assert.deepEqual(report.reasons, ["checks_overdue", "list_nearly_full"]);
  assert.equal(logs[0][0], "warn");
});
