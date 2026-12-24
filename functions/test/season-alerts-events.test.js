"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {seasonDates, evaluateReadiness} = require("../catalog-readiness");
const {seasonsToTrack, trackSeasons, openEvents, planChecks, recentlyChecked, alertID, alertDue, CHECK_INTERVAL, NO_DAY} =
  require("../season-alerts-events");
const {localDay, tenAM, morningOf} = require("../season-alerts-clock");
const {HOUR, DAY, at, weekly, sameDay, tmdbShow} = require("./season-alerts-fixture.cjs");

const NEW_YORK = "America/New_York";
const find = (events, kind) => events.find(event => event.kind === kind);

// Checks a show at each time in turn, as the server does, and returns the last
// result. Each step is [time, show].
function follow(...steps) {
  let tracked = [];
  let now;
  for (const [stamp, {show, seasons}] of steps) {
    now = at(stamp);
    tracked = trackSeasons({show, seasons, tracked, now, numbers: seasonsToTrack({show, tracked, now})});
  }
  return {tracked, events: openEvents(tracked, now)};
}

// ---- What a season's list says ----

test("a season's dates don't depend on today, unlike the catalog's completeness", () => {
  const {show, seasons} = tmdbShow({seasons: [{number: 1, days: sameDay("2027-03-11", 2)}]});
  assert.deepEqual(seasonDates(show, show.seasons[0], seasons.get(1)),
    {season: 1, firstDay: "2027-03-11", lastDay: "2027-03-11", oneDay: true, listComplete: true, finaleMarked: true});
  const catalog = evaluateReadiness({show, seasons: [seasons.get(1)]}, "2027-03-11T15:00:00Z", "2027-03-11T15:00:00Z");
  assert.deepEqual(catalog.fullSeasons, [], "the catalog still waits for the next UTC day");
});

test("a list is incomplete with an undated episode, a wrong count or a later next episode", () => {
  const dates = ({show, seasons}) => seasonDates(show, show.seasons[0], seasons.get(1));
  const undated = dates(tmdbShow({seasons: [{number: 1, days: ["2027-03-01", null]}]}));
  assert.equal(undated.listComplete, false);
  assert.equal(undated.oneDay, false);
  assert.equal(undated.firstDay, "2027-03-01");
  const short = tmdbShow({seasons: [{number: 1, days: weekly("2027-03-01", 2)}]});
  short.show.seasons[0].episode_count = 8;
  assert.equal(dates(short).listComplete, false);
  assert.equal(dates(short).finaleMarked, false);
  for (const day of ["2027-04-01", null]) {
    const next = tmdbShow({next: [1, 3, day], seasons: [{number: 1, days: weekly("2027-03-01", 2)}]});
    assert.equal(dates(next).listComplete, false, String(day));
  }
  const impossible = dates(tmdbShow({seasons: [{number: 1, days: ["2027-02-30"]}]}));
  assert.equal(impossible.firstDay, null);
});

test("only the last episode's finale mark counts, and another season's list gives nothing", () => {
  const early = tmdbShow({seasons: [{number: 1, days: weekly("2027-03-01", 3), finale: false}]});
  early.seasons.get(1).episodes[1].episode_type = "finale";
  assert.equal(seasonDates(early.show, early.show.seasons[0], early.seasons.get(1)).finaleMarked, false);
  assert.equal(seasonDates(early.show, early.show.seasons[0], undefined), null);
  assert.equal(seasonDates(early.show, early.show.seasons[0], {season_number: 2, episodes: []}), null);
});

test("a season that carries on the previous one's episode numbers still has a first day", () => {
  const {show, seasons} = tmdbShow({seasons: [{number: 1, days: weekly("2026-01-01", 3)},
    {number: 2, days: weekly("2027-03-01", 2)}]});
  seasons.get(2).episodes.forEach((episode, i) => { episode.episode_number = 4 + i; });
  assert.deepEqual(seasonDates(show, show.seasons[1], seasons.get(2)),
    {season: 2, firstDay: "2027-03-01", lastDay: "2027-03-08", oneDay: false, listComplete: true, finaleMarked: true});
});

// ---- Events ----

test("a weekly season starts on its first day and is ready at 10:00 UTC after its last", () => {
  const show = tmdbShow({next: [3, 1, "2027-03-10"], seasons: [{number: 3, days: weekly("2027-03-10", 4)}]});
  const {events} = follow(["2027-03-05T00:00:00Z", show]);
  assert.deepEqual(events, [
    {kind: "ready", season: 3, readyFrom: at("2027-04-01T10:00:00Z")},
    {kind: "starts", season: 3, day: "2027-03-10", allAtOnce: false, learnedAt: at("2027-03-05T00:00:00Z")},
  ]);
});

test("a season released all at once is ready at 10:00 UTC on its release day", () => {
  const show = tmdbShow({next: [2, 1, "2027-03-11"], seasons: [{number: 2, days: sameDay("2027-03-11", 8)}]});
  const {events} = follow(["2027-03-09T00:00:00Z", show]);
  assert.equal(find(events, "ready").readyFrom, at("2027-03-11T10:00:00Z"));
  assert.equal(find(events, "starts").allAtOnce, true);
});

test("without a finale mark nothing is ready, and the season isn't called whole", () => {
  const show = tmdbShow({next: [2, 1, "2027-03-11"], seasons: [{number: 2, days: sameDay("2027-03-11", 8), finale: false}]});
  const {events} = follow(["2027-03-09T00:00:00Z", show]);
  assert.equal(find(events, "ready"), undefined);
  assert.equal(find(events, "starts").allAtOnce, false);
});

test("a finale mark found late counts from then, up to 7 days after the last episode", () => {
  const days = weekly("2027-02-21", 4);
  assert.equal(days.at(-1), "2027-03-14");
  const season = finale => tmdbShow({last: [1, 4, "2027-03-14"], seasons: [{number: 1, days, finale}]});
  const markedAt = stamp => follow(["2027-03-14T06:00:00Z", season(false)], [stamp, season(true)]).tracked[0].readyFrom;
  // Before the usual time it changes nothing.
  assert.equal(markedAt("2027-03-15T06:00:00Z"), at("2027-03-15T10:00:00Z"));
  assert.equal(markedAt("2027-03-15T15:00:00Z"), at("2027-03-15T15:00:00Z"));
  assert.equal(markedAt("2027-03-21T15:00:00Z"), at("2027-03-21T15:00:00Z"));
  const dayEight = follow(["2027-03-14T06:00:00Z", season(false)], ["2027-03-22T00:00:00Z", season(true)]);
  assert.equal(find(dayEight.events, "ready"), undefined);
});

test("a late mark keeps the time it was found at the next checks", () => {
  const season = finale => tmdbShow({last: [1, 4, "2027-03-14"],
    seasons: [{number: 1, days: weekly("2027-02-21", 4), finale}]});
  const {tracked} = follow(["2027-03-16T06:00:00Z", season(false)], ["2027-03-17T06:00:00Z", season(true)],
    ["2027-03-17T12:00:00Z", season(true)], ["2027-03-18T12:00:00Z", season(true)]);
  assert.equal(tracked[0].readyFrom, at("2027-03-17T06:00:00Z"));
});

test("a show first seen with its mark in place doesn't announce a season that ended days ago", () => {
  const show = tmdbShow({last: [1, 4, "2027-03-14"], seasons: [{number: 1, days: weekly("2027-02-21", 4)}]});
  const {tracked, events} = follow(["2027-03-19T06:00:00Z", show]);
  assert.equal(tracked[0].readyFrom, at("2027-03-15T10:00:00Z"));
  assert.deepEqual(events, []);
});

// Three episodes, the last one marked as the finale. `second` is episode 2's date.
const threeEpisodes = (second, options) => tmdbShow({last: [1, 3, "2027-03-14"],
  seasons: [{number: 1, days: ["2027-02-28", second, "2027-03-14"]}], ...options});

test("a missing date filled in late counts from then", () => {
  const {tracked, events} = follow(["2027-03-15T06:00:00Z", threeEpisodes(null)],
    ["2027-03-17T06:00:00Z", threeEpisodes("2027-03-07")]);
  assert.equal(tracked[0].readyFrom, at("2027-03-17T06:00:00Z"));
  assert.equal(due(find(events, "ready"), "2027-03-17"), "ready");
  const dayEight = follow(["2027-03-15T06:00:00Z", threeEpisodes(null)], ["2027-03-22T06:00:00Z", threeEpisodes("2027-03-07")]);
  assert.deepEqual(dayEight.events, []);
});

test("a finale moved to an earlier day counts from when that was learned, up to 7 days after it", () => {
  const season = last => tmdbShow({last: [1, 3, "2027-03-14"], seasons: [{number: 1, days: ["2027-02-28", "2027-03-07", last]}]});
  const learned = stamp => follow(["2027-03-13T06:00:00Z", season("2027-03-21")], [stamp, season("2027-03-14")]);
  const {tracked, events} = learned("2027-03-17T06:00:00Z");
  assert.equal(tracked[0].readyFrom, at("2027-03-17T06:00:00Z"));
  assert.equal(due(find(events, "ready"), "2027-03-17"), "ready");
  assert.deepEqual(learned("2027-03-22T06:00:00Z").events, []);
  // Learned in time, it is simply the usual morning.
  assert.equal(learned("2027-03-14T06:00:00Z").tracked[0].readyFrom, at("2027-03-15T10:00:00Z"));
});

test("a last day corrected after a late mark doesn't cut the 48 hours short, or send 'ready' again", () => {
  const season = (last, finale = true) => tmdbShow({last: [1, 2, last], seasons: [{number: 1, days: ["2027-03-07", last], finale}]});
  const steps = [["2027-03-14T12:00:00Z", season("2027-03-14", false)], ["2027-03-17T16:00:00Z", season("2027-03-14")]];
  for (const corrected of ["2027-03-13", "2027-03-15"]) {
    const {tracked, events} = follow(...steps, ["2027-03-18T04:00:00Z", season(corrected)]);
    assert.equal(tracked[0].readyFrom, at("2027-03-17T16:00:00Z"), corrected);
    const event = find(events, "ready");
    assert.equal(due(event, "2027-03-18"), "ready");
    assert.equal(due(event, "2027-03-19"), "ready", "the second morning is still inside the 48 hours");
  }
  // A later last day does move the time.
  const later = follow(["2027-03-15T12:00:00Z", season("2027-03-14")], ["2027-03-16T12:00:00Z", season("2027-03-15")]);
  assert.equal(later.tracked[0].readyFrom, at("2027-03-16T10:00:00Z"));
});

test("a phone never gets a second 'ready' for a season, whatever is corrected afterwards", () => {
  const season = (last, finale = true) => tmdbShow({last: [1, 2, last], seasons: [{number: 1, days: ["2027-03-07", last], finale}]});
  const steps = [["2027-03-13T12:00:00Z", season("2027-03-14")], ["2027-03-15T12:00:00Z", season("2027-03-14")]];
  const first = find(follow(...steps).events, "ready");
  assert.equal(due(first, "2027-03-15"), "ready");
  const sent = [alertID(7, first)];
  // The mark goes and comes back, then the last day moves.
  steps.push(["2027-03-15T18:00:00Z", season("2027-03-14", false)], ["2027-03-16T12:00:00Z", season("2027-03-14")]);
  const again = find(follow(...steps).events, "ready");
  assert.equal(again.readyFrom, at("2027-03-16T12:00:00Z"));
  steps.push(["2027-03-16T18:00:00Z", season("2027-03-18")]);
  const later = find(follow(...steps).events, "ready");
  assert.equal(later.readyFrom, at("2027-03-19T10:00:00Z"));
  for (const [event, day] of [[again, "2027-03-16"], [again, "2027-03-17"], [later, "2027-03-19"], [later, "2027-03-20"]]) {
    assert.equal(due(event, day), "ready", "a phone that never got it: " + day);
    assert.equal(due(event, day, {sent}), null, day);
  }
});

test("a season first seen after its end stays quiet at the next checks too", () => {
  const show = threeEpisodes("2027-03-07");
  const {tracked, events} = follow(["2027-03-18T06:00:00Z", show], ["2027-03-18T12:00:00Z", show], ["2027-03-19T12:00:00Z", show]);
  assert.equal(tracked[0].readyFrom, at("2027-03-15T10:00:00Z"));
  assert.deepEqual(events, []);
});

test("a moved date moves both events and is learned again; a removed one cancels them", () => {
  const season = (first, count = 2) => tmdbShow({next: [2, 1, first],
    seasons: [{number: 2, days: first ? weekly(first, count) : [null, null]}]});
  const kept = follow(["2027-03-01T00:00:00Z", season("2027-03-10")], ["2027-03-02T00:00:00Z", season("2027-03-10")]);
  assert.equal(find(kept.events, "starts").learnedAt, at("2027-03-01T00:00:00Z"));
  const moved = follow(["2027-03-01T00:00:00Z", season("2027-03-10")], ["2027-03-02T00:00:00Z", season("2027-04-07")]);
  assert.deepEqual(find(moved.events, "starts"),
    {kind: "starts", season: 2, day: "2027-04-07", allAtOnce: false, learnedAt: at("2027-03-02T00:00:00Z")});
  assert.equal(find(moved.events, "ready").readyFrom, at("2027-04-15T10:00:00Z"));
  const removed = follow(["2027-03-01T00:00:00Z", season("2027-03-10")], ["2027-03-02T00:00:00Z", season(null)]);
  assert.deepEqual(removed.events, []);
  const gone = follow(["2027-03-01T00:00:00Z", season("2027-03-10")], ["2027-03-02T00:00:00Z", tmdbShow()]);
  assert.deepEqual(gone.events, []);
});

test("a first season counts and specials never do", () => {
  const first = tmdbShow({next: [1, 1, "2027-03-10"], seasons: [{number: 1, days: weekly("2027-03-10", 2)}]});
  assert.equal(find(follow(["2027-03-05T00:00:00Z", first]).events, "starts").season, 1);
  const specials = tmdbShow({next: [0, 1, "2027-03-10"], seasons: [{number: 0, days: weekly("2027-03-10", 2)}]});
  assert.deepEqual(follow(["2027-03-05T00:00:00Z", specials]).events, []);
});

test("a season in two parts starts once and is ready only after its second part", () => {
  const days = [...sameDay("2027-03-10", 4), ...sameDay("2027-05-12", 4)];
  const show = tmdbShow({next: [4, 1, "2027-03-10"], seasons: [{number: 4, days}]});
  const {events} = follow(["2027-03-05T00:00:00Z", show]);
  assert.deepEqual(events.map(event => event.kind), ["ready", "starts"]);
  assert.equal(find(events, "ready").readyFrom, at("2027-05-13T10:00:00Z"));
  assert.equal(find(events, "starts").allAtOnce, false);
  // Between the parts, and on the day the second one arrives.
  const back = tmdbShow({last: [4, 4, "2027-03-10"], next: [4, 5, "2027-05-12"], seasons: [{number: 4, days}]});
  assert.equal(find(follow(["2027-05-11T12:00:00Z", back]).events, "starts"), undefined);
  // A first part listed on its own ends in a mid-season mark, not a finale.
  const half = tmdbShow({last: [4, 4, "2027-03-10"], seasons: [{number: 4, days: sameDay("2027-03-10", 4), type: "mid_season"}]});
  assert.equal(find(follow(["2027-03-11T12:00:00Z", half]).events, "ready"), undefined);
});

test("a finished season stays tracked when a special airs after it", () => {
  const seasons = [{number: 1, days: weekly("2027-01-03", 11), finale: false}];
  const before = tmdbShow({last: [1, 11, "2027-03-14"], seasons});
  const after = tmdbShow({last: [0, 1, "2027-03-15"], seasons: [{...seasons[0], finale: true}]});
  const {tracked} = follow(["2027-03-14T12:00:00Z", before], ["2027-03-16T12:00:00Z", after]);
  assert.equal(tracked[0].readyFrom, at("2027-03-16T12:00:00Z"));
});

test("a season is tracked for ten days after its end", () => {
  const {show} = tmdbShow({last: [1, 2, "2027-03-14"], seasons: [{number: 1, days: ["2027-01-01", "2027-03-14"]}]});
  assert.deepEqual(seasonsToTrack({show, now: at("2027-03-24T23:00:00Z")}), [1]);
  assert.deepEqual(seasonsToTrack({show, now: at("2027-03-25T00:00:00Z")}), []);
});

test("at most ten seasons are tracked, the earliest ones", () => {
  const seasons = Array.from({length: 12}, (_, i) => ({number: i + 1, days: [`2027-${String(i + 1).padStart(2, "0")}-20`]}));
  const {show} = tmdbShow({seasons});
  assert.deepEqual(seasonsToTrack({show, now: at("2027-01-01T00:00:00Z")}), [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
});

test("'ready' stays loadable until 1 PM on its last morning", () => {
  // Found at 22:00 UTC, so the span ends on another UTC day than the 48 hours do.
  const readyFrom = at("2027-03-15T22:00:00Z");
  const tracked = [{season: 1, startsOn: "2027-01-01", endsOn: "2027-03-14", oneDay: false, listComplete: true,
    finaleMarked: true, learnedAt: 0, readyFrom}];
  assert.equal(openEvents(tracked, readyFrom + 51 * HOUR - 1).length, 1);
  assert.deepEqual(openEvents(tracked, readyFrom + 51 * HOUR), []);
  const {days} = planChecks({status: "Ended", nextEpisodeDate: null, tracked, now: readyFrom});
  assert.deepEqual(days, ["2027-03-15", "2027-03-16", "2027-03-17", "2027-03-18"]);
});

test("seasons that ended long ago aren't tracked", () => {
  const {show} = tmdbShow({status: "Ended", last: [2, 3, "2020-02-20"], seasons: [
    {number: 1, days: weekly("2019-01-01", 3)}, {number: 2, days: weekly("2020-02-06", 3)}]});
  assert.deepEqual(seasonsToTrack({show, now: at("2027-03-05T00:00:00Z")}), []);
});

// ---- When to check ----

test("how often a show is checked, and which goes first", () => {
  const now = at("2027-03-10T12:00:00Z");
  const plan = options => {
    const {show, seasons} = tmdbShow(options);
    const tracked = trackSeasons({show, seasons, now, numbers: seasonsToTrack({show, now})});
    return planChecks({status: show.status, nextEpisodeDate: show.next_episode_to_air?.air_date ?? null, tracked, now});
  };
  const starting = plan({next: [2, 1, "2027-03-12"], seasons: [{number: 2, days: weekly("2027-03-12", 8)}]});
  assert.equal(starting.interval, CHECK_INTERVAL.near);
  assert.equal(starting.eventDay, "2027-03-12");
  assert.deepEqual(starting.days.slice(0, 4), ["2027-03-10", "2027-03-11", "2027-03-12", "2027-03-13"]);
  const ending = plan({next: [2, 8, "2027-03-11"], seasons: [{number: 2, days: weekly("2027-01-21", 8), finale: false}]});
  assert.equal(ending.interval, CHECK_INTERVAL.near);
  // Waiting for the mark, also when the show has ended.
  const waiting = plan({status: "Ended", last: [2, 8, "2027-03-04"],
    seasons: [{number: 2, days: weekly("2027-01-14", 8), finale: false}]});
  assert.equal(waiting.interval, CHECK_INTERVAL.near);
  assert.equal(waiting.eventDay, "2027-03-04");
  const gaveUp = plan({status: "Ended", last: [2, 8, "2027-03-02"],
    seasons: [{number: 2, days: weekly("2027-01-12", 8), finale: false}]});
  assert.equal(gaveUp.interval, CHECK_INTERVAL.quiet);
  // The same while a date is missing.
  const undated = plan({status: "Ended", last: [2, 3, "2027-03-07"],
    seasons: [{number: 2, days: ["2027-02-21", null, "2027-03-07"]}]});
  assert.equal(undated.interval, CHECK_INTERVAL.near);
  const dated = plan({next: [2, 1, "2027-06-01"], seasons: [{number: 2, days: weekly("2027-06-01", 8)}]});
  assert.equal(dated.interval, CHECK_INTERVAL.dated);
  assert.equal(dated.eventDay, "2027-06-01");
  assert.equal(plan({}).interval, CHECK_INTERVAL.dated);
  assert.deepEqual(plan({status: "Canceled"}), {interval: CHECK_INTERVAL.quiet, eventDay: NO_DAY, days: []});
  assert.equal(plan({status: "Ended", next: [2, 1, "2027-06-01"]}).interval, CHECK_INTERVAL.dated);
  // Checked as soon as the event is two days away, not up to a day later.
  const soon = plan({next: [2, 1, "2027-03-13"], seasons: [{number: 2, days: weekly("2027-03-13", 8)}]});
  assert.equal(soon.interval, 12 * HOUR);
});

test("a running season whose list stops before its next episode is checked daily until that is near", () => {
  const show = tmdbShow({last: [1, 2, "2027-03-08"], next: [1, 3, "2027-03-15"],
    seasons: [{number: 1, days: ["2027-03-01", "2027-03-08", null, null], finale: false}]});
  const plan = stamp => planChecks({status: show.show.status, nextEpisodeDate: "2027-03-15",
    tracked: follow([stamp, show]).tracked, now: at(stamp)});
  const between = plan("2027-03-10T12:00:00Z");
  assert.equal(between.interval, CHECK_INTERVAL.dated);
  assert.equal(between.eventDay, "2027-03-15");
  for (const stamp of ["2027-03-13T00:00:00Z", "2027-03-15T12:00:00Z", "2027-03-16T12:00:00Z"]) {
    assert.equal(plan(stamp).interval, CHECK_INTERVAL.near, stamp);
  }
});

test("the stored days cover every time zone's mornings", () => {
  const now = at("2027-03-01T00:00:00Z");
  const {show, seasons} = tmdbShow({next: [2, 1, "2027-03-11"], seasons: [{number: 2, days: sameDay("2027-03-11", 8)}]});
  const tracked = trackSeasons({show, seasons, now, numbers: [2]});
  const {days} = planChecks({status: show.status, nextEpisodeDate: null, tracked, now});
  for (const zone of ["Pacific/Kiritimati", "Asia/Tokyo", "Europe/London", NEW_YORK, "Pacific/Honolulu", "Etc/GMT+12"]) {
    for (const day of ["2027-03-10", "2027-03-11", "2027-03-12", "2027-03-13"]) {
      const morning = morningOf(day, zone);
      for (const event of openEvents(tracked, morning.tenAMs[0])) {
        if (!alertDue({showID: 7, event, savedAt: 0, recordedAt: 0, morning, sent: []})) continue;
        assert.ok(days.includes(new Date(morning.tenAMs[0]).toISOString().slice(0, 10)), zone + " " + day);
      }
    }
  }
});

test("a check counts for 24 hours", () => {
  const now = at("2027-03-10T12:00:00Z");
  assert.equal(recentlyChecked(now - DAY, now), true);
  assert.equal(recentlyChecked(now - DAY - 1, now), false);
  for (const value of [undefined, null, now + 1]) assert.equal(recentlyChecked(value, now), false);
});

// ---- One person ----

const starts = (day, learnedAt = "2027-01-01T00:00:00Z", season = 3) =>
  ({kind: "starts", season, day, allAtOnce: false, learnedAt: at(learnedAt)});
const ready = (readyFrom, season = 3) => ({kind: "ready", season, readyFrom: at(readyFrom)});
const due = (event, day, {zone = NEW_YORK, saved = "2027-01-01T00:00:00Z", recorded = "2027-01-01T00:00:00Z", sent = []} = {}) =>
  alertDue({showID: 7, event, savedAt: at(saved), recordedAt: at(recorded), morning: morningOf(day, zone), sent});

test("'starts' goes out the day before, and then not again on the day", () => {
  const event = starts("2027-03-10");
  assert.equal(due(event, "2027-03-08"), null);
  assert.equal(due(event, "2027-03-09"), "tomorrow");
  const sent = [alertID(7, event)];
  assert.equal(due(event, "2027-03-09", {sent}), null);
  assert.equal(due(event, "2027-03-10", {sent}), null);
  assert.equal(due(event, "2027-03-10"), "today", "the morning before was missed");
  assert.equal(due(event, "2027-03-11"), null);
});

test("a date that moves after its alert gets one more, the day before the new date", () => {
  const first = alertID(7, starts("2027-03-10"));
  const moved = starts("2027-04-07", "2027-03-12T00:00:00Z");
  assert.equal(due(moved, "2027-04-06", {sent: [first]}), "tomorrow");
  assert.equal(due(moved, "2027-04-07", {sent: [first]}), null, "never as 'today'");
  const second = alertID(7, moved);
  assert.equal(due(starts("2027-05-05", "2027-04-10T00:00:00Z"), "2027-05-04", {sent: [first, second]}), null);
  // Another season, or another show with a similar ID, has its own count.
  assert.equal(due(starts("2027-05-05", undefined, 4), "2027-05-04", {sent: [first, second]}), "tomorrow");
  assert.equal(due(starts("2027-05-05"), "2027-05-04", {sent: ["77-3-starts-2027-01-01", "7-33-starts-2027-01-01"]}), "tomorrow");
});

test("a phone recorded since yesterday's 10 AM hears 'today' only about something new", () => {
  const recorded = "2027-03-09T16:00:00Z";
  assert.equal(due(starts("2027-03-10"), "2027-03-10", {recorded}), null, "an earlier record had its chance");
  assert.equal(due(starts("2027-03-10", "2027-03-09T18:00:00Z"), "2027-03-10", {recorded}), "today", "learned late");
  assert.equal(due(starts("2027-03-10"), "2027-03-10", {recorded, saved: "2027-03-09T15:30:00Z"}), "today", "saved late");
  // 10 AM in New York that day is 15:00 UTC.
  assert.equal(due(starts("2027-03-10"), "2027-03-10", {recorded, saved: "2027-03-09T15:00:00Z"}), null);
});

test("'ready' goes out once, at a 10 AM in the 48 hours from readyFrom", () => {
  const event = ready("2027-03-15T10:00:00Z");
  assert.equal(due(event, "2027-03-14"), null);
  assert.equal(due(event, "2027-03-15"), "ready");
  assert.equal(due(event, "2027-03-16"), "ready", "the first morning was missed");
  assert.equal(due(event, "2027-03-17"), null);
  assert.equal(due(event, "2027-03-16", {sent: [alertID(7, event)]}), null);
  assert.equal(due(ready("2027-03-16T15:00:00Z"), "2027-03-16", {sent: [alertID(7, event)]}), null,
    "not again when its time changes");
});

test("a mark found at 11 AM is sent at 10 the next morning", () => {
  const event = ready("2027-03-15T15:00:00Z");
  assert.equal(due(event, "2027-03-15"), null);
  assert.equal(due(event, "2027-03-16"), "ready");
});

test("a new record or a newly saved show skips a 'ready' whose first morning has passed", () => {
  const event = ready("2027-03-12T10:00:00Z");
  // Signed out and in again at 11:10, after the alert at 10:00.
  assert.equal(due(event, "2027-03-13", {recorded: "2027-03-12T16:10:00Z"}), null);
  assert.equal(due(event, "2027-03-13", {saved: "2027-03-12T16:10:00Z"}), null);
  // Turned on at 7 AM that day.
  assert.equal(due(event, "2027-03-12", {recorded: "2027-03-12T12:00:00Z", saved: "2027-03-12T12:00:00Z"}), "ready");
});

// ---- Time zones ----

test("10 AM is right on both sides of the US clock changes, and where there are none", () => {
  const expected = [
    [NEW_YORK, "2027-03-13", "15:00"], [NEW_YORK, "2027-03-14", "14:00"],
    [NEW_YORK, "2027-11-06", "14:00"], [NEW_YORK, "2027-11-07", "15:00"],
    ["America/Anchorage", "2027-03-13", "19:00"], ["America/Anchorage", "2027-03-14", "18:00"],
    ["Pacific/Honolulu", "2027-03-14", "20:00"], ["Pacific/Honolulu", "2027-11-07", "20:00"],
    ["America/Phoenix", "2027-03-14", "17:00"], ["America/Phoenix", "2027-11-07", "17:00"],
    ["Asia/Tokyo", "2027-03-14", "01:00"], ["Etc/GMT+12", "2027-03-14", "22:00"],
    ["Asia/Kolkata", "2027-03-14", "04:30"],
  ];
  for (const [zone, day, time] of expected) {
    assert.equal(tenAM(day, zone), at(`${day}T${time}:00Z`), zone + " " + day);
    assert.equal(localDay(tenAM(day, zone), zone), day);
  }
  assert.equal(tenAM("2027-03-14", "Pacific/Kiritimati"), at("2027-03-13T20:00:00Z"));
  assert.equal(localDay(at("2027-03-14T03:30:00Z"), NEW_YORK), "2027-03-13");
  assert.throws(() => tenAM("2027-03-14", "Not/AZone"), RangeError);
});

test("a season that starts on the day the clocks change is announced once, the day before", () => {
  for (const day of ["2027-03-14", "2027-11-07"]) {
    const event = starts(day);
    const before = new Date(at(day) - DAY).toISOString().slice(0, 10);
    for (const zone of [NEW_YORK, "America/Phoenix", "Pacific/Honolulu", "Asia/Tokyo"]) {
      assert.equal(due(event, before, {zone}), "tomorrow", zone + " " + day);
      assert.equal(due(event, day, {zone, sent: [alertID(7, event)]}), null, zone + " " + day);
    }
  }
});

test("a season out on Thursday morning is ready that day in the US and the next one in Tokyo", () => {
  const event = ready("2027-03-11T10:00:00Z");
  for (const zone of [NEW_YORK, "America/Phoenix", "Pacific/Honolulu"]) assert.equal(due(event, "2027-03-11", {zone}), "ready", zone);
  assert.equal(due(event, "2027-03-11", {zone: "Asia/Tokyo"}), null);
  assert.equal(due(event, "2027-03-12", {zone: "Asia/Tokyo"}), "ready");
});

test("three mornings fit in the 48 hours when the clocks go forward, and the first one decides", () => {
  // In London, 10 AM is 10:00 UTC on the 27th and 09:00 UTC from the 28th.
  const event = ready("2027-03-27T10:00:00Z");
  const options = {zone: "Europe/London"};
  for (const day of ["2027-03-27", "2027-03-28", "2027-03-29"]) assert.equal(due(event, day, options), "ready", day);
  assert.equal(due(event, "2027-03-30", options), null);
  assert.equal(due(event, "2027-03-29", {...options, recorded: "2027-03-27T12:00:00Z"}), null);
});
