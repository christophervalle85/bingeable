"use strict";

// What happens to a followed show's seasons, and when a person hears about it.
// Two events: "starts" (a season's first episode has a date) and "ready" (every
// episode is out). Pure; no I/O. Dates are day-only strings, as TMDB gives them.

const {lifecycleOf, seasonDates, airDay, seasonsByNumber} = require("./catalog-readiness");

const HOUR = 3_600_000;
const DAY = 24 * HOUR;
const READY_HOUR = 10;
// "Ready" is sent at any 10 AM in this span.
const READY_WINDOW = 48 * HOUR;
// Nothing goes out after 1 PM local time, so an event stays loadable this long
// after its last 10 AM.
const SENDING_SPAN = 3 * HOUR;
// How long after its last episode a season can still turn out to be finished.
// TMDB may be late with the finale mark or with a date.
const LATE_DAYS = 7;
// Seasons that ended before this can't have an event any more: the days above
// plus the time "ready" may still be sent.
const TRACKED_DAYS = 10;
const MAX_TRACKED = 10;
const CHECKED_WITHIN = DAY;
const NEAR_DAYS = 2;
// A check can do without a season's episode list until this many days before it
// starts. Checks are a day apart, so one more than NEAR_DAYS.
const NEEDED_DAYS = 3;
const CHECK_INTERVAL = Object.freeze({near: 6 * HOUR, dated: DAY, quiet: 7 * DAY});
// Sorts after every real date.
const NO_DAY = "9999-12-31";

const startOf = day => Date.parse(day + "T00:00:00Z");
const dayOf = instant => new Date(instant).toISOString().slice(0, 10);
const addDays = (day, count) => dayOf(startOf(day) + count * DAY);
const daysBetween = (from, to) => (startOf(to) - startOf(from)) / DAY;

// ---- What a check found --------------------------------------------------------

/**
 * The regular seasons that can still have an event: the ones TMDB's last and
 * next episodes belong to, the ones that start later or started lately, and the
 * ones already tracked that ended lately.
 */
function seasonsToTrack({show, tracked = [], now}) {
  const listed = seasonsByNumber(show.seasons);
  const oldest = addDays(dayOf(now), -TRACKED_DAYS);
  const numbers = new Set();
  const add = (number, day) => {
    if (listed.get(number) && day !== null && day >= oldest) numbers.add(number);
  };
  const {next_episode_to_air: next, last_episode_to_air: last} = show;
  if (listed.get(next?.season_number)) numbers.add(next.season_number);
  add(last?.season_number, airDay(last?.air_date));
  for (const [number, header] of listed) add(number, airDay(header?.air_date));
  for (const {season, startsOn, endsOn} of tracked) add(season, endsOn ?? startsOn);
  return [...numbers].sort((a, b) => a - b).slice(0, MAX_TRACKED);
}

/** A listed season's first known day, or null. */
function knownDay(show, number) {
  const {next_episode_to_air: next, last_episode_to_air: last} = show;
  return [seasonsByNumber(show.seasons).get(number), ...[next, last].filter(episode => episode?.season_number === number)]
      .map(value => airDay(value?.air_date)).filter(day => day !== null).sort()[0] ?? null;
}

/** Whether a check needs this season's episode list: by any date we have or had, it starts soon or has started. */
function listNeeded({show, number, tracked = [], now}) {
  const before = tracked.find(row => row.season === number);
  const soon = addDays(dayOf(now), NEEDED_DAYS);
  return [knownDay(show, number), before?.startsOn, before?.endsOn].some(day => day != null && day <= soon);
}

// When "ready" may first be sent: 10:00 UTC on the day after the last episode,
// or on the release day when all episodes share it.
function readyFrom(dates, before, now) {
  if (!dates.listComplete || !dates.finaleMarked) return null;
  const {lastDay, oneDay} = dates;
  const planned = startOf(addDays(lastDay, oneDay ? 0 : 1)) + READY_HOUR * HOUR;
  // On time, or never seen unfinished: a show that someone just saved doesn't
  // announce a season that ended days ago.
  if (now <= planned || !before) return planned;
  // Once the time has passed it never moves back, or a corrected date would cut
  // the 48 hours short.
  if (before.readyFrom !== null && before.readyFrom <= now) return Math.max(before.readyFrom, planned);
  return daysBetween(lastDay, dayOf(now)) <= LATE_DAYS ? now : planned;
}

/**
 * The tracked seasons after a check, built from scratch each time, so a date
 * that moved or disappeared takes its event along. `seasons` maps a season's
 * number to TMDB's season object; `tracked` is what the previous check returned.
 * A season that came without its list keeps its previous row.
 */
function trackSeasons({show, seasons, numbers, tracked = [], now}) {
  const listed = seasonsByNumber(show.seasons);
  return numbers.flatMap(number => {
    const before = tracked.find(row => row.season === number);
    if (!seasons.get(number)) return before ? [before] : [];
    const dates = seasonDates(show, listed.get(number), seasons.get(number));
    if (!dates) return [];
    const {firstDay, lastDay, oneDay, listComplete, finaleMarked} = dates;
    return [{season: number, startsOn: firstDay,
      // When this date was first seen, for people who have to be told late.
      learnedAt: firstDay === null ? null : firstDay === before?.startsOn ? before.learnedAt : now,
      endsOn: lastDay, oneDay, listComplete, finaleMarked, readyFrom: readyFrom(dates, before, now)}];
  });
}

/** The events of tracked seasons that can still be sent, "ready" first. */
function openEvents(tracked, now) {
  const today = dayOf(now);
  const ready = tracked.filter(row => row.readyFrom !== null && now < row.readyFrom + READY_WINDOW + SENDING_SPAN)
      .map(({season, readyFrom: from}) => ({kind: "ready", season, readyFrom: from}));
  // The day itself ends last at UTC-12, during the next UTC day.
  const starts = tracked.filter(row => row.startsOn !== null && addDays(row.startsOn, 1) >= today)
      .map(({season, startsOn, learnedAt, oneDay, listComplete, finaleMarked}) => ({kind: "starts", season, day: startsOn,
        // Without the finale mark the list may still grow, so "all of it" isn't certain.
        allAtOnce: oneDay && listComplete && finaleMarked, learnedAt}));
  return [...ready, ...starts];
}

// The UTC days on which some time zone may get the event.
function eventDays(event) {
  const [from, to] = event.kind === "starts" ? [addDays(event.day, -2), addDays(event.day, 1)] :
    [dayOf(event.readyFrom), dayOf(event.readyFrom + READY_WINDOW + SENDING_SPAN)];
  return Array.from({length: daysBetween(from, to) + 1}, (_, i) => addDays(from, i));
}

// ---- When to check again -------------------------------------------------------

// Its last known episode is out, but the finale mark or a date is missing.
function waitingForEnd(row, today) {
  return !(row.listComplete && row.finaleMarked) && row.endsOn !== null && row.endsOn <= today &&
    daysBetween(row.endsOn, today) <= LATE_DAYS;
}

/**
 * How a show is scheduled: `interval` until its next check, `eventDay` (its
 * closest event, which decides who goes first) and `days` (when its events may
 * be sent, for the sender's query).
 */
function planChecks({status, nextEpisodeDate, tracked, now}) {
  const today = dayOf(now);
  const events = openEvents(tracked, now);
  const days = [...new Set(events.flatMap(eventDays))].sort();
  const waiting = tracked.filter(row => waitingForEnd(row, today)).map(row => row.endsOn);
  const closest = [...waiting,
    ...events.map(event => event.day ?? dayOf(event.readyFrom)),
    ...tracked.filter(row => row.endsOn >= today).map(row => row.endsOn)].sort()[0] ?? NO_DAY;
  const near = closest <= addDays(today, NEAR_DAYS);
  const dated = closest !== NO_DAY || nextEpisodeDate !== null;
  const finished = ["ended", "canceled"].includes(lifecycleOf(status));
  let interval = near ? CHECK_INTERVAL.near : finished && !dated ? CHECK_INTERVAL.quiet : CHECK_INTERVAL.dated;
  // Checked again as soon as the event is near, or its first alerts could find
  // a check older than a day.
  if (!near && closest !== NO_DAY) interval = Math.min(interval, startOf(addDays(closest, -NEAR_DAYS)) - now);
  return {interval, eventDay: closest, days};
}

/** Whether a show was checked recently enough for its events to be sent. */
function recentlyChecked(checkedAt, now) {
  return Number.isFinite(checkedAt) && checkedAt <= now && now - checkedAt <= CHECKED_WITHIN;
}

// ---- One person ----------------------------------------------------------------

/** An alert's fixed ID, and what a phone's record keeps to say it was sent. */
function alertID(showID, event) {
  return [showID, event.season, event.kind, ...(event.kind === "starts" ? [event.day] : [])].join("-");
}

/**
 * Whether one person gets this event this morning: "ready", "tomorrow",
 * "today", or null. Times are milliseconds.
 * - `savedAt`: when they saved the show; `recordedAt`: when their phone's
 *   record was made.
 * - `morning`: from morningOf (season-alerts-clock.js), the local day being
 *   handled and its 10 AM, followed by the 10 AMs of the days before.
 * - `sent`: the IDs of the alerts already sent to this phone.
 */
function alertDue({showID, event, savedAt, recordedAt, morning, sent}) {
  const {day, tenAMs} = morning;
  const already = new Set(sent);
  if (event.kind === "ready") {
    if (already.has(alertID(showID, event))) return null;
    if (tenAMs[0] < event.readyFrom || tenAMs[0] >= event.readyFrom + READY_WINDOW) return null;
    // An older record, or none, had its chance on the first morning.
    const first = tenAMs.findLast(at => at >= event.readyFrom);
    return recordedAt <= first && savedAt <= first ? "ready" : null;
  }
  const starts = [...already].filter(id => id.startsWith([showID, event.season, "starts", ""].join("-"))).length;
  if (event.day === addDays(day, 1)) {
    return starts < 2 && !already.has(alertID(showID, event)) ? "tomorrow" : null;
  }
  if (event.day !== day || starts > 0) return null;
  // Someone whose record is newer than yesterday's 10 AM may have been told then
  // by an earlier record, unless there was nothing to tell yet.
  const yesterday = tenAMs[1];
  return recordedAt <= yesterday || event.learnedAt > yesterday || savedAt > yesterday ? "today" : null;
}

module.exports = {seasonsToTrack, knownDay, listNeeded, trackSeasons, openEvents, planChecks, recentlyChecked, alertID, alertDue,
  dayOf, addDays, CHECK_INTERVAL, NO_DAY, READY_WINDOW, SENDING_SPAN};
