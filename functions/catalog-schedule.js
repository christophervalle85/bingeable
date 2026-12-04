"use strict";

const {seriesEpisodeOffset} = require("./season-inventory");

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

module.exports = {nextCatalogCheck};
