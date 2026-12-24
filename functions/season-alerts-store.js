"use strict";

const {randomUUID} = require("node:crypto");
const {showPath} = require("./catalog-store");
const {BREAKER_MS, readTMDBBreaker, tripTMDBBreaker} = require("./show-detail-store");
const {withTransientRetry} = require("./firestore-retry");
const {CHECK_INTERVAL, addDays, dayOf, openEvents, recentlyChecked} = require("./season-alerts-events");

const HOUR = 3_600_000;
const DAY = 24 * HOUR;
// One document per followed show, whoever follows it. Server only.
const ALERT_SHOWS = "alertShows";
// Request counts, waits after a 429 and the weekly pass's place.
const CONTROL = "catalogJobs/seasonAlerts";
// Written by hand: {enabled: true, blockedShows: [showID, ...]}.
const SWITCH = "config/seasonAlerts";

// Matches MAX_SHOW_ID in show-detail.js.
const MAX_SHOW_ID = 10_000_000;
const MAX_FOLLOWED = 5000;
// The last places are for shows in our catalog.
const OPEN_SHARE = 0.8;
const WARNING_SHARE = 0.6;
const MAX_CHECKS_PER_HOUR = 200;
// Fewer than one a day for each show on a full list. Most of a full list is
// expected to be finished shows, which are checked once a week, and the closest
// events go first when it isn't enough.
const MAX_CHECKS_PER_DAY = 4000;
// After TMDB answers 429, longer each time until a run gets through.
const THROTTLE_WAITS = [2, 4, 8, 12].map(hours => hours * HOUR);
const OVERDUE_AFTER = CHECK_INTERVAL.near;
// A show that was never checked goes after those with an event in the next two
// days and before the rest.
const NEW_SHOW_DAYS = 3;
// A show followed while a pass was starting is never taken for an old one.
const SWEEP_GRACE = HOUR;
const SWEEP_EVERY = 7 * DAY;
// A show marked as wanted this recently isn't marked again. Well under
// SWEEP_GRACE, so a pass that starts right after still keeps it.
const WANTED_FRESH = HOUR / 2;
// How many shows that aren't in our catalog one pass may add, in total and from
// one list. The rest waits for the next pass.
const SWEEP_ADDED = 1000;
const SWEEP_ADDED_PER_LIST = 200;
const CHUNK = 200;
const FAILED_PRECONDITION = 9;
const NOT_FOUND = 5;

const validShowID = id => Number.isSafeInteger(id) && id >= 1 && id <= MAX_SHOW_ID;
const count = value => (Number.isSafeInteger(value) && value > 0 ? value : 0);

function chunks(values, size = CHUNK) {
  return Array.from({length: Math.ceil(values.length / size)}, (_, i) => values.slice(i * size, (i + 1) * size));
}

function shuffled(items) {
  const result = [...items];
  for (let i = result.length - 1; i > 0; i--) {
    const j = Math.floor(Math.random() * (i + 1));
    [result[i], result[j]] = [result[j], result[i]];
  }
  return result;
}

// A fixed window's count. As in search-store.js, a window never moves back.
function windowed(stored, now, duration) {
  const window = Math.floor(now / duration);
  return stored?.window >= window ? {window: stored.window, count: count(stored.count)} : {window, count: 0};
}

function requireIDs(ids) {
  if (!Array.isArray(ids) || !ids.every(validShowID)) throw new TypeError("Invalid show IDs");
  return [...new Set(ids)];
}

/**
 * The shows someone gets season alerts for. Callers pass `now` in milliseconds.
 * `maxFollowed` is for tests.
 */
function createSeasonAlertsStore(db, {maxFollowed = MAX_FOLLOWED} = {}) {
  const shows = db.collection(ALERT_SHOWS);
  const control = db.doc(CONTROL);
  const openPlaces = Math.floor(maxFollowed * OPEN_SHARE);
  const showRef = id => shows.doc(String(id));
  const followedCount = async (reader = query => query.get()) => (await reader(shows.count())).data().count;

  // Marks the shows that are already followed as still wanted, and resolves to
  // the others.
  async function markWanted(ids, now) {
    const missing = [];
    for (const chunk of chunks(ids)) {
      missing.push(...await withTransientRetry(() => db.runTransaction(async tx => {
        const snapshots = await tx.getAll(...chunk.map(showRef));
        for (const snapshot of snapshots) {
          if (snapshot.exists && !(snapshot.data().wantedAt > now - WANTED_FRESH)) tx.update(snapshot.ref, {wantedAt: now});
        }
        return chunk.filter((_, i) => !snapshots[i].exists);
      })));
    }
    return missing;
  }

  // Which of `ids` are in our catalog.
  async function inCatalog(ids, reader) {
    const listed = new Set();
    for (const chunk of chunks(ids)) {
      const snapshots = await reader.getAll(...chunk.map(id => db.doc(showPath(id))), {fieldMask: ["showID"]});
      snapshots.forEach((snapshot, i) => { if (snapshot.exists) listed.add(chunk[i]); });
    }
    return listed;
  }

  // Follows as many of `ids` as fit, and resolves to the ones that are followed
  // now. `limits` is as in `follow`. The catalog is only read when there may be
  // too little room for shows outside it.
  async function add(ids, {now, limits}) {
    const followed = [];
    for (const chunk of chunks(ids)) {
      followed.push(...await withTransientRetry(() => db.runTransaction(async tx => {
        const snapshots = await tx.getAll(...chunk.map(showRef));
        const missing = chunk.filter((_, i) => !snapshots[i].exists);
        if (!missing.length) return chunk;
        const total = await followedCount(query => tx.get(query));
        const share = limits ? await limits(refs => tx.getAll(...refs)) : null;
        const room = Math.min(openPlaces - total, share?.room ?? Infinity);
        const listed = ids.length > room ? await inCatalog(missing, tx) : new Set();
        const added = missing.filter(id => listed.has(id)).slice(0, Math.max(0, maxFollowed - total));
        const others = missing.filter(id => !listed.has(id))
            .slice(0, Math.max(0, Math.min(room, openPlaces - total - added.length)));
        added.push(...others);
        if (others.length) share?.take(tx, others.length);
        for (const id of added) {
          tx.create(showRef(id), {showID: id, addedAt: now, wantedAt: now, nextCheckAt: now,
            eventDay: addDays(dayOf(now), NEW_SHOW_DAYS), days: []});
        }
        return [...chunk.filter((_, i) => snapshots[i].exists), ...added];
      })));
    }
    return followed;
  }

  /**
   * Follows shows. The ones in our catalog fit as long as the list has places.
   * The others also have `limits`, which is from followLimits in
   * season-alerts-devices.js, when one person asks. Returns counts: `added`, and
   * `refused` for lack of room.
   */
  async function follow(showIDs, {now, limits}) {
    const missing = await markWanted(requireIDs(showIDs), now);
    const added = (await add(missing, {now, limits})).length;
    return {added, refused: missing.length - added};
  }

  // Deletes the shows nobody wanted since `since`. A show that changed after it
  // was read is kept.
  async function removeUnwanted(since) {
    const stale = await shows.where("wantedAt", "<", since).select().get();
    let removed = 0;
    for (const chunk of chunks(stale.docs)) {
      const results = await Promise.allSettled(chunk.map(doc => doc.ref.delete({lastUpdateTime: doc.updateTime})));
      for (const {status, reason} of results) {
        if (status === "fulfilled") removed++;
        else if (reason?.code !== FAILED_PRECONDITION && reason?.code !== NOT_FOUND) throw reason;
      }
    }
    return removed;
  }

  return {
    follow,

    /**
     * Whether alerts are on, and the shows blocked by hand. Read it before
     * every batch. Anything but a readable `enabled: true` is off, and so is a
     * list of blocked shows with a mistake in it. `reason` says why it's off:
     * "off", "switch_invalid" or "switch_unreadable".
     */
    async readSwitch() {
      const off = reason => ({enabled: false, reason, blocked: new Set()});
      let data;
      try {
        data = (await db.doc(SWITCH).get()).data() ?? {};
      } catch {
        return off("switch_unreadable");
      }
      if (data.enabled !== true) return off("off");
      const listed = data.blockedShows ?? [];
      const blocked = Array.isArray(listed) ? listed.map(Number) : [NaN];
      return blocked.every(validShowID) ? {enabled: true, reason: null, blocked: new Set(blocked)} : off("switch_invalid");
    },

    /** Whether the pause that Search and show pages also obey is on. */
    async tmdbPaused({now}) {
      return await readTMDBBreaker(db) > now;
    },

    /**
     * Sets aside up to an hour's requests from this feature's own allowance.
     * Returns `{granted, reason, reservation}`: with none granted, `reason` is
     * "waiting" (after a 429) or "allowance". Pass `reservation` to
     * finishChecks. Requests of a run that never gets there stay counted.
     */
    startChecks({now}) {
      const reservation = randomUUID();
      return withTransientRetry(() => db.runTransaction(async tx => {
        const state = (await tx.get(control)).data() ?? {};
        // An earlier attempt was saved, but its answer got lost.
        if (state.open?.reservation === reservation) return {granted: state.open.granted, reason: null, reservation};
        if (state.waitUntil > now) return {granted: 0, reason: "waiting"};
        const hour = windowed(state.hour, now, HOUR);
        const day = windowed(state.day, now, DAY);
        const granted = Math.max(0, Math.min(MAX_CHECKS_PER_HOUR - hour.count, MAX_CHECKS_PER_DAY - day.count));
        if (!granted) return {granted, reason: "allowance"};
        hour.count += granted;
        day.count += granted;
        tx.set(control, {hour, day, open: {reservation, granted}}, {merge: true});
        return {granted, reason: null, reservation};
      }));
    },

    /**
     * Gives back the requests that weren't used. After a 429 it also sets how
     * long to wait, longer after each one in a row. A run that made requests
     * without one ends the row.
     * Calling it again for the same reservation changes nothing.
     */
    async finishChecks({reservation, used, throttled, now}) {
      await withTransientRetry(() => db.runTransaction(async tx => {
        const state = (await tx.get(control)).data() ?? {};
        if (!reservation || state.open?.reservation !== reservation) return;
        // Only startChecks moves the windows, so these are the ones it counted in.
        const unused = Math.max(0, state.open.granted - used);
        const update = {open: null};
        for (const key of ["hour", "day"]) update[key] = {count: Math.max(0, count(state[key].count) - unused)};
        if (throttled) {
          update.throttles = count(state.throttles) + 1;
          update.waitUntil = now + THROTTLE_WAITS[Math.min(update.throttles, THROTTLE_WAITS.length) - 1];
        } else if (used > 0) {
          update.throttles = 0;
        }
        tx.set(control, update, {merge: true});
      }));
    },

    pauseTMDB({now}) {
      return tripTMDBBreaker(db, {now, durationMs: BREAKER_MS});
    },

    /** The shows due for a check, closest events first. */
    async dueShows({now, limit}) {
      const due = await shows.where("eventDay", ">", "").where("nextCheckAt", "<=", now)
          .orderBy("eventDay").orderBy("nextCheckAt").limit(limit).get();
      return due.docs.map(doc => doc.data());
    },

    /** Saves a check. Returns false when the show was removed in the meantime. */
    async saveCheck(showID, fields) {
      try {
        await withTransientRetry(() => showRef(showID).update(fields));
        return true;
      } catch (error) {
        if (error?.code === NOT_FOUND) return false;
        throw error;
      }
    },

    /** How full the list is, and how many checks are late. */
    async health({now}) {
      const [followed, overdue] = await Promise.all([followedCount(),
        shows.where("nextCheckAt", "<=", now - OVERDUE_AFTER).count().get().then(result => result.data().count)]);
      return {followed, overdue, nearLimit: followed >= maxFollowed * WARNING_SHARE};
    },

    /**
     * The events that may be sent today, as a map from show ID to `{name,
     * events}`. `blocked` comes from readSwitch. Shows that weren't checked in
     * the last 24 hours are left out, and `unchecked` holds their IDs.
     */
    async loadEvents({now, blocked}) {
      if (!(blocked instanceof Set)) throw new TypeError("loadEvents needs the blocked shows");
      const found = await shows.where("days", "array-contains", dayOf(now)).get();
      const result = {shows: new Map(), unchecked: new Set()};
      for (const doc of found.docs) {
        const {showID, name, tracked, checkedAt} = doc.data();
        if (blocked.has(showID)) continue;
        if (!recentlyChecked(checkedAt, now)) {
          result.unchecked.add(showID);
          continue;
        }
        const events = openEvents(tracked, now);
        if (name && events.length) result.shows.set(showID, {name, events});
      }
      return result;
    },

    /** When a sending run last went well (or alerts were off), and whether the weekly pass is due. */
    async runState({now}) {
      const {goodRunAt = null, sweep, sweptAt} = (await control.get()).data() ?? {};
      return {goodRunAt, sweepDue: Boolean(sweep) || !(sweptAt > now - SWEEP_EVERY)};
    },

    async noteGoodRun({now}) {
      await control.set({goodRunAt: now}, {merge: true});
    },

    /**
     * The weekly pass over everyone's shows: follows the missing ones and, only
     * after the last page, removes those that nobody has any more.
     *
     * `readPage(cursor)` returns `{lists, next}`: the shows of some phones and
     * accounts, a list for each, and the cursor of the next page or null after
     * the last one. The first cursor is null. If the deadline passes or anything
     * throws, nothing is removed and the next call goes on from the last page
     * that was saved. Only a failure while deleting can leave some shows already
     * removed, all of them unwanted; the next call reads the last page again and
     * finishes. Shows that are already followed stay, whatever the limits say.
     *
     * Shows in our catalog are added first, and the others at the end of the call,
     * one from each list in turn, with the lists in random order.
     * Returns `{complete, added, waiting, removed}`, where `waiting` counts the
     * shows that didn't fit and have to wait for the next pass.
     */
    async sweep({readPage, now, deadline = Infinity, clock = Date.now}) {
      const saved = (await control.get()).data()?.sweep;
      const startedAt = saved?.startedAt ?? now;
      let cursor = saved?.cursor ?? null;
      let added = 0;
      const found = new Set();
      const followed = new Set();
      const offered = [];
      // Counted next to the pass's place, so it holds for a pass in several calls.
      const limits = async read => {
        const before = count((await read([control]))[0].data()?.sweep?.added);
        return {room: SWEEP_ADDED - before,
          take: (tx, taken) => tx.set(control, {sweep: {added: before + taken}}, {merge: true})};
      };
      const addAll = async (ids, options) => {
        const done = await add([...ids], {now, ...options});
        added += done.length;
        for (const id of done) followed.add(id);
      };
      const finish = async () => {
        const lists = shuffled(offered);
        const inTurn = Array.from({length: SWEEP_ADDED_PER_LIST}, (_, i) => lists.flatMap(ids => ids[i] ?? [])).flat();
        await addAll([...new Set(inTurn)].slice(0, SWEEP_ADDED), {limits});
        return {complete: false, added, waiting: found.size - followed.size, removed: 0};
      };
      if (!saved) await control.set({sweep: {startedAt, cursor, added: 0}}, {merge: true});
      do {
        if (clock() >= deadline) return finish();
        const page = await readPage(cursor);
        const next = page?.next;
        // A page that forgets to say whether it is the last one isn't the last one.
        if (next !== null && !(typeof next === "string" && next && next !== cursor)) {
          throw new TypeError("Invalid page cursor");
        }
        const lists = page.lists.map(requireIDs);
        // Popular shows are on many phones; once per call is enough.
        const fresh = [...new Set(lists.flat())].filter(id => !found.has(id));
        const missing = new Set(await markWanted(fresh, now));
        for (const id of fresh) {
          found.add(id);
          if (!missing.has(id)) followed.add(id);
        }
        await addAll(await inCatalog([...missing], db));
        for (const list of lists) offered.push(list.filter(id => !followed.has(id)).slice(0, SWEEP_ADDED_PER_LIST));
        cursor = next;
        if (cursor !== null) await control.set({sweep: {startedAt, cursor}}, {merge: true});
      } while (cursor !== null);
      const result = await finish();
      const removed = await removeUnwanted(startedAt - SWEEP_GRACE);
      await control.set({sweep: null, sweptAt: startedAt}, {merge: true});
      return {...result, complete: true, removed};
    },
  };
}

/** Turns season alerts off for the budget shutoff, and resolves to whether they were on. Only an operator turns them on. */
function switchOffSeasonAlerts(db) {
  return db.runTransaction(async tx => {
    const ref = db.doc(SWITCH);
    if ((await tx.get(ref)).data()?.enabled !== true) return false;
    tx.set(ref, {enabled: false}, {merge: true});
    return true;
  });
}

module.exports = {createSeasonAlertsStore, switchOffSeasonAlerts, ALERT_SHOWS, CONTROL, SWITCH, MAX_FOLLOWED, MAX_CHECKS_PER_HOUR,
  MAX_CHECKS_PER_DAY, THROTTLE_WAITS, OVERDUE_AFTER, SWEEP_ADDED, SWEEP_ADDED_PER_LIST, shuffled, windowed,
  validShowID};
