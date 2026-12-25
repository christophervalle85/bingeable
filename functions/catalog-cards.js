"use strict";

// Cards for shows that TMDB listed: Search's matches and Show Detail's
// recommendations. TMDB supplies the localized title and art; our catalog
// supplies counts, genre names and captions. Both functions build their cards
// here, so a show has the same caption in both.

const {CONTROL, showPath, workPath} = require("./catalog-store");
const {makeCard, servingContext} = require("./discover-page");

/**
 * The catalog's stored rows for `ids`, in order and with undefined for a show
 * the catalog doesn't have. Each row carries the `servingContext` its caption
 * is checked against. Reads two documents per show, plus one.
 */
async function readCatalogShows(db, ids, {showEvidence}) {
  if (!ids.length) return [];
  const paths = [CONTROL, ...ids.map(showPath), ...ids.map(workPath)];
  const [control, ...documents] = await db.getAll(...paths.map(path => db.doc(path)));
  return ids.map((id, index) => {
    const row = documents[index].data();
    if (!row) return undefined;
    const work = documents[ids.length + index].data();
    // The fence, lease included, comes from the stored row alone.
    return {...row, servingContext: servingContext(row, work, control.data(), {showEvidence})};
  });
}

// Cached matches carry localized title metadata only. Re-project on a cache
// hit too, so previously stored evidence cannot substitute for today's record.
function matchCard(row) {
  if (!Number.isSafeInteger(row?.showID) || row.showID < 1) throw new Error("Invalid catalog match");
  const {showID, name, overview, posterPath, backdropPath, voteAverage, voteCount} = row;
  const card = makeCard(showID, {showID, name, overview, posterPath, backdropPath, voteAverage, voteCount});
  if (!card) throw new Error("Invalid catalog match");
  return card;
}

/** matchCard for one row of a TMDB show list. */
const tmdbMatch = row => matchCard({showID: row?.id, name: row?.name, overview: row?.overview,
  posterPath: row?.poster_path, backdropPath: row?.backdrop_path, voteAverage: row?.vote_average, voteCount: row?.vote_count});

const inCatalog = (match, row) => row?.showID === match.showID;

/** One card per match, in order. `rows` is readCatalogShows' answer for the same shows. */
function catalogCards(matches, rows, publishedAt) {
  if (!Array.isArray(rows) || rows.length !== matches.length) throw new Error("Catalog read incomplete");
  return matches.map((match, i) => {
    const known = inCatalog(match, rows[i]) ? rows[i] : null;
    // TMDB supplies the localized title and art. Only a matching catalog
    // row can contribute counts, genre names, lifecycle and readiness.
    return makeCard(match.showID, {...known, ...match, genres: known?.genres}, publishedAt, known?.servingContext);
  });
}

module.exports = {readCatalogShows, matchCard, tmdbMatch, inCatalog, catalogCards};
