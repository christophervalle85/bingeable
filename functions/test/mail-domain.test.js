"use strict";

// Whether a domain takes email, with a pretend DNS.

const assert = require("node:assert/strict");
const test = require("node:test");
const {createDomainCheck, canonicalAddress, LOOKUP_MS} = require("../mail-domain");

const no = code => Promise.reject(Object.assign(new Error("queryMx example.test"), {code}));

/** `answers` holds what each kind of lookup resolves to; what isn't there fails the test. */
function dns(answers) {
  const seen = {asked: [], cancelled: 0};
  const ask = kind => domain => { seen.asked.push([kind, domain]); return answers[kind](); };
  const createResolver = () => ({resolveMx: ask("mx"), resolve4: ask("a"), resolve6: ask("aaaa"), cancel: () => { seen.cancelled++; }});
  return {seen, check: createDomainCheck({createResolver, timeoutMs: 50})};
}
const mx = (...hosts) => async () => hosts.map(exchange => ({exchange, priority: 10}));

test("only a clear no from DNS refuses a domain", async () => {
  const cases = [
    ["a mail server", {mx: mx("mail.example.test")}, "ok"],
    ["one of two servers named", {mx: mx("", "mail.example.test")}, "ok"],
    ["no such domain", {mx: () => no("ENOTFOUND")}, "missing"],
    ["a record that says it takes no mail", {mx: mx("")}, "no_mail"],
    ["the same, written as a dot", {mx: mx(".")}, "no_mail"],
    ["no mail server but an address", {mx: () => no("ENODATA"), a: async () => ["192.0.2.1"], aaaa: () => no("ENODATA")}, "ok"],
    ["no mail server but an IPv6 address", {mx: () => no("ENODATA"), a: () => no("ENODATA"), aaaa: async () => ["2001:db8::1"]}, "ok"],
    ["an empty list and no address", {mx: async () => [], a: () => no("ENODATA"), aaaa: () => no("ENODATA")}, "no_mail"],
    ["no mail server and an unclear address", {mx: () => no("ENODATA"), a: () => no("ENODATA"), aaaa: () => no("ESERVFAIL")}, "unknown"],
    ["a failing server", {mx: () => no("ESERVFAIL")}, "unknown"],
    ["no connection", {mx: () => no("ECONNREFUSED")}, "unknown"],
    ["a timeout", {mx: () => no("ETIMEOUT")}, "unknown"],
    ["a refusal", {mx: () => no("EREFUSED")}, "unknown"],
    ["an error without a code", {mx: () => Promise.reject(new Error("no"))}, "unknown"],
    ["a lookup that throws", {mx: () => { throw new Error("no"); }}, "unknown"],
  ];
  for (const [name, answers, expected] of cases) {
    const {seen, check} = dns(answers);
    assert.equal(await check("someone@example.test"), expected, name);
    assert.equal(seen.cancelled, 1, name);
  }
});

test("a slow lookup passes after its time, and is cancelled", async () => {
  const {seen, check} = dns({mx: () => new Promise(() => {})});
  const startedAt = performance.now();
  assert.equal(await check("someone@example.test"), "unknown");
  assert.ok(performance.now() - startedAt < 1000);
  assert.equal(seen.cancelled, 1);
  assert.equal(LOOKUP_MS, 2000);
});

test("names that can't be public domains are refused without a lookup", async () => {
  const {seen, check} = dns({});
  for (const domain of ["localhost", "printer.local", "app.localhost", "example.invalid", "db.internal", "1.0.0.127.in-addr.arpa",
    "example", "192.0.2.1", "a..test", "example.test.", "a".repeat(64) + ".test",
    Array(50).fill("abcde").join(".")]) {
    assert.equal(await check("someone@" + domain), "missing", domain);
  }
  assert.deepEqual(seen.asked, []);
});

test("an address is written one way: in lower case, with its domain in ASCII", async () => {
  for (const [typed, written] of [["Someone@M\u00fcller.example", "someone@xn--mller-kva.example"], ["v@fa\u00df.de", "v@xn--fa-hia.de"],
    ["V@xn--fa-hia.de", "v@xn--fa-hia.de"], ["A.B+c@Example.TEST", "a.b+c@example.test"], ["\u212a@example.test", "k@example.test"]]) {
    assert.equal(canonicalAddress(typed), written);
    assert.equal(canonicalAddress(written), written);
  }
  // One that would be read as another domain, or that can't be written, isn't an address.
  for (const typed of ["v@g%6dail.com", "v@example.te%73t", "v@xn--a.example", "v@300.11", "v@example.test/a.test", "v@example", "v", "", undefined]) {
    assert.equal(canonicalAddress(typed), null, String(typed));
  }
  const {seen, check} = dns({mx: mx("mail.example.test")});
  assert.equal(await check(canonicalAddress("someone@M\u00fcller.example")), "ok");
  assert.deepEqual(seen.asked, [["mx", "xn--mller-kva.example"]]);
});
