"use strict";

const {RULE_VERSION, labelFor, lifecycleOf} = require("./catalog-readiness");

const DISCOVER_PATH = "catalogPages/discover-v1";
const MAX_CARDS = 24;
const count = value => Number.isSafeInteger(value) && value >= 0;
const positive = value => count(value) && value > 0;
const text = (value, limit) => typeof value === "string" ? Array.from(value.trim()).slice(0, limit).join("") : "";
const artwork = value => typeof value === "string" && /^\/[A-Za-z0-9_-]{1,160}\.(?:jpe?g|png|webp)$/.test(value);

function isoDate(value) {
  if (typeof value?.toDate === "function") value = value.toDate();
  if (value instanceof Date) return Number.isFinite(value.getTime()) ? value.toISOString() : null;
  if (typeof value !== "string" || !/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,9})?Z$/.test(value)) return null;
  const date = new Date(value);
  return Number.isFinite(date.getTime()) && date.toISOString().slice(0, 19) === value.slice(0, 19) ? date.toISOString() : null;
}

function rankedIDs(ids) {
  if (!Array.isArray(ids) || ids.some(id => !positive(id))) throw new Error("Invalid Discover ranking");
  return [...new Set(ids)].slice(0, MAX_CARDS);
}

function publicReadiness(row, publishedAt) {
  const r = row.readiness;
  if (!r || (row.schemaVersion != null && row.schemaVersion !== 1) || r.ruleVersion !== RULE_VERSION || r.invalidatedAt != null ||
      !["ended", "ongoing", "canceled", "upcoming", "unknown"].includes(r.lifecycle) ||
      (row.status && lifecycleOf(row.status) !== r.lifecycle) || typeof r.fullSeries !== "boolean") return null;
  const sourceObservedAt = isoDate(r.sourceObservedAt);
  const verifiedAt = isoDate(r.verifiedAt);
  const expiresAt = isoDate(r.expiresAt);
  const metadataAt = isoDate(row.sourceUpdatedAt);
  if (!sourceObservedAt || sourceObservedAt > publishedAt ||
      (r.verifiedAt !== null && (!verifiedAt || verifiedAt > sourceObservedAt)) ||
      (row.sourceUpdatedAt != null && (!metadataAt || metadataAt > sourceObservedAt))) return null;

  const seasons = r.fullSeasons;
  if (!Array.isArray(seasons) || seasons.length > 256 || seasons.length !== r.verifiedSeasonCount ||
      seasons.some((n, i) => !positive(n) || (i > 0 && n <= seasons[i - 1]) ||
          (count(row.seasonCount) && n > row.seasonCount))) return null;
  let through = 0;
  while (seasons[through] === through + 1) through++;
  if (r.watchThroughSeason !== through || (r.fullSeasonCount !== null && r.fullSeasonCount !== seasons.length) ||
      (!verifiedAt && (seasons.length || r.fullSeasonCount !== null))) return null;
  if (r.fullSeries) {
    if (r.lifecycle !== "ended" || !positive(row.seasonCount) || through !== row.seasonCount ||
        r.fullSeasonCount !== through || r.expiresAt !== null || row.nextEpisodeAirDate != null) return null;
  } else {
    const maxAge = (r.lifecycle === "ended" ? 7 : 1) * 86400000;
    if (!expiresAt || expiresAt <= publishedAt || Date.parse(expiresAt) > Date.parse(verifiedAt ?? sourceObservedAt) + maxAge) return null;
  }
  const label = labelFor(r.fullSeries, seasons, through);
  if (r.label !== label || (r.lifecycle === "upcoming" && seasons.length)) return null;
  return {
    ruleVersion: RULE_VERSION, lifecycle: r.lifecycle, sourceObservedAt, verifiedAt, expiresAt,
    fullSeasons: seasons, verifiedSeasonCount: seasons.length, fullSeasonCount: r.fullSeasonCount,
    watchThroughSeason: through, fullSeries: r.fullSeries, label,
  };
}

function makeCard(id, row, publishedAt) {
  if (!row || row.showID !== id) return null;
  const name = text(row.name, 200);
  if (!name) return null;
  const genres = [];
  for (const genre of Array.isArray(row.genres) ? row.genres : []) {
    const name = text(genre?.name, 80);
    if (positive(genre?.id) && name && !genres.some(g => g.id === genre.id)) genres.push({id: genre.id, name});
    if (genres.length === 16) break;
  }
  const card = {showID: id, name, overview: text(row.overview, 400), genres};
  for (const key of ["posterPath", "backdropPath"]) if (artwork(row[key])) card[key] = row[key];
  for (const key of ["seasonCount", "episodeCount", "voteCount"]) if (count(row[key])) card[key] = row[key];
  if (Number.isFinite(row.voteAverage) && row.voteAverage >= 0 && row.voteAverage <= 10) card.voteAverage = row.voteAverage;
  const lastAirDate = isoDate(row.lastAirDate);
  if (lastAirDate) card.lastAirDate = lastAirDate;
  const readiness = publicReadiness(row, publishedAt);
  if (readiness) card.readiness = readiness;
  return card;
}

function buildDiscoverPage(ids, rows, publishedAt) {
  const time = isoDate(publishedAt);
  if (!time || ids.length > MAX_CARDS || rows.length !== ids.length) throw new Error("Invalid Discover page input");
  const cards = ids.map((id, i) => makeCard(id, rows[i], time)).filter(Boolean);
  if (ids.length && !cards.length) return null;
  const page = {schemaVersion: 1, publishedAt: time, cards};
  if (Buffer.byteLength(JSON.stringify(page)) > 256 * 1024) throw new Error("Discover page too large");
  return page;
}

module.exports = {DISCOVER_PATH, rankedIDs, buildDiscoverPage, makeCard};
