"use strict";

// The emailed codes and the random secrets that go with them.

const {randomBytes, randomInt, timingSafeEqual} = require("node:crypto");

const SECRET = /^[\w-]{43}$/;
const CODE = /^\d{8}$/;

const newSecret = () => randomBytes(32).toString("base64url");
const newCode = () => String(randomInt(100_000_000)).padStart(8, "0");

function same(a, b) {
  const [left, right] = [Buffer.from(a), Buffer.from(b)];
  return left.length === right.length && timingSafeEqual(left, right);
}

module.exports = {newSecret, newCode, same, SECRET, CODE};
