const assert = require("node:assert/strict");
const {test} = require("node:test");

// Written from docs/specs/genre-discovery-intake.md ("Proposed behavior" 3, 4
// and 6) and the phase 4 interface contract. Pure functions only; no I/O.
const {
  INTAKE_GENRES, INTAKE_THRESHOLD, INTAKE_MAX_ADMISSIONS, MAX_GENRE_PAGE,
  INTAKE_WRITE_LIMIT, INTAKE_BYTE_LIMIT, HEADROOM_MAX_AGE_HOURS, INTAKE_TIME_RESERVE_MS,
  INTAKE_LATE_TOLERANCE_MS, SHORTFALL_REASONS, normalizeGenreCursor, nextGenreCursor, intakeHeadroom, backlogCauses,
} = require("../genre-intake");

const GENRES = [10759, 16, 35, 80, 99, 18, 10751, 10762, 9648, 10765, 10768, 37];
const MiB = 1024 * 1024;
const HOUR = 60 * 60 * 1000;

function pages(fill = () => 1) {
  return Object.fromEntries(GENRES.map((genre, i) => [genre, fill(genre, i)]));
}
function cursor({next = 0, failures = 0, pageOf} = {}) {
  return {next, pages: pages(pageOf), failures};
}
function deepFreeze(value) {
  if (value && typeof value === "object") {
    Object.freeze(value);
    for (const child of Object.values(value)) deepFreeze(child);
  }
  return value;
}
const FULL = (n = 2) => ({ok: true, empty: false, unknown: n, admitted: n});
const PARTIAL = {ok: true, empty: false, unknown: 3, admitted: 2};
const EMPTY = {ok: true, empty: true, unknown: 0, admitted: 0};
const FAILED = {ok: false};

test("intake constants match the approved spec", () => {
  assert.deepEqual(INTAKE_GENRES, GENRES);
  // News, Reality, Soap and Talk are excluded.
  for (const excluded of [10763, 10764, 10766, 10767]) assert.ok(!INTAKE_GENRES.includes(excluded));
  assert.equal(INTAKE_THRESHOLD, 900);
  assert.equal(INTAKE_MAX_ADMISSIONS, 4);
  assert.equal(MAX_GENRE_PAGE, 5);
  assert.equal(INTAKE_WRITE_LIMIT, 360);
  assert.equal(INTAKE_BYTE_LIMIT, 4 * MiB);
  assert.equal(HEADROOM_MAX_AGE_HOURS, 36);
  assert.equal(INTAKE_TIME_RESERVE_MS, 60000);
});

// ---- normalizeGenreCursor ----

test("a missing or non-object cursor normalizes to genre 0, page 1 everywhere and no failures", () => {
  for (const raw of [undefined, null, "cursor", 7, [], true]) {
    assert.deepEqual(normalizeGenreCursor(raw), cursor(), JSON.stringify(raw));
  }
});

test("each malformed cursor part falls back to its own default and valid parts are kept", () => {
  const raw = {
    next: 5,
    failures: 1,
    pages: {16: 3, 35: 9, 80: 0, 99: "2", 18: 2.5, 10751: -1, 10762: null, 37: 5, 12345: 4},
  };
  const expected = cursor({next: 5, failures: 1, pageOf: genre => ({16: 3, 37: 5})[genre] ?? 1});
  assert.deepEqual(normalizeGenreCursor(raw), expected);
  // Unknown genres are dropped; every one of the 12 genres is present.
  assert.deepEqual(Object.keys(normalizeGenreCursor(raw).pages).map(Number).sort((a, b) => a - b),
    [...GENRES].sort((a, b) => a - b));
});

test("an out-of-range or non-integer next and failures fall back to 0", () => {
  for (const next of [12, -1, 1.5, "3", null, NaN]) {
    assert.equal(normalizeGenreCursor({next, pages: pages(), failures: 0}).next, 0, String(next));
  }
  assert.equal(normalizeGenreCursor({next: 11}).next, 11);
  for (const failures of [-1, 1.5, "1", null, NaN]) {
    assert.equal(normalizeGenreCursor({next: 2, failures}).failures, 0, String(failures));
  }
  // A missing pages map still yields all 12 genres at page 1.
  assert.deepEqual(normalizeGenreCursor({next: 4, failures: 1}), cursor({next: 4, failures: 1}));
  assert.deepEqual(normalizeGenreCursor({next: 4, pages: "bad"}).pages, pages());
});

test("normalizeGenreCursor does not mutate its input", () => {
  const raw = deepFreeze({next: 3, pages: {16: 2, 35: 99}, failures: 1});
  const copy = structuredClone(raw);
  normalizeGenreCursor(raw);
  assert.deepEqual(raw, copy);
});

// ---- nextGenreCursor ----

test("per-genre pages survive a full rotation of 12 genres", () => {
  const start = cursor({pageOf: (_, i) => (i % 5) + 1});
  // A rotation of partial pages visits every genre once and keeps every page.
  let state = start;
  for (let i = 0; i < 12; i++) {
    assert.equal(state.next, i);
    state = nextGenreCursor(state, PARTIAL);
  }
  assert.deepEqual(state, start);
  // A rotation of fully admitted pages advances each genre by exactly one page.
  for (let i = 0; i < 12; i++) state = nextGenreCursor(state, FULL());
  assert.deepEqual(state, cursor({pageOf: (_, i) => ((i % 5) + 1) % 5 + 1}));
});

test("only the current genre's page changes", () => {
  const start = cursor({next: 3, pageOf: (_, i) => (i % 5) + 1});
  const after = nextGenreCursor(start, FULL());
  for (const [i, genre] of GENRES.entries()) {
    assert.equal(after.pages[genre], i === 3 ? start.pages[genre] % 5 + 1 : start.pages[genre], String(genre));
  }
});

test("the page wraps from 5 back to 1 after a fully admitted page", () => {
  const atFour = nextGenreCursor(cursor({next: 2, pageOf: g => (g === 35 ? 4 : 1)}), FULL());
  assert.equal(atFour.pages[35], 5);
  assert.equal(atFour.next, 3);
  const atFive = nextGenreCursor(cursor({next: 2, pageOf: g => (g === 35 ? 5 : 1)}), FULL());
  assert.equal(atFive.pages[35], 1);
});

test("a page with no unknown titles (0 === 0) counts as fully admitted", () => {
  const after = nextGenreCursor(cursor({next: 0, pageOf: g => (g === 10759 ? 2 : 1)}), FULL(0));
  assert.equal(after.pages[10759], 3);
  assert.equal(after.next, 1);
  assert.equal(after.failures, 0);
});

test("an empty valid page resets that genre to page 1 and advances", () => {
  const start = cursor({next: 4, failures: 1, pageOf: g => (g === 99 ? 3 : 2)});
  const after = nextGenreCursor(start, EMPTY);
  assert.equal(after.pages[99], 1, "empty resets rather than advancing the page");
  assert.equal(after.next, 5);
  assert.equal(after.failures, 0);
  for (const genre of GENRES) if (genre !== 99) assert.equal(after.pages[genre], 2);
});

test("partial room (3 unknown, 2 admitted) keeps the page and advances next", () => {
  const start = cursor({next: 6, failures: 1, pageOf: g => (g === 10751 ? 4 : 1)});
  const after = nextGenreCursor(start, PARTIAL);
  assert.equal(after.pages[10751], 4);
  assert.equal(after.next, 7);
  assert.equal(after.failures, 0);
});

test("one failure keeps the cursor in place; a second in a row advances and resets failures", () => {
  const start = cursor({next: 9, pageOf: g => (g === 9648 ? 3 : 1)});
  const once = nextGenreCursor(start, FAILED);
  assert.deepEqual(once, {...start, failures: 1});
  const twice = nextGenreCursor(once, FAILED);
  assert.equal(twice.next, 10);
  assert.equal(twice.failures, 0);
  assert.equal(twice.pages[9648], 3, "a failure never moves the page");
  assert.deepEqual(twice.pages, start.pages);
});

test("a successful read resets failures before they reach 2", () => {
  for (const outcome of [FULL(), PARTIAL, EMPTY]) {
    const failed = nextGenreCursor(cursor({next: 1}), FAILED);
    assert.equal(failed.failures, 1);
    const recovered = nextGenreCursor(failed, outcome);
    assert.equal(recovered.failures, 0);
    assert.equal(recovered.next, 2);
    // The next failure is the first in a row again, so the cursor stays.
    const failedAgain = nextGenreCursor(recovered, FAILED);
    assert.equal(failedAgain.next, 2);
    assert.equal(failedAgain.failures, 1);
  }
});

test("next wraps from the last genre to the first, on success and after two failures", () => {
  assert.equal(nextGenreCursor(cursor({next: 11}), PARTIAL).next, 0);
  assert.equal(nextGenreCursor(cursor({next: 11, failures: 1}), FAILED).next, 0);
});

test("nextGenreCursor is pure and never mutates its input", () => {
  for (const outcome of [FULL(), PARTIAL, EMPTY, FAILED]) {
    const input = deepFreeze(cursor({next: 5, failures: 1, pageOf: (_, i) => (i % 5) + 1}));
    const copy = structuredClone(input);
    const first = nextGenreCursor(input, outcome);
    const second = nextGenreCursor(input, outcome);
    assert.deepEqual(input, copy);
    assert.deepEqual(first, second);
    assert.notEqual(first, input);
    assert.notEqual(first.pages, input.pages);
  }
});

// ---- nextGenreCursor with totalPages (review fix 3) ----

const at = (genre, page) => cursor({next: GENRES.indexOf(genre), failures: 1, pageOf: g => (g === genre ? page : 2)});

test("a fully admitted last page resets the genre to page 1, advances and clears failures", () => {
  for (const [page, totalPages] of [[3, 3], [1, 1], [4, 2]]) {
    const after = nextGenreCursor(at(80, page), {...FULL(), totalPages});
    assert.equal(after.pages[80], 1, `page ${page} of ${totalPages}`);
    assert.equal(after.next, GENRES.indexOf(80) + 1);
    assert.equal(after.failures, 0);
    for (const genre of GENRES) if (genre !== 80) assert.equal(after.pages[genre], 2);
  }
  // 0 === 0 on the last page also counts as fully admitted.
  assert.equal(nextGenreCursor(at(80, 2), {...FULL(0), totalPages: 2}).pages[80], 1);
});

test("a partially admitted last page keeps the page", () => {
  const after = nextGenreCursor(at(18, 3), {...PARTIAL, totalPages: 3});
  assert.equal(after.pages[18], 3);
  assert.equal(after.next, GENRES.indexOf(18) + 1);
  assert.equal(after.failures, 0);
});

test("before the last page, a fully admitted page still advances by one", () => {
  const after = nextGenreCursor(at(18, 2), {...FULL(), totalPages: 3});
  assert.equal(after.pages[18], 3);
  assert.equal(after.next, GENRES.indexOf(18) + 1);
});

test("without totalPages, a fully admitted page keeps today's advance and wrap", () => {
  for (const totalPages of [null, undefined]) {
    const outcome = totalPages === undefined ? FULL() : {...FULL(), totalPages};
    assert.equal(nextGenreCursor(at(37, 2), outcome).pages[37], 3, String(totalPages));
    assert.equal(nextGenreCursor(at(37, 5), outcome).pages[37], 1, String(totalPages));
  }
});

test("a failure ignores totalPages and an empty page still resets", () => {
  assert.equal(nextGenreCursor(at(35, 4), EMPTY).pages[35], 1);
  assert.equal(nextGenreCursor(at(35, 4), {...EMPTY, totalPages: 9}).pages[35], 1);
  assert.deepEqual(nextGenreCursor(cursor({next: 2, pageOf: g => (g === 35 ? 4 : 1)}), FAILED).pages[35], 4);
});

// ---- intakeHeadroom ----

const NOW = "2026-12-05T12:00:00.000Z";
const hoursBefore = hours => new Date(Date.parse(NOW) - hours * HOUR).toISOString();
const stats = (overrides = {}) => ({status: "published", pages: 100, previousPages: 100,
  totalBytes: 1 * MiB, at: hoursBefore(1), ...overrides});

test("recent, published stats within both limits allow intake", () => {
  assert.deepEqual(intakeHeadroom(stats(), NOW), {ok: true});
  // The first publish has no previous manifest.
  assert.deepEqual(intakeHeadroom(stats({previousPages: 0}), NOW), {ok: true});
});

test("missing or malformed stats are browse_stats_missing", () => {
  const malformed = [undefined, null, "published", [], {},
    stats({pages: undefined}), stats({pages: -1}), stats({pages: 1.5}),
    stats({pages: "10"}), stats({previousPages: undefined}), stats({previousPages: NaN}),
    stats({totalBytes: undefined}), stats({totalBytes: -1}), stats({totalBytes: "1"})];
  for (const value of malformed) {
    assert.deepEqual(intakeHeadroom(value, NOW), {ok: false, reason: "browse_stats_missing"}, JSON.stringify(value));
  }
});

test("any publish status other than published is browse_not_published", () => {
  for (const status of ["overflow", "no_publishable_cards", "newer_page", "failed"]) {
    assert.deepEqual(intakeHeadroom(stats({status}), NOW), {ok: false, reason: "browse_not_published"}, status);
  }
  // The shape the worker records after a refused publish also stops intake.
  const recorded = {status: "overflow", pages: null, previousPages: null, totalBytes: null, at: hoursBefore(1)};
  assert.equal(intakeHeadroom(recorded, NOW).ok, false);
});

test("stats older than 36 hours or from the future are browse_stats_stale", () => {
  assert.deepEqual(intakeHeadroom(stats({at: hoursBefore(36)}), NOW), {ok: true}, "exactly 36 hours is fresh");
  const justOver = new Date(Date.parse(NOW) - 36 * HOUR - 1).toISOString();
  assert.deepEqual(intakeHeadroom(stats({at: justOver}), NOW), {ok: false, reason: "browse_stats_stale"});
  assert.deepEqual(intakeHeadroom(stats({at: hoursBefore(24 * 30)}), NOW), {ok: false, reason: "browse_stats_stale"});
  assert.deepEqual(intakeHeadroom(stats({at: hoursBefore(-1)}), NOW), {ok: false, reason: "browse_stats_stale"});
  assert.deepEqual(intakeHeadroom(stats({at: NOW}), NOW), {ok: true});
  assert.equal(intakeHeadroom(stats({at: "yesterday"}), NOW).ok, false);
});

test("worst-case writes of 360 pass and 361 stop intake", () => {
  assert.deepEqual(intakeHeadroom(stats({pages: 180, previousPages: 179}), NOW), {ok: true});
  assert.deepEqual(intakeHeadroom(stats({pages: 359, previousPages: 0}), NOW), {ok: true});
  assert.deepEqual(intakeHeadroom(stats({pages: 180, previousPages: 180}), NOW), {ok: false, reason: "browse_writes"});
  assert.deepEqual(intakeHeadroom(stats({pages: 360, previousPages: 0}), NOW), {ok: false, reason: "browse_writes"});
});

test("total bytes of exactly 4 MiB pass and one byte more stops intake", () => {
  assert.deepEqual(intakeHeadroom(stats({totalBytes: 4 * MiB}), NOW), {ok: true});
  assert.deepEqual(intakeHeadroom(stats({totalBytes: 4 * MiB + 1}), NOW), {ok: false, reason: "browse_bytes"});
});

test("headroom reasons are checked in the specified order", () => {
  const stale = hoursBefore(48);
  assert.equal(intakeHeadroom(stats({status: "overflow", at: stale, pages: 400}), NOW).reason, "browse_not_published");
  assert.equal(intakeHeadroom(stats({at: stale, pages: 400, totalBytes: 5 * MiB}), NOW).reason, "browse_stats_stale");
  assert.equal(intakeHeadroom(stats({pages: 400, totalBytes: 5 * MiB}), NOW).reason, "browse_writes");
});

// ---- Backlog causes ----

const QUIET = {requests: 0, time: 0, throttled: 0};

test("late work is 24 hours past due, and only requests, time and throttling count as running short", () => {
  assert.equal(INTAKE_LATE_TOLERANCE_MS, 24 * HOUR);
  assert.deepEqual([...SHORTFALL_REASONS], ["requests", "time", "throttled"]);
  assert.ok(Object.isFrozen(SHORTFALL_REASONS));
});

test("no late work, every title reached and no shortfall gives no causes", () => {
  assert.deepEqual(backlogCauses({overdueCount: 0, notAttempted: 0, shortfalls: QUIET}), []);
});

test("pacing and conflict deferrals are not causes", () => {
  assert.deepEqual(backlogCauses({overdueCount: 0, notAttempted: 0,
    shortfalls: {...QUIET, batchLimit: 3, callLimit: 2, newerWriter: 1}}), []);
});

test("each cause is reported on its own and all of them in a fixed order", () => {
  assert.deepEqual(backlogCauses({overdueCount: 1, notAttempted: 0, shortfalls: QUIET}), ["overdue"]);
  assert.deepEqual(backlogCauses({overdueCount: null, notAttempted: 0, shortfalls: QUIET}), ["count_failed"]);
  assert.deepEqual(backlogCauses({overdueCount: 0, notAttempted: 2, shortfalls: QUIET}), ["not_attempted"]);
  assert.deepEqual(backlogCauses({overdueCount: 0, notAttempted: 0, shortfalls: {...QUIET, requests: 1}}),
    ["deferred_requests"]);
  assert.deepEqual(backlogCauses({overdueCount: 0, notAttempted: 0, shortfalls: {...QUIET, time: 1}}),
    ["deferred_time"]);
  assert.deepEqual(backlogCauses({overdueCount: 0, notAttempted: 0, shortfalls: {...QUIET, throttled: 1}}),
    ["deferred_throttled"]);
  assert.deepEqual(backlogCauses({overdueCount: 5, notAttempted: 1, shortfalls: {throttled: 1, time: 2, requests: 3}}),
    ["overdue", "not_attempted", "deferred_requests", "deferred_time", "deferred_throttled"]);
  assert.deepEqual(backlogCauses({overdueCount: null, notAttempted: 1, shortfalls: QUIET}),
    ["count_failed", "not_attempted"]);
});

test("missing shortfalls count as none", () => {
  assert.deepEqual(backlogCauses({overdueCount: 0, notAttempted: 0}), []);
});
