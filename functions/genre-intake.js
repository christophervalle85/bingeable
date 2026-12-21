"use strict";

// Development-only intake of new titles from TMDB's TV discovery, one genre
// per run. Everything here is pure; the job does the reads and writes.

// Fixed order. News, Reality, Soap and Talk are left out: their popular titles
// are long-running daily shows that cost many requests and rarely binge well.
const INTAKE_GENRES = Object.freeze([10759, 16, 35, 80, 99, 18, 10751, 10762, 9648, 10765, 10768, 37]);
// Lower than the shared 950 limit so ranking and Search keep 50 slots.
const INTAKE_THRESHOLD = 900;
const INTAKE_MAX_ADMISSIONS = 4;
const MAX_GENRE_PAGE = 5;
const MAX_FAILURES = 2;
// 80% of Browse's 450-write and 5 MiB transaction limits.
const INTAKE_WRITE_LIMIT = 360;
const INTAKE_BYTE_LIMIT = 4 * 1024 * 1024;
const HEADROOM_MAX_AGE_HOURS = 36;
// Intake starts only with this much of the job's working time left, so it can
// never use up the Discover and Browse publish window.
const INTAKE_TIME_RESERVE_MS = 60000;
const HOUR = 3600000;
// Work due longer ago than this is late, and late work holds intake back.
const INTAKE_LATE_TOLERANCE_MS = 24 * HOUR;
// Deferral reasons that mean the run ran short. Pacing (batchLimit, callLimit)
// and conflicts (newerWriter) do not.
const SHORTFALL_REASONS = Object.freeze(["requests", "time", "throttled"]);

const isObject = value => value !== null && typeof value === "object" && !Array.isArray(value);
const inRange = (value, min, max) => Number.isSafeInteger(value) && value >= min && value <= max;
const validCount = value => Number.isSafeInteger(value) && value >= 0;

// Any missing or invalid part falls back to its default, so a damaged control
// document restarts the rotation rather than stopping it.
function normalizeGenreCursor(raw) {
  const source = isObject(raw) ? raw : {};
  const pages = isObject(source.pages) ? source.pages : {};
  return {
    next: inRange(source.next, 0, INTAKE_GENRES.length - 1) ? source.next : 0,
    pages: Object.fromEntries(INTAKE_GENRES.map(genre => {
      const page = pages[genre];
      return [genre, inRange(page, 1, MAX_GENRE_PAGE) ? page : 1];
    })),
    failures: validCount(source.failures) ? source.failures : 0,
  };
}

// `outcome` is {ok: false} for a failed request or admission, or {ok: true,
// empty, unknown, admitted, totalPages} for a valid page; `totalPages` may be
// null or undefined when TMDB did not report it. Returns a new cursor; the input is not changed.
function nextGenreCursor(cursor, outcome) {
  const current = normalizeGenreCursor(cursor);
  const genre = INTAKE_GENRES[current.next];
  const advance = (current.next + 1) % INTAKE_GENRES.length;
  if (!isObject(outcome) || typeof outcome.ok !== "boolean") throw new Error("Invalid intake outcome");
  if (!outcome.ok) {
    const failures = current.failures + 1;
    // Two failures in a row on the same genre and page move the rotation on.
    if (failures >= MAX_FAILURES) return {...current, next: advance, failures: 0};
    return {...current, failures};
  }
  const {empty, unknown, admitted, totalPages} = outcome;
  if (typeof empty !== "boolean" || !validCount(unknown) || !validCount(admitted) || admitted > unknown ||
      (totalPages != null && !(Number.isSafeInteger(totalPages) && totalPages > 0))) {
    throw new Error("Invalid intake outcome");
  }
  const pages = {...current.pages};
  const lastPage = totalPages != null && pages[genre] >= totalPages;
  if (empty) pages[genre] = 1;
  // A drained last page starts the genre over rather than asking past the end.
  else if (admitted === unknown) pages[genre] = lastPage ? 1 : pages[genre] % MAX_GENRE_PAGE + 1;
  // Otherwise unknown titles are left on this page; revisit it next time.
  return {next: advance, pages, failures: 0};
}

// Worst-case Browse headroom from the last recorded publish. Checks run in a
// fixed order so the reported reason is stable.
function intakeHeadroom(browseHeadroom, now) {
  const nowMs = now instanceof Date ? now.getTime() : Date.parse(now);
  if (!Number.isFinite(nowMs)) throw new Error("Invalid intake time");
  if (!isObject(browseHeadroom) || typeof browseHeadroom.status !== "string") {
    return {ok: false, reason: "browse_stats_missing"};
  }
  if (browseHeadroom.status !== "published") return {ok: false, reason: "browse_not_published"};
  const {pages, previousPages, totalBytes, at} = browseHeadroom;
  // A first publish records previousPages as 0; null means it was never recorded.
  const atMs = typeof at === "string" ? Date.parse(at) : NaN;
  if (!validCount(pages) || !validCount(previousPages) || !validCount(totalBytes) || !Number.isFinite(atMs)) {
    return {ok: false, reason: "browse_stats_missing"};
  }
  if (atMs > nowMs || nowMs - atMs > HEADROOM_MAX_AGE_HOURS * HOUR) return {ok: false, reason: "browse_stats_stale"};
  // A full rewrite writes every page, deletes every old one, and the manifest.
  if (pages + previousPages + 1 > INTAKE_WRITE_LIMIT) return {ok: false, reason: "browse_writes"};
  if (totalBytes > INTAKE_BYTE_LIMIT) return {ok: false, reason: "browse_bytes"};
  return {ok: true};
}

// Why due work should keep intake waiting, in a fixed order; empty when
// nothing should. `overdueCount` is null when the count failed.
function backlogCauses({overdueCount, notAttempted, shortfalls}) {
  const causes = [];
  if (overdueCount === null) causes.push("count_failed");
  else if (overdueCount > 0) causes.push("overdue");
  if (notAttempted > 0) causes.push("not_attempted");
  for (const reason of SHORTFALL_REASONS) if (shortfalls?.[reason] > 0) causes.push("deferred_" + reason);
  return causes;
}

module.exports = {INTAKE_GENRES, INTAKE_THRESHOLD, INTAKE_MAX_ADMISSIONS, MAX_GENRE_PAGE,
  INTAKE_WRITE_LIMIT, INTAKE_BYTE_LIMIT, HEADROOM_MAX_AGE_HOURS, INTAKE_TIME_RESERVE_MS,
  INTAKE_LATE_TOLERANCE_MS, SHORTFALL_REASONS, normalizeGenreCursor, nextGenreCursor, intakeHeadroom, backlogCauses};
