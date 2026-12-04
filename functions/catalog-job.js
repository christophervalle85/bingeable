"use strict";

const {isDeepStrictEqual} = require("node:util");
const {evaluateReadiness} = require("./catalog-readiness");
const {mapShowDocument, mapSeasonDocument} = require("./catalog-metadata");
const {nextCatalogCheck} = require("./catalog-schedule");
const {CONTROL, showPath, workPath, evidencePath} = require("./catalog-store");

const HOUR = 3600000;
const DAY = 24 * HOUR;
const MAX_TITLES = 30;
const MAX_FEED_PAGES = 12;
const MAX_SEASONS_PER_TURN = 20;
const EPISODES_PER_CHUNK = 250;
const iso = (ms) => new Date(ms).toISOString();
const validID = (value) => Number.isSafeInteger(value) && value > 0;
const remaining = (source) => source.remainingRequests ?? Infinity;

function pick(source, fields) {
  return Object.fromEntries(fields.filter((key) => source[key] !== undefined).map((key) => [key, source[key]]));
}

function compactDetail(show, id) {
  if (show?.id !== id || !Array.isArray(show.seasons) || typeof show.status !== "string" ||
      !Number.isSafeInteger(show.number_of_seasons) || show.number_of_seasons < 0 ||
      !Number.isSafeInteger(show.number_of_episodes) || show.number_of_episodes < 0 ||
      !Object.hasOwn(show, "next_episode_to_air") || (show.next_episode_to_air !== null &&
        (typeof show.next_episode_to_air !== "object" || Array.isArray(show.next_episode_to_air)))) {
    throw new Error("Invalid series inventory for " + id);
  }
  const detail = pick(show, ["id", "name", "status", "overview", "poster_path", "backdrop_path", "last_air_date",
    "next_episode_to_air", "last_episode_to_air", "number_of_seasons", "number_of_episodes", "genres", "networks", "origin_country",
    "vote_average", "vote_count"]);
  for (const key of ["next_episode_to_air", "last_episode_to_air"]) {
    if (detail[key] && typeof detail[key] === "object") {
      detail[key] = pick(detail[key], ["id", "season_number", "episode_number", "episode_type", "air_date"]);
    }
  }
  // A malformed regular inventory must not turn into an apparently complete
  // smaller series after filtering. TMDB uses season zero for specials.
  if (show.seasons.some((s) => !s || (s.season_number !== 0 && !validID(s.season_number))) ||
      new Set(show.seasons.map((s) => s.season_number)).size !== show.seasons.length) {
    throw new Error("Invalid series season numbers");
  }
  detail.seasons = show.seasons.filter((s) => s.season_number !== 0)
      .map((s) => pick(s, ["id", "season_number", "name", "air_date", "episode_count"]));
  return detail;
}

function mergeWindow(old, day) {
  return {startDate: old && old.startDate < day ? old.startDate : day,
    endDate: old && old.endDate > day ? old.endDate : day};
}

function permanentRangeStatus(status) {
  return [400, 404, 410, 416, 422].includes(status);
}

async function resumeChangeFeed(ctx, cursor, today) {
  if (cursor.page > 1 && !cursor.restarted) {
    // A previously available page can disappear as TMDB's results change.
    const first = {...cursor, page: 1, restarted: true};
    await ctx.store.apply(ctx.token, [[CONTROL, {feed: first}]]);
    return first;
  }
  if (cursor.day >= today) return null;
  const gap = {from: cursor.day, through: iso(Date.parse(today) - DAY).slice(0, 10)};
  const cutoff = iso(Date.parse(today));
  const current = ctx.control.repair;
  let repair = current || {through: cutoff, after: null};
  // An additional gap during a sweep may affect titles already visited.
  if (current && current.through < cutoff) repair = {...current, repeatThrough: cutoff};
  const feed = {day: today, page: 1, open: true};
  await ctx.store.apply(ctx.token, [[CONTROL, {feed, lastChangeGap: gap, repair}]]);
  ctx.control.repair = repair;
  ctx.control.lastChangeGap = gap;
  ctx.stats.changeGaps++;
  ctx.stats.errors.push("Missing TV change coverage from " + gap.from + " through " + gap.through);
  return feed;
}

async function readChangePage(source, day, page) {
  let data;
  try {
    data = await source.listChanges({startDate: day, endDate: day, page});
  } catch (error) {
    const status = error?.status;
    if (Number.isInteger(status) && status >= 400 && status <= 599) {
      return {reason: "http_error", httpStatus: status};
    }
    return {reason: error instanceof SyntaxError ? "invalid_json" : "request_failed"};
  }
  if (!Array.isArray(data?.results) || !Number.isInteger(data.total_pages) || data.total_pages < 0) {
    return {data, reason: "invalid_page"};
  }
  if (page > Math.max(1, data.total_pages)) return {data, reason: "page_out_of_range"};
  if (data.page !== page) return {data, reason: "unexpected_page"};
  return {data};
}

// Only bounded, allowlisted facts enter the existing run summary. In particular,
// a locally detected range mismatch is not an HTTP 416 response.
function changeFeedDiagnostic(cursor, result, previousTotalPages, reason) {
  const count = (value) => Number.isSafeInteger(value) && value >= 0 ? value : null;
  const {data, httpStatus} = result;
  return {
    reason,
    day: typeof cursor.day === "string" && /^\d{4}-\d{2}-\d{2}$/.test(cursor.day) ? cursor.day : null,
    requestedPage: count(cursor.page),
    restarted: cursor.restarted === true,
    returnedPage: count(data?.page),
    totalPages: count(data?.total_pages),
    totalResults: count(data?.total_results),
    itemCount: Array.isArray(data?.results) ? data.results.length : null,
    previousTotalPages: count(previousTotalPages),
    ...(httpStatus === undefined ? {} : {httpStatus}),
  };
}

async function collectChanges(ctx, control) {
  const {store, source, token, now, stats} = ctx;
  const today = now.slice(0, 10);
  let cursor = control.feed ?? {day: today, page: 1, open: true};
  if (cursor.open && cursor.day < today) cursor = {...cursor, page: 1, open: false};
  const priority = new Set();
  let previousTotalPages = null;
  // Leave transport capacity for show work even when change volume is high.
  const limit = Math.min(MAX_FEED_PAGES, Math.max(1, Math.floor(remaining(source) / 5)));
  for (let i = 0; i < limit && remaining(source) > 0 && ctx.hasTime(); i++) {
    const requested = cursor;
    const {day, page} = requested;
    const result = await readChangePage(source, day, page);
    const {data} = result;
    const report = (reason) => {
      stats.changeFeedDiagnostic = changeFeedDiagnostic(requested, result, previousTotalPages, reason);
    };
    let phase = "invalid_page";
    try {
      if (result.reason) {
        let resume;
        if (result.reason === "page_out_of_range" || permanentRangeStatus(result.httpStatus)) {
          phase = "checkpoint_failed";
          resume = await resumeChangeFeed(ctx, requested, today);
        }
        if (!resume) {
          phase = result.reason;
          throw new Error("Change feed unavailable");
        }
        if (resume.day !== day) report(result.reason);
        cursor = resume;
        previousTotalPages = null;
        continue;
      }
      const ids = [...new Set(data.results.map((r) => r.id).filter(validID))];
      phase = "storage_read_failed";
      const known = await store.knownShows(ids);
      const changes = [];
      for (const id of known) {
        const w = await store.readWork(id);
        const window = mergeWindow(w?.window, day);
        priority.add(id);
        const dueAt = w?.dueAt && w.dueAt < now ? w.dueAt : now;
        if (!isDeepStrictEqual(w?.window, window) || dueAt !== w?.dueAt) {
          changes.push([workPath(id), {window, dueAt}]);
        }
      }
      const done = page >= data.total_pages;
      if (!done) cursor = {...cursor, day, page: page + 1, open: day === today};
      else if (day === today) cursor = {day, page: 1, open: true};
      else {
        const nextDay = iso(Date.parse(day) + DAY).slice(0, 10);
        cursor = {day: nextDay, page: 1, open: nextDay === today};
      }
      // Queue work before (atomically with) moving past this page. Re-process an
      // open UTC day because TMDB's range filters are calendar dates.
      changes.push([CONTROL, {feed: cursor}]);
      phase = "checkpoint_failed";
      await store.apply(token, changes);
      previousTotalPages = done ? null : data.total_pages;
      stats.changePages++;
      if (done && day === today) break;
    } catch (error) {
      report(phase);
      throw error;
    }
  }
  return priority;
}

async function enqueueNew(ctx, ids) {
  const additions = [];
  for (const id of new Set(ids)) {
    if (validID(id) && !await ctx.store.readWork(id)) additions.push([workPath(id), {dueAt: ctx.now}]);
  }
  if (additions.length) await ctx.store.apply(ctx.token, additions);
}

async function seedLegacy(ctx, control) {
  if (control.scanDone) return;
  // Reserve a small, finite part of each tick for legacy rows without a queue
  // entry. Document-ID traversal needs no migration or new compound index.
  const ids = await ctx.store.scan(control.scanAfter ?? null, 8);
  await enqueueNew(ctx, ids.map(Number));
  await ctx.store.apply(ctx.token, [[CONTROL, {scanAfter: ids.at(-1) ?? null, scanDone: ids.length < 8}]]);
}

async function reconcileGap(ctx) {
  const repair = ctx.control.repair;
  if (!repair) return;
  const ids = await ctx.store.scan(repair.after, 8);
  const writes = [];
  for (const key of ids) {
    const id = Number(key);
    if (!validID(id)) continue;
    const w = await ctx.store.readWork(id);
    // A fresh full generation already covers this interval. Allow post-gap
    // staging to finish; clearing it could throw away several runs' work.
    if (w?.active?.observedAt >= repair.through || w?.stage?.observedAt >= repair.through) continue;
    const dueAt = w?.dueAt && w.dueAt < ctx.now ? w.dueAt : ctx.now;
    writes.push([workPath(id), {stage: null, forceSeasonRefresh: true, dueAt, refreshDueAt: dueAt}]);
    ctx.stats.recoveryQueued++;
  }
  const next = ids.length === 8 ? {...repair, after: ids.at(-1)} :
      repair.repeatThrough ? {through: repair.repeatThrough, after: null} : null;
  writes.push([CONTROL, {repair: next}]);
  await ctx.store.apply(ctx.token, writes);
}

function invalidate(summary, at) {
  return {...summary, label: null, fullSeries: false, fullSeasons: [], verifiedSeasonCount: 0,
    watchThroughSeason: 0, fullSeasonCount: null, expiresAt: at, invalidatedAt: at};
}

async function checkChange(ctx, w, current) {
  const {source, token, store, now} = ctx;
  if (!w.window) return false;
  const span = Date.parse(w.window.endDate) - Date.parse(w.window.startDate);
  let change = {relevant: true};
  if (span < 14 * DAY) {
    try {
      change = await source.changes(w.id, w.window);
    } catch (error) {
      // An unqueryable historical window cannot prove an edit was cosmetic.
      // Refetch the current evidence instead of retrying an expired range.
      if (!permanentRangeStatus(error?.status) || w.window.startDate >= now.slice(0, 10)) throw error;
    }
  }
  const date = Date.parse(change.changedAt);
  const seen = Number.isFinite(date) && date <= Date.parse(w.lastChangeAt);
  const relevant = change.relevant && !seen;
  const fields = {window: null};
  const updates = [];
  if (relevant) {
    fields.stage = null;
    fields.forceSeasonRefresh = true;
    fields.dueAt = now;
    fields.refreshDueAt = now;
    if (Number.isFinite(date)) fields.lastChangeAt = iso(date);
    if (current?.readiness && (current.readiness.label || current.readiness.fullSeasonCount != null)) updates.push([showPath(w.id), {readiness: invalidate(current.readiness, now)}]);
  } else {
    fields.dueAt = w.refreshDueAt ?? (current?.readiness?.fullSeries ? null : now);
  }
  Object.assign(w, fields);
  updates.push([workPath(w.id), fields]);
  await store.apply(token, updates);
  return relevant;
}

function regularSeasonsForFetch(detail, reference) {
  if (["planned", "pilot"].includes(detail.status.trim().toLowerCase())) return [];
  const today = reference.slice(0, 10);
  const next = detail.next_episode_to_air;
  if (next !== null && !validID(next?.season_number)) return [];
  return [...new Set(detail.seasons.filter((season) =>
    validID(season.episode_count) && (!season.air_date || season.air_date < today)
    && next?.season_number !== season.season_number).map((s) => s.season_number))];
}

async function readSeason(store, id, number, {slot, count}) {
  const episodes = [];
  for (let i = 0; i < count; i++) {
    const chunk = await store.readEvidence(id, slot, number + "-" + i);
    if (!Array.isArray(chunk?.episodes)) throw new Error("Missing staged season evidence");
    episodes.push(...chunk.episodes);
  }
  return {season_number: number, episodes};
}

function incompleteInventory() {
  const error = new Error("Inconsistent season inventory");
  error.code = "INCOMPLETE_INVENTORY";
  return error;
}

async function stageSeason(ctx, work, stage, expected) {
  const number = expected.season_number;
  const raw = await ctx.source.season(work.id, number);
  if (raw?.season_number !== number || (raw.show_id != null && raw.show_id !== work.id) ||
      (raw.id != null && expected.id != null && raw.id !== expected.id) ||
      !Array.isArray(raw.episodes) || raw.episodes.length !== expected.episode_count) throw incompleteInventory();
  const numbers = new Set();
  const episodes = raw.episodes.map((e) => {
    if (!e || (e.show_id != null && e.show_id !== work.id) || e.season_number !== number ||
        !validID(e.episode_number) || e.episode_number > expected.episode_count || numbers.has(e.episode_number)) {
      throw incompleteInventory();
    }
    numbers.add(e.episode_number);
    return pick(e, ["id", "show_id", "season_number", "episode_number", "air_date", "episode_type"]);
  });
  const slot = work.active?.parts[number]?.slot === "a" ? "b" : "a";
  const count = Math.max(1, Math.ceil(episodes.length / EPISODES_PER_CHUNK));
  const updates = [];
  for (let i = 0; i < count; i++) {
    const key = number + "-" + i;
    updates.push([evidencePath(work.id, slot, key), {
      episodes: episodes.slice(i * EPISODES_PER_CHUNK, (i + 1) * EPISODES_PER_CHUNK),
    }]);
  }
  // The progress pointer is written last. An interrupted chunk group can
  // safely be overwritten when this season is retried.
  const parts = {...stage.parts, [number]: {slot, count, observedAt: ctx.now}};
  while (updates.length > 300) await ctx.store.apply(ctx.token, updates.splice(0, 300));
  updates.push([workPath(work.id), {stage: {...stage, parts}}]);
  await ctx.store.apply(ctx.token, updates);
  stage.parts = parts;
}

async function refreshTitle(ctx, w) {
  const {store, source, token, now, stats} = ctx;
  const current = await store.readShow(w.id);
  const lastGap = ctx.control.lastChangeGap;
  if (w.stage && lastGap && Date.parse(w.stage.observedAt) < Date.parse(lastGap.through) + DAY) {
    // A first-generation title has no published show for the recovery scan to
    // find. Reject any pre-gap stage here before it can become a durable claim.
    const reset = {stage: null, forceSeasonRefresh: true, dueAt: now, refreshDueAt: now};
    await store.apply(token, [[workPath(w.id), reset]]);
    Object.assign(w, reset);
  }
  await checkChange(ctx, w, current);
  if (w.dueAt === null || w.dueAt > now || remaining(source) <= 0) return;

  let stage = w.stage;
  let detail;
  if (!stage) {
    detail = compactDetail(await source.show(w.id), w.id);
    stage = {slot: w.active?.slot === "a" ? "b" : "a", observedAt: now, parts: {}};
    await store.apply(token, [[evidencePath(w.id, stage.slot, "show"), {detail}],
      [workPath(w.id), {stage}]]);
  } else {
    detail = (await store.readEvidence(w.id, stage.slot, "show"))?.detail;
    if (!detail) throw new Error("Missing staged series evidence");
  }
  const oldDetail = w.active && (await store.readEvidence(w.id, w.active.slot, "show"))?.detail;
  const legacyRows = new Map((oldDetail?.seasons || []).map((s) => [s.season_number, s]));
  const headers = new Map(detail.seasons.map((s) => [s.season_number, s]));
  const evidenceLife = detail.status === "Ended" && detail.next_episode_to_air === null ? 7 * DAY : DAY;
  let fetched = 0;
  const numbers = regularSeasonsForFetch(detail, stage.observedAt);
  for (const number of numbers) {
    if (Object.hasOwn(stage.parts, number)) continue;
    const oldPart = w.active?.parts[number];
    if (!w.forceSeasonRefresh && oldPart && current?.readiness?.fullSeasons?.includes(number) &&
        isDeepStrictEqual(legacyRows.get(number), headers.get(number)) &&
        Date.parse(now) < Date.parse(oldPart.observedAt) + evidenceLife) {
      // Point at this season's active slot. New data for a future generation
      // is written to the other slot for this specific season.
      stage.parts[number] = oldPart;
      continue;
    }
    if (remaining(source) <= 0 || fetched === MAX_SEASONS_PER_TURN || !ctx.hasTime()) {
      const dueAt = iso(Date.parse(now) + 1);
      await store.apply(token, [[workPath(w.id), {dueAt, refreshDueAt: dueAt}]]);
      stats.deferred++;
      return;
    }
    await stageSeason(ctx, w, stage, headers.get(number));
    fetched++;
  }
  const seasons = [];
  let oldest = stage.observedAt;
  for (const number of numbers) {
    const part = stage.parts[number];
    if (part.observedAt < oldest) oldest = part.observedAt;
    seasons.push(await readSeason(store, w.id, number, part));
  }
  // Reusing a current inventory never renews its original observation time.
  const readiness = evaluateReadiness({show: detail, seasons}, oldest, now);
  readiness.sourceObservedAt = stage.observedAt;
  const {dueAt, unconfirmedChecks} = nextCatalogCheck({show: detail, readiness, observedAt: stage.observedAt,
    now, unconfirmedChecks: w.unconfirmedChecks || 0});
  const observation = new Date(stage.observedAt);
  const legacyWrites = [];
  for (const season of detail.seasons) {
    if (!isDeepStrictEqual(legacyRows.get(season.season_number), season)) {
      legacyWrites.push([showPath(w.id) + "/seasons/" + season.season_number, mapSeasonDocument(season, observation)]);
    }
  }
  const publication = {id: w.id, observedAt: stage.observedAt};
  while (legacyWrites.length > 300) {
    if (!await store.apply(token, legacyWrites.splice(0, 300), publication)) break;
  }
  legacyWrites.push([showPath(w.id), {...mapShowDocument(w.id, detail, observation), readiness}],
      [workPath(w.id), {stage: null, active: stage, dueAt, refreshDueAt: dueAt, failures: 0, unconfirmedChecks, forceSeasonRefresh: false}]);
  if (await store.apply(token, legacyWrites, publication)) {
    stats.published++;
  } else {
    // Another catalog writer has already fetched more recent series facts.
    await store.apply(token, [[workPath(w.id), {stage: null, dueAt: now, refreshDueAt: now}]]);
    stats.deferred++;
  }
}

async function runCatalogJob({store, source, now = new Date(), titleLimit = MAX_TITLES}) {
  const time = new Date(now).toISOString();
  if (!Number.isSafeInteger(titleLimit) || titleLimit < 1 || titleLimit > MAX_TITLES) {
    throw new Error("Catalog titleLimit must be between 1 and 30");
  }
  const lease = await store.acquire(time);
  if (!lease) return {skipped: true};
  const stats = {attempted: 0, published: 0, deferred: 0, failed: 0, changePages: 0, changeGaps: 0, recoveryQueued: 0, errors: []};
  // Leave a minute within the function timeout to persist progress and release
  // the lease. Wall time for execution is separate from the evidence clock.
  const deadline = performance.now() + 480000;
  const ctx = {...lease, store, source, now: time, stats, hasTime: () => performance.now() < deadline};
  const {token, control} = lease;
  try {
    let priority = new Set();
    try { priority = await collectChanges(ctx, control); }
    catch { stats.errors.push("Change feed unavailable"); }
    if (remaining(source) >= 2 && ctx.hasTime()) {
      try { await enqueueNew(ctx, await source.discover()); }
      catch { stats.errors.push("Discovery unavailable"); }
    }
    await seedLegacy(ctx, control);
    await reconcileGap(ctx);
    const due = await store.due(time, titleLimit);
    // Give the oldest due title first access to the request budget. Mix in
    // recent changes while retaining most of the slots for chronological work.
    const selection = new Map();
    function select(row) {
      if (row && selection.size < titleLimit) selection.set(row.id, row);
    }
    select(due.shift());
    const changeSlots = Math.floor(titleLimit / 3);
    let chosenChanges = 0;
    for (const id of priority) {
      if (selection.size === titleLimit || chosenChanges === changeSlots) break;
      if (selection.has(id)) continue;
      const row = await store.readWork(id);
      if (!row?.dueAt || row.dueAt > time) continue;
      select({id, ...row});
      chosenChanges++;
      select(due.shift());
      select(due.shift());
    }
    for (const row of due) select(row);
    for (const row of selection.values()) {
      if (remaining(source) <= 0 || !ctx.hasTime()) break;
      stats.attempted++;
      try { await refreshTitle(ctx, row); }
      catch (error) {
        stats.failed++;
        stats.errors.push("Refresh failed for show " + row.id);
        const failures = Math.min(3, (row.failures || 0) + 1);
        const dueAt = iso(Date.parse(time) + 6 * HOUR * 2 ** (failures - 1));
        const retry = {failures, dueAt, refreshDueAt: dueAt};
        if (error.code === "INCOMPLETE_INVENTORY") retry.stage = null;
        await store.apply(token, [[workPath(row.id), retry]]);
      }
    }
    await store.apply(token, [[CONTROL, {lastRun: time, token: null, leaseUntil: null}]]);
    return stats;
  } catch (error) {
    // Let a successor recover immediately on ordinary failure; a lost lease
    // must never be released by its previous owner.
    await store.apply(token, [[CONTROL, {token: null, leaseUntil: null}]]).catch(() => {});
    throw error;
  }
}

module.exports = {runCatalogJob};
