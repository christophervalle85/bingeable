"use strict";

const DAY = 86_400_000;
const RULE_VERSION = 1;

function lifecycleOf(status) {
  switch (typeof status === "string" ? status.trim().toLowerCase().replaceAll("_", " ") : "") {
    case "returning":
    case "returning series":
    case "in production": return "ongoing";
    case "ended": return "ended";
    case "canceled":
    case "cancelled": return "canceled";
    case "pilot":
    case "planned": return "upcoming";
    default: return "unknown";
  }
}

function instant(value) {
  if (value instanceof Date) return value.getTime();
  if (typeof value === "number") return new Date(value).getTime();
  if (typeof value === "string") return Date.parse(value);
  return NaN;
}

// Date.parse normalizes impossible dates such as February 30. Require a round trip.
function airDay(value) {
  if (typeof value !== "string" || !/^\d{4}-\d{2}-\d{2}$/.test(value)) return null;
  const timestamp = Date.parse(value + "T00:00:00Z");
  return Number.isFinite(timestamp) && new Date(timestamp).toISOString().startsWith(value) ? value : null;
}

function positiveInteger(value) {
  return Number.isSafeInteger(value) && value > 0;
}

function seasonsByNumber(rows) {
  const seasons = new Map();
  if (!Array.isArray(rows)) return seasons;
  for (const row of rows) {
    const number = row?.season_number;
    if (positiveInteger(number)) seasons.set(number, seasons.has(number) ? null : row);
  }
  return seasons;
}

function assessSeason(season, detail, show, today) {
  const next = show.next_episode_to_air;
  if (!season || (next !== null && !positiveInteger(next?.season_number))) return "unknown";
  const number = season.season_number;
  if (next?.season_number === number) {
    const scheduled = airDay(next.air_date);
    return scheduled && scheduled >= today ? "pending" : "unknown";
  }
  const premiere = airDay(season.air_date);
  if (season.air_date != null && !premiere) return "unknown";
  if (premiere && premiere >= today) return "pending";

  const expected = season.episode_count;
  const episodes = detail?.episodes;
  if (!positiveInteger(expected) || !Array.isArray(episodes) || episodes.length !== expected) return "unknown";
  const numbers = new Set();
  let finale = false;
  let pending = false;
  for (const episode of episodes) {
    const n = episode?.episode_number;
    const day = airDay(episode?.air_date);
    if (!positiveInteger(n) || n > expected || numbers.has(n) || episode.season_number !== number ||
        (episode.show_id != null && episode.show_id !== show.id) || !day) return "unknown";
    numbers.add(n);
    if (day >= today) pending = true;
    if (episode.episode_type === "finale") {
      if (n !== expected) return "unknown";
      finale = true;
    }
  }
  if (pending) return "pending";
  return finale ? "complete" : "unknown";
}

function labelFor(fullSeries, fullSeasons, watchThroughSeason) {
  if (fullSeries) return "Full series";
  if (fullSeasons.length === 0) return null;
  if (watchThroughSeason > 1 && watchThroughSeason === fullSeasons.length) {
    return watchThroughSeason + " full seasons";
  }
  return "Season " + fullSeasons.at(-1) + " complete";
}

// Evaluate a coherent TMDB inventory. observedAt dates the source evidence, not the job run.
function evaluateInventory({show, seasons}, observedAt, now, parts) {
  const asOf = instant(now);
  if (!Number.isFinite(asOf)) throw new TypeError("A valid evaluation time is required");
  const observed = instant(observedAt);
  const lifecycle = lifecycleOf(show.status);
  const noNext = show.next_episode_to_air === null;
  const nextAir = airDay(show.next_episode_to_air?.air_date);
  let deadline = observed + (lifecycle === "ended" && noNext ? 7 : 1) * DAY;
  if (nextAir && Date.parse(nextAir) > observed) deadline = Math.min(deadline, Date.parse(nextAir));
  const versionTwo = parts !== undefined;
  const fresh = Number.isFinite(observed) && observed <= asOf && (versionTwo || asOf < deadline);
  const today = new Date(asOf).toISOString().slice(0, 10);

  const listed = seasonsByNumber(show.seasons);
  const details = seasonsByNumber(seasons);
  const declared = show.number_of_seasons;
  const fullSeasons = [];
  const seasonProofs = [];
  let pending = 0;
  let firstPendingDay = null;
  let expectedEpisodes = 0;
  for (const [number, season] of listed) {
    if (!fresh || lifecycle === "upcoming") continue;
    const observation = versionTwo ? instant(parts[number]?.observedAt) : observed;
    const observedDay = Number.isFinite(observation) && observation <= asOf ?
      new Date(observation).toISOString().slice(0, 10) : null;
    const detail = details.get(number);
    const state = assessSeason(season, detail, show, observedDay || today);
    if (state === "pending" && assessSeason(season, detail, show, today) === "pending") {
      pending++;
      if (versionTwo) {
        // A scheduled episode can establish that a season is still pending.
        // That negative evidence no longer supports an exact count after it airs.
        const days = [season.air_date, ...(detail?.episodes || []).map(e => e.air_date)];
        if (show.next_episode_to_air?.season_number === number) days.push(nextAir);
        for (const day of days) {
          if (airDay(day) && day >= today && (!firstPendingDay || day < firstPendingDay)) firstPendingDay = day;
        }
      }
    }
    if (state === "complete" && observedDay) {
      if (versionTwo) seasonProofs.push({seasonNumber: number, observedAt: new Date(observation).toISOString()});
      fullSeasons.push(number);
      expectedEpisodes += season.episode_count;
    }
  }
  fullSeasons.sort((a, b) => a - b);
  let watchThroughSeason = 0;
  while (fullSeasons[watchThroughSeason] === watchThroughSeason + 1) watchThroughSeason++;

  // A partial list establishes a lower bound; only a fully accounted-for inventory gives an exact total.
  const inventoryKnown = fresh && Array.isArray(show.seasons) && positiveInteger(declared) &&
    listed.size === declared && show.seasons.every(s => s?.season_number === 0 ||
      (positiveInteger(s?.season_number) && s.season_number <= declared && listed.get(s.season_number) === s));
  const allAccounted = inventoryKnown && fullSeasons.length + pending === declared;
  const entireRun = allAccounted && watchThroughSeason === declared;
  const totalAgrees = (!versionTwo && show.number_of_episodes == null) || expectedEpisodes === show.number_of_episodes;
  const fullSeries = entireRun && totalAgrees && noNext && lifecycle === "ended";
  const fullSeasonCount = allAccounted && (!entireRun || totalAgrees) ? fullSeasons.length : null;
  const sourceObservedAt = Number.isFinite(observed) ? new Date(observed).toISOString() : null;
  const summary = {
    ruleVersion: versionTwo ? 2 : RULE_VERSION,
    lifecycle,
    sourceObservedAt,
    verifiedAt: fullSeasons.length > 0 || fullSeasonCount !== null ? sourceObservedAt : null,
    expiresAt: versionTwo || fullSeries || !Number.isFinite(deadline) ? null : new Date(deadline).toISOString(),
    fullSeasons,
    verifiedSeasonCount: fullSeasons.length,
    fullSeasonCount,
    watchThroughSeason,
    fullSeries,
    label: labelFor(fullSeries, fullSeasons, watchThroughSeason),
  };
  if (versionTwo) {
    if (fullSeasonCount !== null && firstPendingDay) {
      summary.exactUntil = new Date(Date.parse(firstPendingDay) + DAY).toISOString();
    }
    summary.seasonProofs = seasonProofs.sort((a, b) => a.seasonNumber - b.seasonNumber);
    if (seasonProofs.length) summary.verifiedAt = seasonProofs.reduce((date, p) => p.observedAt < date ? p.observedAt : date,
      seasonProofs[0].observedAt);
  }
  return summary;
}

function evaluateReadiness(input, observedAt, now) {
  return evaluateInventory(input, observedAt, now);
}

function evaluateSeasonProofs(input, headerObservedAt, now, parts) {
  return evaluateInventory(input, headerObservedAt, now, parts);
}

module.exports = {evaluateReadiness, evaluateSeasonProofs, RULE_VERSION, lifecycleOf, labelFor};
