"use strict";

const {createHash} = require("node:crypto");
const {FieldPath} = require("firebase-admin/firestore");
const {wideNetwork} = require("./client-peer");
const {isLiveMarker, markerRef} = require("./deletion-marker");
const {withTransientRetry} = require("./firestore-retry");
const {scheduleFor} = require("./season-alerts-clock");
const {SWITCH, MAX_FOLLOWED, validShowID, windowed} = require("./season-alerts-store");

// Every document here is server-only: no rule matches these paths.
// One per phone with alerts on, named by the hash of its device key.
const DEVICES = "alertDevices";
// Keys that were removed or replaced, by hash, so that a late call can't bring one back.
const USED_KEYS = "alertUsedKeys";
const LIMITS = "alertLimits";

const HOUR = 3_600_000;
const DAY = 24 * HOUR;
const MAX_SHOWS = 1000;
const MAX_PHONES = 10;
// A record goes when the app hasn't been opened for this long.
const KEPT = Object.freeze({guest: 180 * DAY, account: 360 * DAY});
const SENT_KEPT = 60 * DAY;
const USED_KEY_KEPT = DAY;

// New records in an hour and in a day. `network` is for an IPv4 address and
// `wide` for an IPv6 /48. Both are counted in groups, as in search-store.js, so
// a document doesn't say which network called.
const NEW_RECORDS = Object.freeze({owner: [10, 30], network: [60, 300], wide: [180, 900], all: [1000, 5000]});
// New shows in a day that aren't in our catalog, for one person.
const DAILY_SHOWS = 200;
// And for all guests together, all recent sign-ins together and all other
// accounts together.
const SHARED_SHOWS = Object.freeze({guests: MAX_FOLLOWED / 4, recent: MAX_FOLLOWED / 4, established: MAX_FOLLOWED / 2});
const RECENT_FOR = DAY;
// Shows looked up in a day for one person, new or not.
const DAILY_LOOKUPS = 20 * MAX_SHOWS;

// withTransientRetry is the only retry policy for the transactions here.
const TRANSACTION = Object.freeze({maxAttempts: 1});
const NOT_FOUND = 5;
// Firestore takes 30 values in one "in" query.
const IN_VALUES = 30;
const PAGE = 100;

const hash = text => createHash("sha256").update(text).digest("hex");
const deviceID = deviceKey => hash(deviceKey);
/** What one account or guest used of the daily limits. */
const ownerLimitRef = (db, uid) => db.collection(LIMITS).doc("owner-" + hash("owner:" + uid));
/** How the app recognizes that an alert is for its current key. */
const tagOf = id => id.slice(0, 16);
const listHash = ids => hash(ids.toSorted((a, b) => a - b).join());

const recentlySent = (sent, now) => Object.fromEntries(Object.entries(sent ?? {}).filter(([, at]) => at > now - SENT_KEPT));

/**
 * The shows to follow after a call: all of them, or only those saved since the
 * last call when the rest of the list is the one that was handled then.
 */
function unseenShows(shows, before) {
  const all = shows.map(([id]) => id);
  if (!before?.listHash) return all;
  const older = shows.filter(([, savedAt]) => savedAt <= before.openedAt).map(([id]) => id);
  if (listHash(older) !== before.listHash) return all;
  const seen = new Set(older);
  return all.filter(id => !seen.has(id));
}

/**
 * The phones that get season alerts. Callers pass `now` in milliseconds.
 * `retry` overrides the retry policy. `onLimitReached(name)` hears when a limit
 * shared by many people is used up, now and then twice.
 */
function createDeviceStore(db, {retry = {}, onLimitReached = () => {}} = {}) {
  const devices = db.collection(DEVICES);
  const usedKey = id => db.collection(USED_KEYS).doc(id);
  const limitRef = name => db.collection(LIMITS).doc(name);
  const ownerLimit = uid => ownerLimitRef(db, uid);
  const library = uid => db.collection("users").doc(uid).collection("library");
  const transact = body => withTransientRetry(() => db.runTransaction(body, TRANSACTION),
      {attempts: 5, baseMs: 100, maxMs: 1000, budgetMs: 6000, ...retry});

  function retire(tx, id, now) {
    tx.delete(devices.doc(id));
    tx.set(usedKey(id), {purgeAt: new Date(now + USED_KEY_KEPT)});
  }

  // Counts one more new record. `wait` is how long until one is allowed. One that
  // takes the place of another leaves the total alone.
  async function newRecordLimits(tx, {uid, network, replacing, now}) {
    const wide = wideNetwork(network);
    const group = hash("network:" + (wide ?? network)).slice(0, 3);
    const kind = wide ? "wide" : "network";
    const limits = [[ownerLimit(uid), NEW_RECORDS.owner], [limitRef(kind + "-" + group), NEW_RECORDS[kind], "network"]];
    const read = async ([ref, [perHour, perDay], name]) => {
      const {records} = (await tx.get(ref)).data() ?? {};
      const windows = [["hour", HOUR, perHour], ["day", DAY, perDay]].map(([name, length, max]) =>
        ({name, ...windowed(records?.[name], now, length), length, max}));
      const full = windows.filter(({count, max}) => count >= max).map(({window, length}) => (window + 1) * length - now);
      return {ref, name, windows, wait: Math.max(0, ...full)};
    };
    const states = await Promise.all(limits.map(read));
    // Shared by everyone, so it's read last and only when nothing else refuses.
    if (!replacing && states.every(({wait}) => !wait)) states.push(await read([limitRef("all"), NEW_RECORDS.all, "new_records"]));
    return {
      wait: Math.max(...states.map(({wait}) => wait)),
      record() {
        for (const {ref, name, windows} of states) {
          const records = Object.fromEntries(windows.map(({name, window, count}) => [name, {window, count: count + 1}]));
          tx.set(ref, {records, purgeAt: new Date(now + DAY)}, {merge: true});
          if (name && windows.some(({count, max}) => count + 1 >= max)) onLimitReached(name);
        }
      },
    };
  }

  /**
   * How many shows that aren't in our catalog this owner may still add to the
   * followed list today, for `follow` in season-alerts-store.js.
   */
  function followLimits({owner: {uid, guest, authTime}, now}) {
    const group = guest ? "guests" : authTime * 1000 > now - RECENT_FOR ? "recent" : "established";
    const refs = [ownerLimit(uid), limitRef("shows")];
    return async read => {
      const [own, together] = await read(refs);
      const mine = windowed(own.data()?.shows, now, DAY);
      const shared = windowed(together.data()?.[group], now, DAY);
      return {
        room: Math.max(0, Math.min(DAILY_SHOWS - mine.count, SHARED_SHOWS[group] - shared.count)),
        take(tx, count) {
          const purgeAt = new Date(now + DAY);
          tx.set(refs[0], {shows: {window: mine.window, count: mine.count + count}, purgeAt}, {merge: true});
          tx.set(refs[1], {[group]: {window: shared.window, count: shared.count + count}, purgeAt}, {merge: true});
          if (shared.count + count >= SHARED_SHOWS[group]) onLimitReached(group);
        },
      };
    };
  }

  const removeWhile = (id, expected) => transact(async tx => {
    const data = (await tx.get(devices.doc(id))).data();
    if (!data || Object.entries(expected).some(([field, value]) => data[field] !== value)) return false;
    tx.delete(devices.doc(id));
    return true;
  });

  return {
    followLimits,

    /** Counts shows that are about to be looked up. Resolves to false, and counts nothing, when that's too many for today. */
    countLookups({owner: {uid}, count, now}) {
      return transact(async tx => {
        const ref = ownerLimit(uid);
        const {window, count: before} = windowed((await tx.get(ref)).data()?.lookups, now, DAY);
        if (before + count > DAILY_LOOKUPS) return false;
        tx.set(ref, {lookups: {window, count: before + count}, purgeAt: new Date(now + DAY)}, {merge: true});
        return true;
      });
    },

    /**
     * Replaces everything a phone sent before. `owner` is `{uid, guest,
     * authTime}` from its verified sign-in, and `shows` holds `[showID, savedAt]`
     * pairs. Nothing is written once `inTime()` is false. Resolves to
     * `{outcome}`: "unavailable" (alerts are off, or too late), "refused" (the
     * account is being deleted), "key_used", "busy" with `wait` in milliseconds,
     * or "on" with `unseen`, the shows that still have to be followed, and `isNew`:
     * no list was followed for this record yet.
     */
    set({deviceKey, replaces, registration, registrationKind, timeZone, shows, owner, network, now, inTime = () => true}) {
      const id = deviceID(deviceKey);
      const oldID = replaces === undefined ? null : deviceID(replaces);
      const uid = owner.guest ? undefined : owner.uid;
      const saved = shows.map(([showID, savedAt]) => [showID, Math.min(savedAt, now)]);
      return transact(async tx => {
        const [config, used, own, old] = await tx.getAll(db.doc(SWITCH), usedKey(id), devices.doc(id),
            ...(oldID ? [devices.doc(oldID)] : []));
        if (config.data()?.enabled !== true) return {outcome: "unavailable"};
        if (uid !== undefined && isLiveMarker(await tx.get(markerRef(db, uid)), now)) return {outcome: "refused"};
        const before = own.data();
        // A key belongs to one owner.
        if (used.exists || (before && before.uid !== uid)) return {outcome: "key_used"};

        const retired = new Set(oldID ? [oldID] : []);
        // Two records for one phone would send everything twice.
        if (before?.registration !== registration) {
          const same = await tx.get(devices.where("registration", "==", registration));
          for (const doc of same.docs) if (doc.id !== id) retired.add(doc.id);
        }
        if (uid !== undefined && !before) {
          const mine = (await tx.get(devices.where("uid", "==", uid))).docs.filter(doc => !retired.has(doc.id))
              .sort((a, b) => b.data().openedAt - a.data().openedAt);
          for (const doc of mine.slice(MAX_PHONES - 1)) retired.add(doc.id);
        }
        const replaced = old?.data();
        const limits = before ? null : await newRecordLimits(tx, {uid: owner.uid, network, now,
          replacing: Boolean(replaced)});
        if (limits?.wait) return {outcome: "busy", wait: limits.wait};
        if (!inTime()) return {outcome: "unavailable"};

        // A guest who signs in goes on where they were. Another account's record has nothing to pass on.
        const from = before ?? (replaced && [undefined, uid].includes(replaced.uid) ? replaced : undefined);
        const {lastDay, nextAt} = scheduleFor({from, timeZone, now});
        limits?.record();
        for (const key of retired) retire(tx, key, now);
        tx.set(devices.doc(id), {registration, registrationKind, timeZone, lastDay, nextAt,
          sent: recentlySent(from?.sent, now), morning: from?.morning ?? null, claim: from?.claim ?? null,
          // With `sent`, so that signing in neither loses nor repeats an alert.
          createdAt: from?.createdAt ?? now,
          openedAt: now, purgeAt: new Date(now + (owner.guest ? KEPT.guest : KEPT.account)),
          listHash: before?.listHash ?? null,
          ...(owner.guest ? {shows: Object.fromEntries(saved)} : {uid, authTime: owner.authTime})});
        return {outcome: "on", isNew: !before?.listHash, unseen: unseenShows(saved, before)};
      });
    },

    /** Notes that the whole list is followed, so the next call only looks up new shows. */
    async listFollowed({deviceKey, shows}) {
      try {
        await devices.doc(deviceID(deviceKey)).update({listHash: listHash(shows.map(([id]) => id))});
      } catch (error) {
        if (error?.code !== NOT_FOUND) throw error;
      }
    },

    /** Deletes a phone's record. Its key can't be used again for a day. */
    remove({deviceKey, now}) {
      const id = deviceID(deviceKey);
      return transact(async tx => {
        if ((await tx.get(devices.doc(id))).exists) retire(tx, id, now);
      });
    },

    // ---- For sending -----------------------------------------------------------

    /** The next phones whose 10 AM has come, longest waiting first. `after` is the last one of the page before. */
    async due({now, after, limit}) {
      const query = devices.where("nextAt", "<=", now).orderBy("nextAt");
      return (await (after ? query.startAfter(after) : query).limit(limit).get()).docs;
    },

    /** Which of `showIDs` are in an account's library, as a map to when they were saved. */
    async savedShows(uid, showIDs) {
      const groups = Array.from({length: Math.ceil(showIDs.length / IN_VALUES)}, (_, i) =>
        showIDs.slice(i * IN_VALUES, (i + 1) * IN_VALUES));
      const found = await Promise.all(groups.map(ids => library(uid).where("showID", "in", ids).select("showID", "addedAt").get()));
      return new Map(found.flatMap(({docs}) => docs).map(doc => [doc.data().showID, doc.data().addedAt?.toMillis?.() ?? 0]));
    },

    /**
     * Takes a phone for this morning, before anything is sent, so that nobody
     * gets an alert twice. `seen` is the record as it was read, `claim` an ID for
     * this attempt, and `decide(record)` returns `{update, ...}` from the current
     * record. Resolves to what it returned, or null when the record changed
     * since, is gone, or its account is being deleted.
     */
    claim({id, seen, claim, now, decide}) {
      let decided = null;
      return transact(async tx => {
        const data = (await tx.get(devices.doc(id))).data();
        // An earlier attempt was saved, but its answer got lost.
        if (decided && data?.claim === claim) return decided;
        if (!data || ["nextAt", "timeZone", "uid", "authTime"].some(field => data[field] !== seen[field])) return null;
        if (data.uid !== undefined && isLiveMarker(await tx.get(markerRef(db, data.uid)), now)) return null;
        decided = decide(data);
        tx.update(devices.doc(id), {...decided.update, claim});
        return decided;
      });
    },

    /**
     * Takes back alerts that weren't sent, while the record still holds the
     * claim. With `again`, which holds `lastDay`, `nextAt` and the number of
     * `alerts`, the phone gets another try the same morning.
     */
    undo({id, claim, alertIDs, again}) {
      return transact(async tx => {
        const data = (await tx.get(devices.doc(id))).data();
        if (data?.claim !== claim) return false;
        const sent = Object.fromEntries(Object.entries(data.sent).filter(([alert]) => !alertIDs.includes(alert)));
        tx.update(devices.doc(id), {sent, ...(again && {lastDay: again.lastDay, nextAt: again.nextAt,
          morning: {...data.morning, count: Math.max(0, data.morning.count - again.alerts)}})});
        return true;
      });
    },

    /** Deletes a record whose fields still hold what `expected` says. Resolves to whether it did. */
    forget: removeWhile,

    /** One page of everybody's shows for `sweep` in season-alerts-store.js: a list for each guest's phone and each account. */
    async showsPage(cursor, {now}) {
      const query = devices.orderBy(FieldPath.documentId()).limit(PAGE);
      const {docs} = await (cursor === null ? query : query.startAfter(cursor)).get();
      const current = docs.map(doc => doc.data()).filter(({purgeAt}) => purgeAt?.toMillis?.() > now);
      const accounts = [...new Set(current.flatMap(({uid}) => uid ?? []))];
      const libraries = await Promise.all(accounts.map(async uid =>
        (await library(uid).orderBy("addedAt", "desc").limit(MAX_SHOWS).select("showID").get()).docs.map(doc => doc.data().showID)));
      const guests = current.filter(({uid}) => uid === undefined).map(({shows}) => Object.keys(shows ?? {}).map(Number));
      return {lists: [...guests, ...libraries].map(ids => ids.filter(validShowID)), next: docs.length < PAGE ? null : docs.at(-1).id};
    },
  };
}

module.exports = {createDeviceStore, unseenShows, recentlySent, deviceID, ownerLimitRef, tagOf, DEVICES, USED_KEYS, LIMITS, MAX_SHOWS,
  DAILY_LOOKUPS, DAILY_SHOWS, SHARED_SHOWS, NEW_RECORDS};
