"use strict";

const positive = value => Number.isSafeInteger(value) && value > 0;

// TMDB also numbers some episodes across an entire series. The previous
// regular seasons must account for the offset exactly; specials never count.
function seriesEpisodeOffset(show, header) {
  if (!positive(show?.id) || !positive(header?.id) || !positive(header.episode_count) ||
      !positive(header.season_number) || header.season_number < 2 || !Array.isArray(show.seasons)) return null;
  const previous = new Set();
  const previousIDs = new Set();
  let matched = false;
  let total = 0;
  for (const row of show.seasons) {
    const number = row?.season_number;
    if (number === 0) continue;
    if (!positive(number)) return null;
    if (number === header.season_number) {
      if (matched || row.id !== header.id || row.episode_count !== header.episode_count) return null;
      matched = true;
    } else {
      if (row.id === header.id) return null;
      if (number > header.season_number) continue;
      if (previous.has(number) || !positive(row.episode_count) || !positive(row.id) || previousIDs.has(row.id)) return null;
      previous.add(number);
      previousIDs.add(row.id);
      total += row.episode_count;
    }
  }
  if (show.seasons.some(row => row.season_number > header.season_number && previousIDs.has(row.id))) return null;
  return matched && previous.size === header.season_number - 1 && Number.isSafeInteger(total + header.episode_count) ? total : null;
}

// The worker stores only these bounded rejection codes, never a source payload.
function inspectSeasonInventory(show, header, season) {
  if (!positive(header?.season_number) || season?.season_number !== header.season_number ||
      (season.show_id != null && season.show_id !== show.id) ||
      (season.id != null && header.id != null && season.id !== header.id)) return {reason: "season_identity"};
  const expected = header.episode_count;
  if (!positive(expected) || !Array.isArray(season.episodes) || season.episodes.length !== expected) {
    return {reason: "episode_count"};
  }
  const numbers = new Set();
  let lowest = Infinity;
  let highest = 0;
  for (const episode of season.episodes) {
    if (episode?.season_number !== header.season_number || (episode.show_id != null && episode.show_id !== show.id)) {
      return {reason: "episode_identity"};
    }
    const number = episode.episode_number;
    if (!positive(number)) return {reason: "episode_number"};
    if (numbers.has(number)) return {reason: "duplicate_episode_number"};
    numbers.add(number);
    lowest = Math.min(lowest, number);
    highest = Math.max(highest, number);
  }
  if (lowest === 1 && highest === expected) return {reason: null, numberOffset: 0, terminalNumber: highest};

  const offset = seriesEpisodeOffset(show, header);
  if (offset === null || lowest !== offset + 1 || highest !== offset + expected) return {reason: "episode_range"};
  if (season.id !== header.id) return {reason: "season_identity"};
  const episodeIDs = new Set();
  for (const episode of season.episodes) {
    if (episode.show_id !== show.id || !positive(episode.id) || episodeIDs.has(episode.id)) {
      return {reason: "episode_identity"};
    }
    episodeIDs.add(episode.id);
  }
  return {reason: null, numberOffset: offset, terminalNumber: highest};
}

module.exports = {inspectSeasonInventory, seriesEpisodeOffset};
