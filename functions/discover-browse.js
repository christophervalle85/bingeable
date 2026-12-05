"use strict";

const {createHash} = require("node:crypto");
const {makeCard, servingContext} = require("./discover-page");

const BROWSE_MANIFEST_PATH = "catalogPages/discover-v2";
const MAX_BROWSE_SHOWS = 1000;
const PAGE_SIZE = 24;
const MAX_ROWS = 64;
const MAX_PAGES = Math.ceil(MAX_BROWSE_SHOWS / PAGE_SIZE);
const MAX_DOCUMENT_BYTES = 256 * 1024;
const MAX_WRITES = 450;
const MAX_WRITE_BYTES = 5 * 1024 * 1024;
// The first cards of each row, about two or three swipes on a phone.
const ROW_FRONT_SIZE = 8;
const BROWSE_SHOW_FIELDS = ["schemaVersion", "showID", "name", "overview", "posterPath", "backdropPath",
  "genres", "seasonCount", "episodeCount", "lastAirDate", "voteCount", "voteAverage", "status",
  "sourceUpdatedAt", "nextEpisodeAirDate", "readiness", "readinessV2"];
const BROWSE_WORK_FIELDS = ["window", "forceSeasonRefresh", "dirtySeasons", "stage.recheckThrough", "active.proofVersion"];
const positive = n => Number.isSafeInteger(n) && n > 0;

class BrowseOverflow extends Error {
  constructor(limit) {
    super("Browse catalog exceeds " + limit);
    this.limit = limit;
  }
}

function documentBytes(document) {
  const bytes = Buffer.byteLength(JSON.stringify(document));
  if (bytes > MAX_DOCUMENT_BYTES) throw new BrowseOverflow("document_bytes");
  return bytes;
}

function pagePath(id, index) {
  return "catalogPages/browse-v2-" + id + "-" + index;
}

function compareCards(a, b) {
  return Number(Boolean(b.posterPath)) - Number(Boolean(a.posterPath)) ||
    (b.voteCount ?? 0) - (a.voteCount ?? 0) ||
    (b.voteAverage ?? 0) - (a.voteAverage ?? 0) ||
    a.name.localeCompare(b.name, "en") || a.showID - b.showID;
}

function featureCards(featuredPage, cards, publishedAt) {
  const featured = [];
  if (featuredPage?.schemaVersion !== 1 || !Array.isArray(featuredPage.cards)) return featured;
  for (const ranked of featuredPage.cards.slice(0, PAGE_SIZE)) {
    const id = ranked?.showID;
    if (!positive(id) || featured.some(card => card.showID === id)) continue;
    // A new ranking may include metadata before a title has a stored inventory.
    // Cached ranking claims cannot substitute for the current catalog/work pair.
    const card = cards.get(id) ?? makeCard(id, ranked, publishedAt, {blocked: true});
    if (!card) continue;
    if (!cards.has(id)) card.genres = card.genres.filter(genre => genre.id <= 999999);
    featured.push(card);
    if (featured.length === 2) break;
  }
  return featured;
}

// Give each row a front of shows no other row or Featured card leads with. Rows
// keep every member; claimed shows follow the front in popularity order. Small
// rows choose first because they have the fewest alternatives.
function varyRowFronts(rows, featuredIDs) {
  const claimed = new Set(featuredIDs);
  const order = rows.map((row, index) => ({row, index}))
    .sort((a, b) => a.row.members.length - b.row.members.length || a.index - b.index);
  for (const {row} of order) {
    const front = [];
    for (const card of row.members) {
      if (front.length === ROW_FRONT_SIZE) break;
      if (!claimed.has(card.showID)) front.push(card);
    }
    for (const card of front) claimed.add(card.showID);
    const inFront = new Set(front);
    row.members = [...front, ...row.members.filter(card => !inFront.has(card))];
  }
  return rows;
}

function buildBrowseCatalog({shows, works, control, featuredPage, publishedAt}) {
  if (!Array.isArray(shows) || !(works instanceof Map)) throw new Error("Invalid browse input");
  if (shows.length > MAX_BROWSE_SHOWS) throw new BrowseOverflow("shows");
  const time = new Date(publishedAt).toISOString();
  const cards = new Map();
  for (const show of shows) {
    const id = show?.showID;
    if (!positive(id)) continue;
    if (cards.has(id)) throw new Error("Duplicate browse title");
    const card = makeCard(id, show, time, servingContext(show, works.get(id), control));
    if (!card) continue;
    card.genres = card.genres.filter(genre => genre.id <= 999999);
    cards.set(id, card);
  }
  const ready = [];
  const genres = new Map();
  const other = [];
  for (const card of [...cards.values()].sort(compareCards)) {
    const readiness = Object.hasOwn(card, "readinessV2") ? card.readinessV2 : card.readiness;
    if (readiness?.watchThroughSeason >= 1) ready.push(card);
    if (!card.genres.length) other.push(card);
    for (const genre of card.genres) {
      if (!genres.has(genre.id)) genres.set(genre.id, {...genre, cards: []});
      genres.get(genre.id).cards.push(card);
    }
  }

  const rows = [];
  const pages = new Map();
  function addRow(id, title, members) {
    if (!members.length) return;
    if (rows.length === MAX_ROWS) throw new BrowseOverflow("rows");
    const digests = [];
    for (let start = 0; start < members.length; start += PAGE_SIZE) {
      const group = members.slice(start, start + PAGE_SIZE);
      const digest = createHash("sha256").update(JSON.stringify(group)).digest("hex");
      const page = {schemaVersion: 1, digest, publishedAt: time, cards: group};
      documentBytes(page);
      pages.set(pagePath(id, digests.length), page);
      digests.push(digest);
    }
    rows.push({id, title, count: members.length, pages: digests});
  }
  const priority = genre => genre.id === 35 ? 0 : genre.id === 18 ? 1 : 2;
  const ordered = [...genres.values()].sort((a, b) =>
    priority(a) - priority(b) || b.cards.length - a.cards.length || a.id - b.id);
  const featured = featureCards(featuredPage, cards, time);
  const planned = [{id: "ready", title: "Ready to binge", members: ready},
    ...ordered.map(genre => ({id: "genre-" + genre.id, title: genre.name, members: genre.cards})),
    {id: "other", title: "More to explore", members: other}].filter(row => row.members.length);
  for (const row of varyRowFronts(planned, featured.map(card => card.showID))) addRow(row.id, row.title, row.members);
  const manifest = {schemaVersion: 2, publishedAt: time, featured, rows};
  documentBytes(manifest);
  return {manifest, pages, titleCount: cards.size};
}

// The last manifest indexes the only paths this writer can retire. Reject any
// unexpected ID or page layout before constructing deletion paths.
function previousDigests(previous) {
  const digests = new Map();
  if (previous == null) return digests;
  if (previous.schemaVersion !== 2 || !Array.isArray(previous.rows) || previous.rows.length > MAX_ROWS) {
    throw new Error("Invalid previous browse catalog");
  }
  for (const row of previous.rows) {
    if (typeof row?.id !== "string" || !/^(ready|other|genre-[1-9]\d{0,5})$/.test(row.id) ||
        !Array.isArray(row.pages) || !row.pages.length || row.pages.length > MAX_PAGES) {
      throw new Error("Invalid previous browse row");
    }
    row.pages.forEach((digest, index) => {
      const path = pagePath(row.id, index);
      if (digests.has(path) || typeof digest !== "string" || !/^[a-f0-9]{64}$/.test(digest)) {
        throw new Error("Invalid previous browse page");
      }
      digests.set(path, digest);
    });
  }
  return digests;
}

// All writes, deletions and the new manifest must fit in a single transaction.
function planBrowseUpdate(previous, {manifest, pages}) {
  const old = previousDigests(previous);
  const previousPages = old.size;
  const changed = new Map();
  const manifestBytes = documentBytes(manifest);
  let bytes = manifestBytes;
  // A full rewrite of every page, for headroom checks that must not depend on
  // how many pages happened to change in this publish.
  let totalBytes = manifestBytes;
  for (const [path, page] of pages) {
    const pageBytes = documentBytes(page);
    totalBytes += pageBytes;
    if (old.get(path) !== page.digest) {
      changed.set(path, page);
      bytes += pageBytes;
    }
    old.delete(path);
  }
  const obsolete = [...old.keys()];
  if (changed.size + obsolete.length + 1 > MAX_WRITES) throw new BrowseOverflow("transaction_writes");
  if (bytes > MAX_WRITE_BYTES) throw new BrowseOverflow("transaction_bytes");
  return {changed, obsolete, bytes, totalBytes, previousPages};
}

module.exports = {BROWSE_MANIFEST_PATH, MAX_BROWSE_SHOWS, ROW_FRONT_SIZE, BROWSE_SHOW_FIELDS, BROWSE_WORK_FIELDS,
  BrowseOverflow, buildBrowseCatalog, planBrowseUpdate};
