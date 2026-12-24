"use strict";

// Cleans and shortens the show names used in alerts, and holds back changed ones.

const MAX_NAME_LENGTH = 60;
const NAME_HOLD = 24 * 3_600_000;
const graphemes = new Intl.Segmenter("en", {granularity: "grapheme"});

/**
 * A name fit for one line: no control or invisible formatting characters
 * (which include the ones that reverse text), single spaces, and at most
 * MAX_NAME_LENGTH characters. Null when nothing is left.
 */
function cleanName(value) {
  if (typeof value !== "string") return null;
  const text = value.toWellFormed().normalize("NFC")
      // A line break separates words.
      .replace(/[\s\p{Zl}\p{Zp}]+/gu, " ")
      // Joiners stay: emoji and some scripts need them.
      .replace(/(?![\u200c\u200d])[\p{Cc}\p{Cf}\p{Co}\p{Cn}]/gu, "")
      .replace(/ +/g, " ").trim();
  if (!/[\p{L}\p{N}\p{P}\p{S}]/u.test(text)) return null;
  if (text.length <= MAX_NAME_LENGTH) return text;
  let short = "";
  for (const {segment} of graphemes.segment(text)) {
    if (short.length + segment.length >= MAX_NAME_LENGTH) break;
    short += segment;
  }
  return short ? short.trimEnd() + "…" : null;
}

/**
 * The name to use after a check. The first one is taken as it is. A changed one
 * waits until it has stayed the same for a day; until then the old name is used.
 */
function nextName({name = null, pendingName = null, pendingNameAt = null}, value, now) {
  const fresh = cleanName(value);
  const settled = accepted => ({name: accepted, pendingName: null, pendingNameAt: null});
  if (fresh === null || fresh === name) return settled(name);
  if (name === null) return settled(fresh);
  if (fresh !== pendingName) return {name, pendingName: fresh, pendingNameAt: now};
  return now - pendingNameAt >= NAME_HOLD ? settled(fresh) : {name, pendingName, pendingNameAt};
}

module.exports = {cleanName, nextName, MAX_NAME_LENGTH, NAME_HOLD};
