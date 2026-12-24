"use strict";

// 10 AM in a person's own time zone, with nothing but Intl.

const {addDays} = require("./season-alerts-events");

const ALERT_HOUR = 10;
// "Ready" can be sent for 48 hours, which holds at most three 10 AMs when the
// clocks go forward in between.
const MORNINGS = 3;
const formats = new Map();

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

/** The instant (ms) of 10 AM on `day` in `timeZone`. */
function tenAM(day, timeZone) {
  const wall = Date.parse(day + "T00:00:00Z") + ALERT_HOUR * 3_600_000;
  const offsetAt = instant => wallClock(instant, timeZone) - instant;
  // The first guess can land on the other side of a clock change; the second
  // reads the offset within an hour of 10 AM, long after the change at night.
  return wall - offsetAt(wall - offsetAt(wall));
}

/** What alertDue needs to know about a local day: the day, its 10 AM and the ones before it. */
function morningOf(day, timeZone) {
  return {day, tenAMs: Array.from({length: MORNINGS}, (_, i) => tenAM(addDays(day, -i), timeZone))};
}

module.exports = {localDay, tenAM, morningOf};
