"use strict";

const {seriesEpisodeOffset} = require("./season-inventory");
const {lifecycleOf} = require("./catalog-readiness");

const HOUR = 3_600_000;
const DAY = 24 * HOUR;

// Date-only air dates become eligible for a completion claim the next UTC day.
function eligibilityTime(airDate) {
  if (typeof airDate !== "string" || !/^\d{4}-\d{2}-\d{2}$/.test(airDate)) return NaN;
  const start = Date.parse(airDate + "T00:00:00Z");
  return Number.isFinite(start) && new Date(start).toISOString().startsWith(airDate) ? start + DAY : NaN;
}

function isFinaleCandidate(show, episode) {
  if (!Number.isSafeInteger(episode?.season_number) || episode.season_number < 1 ||
      !Number.isSafeInteger(episode.episode_number) || episode.episode_number < 1) return false;
  if (episode.episode_type === "mid_season") return false;
  const season = show.seasons.find(s => s.season_number === episode.season_number);
  if (!season) return false;
  if (Number.isSafeInteger(season.episode_count) && season.episode_count > 0) {
    if (season.episode_count === episode.episode_number) return true;
    const offset = seriesEpisodeOffset(show, season);
    return offset !== null && episode.episode_number === offset + season.episode_count;
  }
  return episode.episode_type === "finale";
}

function nextCatalogCheck({show, readiness, now, unconfirmedChecks = 0, finaleCheck = null}) {
  const idle = {dueAt: null, unconfirmedChecks: 0, finaleCheck: null};
  if (readiness.fullSeries) return idle;
  const time = new Date(now).getTime();
  const next = show.next_episode_to_air;
  const last = show.last_episode_to_air;
  // A rescheduled or undated next episode supersedes the old date for that
  // season. With an unidentified next season we cannot safely choose the last.
  const previousEligible = !next || (Number.isSafeInteger(next.season_number) && next.season_number > 0 &&
    next.season_number !== last?.season_number);
  const candidates = [next, previousEligible ? last : null]
      .filter(episode => isFinaleCandidate(show, episode) && !readiness.fullSeasons.includes(episode.season_number))
      .map(episode => ({season: episode.season_number, episode: episode.episode_number,
        airDate: episode.air_date, eligible: eligibilityTime(episode.air_date)}))
      .filter(candidate => Number.isFinite(candidate.eligible));
  // A due finale wins over a future one. If its history went quiet or the retry
  // allowance was used, the next relevant change can wake the title again.
  const dates = [];
  for (const candidate of candidates) {
    const {season, episode, airDate, eligible} = candidate;
    const event = {season, episode, airDate};
    const sameEvent = finaleCheck?.season === season && finaleCheck.episode === episode && finaleCheck.airDate === airDate;
    const checks = sameEvent ? unconfirmedChecks : 0;
    if (eligible > time) dates.push({dueAt: new Date(eligible).toISOString(), unconfirmedChecks: 0, finaleCheck: event});
    else if (time - eligible < 3 * DAY && checks < 3) {
      dates.push({dueAt: new Date(time + 6 * HOUR * 2 ** checks).toISOString(),
        unconfirmedChecks: checks + 1, finaleCheck: event});
    }
  }
  if (dates.length) return dates.sort((a, b) => a.dueAt.localeCompare(b.dueAt))[0];
  if (finaleCheck && unconfirmedChecks >= 3) return {dueAt: null, unconfirmedChecks: 3, finaleCheck};
  return idle;
}

// ---- Per-show evidence (showEvidence) ----------------------------------------
//
// A show's own last refresh, not the change list, says how long its caption
// may be shown and when it is refreshed next. Everything here reads the stored
// show document, whose text and dates came from TMDB: any input gives one of
// the three tiers, and anything unreadable takes the shorter lease.

const REFRESH_TIERS = Object.freeze(["airing", "open", "closed"]);
// How often a show of each tier is refreshed, and how long a caption may be
// shown after the refresh that produced it. The lease leaves the job a day
// (airing) or two of slack before captions hide.
const REFRESH_INTERVAL = Object.freeze({airing: DAY, open: 7 * DAY, closed: 30 * DAY});
const CAPTION_LEASE = Object.freeze({airing: 2 * DAY, open: 9 * DAY, closed: 32 * DAY});
const MAX_CAPTION_LEASE = CAPTION_LEASE.closed;
// A next episode this close after the refresh, or a last one this close before it, is "airing".
const AIRING_SPAN = 7 * DAY;
// A change listing never brings a refresh closer than this to the last one.
const HINT_SPACING = DAY;
// A reused season copy must not turn older than this before the next refresh.
const SEASON_COPY_MAX_AGE = 14 * DAY;

// Milliseconds for a Firestore Timestamp, a Date, or an ISO date or time
// string; NaN for anything else.
function instant(value) {
  try {
    if (typeof value?.toDate === "function") value = value.toDate();
    if (value instanceof Date) return value.getTime();
    if (typeof value !== "string" || !/^\d{4}-\d\d-\d\d(?:T\d\d:\d\d:\d\d(?:\.\d{1,9})?Z)?$/.test(value)) return NaN;
    return Date.parse(value);
  } catch {
    // A value that cannot be read is no date.
    return NaN;
  }
}

const utcDay = time => Math.floor(time / DAY) * DAY;

// When the stored show was last refreshed, or NaN.
function lastRefresh(row) {
  return instant(row?.readinessV2?.sourceObservedAt);
}

// The tier of a stored show document as of its last refresh. Dates compare by
// UTC day. Without a readable refresh time the show is "airing", the shortest.
function refreshTier(row) {
  const refreshed = lastRefresh(row);
  if (!Number.isFinite(refreshed)) return "airing";
  const day = utcDay(refreshed);
  const next = instant(row?.nextEpisodeAirDate);
  const last = instant(row?.lastAirDate);
  if ((Number.isFinite(next) && utcDay(next) <= day + AIRING_SPAN) ||
      (Number.isFinite(last) && utcDay(last) >= day - AIRING_SPAN)) return "airing";
  // lifecycleOf also maps a non-string or unrecognized status to "unknown".
  const finished = ["ended", "canceled"].includes(lifecycleOf(row?.status));
  return finished && row?.nextEpisodeAirDate == null ? "closed" : "open";
}

// The time (milliseconds) the show's caption may be shown until, or NaN.
function freshUntil(row) {
  return lastRefresh(row) + CAPTION_LEASE[refreshTier(row)];
}

// When the stored show is next due by age alone (milliseconds): its last
// refresh plus its tier's interval, or `now` without a usable refresh time.
function evidenceDue(row, now) {
  const time = new Date(now).getTime();
  const refreshed = lastRefresh(row);
  return Number.isFinite(refreshed) && refreshed <= time ? refreshed + REFRESH_INTERVAL[refreshTier(row)] : time;
}

// Whether a season copy of this age would pass SEASON_COPY_MAX_AGE before the
// show's next refresh. A copy without a readable age is stale.
function seasonCopyStale(row, observedAt, now) {
  const age = new Date(now).getTime() - instant(observedAt);
  return !(age >= 0 && age + REFRESH_INTERVAL[refreshTier(row)] <= SEASON_COPY_MAX_AGE);
}

// nextCatalogCheck's finale schedule, but always with a time: the earlier of
// the finale schedule and the age refresh. `stored` is the show document this
// refresh writes. Works in milliseconds: a finale time outside [now, age
// refresh] (a far-future air date formats as a year that sorts before now)
// gives the age refresh instead.
function nextEvidenceCheck({stored, now, ...schedule}) {
  const next = nextCatalogCheck({...schedule, now});
  const time = new Date(now).getTime();
  const limit = evidenceDue(stored, now);
  const finale = typeof next.dueAt === "string" ? Date.parse(next.dueAt) : NaN;
  const due = Number.isFinite(finale) && finale >= time && finale <= limit ? finale : limit;
  return {...next, dueAt: new Date(due).toISOString()};
}

module.exports = {nextCatalogCheck, nextEvidenceCheck, refreshTier, freshUntil, evidenceDue, seasonCopyStale,
  REFRESH_TIERS, REFRESH_INTERVAL, CAPTION_LEASE, MAX_CAPTION_LEASE, AIRING_SPAN, HINT_SPACING, SEASON_COPY_MAX_AGE};
