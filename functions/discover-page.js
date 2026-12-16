"use strict";

const {RULE_VERSION, labelFor, lifecycleOf} = require("./catalog-readiness");
const {freshUntil, MAX_CAPTION_LEASE} = require("./catalog-schedule");

const DISCOVER_PATH = "catalogPages/discover-v1";
const CAPTION_REASONS = Object.freeze(["window", "pendingRefresh", "recheck", "cutoff", "expired", "notAdopted", "other"]);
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

function gapCutoff(control) {
  const gap = control?.lastChangeGap;
  const closed = gap && /^\d{4}-\d{2}-\d{2}$/.test(gap.through) ? Date.parse(gap.through) : NaN;
  return gap?.observedThrough ?? (Number.isFinite(closed) ? new Date(closed + 86400000).toISOString() : null);
}

// Why a title's private state blocks its caption, or null when nothing does.
// The first reason that applies wins; servingContext's `blocked` is exactly
// "this is not null". With `showEvidence` the show's own evidence decides:
// the change window, the gap cutoff and the feed heartbeat are not read.
function blockReason(row, work, control, options) {
  const adopted = row && Object.hasOwn(row, "readinessV2");
  if (options?.showEvidence) {
    if (!adopted) return "notAdopted";
    if (work?.forceSeasonRefresh || work?.dirtySeasons?.length) return "pendingRefresh";
    if (work?.stage?.recheckThrough) return "recheck";
    return work?.active?.proofVersion !== 2 ? "notAdopted" : null;
  }
  if (work?.window) return "window";
  if (work?.forceSeasonRefresh || work?.dirtySeasons?.length) return "pendingRefresh";
  if (work?.stage?.recheckThrough) return "recheck";
  if (control?.lastChangeGap && !isoDate(gapCutoff(control))) return "cutoff";
  // An adopted title whose active evidence predates proof version 2 is not
  // adopted yet; a legacy title is blocked only by a lost feed heartbeat.
  if (adopted ? work?.active?.proofVersion !== 2 : control?.feedCurrent === false) return adopted ? "notAdopted" : "expired";
  return null;
}

// `options.showEvidence` replaces the cutoff and the heartbeat with the show's
// own lease: `freshUntil` (milliseconds, or NaN) is worked out here from the
// stored row, never from a row merged with other data. It is private to the
// fence and never published.
function servingContext(row, work, control, options) {
  if (options?.showEvidence) {
    return {blocked: blockReason(row, work, control, options) !== null, invalidBefore: null, assuredThrough: null,
      freshUntil: freshUntil(row)};
  }
  const cutoff = gapCutoff(control);
  const blocked = blockReason(row, work, control) !== null;
  const header = isoDate(row?.readinessV2?.sourceObservedAt);
  const oldestProof = isoDate(row?.readinessV2?.verifiedAt);
  const direct = header && oldestProof ? (header < oldestProof ? header : oldestProof) : null;
  const heartbeat = control?.feedCurrent === true ? isoDate(control.feedHealthyThrough) : null;
  // A complete fresh read covers its own observation even before the first
  // shared heartbeat. A partial feed cannot renew an older generation.
  const assuredThrough = heartbeat && (!direct || heartbeat > direct) ? heartbeat : direct;
  return {blocked, invalidBefore: cutoff, assuredThrough};
}

// The published value, and why it is null when it is: cutoff (evidence older
// than the gap cutoff), expired (no current heartbeat or proof window, or with
// a `freshUntil` in the context, a lease that has run out), or other. The
// reason is for the run log only and never published.
function readinessResult(row, publishedAt, version, context) {
  const fail = reason => ({value: null, reason});
  const versionTwo = version === 2;
  const r = versionTwo ? row.readinessV2 : row.readiness;
  if (!r || (row.schemaVersion != null && row.schemaVersion !== 1) || r.ruleVersion !== version || r.invalidatedAt != null ||
      !["ended", "ongoing", "canceled", "upcoming", "unknown"].includes(r.lifecycle) ||
      (row.status && lifecycleOf(row.status) !== r.lifecycle) || typeof r.fullSeries !== "boolean") return fail("other");
  const sourceObservedAt = isoDate(r.sourceObservedAt);
  let verifiedAt = isoDate(r.verifiedAt);
  let fullSeasonCount = r.fullSeasonCount;
  let expiresAt = isoDate(r.expiresAt);
  const metadataAt = isoDate(row.sourceUpdatedAt);
  if (!sourceObservedAt || sourceObservedAt > publishedAt ||
      (r.verifiedAt !== null && (!verifiedAt || verifiedAt > (versionTwo ? publishedAt : sourceObservedAt))) ||
      (row.sourceUpdatedAt != null && (!metadataAt || metadataAt > sourceObservedAt))) return fail("other");

  const cutoff = isoDate(context?.invalidBefore);
  if (context?.invalidBefore != null &&
      (!cutoff || sourceObservedAt < cutoff || (verifiedAt && verifiedAt < cutoff))) return fail("cutoff");
  const seasons = r.fullSeasons;
  if (!Array.isArray(seasons) || seasons.length > 256 || seasons.length !== r.verifiedSeasonCount ||
      seasons.some((n, i) => !positive(n) || (i > 0 && n <= seasons[i - 1]) ||
          (count(row.seasonCount) && n > row.seasonCount))) return fail("other");
  let through = 0;
  while (seasons[through] === through + 1) through++;
  if (r.watchThroughSeason !== through || (r.fullSeasonCount !== null && r.fullSeasonCount !== seasons.length) ||
      (!verifiedAt && (seasons.length || r.fullSeasonCount !== null))) return fail("other");
  if (r.fullSeries) {
    if (r.lifecycle !== "ended" || !positive(row.seasonCount) || through !== row.seasonCount ||
        r.fullSeasonCount !== through || r.expiresAt !== null || row.nextEpisodeAirDate != null) return fail("other");
  } else if (!versionTwo) {
    const maxAge = (r.lifecycle === "ended" ? 7 : 1) * 86400000;
    if (!expiresAt || Date.parse(expiresAt) > Date.parse(verifiedAt ?? sourceObservedAt) + maxAge) return fail("other");
    if (expiresAt <= publishedAt) return fail("expired");
  }
  const label = labelFor(r.fullSeries, seasons, through);
  if (r.label !== label || (r.lifecycle === "upcoming" && seasons.length)) return fail("other");
  let seasonProofs;
  if (versionTwo) {
    const assured = isoDate(context?.assuredThrough);
    if (r.expiresAt !== null || !Array.isArray(r.seasonProofs) || r.seasonProofs.length !== seasons.length) {
      return fail("other");
    }
    if (context && Object.hasOwn(context, "freshUntil")) {
      // The show's own lease. Anything but a time after this publish, and no
      // later than the longest lease allows, shows no caption.
      const lease = context.freshUntil;
      const published = Date.parse(publishedAt);
      if (!Number.isFinite(lease) || lease <= published ||
          lease > Date.parse(sourceObservedAt) + MAX_CAPTION_LEASE) return fail("expired");
      expiresAt = new Date(Math.min(published + 48 * 3600000, lease)).toISOString();
    } else {
      if (!assured || assured > publishedAt) return fail("expired");
      expiresAt = new Date(Date.parse(assured) + 48 * 3600000).toISOString();
    }
    if (expiresAt <= publishedAt) return fail("expired");
    seasonProofs = [];
    for (const [i, proof] of r.seasonProofs.entries()) {
      const stamp = isoDate(proof?.observedAt);
      if (proof?.seasonNumber !== seasons[i] || !stamp || stamp > publishedAt) return fail("other");
      if (cutoff && stamp < cutoff) return fail("cutoff");
      seasonProofs.push({seasonNumber: seasons[i], observedAt: stamp});
    }
    const oldest = seasonProofs.length ? seasonProofs.reduce((stamp, p) => p.observedAt < stamp ? p.observedAt : stamp,
      seasonProofs[0].observedAt) : (r.fullSeasonCount !== null ? sourceObservedAt : null);
    if (verifiedAt !== oldest) return fail("other");
    if (fullSeasonCount !== null && (!positive(row.seasonCount) || seasons.length < row.seasonCount)) {
      // Never cache an exact total across a date on which an unverified
      // season might finish. Previously verified seasons remain usable.
      const exactUntil = isoDate(r.exactUntil);
      if (!exactUntil || exactUntil < expiresAt) {
        fullSeasonCount = null;
        if (!seasons.length) verifiedAt = null;
      }
    }
  }
  return {reason: null, value: {
    ruleVersion: version, lifecycle: r.lifecycle, sourceObservedAt, verifiedAt, expiresAt,
    ...(versionTwo ? {seasonProofs} : {}),
    fullSeasons: seasons, verifiedSeasonCount: seasons.length, fullSeasonCount,
    watchThroughSeason: through, fullSeries: r.fullSeries, label,
  }};
}

function publicReadiness(row, publishedAt, version, context) {
  return readinessResult(row, publishedAt, version, context).value;
}

// Why a visible card shows no caption, for the run log only; null when it
// shows one. A title without a second-version summary is notAdopted.
function captionReason(row, work, control, publishedAt, options) {
  if (!row || !Object.hasOwn(row, "readinessV2")) return "notAdopted";
  const blocked = blockReason(row, work, control, options);
  if (blocked) return blocked;
  return readinessResult(row, publishedAt, 2, servingContext(row, work, control, options)).reason;
}

function makeCard(id, row, publishedAt, context) {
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
  const adopted = Object.hasOwn(row, "readinessV2");
  if (adopted) card.readinessV2 = context?.blocked ? null : publicReadiness(row, publishedAt, 2, context);
  if (!context?.blocked && (!adopted || card.readinessV2)) {
    const readiness = publicReadiness(row, publishedAt, RULE_VERSION, context);
    if (readiness) card.readiness = readiness;
  }
  return card;
}

function buildDiscoverPage(ids, rows, publishedAt, contexts = []) {
  const time = isoDate(publishedAt);
  if (!time || ids.length > MAX_CARDS || rows.length !== ids.length) throw new Error("Invalid Discover page input");
  const cards = ids.map((id, i) => makeCard(id, rows[i], time, contexts[i])).filter(Boolean);
  if (ids.length && !cards.length) return null;
  const page = {schemaVersion: 1, publishedAt: time, cards};
  if (Buffer.byteLength(JSON.stringify(page)) > 256 * 1024) throw new Error("Discover page too large");
  return page;
}

module.exports = {DISCOVER_PATH, rankedIDs, buildDiscoverPage, makeCard, servingContext, artwork, publicReadiness,
  readinessResult, captionReason, CAPTION_REASONS};
