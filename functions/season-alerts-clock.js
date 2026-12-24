"use strict";

// 10 AM in a person's own time zone, with nothing but Intl.

const {addDays, SENDING_SPAN} = require("./season-alerts-events");

const ALERT_HOUR = 10;
// "Ready" can be sent for 48 hours, which holds at most three 10 AMs when the
// clocks go forward in between.
const MORNINGS = 3;
const formats = new Map();
// Intl lists places only, so UTC and its fixed offsets are added.
const KNOWN_ZONES = new Set([...Intl.supportedValuesOf("timeZone"), "UTC",
  ...Array.from({length: 27}, (_, i) => i - 14).filter(Boolean).map(hours => `Etc/GMT${hours > 0 ? "+" : ""}${hours}`)]);

/**
 * The one name used for a time zone here, or null for an unknown one. A zone
 * can have several names, in any case, and an iPhone may send any of them.
 */
function knownZone(name) {
  if (typeof name !== "string" || !/^[\w+/-]{1,64}$/.test(name)) return null;
  try {
    const {timeZone} = new Intl.DateTimeFormat("en-US", {timeZone: name}).resolvedOptions();
    return KNOWN_ZONES.has(timeZone) ? timeZone : null;
  } catch {
    return null;
  }
}

// Building a formatter is slow, so each one is kept. Pass known zone names only;
// each spelling gets its own entry.
function formatFor(timeZone) {
  let format = formats.get(timeZone);
  if (!format) {
    format = new Intl.DateTimeFormat("en-US", {timeZone, calendar: "iso8601", numberingSystem: "latn", hourCycle: "h23",
      year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", second: "2-digit"});
    formats.set(timeZone, format);
  }
  return format;
}

// The clock on the wall at `instant`, written as if it were UTC.
function wallClock(instant, timeZone) {
  const parts = Object.fromEntries(formatFor(timeZone).formatToParts(instant).map(({type, value}) => [type, value]));
  return Date.parse(`${parts.year}-${parts.month}-${parts.day}T${parts.hour}:${parts.minute}:${parts.second}Z`);
}

/** The local date at `instant`. Throws a RangeError for an unknown time zone. */
function localDay(instant, timeZone) {
  return new Date(wallClock(instant, timeZone)).toISOString().slice(0, 10);
}

function instantAt(day, hour, timeZone) {
  const wall = Date.parse(day + "T00:00:00Z") + hour * 3_600_000;
  const offsetAt = instant => wallClock(instant, timeZone) - instant;
  // The first guess can land on the other side of a clock change; the second
  // reads the offset within an hour of the right time. Clocks change at night,
  // long before 10 AM.
  return wall - offsetAt(wall - offsetAt(wall));
}

/** The instant (ms) of 10 AM on `day` in `timeZone`. */
const tenAM = (day, timeZone) => instantAt(day, ALERT_HOUR, timeZone);

/** When `day` ends in `timeZone`. Up to an hour off where the clocks change at midnight. */
const endOfDay = (day, timeZone) => instantAt(addDays(day, 1), 0, timeZone);

/** What alertDue needs to know about a local day: the day, its 10 AM and the ones before it. */
function morningOf(day, timeZone) {
  return {day, tenAMs: Array.from({length: MORNINGS}, (_, i) => tenAM(addDays(day, -i), timeZone))};
}

/**
 * When a phone's next 10 AM is. `from` is what was known about the phone, if
 * anything: its time zone, `nextAt`, and `lastDay`, the last local day handled.
 * Only a new phone or a new time zone changes anything, or opening the app at
 * 10:01 would skip that morning.
 */
function scheduleFor({from, timeZone, now}) {
  const lastDay = from?.lastDay ?? null;
  if (from?.timeZone === timeZone) return {lastDay, nextAt: from.nextAt};
  const today = localDay(now, timeZone);
  const morning = tenAM(today, timeZone);
  let nextAt = tenAM(addDays(today, 1), timeZone);
  if (lastDay !== null && lastDay >= today) nextAt = tenAM(addDays(lastDay, 1), timeZone);
  else if (now < morning) nextAt = morning;
  // Someone who moved past 10 AM without having had it.
  else if (from && now < morning + SENDING_SPAN) nextAt = now;
  return {lastDay, nextAt};
}

module.exports = {knownZone, localDay, tenAM, endOfDay, morningOf, scheduleFor};
