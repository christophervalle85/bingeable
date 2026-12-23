"use strict";

const job = require("../catalog-job");

// runCatalogJob requires a catalog size limit. Tests that aren't about the
// limit use the one development and production share.
const runCatalogJob = options => job.runCatalogJob({admissionThreshold: 950, ...options});

module.exports = {...job, runCatalogJob};
