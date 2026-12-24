"use strict";

// The hourly run against the local Firestore emulator, with a sender that only
// keeps what it is given.

const assert = require("node:assert/strict");
const {randomBytes} = require("node:crypto");
const test = require("node:test");
const {Firestore} = require("firebase-admin/firestore");
const {DEVICES, LIMITS} = require("../season-alerts-devices");
const {ALERT_SHOWS, CONTROL, SWITCH} = require("../season-alerts-store");
const {deletionHarness, onCall} = require("./account-deletion-fixture.cjs");
const {HOUR, DAY, at} = require("./season-alerts-fixture.cjs");
const {phoneHarness, bearer, failure, keyOf, textOf, MORNING, NEW_YORK} = require("./season-alerts-phones-fixture.cjs");

const offline = /^127\.0\.0\.1:\d+$/.test(process.env.FIRESTORE_EMULATOR_HOST ?? "");
const YESTERDAY = MORNING - 20 * HOUR;
const TOMORROW = "2027-03-11";
const STARTS = "Harbor Nine | Season 3 starts tomorrow.";
const STARTS_ID = "7-3-starts-" + TOMORROW;
const TEMPORARY = {ok: false, kind: "temporary", code: "messaging/server-unavailable"};
const fail = (kind, code = "messaging/unknown-error") => ({ok: false, kind, code});

test("the hourly run against the local Firestore emulator", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const databases = [];
  t.after(() => Promise.all(databases.map(db => db.terminate())));
  /** Alerts are on, and Harbor Nine (7) starts tomorrow. The clock is at yesterday afternoon. */
  const fresh = async ({show = true, ...options} = {}) => {
    const db = new Firestore({projectId: "demo-run-" + randomBytes(5).toString("hex")});
    databases.push(db);
    const h = phoneHarness(db, {start: YESTERDAY, ...options});
    await h.turnOn();
    if (show) {
      h.clock.now = MORNING;
      await h.startsOn(7, TOMORROW);
      h.clock.now = YESTERDAY;
    }
    return h;
  };
  const texts = sent => sent.map(textOf).sort();
  const phones = async h => (await h.db.collection(DEVICES).get()).size;
  // Many guests at once, written directly because the endpoint limits new records.
  const crowd = async (h, count, more = {}, name = "crowd") => {
    const first = "model-" + name;
    assert.equal((await h.set(first, {shows: {7: 1}})).code, 200);
    const model = await h.record(first);
    await h.remove(first);
    const batch = h.db.batch();
    for (let i = 0; i < count; i++) batch.set(h.ref(name + "-" + i), {...model, registration: name + "-" + i, ...more});
    await batch.commit();
  };

  await t.test("a guest and an account each get their alert at 10 AM, once", async () => {
    const h = await fresh();
    await h.set("guest-phone", {shows: {7: 1}});
    await h.set("ana-phone", {uid: "ana", shows: {7: 1}});
    await h.saveToLibrary("ana", {7: 1});
    // Saved by nobody here, so nobody hears about it.
    await h.set("other-phone", {uid: "guest-2", guest: true, shows: {8: 1}});
    assert.deepEqual((await h.run({now: MORNING - HOUR})).sent, []);
    const {sent, report} = await h.run({now: MORNING});
    assert.deepEqual(texts(sent), [STARTS, STARTS]);
    assert.deepEqual(sent.map(({registration}) => registration).sort(), ["registration-ana-phone", "registration-guest-phone"]);
    const alert = sent.find(({registration}) => registration === "registration-guest-phone");
    assert.deepEqual([alert.id, alert.to, alert.data, alert.expiresAt], [STARTS_ID, h.ref("guest-phone").id.slice(0, 16),
      {kind: "starts", show: "7", season: "3"}, at("2027-03-11T05:00:00Z")]);
    assert.deepEqual([report.level, report.fields.phones, report.fields.sent, report.fields.reasons], ["info", 3, 2, []]);
    const record = await h.record("guest-phone");
    assert.deepEqual([record.lastDay, record.nextAt, record.sent], ["2027-03-10", at("2027-03-11T15:00:00Z"), {[STARTS_ID]: MORNING}]);
    for (const hours of [1, 2, 24]) assert.deepEqual((await h.run({now: MORNING + hours * HOUR})).sent, [], hours + " hours later");
  });

  await t.test("opened at 10:01, and signed in at 10:01, both keep that morning's alert", async () => {
    for (const change of [{}, {uid: "ana", replaces: keyOf("phone"), phone: "signed-in"}]) {
      const h = await fresh();
      await h.set("phone", {shows: {7: 1}});
      await h.saveToLibrary("ana", {7: 1});
      h.clock.now = MORNING - 2 * 60_000;
      const {phone = "phone", ...fields} = change;
      await h.set(phone, {shows: {7: 1}, registration: "registration-phone", ...fields});
      assert.deepEqual(texts((await h.run({now: MORNING})).sent), [STARTS]);
      // Signing in after the alert doesn't bring it back.
      h.clock.now = MORNING + 60_000;
      await h.set("later", {uid: "ana", shows: {7: 1}, registration: "registration-phone", replaces: keyOf(phone)});
      assert.deepEqual((await h.run({now: MORNING + HOUR})).sent, []);
    }
  });

  await t.test("turned on at 7 AM on a ready day it is sent, and turned on at 11 AM it isn't", async () => {
    const h = await fresh({show: false, start: MORNING - 3 * HOUR});
    await h.endedOn(5, "2027-03-09", "Tin Comet");
    await h.set("early", {shows: {5: 1}});
    assert.deepEqual(texts((await h.run({now: MORNING})).sent), ["Tin Comet is ready to binge! | Check out all the episodes from season 3."]);
    h.clock.now = MORNING + HOUR;
    await h.set("late", {uid: "guest-2", guest: true, shows: {5: 1}});
    await h.shows.saveCheck(5, {checkedAt: MORNING + DAY - HOUR});
    const next = await h.run({now: MORNING + DAY});
    assert.deepEqual([next.sent, next.report.fields.unchecked, next.report.fields.phones], [[], 0, 2]);
  });

  await t.test("four shows make two names and one alert for the others", async () => {
    const h = await fresh({show: false});
    h.clock.now = MORNING;
    await h.startsOn(1, TOMORROW, "Delta");
    await h.allOn(2, TOMORROW, "Alpha");
    await h.startsOn(3, TOMORROW, "Charlie");
    await h.endedOn(4, "2027-03-09", "Zulu");
    h.clock.now = YESTERDAY;
    await h.set("phone", {shows: {1: 1, 2: 1, 3: 1, 4: 1}});
    const {sent} = await h.run({now: MORNING});
    // One at a time, so the last one is on top on the phone.
    assert.deepEqual(sent.map(textOf), ["Bingeable | Several shows you follow have updates!",
      "Alpha | All of season 2 arrives tomorrow.", "Zulu is ready to binge! | Check out all the episodes from season 3."]);
    assert.deepEqual(sent.map(({thread}) => thread), ["several", "2", "4"]);
    assert.deepEqual([sent[0].id, sent[0].data], ["several-2027-03-10", {kind: "several", shows: "3,1"}]);
    assert.equal(Object.keys((await h.record("phone")).sent).length, 4);
  });

  await t.test("a crash before the claim sends later, and after the claim never twice", async () => {
    const h = await fresh();
    await h.set("phone", {shows: {7: 1}});
    const {claim} = h.devices;
    h.devices.claim = async () => { throw failure(14); };
    const {sent, report} = await h.run({now: MORNING});
    assert.deepEqual([sent, report.level, report.fields.failures], [[], "error", {14: 1}]);
    h.devices.claim = claim;
    assert.deepEqual(texts((await h.run({now: MORNING + HOUR})).sent), [STARTS]);

    const crashed = await fresh();
    await crashed.set("phone", {shows: {7: 1}});
    crashed.sender.beforeSend = async () => { throw new Error("the function stopped"); };
    assert.deepEqual((await crashed.run({now: MORNING})).sent, []);
    crashed.sender.beforeSend = async () => {};
    assert.deepEqual((await crashed.run({now: MORNING + HOUR})).sent, []);
  });

  await t.test("a claim whose answer got lost is still sent once, and an outdated one isn't made", async () => {
    const h = await fresh();
    await h.set("phone", {shows: {7: 1}});
    const seen = await h.record("phone");
    const claim = () => h.devices.claim({id: h.ref("phone").id, seen, claim: "x", now: MORNING, decide: () => ({update: {lastDay: "x"}})});
    await h.ref("phone").update({timeZone: "America/Chicago"});
    assert.equal(await claim(), null);
    assert.equal((await h.record("phone")).claim, null);
    await h.ref("phone").update({timeZone: NEW_YORK});
    onCall(h.db, "runTransaction", 1, async original => {
      await original();
      throw failure(14);
    });
    assert.deepEqual(texts((await h.run({now: MORNING})).sent), [STARTS]);
    assert.deepEqual((await h.run({now: MORNING + HOUR})).sent, []);
  });

  await t.test("two runs at once send everything once", async () => {
    const h = await fresh();
    await crowd(h, 60);
    // Every tenth phone fails the first time, and only those are left for the next hour.
    const failed = new Set();
    h.sender.answerFor = ({registration}) => {
      if (!registration.endsWith("0") || failed.has(registration)) return null;
      failed.add(registration);
      return fail("refused");
    };
    h.clock.now = MORNING;
    await Promise.all([h.run(), h.run()]);
    assert.deepEqual([h.sender.sent.length, failed.size], [54, 6]);
    h.clock.now += HOUR;
    await Promise.all([h.run(), h.run()]);
    assert.equal(h.sender.sent.length, 60);
    assert.equal(new Set(h.sender.sent.map(({registration}) => registration)).size, 60);
  });

  await t.test("bad records come first and all fifty good ones still get their alert", async () => {
    const h = await fresh();
    await crowd(h, 50);
    const bad = {timeZone: "Mars/Base", purgeAt: new Date(MORNING + DAY), registration: "x", nextAt: 1, lastDay: null, createdAt: 1, sent: {}};
    const records = {zone: bad, empty: {nextAt: 2}, account: {...bad, uid: "u".repeat(200), nextAt: 3}, shows: {...bad, timeZone: NEW_YORK, shows: 5, nextAt: 4}};
    for (const [name, data] of Object.entries(records)) await h.ref(name).set(data);
    h.sender.answerFor = ({registration}) => (registration === "crowd-0" ? fail("refused", "messaging/third-party-auth-error") : null);
    const {sent, report} = await h.run({now: MORNING});
    assert.equal(sent.length, 49);
    assert.equal(report.fields.phones, 54);
    assert.deepEqual(report.fields.reasons, ["key_refused", "phones_failed"]);
    assert.equal(report.fields.stopped, null);
  });

  await t.test("more phones than one batch, and the switch is read before each", async () => {
    const h = await fresh();
    await crowd(h, 130);
    let reads = 0;
    const {readSwitch} = h.shows;
    h.shows.readSwitch = async () => {
      if (++reads === 2) await h.db.doc(SWITCH).set({enabled: false});
      return readSwitch();
    };
    const {sent, report} = await h.run({now: MORNING});
    assert.deepEqual([sent.length, report.fields.stopped, report.level], [100, "off", "info"]);
    h.shows.readSwitch = readSwitch;
    assert.deepEqual((await h.run({now: MORNING + HOUR})).sent, []);
    await h.turnOn();
    assert.equal((await h.run({now: MORNING + HOUR})).sent.length, 30);
  });

  await t.test("off, unreadable or blocked: nothing goes out", async () => {
    const h = await fresh();
    await h.set("phone", {shows: {7: 1}});
    await h.turnOn({blockedShows: ["x"]});
    const broken = await h.run({now: MORNING});
    assert.deepEqual([broken.sent, broken.report.level, broken.report.fields.reasons], [[], "warn", ["switch_invalid"]]);
    await h.turnOn({blockedShows: [7]});
    assert.deepEqual((await h.run({now: MORNING + HOUR})).sent, []);
    assert.equal((await h.record("phone")).lastDay, "2027-03-10");
  });

  await t.test("a temporary failure is tried again an hour later, and only that alert", async () => {
    const h = await fresh();
    h.clock.now = MORNING;
    await h.startsOn(8, TOMORROW, "Tin Comet");
    h.clock.now = YESTERDAY;
    await h.set("phone", {shows: {7: 1, 8: 1}});
    h.sender.answerFor = ({title}) => (title === "Harbor Nine" ? TEMPORARY : null);
    const {sent, report} = await h.run({now: MORNING});
    h.sender.answerFor = () => null;
    assert.deepEqual([texts(sent), report.fields.retried, report.fields.unsent], [["Tin Comet | Season 3 starts tomorrow."], 1, 0]);
    const record = await h.record("phone");
    assert.deepEqual([Object.keys(record.sent), record.lastDay, record.nextAt, record.morning],
        [["8-3-starts-" + TOMORROW], null, at("2027-03-10T16:00:00Z"), {day: "2027-03-10", count: 1}]);
    assert.deepEqual(texts((await h.run({now: MORNING + HOUR})).sent), [STARTS]);
    assert.equal((await h.record("phone")).lastDay, "2027-03-10");
  });

  await t.test("tries end at 1 PM, and what never went out is reported", async () => {
    for (const answer of [TEMPORARY, fail("refused"), fail("wrong_sender")]) {
      const h = await fresh();
      await h.set("phone", {shows: {7: 1}});
      h.sender.answerFor = () => answer;
      for (const hours of [0, 1, 2, 3, 4]) await h.run({now: MORNING + hours * HOUR});
      assert.equal(h.sender.tried.length, 3, answer.kind);
      // One phone is enough to call it a failure when nothing else got through.
      const reports = h.logs.filter(({level}) => level === "error").map(({fields}) => [fields.stopped, fields.retried, fields.unsent]);
      assert.deepEqual(reports, [["sends_failing", 1, 0], ["sends_failing", 1, 0], ["sends_failing", 0, 1]], answer.kind);
      // Not sent, so the day itself still counts.
      h.sender.answerFor = () => null;
      h.clock.now = MORNING + DAY;
      await h.shows.saveCheck(7, {checkedAt: MORNING + DAY - 60_000});
      assert.deepEqual(texts((await h.run()).sent), ["Harbor Nine | Season 3 starts today."], answer.kind);
    }
  });

  await t.test("after the last try, every show that was left out is counted", async () => {
    const h = await fresh({show: false});
    h.clock.now = MORNING;
    for (const id of [1, 2, 3, 4]) await h.startsOn(id, TOMORROW, "Show " + id);
    h.clock.now = YESTERDAY;
    await h.set("phone", {shows: {1: 1, 2: 1, 3: 1, 4: 1}});
    h.sender.answerFor = () => fail("refused");
    const counts = [];
    for (const hours of [0, 1, 2]) {
      const {fields} = (await h.run({now: MORNING + hours * HOUR})).report;
      counts.push([fields.retried, fields.unsent]);
    }
    // Three alerts, and the first stands for two shows.
    assert.deepEqual(counts, [[3, 0], [3, 0], [0, 4]]);
  });

  await t.test("without a clear answer an alert isn't sent again", async () => {
    const h = await fresh();
    await h.set("phone", {shows: {7: 1}});
    h.sender.answers = [fail("unknown", "app/network-timeout")];
    const {report} = await h.run({now: MORNING});
    assert.deepEqual([report.fields.retried, report.fields.reasons], [0, ["sends_failing", "phones_failed"]]);
    await h.run({now: MORNING + HOUR});
    assert.equal(h.sender.tried.length, 1);
  });

  await t.test("a morning never holds more than three alerts, also with retries and a late check", async () => {
    const h = await fresh({show: false});
    h.clock.now = MORNING;
    for (const [id, name] of ["Alpha", "Bravo", "Charlie", "Delta", "Echo"].entries()) await h.startsOn(id + 1, TOMORROW, name);
    // Checked again only after the first run.
    await h.startsOn(6, TOMORROW, "Foxtrot");
    await h.shows.saveCheck(6, {checkedAt: MORNING - 25 * HOUR});
    h.clock.now = YESTERDAY;
    await h.set("phone", {shows: {1: 1, 2: 1, 3: 1, 4: 1, 5: 1, 6: 1}});
    const several = "Bingeable | Several shows you follow have updates!";
    // The alert that stands for the others fails, then the second show's.
    h.sender.answers = [fail("refused"), TEMPORARY, {ok: true}];
    assert.deepEqual(texts((await h.run({now: MORNING})).sent), ["Alpha | Season 3 starts tomorrow."]);
    assert.deepEqual((await h.record("phone")).morning, {day: "2027-03-10", count: 1});
    await h.shows.saveCheck(6, {checkedAt: MORNING + 60_000});
    assert.deepEqual((await h.run({now: MORNING + HOUR})).sent.map(textOf), [several, "Bravo | Season 3 starts tomorrow."]);
    const {sent, morning, lastDay} = await h.record("phone");
    assert.deepEqual([Object.keys(sent).length, morning.count, lastDay], [6, 3, "2027-03-10"]);
    assert.deepEqual((await h.run({now: MORNING + 2 * HOUR})).sent, []);
  });

  await t.test("when only a named show fails, it comes alone an hour later and the general alert isn't repeated", async () => {
    const h = await fresh({show: false});
    h.clock.now = MORNING;
    for (const [id, name] of ["Alpha", "Bravo", "Charlie", "Delta"].entries()) await h.startsOn(id + 1, TOMORROW, name);
    h.clock.now = YESTERDAY;
    await h.set("phone", {shows: {1: 1, 2: 1, 3: 1, 4: 1}});
    h.sender.answers = [{ok: true}, {ok: true}, TEMPORARY];
    const {sent, report} = await h.run({now: MORNING});
    assert.deepEqual(sent.map(textOf), ["Bingeable | Several shows you follow have updates!", "Bravo | Season 3 starts tomorrow."]);
    assert.deepEqual([report.fields.retried, (await h.record("phone")).morning.count], [1, 2]);
    assert.deepEqual(texts((await h.run({now: MORNING + HOUR})).sent), ["Alpha | Season 3 starts tomorrow."]);
    assert.equal((await h.record("phone")).morning.count, 3);
    assert.deepEqual((await h.run({now: MORNING + 2 * HOUR})).sent, []);
  });

  await t.test("time runs out after the general alert: it stays recorded, and the named ones count as unsent", async () => {
    const h = await fresh({show: false});
    h.clock.now = MORNING;
    for (const [id, name] of ["Alpha", "Bravo", "Charlie", "Delta"].entries()) await h.startsOn(id + 1, TOMORROW, name);
    h.clock.now = YESTERDAY;
    await h.set("phone", {shows: {1: 1, 2: 1, 3: 1, 4: 1}});
    const lastMinute = at("2027-03-10T17:59:00Z");
    h.sender.beforeSend = async () => { h.clock.now += 2 * 60_000; };
    const {sent, report} = await h.run({now: lastMinute});
    assert.deepEqual(sent.map(textOf), ["Bingeable | Several shows you follow have updates!"]);
    assert.deepEqual([report.fields.unsent, report.fields.retried], [2, 0]);
    assert.deepEqual(Object.keys((await h.record("phone")).sent).sort(), ["3-3-starts-" + TOMORROW, "4-3-starts-" + TOMORROW]);
  });

  await t.test("after a day without checks, what is ready goes out now and the rest an hour later", async () => {
    const h = await fresh({show: false, start: at("2027-03-08T20:00:00Z")});
    await h.endedOn(5, "2027-03-09", "Tin Comet");
    // The last check before the server went away, at 8:30 AM on March 10.
    await h.shows.saveCheck(5, {checkedAt: at("2027-03-10T13:30:00Z")});
    await h.set("guest-phone", {shows: {5: 1, 7: 1}});
    await h.set("ana-phone", {uid: "ana", shows: {5: 1}});
    await h.saveToLibrary("ana", {5: 1});
    const back = at("2027-03-11T15:03:00Z");
    h.clock.now = back;
    await h.startsOn(7, "2027-03-12");
    const first = await h.run({now: back});
    assert.deepEqual([texts(first.sent), first.report.fields.unchecked], [[STARTS], 1]);
    const record = await h.record("guest-phone");
    assert.deepEqual([record.lastDay, record.nextAt], [null, back + HOUR - 3 * 60_000]);
    await h.shows.saveCheck(5, {checkedAt: back + 5 * 60_000});
    const ready = "Tin Comet is ready to binge! | Check out all the episodes from season 3.";
    assert.deepEqual(texts((await h.run({now: back + HOUR})).sent), [ready, ready]);
    assert.deepEqual((await h.run({now: back + 2 * HOUR})).sent, []);
  });

  await t.test("a phone waiting for a check that moves west gets its next 10 AM there", async () => {
    const h = await fresh();
    h.clock.now = MORNING;
    await h.startsOn(8, TOMORROW, "Tin Comet");
    await h.shows.saveCheck(8, {checkedAt: MORNING - 25 * HOUR});
    h.clock.now = YESTERDAY;
    await h.set("phone", {shows: {7: 1, 8: 1}});
    assert.deepEqual(texts((await h.run({now: MORNING})).sent), [STARTS]);
    await h.shows.saveCheck(8, {checkedAt: MORNING + 60_000});
    h.clock.now = MORNING + 30 * 60_000;
    await h.set("phone", {shows: {7: 1, 8: 1}, timeZone: "America/Los_Angeles"});
    for (const hours of [1, 2]) assert.deepEqual((await h.run({now: MORNING + hours * HOUR})).sent, [], hours + " hours later");
    assert.deepEqual(texts((await h.run({now: MORNING + 3 * HOUR})).sent), ["Tin Comet | Season 3 starts tomorrow."]);
    assert.deepEqual((await h.run({now: MORNING + 4 * HOUR})).sent, []);
  });

  await t.test("an alert goes to the registration the phone has when it is claimed", async () => {
    const h = await fresh();
    await h.set("phone", {shows: {7: 1}});
    const {claim} = h.devices;
    h.devices.claim = async options => {
      await h.ref("phone").update({registration: "renewed"});
      return claim(options);
    };
    assert.deepEqual((await h.run({now: MORNING})).sent.map(({registration}) => registration), ["renewed"]);
  });

  await t.test("time runs out between the claim and the send", async () => {
    const h = await fresh();
    await h.set("phone", {shows: {7: 1}});
    const {claim} = h.devices;
    h.devices.claim = async options => {
      const plan = await claim(options);
      h.clock.now = at("2027-03-10T18:00:00Z");
      return plan;
    };
    const {report} = await h.run({now: at("2027-03-10T17:59:59Z")});
    assert.deepEqual([h.sender.tried.length, report.fields.unsent], [0, 1]);
    assert.deepEqual((await h.record("phone")).sent, {});
  });

  await t.test("an undo leaves a record alone once it changed hands", async () => {
    const h = await fresh();
    await h.set("phone", {shows: {7: 1}});
    h.sender.answers = [TEMPORARY];
    h.sender.beforeSend = async () => { await h.ref("phone").update({claim: "another run"}); };
    await h.run({now: MORNING});
    const record = await h.record("phone");
    assert.deepEqual([Object.keys(record.sent), record.lastDay], [[STARTS_ID], "2027-03-10"]);
  });

  await t.test("a phone that is gone is forgotten, unless it registered again meanwhile", async () => {
    const h = await fresh();
    await h.set("gone", {shows: {7: 1}});
    await h.set("renewed", {uid: "guest-2", guest: true, shows: {7: 1}});
    h.sender.answerFor = () => fail("gone", "messaging/registration-token-not-registered");
    h.sender.beforeSend = async ({registration}) => {
      if (registration === "registration-renewed") await h.ref("renewed").update({registration: "new"});
    };
    const {report} = await h.run({now: MORNING});
    assert.deepEqual([await h.record("gone"), (await h.record("renewed")).registration, report.fields.removed], [undefined, "new", 1]);
  });

  await t.test("a phone that registers again during a send gets the alerts that didn't go out", async () => {
    const h = await fresh();
    h.clock.now = MORNING;
    for (const id of [8, 9]) await h.startsOn(id, TOMORROW, "Show " + id);
    h.clock.now = YESTERDAY;
    await h.set("phone", {shows: {7: 1, 8: 1, 9: 1}});
    h.sender.beforeSend = async () => { if (h.sender.tried.length === 2) await h.ref("phone").update({registration: "new"}); };
    h.sender.answers = [{ok: true}, fail("gone", "messaging/registration-token-not-registered")];
    const {sent, report} = await h.run({now: MORNING});
    assert.deepEqual([texts(sent), report.fields.removed, report.fields.retried], [["Show 9 | Season 3 starts tomorrow."], 0, 2]);
    const next = (await h.run({now: MORNING + HOUR})).sent;
    assert.deepEqual(next.map(({registration, title}) => [registration, title]), [["new", "Show 8"], ["new", "Harbor Nine"]]);
    assert.deepEqual((await h.run({now: MORNING + 2 * HOUR})).sent, []);
  });

  await t.test("a wrong sender is forgotten only when other alerts get through", async () => {
    const alone = await fresh();
    alone.clock.now = MORNING;
    await alone.startsOn(8, TOMORROW, "Tin Comet");
    alone.clock.now = YESTERDAY;
    await alone.set("stranger", {shows: {7: 1, 8: 1}});
    alone.sender.answerFor = () => fail("wrong_sender", "messaging/mismatched-credential");
    await alone.run({now: MORNING});
    assert.deepEqual([await phones(alone), (await alone.record("stranger")).sent], [1, {}]);
    const h = await fresh();
    await h.set("stranger", {shows: {7: 1}});
    await h.set("fine", {uid: "guest-2", guest: true, shows: {7: 1}});
    h.sender.answerFor = ({registration}) => (registration === "registration-stranger" ? fail("wrong_sender") : null);
    const {sent} = await h.run({now: MORNING});
    assert.deepEqual([sent.length, await h.record("stranger")], [1, undefined]);
  });

  await t.test("a phone that can't be forgotten right now doesn't make it a bad run", async () => {
    const h = await fresh();
    await h.set("stranger", {shows: {7: 1}});
    await h.set("fine", {uid: "guest-2", guest: true, shows: {7: 1}});
    h.sender.answerFor = ({registration}) => (registration === "registration-stranger" ? fail("wrong_sender") : null);
    h.devices.forget = async () => { throw failure(14); };
    const {report} = await h.run({now: MORNING});
    assert.deepEqual([report.level, report.fields.stopped, report.fields.failures[14]], ["warn", null, 1]);
    assert.equal((await h.db.doc(CONTROL).get()).data().goodRunAt, MORNING);
  });

  await t.test("when nothing gets through the run has failed, and an hour later everybody gets their alert", async () => {
    for (const answer of [fail("wrong_sender", "messaging/mismatched-credential"), fail("refused", "messaging/third-party-auth-error"), TEMPORARY]) {
      const h = await fresh();
      await crowd(h, 300);
      h.sender.answerFor = () => answer;
      const {report} = await h.run({now: MORNING});
      assert.deepEqual([report.level, report.fields.stopped], ["error", "sends_failing"], answer.kind);
      const tried = h.sender.tried.length;
      // Only a "try later" stops it. A refusal may be about each phone, so everybody is tried.
      if (answer === TEMPORARY) assert.ok(tried >= 30 && tried < 40, String(tried));
      else assert.equal(tried, 300);
      assert.equal(await phones(h), 300);
      assert.equal((await h.db.doc(CONTROL).get()).data().goodRunAt, undefined);
      h.sender.answerFor = () => null;
      const {sent} = await h.run({now: MORNING + HOUR});
      assert.deepEqual([sent.length, new Set(sent.map(({registration}) => registration)).size], [300, 300], answer.kind);
    }
  });

  await t.test("hundreds of wrong senders or refused phones at the front don't keep five hundred others from their alerts", async () => {
    for (const [kind, count, removed] of [["wrong_sender", 200, 200], ["refused", 300, 0]]) {
      const h = await fresh();
      for (let i = 0; i < 5; i++) await crowd(h, 100, {}, "good" + i);
      await crowd(h, count, {nextAt: MORNING - 2 * HOUR}, "failing");
      h.sender.answerFor = ({registration}) => (registration.startsWith("failing") ? fail(kind) : null);
      const {sent, report} = await h.run({now: MORNING});
      assert.deepEqual([sent.length, report.level, report.fields.stopped, report.fields.failedPhones, report.fields.removed],
          [500, "warn", null, count, removed], kind);
      assert.equal((await h.db.doc(CONTROL).get()).data().goodRunAt, MORNING, kind);
    }
  });

  await t.test("unclear answers count too, and those alerts stay as they are", async () => {
    const h = await fresh();
    h.clock.now = MORNING;
    for (const id of [8, 9]) await h.startsOn(id, TOMORROW, "Show " + id);
    h.clock.now = YESTERDAY;
    await crowd(h, 60, {shows: {7: 1, 8: 1, 9: 1}});
    h.sender.answerFor = () => fail("unknown");
    assert.equal((await h.run({now: MORNING})).report.fields.stopped, "sends_failing");
    // It takes thirty phones, however many alerts each of them has.
    const tried = new Set(h.sender.tried.map(({registration}) => registration)).size;
    assert.ok(tried >= 30 && tried < 40, String(tried));
    h.sender.answerFor = () => null;
    assert.equal((await h.run({now: MORNING + HOUR})).sent.length, 3 * (60 - tried));
  });

  await t.test("failing phones at the front never keep the good ones from their alerts", async () => {
    // Twenty phones with three alerts each, then more failing phones than it takes to stop.
    for (const [failing, shows] of [[20, {7: 1, 8: 1, 9: 1}], [40, {7: 1}]]) {
      const h = await fresh();
      h.clock.now = MORNING;
      for (const id of [8, 9]) await h.startsOn(id, TOMORROW, "Show " + id);
      h.clock.now = YESTERDAY;
      await crowd(h, 50);
      await crowd(h, failing, {shows, nextAt: MORNING - 2 * HOUR}, "failing");
      h.sender.answerFor = ({registration}) => (registration.startsWith("failing") ? TEMPORARY : null);
      const {sent, report} = await h.run({now: MORNING});
      assert.deepEqual([sent.length, report.fields.stopped, report.fields.failedPhones, report.fields.retried],
          [50, null, failing, failing * Object.keys(shows).length]);
    }
  });

  await t.test("an account that is gone, disabled or was signed out everywhere gets nothing", async () => {
    const h = await fresh();
    const signedIn = 1_700_000_000;
    for (const uid of ["fine", "gone", "disabled", "reset", "reset-here"]) {
      await h.set(uid, {uid, shows: {7: 1}, authTime: signedIn});
      await h.saveToLibrary(uid, {7: 1});
    }
    h.auth.people.delete("gone");
    h.auth.people.get("disabled").disabled = true;
    for (const uid of ["reset", "reset-here"]) h.auth.people.get(uid).validAfter = signedIn + 100;
    // The iPhone that did the reset signs in again and sends its list at once.
    await h.set("reset-here", {uid: "reset-here", shows: {7: 1}, authTime: signedIn + 100});
    const {sent, report} = await h.run({now: MORNING});
    assert.deepEqual(sent.map(({registration}) => registration).sort(), ["registration-fine", "registration-reset-here"]);
    assert.deepEqual([await phones(h), report.fields.removed], [2, 3]);
  });

  await t.test("accounts that can't be looked up wait, and guests don't", async () => {
    const h = await fresh();
    await h.set("guest-phone", {shows: {7: 1}});
    await h.set("ana-phone", {uid: "ana", shows: {7: 1}});
    await h.saveToLibrary("ana", {7: 1});
    const {getUsers} = h.auth;
    h.auth.getUsers = async () => { throw failure("auth/internal-error"); };
    const first = await h.run({now: MORNING});
    assert.deepEqual([first.sent.length, first.report.fields.failures], [1, {"auth/internal-error": 1}]);
    h.auth.getUsers = getUsers;
    assert.deepEqual((await h.run({now: MORNING + HOUR})).sent.map(({registration}) => registration), ["registration-ana-phone"]);
  });

  await t.test("phones that fail before the send count when nothing gets through", async () => {
    const breaks = {accounts: h => [h.auth, "getUsers"], library: h => [h.devices, "savedShows"], claim: h => [h.devices, "claim"]};
    for (const [step, broken] of Object.entries(breaks)) {
      const h = await fresh();
      for (const uid of ["ana", "ben"]) {
        await h.set(uid, {uid, shows: {7: 1}});
        await h.saveToLibrary(uid, {7: 1});
      }
      const [target, method] = broken(h);
      const original = target[method];
      target[method] = async () => { throw failure(14); };
      const {sent, report} = await h.run({now: MORNING});
      assert.deepEqual([sent, report.level, report.fields.stopped, report.fields.failedPhones], [[], "error", "sends_failing", 2], step);
      assert.equal((await h.db.doc(CONTROL).get()).data().goodRunAt, undefined, step);
      target[method] = original;
      assert.equal((await h.run({now: MORNING + HOUR})).sent.length, 2, step);
      assert.equal((await h.db.doc(CONTROL).get()).data().goodRunAt, MORNING + HOUR, step);
    }
  });

  await t.test("a phone that is gone isn't a failure, also when it is the only one", async () => {
    const h = await fresh();
    await h.set("phone", {shows: {7: 1}});
    h.sender.answerFor = () => fail("gone", "messaging/registration-token-not-registered");
    const {report} = await h.run({now: MORNING});
    assert.deepEqual([report.level, report.fields.stopped, report.fields.removed], ["warn", null, 1]);
    assert.equal((await h.db.doc(CONTROL).get()).data().goodRunAt, MORNING);
  });

  await t.test("a show removed from the library, and a phone that was turned off, get nothing", async () => {
    const h = await fresh();
    await h.set("ana-phone", {uid: "ana", shows: {7: 1}});
    await h.set("guest-phone", {shows: {7: 1}});
    await h.set("guest-phone", {shows: {}});
    await h.set("off", {uid: "guest-2", guest: true, shows: {7: 1}});
    await h.remove("off");
    assert.deepEqual((await h.run({now: MORNING})).sent, []);
  });

  await t.test("an expired record is dropped instead of used", async () => {
    const h = await fresh();
    await h.set("phone", {shows: {7: 1}});
    await h.ref("phone").update({purgeAt: new Date(MORNING)});
    assert.deepEqual((await h.run({now: MORNING})).sent, []);
    assert.equal(await phones(h), 0);
  });

  await t.test("a zone change at 11:30 AM sends at the next run, once", async () => {
    const h = await fresh();
    await h.set("phone", {shows: {7: 1}, timeZone: "America/Los_Angeles"});
    h.clock.now = at("2027-03-10T16:30:00Z");
    await h.set("phone", {shows: {7: 1}, timeZone: NEW_YORK});
    assert.deepEqual(texts((await h.run({now: at("2027-03-10T17:03:00Z")})).sent), [STARTS]);
    h.clock.now += 60_000;
    await h.set("phone", {shows: {7: 1}, timeZone: "America/Los_Angeles"});
    assert.deepEqual((await h.run({now: at("2027-03-10T18:03:00Z")})).sent, []);
  });

  await t.test("after hours without a run, a morning that passed is reported and the next one is right", async () => {
    const h = await fresh();
    await h.set("phone", {shows: {7: 1}});
    await h.run({now: MORNING - HOUR});
    const {sent, report} = await h.run({now: MORNING + 5 * HOUR});
    assert.deepEqual([sent, report.fields.unsent, report.fields.reasons], [[], 1, ["no_recent_success", "due_but_unsent"]]);
    assert.equal((await h.record("phone")).nextAt, at("2027-03-11T15:00:00Z"));
    assert.deepEqual((await h.run({now: MORNING + 6 * HOUR})).report.fields.reasons, []);
  });

  await t.test("being switched off for a day isn't reported as a missing run", async () => {
    const h = await fresh();
    await h.run({now: MORNING - DAY});
    await h.db.doc(SWITCH).set({enabled: false});
    for (let hours = 22; hours > 0; hours -= 2) await h.run({now: MORNING - hours * HOUR});
    await h.turnOn();
    assert.deepEqual((await h.run({now: MORNING})).report.fields.reasons, []);
  });

  await t.test("a show whose check is too old is counted, not sent", async () => {
    const h = await fresh();
    await h.set("phone", {shows: {7: 1}});
    await h.shows.saveCheck(7, {checkedAt: MORNING - 25 * HOUR});
    const {sent, report} = await h.run({now: MORNING});
    assert.deepEqual([sent, report.fields.unchecked, report.fields.reasons], [[], 1, ["due_but_unsent"]]);
  });

  await t.test("a run out of time leaves the rest, and still checks shows with TMDB", async () => {
    const h = await fresh();
    await crowd(h, 130);
    // Time runs out in the middle of the first batch.
    h.sender.beforeSend = async () => { if (h.sender.tried.length === 40) h.clock.now = MORNING + 18 * 60_000; };
    const deadlines = [];
    const {sent, report} = await h.run({now: MORNING, checkShows: async deadline => { deadlines.push(deadline); }});
    assert.ok(sent.length >= 40 && sent.length < 50, String(sent.length));
    assert.equal(report.fields.stopped, "deadline");
    assert.deepEqual(deadlines, [MORNING + 24 * 60_000]);
    assert.equal((await h.db.doc(CONTROL).get()).data().goodRunAt, undefined);
    assert.equal((await h.run({now: MORNING + HOUR})).sent.length, 130 - sent.length);
  });

  await t.test("the weekly pass runs once a week, after everything else", async () => {
    const h = await fresh();
    await h.set("phone", {shows: {7: 1}});
    await h.shows.follow([99], {now: YESTERDAY - 2 * DAY});
    const order = [];
    const passes = () => h.logs.filter(({message}) => message === "Season alert list updated").length;
    await h.run({now: MORNING, checkShows: async () => { order.push(passes()); }});
    assert.deepEqual([order, passes()], [[0], 1]);
    assert.deepEqual((await h.db.collection(ALERT_SHOWS).get()).docs.map(({id}) => id), ["7"]);
    await h.run({now: MORNING + 6 * DAY});
    assert.equal(passes(), 1);
    await h.run({now: MORNING + 7 * DAY});
    assert.equal(passes(), 2);
    assert.equal((await h.db.doc(CONTROL).get()).data().sweptAt, MORNING + 7 * DAY);
  });

  await t.test("each step of deleting an account racing a send leaves no phone behind", async () => {
    const steps = {season_alerts: ["runTransaction", 1], usernames: ["runTransaction", 2], library: ["recursiveDelete", 1],
      profile: ["recursiveDelete", 2], resets: ["runTransaction", 3], usernames_again: ["runTransaction", 4],
      season_alerts_again: ["runTransaction", 5], document: ["recursiveDelete", 3], auth_user: ["deleteUser", 1]};
    for (const [step, [method, nth]] of Object.entries(steps)) {
      const h = await fresh();
      await h.set("phone", {uid: "ana", shows: {7: 1}});
      await h.saveToLibrary("ana", {7: 1});
      const own = new Firestore({projectId: h.db.projectId});
      databases.push(own);
      const deletion = deletionHarness({db: own, auth: h.auth, now: () => h.clock.now});
      h.clock.now = MORNING;
      let during;
      onCall(step === "auth_user" ? h.auth : own, method, nth, async original => {
        during = await Promise.all([h.run(), h.set("another", {uid: "ana", shows: {7: 1}})]);
        return original();
      });
      const res = await deletion.send(bearer("ana"));
      assert.deepEqual([res.code, during[0].sent, during[1].code], [200, [], 403], step);
      assert.equal(await phones(h), 0, step);
    }
  });

  await t.test("an alert sent just before the marker is written still leaves no phone behind", async () => {
    const h = await fresh();
    await h.set("phone", {uid: "ana", shows: {7: 1}});
    await h.saveToLibrary("ana", {7: 1});
    const {verifyIdToken} = h.auth;
    h.auth.verifyIdToken = async (...args) => {
      h.auth.verifyIdToken = verifyIdToken;
      const token = await verifyIdToken(...args);
      await Promise.all([h.run({now: MORNING}), h.set("another", {uid: "ana", shows: {7: 1}})]);
      return token;
    };
    assert.equal((await deletionHarness({db: h.db, auth: h.auth, now: () => h.clock.now}).send(bearer("ana"))).code, 200);
    assert.deepEqual([h.sender.sent.length, await phones(h)], [1, 0]);
  });

  await t.test("deleting an account drops all its phones and nobody else's", async () => {
    const h = await fresh();
    for (const phone of ["a", "b"]) await h.set(phone, {uid: "ana"});
    await h.set("ben", {uid: "ben"});
    await h.set("guest-phone");
    const owners = async () => (await h.db.collection(LIMITS).get()).docs.filter(({id}) => id.startsWith("owner-")).length;
    assert.equal(await owners(), 3);
    const deletion = deletionHarness({db: h.db, auth: h.auth, now: () => h.clock.now});
    assert.equal((await deletion.send(bearer("ana"))).code, 200);
    assert.deepEqual((await h.db.collection(DEVICES).get()).docs.map(doc => doc.data().uid ?? "guest").sort(), ["ben", "guest"]);
    assert.equal(deletion.logs.find(({message}) => message === "Account deletion finished").fields.season_alerts, 3);
    assert.equal(await owners(), 2);
  });

  await t.test("logs hold counts and fixed reasons only", async () => {
    const h = await fresh();
    await h.set("phone", {uid: "ana", shows: {7: 1}});
    await h.saveToLibrary("ana", {7: 1});
    h.sender.beforeSend = async alert => { throw Object.assign(new Error(JSON.stringify(alert)), {code: "ana " + alert.registration}); };
    await h.run({now: MORNING});
    const text = JSON.stringify(h.logs);
    assert.ok(text.includes('"unknown":1'));
    for (const secret of ["ana", "registration-", NEW_YORK, "Harbor", STARTS_ID, h.ref("phone").id]) assert.equal(text.includes(secret), false, secret);
  });
});
