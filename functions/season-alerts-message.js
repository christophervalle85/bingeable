"use strict";

// Which alerts one phone gets this morning, and what they say. Pure; no I/O.

const {alertDue, alertID} = require("./season-alerts-events");

const MAX_ALERTS = 3;
// How many shows the app reads from one alert.
const MAX_LISTED = 50;

const byName = new Intl.Collator("en");

/**
 * The alerts due, at most one for each show: "ready" first, then by name.
 * `events` maps show IDs to `{name, events}`, `saved` maps the person's shows to
 * when they saved them, and the rest is as in alertDue.
 */
function dueAlerts({events, saved, recordedAt, morning, sent}) {
  const due = [];
  for (const [showID, savedAt] of saved) {
    const show = events.get(showID);
    const found = (show?.events ?? []).map(event =>
      ({showID, name: show.name, event, when: alertDue({showID, event, savedAt, recordedAt, morning, sent})}))
        .filter(({when}) => when !== null);
    // "Ready" events come first.
    const [first] = found;
    if (first) due.push({...first, id: alertID(showID, first.event)});
  }
  return due.sort((a, b) => (b.when === "ready") - (a.when === "ready") || byName.compare(a.name, b.name) || a.showID - b.showID);
}

function named({showID, name, event, when, id}) {
  const {season} = event;
  const data = {kind: when === "ready" ? "ready" : "starts", show: String(showID), season: String(season)};
  if (when === "ready") {
    return {id, title: `${name} is ready to binge!`, body: `Check out all the episodes from season ${season}.`, data, covers: [id]};
  }
  const body = when === "today" ? `Season ${season} starts today.` :
    event.allAtOnce ? `All of season ${season} arrives tomorrow.` : `Season ${season} starts tomorrow.`;
  return {id, title: name, body, data, covers: [id]};
}

/**
 * The alerts to send for what is due on `day`. Up to three shows get one each.
 * With more, the last alert stands for all the others. `already` is how many
 * went out earlier the same morning. `covers` lists the IDs an alert stands for.
 */
function composeAlerts(due, {day, already = 0}) {
  const room = Math.max(0, MAX_ALERTS - already);
  if (due.length <= room) return due.map(named);
  if (!room) return [];
  const others = due.slice(room - 1);
  return [...due.slice(0, room - 1).map(named), {id: "several-" + day, title: "Bingeable",
    body: "Several shows you follow have updates!",
    data: {kind: "several", shows: others.slice(0, MAX_LISTED).map(({showID}) => showID).join(",")},
    covers: others.map(({id}) => id)}];
}

module.exports = {dueAlerts, composeAlerts};
