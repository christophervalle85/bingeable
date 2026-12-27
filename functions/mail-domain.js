"use strict";

// The one way an address is written, and whether its domain can receive email,
// asked of DNS before a code is sent there. Only a clear no counts: whatever is
// slow or uncertain passes.

const {Resolver} = require("node:dns/promises");
const {isIP} = require("node:net");
const {domainToASCII} = require("node:url");
const {isAddress} = require("./reset-mail");

const LOOKUP_MS = 2_000;
const MAX_NAME = 253;
const MAX_LABEL = 63;
// Names that exist only inside a network, or never.
const PRIVATE = new Set(["local", "localhost", "invalid", "internal", "arpa"]);
const NO_SUCH_NAME = "ENOTFOUND";
const NO_SUCH_RECORD = "ENODATA";

const domainOf = email => email.slice(email.lastIndexOf("@") + 1);

/**
 * An address as it is looked up, counted, emailed and stored: in lower case, as
 * Firebase keeps it, with an international domain in its ASCII form. Null when
 * it isn't an address or its domain can't be written that way.
 */
function canonicalAddress(email) {
  // domainToASCII would decode a "%".
  if (!isAddress(email) || domainOf(email).includes("%")) return null;
  const domain = domainToASCII(domainOf(email));
  const address = email.slice(0, email.lastIndexOf("@") + 1).toLowerCase() + domain;
  return domain && isAddress(address) ? address : null;
}

function isPublicName(domain) {
  const labels = domain.split(".");
  return labels.length > 1 && !isIP(domain) && domain.length <= MAX_NAME &&
    labels.every(label => label.length > 0 && label.length <= MAX_LABEL) && !PRIVATE.has(labels.at(-1));
}

const newResolver = () => new Resolver({timeout: LOOKUP_MS, tries: 1});

/**
 * Returns `checkDomain(address)`, for an address from `canonicalAddress`. It
 * resolves to "ok", "missing" (no such domain), "no_mail" (it exists but takes
 * no email) or "unknown", which the caller lets through. It never rejects, never
 * connects to what it finds, and has `timeoutMs` in all.
 */
function createDomainCheck({createResolver = newResolver, timeoutMs = LOOKUP_MS} = {}) {
  /** The records `find` resolves to, or the reason there are none. */
  const records = find => find.then(found => (found.length ? {found} : {code: NO_SUCH_RECORD}), error => ({code: error?.code}));

  async function ask(resolver, domain) {
    const mail = await records(resolver.resolveMx(domain));
    // A single record that names no server means "no email here" (RFC 7505).
    if (mail.found) return mail.found.every(({exchange}) => exchange === "" || exchange === ".") ? "no_mail" : "ok";
    if (mail.code === NO_SUCH_NAME) return "missing";
    if (mail.code !== NO_SUCH_RECORD) return "unknown";
    // Without such records, email goes to the domain's own address.
    const hosts = await Promise.all([records(resolver.resolve4(domain)), records(resolver.resolve6(domain))]);
    if (hosts.some(({found}) => found)) return "ok";
    return hosts.every(({code}) => code === NO_SUCH_RECORD) ? "no_mail" : "unknown";
  }

  return async function checkDomain(address) {
    const domain = domainOf(address);
    if (!isPublicName(domain)) return "missing";
    const resolver = createResolver();
    let timer;
    const late = new Promise(resolve => { timer = setTimeout(resolve, timeoutMs, "unknown"); });
    try {
      return await Promise.race([ask(resolver, domain).catch(() => "unknown"), late]);
    } finally {
      clearTimeout(timer);
      resolver.cancel();
    }
  };
}

module.exports = {createDomainCheck, canonicalAddress, LOOKUP_MS};
