"use strict";

// One size limit shared by every development path that adds a new show.
// Production passes a null threshold, which leaves admissions to the caller.
const validID = value => Number.isSafeInteger(value) && value > 0;
const validCount = value => Number.isSafeInteger(value) && value >= 0;

// Returns the IDs to create, in input order: valid, deduplicated, not already
// known, and at most `threshold - max(workCount, showCount)` of them.
function allowedAdmissions({ids, existing, workCount, showCount, threshold}) {
  if (threshold === null || threshold === undefined) return [];
  if (!validCount(threshold)) throw new Error("Invalid admission threshold");
  if (!validCount(workCount) || !validCount(showCount)) throw new Error("Invalid catalog counts");
  const room = threshold - Math.max(workCount, showCount);
  if (room <= 0 || !Array.isArray(ids)) return [];
  const known = new Set(existing ?? []);
  const allowed = [];
  for (const id of ids) {
    if (allowed.length === room) break;
    if (validID(id) && !known.has(id) && !allowed.includes(id)) allowed.push(id);
  }
  return allowed;
}

module.exports = {allowedAdmissions};
