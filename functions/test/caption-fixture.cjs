"use strict";

// One Discover and Browse input that reaches every caption reason. The golden
// digests in discover-page.test.js and discover-browse.test.js were taken from
// this input before the caption report existed, so a change to any published
// byte fails them.

const time = hour => new Date(Date.UTC(2026, 11, 5, hour)).toISOString();
const comedy = {id: 35, name: "Comedy"};
const drama = {id: 18, name: "Drama"};
const PUBLISHED_AT = time(10);

function show(id, genres = [comedy]) {
  return {showID: id, name: "Show " + id, voteCount: 1000 - id, genres, posterPath: "/poster.jpg"};
}

function verified(id, hour = 0, extra = {}) {
  return {...show(id), seasonCount: 3, voteAverage: 1, readinessV2: {
    ruleVersion: 2, fullSeasons: [1], seasonProofs: [{seasonNumber: 1, observedAt: time(hour)}],
    lifecycle: "ongoing", verifiedAt: time(hour), sourceObservedAt: time(hour), expiresAt: null,
    verifiedSeasonCount: 1, fullSeries: false, watchThroughSeason: 1, fullSeasonCount: null,
    label: "Season 1 complete", ...extra,
  }};
}

const v2 = {active: {proofVersion: 2}};

// [id, show row, work row, expected reason (null when a caption shows)]
function captionCases() {
  return [
    [1, verified(1), v2, null],
    [2, verified(2), v2, null],
    [3, verified(3), {...v2, window: {startDate: "2026-12-05", endDate: "2026-12-05"}, windowAt: time(4)}, "window"],
    [4, verified(4), {...v2, window: {startDate: "2026-12-05", endDate: "2026-12-05"}, windowAt: time(8)}, "window"],
    // A window set before windowAt existed: its age is unknown.
    [5, verified(5), {...v2, window: {startDate: "2026-12-04", endDate: "2026-12-04"}}, "window"],
    [6, verified(6), {...v2, forceSeasonRefresh: true}, "pendingRefresh"],
    [7, verified(7), {...v2, dirtySeasons: [1]}, "pendingRefresh"],
    [8, verified(8), {...v2, stage: {recheckThrough: time(1)}}, "recheck"],
    // Evidence older than the gap cutoff (time(-45)).
    [9, verified(9, -46), v2, "cutoff"],
    // No heartbeat, and its own evidence is more than 48 h old.
    [10, verified(10, -40), v2, "expired"],
    [11, {...show(11), seasonCount: 3}, undefined, "notAdopted"],
    [12, verified(12), {active: {proofVersion: 1}}, "notAdopted"],
    [13, verified(13, 0, {label: "Wrong label"}), v2, "other"],
  ];
}

function captionFixture() {
  const cases = captionCases();
  const shows = cases.map(([, row]) => row);
  // A Drama row too, so the first 8 of a second row are visible.
  shows[1] = {...shows[1], genres: [comedy, drama]};
  shows[12] = {...shows[12], genres: [drama]};
  const works = new Map(cases.filter(([, , work]) => work).map(([id, , work]) => [id, work]));
  const control = {feedCurrent: false, lastChangeGap: {from: "2026-12-03", through: "2026-12-03", observedThrough: time(-45)}};
  // Featured: one stored title and one the catalog has never stored.
  const featuredPage = {schemaVersion: 1, cards: [show(3), show(99)]};
  return {cases, shows, works, control, featuredPage, publishedAt: PUBLISHED_AT};
}

module.exports = {captionFixture, captionCases, time, PUBLISHED_AT};
