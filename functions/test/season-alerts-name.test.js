"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const {cleanName, nextName, MAX_NAME_LENGTH, NAME_HOLD} = require("../season-alerts-name");

test("a name is one line without control, invisible or direction characters", () => {
  assert.equal(cleanName("  Harbor\r\n\tNine\u2028 Part\u2029Two "), "Harbor Nine Part Two");
  assert.equal(cleanName("Har\u0000bor\u0007 \u202eeniN\u202c \u2066x\u2069\u200f\u061c\ufeff\u00ad"), "Harbor eniN x");
  assert.equal(cleanName("\ud800Tin Comet"), "\ufffdTin Comet");
  // Real names stay as they are.
  for (const name of ["Pokémon", "進撃の巨人", "M*A*S*H", "¿Quién mató a Sara?", "👩‍🚀 Crew", "می‌خواهم"]) {
    assert.equal(cleanName(name), name);
  }
});

test("a name with nothing to show is no name", () => {
  for (const value of ["", " \n ", "\u202e\u200b", "\u200d", null, undefined, 24, {}]) {
    assert.equal(cleanName(value), null, JSON.stringify(value));
  }
});

test("a long name is shortened without cutting a character in half", () => {
  const full = "a".repeat(MAX_NAME_LENGTH);
  assert.equal(cleanName(full), full);
  assert.equal(cleanName(full + "b"), "a".repeat(MAX_NAME_LENGTH - 1) + "…");
  const emoji = cleanName("👩‍🚀".repeat(40));
  assert.ok(emoji.length <= MAX_NAME_LENGTH);
  assert.match(emoji, /^(?:👩‍🚀)+…$/u);
  assert.equal(cleanName("e" + "\u0301".repeat(500)), null);
});

test("a changed name waits until it has stayed the same for 24 hours", () => {
  const start = 1_000_000;
  const first = nextName({}, "Harbor Nine", start);
  assert.deepEqual(first, {name: "Harbor Nine", pendingName: null, pendingNameAt: null});
  const waiting = nextName(first, "Harbour Nine", start + 1);
  assert.deepEqual(waiting, {name: "Harbor Nine", pendingName: "Harbour Nine", pendingNameAt: start + 1});
  assert.deepEqual(nextName(waiting, "Harbour Nine", start + NAME_HOLD), waiting);
  assert.equal(nextName(waiting, "Harbour Nine", start + 1 + NAME_HOLD).name, "Harbour Nine");
  // Another change starts the wait again, and changing back ends it.
  assert.deepEqual(nextName(waiting, "Harbor 9", start + 1 + NAME_HOLD),
    {name: "Harbor Nine", pendingName: "Harbor 9", pendingNameAt: start + 1 + NAME_HOLD});
  assert.deepEqual(nextName(waiting, "Harbor Nine", start + 2), first);
  // A name that can't be used never replaces one that can.
  assert.deepEqual(nextName(first, "\n", start + 2), first);
});
