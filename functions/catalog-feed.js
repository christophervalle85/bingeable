"use strict";

// Phase 1 change-feed measurement (CATALOG_FEED_MEASURE, development only).
// Log-only: nothing here sets a window, moves the feed cursor or changes a
// published page. The only write is the best-effort `feedMeasure` record of
// the largest validated total_results seen for each day, plus whether each
// day's 12:00 shadow settle confirmed it (`feedMeasureSettled`).

const HOUR = 3600000;
const DAY = 24 * HOUR;
// Shadow passes share one page allowance per run, from requests the run left over.
const SHADOW_MAX_PAGES = 25;
// Checked before every shadow page: a list request's 12 s timeout plus 30 s
// for the measure record and the lease release.
const SHADOW_PAGE_RESERVE_MS = 42000;
// A page outside these limits is not a credible change list for one day
// (development's limit; spec §5.1).
const MAX_PAGES_PER_DAY = 40;
const MAX_TOTAL_RESULTS = 100 * MAX_PAGES_PER_DAY;
const MAX_CHANGE_ROWS = 499;
// TMDB's change list returns 100 rows on every page but the last.
const PAGE_SIZE = 100;
const FEED_MEASURE_DAYS = 4;
const DAY_PATTERN = /^\d{4}-\d{2}-\d{2}$/;

const iso = ms => new Date(ms).toISOString();
const validID = value => Number.isSafeInteger(value) && value > 0;
const count = value => Number.isSafeInteger(value) && value >= 0;
const remaining = source => source.remainingRequests ?? Infinity;
const span = values => values.length ? [Math.min(...values), Math.max(...values)] : null;

// Why a read page's total doesn't count, for the run log:
// - malformed: not a list page (rows, IDs, page number or totals unusable);
// - cap: over the day limits above;
// - zero_mismatch: no pages but some results, or the reverse (an empty day
//   reported as 1 page of 0 results lands here);
// - over_total: more results than its pages can hold, or more rows than results;
// - not_full: a page before the last without exactly 100 rows, or a last page
//   over 100.
const REJECT_REASONS = Object.freeze(["malformed", "cap", "zero_mismatch", "over_total", "not_full"]);

// {total} if the page on its own is a valid list page within the limits
// above, else {reason}. Agreement with other pages is not required: a
// well-formed page is a real observation of the day. It must agree with
// itself, though: maxObserved only ever goes up, so one inflated total would
// stay for days.
function checkPage(data, page) {
  if (!Array.isArray(data?.results) || data.results.length > MAX_CHANGE_ROWS ||
      data.results.some(row => !validID(row?.id)) || data.page !== page ||
      !count(data.total_pages) || page > Math.max(1, data.total_pages) || !count(data.total_results)) {
    return {reason: "malformed"};
  }
  const {total_pages: pages, total_results: total} = data;
  if (pages > MAX_PAGES_PER_DAY || total > MAX_TOTAL_RESULTS) return {reason: "cap"};
  const rows = data.results.length;
  const last = Math.max(1, pages);
  if ((pages === 0) !== (total === 0)) return {reason: "zero_mismatch"};
  if (total > PAGE_SIZE * last || rows > total) return {reason: "over_total"};
  if (page < last ? rows !== PAGE_SIZE : rows > PAGE_SIZE) return {reason: "not_full"};
  return {total};
}

// The page's validated total_results, or null.
function validatedTotal(data, page) {
  return checkPage(data, page).total ?? null;
}

// The stored record, keeping only well-formed entries.
function storedMeasure(value) {
  const days = {};
  if (!value || typeof value !== "object" || Array.isArray(value)) return days;
  for (const [day, total] of Object.entries(value)) if (DAY_PATTERN.test(day) && count(total)) days[day] = total;
  return days;
}

const newest = days => Object.fromEntries(Object.entries(days).sort(([a], [b]) => b.localeCompare(a))
  .slice(0, FEED_MEASURE_DAYS));

// max(existing, new) per day, keeping the newest FEED_MEASURE_DAYS days.
function mergeMeasure(existing, observed) {
  const merged = storedMeasure(existing);
  for (const [day, total] of Object.entries(storedMeasure(observed))) merged[day] = Math.max(merged[day] ?? 0, total);
  return newest(merged);
}

// Whether each day's 12:00 shadow settle confirmed it, keeping only
// well-formed entries.
function storedSettled(value) {
  const days = {};
  if (!value || typeof value !== "object" || Array.isArray(value)) return days;
  for (const [day, settled] of Object.entries(value)) if (DAY_PATTERN.test(day) && typeof settled === "boolean") days[day] = settled;
  return days;
}

// A confirmed day stays confirmed; newest FEED_MEASURE_DAYS days.
function mergeSettled(existing, settled) {
  const merged = storedSettled(existing);
  for (const [day, value] of Object.entries(storedSettled(settled))) merged[day] = merged[day] === true || value;
  return newest(merged);
}

// Per-run state. `observe` is handed to readChangePage; it never throws, so a
// measurement fault can't fail the feed step.
function createFeedMeasure(control) {
  const observed = new Map();
  const stored = storedMeasure(control?.feedMeasure);
  const rejected = Object.fromEntries(REJECT_REASONS.map(reason => [reason, 0]));
  return {
    observed,
    stored,
    // As stored when this run took the lease.
    settledBefore: storedSettled(control?.feedMeasureSettled),
    // This run's 12:00 settle outcomes, written with the measure record.
    settled: {},
    // Pages read and parsed whose total didn't count, by reason, from the
    // regular reader and the shadow passes alike.
    rejected,
    observe(day, page, data) {
      try {
        if (typeof day !== "string" || !DAY_PATTERN.test(day)) return;
        const {total, reason} = checkPage(data, page);
        if (reason) rejected[reason]++;
        else if (total > (observed.get(day) ?? -1)) observed.set(day, total);
      } catch {
        // Unreachable for plain JSON; a page that can't be inspected isn't counted.
      }
    },
    maxObserved(day) {
      const values = [stored[day], observed.get(day)].filter(count);
      return values.length ? Math.max(...values) : null;
    },
  };
}

// The run-log counters. rejectedPages is the measure's live tally, so the
// counts survive a run that fails before the shadow passes.
function measureReport(measure) {
  return {windowsSet: 0, rewindowed: 0, observedDays: 0, maxObservedWritten: false, maxObservedFailures: 0,
    passErrors: 0, rejectedPages: measure ? measure.rejected :
      Object.fromEntries(REJECT_REASONS.map(reason => [reason, 0]))};
}

// Which shadow passes this run makes, by its 6-hour UTC slot.
function shadowPlan(now) {
  const slot = Math.floor(new Date(now).getUTCHours() / 6) * 6;
  const today = Date.parse(now.slice(0, 10));
  const yesterday = iso(today - DAY).slice(0, 10);
  if (slot === 12) return [{day: yesterday, kind: "settle"}];
  if (slot === 18) return [{day: yesterday, kind: "retry"}, {day: iso(today - 2 * DAY).slice(0, 10), kind: "reread"}];
  return [];
}

// Reads day D from page 1 up to the largest total_pages seen (capped), and
// keeps reading when pages disagree so every ID is collected. Sets no windows.
async function shadowPass(ctx, measure, budget, readChangePage, {day, kind}) {
  const {source} = ctx;
  const ids = new Set();
  const totals = [];
  const ages = [];
  let date = null;
  let pages = 0;
  let consistent = true;
  let stopped = "complete";
  let first = null;
  let received = 0;
  let lastPage = 1;
  for (let page = 1; page <= lastPage; page++) {
    if (budget.pages >= SHADOW_MAX_PAGES) stopped = "page_cap";
    else if (remaining(source) < 1) stopped = "no_requests";
    else if (!ctx.hasTime(SHADOW_PAGE_RESERVE_MS)) stopped = "no_time";
    if (stopped !== "complete") break;
    budget.pages++;
    pages++;
    const cursor = {day, page};
    if (first) {
      cursor.expectedTotalPages = first.totalPages;
      if (first.totalResults !== undefined) cursor.expectedTotalResults = first.totalResults;
      cursor.receivedResults = received;
    }
    const {data, reason} = await readChangePage(source, cursor, measure.observe);
    const meta = source.lastChangeListMeta;
    if (count(meta?.age)) ages.push(meta.age);
    if (date === null && typeof meta?.date === "string") date = meta.date;
    // No page (request_failed, http_error, invalid_json, or an oversized
    // invalid_page), a malformed page, one past the last page, or one over the
    // day limits ends the pass. Pages that merely disagree don't.
    if (!data) stopped = reason;
    else if (reason === "invalid_page" || data.total_pages > MAX_PAGES_PER_DAY ||
        data.total_results > MAX_TOTAL_RESULTS) stopped = "invalid_page";
    else if (reason === "page_out_of_range") stopped = reason;
    if (stopped !== "complete") break;
    if (reason) consistent = false;
    for (const row of data.results) if (validID(row?.id)) ids.add(row.id);
    if (count(data.total_results)) totals.push(data.total_results);
    received += data.results.length;
    if (!first) first = {totalPages: data.total_pages, totalResults: data.total_results};
    lastPage = Math.max(lastPage, Math.min(data.total_pages, MAX_PAGES_PER_DAY));
  }
  let knownListed = null;
  // One lookup per pass: about 100-130 sequential `in` queries for a full day
  // (work documents, then shows for the misses), so it needs the time reserve.
  if (ids.size && ctx.hasTime(SHADOW_PAGE_RESERVE_MS)) {
    try {
      knownListed = (await ctx.store.knownShows([...ids])).length;
    } catch {
      // Counted as unknown; the pass report still stands.
    }
  } else if (!ids.size) knownListed = 0;
  const maxObserved = measure.maxObserved(day);
  consistent = consistent && stopped === "complete";
  // Spec §5.2 rules 2 and 3 (strict): consistent, and the pass's own distinct
  // IDs cover the largest validated total ever seen for the day.
  const confirmed = consistent && maxObserved !== null && ids.size >= maxObserved;
  return {day, kind, pages, consistent, confirmed, stopped, totalResults: span(totals), distinctIDs: ids.size,
    knownListed, maxObserved, ageSeconds: span(ages), date};
}

// The 18:00 retry, skipped because the 12:00 settle already confirmed the day.
function skippedPass(measure, {day, kind}) {
  return {day, kind, pages: 0, consistent: null, confirmed: null, stopped: "not_needed", totalResults: null,
    distinctIDs: 0, knownListed: null, maxObserved: measure.maxObserved(day), ageSeconds: null, date: null};
}

// Runs after both publishes and before the lease release. Every failure is
// caught here, so it can never skip a publish or block the release.
async function finishFeedMeasure(ctx, readChangePage) {
  const measure = ctx.feedMeasure;
  const report = ctx.stats.feedMeasure;
  const passes = ctx.stats.feedPasses;
  const budget = {pages: 0};
  for (const plan of shadowPlan(ctx.now)) {
    try {
      // The retry runs only when the 12:00 settle didn't confirm the day (or
      // didn't run, finish or get recorded); otherwise the re-read gets the pages.
      if (plan.kind === "retry" && measure.settledBefore[plan.day] === true) {
        passes.push(skippedPass(measure, plan));
        continue;
      }
      const pass = await shadowPass(ctx, measure, budget, readChangePage, plan);
      passes.push(pass);
      if (plan.kind === "settle") measure.settled[plan.day] = pass.confirmed;
    } catch {
      report.passErrors++;
    }
  }
  report.observedDays = measure.observed.size;
  if (!measure.observed.size && !Object.keys(measure.settled).length) return;
  try {
    await ctx.store.recordFeedMeasure(ctx.token, Object.fromEntries(measure.observed), measure.settled);
    report.maxObservedWritten = true;
  } catch {
    report.maxObservedFailures++;
  }
}

module.exports = {createFeedMeasure, measureReport, finishFeedMeasure, shadowPlan, validatedTotal, checkPage,
  mergeMeasure, mergeSettled, REJECT_REASONS, SHADOW_MAX_PAGES, SHADOW_PAGE_RESERVE_MS, MAX_PAGES_PER_DAY, MAX_TOTAL_RESULTS, FEED_MEASURE_DAYS};
