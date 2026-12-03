"use strict";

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
  const next = show.next_episode_to_air;
  if (next?.season_number === episode.season_number && next.episode_number > episode.episode_number) return false;
  if (episode.episode_type === "mid_season") return false;
  const season = show.seasons.find(s => s.season_number === episode.season_number);
  return episode.episode_type === "finale" || season?.episode_count === episode.episode_number;
}

function nextCatalogCheck({show, readiness, now, unconfirmedChecks = 0}) {
  if (readiness.fullSeries) return {dueAt: null, unconfirmedChecks: 0};
  const time = new Date(now).getTime();
  const expiry = Date.parse(readiness.expiresAt);
  const upcoming = eligibilityTime(show.next_episode_to_air?.air_date);
  const approaching = Number.isFinite(upcoming) && upcoming > time;
  const awaitingEvidence = [show.next_episode_to_air, show.last_episode_to_air].some(episode => {
    if (!isFinaleCandidate(show, episode) || readiness.fullSeasons.includes(episode.season_number)) return false;
    const date = eligibilityTime(episode.air_date);
    return date <= time && time - date < 3 * DAY;
  });
  let due = Number.isFinite(expiry) && expiry > time ? expiry : time + 6 * HOUR;
  if (approaching) due = Math.min(due, upcoming);
  let checks = 0;
  if (awaitingEvidence) {
    checks = Math.min(unconfirmedChecks + 1, 3);
    due = Math.min(due, time + 6 * HOUR * 2 ** (checks - 1));
  }
  return {dueAt: new Date(due).toISOString(), unconfirmedChecks: checks};
}

module.exports = {nextCatalogCheck};
