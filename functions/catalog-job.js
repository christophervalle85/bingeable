"use strict";

const {isDeepStrictEqual} = require("node:util");
const {evaluateReadiness, evaluateSeasonProofs} = require("./catalog-readiness");
const {mapShowDocument, mapSeasonDocument} = require("./catalog-metadata");
const {inspectSeasonInventory} = require("./season-inventory");
const {nextCatalogCheck, nextEvidenceCheck, evidenceDue, freshUntil, seasonCopyStale, HINT_SPACING} = require("./catalog-schedule");
const {CONTROL, showPath, workPath, evidencePath} = require("./catalog-store");
const {DEV_PROJECT} = require("./catalog-projects");
const {SEASON_TIMEOUT_MS, SEASON_BATCH_TIMEOUT_MS, SEASON_BATCH_MAX_SEASONS} = require("./catalog-source");
const {INTAKE_GENRES, INTAKE_THRESHOLD, INTAKE_MAX_ADMISSIONS, INTAKE_TIME_RESERVE_MS, INTAKE_LATE_TOLERANCE_MS,
  SHORTFALL_REASONS, normalizeGenreCursor, nextGenreCursor, intakeHeadroom, backlogCauses} = require("./genre-intake");
const {refreshErrorCode, MAX_REFRESH_FAILURES} = require("./refresh-errors");
const {createFeedMeasure, measureReport, finishFeedMeasure, MAX_PAGES_PER_DAY, MAX_TOTAL_RESULTS} = require("./catalog-feed");
const {publicReadiness} = require("./discover-page");
const {MAX_VISIBLE_IDS} = require("./discover-browse");

const HOUR = 3600000;
const DAY = 24 * HOUR;
// Shows refreshed per run. The default is production's cap; a caller may ask
// for up to MAX_TITLES (development's cap, from catalogRunCaps).
const DEFAULT_TITLES = 30;
const MAX_TITLES = 60;
const MAX_FEED_PAGES = 12;
const MAX_CHANGE_ROWS = 499; // Up to one queued write per row plus the atomic checkpoint.
// Seasons are fetched in batches sized from the staged headers. A show gets at
// most two planned batches before other selected titles get their turns.
const MAX_SEASON_BATCHES_PER_TURN = 2;
// Inside the work deadline, leave room for the two publications and the
// season evidence reads preceding a title write.
const PUBLISH_RESERVE_MS = 60000;
const FINALIZE_RESERVE_MS = 15000;
const MAX_EPISODES_PER_BATCH = 400;
// TMDB calls for one show's seasons per run, across batches, split halves and
// missing-season re-requests (not counting the show request itself).
const MAX_SEASON_CALLS_PER_TURN = 25;
const EPISODES_PER_CHUNK = 250;
// Legacy show records without a queue entry, queued per run. Reads only.
const LEGACY_SCAN_SIZE = 100;
// Concurrent queue-entry reads when queueing IDs.
const WORK_READ_CHUNK = 30;
// The job is scheduled every 6 hours. Outside development only the 12:00 UTC
// slot runs, so production keeps one run a day.
const SLOT_HOURS = 6;
const DAILY_SLOT_HOUR = 12;
// ---- Per-show evidence (CATALOG_SHOW_EVIDENCE, development only) ----
// A finished day's change list is read from this long after the day ends.
const HINT_SETTLE_MS = 6 * HOUR;
// The hint reader never goes further back than this many finished days.
const HINT_MAX_DAYS = 3;
// A page that fails in this many runs ends its day unread.
const HINT_MAX_TRIES = 2;
// Days summarised in the run log's hints.totals.
const HINT_TOTALS_DAYS = 4;
// Shows whose schedule is checked per run, in document-ID order. Reads only,
// plus one write for each show without a usable schedule.
const SWEEP_SIZE = 200;
// The ranked shows that count as on screen, with the last browse publish's list.
const VISIBLE_RANKED = 24;
// The weekly 404 retry earlier versions set. Only the sweep still reads it, so
// rows already waiting on one keep it.
const NOT_FOUND_RETRY_MS = 7 * DAY;
// A show TMDB answers 404 for at the failure cap is parked and checked again
// this long after. The row and its data are kept.
const PARK_RECHECK_MS = 30 * DAY;
const MAX_FAILURES = 3;
const DAY_PATTERN = /^\d{4}-\d{2}-\d{2}$/;
const iso = (ms) => new Date(ms).toISOString();
const validID = (value) => Number.isSafeInteger(value) && value > 0;
const remaining = (source) => source.remainingRequests ?? Infinity;
// Run-report counters. A caller's own stats object (the verification campaign)
// may not have them yet.
const bump = (stats, key, by = 1) => { stats[key] = (stats[key] ?? 0) + by; };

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

function gapCheckpoint(ctx, day, today, abandon) {
  const through = day === today || !abandon ? day : iso(Date.parse(today) - DAY).slice(0, 10);
  const cutoff = through === today ? ctx.now : iso(Date.parse(through) + DAY);
  const previous = ctx.control.lastChangeGap;
  if (previous && previous.from <= day && previous.through >= through && latestGapCutoff(previous) >= cutoff) return {};
  const current = ctx.control.repair;
  let repair = current;
  if (!current) repair = {through: cutoff, after: null};
  else if (current.through < cutoff && !(current.repeatThrough >= cutoff)) {
    repair = current.after ? {...current, repeatThrough: cutoff} : {through: cutoff, after: null};
  }
  return {lastChangeGap: {from: day, through, observedThrough: cutoff}, repair};
}

function pageProblem(data, cursor) {
  const page = cursor.page;
  if (!Array.isArray(data?.results) || !Number.isSafeInteger(data.total_pages) || data.total_pages < 0 ||
      (Object.hasOwn(data, "total_results") && (!Number.isSafeInteger(data.total_results) || data.total_results < 0))) {
    return "invalid_page";
  }
  if (page > Math.max(1, data.total_pages)) return "page_out_of_range";
  if (data.page !== page) return "unexpected_page";
  const rows = data.results;
  if (rows.length > MAX_CHANGE_ROWS || rows.some(row => !validID(row?.id))) return "invalid_page";
  if ((!rows.length && data.total_pages > 1) || (data.total_pages === 0 && rows.length)) return "inconsistent_count";
  if (page > 1 && cursor.expectedTotalPages === undefined) return "missing_page_context";
  if (cursor.expectedTotalPages !== undefined && (cursor.expectedTotalPages !== data.total_pages ||
      cursor.expectedTotalResults !== data.total_results)) return "changed_totals";
  const received = (cursor.receivedResults ?? 0) + rows.length;
  if (data.total_results !== undefined && (page >= data.total_pages ?
      received !== data.total_results : received + data.total_pages - page > data.total_results)) {
    return "inconsistent_count";
  }
  return null;
}

// `observe`, in measure mode, records the page's validated total; it never throws.
async function readChangePage(source, cursor, observe) {
  const {day, page} = cursor;
  let data;
  try {
    data = await source.listChanges({startDate: day, endDate: day, page});
  } catch (error) {
    const status = error?.status;
    if (Number.isInteger(status) && status >= 400 && status <= 599) {
      return {reason: "http_error", httpStatus: status};
    }
    // A body over the list's size cap is no page at all: fenced like any
    // other invalid page. Timeouts and transport failures stay transient.
    if (error?.code === "TMDB_RESPONSE_TOO_LARGE") return {reason: "invalid_page"};
    return {reason: error instanceof SyntaxError || error?.code === "TMDB_RESPONSE_MALFORMED" ?
      "invalid_json" : "request_failed"};
  }
  if (observe) observe(day, page, data);
  return {data, reason: pageProblem(data, cursor)};
}

// Only bounded, allowlisted facts enter the existing run summary. In particular,
// a locally detected range mismatch is not an HTTP 416 response.
function changeFeedDiagnostic(cursor, result, reason) {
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
    previousTotalPages: count(cursor.expectedTotalPages),
    ...(count(cursor.expectedTotalResults) === null ? {} : {previousTotalResults: cursor.expectedTotalResults}),
    ...(httpStatus === undefined ? {} : {httpStatus}),
  };
}

// A show on a failure retry or parked keeps the time the job gave it: a
// listing or a gap repair must not bring it back early.
const onRetry = w => (w?.failures > 0 || Boolean(w?.parkedAt)) && typeof w?.dueAt === "string";

function dayCoveredByParking(day, parkedAt) {
  return Date.parse(day) + DAY <= Date.parse(parkedAt);
}

async function changeWork(ctx, data, day) {
  const rows = Array.isArray(data?.results) ? data.results.slice(0, MAX_CHANGE_ROWS) : [];
  const ids = [...new Set(rows.map(row => row?.id).filter(validID))];
  const known = await ctx.store.knownShows(ids);
  const writes = [];
  const eligible = [];
  const measure = ctx.feedMeasure && ctx.stats.feedMeasure;
  for (const id of known) {
    const w = await ctx.store.readWork(id);
    if (dayCoveredByParking(day, w?.campaignParkedAt)) continue;
    if (ctx.showEvidence && checkedAfterSettle(w?.lastCheck, day)) continue;
    eligible.push(id);
    const window = mergeWindow(w?.window, day);
    // A show on a failure retry keeps its retry time: a listing must not bring
    // a show TMDB no longer has back every day. It still gets the window.
    const failing = onRetry(w);
    const dueAt = failing ? w.dueAt : ctx.showEvidence ? hintDueAt(w, ctx.now) :
      w?.dueAt && w.dueAt < ctx.now ? w.dueAt : ctx.now;
    if (!isDeepStrictEqual(w?.window, window) || dueAt !== w?.dueAt) {
      const fields = failing ? {window} : {window, dueAt};
      // When the title was first hidden by this window, for the caption report.
      if (!w?.window) {
        fields.windowAt = ctx.now;
        if (measure) {
          measure.windowsSet++;
          // Hidden again although already checked through the listed day.
          if (typeof w?.lastCheck?.through === "string" && w.lastCheck.through >= day) measure.rewindowed++;
        }
      }
      writes.push([workPath(id), fields]);
    }
  }
  return {known: eligible, writes};
}

// Whether a show's last change check already covered listed day `day`, and
// ran after that day's list had settled.
function checkedAfterSettle(lastCheck, day) {
  return typeof lastCheck?.through === "string" && DAY_PATTERN.test(lastCheck.through) && lastCheck.through >= day &&
    typeof lastCheck.at === "string" && Date.parse(lastCheck.at) >= Date.parse(day) + DAY + HINT_SETTLE_MS;
}

// A listing brings a show's check forward, but never closer than HINT_SPACING
// to its last refresh and never later than the time it already has.
function hintDueAt(w, now) {
  const time = Date.parse(now);
  const refreshed = Date.parse(w?.active?.observedAt);
  const hinted = Number.isFinite(refreshed) && refreshed <= time ? Math.max(time, refreshed + HINT_SPACING) : time;
  const existing = typeof w?.dueAt === "string" ? Date.parse(w.dueAt) : NaN;
  return existing <= hinted ? w.dueAt : iso(hinted);
}

function nextFeedPage(cursor, data, today) {
  if (cursor.page < data.total_pages) {
    const next = {...cursor, page: cursor.page + 1, expectedTotalPages: data.total_pages,
      receivedResults: (cursor.receivedResults ?? 0) + data.results.length};
    if (data.total_results !== undefined) next.expectedTotalResults = data.total_results;
    return next;
  }
  const day = cursor.day === today ? today : iso(Date.parse(cursor.day) + DAY).slice(0, 10);
  return {day, page: 1, open: day === today};
}

// ---- Show Detail change invalidation (DETAIL_CHANGE_INVALIDATION) ----------
//
// For each feed page read, the IDs on it get `changedAt` on their Show Detail
// index documents, and the feed's coverage is recorded for checkedAt. Coverage
// is the contiguous run of whole UTC days [from, through) whose every page was
// read cleanly AND looked up. A day with any problem (a failed lookup, a
// contradictory page, lost coverage, or pages missed before tracking began)
// breaks the run; the next clean day starts a new one. The state rides in the
// same transaction as the feed cursor, and never changes the cursor itself.

function detailCoverageState(control) {
  const day = control.detailCoverageDay;
  return {
    from: control.detailCoverageFrom ?? null,
    through: control.detailCheckedThrough ?? null,
    day: typeof day?.day === "string" ? day.day : null,
    ok: day?.ok === true,
    next: Number.isSafeInteger(day?.next) ? day.next : null,
  };
}

function nextDetailCoverage(previous, {day, page, restarted, ok, dayDone}) {
  let {from, through, ok: dayOk} = previous;
  // A day read from its first page starts clean. A replay of the same day
  // (`restarted`) keeps any earlier problem: edits may have been lost. Within
  // a day, only the page after the last one checked continues the run; any
  // other page (a gap left while tracking was off, a skip) breaks the day.
  if (previous.day !== day) dayOk = page === 1 && !restarted && ok;
  else if (page === 1 && !restarted) dayOk = ok;
  else dayOk = dayOk && ok && page === previous.next;
  if (dayDone) {
    const start = iso(Date.parse(day));
    const end = iso(Date.parse(day) + DAY);
    if (!dayOk) {
      from = null;
      through = null;
    } else {
      if (!from || through !== start) from = start;
      through = end;
    }
  }
  return {from, through, day, ok: dayOk, next: page + 1};
}

const coverageFields = coverage => ({detailCoverageFrom: coverage.from, detailCheckedThrough: coverage.through,
  detailCoverageDay: {day: coverage.day, ok: coverage.ok, next: coverage.next}});

// A change listed for `day` happened before that day ended, and before now.
const detailChangedAt = (day, now) => Math.min(Date.parse(day) + DAY, Date.parse(now));

async function expireDetailPage(ctx, data, day) {
  const {store, token} = ctx;
  const report = ctx.stats.detailChanges;
  if (!Array.isArray(data?.results)) return false;
  const ids = [...new Set(data.results.slice(0, MAX_CHANGE_ROWS).map(row => row?.id).filter(validID))];
  try {
    report.matched += await store.expireDetailShows(token, ids, detailChangedAt(day, ctx.now));
    report.pagesChecked++;
    return true;
  } catch {
    // Show Detail entries then expire on their own schedule; coverage stops.
    report.failures++;
    return false;
  }
}

async function collectChanges(ctx, control, priority) {
  const {store, source, token, now, stats} = ctx;
  const today = now.slice(0, 10);
  let cursor = control.feed ?? {day: today, page: 1, open: true};
  // A deployed legacy restarted cursor already witnessed a range loss. A
  // plain legacy continuation with unknown totals only needs a clean replay.
  let priorLoss = cursor.restarted === true && !cursor.restartedAt && cursor.expectedTotalPages === undefined;
  if (cursor.open && cursor.day < today) {
    const prior = cursor;
    cursor = {day: prior.day, page: 1, open: false};
    if (prior.expectedTotalPages !== undefined) cursor.expectedTotalPages = prior.expectedTotalPages;
    if (prior.expectedTotalResults !== undefined) cursor.expectedTotalResults = prior.expectedTotalResults;
  }
  // Leave transport capacity for show work even when change volume is high.
  const limit = Math.min(MAX_FEED_PAGES, Math.max(1, Math.floor(remaining(source) / 5)));
  for (let i = 0; i < limit && remaining(source) > 0 && ctx.hasTime(); i++) {
    const {day, page} = cursor;
    bump(stats, "feedRequests");
    const result = await readChangePage(source, cursor, ctx.feedMeasure?.observe);
    const {data, reason} = result;
    const diagnose = failure => changeFeedDiagnostic(cursor, result, failure);
    if (reason === "request_failed" || (reason === "http_error" && !permanentRangeStatus(result.httpStatus))) {
      stats.changeFeedDiagnostic = diagnose(reason);
      throw new Error("Change feed unavailable");
    }
    let phase = "storage_read_failed";
    try {
      // A contradictory page cannot prove coverage, but known IDs it actually
      // returned still deserve a check. Publish the queue and cursor together.
      const {known, writes} = data ? await changeWork(ctx, data, day) : {known: [], writes: []};
      const replay = reason && (!cursor.restarted || reason === "missing_page_context");
      const abandon = reason && !replay;
      let checkpoint;
      if (!reason) checkpoint = {feed: nextFeedPage(cursor, data, today)};
      else if (replay) checkpoint = {feed: {day, page: 1, open: day === today, restarted: true, restartedAt: now}};
      else checkpoint = {feed: {day: today, page: 1, open: true}};

      // Even a clean replay of a smaller page set cannot recover edits that
      // disappeared before the replay. Fence that gap in the same transaction.
      const coverageLost = abandon || priorLoss ||
          ["changed_totals", "inconsistent_count", "unexpected_page", "page_out_of_range"].includes(reason) ||
          (reason && cursor.expectedTotalPages !== undefined);
      if (coverageLost) Object.assign(checkpoint, gapCheckpoint(ctx, day, today, abandon));
      const finishedToday = !reason && day === today && page >= data.total_pages;
      checkpoint.feedCurrent = finishedToday;
      if (finishedToday) checkpoint.feedHealthyThrough = now;
      let detailCoverage;
      if (ctx.detailCoverage) {
        const looked = data ? await expireDetailPage(ctx, data, day) : false;
        detailCoverage = nextDetailCoverage(ctx.detailCoverage, {day, page, restarted: cursor.restarted === true,
          ok: looked && !reason && !coverageLost, dayDone: !reason && day < today && page >= data.total_pages});
        Object.assign(checkpoint, coverageFields(detailCoverage));
      }
      phase = "checkpoint_failed";
      await store.apply(token, [...writes, [CONTROL, checkpoint]]);
      if (detailCoverage) ctx.detailCoverage = detailCoverage;
      for (const id of known) priority.add(id);
      if (!reason) stats.changePages++;
      if (coverageLost) stats.changeFeedDiagnostic = diagnose(reason || "prior_range_failure");
      priorLoss = false;
      if (checkpoint.lastChangeGap) {
        const gap = checkpoint.lastChangeGap;
        const warning = "Missing TV change coverage from " + gap.from + " through " + gap.through;
        if (stats.changeGaps && control.lastChangeGap?.from === day) stats.errors[stats.errors.length - 1] = warning;
        else {
          stats.changeGaps++;
          stats.errors.push(warning);
        }
        Object.assign(control, checkpoint);
      }
      if (abandon || (!reason && day === today && page >= data.total_pages)) break;
      cursor = checkpoint.feed;
    } catch (error) {
      stats.changeFeedDiagnostic = diagnose(phase);
      throw error;
    }
  }
}

// ---- Change hints (CATALOG_SHOW_EVIDENCE) ----------------------------------
//
// With per-show evidence the change list only brings a show's check forward.
// Finished UTC days are read once each, a page at a time, from HINT_SETTLE_MS
// after the day ends; today's list is never read. A page is TMDB's word, not
// ours: pages that disagree, rows without an ID and a page past the end are
// counted in the run log and otherwise ignored. Nothing here records a gap,
// replays a day or fails the run.

// The stored cursor if it is one this reader could have written, else a fresh
// one at yesterday. A cursor more than HINT_MAX_DAYS back jumps forward. A
// cursor on today is the reader at rest: today is never requested, and the
// day starts at its first page once it has settled.
function hintCursor(stored, today, report) {
  const start = Date.parse(today);
  const fresh = {day: iso(start - DAY).slice(0, 10), page: 1, tries: 0};
  if (!stored || typeof stored.day !== "string" || !DAY_PATTERN.test(stored.day) ||
      !Number.isSafeInteger(stored.page) || stored.page < 1 || stored.page > MAX_PAGES_PER_DAY ||
      !Number.isSafeInteger(stored.tries) || stored.tries < 0 || stored.tries > HINT_MAX_TRIES) return fresh;
  const day = Date.parse(stored.day);
  if (!Number.isFinite(day) || iso(day).slice(0, 10) !== stored.day || day > start) return fresh;
  if (day === start) return {day: today, page: 1, tries: 0};
  const oldest = start - HINT_MAX_DAYS * DAY;
  if (day < oldest) {
    report.daysSkipped += Math.round((oldest - day) / DAY);
    return {day: iso(oldest).slice(0, 10), page: 1, tries: 0};
  }
  return {day: stored.day, page: stored.page, tries: stored.tries};
}

// One day's validated total_results as {day, min, max, distinct}, for at most
// HINT_TOTALS_DAYS days. Numbers only.
function noteHintTotal(report, seen, day, total) {
  if (!Number.isSafeInteger(total) || total < 0 || total > MAX_TOTAL_RESULTS) return;
  let entry = report.totals.find(row => row.day === day);
  if (!entry) {
    if (report.totals.length === HINT_TOTALS_DAYS) return;
    entry = {day, min: total, max: total, distinct: 0};
    report.totals.push(entry);
    seen.set(day, new Set());
  }
  seen.get(day).add(total);
  entry.min = Math.min(entry.min, total);
  entry.max = Math.max(entry.max, total);
  entry.distinct = seen.get(day).size;
}

async function collectHints(ctx, control) {
  const {store, source, token, now, stats} = ctx;
  const report = stats.hints;
  const today = now.slice(0, 10);
  // The newest day whose list has settled: never today.
  const settled = iso(Date.parse(now) - DAY - HINT_SETTLE_MS).slice(0, 10);
  let cursor = hintCursor(control.hintFeed, today, report);
  // Written by every run with the switch on, before anything else: the cursor
  // (whose presence tells a later run with the switch off to fence what this
  // reader never vouched for), the old reader's cursor at its fresh value, and
  // no whole-day coverage for Show Detail. A failure here fails the run.
  await store.apply(token, [[CONTROL, {hintFeed: cursor, feed: {day: today, page: 1, open: true},
    detailCoverageFrom: null, detailCheckedThrough: null}]]);
  if (ctx.detailCoverage) ctx.detailCoverage = {...ctx.detailCoverage, from: null, through: null};
  const limit = Math.min(MAX_FEED_PAGES, Math.max(1, Math.floor(remaining(source) / 5)));
  const totals = new Map();
  try {
    for (let i = 0; i < limit && cursor.day <= settled && remaining(source) > 0 && ctx.hasTime(); i++) {
      const {day, page} = cursor;
      const nextDay = {day: iso(Date.parse(day) + DAY).slice(0, 10), page: 1, tries: 0};
      bump(stats, "feedRequests");
      report.requests++;
      const {data} = await readChangePage(source, {day, page});
      if (!Array.isArray(data?.results)) {
        // No usable page. The same page is asked for once more, next run; a
        // second failure gives the day up. Either way this run reads no more.
        report.failedPages++;
        const skip = cursor.tries + 1 >= HINT_MAX_TRIES;
        if (skip) {
          report.daysSkipped++;
          stats.errors.push("Change list day skipped");
        }
        await store.apply(token, [[CONTROL, {hintFeed: skip ? nextDay : {day, page, tries: cursor.tries + 1}}]]);
        break;
      }
      const used = data.results.slice(0, MAX_CHANGE_ROWS).filter(row => validID(row?.id)).length;
      report.droppedRows += data.results.length - used;
      noteHintTotal(report, totals, day, data.total_results);
      const {writes} = used ? await changeWork(ctx, data, day) : {writes: []};
      // The day ends at its last page, by this page's own count and never past
      // the day limit, or at the first page without a usable ID.
      const lastPage = Number.isSafeInteger(data.total_pages) && data.total_pages >= 1 ?
        Math.min(data.total_pages, MAX_PAGES_PER_DAY) : MAX_PAGES_PER_DAY;
      const dayDone = !used || page >= lastPage;
      const checkpoint = {hintFeed: dayDone ? nextDay : {day, page: page + 1, tries: 0}};
      let detailCoverage;
      if (ctx.detailCoverage) {
        // The IDs still get their change marks; the day is never vouched for.
        await expireDetailPage(ctx, data, day);
        detailCoverage = nextDetailCoverage(ctx.detailCoverage, {day, page, restarted: false, ok: false, dayDone});
        Object.assign(checkpoint, coverageFields(detailCoverage));
      }
      // The windows and the cursor that accounts for them, in one transaction.
      await store.apply(token, [...writes, [CONTROL, checkpoint]]);
      if (detailCoverage) ctx.detailCoverage = detailCoverage;
      stats.changePages++;
      report.pages++;
      if (dayDone) report.days++;
      cursor = checkpoint.hintFeed;
    }
  } catch (error) {
    if (error?.message === "Catalog worker lease lost") throw error;
    // A storage failure costs this run's hints only; the cursor did not move.
    stats.errors.push("Change hints unavailable");
  }
}

// The first run with the switch off after runs with it on. The hint reader
// never vouched for a day, so the old fence must not either: record a gap
// through this run's start and remove the hint cursor.
async function recordRollbackGap(ctx) {
  const today = ctx.now.slice(0, 10);
  const checkpoint = {hintFeed: null, ...gapCheckpoint(ctx, today, today, false)};
  await ctx.store.apply(ctx.token, [[CONTROL, checkpoint]]);
  Object.assign(ctx.control, checkpoint);
  const gap = checkpoint.lastChangeGap;
  if (!gap) return;
  ctx.stats.changeGaps++;
  ctx.stats.errors.push("Missing TV change coverage from " + gap.from + " through " + gap.through);
}

// Gives every tracked show a schedule, SWEEP_SIZE shows a run in document-ID
// order: a show without a time, or with one later than its age allows, is due
// at its last refresh plus its tier's interval (now, without evidence). A show
// on a failure retry keeps its retry time, unless that is no time this job
// could have set. The position is written with the schedules it accounts for.
async function sweepSchedule(ctx) {
  const stored = ctx.control.scheduleSweep?.after;
  const after = typeof stored === "string" && /^[1-9]\d{0,15}$/.test(stored) ? stored : null;
  const keys = await ctx.store.scan(after, SWEEP_SIZE);
  const ids = keys.map(Number).filter(validID);
  const writes = [];
  for (let i = 0; i < ids.length; i += WORK_READ_CHUNK) {
    const chunk = ids.slice(i, i + WORK_READ_CHUNK);
    const [works, shows] = await Promise.all([Promise.all(chunk.map(id => ctx.store.readWork(id))),
      Promise.all(chunk.map(id => ctx.store.readShow(id)))]);
    chunk.forEach((id, j) => {
      const w = works[j];
      if (!w) return;
      // The longest failure retry is NOT_FOUND_RETRY_MS from the run that set
      // it (older rows), or PARK_RECHECK_MS for a parked show.
      if (w.failures > 0 && typeof w.dueAt === "string" &&
          Date.parse(w.dueAt) <= Date.parse(ctx.now) + (w.parkedAt ? PARK_RECHECK_MS : NOT_FOUND_RETRY_MS)) return;
      const target = evidenceDue(shows[j], ctx.now);
      const fields = {};
      for (const key of ["dueAt", "refreshDueAt"]) {
        if (!(typeof w[key] === "string" && Date.parse(w[key]) <= target)) fields[key] = iso(target);
      }
      if (!Object.keys(fields).length) return;
      writes.push([workPath(id), fields]);
    });
  }
  const rescheduled = writes.length;
  writes.push([CONTROL, {scheduleSweep: {after: keys.length === SWEEP_SIZE ? keys.at(-1) : null}}]);
  await ctx.store.apply(ctx.token, writes);
  ctx.stats.evidence.rescheduled += rescheduled;
}

// The shows on screen (the ranked first VISIBLE_RANKED and the last browse
// publish's list) that are due or have no time at all, oldest first, for at
// most half the run. A show without a time is due now.
function visibleIDs(ctx, ranking) {
  const stored = ctx.control.browseVisible;
  const visible = Array.isArray(stored) && stored.length <= MAX_VISIBLE_IDS && stored.every(validID) ? stored : [];
  const ranked = [...new Set((ranking ?? []).filter(validID))].slice(0, VISIBLE_RANKED);
  return new Set([...ranked, ...visible]);
}

async function visibleDue(ctx, ids, titleLimit) {
  const rows = [];
  for (let i = 0; i < ids.length; i += WORK_READ_CHUNK) {
    const chunk = ids.slice(i, i + WORK_READ_CHUNK);
    const works = await Promise.all(chunk.map(id => ctx.store.readWork(id)));
    chunk.forEach((id, j) => {
      const w = works[j];
      if (!w) return;
      if (typeof w.dueAt !== "string") rows.push({order: "", row: {id, ...w, dueAt: ctx.now, refreshDueAt: ctx.now}});
      else if (w.dueAt <= ctx.now) rows.push({order: w.dueAt, row: {id, ...w}});
    });
  }
  rows.sort((a, b) => a.order < b.order ? -1 : a.order > b.order ? 1 : a.row.id - b.row.id);
  return rows.slice(0, Math.floor(titleLimit / 2)).map(entry => entry.row);
}

async function enqueueNew(ctx, ids) {
  const candidates = [...new Set(ids)].filter(validID);
  const additions = [];
  // Queue entries are read concurrently, a chunk at a time, in ID order.
  for (let i = 0; i < candidates.length; i += WORK_READ_CHUNK) {
    const chunk = candidates.slice(i, i + WORK_READ_CHUNK);
    const rows = await Promise.all(chunk.map(id => ctx.store.readWork(id)));
    chunk.forEach((id, j) => { if (!rows[j]) additions.push([workPath(id), {dueAt: ctx.now}]); });
  }
  if (additions.length) await ctx.store.apply(ctx.token, additions);
}

async function seedLegacy(ctx, control) {
  if (control.scanDone) return;
  // Reserve a finite part of each tick for legacy rows without a queue
  // entry. Document-ID traversal needs no migration or new compound index.
  const ids = await ctx.store.scan(control.scanAfter ?? null, LEGACY_SCAN_SIZE);
  await enqueueNew(ctx, ids.map(Number));
  await ctx.store.apply(ctx.token, [[CONTROL, {scanAfter: ids.at(-1) ?? null, scanDone: ids.length < LEGACY_SCAN_SIZE}]]);
}

// Whether a scheduled invocation may run. Development runs every slot. Any
// other project, including one whose ID could not be resolved, runs only the
// 12:00 UTC slot. The slot comes from the event's scheduleTime, else from
// `now`; either is rounded down to its 6-hour slot, so a late start still
// belongs to the slot it was scheduled for.
function scheduledRunAllowed({projectID, scheduleTime, now = new Date()}) {
  if (projectID === DEV_PROJECT) return {run: true, slotHour: null};
  const scheduled = typeof scheduleTime === "string" ? Date.parse(scheduleTime) : NaN;
  const at = Number.isFinite(scheduled) ? scheduled : new Date(now).getTime();
  if (!Number.isFinite(at)) return {run: false, slotHour: null};
  const slotHour = Math.floor(new Date(at).getUTCHours() / SLOT_HOURS) * SLOT_HOURS;
  return {run: slotHour === DAILY_SLOT_HOUR, slotHour};
}

function evidenceCovers(generation, cutoff) {
  return generation?.observedAt >= cutoff && Object.values(generation.parts || {})
      .every(part => part?.observedAt >= cutoff);
}

function latestGapCutoff(gap) {
  // Earlier workers recorded only closed UTC dates.
  return gap ? gap.observedThrough ?? iso(Date.parse(gap.through) + DAY) : null;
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
    if (w?.campaignParkedAt >= repair.through || evidenceCovers(w?.active, repair.through)) continue;
    const invalid = invalidateSummaries(await ctx.store.readShow(id), ctx.now);
    if (Object.keys(invalid).length) writes.push([showPath(id), invalid]);
    // A started repair must finish its generation even if a later gap extends
    // the target. Publication checks the newest cutoff and schedules the rest.
    if (w?.stage?.repairThrough || evidenceCovers(w?.stage, repair.through) ||
        (w?.forceSeasonRefresh && w.dueAt)) continue;
    const dueAt = onRetry(w) || (w?.dueAt && w.dueAt < ctx.now) ? w.dueAt : ctx.now;
    writes.push([workPath(id), {forceSeasonRefresh: true, dueAt, refreshDueAt: dueAt}]);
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

function invalidateSummaries(show, at) {
  const patch = {};
  if (show?.readiness && (show.readiness.label || show.readiness.fullSeasonCount != null)) {
    patch.readiness = invalidate(show.readiness, at);
  }
  if (show?.readinessV2 && !show.readinessV2.invalidatedAt) {
    patch.readinessV2 = {...invalidate(show.readinessV2, at), verifiedAt: null, seasonProofs: []};
  }
  return patch;
}

async function checkChange(ctx, w, current) {
  const {source, token, store, now} = ctx;
  if (!w.window) return false;
  const parkedAt = Date.parse(w.campaignParkedAt);
  const beforeParking = dayCoveredByParking(w.window.endDate, w.campaignParkedAt);
  // The feed gives calendar days. Skip a wholly historical window without a
  // title request; on the overlapping day only the history can date the edit.
  const parkedDay = Number.isFinite(parkedAt) ? iso(parkedAt).slice(0, 10) : null;
  const window = parkedDay && w.window.startDate < parkedDay ?
    {...w.window, startDate: parkedDay} : w.window;
  const span = Date.parse(window.endDate) - Date.parse(window.startDate);
  let change = {relevant: !beforeParking};
  if (!beforeParking && span < 14 * DAY) {
    try {
      bump(ctx.stats, "recheckRequests");
      change = await source.changes(w.id, window);
      const history = ctx.stats.refresh?.history;
      if (history && Object.hasOwn(history, change.historyOutcome)) history[change.historyOutcome]++;
    } catch (error) {
      // An unqueryable historical window cannot prove an edit was cosmetic.
      // Refetch the current evidence instead of retrying an expired range.
      if (!permanentRangeStatus(error?.status) || window.startDate >= now.slice(0, 10)) throw error;
    }
  }
  const date = Date.parse(change.changedAt);
  const observed = Date.parse(now);
  const watermark = Date.parse(w.lastChangeAt);
  const watermarkObserved = Date.parse(w.lastChangeObservedAt);
  // Legacy workers did not record when they saw the upstream timestamp.
  // After downtime an incorrect future timestamp can already look historical.
  const trustedWatermark = watermark <= watermarkObserved && watermarkObserved <= observed;
  const dated = Number.isFinite(date) && date <= observed;
  const seen = dated && (date <= parkedAt || (trustedWatermark && date <= watermark));
  const relevant = change.relevant && !seen;
  if (seen && ctx.stats.refresh) ctx.stats.refresh.seen++;
  // lastCheck records which listed days this check covered, and when. A
  // malformed window end is recorded as null.
  const through = typeof w.window.endDate === "string" && /^\d{4}-\d{2}-\d{2}$/.test(w.window.endDate) ?
    w.window.endDate : null;
  const fields = {window: null, windowAt: null, lastCheck: {through, at: now}};
  if (!trustedWatermark && (w.lastChangeAt != null || w.lastChangeObservedAt != null)) {
    fields.lastChangeAt = null;
    fields.lastChangeObservedAt = null;
  }
  const updates = [];
  if (relevant) {
    if (w.stage?.repairThrough) {
      // A known edit during a multi-tick gap repair makes a newer generation
      // necessary, but discarding each partial generation can starve long shows.
      fields.stage = {...w.stage, recheckThrough: now};
    } else {
      fields.stage = null;
      if (w.stage && ctx.stats.refresh) ctx.stats.refresh.discardedStages++;
    }
    fields.forceSeasonRefresh = Boolean(w.forceSeasonRefresh) || !Array.isArray(change.affectedSeasons);
    fields.dirtySeasons = [...new Set([...(w.dirtySeasons || []), ...(change.affectedSeasons || [])])];
    fields.dueAt = now;
    fields.refreshDueAt = now;
    if (dated) {
      fields.lastChangeAt = iso(date);
      fields.lastChangeObservedAt = now;
    }
    const invalid = invalidateSummaries(current, now);
    if (Object.keys(invalid).length) updates.push([showPath(w.id), invalid]);
  } else {
    fields.dueAt = Object.hasOwn(w, "refreshDueAt") ? w.refreshDueAt : (parkedDay || current?.readiness?.fullSeries ? null : now);
    // With per-show evidence every show keeps a schedule: its age refresh.
    if (ctx.showEvidence && typeof fields.dueAt !== "string") {
      fields.dueAt = iso(evidenceDue(current, now));
      fields.refreshDueAt = fields.dueAt;
    }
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

async function readSeason(ctx, id, number, {slot, count, seasonID}) {
  const episodes = [];
  for (let i = 0; i < count; i++) {
    if (ctx.continuing && !ctx.hasTime(PUBLISH_RESERVE_MS)) return null;
    const chunk = await ctx.store.readEvidence(id, slot, number + "-" + i);
    if (!Array.isArray(chunk?.episodes)) throw new Error("Missing staged season evidence");
    episodes.push(...chunk.episodes);
  }
  return {id: seasonID, season_number: number, episodes};
}

// Groups the seasons to fetch, in order, into batches of at most 20 seasons
// and at most 400 episodes by their staged headers. A season over the episode
// limit is a batch of its own.
function planSeasonBatches(headers) {
  const batches = [];
  let batch = [];
  let episodes = 0;
  for (const header of headers) {
    const count = header.episode_count;
    if (batch.length && (batch.length === SEASON_BATCH_MAX_SEASONS || episodes + count > MAX_EPISODES_PER_BATCH)) {
      batches.push(batch);
      batch = [];
      episodes = 0;
    }
    batch.push(header);
    episodes += count;
  }
  if (batch.length) batches.push(batch);
  return batches;
}

// Only an oversized batch is split. A timeout, like a single season's, fails
// the show on the retry path.
const splittable = error => error?.code === "SEASON_BATCH_TOO_LARGE";

// One request needs a call left in the run's budget and in this show's season
// budget, and time for its full timeout. Taking it counts against the show.
function takeCall(ctx, calls, timeoutMs) {
  const reserve = ctx.continuing ? PUBLISH_RESERVE_MS + FINALIZE_RESERVE_MS : 0;
  if (calls.used >= MAX_SEASON_CALLS_PER_TURN || ctx.source.throttled ||
      remaining(ctx.source) < 1 || !ctx.hasTime(timeoutMs + reserve)) return false;
  calls.used++;
  if (ctx.continuing) ctx.stats.refresh.extraRequests++;
  return true;
}

// Fetches one season on its own: today's single-season path. The caller has
// already taken the call.
async function stageSeason(ctx, work, stage, detail, expected) {
  const raw = await ctx.source.season(work.id, expected.season_number);
  bump(ctx.stats, "seasonsFetched");
  await stageSeasonData(ctx, work, stage, detail, expected, raw);
}

// Fetches a group of two or more seasons in one request. Present seasons are
// staged first; each missing one is then requested on its own. Returns false
// when the budget or time ran out (the show is deferred), true otherwise.
async function stageSeasonGroup(ctx, work, stage, detail, group, calls) {
  const {source, stats} = ctx;
  if (typeof source.seasons !== "function") {
    // A source without batch support fetches each season of the group alone.
    for (const header of group) {
      if (!takeCall(ctx, calls, SEASON_TIMEOUT_MS)) return false;
      await stageSeason(ctx, work, stage, detail, header);
    }
    return true;
  }
  if (!takeCall(ctx, calls, SEASON_BATCH_TIMEOUT_MS)) return false;
  bump(stats, "seasonBatchRequests");
  const result = await source.seasons(work.id, group.map(header => header.season_number));
  if (!(result?.seasons instanceof Map)) {
    const error = new Error("Malformed TMDB season batch");
    error.code = "SEASON_BATCH_MALFORMED";
    throw error;
  }
  const {seasons, bytes} = result;
  if (Number.isSafeInteger(bytes) && bytes > (stats.maxBatchBytes ?? 0)) stats.maxBatchBytes = bytes;
  const missing = [];
  for (const header of group) {
    const raw = seasons.get(header.season_number);
    if (!raw) {
      missing.push(header);
      continue;
    }
    bump(stats, "seasonsFetched");
    if (ctx.continuing && !ctx.hasTime(PUBLISH_RESERVE_MS)) return false;
    await stageSeasonData(ctx, work, stage, detail, header, raw);
  }
  bump(stats, "missingAppendedSeasons", missing.length);
  for (const header of missing) {
    if (!takeCall(ctx, calls, SEASON_TIMEOUT_MS)) return false;
    await stageSeason(ctx, work, stage, detail, header);
  }
  return true;
}

// Fetches every planned batch this run allows. An oversized batch is split in
// half and each half retried (each retry is a call), down to the single-
// season path. Returns false when the show must be deferred.
async function stageSeasons(ctx, {w: work, stage, detail, batches, calls}) {
  while (batches.length) {
    const pending = [batches.shift()];
    while (pending.length) {
      const group = pending.shift();
      if (group.length === 1) {
        if (!takeCall(ctx, calls, SEASON_TIMEOUT_MS)) return false;
        await stageSeason(ctx, work, stage, detail, group[0]);
        continue;
      }
      try {
        if (!await stageSeasonGroup(ctx, work, stage, detail, group, calls)) return false;
      } catch (error) {
        if (!splittable(error)) throw error;
        bump(ctx.stats, "batchSplits");
        const half = Math.ceil(group.length / 2);
        pending.unshift(group.slice(0, half), group.slice(half));
      }
    }
  }
  return true;
}

async function stageSeasonData(ctx, work, stage, detail, expected, raw) {
  const number = expected.season_number;
  const inventory = inspectSeasonInventory(detail, expected, raw);
  if (inventory.reason) {
    // Discard the entire malformed response. Independently verified neighbors
    // remain usable, and this zero-count part is retried on a relevant edit.
    const parts = {...stage.parts, [number]: {count: 0, observedAt: ctx.now, reason: inventory.reason}};
    await ctx.store.apply(ctx.token, [[workPath(work.id), {stage: {...stage, parts}}]]);
    stage.parts = parts;
    return;
  }
  const episodes = raw.episodes.map(episode =>
    pick(episode, ["id", "show_id", "season_number", "episode_number", "air_date", "episode_type"]));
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
  const part = {slot, count, observedAt: ctx.now};
  if (validID(raw.id)) part.seasonID = raw.id;
  const parts = {...stage.parts, [number]: part};
  while (updates.length > 300) await ctx.store.apply(ctx.token, updates.splice(0, 300));
  updates.push([workPath(work.id), {stage: {...stage, parts}}]);
  await ctx.store.apply(ctx.token, updates);
  stage.parts = parts;
}

// `progress.phase` names the step under way, for the failure log.
async function refreshTitle(ctx, w, progress = {}) {
  const {store, source, token, now, stats} = ctx;
  progress.phase = "history";
  const current = await store.readShow(w.id);
  // With per-show evidence there is no list-wide gap, so no cutoff.
  const cutoff = ctx.showEvidence ? null : latestGapCutoff(ctx.control.lastChangeGap);
  const dueFinale = w.finaleCheck && w.refreshDueAt && w.refreshDueAt <= now ? w.finaleCheck.season : null;
  if (w.stage && (w.stage.proofVersion !== 2 || (cutoff && !w.stage.repairThrough && !evidenceCovers(w.stage, cutoff)))) {
    // A first-generation title has no published show for the recovery scan to
    // find. Reject any pre-gap stage here before it can become a durable claim.
    const reset = {stage: null, forceSeasonRefresh: true, dueAt: now, refreshDueAt: now};
    await store.apply(token, [[workPath(w.id), reset]]);
    Object.assign(w, reset);
    if (stats.refresh) stats.refresh.discardedStages++;
  }
  await checkChange(ctx, w, current);
  // The change check found nothing that needs a refresh yet.
  if (w.dueAt === null || w.dueAt > now) return bump(stats, "unchanged");
  if (stats.refresh && w.stage?.recheckThrough) stats.refresh.requiredRechecks++;
  if (remaining(source) <= 0) {
    const reason = source.throttled ? "throttled" : "requests";
    if (stats.refresh) recordDeferral(ctx, reason);
    else {
      // Without per-show evidence no deferral is recorded here.
      noteShortfall(ctx, reason);
      bump(stats, "outOfBudget");
    }
    return;
  }

  let stage = w.stage;
  let detail;
  if (!stage) {
    progress.phase = "show";
    detail = compactDetail(await source.show(w.id), w.id);
    stage = {slot: w.active?.slot === "a" ? "b" : "a", observedAt: now, proofVersion: 2, parts: {}};
    if (cutoff && (w.forceSeasonRefresh || !evidenceCovers(w.active, cutoff))) stage.repairThrough = cutoff;
    // TMDB has the show, so any run of show 404s is over.
    const found = w.notFoundStreak ? {notFoundStreak: 0} : {};
    // Season work can span runs. End parking with the successful show lookup
    // even if an edit invalidates this stage before publication.
    const unpark = w.parkedAt != null;
    if (unpark) Object.assign(found, {parkedAt: null, parkedReason: null});
    await store.apply(token, [[evidencePath(w.id, stage.slot, "show"), {detail}],
      [workPath(w.id), {stage, ...found}]]);
    Object.assign(w, found);
    if (unpark && stats.parking) stats.parking.unparked++;
  } else {
    progress.phase = "readEvidence";
    if (!stage.repairThrough && cutoff && !evidenceCovers(w.active, cutoff)) {
      stage.repairThrough = cutoff;
      await store.apply(token, [[workPath(w.id), {stage}]]);
    }
    detail = (await store.readEvidence(w.id, stage.slot, "show"))?.detail;
    if (!detail) throw new Error("Missing staged series evidence");
  }
  progress.phase = "readEvidence";
  const oldDetail = w.active && (await store.readEvidence(w.id, w.active.slot, "show"))?.detail;
  const legacyRows = new Map((oldDetail?.seasons || []).map((s) => [s.season_number, s]));
  const headers = new Map(detail.seasons.map((s) => [s.season_number, s]));
  const dirty = new Set(w.dirtySeasons || []);
  if (dueFinale) dirty.add(dueFinale);
  const numbers = regularSeasonsForFetch(detail, stage.observedAt);
  // The show document this refresh writes, as far as its tier needs it.
  const stored = ctx.showEvidence ? {...mapShowDocument(w.id, detail, new Date(stage.observedAt)),
    readinessV2: {sourceObservedAt: stage.observedAt}} : null;
  const toFetch = [];
  for (const number of numbers) {
    if (Object.hasOwn(stage.parts, number)) continue;
    const oldPart = w.active?.parts[number];
    if (!w.forceSeasonRefresh && !dirty.has(number) && w.active?.proofVersion === 2 &&
        oldPart && Number.isSafeInteger(oldPart.count) && oldPart.count >= 0 && (!cutoff || oldPart.observedAt >= cutoff) &&
        // A copy that would pass the season age limit before the next refresh is read again.
        !(stored && seasonCopyStale(stored, oldPart.observedAt, now)) &&
        isDeepStrictEqual(legacyRows.get(number), headers.get(number))) {
      // A scoped change preserves unrelated seasons, including earlier zero-
      // chunk rejections. A matching dirty season, new header, or gap retries it.
      stage.parts[number] = oldPart;
      continue;
    }
    toFetch.push(headers.get(number));
  }
  const remainingBatches = planSeasonBatches(toFetch);
  const turn = {w, progress, stage, detail, numbers, cutoff, stored, legacyRows, calls: {used: 0},
    batches: remainingBatches.splice(0, MAX_SEASON_BATCHES_PER_TURN)};
  progress.phase = "seasons";
  const completed = await stageSeasons(ctx, turn);
  if (!completed || remainingBatches.length) {
    const dueAt = iso(Date.parse(now) + 1);
    await store.apply(token, [[workPath(w.id), {dueAt, refreshDueAt: dueAt}]]);
    const reason = stopReason(ctx, turn) ?? (completed ? "batchLimit" : "time");
    if (reason === "batchLimit" && ctx.continuationIDs?.has(w.id)) {
      // Already durable. Keep only the unstarted batches in memory and count
      // the outcome once, when the extra pass finishes or runs out of room.
      turn.batches = remainingBatches;
      return turn;
    }
    recordDeferral(ctx, reason);
    return;
  }
  await finishRefresh(ctx, turn);
}

function stopReason(ctx, turn) {
  if (ctx.source.throttled) return "throttled";
  if (remaining(ctx.source) < 1) return "requests";
  if (turn.calls.used >= MAX_SEASON_CALLS_PER_TURN) return "callLimit";
  return null;
}

function recordDeferral(ctx, reason) {
  ctx.stats.deferred++;
  if (ctx.stats.refresh) ctx.stats.refresh.deferrals[reason]++;
  noteShortfall(ctx, reason);
}

// Counts deferrals that mean the run ran short, for the intake gate. A context
// built outside runCatalogJob may have no tally.
function noteShortfall(ctx, reason) {
  if (ctx.shortfalls && SHORTFALL_REASONS.includes(reason)) ctx.shortfalls[reason]++;
}

async function resumeRefresh(ctx, turn) {
  const reason = stopReason(ctx, turn);
  if (reason) return recordDeferral(ctx, reason);
  if (!ctx.hasTime(PUBLISH_RESERVE_MS + FINALIZE_RESERVE_MS)) return recordDeferral(ctx, "time");
  // Recheck ownership after yielding to other titles, before spending requests.
  await ctx.store.apply(ctx.token, []);
  if (!await stageSeasons(ctx, turn)) return recordDeferral(ctx, stopReason(ctx, turn) ?? "time");
  await finishRefresh(ctx, turn);
}

async function finishRefresh(ctx, {w, progress, stage, detail, numbers, cutoff, stored, legacyRows}) {
  const {now, stats, store, token} = ctx;
  if (ctx.continuing && !ctx.hasTime(PUBLISH_RESERVE_MS + FINALIZE_RESERVE_MS)) return recordDeferral(ctx, "time");
  progress.phase = "readEvidence";
  const seasons = [];
  let oldest = stage.observedAt;
  for (const number of numbers) {
    const part = stage.parts[number];
    if (part.observedAt < oldest) oldest = part.observedAt;
    const season = await readSeason(ctx, w.id, number, part);
    if (!season) return recordDeferral(ctx, "time");
    seasons.push(season);
  }
  if (ctx.continuing && !ctx.hasTime(PUBLISH_RESERVE_MS)) return recordDeferral(ctx, "time");
  progress.phase = "publish";
  // Reusing a current inventory never renews its original observation time.
  let readiness = evaluateReadiness({show: detail, seasons}, oldest, now);
  // A first-seen edit arrived after this generation started. Equal upstream
  // timestamps cannot prove the already-fetched episodes include the edit.
  const owesRepair = Boolean(stage.recheckThrough) || (cutoff && !evidenceCovers(stage, cutoff));
  let readinessV2 = evaluateSeasonProofs({show: detail, seasons}, stage.observedAt, now, stage.parts);
  if (owesRepair) {
    readiness = invalidate(readiness, now);
    readinessV2 = {...invalidate(readinessV2, now), verifiedAt: null, seasonProofs: []};
  }
  readiness.sourceObservedAt = stage.observedAt;
  const schedule = {show: detail, readiness: readinessV2, now, unconfirmedChecks: w.unconfirmedChecks || 0, finaleCheck: w.finaleCheck};
  const {dueAt, unconfirmedChecks, finaleCheck} = owesRepair ? {dueAt: now, unconfirmedChecks: 0, finaleCheck: null} :
    stored ? nextEvidenceCheck({...schedule, stored}) : nextCatalogCheck(schedule);
  const observation = new Date(stage.observedAt);
  const legacyWrites = [];
  for (const season of detail.seasons) {
    if (!isDeepStrictEqual(legacyRows.get(season.season_number), season)) {
      legacyWrites.push([showPath(w.id) + "/seasons/" + season.season_number, mapSeasonDocument(season, observation)]);
    }
  }
  const publication = {id: w.id, observedAt: stage.observedAt};
  while (legacyWrites.length > 300) {
    if (ctx.continuing && !ctx.hasTime(PUBLISH_RESERVE_MS)) return recordDeferral(ctx, "time");
    if (!await store.apply(token, legacyWrites.splice(0, 300), publication)) break;
  }
  if (ctx.continuing && !ctx.hasTime(PUBLISH_RESERVE_MS)) return recordDeferral(ctx, "time");
  const show = {...mapShowDocument(w.id, detail, observation), readiness, readinessV2};
  const work = {stage: null, active: stage, dueAt, refreshDueAt: dueAt, failures: 0, unconfirmedChecks, finaleCheck, dirtySeasons: [], forceSeasonRefresh: Boolean(owesRepair)};
  // A stage saved before parking was cleared on lookup may still carry these fields.
  const unpark = w.parkedAt != null;
  if (unpark) Object.assign(work, {parkedAt: null, parkedReason: null});
  if (w.notFoundStreak) work.notFoundStreak = 0;
  legacyWrites.push([showPath(w.id), show], [workPath(w.id), work]);
  if (await store.apply(token, legacyWrites, publication)) {
    stats.published++;
    if (unpark && stats.parking) stats.parking.unparked++;
    if (stats.refresh) {
      const proof = publicReadiness(show, now, 2, {freshUntil: freshUntil(show)});
      if (proof?.verifiedAt && proof.lifecycle !== "upcoming" &&
          (proof.verifiedSeasonCount > 0 || show.seasonCount > 0)) stats.refresh.usableCompletions++;
    }
  } else {
    // Another catalog writer has already fetched more recent series facts.
    await store.apply(token, [[workPath(w.id), {stage: null, dueAt: now, refreshDueAt: now}]]);
    recordDeferral(ctx, "newerWriter");
  }
}

// With a threshold, ranking admissions share the catalog size limit. A count
// failure admits nothing and is reported, but never hides the new ranking.
async function admitRanked(ctx, ids, threshold) {
  const {admitted, refused, skippedReason, workCount, showCount} =
    await ctx.store.admit(ctx.token, ids, {threshold, now: ctx.now});
  ctx.stats.admissions = {admitted: admitted.length, refused: refused.length, skippedReason, workCount, showCount};
}

// Spends only capacity the due work left over: one TMDB request, at most four
// admissions, and the cursor written in the same transaction as the admissions.
// The report carries counts only, never IDs or titles.
// `gate` holds the backlog causes and the counts they came from.
async function runGenreIntake(ctx, gate) {
  const {store, source, token, now, stats, control} = ctx;
  const report = {ran: false, skippedReason: null, genre: null, page: null, returned: null, totalPages: null,
    alreadyKnown: null, admitted: null, workCount: null,
    backlogCauses: gate.causes, dueCount: gate.dueCount, overdueCount: gate.overdueCount};
  if (gate.causes.length) return {...report, skippedReason: "backlog"};
  if (remaining(source) < 1) return {...report, skippedReason: "no_requests"};
  if (!ctx.hasTime(INTAKE_TIME_RESERVE_MS)) return {...report, skippedReason: "no_time"};
  const headroom = intakeHeadroom(control.browseHeadroom, now);
  if (!headroom.ok) return {...report, skippedReason: headroom.reason};
  // This run's ranking admission already counted the catalog. A full catalog
  // needs no request; without counts, the check inside admit decides.
  const {workCount: rankedWork, showCount: rankedShows} = stats.admissions ?? {};
  if (Number.isSafeInteger(rankedWork) && Number.isSafeInteger(rankedShows) &&
      Math.max(rankedWork, rankedShows) >= INTAKE_THRESHOLD) {
    return {...report, skippedReason: "catalog_full", workCount: Math.max(rankedWork, rankedShows)};
  }

  const cursor = normalizeGenreCursor(control.genreIntake);
  const genre = INTAKE_GENRES[cursor.next];
  const page = cursor.pages[genre];
  Object.assign(report, {ran: true, genre, page});
  // Counts a failed step so two in a row move the rotation on. A lost lease
  // still fails the run, as at any other lease-checked write.
  async function recordFailure() {
    try { await store.apply(token, [[CONTROL, {genreIntake: nextGenreCursor(cursor, {ok: false})}]]); }
    catch (error) {
      if (error?.message === "Catalog worker lease lost") throw error;
      stats.errors.push("Genre intake cursor not recorded");
    }
  }
  let result;
  try {
    result = await source.discoverGenre(genre, page);
    if (!Array.isArray(result?.ids)) throw new Error("Malformed genre discovery result");
  } catch {
    // The run's refreshes are done; a failed page only costs this cursor step.
    stats.errors.push("Genre intake request failed");
    await recordFailure();
    return {...report, skippedReason: "request_failed", admitted: 0};
  }
  const ids = result.ids;
  const totalPages = Number.isSafeInteger(result.totalPages) && result.totalPages > 0 ? result.totalPages : null;
  const returned = new Set(ids.filter(validID)).size;
  Object.assign(report, {returned, totalPages});
  try {
    const admission = await store.admit(token, ids, {threshold: INTAKE_THRESHOLD, now, limit: INTAKE_MAX_ADMISSIONS,
      // A failed count means the page was never evaluated: retry it like a failed request.
      extraWrites: outcome => [[CONTROL, {genreIntake: nextGenreCursor(cursor, outcome.skippedReason === "count_failed" ?
        {ok: false} : {ok: true, empty: ids.length === 0, unknown: outcome.admitted.length + outcome.refused.length,
          admitted: outcome.admitted.length, totalPages})}]]});
    const unknown = admission.admitted.length + admission.refused.length;
    return {...report, skippedReason: admission.skippedReason, alreadyKnown: returned - unknown,
      admitted: admission.admitted.length, workCount: admission.workCount};
  } catch (error) {
    if (error?.message === "Catalog worker lease lost") throw error;
    // Admissions and the cursor share one transaction, so neither was written.
    // Count it as a failure so a persistent error cannot pin the rotation.
    stats.errors.push("Genre intake admissions failed");
    await recordFailure();
    return {...report, skippedReason: "admit_failed", admitted: 0};
  }
}

function browseHeadroom(result, at) {
  const published = result?.status === "published";
  return {status: result?.status ?? "failed", pages: published ? result.pages : null,
    previousPages: published ? result.previousPages : null, totalBytes: published ? result.totalBytes : null, at};
}

async function runCatalogJob({store, source, now = new Date(), titleLimit = DEFAULT_TITLES, publishBrowse = false,
  admissionThreshold = null, genreIntake = false, detailChangeInvalidation = false, feedMeasure = false,
  showEvidence = false, continueVisible = false}) {
  const time = new Date(now).toISOString();
  if (!Number.isSafeInteger(titleLimit) || titleLimit < 1 || titleLimit > MAX_TITLES) {
    throw new Error(`Catalog titleLimit must be between 1 and ${MAX_TITLES}`);
  }
  if (admissionThreshold !== null && !(Number.isSafeInteger(admissionThreshold) && admissionThreshold >= 0)) {
    throw new Error("Catalog admissionThreshold must be null or a non-negative integer");
  }
  if (typeof genreIntake !== "boolean") throw new Error("Catalog genreIntake must be a boolean");
  if (typeof detailChangeInvalidation !== "boolean") throw new Error("Catalog detailChangeInvalidation must be a boolean");
  if (typeof feedMeasure !== "boolean") throw new Error("Catalog feedMeasure must be a boolean");
  if (typeof showEvidence !== "boolean") throw new Error("Catalog showEvidence must be a boolean");
  if (typeof continueVisible !== "boolean") throw new Error("Catalog continueVisible must be a boolean");
  const skip = {};
  const lease = await store.acquire(time, skip);
  // A store that does not say why gives the bare result.
  if (!lease) return skip.reason ? {skipped: true, skippedReason: skip.reason} : {skipped: true};
  const stats = {attempted: 0, published: 0, deferred: 0, failed: 0, changePages: 0, changeGaps: 0, recoveryQueued: 0, errors: [],
    // With published, deferred and failed, one outcome per attempted title:
    // no refresh needed after the change check, out of requests before the
    // refresh began (no deferral recorded), and a parked show still gone.
    unchanged: 0, outOfBudget: 0, parked: 0,
    // Shows parked by this run (also counted as failed) and parked shows found again, even if seasons are pending.
    parking: {newlyParked: 0, unparked: 0},
    // TMDB work counts for this run. Counts only, never IDs or titles.
    feedRequests: 0, recheckRequests: 0, changeSlotsUsed: 0, seasonBatchRequests: 0, seasonsFetched: 0, batchSplits: 0,
    maxBatchBytes: 0, missingAppendedSeasons: 0,
    // At most MAX_REFRESH_FAILURES of {id, code, phase}; codes come from a fixed list.
    refreshFailures: []};
  // Leave a minute within the function timeout to persist progress and release
  // the lease. Wall time for execution is separate from the evidence clock.
  const deadline = performance.now() + 480000;
  const ctx = {...lease, store, source, now: time, stats, showEvidence,
    shortfalls: Object.fromEntries(SHORTFALL_REASONS.map(reason => [reason, 0])),
    hasTime: (reserveMs = 0) => performance.now() < deadline - reserveMs};
  const {token, control} = lease;
  if (showEvidence) {
    // Counts only, apart from the days in hints.totals; never IDs, titles or TMDB text.
    stats.hints = {requests: 0, pages: 0, days: 0, daysSkipped: 0, failedPages: 0, droppedRows: 0, totals: []};
    stats.refresh = {history: {cosmetic: 0, scoped: 0, unscoped: 0, empty: 0, malformed: 0, incomplete: 0},
      seen: 0, discardedStages: 0, requiredRechecks: 0, extraRequests: 0, usableCompletions: 0, publicationMs: 0,
      deferrals: {batchLimit: 0, callLimit: 0, requests: 0, time: 0, newerWriter: 0, throttled: 0}};
    stats.evidence = {visibleSlotsUsed: 0, rescheduled: 0, failingAttempted: 0};
  }
  // The measurement tests a list the hint reader no longer treats as complete.
  if (feedMeasure && !showEvidence) {
    // Log-only measurement: window counts, shadow passes and maxObserved.
    ctx.feedMeasure = createFeedMeasure(control);
    stats.feedMeasure = measureReport(ctx.feedMeasure);
    stats.feedPasses = [];
  }
  if (detailChangeInvalidation) {
    // Counts only: pages looked up, IDs matched, and failed lookups.
    stats.detailChanges = {pagesChecked: 0, matched: 0, failures: 0};
    ctx.detailCoverage = detailCoverageState(control);
  }
  try {
    const priority = new Set();
    if (showEvidence) await collectHints(ctx, control);
    else {
      if (control.hintFeed != null) await recordRollbackGap(ctx);
      try { await collectChanges(ctx, control, priority); }
      catch {
        await store.apply(token, [[CONTROL, {feedCurrent: false}]]);
        stats.errors.push("Change feed unavailable");
      }
    }
    // A damaged or unavailable ranking cannot reorder the last page. Its
    // existing IDs can still be projected against this run's corrected facts.
    let ranking = null;
    let rankingMetadata;
    if (remaining(source) >= 2 && ctx.hasTime()) {
      try {
        const {ids, complete, metadata} = source.discoverRanking ? await source.discoverRanking() :
          {ids: await source.discover(), complete: true};
        if (admissionThreshold === null) await enqueueNew(ctx, ids);
        else {
          // Under the size limit, an admission failure never hides the new
          // ranking. A lost lease still surfaces at the next lease-checked write.
          try { await admitRanked(ctx, ids, admissionThreshold); }
          catch {
            stats.admissions = {admitted: 0, refused: 0, skippedReason: "admit_failed", workCount: null, showCount: null};
            stats.errors.push("Ranking admissions failed");
          }
        }
        if (complete) {
          ranking = ids;
          rankingMetadata = metadata;
        } else stats.errors.push("Discovery unavailable");
      } catch { stats.errors.push("Discovery unavailable"); }
    }
    await seedLegacy(ctx, control);
    if (showEvidence) {
      // A storage failure costs this run's sweep only; the position did not move.
      try { await sweepSchedule(ctx); }
      catch (error) {
        if (error?.message === "Catalog worker lease lost") throw error;
        stats.errors.push("Schedule sweep unavailable");
      }
    } else await reconcileGap(ctx);
    const due = await store.due(time, titleLimit);
    // Captured before selection consumes the list. Capped at titleLimit.
    const dueCount = due.length;
    // Queue age: unconfirmed finale checks give up after 3 days of delay.
    stats.oldestDueAt = due.reduce((oldest, row) => typeof row?.dueAt === "string" &&
      (oldest === null || row.dueAt < oldest) ? row.dueAt : oldest, null);
    // Requests spent this run on titles that have never completed a refresh.
    // Null when the source cannot count its own requests.
    const requestCount = () => Number.isSafeInteger(source.requestCount) ? source.requestCount : null;
    stats.firstPassRequests = requestCount() === null ? null : 0;
    stats.firstPassTitles = 0;
    // Give the oldest due title first access to the request budget. Mix in
    // recent changes while retaining most of the slots for chronological work.
    const selection = new Map();
    function select(row) {
      if (row && selection.size < titleLimit) selection.set(row.id, row);
    }
    if (showEvidence) {
      // Shows on screen first. No change slots: a listed show waits its turn by age.
      // Without the lane the run still takes the oldest due shows.
      try {
        const ids = visibleIDs(ctx, ranking);
        if (continueVisible) ctx.continuationIDs = ids;
        for (const row of await visibleDue(ctx, [...ids], titleLimit)) select(row);
      } catch (error) {
        if (error?.message === "Catalog worker lease lost") throw error;
        stats.errors.push("Visible lane unavailable");
      }
      stats.evidence.visibleSlotsUsed = selection.size;
    } else select(due.shift());
    const changeSlots = Math.floor(titleLimit / 3);
    let chosenChanges = 0;
    for (const id of priority) {
      if (selection.size === titleLimit || chosenChanges === changeSlots) break;
      if (selection.has(id)) continue;
      const row = await store.readWork(id);
      if (!row?.dueAt || row.dueAt > time) continue;
      select({id, ...row});
      chosenChanges++;
      stats.changeSlotsUsed = chosenChanges;
      select(due.shift());
      select(due.shift());
    }
    for (const row of due) select(row);
    const pending = [];
    async function runTurn(row, turn) {
      const before = requestCount();
      const progress = turn?.progress ?? {phase: "history"};
      try {
        if (turn) await resumeRefresh({...ctx, continuing: true}, turn);
        else {
          const candidate = await refreshTitle(ctx, row, progress);
          if (candidate) pending.push(candidate);
        }
      } catch (error) {
        if (error?.message === "Catalog worker lease lost") throw error;
        // Never the error's own message: it can hold a URL or response text.
        const code = refreshErrorCode(error);
        const failures = Math.min(MAX_FAILURES, (row.failures || 0) + 1);
        // Only the show request itself answering 404, several runs in a row,
        // means TMDB no longer has the show. A missing season does not.
        const showGone = code === "HTTP_404" && progress.phase === "show";
        // A 404 from the per-show change history says nothing either way: the
        // streak and any parking stay as they are.
        const neutral = code === "HTTP_404" && progress.phase === "history";
        // A parked show is already known to be gone: one more 404 keeps it parked.
        const notFoundStreak = neutral ? row.notFoundStreak || 0 : !showGone ? 0 :
          row.parkedAt ? MAX_FAILURES : Math.min(MAX_FAILURES, (row.notFoundStreak || 0) + 1);
        // A show TMDB no longer has would otherwise come back every day.
        const park = !neutral && notFoundStreak === MAX_FAILURES;
        if (park && row.parkedAt) {
          // Still gone at its recheck: an expected state, not a new failure.
          stats.parked++;
        } else {
          stats.failed++;
          if (park) stats.parking.newlyParked++;
          if (stats.refreshFailures.length < MAX_REFRESH_FAILURES) {
            stats.refreshFailures.push({id: row.id, code, phase: progress.phase});
          }
          stats.errors.push("Refresh failed for show " + row.id + " (" + code + ")");
        }
        const wait = park || (neutral && row.parkedAt) ? PARK_RECHECK_MS : 6 * HOUR * 2 ** (failures - 1);
        const dueAt = iso(Date.parse(time) + wait);
        const retry = {failures, dueAt, refreshDueAt: dueAt};
        if (!neutral && (notFoundStreak || row.notFoundStreak)) retry.notFoundStreak = notFoundStreak;
        if (park) Object.assign(retry, {parkedAt: row.parkedAt ?? time, parkedReason: "not_found"});
        // Any other failure means TMDB still knows the show: back to ordinary retries.
        else if (!neutral && row.parkedAt != null) Object.assign(retry, {parkedAt: null, parkedReason: null});
        // A season 404 starts the next attempt from the show request, so a
        // show TMDB has removed is caught there.
        if (error.code === "INCOMPLETE_INVENTORY" || (code === "HTTP_404" && progress.phase === "seasons")) retry.stage = null;
        await store.apply(token, [[workPath(row.id), retry]]);
      }
      const after = requestCount();
      if (!row.active && before !== null && after !== null) stats.firstPassRequests += after - before;
    }
    for (const row of selection.values()) {
      if (remaining(source) <= 0 || !ctx.hasTime()) break;
      stats.attempted++;
      if (!row.active) stats.firstPassTitles++;
      if (showEvidence && row.failures >= 3 && !row.parkedAt) stats.evidence.failingAttempted++;
      await runTurn(row);
    }
    if (genreIntake) {
      // Late work left after this run's refreshes, or a run that ran short,
      // holds intake back. A full queue, long-show pacing and pending
      // continuations do not.
      let overdueCount = null;
      try {
        const count = await store.countDue(iso(Date.parse(time) - INTAKE_LATE_TOLERANCE_MS));
        if (!Number.isSafeInteger(count) || count < 0) throw new Error("Invalid overdue count");
        overdueCount = count;
      } catch { stats.errors.push("Overdue count unavailable"); }
      const causes = backlogCauses({overdueCount, notAttempted: selection.size - stats.attempted,
        shortfalls: ctx.shortfalls});
      stats.intake = await runGenreIntake(ctx, {causes, dueCount, overdueCount});
    }
    for (const turn of pending) await runTurn(turn.w, turn);
    const publicationStart = performance.now();
    if (ctx.hasTime()) {
      try { stats.discoverPage = await store.publishDiscoverPage(token, ranking, time, rankingMetadata, {showEvidence}); }
      catch { stats.errors.push("Discover page publication failed"); }
    } else stats.errors.push("Discover page publication failed: deadline reached");
    if (publishBrowse && ctx.hasTime()) {
      try {
        stats.browseCatalog = await store.publishBrowseCatalog(token, time, {showEvidence});
        if (!["published", "newer_page"].includes(stats.browseCatalog.status)) {
          stats.errors.push("Browse catalog was not published");
        }
      } catch { stats.errors.push("Browse catalog publication failed"); }
      // Record worst-case publish size so a later intake can check headroom.
      // Anything other than a fresh publish clears the figures.
      try { await store.apply(token, [[CONTROL, {browseHeadroom: browseHeadroom(stats.browseCatalog, time)}]]); }
      catch { stats.errors.push("Browse headroom not recorded"); }
    } else if (publishBrowse) stats.errors.push("Browse catalog was not published: deadline reached");
    if (stats.refresh) stats.refresh.publicationMs = Math.round(performance.now() - publicationStart);
    // After both publishes, before the release; it catches all of its own errors.
    if (ctx.feedMeasure) await finishFeedMeasure(ctx, readChangePage);
    await store.apply(token, [[CONTROL, {lastRun: time, token: null, leaseUntil: null}]]);
    return stats;
  } catch (error) {
    // Let a successor recover immediately on ordinary failure; a lost lease
    // must never be released by its previous owner.
    await store.apply(token, [[CONTROL, {token: null, leaseUntil: null}]]).catch(() => {});
    throw error;
  }
}

module.exports = {runCatalogJob, refreshTitle, nextDetailCoverage, detailChangedAt, planSeasonBatches,
  scheduledRunAllowed, DEFAULT_TITLES, MAX_TITLES, MAX_SEASON_BATCHES_PER_TURN, MAX_SEASON_CALLS_PER_TURN, MAX_EPISODES_PER_BATCH, LEGACY_SCAN_SIZE};
