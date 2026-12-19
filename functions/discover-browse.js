"use strict";

const {createHash} = require("node:crypto");
const {makeCard, servingContext, captionReason, CAPTION_REASONS} = require("./discover-page");
const {refreshTier, REFRESH_TIERS} = require("./catalog-schedule");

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
// The most IDs the visible list handed to the catalog job may hold (above
// MAX_ROWS fronts plus Featured).
const MAX_VISIBLE_IDS = 600;
const BROWSE_SHOW_FIELDS = ["schemaVersion", "showID", "name", "overview", "posterPath", "backdropPath",
  "genres", "seasonCount", "episodeCount", "lastAirDate", "voteCount", "voteAverage", "status",
  "sourceUpdatedAt", "nextEpisodeAirDate", "readiness", "readinessV2"];
// windowAt is read for the caption report only; it never affects a card.
const BROWSE_WORK_FIELDS = ["window", "forceSeasonRefresh", "dirtySeasons", "stage.recheckThrough", "active.proofVersion",
  "windowAt"];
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

const hours = ms => Math.round(ms / 360000) / 10;

// makeCard has checked proofs and expiry at publication and may have withdrawn
// an exact count. Apply the remaining DiscoverCatalogCard.readinessFact checks
// to the public summary, including its distinction between unknown and zero.
function hasVerification(card, summary) {
  if (!summary?.verifiedAt) return false;
  if (summary.verifiedSeasonCount > 0) return true;
  return summary.fullSeasonCount === 0 && (summary.ruleVersion === 1 || positive(card.seasonCount));
}

// Counts only, for the run log. Keep shown and its reason buckets comparable
// to earlier runs. Displayable counts eligible captions across both versions.
function captionReport(visibleIDs, cards, rowsByID, works, control, time, options) {
  const report = {visible: 0, shown: 0, displayable: 0, insufficientVerification: 0,
    ...Object.fromEntries(CAPTION_REASONS.map(reason => [reason, 0])),
    windowAgeMaxHours: null, windowAgeMedianHours: null, windowAgeUnknown: 0};
  const published = Date.parse(time);
  const ages = [];
  for (const id of visibleIDs) {
    const work = works.get(id);
    const reason = captionReason(rowsByID.get(id), work, control, time, options);
    const card = cards.get(id);
    const summary = card && (Object.hasOwn(card, "readinessV2") ? card.readinessV2 : card.readiness);
    const verified = hasVerification(card, summary);
    if (verified && ["ended", "ongoing", "canceled", "unknown"].includes(summary.lifecycle)) report.displayable++;
    report.visible++;
    if (reason === null) {
      report.shown++;
      if (!verified) report.insufficientVerification++;
      continue;
    }
    report[reason]++;
    if (reason !== "window") continue;
    const windowAt = typeof work?.windowAt === "string" ? Date.parse(work.windowAt) : NaN;
    if (Number.isFinite(windowAt) && windowAt <= published) ages.push(published - windowAt);
    else report.windowAgeUnknown++;
  }
  if (ages.length) {
    ages.sort((a, b) => a - b);
    const middle = Math.floor(ages.length / 2);
    report.windowAgeMaxHours = hours(ages.at(-1));
    report.windowAgeMedianHours = hours(ages.length % 2 ? ages[middle] : (ages[middle - 1] + ages[middle]) / 2);
  }
  return report;
}

// Counts only, for the run log with `showEvidence`: stored shows by refresh
// tier (the three fixed names), and how many have a lease that has run out.
function evidenceReport(rowsByID, works, control, time, options) {
  const tiers = Object.fromEntries(REFRESH_TIERS.map(tier => [tier, 0]));
  let expired = 0;
  for (const [id, row] of rowsByID) {
    if (!Object.hasOwn(row, "readinessV2")) continue;
    tiers[refreshTier(row)]++;
    if (captionReason(row, works.get(id), control, time, options) === "expired") expired++;
  }
  return {tiers, expired};
}

function buildBrowseCatalog({shows, works, control, featuredPage, publishedAt, showEvidence = false}) {
  if (!Array.isArray(shows) || !(works instanceof Map)) throw new Error("Invalid browse input");
  const options = {showEvidence};
  if (shows.length > MAX_BROWSE_SHOWS) throw new BrowseOverflow("shows");
  const time = new Date(publishedAt).toISOString();
  const cards = new Map();
  const rowsByID = new Map();
  for (const show of shows) {
    const id = show?.showID;
    if (!positive(id)) continue;
    if (cards.has(id)) throw new Error("Duplicate browse title");
    const card = makeCard(id, show, time, servingContext(show, works.get(id), control, options));
    if (!card) continue;
    card.genres = card.genres.filter(genre => genre.id <= 999999);
    cards.set(id, card);
    rowsByID.set(id, show);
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
  const visible = new Set(featured.map(card => card.showID));
  for (const row of varyRowFronts(planned, featured.map(card => card.showID))) {
    addRow(row.id, row.title, row.members);
    for (const card of row.members.slice(0, ROW_FRONT_SIZE)) visible.add(card.showID);
  }
  const manifest = {schemaVersion: 2, publishedAt: time, featured, rows};
  documentBytes(manifest);
  // Never part of the manifest or a page.
  const captions = captionReport(visible, cards, rowsByID, works, control, time, options);
  if (!showEvidence) return {manifest, pages, titleCount: cards.size, captions};
  // The IDs on screen, for the job's next selection; like the reports, never published.
  return {manifest, pages, titleCount: cards.size, captions, visibleIDs: [...visible].slice(0, MAX_VISIBLE_IDS),
    evidence: evidenceReport(rowsByID, works, control, time, options)};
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

module.exports = {BROWSE_MANIFEST_PATH, MAX_BROWSE_SHOWS, ROW_FRONT_SIZE, MAX_VISIBLE_IDS, BROWSE_SHOW_FIELDS,
  BROWSE_WORK_FIELDS, BrowseOverflow, buildBrowseCatalog, planBrowseUpdate};
