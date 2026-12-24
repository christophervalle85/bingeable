"use strict";

// What an alert says, who gets it when, and how it is handed to Google. No I/O.

const assert = require("node:assert/strict");
const {createServer} = require("node:net");
const test = require("node:test");
const {knownZone, tenAM, endOfDay, scheduleFor} = require("../season-alerts-clock");
const {composeAlerts, dueAlerts} = require("../season-alerts-message");
const {createAlertSender} = require("../season-alerts-push");
const {planPhone, stillSignedIn} = require("../season-alerts-run");
const {unseenShows} = require("../season-alerts-devices");
const {HOUR, DAY, at} = require("./season-alerts-fixture.cjs");
const {textOf, NEW_YORK, MORNING: NOW} = require("./season-alerts-phones-fixture.cjs");

const starts = (season, day, more = {}) => ({kind: "starts", season, day, allAtOnce: false, learnedAt: 0, ...more});
const ready = (season, stamp) => ({kind: "ready", season, readyFrom: at(stamp)});
const TOMORROW = "2027-03-11";
const plan = ({record = {}, shows, unchecked, now = NOW}) => planPhone({now, unchecked, events: new Map(shows.map(([id, name, ...events]) => [id, {name, events}])),
  saved: new Map(shows.map(([id]) => [id, 0])),
  record: {timeZone: NEW_YORK, lastDay: null, createdAt: 0, sent: {}, ...record}});

test("each alert says exactly what was agreed", () => {
  const texts = ({alerts}) => alerts.map(textOf);
  assert.deepEqual(texts(plan({shows: [[1, "Harbor Nine", starts(3, TOMORROW)]]})), ["Harbor Nine | Season 3 starts tomorrow."]);
  assert.deepEqual(texts(plan({shows: [[1, "Tin Comet", starts(2, TOMORROW, {allAtOnce: true})]]})),
      ["Tin Comet | All of season 2 arrives tomorrow."]);
  assert.deepEqual(texts(plan({shows: [[1, "Harbor Nine", starts(3, "2027-03-10")]]})), ["Harbor Nine | Season 3 starts today."]);
  assert.deepEqual(texts(plan({shows: [[1, "Harbor Nine", ready(3, "2027-03-10T10:00:00Z")]]})),
      ["Harbor Nine is ready to binge! | Check out all the episodes from season 3."]);
});

test("one, two, three, four and fifty shows", () => {
  const shows = count => Array.from({length: count}, (_, i) => [i + 1, "Show " + String(i + 1).padStart(2, "0"), starts(3, TOMORROW)]);
  const several = "Bingeable | Several shows you follow have updates!";
  const titles = count => plan({shows: shows(count)}).alerts.map(alert => alert.title === "Bingeable" ? textOf(alert) : alert.title);
  assert.deepEqual(titles(1), ["Show 01"]);
  // The last one sent is on top on the phone.
  assert.deepEqual(titles(2), ["Show 02", "Show 01"]);
  assert.deepEqual(titles(3), ["Show 03", "Show 02", "Show 01"]);
  assert.deepEqual(titles(4), [several, "Show 02", "Show 01"]);
  assert.deepEqual(titles(50), [several, "Show 02", "Show 01"]);
  const {alerts, update} = plan({shows: shows(60)});
  assert.equal(alerts[0].data.shows.split(",").length, 50);
  assert.equal(alerts[0].data.shows.split(",")[0], "3");
  // Alerts with the same thread end up in one pile.
  assert.deepEqual(alerts.map(({thread}) => thread), ["several", "2", "1"]);
  // Every show counts as told, also the ones that aren't named.
  assert.equal(Object.keys(update.sent).length, 60);
  assert.deepEqual(update.morning, {day: "2027-03-10", count: 3});
});

test("ready is on top, then by name, and a show has one alert a morning", () => {
  const events = new Map([[1, {name: "Zebra", events: [ready(1, "2027-03-10T10:00:00Z"), starts(2, TOMORROW)]}],
    [2, {name: "alpha", events: [starts(5, TOMORROW)]}], [3, {name: "Beta", events: [starts(5, TOMORROW)]}],
    [4, {name: "Not followed", events: [starts(5, TOMORROW)]}]]);
  const due = dueAlerts({events, saved: new Map([[3, 0], [2, 0], [1, 0], [9, 0]]), recordedAt: 0, sent: [],
    morning: {day: "2027-03-10", tenAMs: [0, 1, 2].map(back => at("2027-03-10T15:00:00Z") - back * DAY)}});
  assert.deepEqual(due.map(({id}) => id), ["1-1-ready", "2-5-starts-" + TOMORROW, "3-5-starts-" + TOMORROW]);
  assert.deepEqual(composeAlerts(due, {day: "2027-03-10"}).map(({data}) => data), [{kind: "starts", show: "3", season: "5"},
    {kind: "starts", show: "2", season: "5"}, {kind: "ready", show: "1", season: "1"}]);
  // A second try the same morning only gets what is left of the three.
  assert.deepEqual(composeAlerts(due, {day: "2027-03-10", already: 2}).map(({id}) => id), ["several-2027-03-10"]);
  assert.deepEqual(composeAlerts(due.slice(0, 1), {day: "2027-03-10", already: 2}).map(({id}) => id), ["1-1-ready"]);
  assert.deepEqual(composeAlerts(due, {day: "2027-03-10", already: 3}), []);
});

test("nothing goes out after 1 PM, before 10 AM or twice on a day", () => {
  const shows = [[1, "Harbor Nine", starts(3, TOMORROW)]];
  const ten = at("2027-03-10T15:00:00Z");
  const next = at("2027-03-11T15:00:00Z");
  assert.equal(plan({shows, now: ten + 3 * HOUR - 1}).alerts.length, 1);
  const late = plan({shows, now: ten + 3 * HOUR});
  assert.deepEqual([late.alerts, late.missed, late.update.lastDay, late.update.nextAt, late.update.sent], [[], 1, "2027-03-10", next, {}]);
  assert.equal(plan({shows: [], now: ten + 3 * HOUR}).missed, 0);
  assert.deepEqual(plan({shows, now: ten - 1}), {alerts: [], update: {nextAt: ten}});
  assert.deepEqual(plan({shows, record: {lastDay: "2027-03-10"}}), {alerts: [], update: {nextAt: next}});
});

test("shows left out because the morning is full are counted, once it's over", () => {
  const shows = [[1, "Harbor Nine", starts(3, TOMORROW)], [2, "Tin Comet", starts(3, TOMORROW)]];
  const missed = (count, more) => plan({shows, record: {morning: {day: "2027-03-10", count}}, ...more}).missed;
  assert.deepEqual([missed(3), missed(2), missed(0)], [2, 0, 0]);
  // Another run is coming, which counts them if there is still no room.
  assert.equal(missed(3, {unchecked: new Set([1])}), 0);
});

test("a show without a recent check gets the phone another run, while one still fits before 1 PM", () => {
  const shows = [[1, "Harbor Nine", starts(3, TOMORROW)], [2, "Tin Comet"]];
  const when = now => {
    const {alerts, update: {lastDay, nextAt, morning}} = plan({shows, now, unchecked: new Set([2, 9])});
    return [alerts.length, lastDay, nextAt, morning.count];
  };
  // 10:03, 11:59 and 12:00 PM in New York.
  assert.deepEqual(when(NOW), [1, undefined, at("2027-03-10T16:00:00Z"), 1]);
  assert.deepEqual(when(at("2027-03-10T16:59:59Z")), [1, undefined, at("2027-03-10T17:00:00Z"), 1]);
  assert.deepEqual(when(at("2027-03-10T17:00:00Z")), [1, "2027-03-10", at("2027-03-11T15:00:00Z"), 1]);
  // Somebody else's show doesn't matter.
  assert.equal(plan({shows, unchecked: new Set([9])}).update.lastDay, "2027-03-10");
  // Where the clock is half an hour off, 12:33 PM is followed by 1:03 PM.
  const india = {timeZone: "Asia/Calcutta"};
  assert.equal(plan({shows, unchecked: new Set([2]), record: india, now: at("2027-03-10T06:03:00Z")}).update.nextAt, at("2027-03-10T07:00:00Z"));
  assert.equal(plan({shows, unchecked: new Set([2]), record: india, now: at("2027-03-10T07:03:00Z")}).update.lastDay, "2027-03-10");
});

test("what was sent is remembered for 60 days", () => {
  const sent = {"9-1-ready": NOW - 60 * DAY, "8-1-ready": NOW - 60 * DAY + 1};
  assert.deepEqual(Object.keys(plan({shows: [], record: {sent}}).update.sent), ["8-1-ready"]);
});

test("time zones have one known name, and anything else is refused", () => {
  for (const [name, known] of [["America/New_York", "America/New_York"], ["america/new_york", "America/New_York"],
    ["Asia/Kolkata", knownZone("Asia/Calcutta")], ["GMT", "UTC"], ["UTC", "UTC"], ["Etc/GMT+5", "Etc/GMT+5"]]) {
    assert.equal(knownZone(name), known, name);
  }
  for (const name of ["Mars/Base", "+05:30", "+0530", "-08", "", null, 5, "a".repeat(65), "America/New_York ", {}]) assert.equal(knownZone(name), null);
});

test("the end of a day is local midnight, also when the clocks change", () => {
  assert.equal(endOfDay("2027-03-10", NEW_YORK), at("2027-03-11T05:00:00Z"));
  assert.equal(endOfDay("2027-03-14", NEW_YORK), at("2027-03-15T04:00:00Z"));
  assert.equal(endOfDay("2027-03-13", NEW_YORK), at("2027-03-14T05:00:00Z"));
  assert.equal(endOfDay("2027-03-10", "Pacific/Honolulu"), at("2027-03-11T10:00:00Z"));
  assert.equal(endOfDay("2027-03-10", "Asia/Tokyo"), at("2027-03-10T15:00:00Z"));
});

test("a phone's next 10 AM only moves for a new phone or a new time zone", () => {
  const schedule = (from, timeZone, stamp) => scheduleFor({from, timeZone, now: at(stamp)});
  const known = {timeZone: NEW_YORK, lastDay: "2027-03-09", nextAt: at("2027-03-10T15:00:00Z")};
  // Opened at 10:01, before the run at 10:03.
  assert.equal(schedule(known, NEW_YORK, "2027-03-10T15:01:00Z").nextAt, known.nextAt);
  assert.equal(schedule(undefined, NEW_YORK, "2027-03-10T14:59:00Z").nextAt, at("2027-03-10T15:00:00Z"));
  assert.equal(schedule(undefined, NEW_YORK, "2027-03-10T15:01:00Z").nextAt, at("2027-03-11T15:00:00Z"));
  // Chicago at 9:30 AM flies to New York, where it's 11:30 AM on landing: due now.
  const chicago = {timeZone: "America/Chicago", lastDay: "2027-03-09", nextAt: at("2027-03-10T16:00:00Z")};
  assert.equal(schedule(chicago, NEW_YORK, "2027-03-10T16:30:00Z").nextAt, at("2027-03-10T16:30:00Z"));
  // After 1 PM it waits for tomorrow, and so does a day that was already handled.
  assert.equal(schedule(chicago, NEW_YORK, "2027-03-10T18:00:00Z").nextAt, at("2027-03-11T15:00:00Z"));
  assert.equal(schedule({...chicago, lastDay: "2027-03-10"}, NEW_YORK, "2027-03-10T16:30:00Z").nextAt, at("2027-03-11T15:00:00Z"));
  // Tokyo is a day ahead, so going back to Hawaii gives the same date again.
  const tokyo = {timeZone: "Asia/Tokyo", lastDay: "2027-03-11", nextAt: at("2027-03-12T01:00:00Z")};
  assert.equal(schedule(tokyo, "Pacific/Honolulu", "2027-03-11T04:00:00Z").nextAt, tenAM("2027-03-12", "Pacific/Honolulu"));
  // Two moves in one day end where they started.
  const moved = schedule(known, "America/Los_Angeles", "2027-03-10T14:00:00Z");
  assert.equal(moved.nextAt, at("2027-03-10T18:00:00Z"));
  assert.equal(schedule({...moved, timeZone: "America/Los_Angeles"}, NEW_YORK, "2027-03-10T14:30:00Z").nextAt, known.nextAt);
});

test("an account is out when it's gone, disabled or was signed out everywhere since", () => {
  const user = {disabled: false, tokensValidAfterTime: "Wed, 10 Mar 2027 12:00:00 GMT"};
  const second = at("2027-03-10T12:00:00Z") / 1000;
  assert.deepEqual([second - 1, second, second + 1].map(authTime => stillSignedIn(user, authTime)), [false, true, true]);
  assert.equal(stillSignedIn({...user, disabled: true}, second), false);
  assert.equal(stillSignedIn(undefined, second), false);
  assert.equal(stillSignedIn({disabled: false}, second), true);
  // A time that can't be read is never a yes.
  assert.equal(stillSignedIn(user, undefined), false);
  assert.equal(stillSignedIn({...user, tokensValidAfterTime: "soon"}, second), false);
});

test("only shows saved since the last call are looked up, unless the rest of the list changed", () => {
  const {createHash} = require("node:crypto");
  const listHash = createHash("sha256").update("1,2,10").digest("hex");
  const before = {openedAt: 100, listHash};
  const list = [[10, 5], [2, 100], [1, 7]];
  assert.deepEqual(unseenShows(list, before), []);
  assert.deepEqual(unseenShows([[4, 101], ...list], before), [4]);
  assert.deepEqual(unseenShows([[4, 99], ...list], before), [4, 10, 2, 1]);
  assert.deepEqual(unseenShows(list.slice(1), before), [2, 1]);
  assert.deepEqual(unseenShows(list, undefined), [10, 2, 1]);
  assert.deepEqual(unseenShows(list, {openedAt: 100, listHash: null}), [10, 2, 1]);
});

test("an alert reaches Google as agreed with the app", async () => {
  const messages = [];
  const sender = createAlertSender({messaging: () => ({send: async message => { messages.push(message); return "id"; }})});
  assert.deepEqual(await sender.send({registration: "phone", to: "0123456789abcdef", id: "7-3-ready", thread: "7", title: "Harbor Nine is ready to binge!",
    body: "Check out all the episodes from season 3.", data: {kind: "ready", show: "7", season: "3"}, expiresAt: at("2027-03-11T05:00:00Z")}),
  {ok: true});
  assert.deepEqual(messages, [{token: "phone",
    notification: {title: "Harbor Nine is ready to binge!", body: "Check out all the episodes from season 3."},
    data: {kind: "ready", show: "7", season: "3", to: "0123456789abcdef"},
    apns: {headers: {"apns-push-type": "alert", "apns-priority": "10", "apns-collapse-id": "7-3-ready",
      "apns-expiration": "1804741200"}, payload: {aps: {sound: "default", "thread-id": "7"}}}}]);
});

test("each answer from Google is told apart, and nothing but a fixed code comes back", async () => {
  const answer = async (code, message = "secret detail") => {
    const sender = createAlertSender({messaging: () => ({send: async () => { throw Object.assign(new Error(message), {code}); }})});
    return sender.send({registration: "phone", to: "t", id: "i", title: "a", body: "b", data: {}, expiresAt: 0});
  };
  const kinds = {
    gone: ["registration-token-not-registered", "invalid-registration-token"],
    wrong_sender: ["mismatched-credential"],
    temporary: ["server-unavailable", "message-rate-exceeded", "device-message-rate-exceeded"],
    refused: ["third-party-auth-error", "authentication-error"],
    unknown: ["unknown-error", "internal-error", "payload-size-limit-exceeded", "invalid-argument"],
  };
  for (const [kind, codes] of Object.entries(kinds)) {
    for (const code of codes) assert.deepEqual(await answer("messaging/" + code), {ok: false, kind, code: "messaging/" + code});
  }
  assert.equal((await answer("app/network-timeout")).kind, "unknown");
  assert.equal((await answer("messaging/invalid-argument", "The registration token is not a valid FCM registration token")).kind, "gone");
  for (const code of [undefined, 13, "token abc", "messaging/ABC 1"]) assert.deepEqual(await answer(code), {ok: false, kind: "unknown", code: "unknown"});
  const broken = createAlertSender({messaging: () => { throw new Error("no app"); }});
  assert.equal((await broken.send({data: {}, expiresAt: 0})).kind, "unknown");
});

test("without a connection an alert can be tried again, and after a broken one it can't", async t => {
  // The SDK's own client, because only its error's text says what happened.
  const {HttpClient} = require("../node_modules/firebase-admin/lib/utils/api-request");
  const client = new HttpClient(null);
  const sendTo = url => createAlertSender({messaging: () => ({send: () => client.send({method: "POST", url, data: {}})})})
      .send({data: {}, expiresAt: 0});
  const server = createServer(socket => socket.on("data", () => socket.destroy()));
  t.after(() => server.close());
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  const url = `http://127.0.0.1:${server.address().port}/`;
  assert.deepEqual(await sendTo(url), {ok: false, kind: "unknown", code: "app/network-error"});
  await new Promise(resolve => server.close(resolve));
  assert.deepEqual(await sendTo(url), {ok: false, kind: "temporary", code: "app/network-error"});
  for (const [reason, kind] of [["ENOTFOUND", "temporary"], ["EAI_AGAIN", "temporary"], ["ECONNRESET", "unknown"], ["EPIPE", "unknown"],
    ["undefined", "unknown"]]) {
    const error = Object.assign(new Error(`Error while making request: failed. Error code: ${reason}`), {code: "app/network-error"});
    const sender = createAlertSender({messaging: () => ({send: async () => { throw error; }})});
    assert.equal((await sender.send({data: {}, expiresAt: 0})).kind, kind, reason);
  }
});
