const SCHEMA_VERSION = 1;

function mapShowDocument(showID, detail, now) {
  const genres = Array.isArray(detail.genres) ?
    detail.genres
        .filter((genre) => Number.isInteger(genre.id))
        .map((genre) => ({
          id: Number(genre.id),
          name: safeString(genre.name, ""),
        })) :
    [];

  const networks = Array.isArray(detail.networks) && detail.networks.length > 0 ?
    detail.networks
        .filter((network) => Number.isInteger(network.id))
        .map((network) => ({
          id: Number(network.id),
          name: safeString(network.name, ""),
          logoPath: network.logo_path || null,
        })) :
    null;

  const originCountry = Array.isArray(detail.origin_country) && detail.origin_country.length > 0 ?
    detail.origin_country
        .filter((code) => typeof code === "string" && code.length > 0) :
    null;

  return {
    schemaVersion: SCHEMA_VERSION,
    showID,
    name: safeString(detail.name, `Show ${showID}`),
    overview: safeString(detail.overview, ""),
    status: normalizeStatus(detail.status),
    genres,
    seasonCount: positiveInt(detail.number_of_seasons, 0),
    episodeCount: positiveInt(detail.number_of_episodes, 0),
    updatedAt: now,
    sourceUpdatedAt: now,
    posterPath: detail.poster_path || null,
    backdropPath: detail.backdrop_path || null,
    nextEpisodeAirDate: toTimestamp(detail.next_episode_to_air?.air_date),
    lastAirDate: toTimestamp(detail.last_air_date),
    voteAverage: Number.isFinite(detail.vote_average) ? Number(detail.vote_average) : null,
    voteCount: Number.isInteger(detail.vote_count) ? Number(detail.vote_count) : null,
    networks,
    originCountry,
  };
}

function mapSeasonDocument(season, now) {
  const seasonNumber = Number(season.season_number);
  return {
    schemaVersion: SCHEMA_VERSION,
    seasonNumber,
    name: safeString(season.name, `Season ${seasonNumber}`),
    episodeCount: positiveInt(season.episode_count, 0),
    airDate: toTimestamp(season.air_date),
    updatedAt: now,
  };
}

function normalizeStatus(value) {
  const normalized = safeString(value, "unknown").toLowerCase();

  if (normalized.includes("returning")) {
    return "returning";
  }
  if (normalized.includes("ended")) {
    return "ended";
  }
  if (normalized.includes("planned")) {
    return "planned";
  }
  if (normalized.includes("canceled")) {
    return "canceled";
  }
  if (normalized.includes("production")) {
    return "in_production";
  }

  return normalized.replace(/\s+/g, "_");
}

function toTimestamp(value) {
  if (typeof value !== "string" || value.trim().length === 0) {
    return null;
  }

  const date = new Date(`${value}T00:00:00Z`);
  if (Number.isNaN(date.getTime())) {
    return null;
  }

  return date;
}

function positiveInt(value, fallback) {
  const numeric = Number(value);
  if (!Number.isInteger(numeric) || numeric < 0) {
    return fallback;
  }
  return numeric;
}

function safeString(value, fallback) {
  if (typeof value !== "string") {
    return fallback;
  }

  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : fallback;
}

module.exports = {mapShowDocument, mapSeasonDocument};
