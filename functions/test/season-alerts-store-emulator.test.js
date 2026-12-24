"use strict";

// The followed-shows store against the local Firestore emulator.
const assert = require("node:assert/strict");
const {randomBytes} = require("node:crypto");
const test = require("node:test");
const {Firestore} = require("firebase-admin/firestore");
const {createSeasonAlertsStore, ALERT_SHOWS, CONTROL, SWITCH, MAX_CHECKS_PER_HOUR, MAX_CHECKS_PER_DAY, THROTTLE_WAITS,
  OVERDUE_AFTER, SWEEP_ADDED, SWEEP_ADDED_PER_LIST} = require("../season-alerts-store");
const {readTMDBBreaker, tripTMDBBreaker} = require("../show-detail-store");
const {checkedFields} = require("../season-alerts-check");
const {HOUR, DAY, at, weekly, sameDay, tmdbShow} = require("./season-alerts-fixture.cjs");

const offline = /^127\.0\.0\.1:\d+$/.test(process.env.FIRESTORE_EMULATOR_HOST ?? "");
const NOW = at("2027-03-10T12:05:00Z");
const range = (from, count) => Array.from({length: count}, (_, i) => from + i);

test("Firestore has the index for due shows and leaves the season details out", () => {
  const {indexes, fieldOverrides} = require("../../firebase/firestore.indexes.json");
  assert.deepEqual(indexes.filter(index => index.collectionGroup === ALERT_SHOWS), [{collectionGroup: ALERT_SHOWS,
    queryScope: "COLLECTION", fields: [{fieldPath: "eventDay", order: "ASCENDING"}, {fieldPath: "nextCheckAt", order: "ASCENDING"}]}]);
  assert.deepEqual(fieldOverrides.filter(override => override.collectionGroup === ALERT_SHOWS),
    [{collectionGroup: ALERT_SHOWS, fieldPath: "tracked", indexes: []}]);
});

test("the followed-shows store against the local Firestore emulator", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const databases = [];
  t.after(() => Promise.all(databases.map(db => db.terminate())));
  const fresh = options => {
    const db = new Firestore({projectId: "demo-alerts-" + randomBytes(5).toString("hex")});
    databases.push(db);
    return {db, store: createSeasonAlertsStore(db, options)};
  };
  const show = (db, id) => db.collection(ALERT_SHOWS).doc(String(id));
  const followed = async db => (await db.collection(ALERT_SHOWS).get()).docs.map(doc => Number(doc.id)).sort((a, b) => a - b);

  await t.test("following adds missing shows once and keeps what is known about the others", async () => {
    const {db, store} = fresh();
    assert.deepEqual(await store.follow([5, 6, 5], {now: NOW}), {added: 2, refused: 0});
    assert.deepEqual((await show(db, 5).get()).data(), {showID: 5, addedAt: NOW, wantedAt: NOW, nextCheckAt: NOW,
      eventDay: "2027-03-13", days: []});
    await store.saveCheck(5, {name: "Harbor Nine", checkedAt: NOW, nextCheckAt: NOW + DAY});
    assert.deepEqual(await store.follow([5, 7], {now: NOW + HOUR}), {added: 1, refused: 0});
    const kept = (await show(db, 5).get()).data();
    assert.deepEqual([kept.name, kept.addedAt, kept.wantedAt, kept.nextCheckAt], ["Harbor Nine", NOW, NOW + HOUR, NOW + DAY]);
    for (const ids of [[0], ["5"], [10_000_001], [1.5], "5", null]) {
      await assert.rejects(store.follow(ids, {now: NOW}), TypeError);
    }
    assert.deepEqual(await followed(db), [5, 6, 7]);
  });

  await t.test("a full list takes shows from our catalog first and refuses the rest", async () => {
    const {db, store} = fresh({maxFollowed: 10});
    await store.follow(range(1, 7), {now: NOW});
    assert.deepEqual(await store.health({now: NOW}), {followed: 7, overdue: 0, nearLimit: true});
    for (const id of [104, 105]) await db.doc("shows/" + id).set({showID: id});
    // A show already followed takes no place.
    assert.deepEqual(await store.follow([1, 101, 102, 103, 104, 105], {now: NOW}), {added: 2, refused: 3});
    assert.deepEqual(await followed(db), [...range(1, 7), 104, 105]);
    assert.deepEqual(await store.follow([200], {now: NOW}), {added: 0, refused: 1});
  });

  await t.test("the last places are for shows in our catalog, also in the weekly pass", async () => {
    const {db, store} = fresh({maxFollowed: 10});
    for (const id of [104, 105, 106]) await db.doc("shows/" + id).set({showID: id});
    assert.deepEqual(await store.follow(range(1, 9), {now: NOW}), {added: 8, refused: 1});
    assert.deepEqual(await store.follow([200, 104], {now: NOW}), {added: 1, refused: 1});
    const readPage = async () => ({lists: [[...range(1, 8), 104], [201, 105, 106]], next: null});
    assert.deepEqual(await store.sweep({readPage, now: NOW}), {complete: true, added: 1, waiting: 2, removed: 0});
    assert.deepEqual((await followed(db)).filter(id => id > 8).length, 2);
    assert.equal((await followed(db)).includes(201), false);
  });

  await t.test("with one place left for others, a catalog show further down the list gets in first", async () => {
    const {db, store} = fresh({maxFollowed: 10});
    await db.doc("shows/104").set({showID: 104});
    await store.follow(range(1, 7), {now: NOW});
    assert.deepEqual(await store.follow([200, 104], {now: NOW}), {added: 1, refused: 1});
    assert.deepEqual(await followed(db), [...range(1, 7), 104]);
  });

  await t.test("a daily limit is for shows outside our catalog, also when the save is tried again", async () => {
    const {db, store} = fresh();
    const catalog = range(1000, 250);
    const batch = db.batch();
    for (const id of catalog) batch.set(db.doc("shows/" + id), {showID: id});
    await batch.commit();
    let used = 0;
    let attempts = 0;
    const limits = async () => ({room: 60 - used, take: (tx, count) => { taken = count; }});
    let taken = 0;
    const {runTransaction} = db;
    db.runTransaction = async (body, ...rest) => {
      // Every second transaction is lost after its work, and nothing of it is saved.
      if (++attempts % 2) return runTransaction.call(db, async tx => {
        await body(tx);
        throw Object.assign(new Error("lost"), {code: 10});
      }, {maxAttempts: 1});
      taken = 0;
      const result = await runTransaction.call(db, body, ...rest);
      used += taken;
      return result;
    };
    // More than one transaction's worth, with the others at the front.
    assert.deepEqual(await store.follow([...range(1, 70), ...catalog], {now: NOW, limits}), {added: 310, refused: 10});
    assert.equal(used, 60);
    assert.deepEqual(await followed(db), [...range(1, 60), ...catalog]);
    // The first transaction alone would fit, but the whole list doesn't.
    for (const doc of (await db.collection(ALERT_SHOWS).get()).docs) await doc.ref.delete();
    db.runTransaction = runTransaction;
    let counted = 0;
    const roomy = async () => ({room: 200 - counted, take: (tx, count) => { counted += count; }});
    assert.deepEqual(await store.follow([...catalog, ...range(1, 50)], {now: NOW, limits: roomy}), {added: 300, refused: 0});
    assert.equal(counted, 50);
  });

  await t.test("two calls at once around that limit don't take a place that is kept", async () => {
    for (let round = 0; round < 5; round++) {
      const {db, store} = fresh({maxFollowed: 10});
      await db.doc("shows/104").set({showID: 104});
      await store.follow(range(1, 7), {now: NOW});
      const results = await Promise.allSettled([[200], [201], [104]].map(ids => store.follow(ids, {now: NOW})));
      assert.ok(results.some(result => result.status === "fulfilled"));
      const ids = await followed(db);
      assert.ok(ids.filter(id => id !== 104).length <= 8, String(ids));
      // Once there is time, the one in our catalog always gets in.
      await store.follow([104], {now: NOW});
      assert.equal((await followed(db)).includes(104), true);
    }
  });

  await t.test("our catalog is only read when places are short", async () => {
    const {db, store} = fresh({maxFollowed: 10});
    const read = [];
    const {doc} = db;
    db.doc = path => { read.push(path); return doc.call(db, path); };
    const catalog = () => read.filter(path => path.startsWith("shows/")).length;
    await store.follow(range(1, 8), {now: NOW});
    await store.follow(range(1, 8), {now: NOW});
    assert.equal(catalog(), 0);
    await store.follow([9], {now: NOW});
    assert.ok(catalog() > 0);
  });

  await t.test("the warning starts at 60% of the limit, before any show is refused", async () => {
    const {store} = fresh({maxFollowed: 10});
    await store.follow(range(1, 5), {now: NOW});
    assert.equal((await store.health({now: NOW})).nearLimit, false);
    assert.deepEqual(await store.follow([6], {now: NOW}), {added: 1, refused: 0});
    assert.equal((await store.health({now: NOW})).nearLimit, true);
  });

  await t.test("two people following at once stay within the limit", async () => {
    const {db, store} = fresh({maxFollowed: 5});
    // The emulator can refuse one of two conflicting transactions for good.
    const results = await Promise.allSettled([store.follow(range(1, 4), {now: NOW}), store.follow(range(11, 4), {now: NOW})]);
    assert.ok(results.some(result => result.status === "fulfilled"));
    assert.ok((await followed(db)).length <= 4);
  });

  await t.test("due shows come closest event first, then by how long they have waited", async () => {
    const {db, store} = fresh();
    const rows = [[1, "9999-12-31", -9 * HOUR], [2, "2027-06-01", -DAY], [3, "2027-03-11", -HOUR], [4, "2027-03-09", 0],
      [5, "2027-03-11", -2 * HOUR], [6, "2027-03-10", 1]];
    for (const [showID, eventDay, wait] of rows) await show(db, showID).set({showID, eventDay, nextCheckAt: NOW + wait});
    const order = async limit => (await store.dueShows({now: NOW, limit})).map(record => record.showID);
    assert.deepEqual(await order(200), [4, 5, 3, 2, 1]);
    assert.deepEqual(await order(2), [4, 5]);
    // A new show comes after the next two days' events and before the rest.
    await store.follow([7], {now: NOW});
    assert.deepEqual(await order(200), [4, 5, 3, 7, 2, 1]);
    assert.equal((await store.health({now: NOW - HOUR + OVERDUE_AFTER})).overdue, 4);
  });

  // One run from its first request to its last. Returns what it was granted.
  const wholeRun = async (store, {used, throttled = false, now, end = now}) => {
    const {granted, reservation} = await store.startChecks({now});
    await store.finishChecks({reservation, used, throttled, now: end});
    return granted;
  };
  const counts = async db => {
    const {hour, day, throttles, waitUntil} = (await db.doc(CONTROL).get()).data();
    return {hour: hour.count, day: day.count, throttles, waitUntil};
  };

  await t.test("the hourly and daily allowances hold, and unused requests come back", async () => {
    const {store} = fresh();
    const first = await store.startChecks({now: NOW});
    assert.deepEqual([first.granted, first.reason], [MAX_CHECKS_PER_HOUR, null]);
    assert.deepEqual(await store.startChecks({now: NOW + 1}), {granted: 0, reason: "allowance"});
    await store.finishChecks({reservation: first.reservation, used: 50, throttled: false, now: NOW + 2});
    assert.equal((await store.startChecks({now: NOW + 3})).granted, 150);
    const midnight = at("2027-03-11T00:05:00Z");
    let granted = 0;
    for (let hour = 0; hour < 24; hour++) granted += (await store.startChecks({now: midnight + hour * HOUR})).granted;
    assert.equal(granted, MAX_CHECKS_PER_DAY);
    assert.equal((await store.startChecks({now: midnight + DAY})).granted, 200);
  });

  await t.test("finishing twice gives nothing back twice and counts one 429 once", async () => {
    const {db, store} = fresh();
    await wholeRun(store, {used: 100, now: NOW});
    const {granted, reservation} = await store.startChecks({now: NOW + 1});
    assert.equal(granted, 100);
    const finish = {reservation, used: 40, throttled: true, now: NOW + 2};
    await store.finishChecks(finish);
    const once = await counts(db);
    assert.deepEqual(once, {hour: 140, day: 140, throttles: 1, waitUntil: NOW + 2 + THROTTLE_WAITS[0]});
    await store.finishChecks({...finish, now: NOW + 3});
    assert.deepEqual(await counts(db), once);
    // An older run, or none, can't settle anything either.
    await store.finishChecks({reservation: undefined, used: 0, throttled: true, now: NOW + 4});
    assert.deepEqual(await counts(db), once);
  });

  await t.test("a commit whose answer is lost counts once", async () => {
    const {db, store} = fresh();
    const commit = db.runTransaction.bind(db);
    let lost = 0;
    const loseNextAnswer = () => {
      db.runTransaction = async (...args) => {
        await commit(...args);
        db.runTransaction = commit;
        lost++;
        throw Object.assign(new Error("answer lost"), {code: 14});
      };
    };
    loseNextAnswer();
    const {granted, reason, reservation} = await store.startChecks({now: NOW});
    assert.deepEqual([granted, reason], [200, null]);
    assert.equal((await counts(db)).hour, 200);
    loseNextAnswer();
    await store.finishChecks({reservation, used: 150, throttled: true, now: NOW});
    assert.equal(lost, 2);
    assert.deepEqual(await counts(db), {hour: 150, day: 150, throttles: 1, waitUntil: NOW + THROTTLE_WAITS[0]});
  });

  await t.test("a run that crosses into the next hour or day leaves the new one untouched", async () => {
    const {db, store} = fresh();
    const lateAt = at("2027-03-10T12:59:00Z");
    assert.equal(await wholeRun(store, {used: 50, now: lateAt, end: lateAt + 2 * 60_000}), 200);
    assert.equal((await counts(db)).day, 50);
    assert.equal(await wholeRun(store, {used: 200, now: lateAt + 3 * 60_000}), 200);
    assert.equal((await counts(db)).day, 250);
    const beforeMidnight = at("2027-03-10T23:59:00Z");
    await wholeRun(store, {used: 50, now: beforeMidnight, end: beforeMidnight + 2 * 60_000});
    assert.equal(await wholeRun(store, {used: 10, now: beforeMidnight + 3 * 60_000}), 200);
    assert.deepEqual(await counts(db), {hour: 10, day: 10, throttles: 0, waitUntil: undefined});
  });

  await t.test("a run that never finished keeps its requests counted, and the next hour goes on", async () => {
    const {db, store} = fresh();
    const lost = await store.startChecks({now: NOW});
    assert.equal((await store.startChecks({now: NOW + 60_000})).granted, 0);
    const {granted, reservation} = await store.startChecks({now: NOW + HOUR});
    assert.equal(granted, 200);
    // The lost run comes back after all, while the next one is under way.
    await store.finishChecks({reservation: lost.reservation, used: 0, throttled: false, now: NOW + HOUR + 1});
    assert.deepEqual([(await counts(db)).hour, (await counts(db)).day], [200, 400]);
    await store.finishChecks({reservation, used: 10, throttled: false, now: NOW + HOUR + 2});
    assert.deepEqual([(await counts(db)).hour, (await counts(db)).day], [10, 210]);
  });

  await t.test("each 429 in a row makes the wait longer, and a run without one ends the row", async () => {
    const {store} = fresh();
    let now = NOW;
    for (const wait of [...THROTTLE_WAITS, THROTTLE_WAITS.at(-1)]) {
      assert.equal(await wholeRun(store, {used: 1, throttled: true, now}), 200);
      assert.deepEqual(await store.startChecks({now: now + wait - 1}), {granted: 0, reason: "waiting"});
      now += wait;
    }
    await wholeRun(store, {used: 5, now});
    await wholeRun(store, {used: 1, throttled: true, now});
    assert.equal((await store.startChecks({now: now + THROTTLE_WAITS[0]})).reason, null);
  });

  await t.test("the pause is the one Search and show pages use", async () => {
    const {db, store} = fresh();
    assert.equal(await store.tmdbPaused({now: NOW}), false);
    await tripTMDBBreaker(db, {now: NOW});
    assert.equal(await store.tmdbPaused({now: NOW + 1}), true);
    assert.equal(await store.tmdbPaused({now: NOW + HOUR}), false);
    await store.pauseTMDB({now: NOW + HOUR});
    assert.equal(await readTMDBBreaker(db), NOW + HOUR + 10 * 60_000);
  });

  await t.test("alerts are off unless the switch clearly says on", async () => {
    const {db, store} = fresh();
    const state = async () => {
      const {enabled, reason, blocked} = await store.readSwitch();
      return [enabled, reason, [...blocked]];
    };
    assert.deepEqual(await state(), [false, "off", []]);
    for (const enabled of [false, "true", 1]) {
      await db.doc(SWITCH).set({enabled});
      assert.deepEqual(await state(), [false, "off", []]);
    }
    await db.doc(SWITCH).set({enabled: true});
    assert.deepEqual(await state(), [true, null, []]);
    await db.doc(SWITCH).set({enabled: true, blockedShows: [5, "6"]});
    assert.deepEqual(await state(), [true, null, [5, 6]]);
    for (const blockedShows of ["5", [0], ["Harbor Nine"], {5: true}]) {
      await db.doc(SWITCH).set({enabled: true, blockedShows});
      assert.deepEqual(await state(), [false, "switch_invalid", []], JSON.stringify(blockedShows));
    }
    const failing = createSeasonAlertsStore({collection: () => ({}),
      doc: () => ({get: async () => { throw new Error("unavailable"); }})});
    assert.deepEqual(await failing.readSwitch(), {enabled: false, reason: "switch_unreadable", blocked: new Set()});
  });

  await t.test("today's events leave out blocked shows and those not checked for a day", async () => {
    const {store} = fresh();
    await store.follow([1, 2, 3, 4], {now: NOW});
    const check = async (id, now, options) => {
      const {show: body, seasons} = tmdbShow({id, ...options});
      const {fields} = checkedFields({record: {showID: id}, show: body, seasons, now});
      assert.equal(await store.saveCheck(id, fields), true);
    };
    const soon = {next: [2, 1, "2027-03-11"], seasons: [{number: 2, days: sameDay("2027-03-11", 6)}]};
    await check(1, NOW, soon);
    await check(2, NOW, soon);
    await check(3, NOW - DAY - 1, soon);
    await check(4, NOW, {next: [2, 1, "2027-06-01"], seasons: [{number: 2, days: weekly("2027-06-01", 6)}]});
    const {shows, unchecked} = await store.loadEvents({now: NOW, blocked: new Set([2])});
    assert.deepEqual(unchecked, new Set([3]));
    assert.deepEqual([...shows], [[1, {name: "Harbor Nine", events: [
      {kind: "ready", season: 2, readyFrom: at("2027-03-11T10:00:00Z")},
      {kind: "starts", season: 2, day: "2027-03-11", allAtOnce: true, learnedAt: NOW}]}]]);
    await assert.rejects(store.loadEvents({now: NOW}), TypeError);
  });

  await t.test("a check of a show that was removed doesn't bring it back", async () => {
    const {db, store} = fresh();
    assert.equal(await store.saveCheck(9, {checkedAt: NOW}), false);
    assert.deepEqual(await followed(db), []);
  });

  await t.test("a complete pass adds missing shows and removes the ones nobody has", async () => {
    const {db, store} = fresh();
    await store.follow([1, 2, 3], {now: NOW - 7 * DAY});
    await store.follow([4], {now: NOW - 60_000});
    const pages = {start: {lists: [[1, 8], [8]], next: "b"}, b: {lists: [[1]], next: "c"}, c: {lists: [[2, 9]], next: null}};
    const readPage = async cursor => pages[cursor ?? "start"];
    assert.deepEqual(await store.sweep({readPage, now: NOW}), {complete: true, added: 2, waiting: 0, removed: 1});
    // Show 4 was followed while the pass was starting.
    assert.deepEqual(await followed(db), [1, 2, 4, 8, 9]);
  });

  await t.test("a pass that doesn't reach its end removes nothing and goes on from its last page", async () => {
    const {db, store} = fresh();
    await store.follow([1, 2, 3], {now: NOW - 7 * DAY});
    const cursors = [];
    const first = {lists: [[1]], next: "b"};
    const partial = answer => async cursor => {
      cursors.push(cursor);
      return cursor === null ? first : answer();
    };
    await assert.rejects(store.sweep({now: NOW, readPage: partial(() => { throw new Error("page failed"); })}), /page failed/);
    for (const page of [undefined, {lists: []}, {lists: [], next: ""}, {lists: [], next: "b"}, {next: null}, {lists: [5], next: null},
      {lists: [["x"]], next: null}]) {
      await assert.rejects(store.sweep({now: NOW + 1, readPage: partial(() => page)}), TypeError, JSON.stringify(page));
    }
    const late = await store.sweep({now: NOW + 2, deadline: 5, clock: () => 5, readPage: partial(() => first)});
    assert.deepEqual(late, {complete: false, added: 0, waiting: 0, removed: 0});
    assert.deepEqual(await followed(db), [1, 2, 3]);
    // Only the first call started from the beginning.
    assert.deepEqual(cursors, [null, ...Array(8).fill("b")]);
    const done = await store.sweep({now: NOW + 3 * HOUR, readPage: partial(() => ({lists: [[2]], next: null}))});
    assert.deepEqual(done, {complete: true, added: 0, waiting: 0, removed: 1});
    assert.deepEqual(await followed(db), [1, 2]);
    assert.equal((await db.doc(CONTROL).get()).data().sweep, null);
  });

  await t.test("a pass adds shows from our catalog first, then a limited number from each list", async () => {
    const {db, store} = fresh();
    await db.doc("shows/9001").set({showID: 9001});
    // One list is far longer than what one list may add, and the last page has a show from our catalog.
    const pages = {start: {lists: [range(1001, 1000), [5001]], next: "b"}, b: {lists: [[1001, 5002, 9001]], next: null}};
    const result = await store.sweep({now: NOW, readPage: async cursor => pages[cursor ?? "start"]});
    assert.deepEqual(result, {complete: true, added: SWEEP_ADDED_PER_LIST + 3, waiting: 1000 - SWEEP_ADDED_PER_LIST, removed: 0});
    assert.deepEqual(await followed(db), [...range(1001, SWEEP_ADDED_PER_LIST), 5001, 5002, 9001]);
    // The next pass goes on where this one stopped.
    await store.sweep({now: NOW + 7 * DAY, readPage: async cursor => pages[cursor ?? "start"]});
    assert.equal((await followed(db)).length, 2 * SWEEP_ADDED_PER_LIST + 3);
  });

  await t.test("when a pass has little left, the others come from every list in turn", async () => {
    const {db, store} = fresh();
    await db.doc("shows/9001").set({showID: 9001});
    await db.doc(CONTROL).set({sweep: {startedAt: NOW, cursor: null, added: SWEEP_ADDED - 2}});
    const pages = {start: {lists: [[7, 8, 9]], next: "b"}, b: {lists: [[9001, 11, 12]], next: null}};
    const result = await store.sweep({now: NOW, readPage: async cursor => pages[cursor ?? "start"]});
    assert.deepEqual(result, {complete: true, added: 3, waiting: 3, removed: 0});
    assert.deepEqual(await followed(db), [7, 11, 9001]);
  });

  await t.test("each list can be the one that gets a pass's last place", async st => {
    const pages = {start: {lists: [[7], [8]], next: "b"}, b: {lists: [[9]], next: null}};
    // The random number decides the order of the lists.
    for (const [random, first] of [[0.99, 7], [0, 8], [0.4, 9]]) {
      const {db, store} = fresh();
      await db.doc(CONTROL).set({sweep: {startedAt: NOW, cursor: null, added: SWEEP_ADDED - 1}});
      const {mock} = st.mock.method(Math, "random", () => random);
      await store.sweep({now: NOW, readPage: async cursor => pages[cursor ?? "start"]});
      mock.restore();
      assert.deepEqual(await followed(db), [first]);
    }
  });

  await t.test("a used-up pass adds catalog shows only, and still keeps every show that is already followed", async () => {
    const {db, store} = fresh();
    await store.follow([1, 2, 3], {now: NOW - 7 * DAY});
    await db.doc("shows/9001").set({showID: 9001});
    // Two shows fit, and the pass is cut off after the first page.
    await db.doc(CONTROL).set({sweep: {startedAt: NOW, cursor: null, added: SWEEP_ADDED - 2}});
    let calls = 0;
    const pages = {start: {lists: [[7, 8, 9]], next: "b"}, b: {lists: [[10, 9001, 1, 2]], next: null}};
    const readPage = async cursor => pages[cursor ?? "start"];
    const cut = await store.sweep({now: NOW, deadline: 1, clock: () => calls++, readPage});
    assert.deepEqual(cut, {complete: false, added: 2, waiting: 1, removed: 0});
    const done = await store.sweep({now: NOW + HOUR, readPage});
    assert.deepEqual(done, {complete: true, added: 1, waiting: 1, removed: 1});
    // Show 3 went because nobody has it any more.
    assert.deepEqual(await followed(db), [1, 2, 7, 8, 9001]);
  });

  await t.test("a show marked as wanted within half an hour isn't written again, and a pass right after keeps it", async () => {
    const {db, store} = fresh();
    await store.follow([1], {now: NOW});
    const wantedAt = async () => (await show(db, 1).get()).data().wantedAt;
    await store.follow([1], {now: NOW + HOUR / 2 - 1});
    assert.equal(await wantedAt(), NOW);
    // The pass doesn't see the person's list, which is on its way.
    await store.sweep({now: NOW + HOUR / 2, readPage: async () => ({lists: [], next: null})});
    assert.deepEqual(await followed(db), [1]);
    await store.follow([1], {now: NOW + HOUR / 2});
    assert.equal(await wantedAt(), NOW + HOUR / 2);
  });
});
