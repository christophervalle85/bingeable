"use strict";

const {wideNetwork} = require("./client-peer");

const DAY = 24 * 60 * 60_000;
const MAX_RETRY_AFTER_SECONDS = 3600;

const seconds = ms => Math.max(1, Math.ceil(ms / 1000));
const limited = retryMs => ({outcome: "rate_limited", retryAfter: Math.min(MAX_RETRY_AFTER_SECONDS, seconds(retryMs))});

// Rolling windows as [length, events allowed]. The wide tier (an IPv6 /48)
// gets three times its /64's share.
const triple = windows => windows.map(([ms, max]) => [ms, max * 3]);

/** Milliseconds until `windows` allow `count` more events after `events` (sorted epoch ms); 0 when they already do. */
function waitFor(events, windows, now, count = 1) {
  return Math.max(0, ...windows.map(([ms, max]) => {
    const inside = events.filter(at => at > now - ms);
    if (inside.length + count <= max) return 0;
    return count > max ? Infinity : inside[inside.length + count - 1 - max] + ms - now;
  }));
}

/** The limits of a network for one kind of call: its own, and its /48's for IPv6. */
function networkLimits(action, network, windows) {
  const wide = wideNetwork(network);
  return [{scope: "network", key: action + " " + (network ?? "unknown"), windows},
    ...(wide ? [{scope: "network", key: action + " " + wide, windows: triple(windows)}] : [])];
}

/**
 * Rolling limits in Firestore, one document each in `collection`. `idFor(scope,
 * key)` names a limit's document. A document holds only the times of its events,
 * and can be cleaned up `purgeMs` after the last one, which must not be shorter
 * than its longest window. A limit can have a `purgeMs` of its own, and a
 * `count` when one call takes more than one of its events.
 */
function createRollingLimits(db, {collection, idFor, purgeMs = DAY}) {
  return {
    // Reads each limit's events. `record` adds this event to them; it writes, so
    // it comes after every read of the transaction. Limits shared by all callers
    // are read last, so that calls refused earlier don't contend for them.
    async read(tx, limits, at) {
      const refs = limits.map(({scope, key}) => db.collection(collection).doc(idFor(scope, key)));
      const states = (await tx.getAll(...refs)).map((snapshot, i) => {
        const {windows, count = 1} = limits[i];
        const events = (snapshot.data()?.at ?? []).toSorted((a, b) => a - b);
        return {ref: refs[i], windows, count, purgeMs: limits[i].purgeMs ?? purgeMs, events};
      });
      return {
        wait: Math.max(0, ...states.map(state => waitFor(state.events, state.windows, at, state.count))),
        record() {
          for (const {ref, windows, count, purgeMs, events} of states) {
            const oldest = at - Math.max(...windows.map(([ms]) => ms));
            tx.set(ref, {at: [...events.filter(time => time > oldest), ...Array(count).fill(at)], purgeAt: new Date(at + purgeMs)});
          }
        },
        /** Undoes one `record` made at `time`, where it is still counted. */
        takeBack(time) {
          for (const {ref, events} of states) {
            const i = events.indexOf(time);
            if (i >= 0) tx.set(ref, {at: events.toSpliced(i, 1)}, {merge: true});
          }
        },
      };
    },
  };
}

module.exports = {createRollingLimits, limited, networkLimits, seconds, waitFor};
