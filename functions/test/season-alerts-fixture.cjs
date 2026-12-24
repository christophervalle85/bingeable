"use strict";

// Made-up shows in TMDB's shape. A season is {number, days, finale, undated}:
// one episode per day in `days` (null for an episode without a date), the last
// one marked as the finale unless `finale` is false.

const HOUR = 3_600_000;
const DAY = 24 * HOUR;
const at = stamp => Date.parse(stamp);
const weekly = (first, count) => Array.from({length: count}, (_, i) =>
  new Date(Date.parse(first) + i * 7 * DAY).toISOString().slice(0, 10));
const sameDay = (day, count) => Array(count).fill(day);

function tmdbShow({id = 7, name = "Harbor Nine", status = "Returning Series", next = null, last = null, seasons = []} = {}) {
  const bodies = new Map();
  const rows = seasons.map(({number, days, finale = true, airDate = days[0] ?? null, type}) => {
    const episodes = days.map((day, i) => ({id: id * 100000 + number * 100 + i, show_id: id, season_number: number,
      episode_number: i + 1, air_date: day,
      episode_type: i + 1 === days.length ? type ?? (finale ? "finale" : "standard") : "standard"}));
    bodies.set(number, {id: id * 1000 + number, season_number: number, episodes});
    return {id: id * 1000 + number, season_number: number, episode_count: days.length, air_date: airDate};
  });
  const episode = value => value && {season_number: value[0], episode_number: value[1], air_date: value[2]};
  return {show: {id, name, status, seasons: rows, next_episode_to_air: episode(next), last_episode_to_air: episode(last)},
    seasons: bodies};
}

// The response to /tv/{id} with the seasons that were asked for.
function tmdbAnswer({show, seasons}, asked) {
  const body = {...show};
  for (const number of asked) if (seasons.has(number)) body["season/" + number] = seasons.get(number);
  return body;
}

module.exports = {HOUR, DAY, at, weekly, sameDay, tmdbShow, tmdbAnswer};
