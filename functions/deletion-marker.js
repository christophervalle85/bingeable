"use strict";

const HOUR_MS = 3_600_000;
// Longer than an ID token lasts (an hour), so an account's devices can't write
// again after its deletion.
const MARKER_MS = 2 * HOUR_MS;

const markerRef = (db, uid) => db.collection("deletions").doc(uid);

/** The marker that says the account's deletion has started. Each attempt writes it again. */
const newMarker = now => ({deletedAt: new Date(now), expiresAt: new Date(now + MARKER_MS)});

/**
 * Whether a marker's snapshot blocks the account. Only an `expiresAt` that has
 * been reached ends it; a marker without a usable one stays in force. The same
 * test is `isNotBeingDeleted` in firebase/firestore.rules.
 */
function isLiveMarker(snapshot, now) {
  if (!snapshot.exists) return false;
  const expiresAt = snapshot.data().expiresAt?.toMillis?.();
  return !(expiresAt <= now);
}

module.exports = {markerRef, newMarker, isLiveMarker, MARKER_MS};
