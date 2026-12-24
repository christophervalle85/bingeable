"use strict";

// Turning a phone's alerts on and off against the local Firestore emulator.

const assert = require("node:assert/strict");
const {randomBytes} = require("node:crypto");
const test = require("node:test");
const {Firestore} = require("firebase-admin/firestore");
const {newMarker} = require("../deletion-marker");
const {DEVICES, USED_KEYS, LIMITS, DAILY_LOOKUPS, DAILY_SHOWS, NEW_RECORDS, SHARED_SHOWS, deviceID, ownerLimitRef} = require("../season-alerts-devices");
const {ALERT_SHOWS, SWITCH, switchOffSeasonAlerts} = require("../season-alerts-store");
const {HOUR, DAY, at} = require("./season-alerts-fixture.cjs");
const {phoneHarness, keyOf, NEW_YORK, MORNING} = require("./season-alerts-phones-fixture.cjs");

const offline = /^127\.0\.0\.1:\d+$/.test(process.env.FIRESTORE_EMULATOR_HOST ?? "");
const ON = [200, {status: "on"}];
const OFF = [200, {status: "off"}];
const UNAVAILABLE = [503, {error: "unavailable"}];
const KEY_USED = [409, {error: "key_used"}];
const OLD_ACCOUNT = MORNING / 1000 - 90 * 86_400;
const answer = ({code, body}) => [code, body];
const numbered = (from, count, savedAt = MORNING) => Object.fromEntries(Array.from({length: count}, (_, i) => [from + i, savedAt]));

test("Firestore expires the new records and keeps the fields phones are found by indexed", () => {
  const {fieldOverrides} = require("../../firebase/firestore.indexes.json");
  const override = (group, field) => fieldOverrides.find(o => o.collectionGroup === group && o.fieldPath === field);
  for (const group of [DEVICES, USED_KEYS, LIMITS]) assert.equal(override(group, "purgeAt")?.ttl, true, group);
  for (const field of ["nextAt", "uid", "registration"]) assert.equal(override(DEVICES, field), undefined, field);
  for (const field of ["shows", "sent"]) assert.deepEqual(override(DEVICES, field)?.indexes, [], field);
});

test("phones against the local Firestore emulator", {
  skip: offline ? false : "Set FIRESTORE_EMULATOR_HOST to a loopback Firestore emulator",
}, async t => {
  const databases = [];
  t.after(() => Promise.all(databases.map(db => db.terminate())));
  const fresh = async options => {
    const db = new Firestore({projectId: "demo-phones-" + randomBytes(5).toString("hex")});
    databases.push(db);
    const h = phoneHarness(db, options);
    await h.turnOn();
    return h;
  };
  const reached = h => h.logs.filter(({message}) => message === "Season alerts limit reached").map(({fields}) => fields.limit);
  const list = async (h, name) => (await h.db.collection(name).get()).docs;
  const followed = async h => (await list(h, ALERT_SHOWS)).map(doc => Number(doc.id)).sort((a, b) => a - b);

  await t.test("a guest's record holds the list and nothing that names them", async () => {
    const h = await fresh();
    const saved = {7: MORNING - DAY, 8: MORNING + DAY};
    assert.deepEqual(answer(await h.set("phone", {shows: saved})), ON);
    const {purgeAt, listHash, ...rest} = await h.record("phone");
    assert.deepEqual(rest, {registration: "registration-phone", registrationKind: "token", timeZone: NEW_YORK, lastDay: null,
      nextAt: at("2027-03-11T15:00:00Z"), sent: {}, morning: null, claim: null, createdAt: MORNING, openedAt: MORNING,
      // A time in the future is never trusted.
      shows: {7: MORNING - DAY, 8: MORNING}});
    assert.equal(purgeAt.toMillis(), MORNING + 180 * DAY);
    assert.match(listHash, /^[0-9a-f]{64}$/);
    assert.deepEqual(await followed(h), [7, 8]);
    const everything = JSON.stringify((await Promise.all([DEVICES, USED_KEYS, LIMITS].map(name => list(h, name)))).flat()
        .map(doc => [doc.id, doc.data()]));
    for (const secret of [keyOf("phone"), '"guest"', "198.51"]) assert.equal(everything.includes(secret), false, secret);
  });

  await t.test("an account's record holds the account and no shows", async () => {
    const h = await fresh();
    assert.deepEqual(answer(await h.set("phone", {uid: "ana", shows: {7: 1}, authTime: OLD_ACCOUNT})), ON);
    const record = await h.record("phone");
    assert.deepEqual([record.uid, record.authTime, "shows" in record], ["ana", OLD_ACCOUNT, false]);
    assert.equal(record.purgeAt.toMillis(), MORNING + 360 * DAY);
    assert.deepEqual(await followed(h), [7]);
  });

  await t.test("a later set replaces what the phone sent and keeps what the server wrote", async () => {
    const h = await fresh();
    await h.set("phone", {shows: {7: 1, 8: 2}});
    const server = {sent: {"7-3-ready": MORNING}, lastDay: "2027-03-10", createdAt: 5, morning: {day: "2027-03-10", count: 1}};
    await h.ref("phone").update(server);
    const {nextAt} = await h.record("phone");
    h.clock.now += HOUR;
    await h.set("phone", {shows: {9: 3}, registration: "renewed"});
    const record = await h.record("phone");
    assert.deepEqual([record.shows, record.registration, record.openedAt], [{9: 3}, "renewed", MORNING + HOUR]);
    for (const [field, value] of Object.entries({...server, nextAt})) assert.deepEqual(record[field], value, field);
  });

  await t.test("with alerts off a set stores nothing and a removal still works", async () => {
    const h = await fresh();
    await h.set("phone", {shows: {7: 1}});
    await switchOffSeasonAlerts(h.db);
    assert.deepEqual(answer(await h.set("other", {shows: {8: 1}})), UNAVAILABLE);
    assert.deepEqual(answer(await h.remove("phone")), OFF);
    assert.equal((await list(h, DEVICES)).length, 0);
    assert.deepEqual(await followed(h), [7]);
    await h.db.doc(SWITCH).delete();
    assert.deepEqual(answer(await h.set("other")), UNAVAILABLE);
  });

  await t.test("every order of set and remove ends with the right phone", async () => {
    const h = await fresh();
    // On, off, and a late copy of the first call.
    await h.set("a");
    assert.deepEqual(answer(await h.remove("a")), OFF);
    assert.deepEqual(answer(await h.set("a")), KEY_USED);
    // Off twice, and off for a phone that never was on, leave nothing behind.
    assert.deepEqual([answer(await h.remove("a")), answer(await h.remove("never"))], [OFF, OFF]);
    assert.deepEqual((await list(h, USED_KEYS)).map(doc => doc.id), [deviceID(keyOf("a"))]);
    assert.equal((await list(h, USED_KEYS))[0].data().purgeAt.toMillis(), MORNING + DAY);
    // On again with a new key, which replaces the old one; then the old key's removal arrives.
    await h.set("b");
    assert.deepEqual(answer(await h.set("c", {replaces: keyOf("b"), registration: "registration-b"})), ON);
    assert.deepEqual(answer(await h.remove("b")), OFF);
    assert.deepEqual((await list(h, DEVICES)).map(doc => doc.id), [deviceID(keyOf("c"))]);
    // The answer got lost, so the same call comes again.
    assert.deepEqual(answer(await h.set("c", {replaces: keyOf("b"), registration: "registration-b"})), ON);
    assert.deepEqual(answer(await h.set("b", {registration: "registration-b"})), KEY_USED);
    // The old key was removed first.
    await h.remove("c");
    assert.deepEqual(answer(await h.set("d", {replaces: keyOf("c")})), ON);
    assert.equal((await list(h, DEVICES)).length, 1);
  });

  await t.test("a set and a removal at the same moment never leave a phone that was turned off twice", async () => {
    const h = await fresh();
    for (let i = 0; i < 5; i++) {
      await Promise.all([h.set("p" + i), h.remove("p" + i)]);
      await h.remove("p" + i);
      assert.equal(await h.record("p" + i), undefined);
      assert.deepEqual(answer(await h.set("p" + i)), KEY_USED);
    }
  });

  await t.test("a set that runs late saves nothing, so its removal stays the last word", async () => {
    const h = await fresh();
    let clock = 0;
    // The time runs out between the start of the request and the save.
    const slow = await fresh({clock: () => (clock += 5000)});
    assert.deepEqual(answer(await slow.set("phone", {shows: {7: 1}})), UNAVAILABLE);
    assert.deepEqual([(await list(slow, DEVICES)).length, (await followed(slow)).length, (await list(slow, LIMITS)).length], [0, 0, 0]);
    assert.deepEqual(answer(await h.set("phone")), ON);
  });

  await t.test("signing in at 10:01 keeps the morning, and at 10:04 doesn't repeat it", async () => {
    const h = await fresh({start: at("2027-03-09T20:00:00Z")});
    await h.set("guest-phone", {shows: {7: 1}});
    h.clock.now = at("2027-03-10T15:01:00Z");
    await h.set("signed-in", {uid: "ana", replaces: keyOf("guest-phone"), registration: "registration-guest-phone", shows: {7: 1}});
    let record = await h.record("signed-in");
    assert.deepEqual([record.nextAt, record.createdAt, record.lastDay, "shows" in record],
        [at("2027-03-10T15:00:00Z"), at("2027-03-09T20:00:00Z"), null, false]);
    await h.ref("signed-in").update({lastDay: "2027-03-10", nextAt: at("2027-03-11T15:00:00Z"), sent: {"7-3-ready": MORNING, "6-1-ready": 5}});
    h.clock.now = at("2027-03-10T15:04:00Z");
    await h.set("again", {uid: "ana", replaces: keyOf("signed-in"), registration: "registration-guest-phone"});
    record = await h.record("again");
    assert.deepEqual([record.nextAt, record.createdAt, record.lastDay],
        [at("2027-03-11T15:00:00Z"), at("2027-03-09T20:00:00Z"), "2027-03-10"]);
    // What was sent moves along, except after 60 days.
    assert.deepEqual(record.sent, {"7-3-ready": MORNING});
  });

  await t.test("a zone change at 11:30 AM makes a missed morning due at once", async () => {
    const h = await fresh({start: at("2027-03-09T20:00:00Z")});
    await h.set("phone", {timeZone: "America/Los_Angeles"});
    h.clock.now = at("2027-03-10T16:30:00Z");
    await h.set("phone", {timeZone: NEW_YORK});
    assert.equal((await h.record("phone")).nextAt, h.clock.now);
    assert.deepEqual(answer(await h.set("phone", {timeZone: "Mars/Base"})), [400, {error: "invalid"}]);
    assert.equal((await h.record("phone")).timeZone, NEW_YORK);
  });

  await t.test("two people on one iPhone never share a record", async () => {
    const h = await fresh();
    await h.set("ana-key", {uid: "ana", registration: "iphone"});
    h.clock.now += 60_000;
    await h.ref("ana-key").update({sent: {"7-3-ready": MORNING}, lastDay: "2027-03-10"});
    // Ben's app didn't get to remove Ana's key.
    assert.deepEqual(answer(await h.set("ben-key", {uid: "ben", registration: "iphone", replaces: keyOf("ana-key")})), ON);
    const [only, ...rest] = await list(h, DEVICES);
    assert.deepEqual([only.data().uid, only.data().sent, only.data().lastDay, rest.length], ["ben", {}, null, 0]);
    assert.equal(only.data().createdAt, h.clock.now);
    // Nor by the same registration alone, nor with someone else's key.
    await h.set("guest-key", {registration: "iphone"});
    assert.deepEqual((await list(h, DEVICES)).map(doc => doc.id), [deviceID(keyOf("guest-key"))]);
    for (const uid of ["ana", "ben"]) {
      assert.deepEqual(answer(await h.set("guest-key", {uid, registration: "iphone"})), KEY_USED, uid);
      assert.deepEqual(answer(await h.set("ana-key", {uid, registration: "iphone"})), KEY_USED, uid);
    }
  });

  await t.test("one registration has one record, also when three calls arrive together", async () => {
    const h = await fresh();
    const calls = ["a", "b", "c"].map((phone, i) => h.set(phone, {uid: "guest-" + i, guest: true, registration: "iphone"}));
    assert.deepEqual((await Promise.all(calls)).map(({code}) => code), [200, 200, 200]);
    assert.equal((await list(h, DEVICES)).length, 1);
  });

  await t.test("an account keeps its ten most recently opened phones", async () => {
    const h = await fresh();
    for (let i = 0; i < 11; i++) {
      h.clock.now = MORNING + i * 8 * 60_000;
      assert.deepEqual(answer(await h.set("phone-" + i, {uid: "ana"})), ON);
      if (i === 5) await h.set("phone-0", {uid: "ana"});
    }
    assert.equal((await list(h, DEVICES)).length, 10);
    assert.deepEqual([await h.record("phone-1"), Boolean(await h.record("phone-0"))], [undefined, true]);
  });

  await t.test("an account being deleted can't add a phone", async () => {
    const h = await fresh();
    await h.db.doc("deletions/ana").set(newMarker(MORNING));
    assert.deepEqual(answer(await h.set("phone", {uid: "ana", shows: {7: 1}})), [403, {error: "refused"}]);
    assert.deepEqual([(await list(h, DEVICES)).length, await followed(h)], [0, []]);
  });

  await t.test("new records are limited per person, network and in total, and known phones aren't", async () => {
    const h = await fresh();
    const [perHour, perDay] = NEW_RECORDS.owner;
    for (let i = 0; i < perHour; i++) assert.equal((await h.set("n" + i)).code, 200);
    const refused = await h.set("one-more");
    assert.deepEqual([answer(refused), refused.headers["Retry-After"]], [[429, {error: "busy"}], String(57 * 60)]);
    assert.equal((await h.set("n0")).code, 200);
    assert.equal((await h.set("other-person", {uid: "guest-2", guest: true})).code, 200);
    // Full windows as a day of calls would leave them.
    const day = {window: Math.floor(MORNING / DAY), count: 1e6};
    const limits = async (test, records) => {
      for (const doc of await list(h, LIMITS)) if (test.test(doc.id)) await doc.ref.update({records});
    };
    await limits(/^owner-/, {day: {...day, count: perDay}});
    assert.equal((await h.set("next-day", {uid: "guest-2", guest: true})).code, 429);
    await limits(/^owner-/, {});
    await limits(/^network-/, {day});
    assert.equal((await h.set("same-network", {uid: "guest-3", guest: true})).code, 429);
    assert.equal((await h.set("elsewhere", {uid: "guest-3", guest: true, network: "203.0.113.200"})).code, 200);
    await limits(/^all$/, {day});
    assert.equal((await h.set("total", {uid: "guest-4", guest: true, network: "203.0.113.77"})).code, 429);
    // One that takes the place of another isn't one more.
    assert.equal((await h.set("signed-in", {uid: "ana", replaces: keyOf("elsewhere"), network: "203.0.113.77"})).code, 200);
    assert.equal((await h.set("nothing-to-replace", {uid: "ben", replaces: keyOf("total"), network: "203.0.113.77"})).code, 429);
    assert.deepEqual(reached(h), []);
    // The last one that fits is told.
    await limits(/^all$/, {day: {...day, count: NEW_RECORDS.all[1] - 1}});
    assert.equal((await h.set("last", {uid: "guest-4", guest: true, network: "203.0.113.77"})).code, 200);
    assert.deepEqual([...new Set(reached(h))], ["new_records"]);
    // An IPv6 network is a whole /48.
    await limits(/^all$/, {});
    assert.equal((await h.set("v6", {uid: "guest-5", guest: true, network: "2001:db8:1:2::9"})).code, 200);
    // It may have three times as many, and the last one that fits is told.
    assert.deepEqual([NEW_RECORDS.network, NEW_RECORDS.wide], [[60, 300], [180, 900]]);
    const hour = {window: Math.floor(MORNING / HOUR), count: 179};
    await limits(/^wide-/, {hour});
    assert.equal((await h.set("v6-last", {uid: "guest-6", guest: true, network: "2001:db8:1:4::9"})).code, 200);
    assert.deepEqual([...new Set(reached(h))], ["new_records", "network"]);
    assert.equal((await h.set("v6-over", {uid: "guest-6", guest: true, network: "2001:db8:1:5::9"})).code, 429);
    await limits(/^network-/, {hour: {...hour, count: 60}});
    assert.equal((await h.set("v4-over", {uid: "guest-6", guest: true})).code, 429);
    await limits(/^wide-/, {day});
    assert.equal((await h.set("v6-b", {uid: "guest-5", guest: true, network: "2001:db8:1:3::9"})).code, 429);
  });

  await t.test("one account adding 10,000 shows leaves room for everyone else the same day", async () => {
    const h = await fresh();
    const greedy = {uid: "greedy", authTime: OLD_ACCOUNT};
    for (let i = 0; i < 10; i++) {
      assert.equal((await h.set("greedy-" + (i % 3), {...greedy, shows: numbered(1000 * (i + 1), 1000)})).code, 200);
    }
    assert.equal((await followed(h)).length, 200);
    await h.set("maya", {uid: "maya", authTime: OLD_ACCOUNT, shows: {77: 1}});
    assert.equal((await followed(h)).includes(77), true);
    // The next day it's 200 more.
    h.clock.now += DAY;
    await h.set("greedy-0", {...greedy, shows: numbered(50_000, 1000)});
    assert.equal((await followed(h)).length, 401);
  });

  await t.test("guests, new accounts and other accounts each have a share of their own", async () => {
    const h = await fresh();
    await h.db.doc(LIMITS + "/shows").set(Object.fromEntries(Object.entries(SHARED_SHOWS).map(([group, max]) =>
      [group, {window: Math.floor(MORNING / DAY), count: max - 1}])));
    await h.set("guest-phone", {shows: {1: 1, 2: 1}});
    assert.equal((await followed(h)).length, 1);
    await h.set("new-phone", {uid: "new", authTime: MORNING / 1000 - 60, shows: {3: 1, 4: 1}});
    assert.equal((await followed(h)).length, 2);
    assert.deepEqual([...new Set(reached(h))], ["guests", "recent"]);
    await h.set("old-phone", {uid: "old", authTime: OLD_ACCOUNT, shows: {5: 1, 6: 1}});
    assert.equal((await followed(h)).length, 3);
    assert.deepEqual([...new Set(reached(h))], ["guests", "recent", "established"]);
    // All of them are saved, and the next day there is room.
    h.clock.now += DAY;
    await h.set("old-phone", {uid: "old", authTime: OLD_ACCOUNT, shows: {5: 1, 6: 1}});
    assert.equal((await followed(h)).length, 4);
  });

  await t.test("on a nearly full list a guest's catalog show is followed, and a rare one is refused and counted", async () => {
    const h = await fresh({storeOptions: {maxFollowed: 10}});
    await h.shows.follow([1, 2, 3, 4, 5, 6, 7, 8], {now: MORNING});
    await h.db.doc("shows/104").set({showID: 104});
    assert.deepEqual(answer(await h.set("phone", {shows: {200: 1, 104: 1}})), ON);
    assert.deepEqual(await followed(h), [1, 2, 3, 4, 5, 6, 7, 8, 104]);
    assert.ok(h.logs.some(({fields}) => fields.outcome === "shows_refused"));
    assert.equal((await h.record("phone")).listHash, null);
  });

  await t.test("with today's limits used up a catalog show is still followed, and a rare one waits", async () => {
    const window = Math.floor(MORNING / DAY);
    for (const used of ["shared", "own"]) {
      const h = await fresh();
      await h.db.doc("shows/104").set({showID: 104});
      if (used === "shared") await h.db.doc(LIMITS + "/shows").set({guests: {window, count: SHARED_SHOWS.guests}});
      else await ownerLimitRef(h.db, "guest").set({shows: {window, count: DAILY_SHOWS}});
      assert.deepEqual(answer(await h.set("phone", {shows: {200: 1, 104: 1}})), ON);
      assert.deepEqual(await followed(h), [104], used);
      h.clock.now += DAY;
      await h.set("phone", {shows: {200: 1, 104: 1}});
      assert.deepEqual(await followed(h), [104, 200], used);
    }
  });

  await t.test("with one show left today, the catalog show gets in and takes none of it", async () => {
    const h = await fresh();
    await h.db.doc("shows/104").set({showID: 104});
    await ownerLimitRef(h.db, "guest").set({shows: {window: Math.floor(MORNING / DAY), count: DAILY_SHOWS - 1}});
    await h.set("phone", {shows: {200: 1, 201: 1, 104: 1}});
    assert.deepEqual(await followed(h), [104, 200]);
    assert.equal((await ownerLimitRef(h.db, "guest").get()).data().shows.count, DAILY_SHOWS);
  });

  await t.test("a person's shows are looked up a limited number of times a day", async () => {
    const h = await fresh();
    let looked = 0;
    const {follow} = h.shows;
    h.shows.follow = (ids, options) => { looked += ids.length; return follow(ids, options); };
    for (const [phone, id] of [["phone", 7], ["another", 8]]) await h.set(phone, {shows: {[id]: 1}});
    const used = async () => (await ownerLimitRef(h.db, "guest").get()).data().lookups.count;
    assert.deepEqual([looked, await used()], [2, 2]);
    await ownerLimitRef(h.db, "guest").set({lookups: {count: DAILY_LOOKUPS - 1}}, {merge: true});
    // The phone is saved all the same, and its shows wait.
    assert.deepEqual(answer(await h.set("phone", {shows: {7: 1, 8: 1, 9: h.clock.now + 1, 10: h.clock.now + 1}})), ON);
    assert.deepEqual([looked, await used(), Object.keys((await h.record("phone")).shows).length], [2, DAILY_LOOKUPS - 1, 4]);
    h.clock.now += DAY;
    await h.set("phone", {shows: {7: 1, 8: 1, 9: 1, 10: 1}});
    assert.deepEqual([looked, await used(), await followed(h)], [6, 4, [7, 8, 9, 10]]);
  });

  await t.test("the daily call looks up new shows only, and a full list is tried again", async () => {
    const h = await fresh();
    const looked = [];
    const {follow} = h.shows;
    h.shows.follow = (ids, options) => { looked.push(ids); return follow(ids, options); };
    const shows = {7: MORNING - DAY, 8: MORNING - DAY};
    await h.set("phone", {shows});
    h.clock.now += HOUR;
    await h.set("phone", {shows});
    h.clock.now += HOUR;
    await h.set("phone", {shows: {...shows, 9: h.clock.now}});
    // A new key passes on everything, or the weekly pass could miss it.
    await h.set("new-key", {shows, replaces: keyOf("phone")});
    assert.deepEqual(looked, [[7, 8], [9], [7, 8]]);
    looked.length = 0;
    h.shows.follow = async ids => { looked.push(ids); return {added: 0, refused: ids.length}; };
    const longer = {...shows, 9: h.clock.now + 1};
    for (let i = 0; i < 2; i++) {
      h.clock.now += HOUR;
      await h.set("new-key", {shows: longer});
    }
    assert.deepEqual(looked, [[9], [7, 8, 9]]);
  });

  await t.test("the weekly pass reads guests' lists and accounts' libraries, and skips expired records", async () => {
    const h = await fresh();
    await h.set("guest-phone", {shows: {1: 1, 2: 1}});
    for (const phone of ["a", "b"]) await h.set(phone, {uid: "ana", shows: {}});
    await h.saveToLibrary("ana", {2: 1, 3: 1});
    await h.set("expired", {uid: "guest-2", guest: true, shows: {4: 1}});
    await h.ref("expired").update({purgeAt: new Date(MORNING - 1)});
    await h.ref("broken").set({nextAt: 1});
    const page = await h.devices.showsPage(null, {now: MORNING});
    // A list for the guest's phone and one for the account, however many phones it has.
    assert.deepEqual([page.lists.map(ids => ids.sort()).sort(), page.next], [[[1, 2], [2, 3]], null]);
    const batch = h.db.batch();
    for (let i = 0; i < 120; i++) {
      batch.set(h.db.collection(DEVICES).doc(deviceID("x" + i)), {shows: {[100 + i]: 1}, purgeAt: new Date(MORNING + DAY)});
    }
    await batch.commit();
    const found = [];
    let cursor = null;
    let pages = 0;
    do {
      const {lists, next} = await h.devices.showsPage(cursor, {now: MORNING});
      found.push(...lists.flat());
      cursor = next;
      pages++;
    } while (cursor !== null);
    assert.deepEqual([pages, new Set(found).size], [2, 123]);
  });
});
