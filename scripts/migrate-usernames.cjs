#!/usr/bin/env node
// Gives each existing username a usernames/{name} document, or removes it from
// the profile when it can't be kept. See "Unique usernames" in firebase/README.md.
//
//   node scripts/migrate-usernames.cjs --project <id> [--apply] [--verbose] [--allow-prod]
'use strict';

const path = require('node:path');
const { createRequire } = require('node:module');

// firebase-admin is installed with the Cloud Functions dependencies.
const requireFromFunctions = createRequire(path.join(__dirname, '..', 'functions', 'package.json'));

const PRODUCTION_PROJECT = 'bingeable-prod';

// Keep in step with reservedUsernames() and isValidNewUsername() in firebase/firestore.rules.
const RESERVED_USERNAMES = new Set([
  'admin', 'bingeable', 'support', 'help', 'root', 'null', 'undefined',
  'me', 'you', 'settings', 'moderator', 'mod', 'mods', 'team', 'staff', 'official',
  'netflix', 'hulu', 'hbo', 'hbomax', 'primevideo', 'prime', 'amazon', 'appletv', 'disney',
  'disneyplus', 'peacock', 'paramount', 'paramountplus',
]);
const RESERVED_PREFIX = /^(bingeable|official|admin|support|staff)/;
const NEW_USERNAME = /^[a-z][a-z0-9_]{1,18}[a-z0-9]$/;

function isValidNewUsername(name) {
  return typeof name === 'string'
    && NEW_USERNAME.test(name)
    && !name.includes('__')
    && !RESERVED_USERNAMES.has(name)
    && !RESERVED_PREFIX.test(name);
}

const USAGE = 'Usage: node scripts/migrate-usernames.cjs --project <id> [--apply] [--verbose] [--allow-prod]';

function parseArgs(argv) {
  const options = { project: null, apply: false, verbose: false, allowProd: false };
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    if (arg === '--apply') options.apply = true;
    else if (arg === '--verbose') options.verbose = true;
    else if (arg === '--allow-prod') options.allowProd = true;
    else if (arg === '--project') {
      options.project = argv[index + 1] ?? null;
      index += 1;
    } else if (arg.startsWith('--project=')) options.project = arg.slice('--project='.length);
    else throw new Error(`Unknown argument: ${arg}\n${USAGE}`);
  }
  if (!options.project || !/^[a-z][a-z0-9-]{4,29}$/.test(options.project)) {
    throw new Error(`Give a Firebase project ID with --project.\n${USAGE}`);
  }
  if (options.project === PRODUCTION_PROJECT && !options.allowProd) {
    throw new Error(`${PRODUCTION_PROJECT} needs --allow-prod as well.`);
  }
  return options;
}

// Earliest createdAt first. Documents without a timestamp go last, then by ID.
function compareByCreatedAt(a, b) {
  const timeA = a.createdAt ? a.createdAt.toMillis() : Number.POSITIVE_INFINITY;
  const timeB = b.createdAt ? b.createdAt.toMillis() : Number.POSITIVE_INFINITY;
  if (timeA !== timeB) return timeA < timeB ? -1 : 1;
  return a.uid < b.uid ? -1 : a.uid > b.uid ? 1 : 0;
}

const ALREADY_EXISTS = 6;

async function migrateUsernames(db, { apply = false, log = () => {} } = {}) {
  const { FieldValue, Timestamp } = requireFromFunctions('firebase-admin/firestore');
  const snapshot = await db.collection('users').select('username', 'createdAt').get();
  const users = snapshot.docs.map(doc => {
    const createdAt = doc.get('createdAt');
    return {
      uid: doc.id,
      ref: doc.ref,
      hasUsername: doc.get('username') !== undefined,
      username: doc.get('username'),
      createdAt: createdAt instanceof Timestamp ? createdAt : null,
    };
  }).sort(compareByCreatedAt);

  const counts = { users: users.length, withUsername: 0, claimed: 0, alreadyClaimed: 0, removedInvalid: 0, removedTaken: 0 };
  // Names this run has claimed, so a dry run reports the same outcome as --apply.
  const claimedThisRun = new Set();

  const remove = async (user, reason) => {
    counts[reason] += 1;
    log(`${reason === 'removedInvalid' ? 'remove (invalid or reserved)' : 'remove (taken)'} ${user.uid} ${JSON.stringify(user.username)}`);
    if (apply) await user.ref.update({ username: FieldValue.delete() });
  };

  for (const user of users) {
    if (!user.hasUsername) continue;
    counts.withUsername += 1;
    if (!isValidNewUsername(user.username)) {
      await remove(user, 'removedInvalid');
      continue;
    }

    // null means the name is free. Any other value is the holder's uid, or ''
    // when the holder is unknown.
    const holderOf = claimSnapshot => (claimSnapshot.exists ? String(claimSnapshot.get('uid') ?? '') : null);
    const claimRef = db.collection('usernames').doc(user.username);
    let holder = holderOf(await claimRef.get());
    if (holder === null && claimedThisRun.has(user.username)) holder = '';
    if (holder === null) {
      if (apply) {
        try {
          await claimRef.create({ uid: user.uid, createdAt: FieldValue.serverTimestamp(), migrated: true });
        } catch (error) {
          if (error.code !== ALREADY_EXISTS) throw error;
          holder = holderOf(await claimRef.get()) ?? '';
        }
      }
      if (holder === null) {
        claimedThisRun.add(user.username);
        counts.claimed += 1;
        log(`claim ${user.uid} ${JSON.stringify(user.username)}`);
        continue;
      }
    }

    if (holder === user.uid) {
      counts.alreadyClaimed += 1;
      log(`already claimed ${user.uid} ${JSON.stringify(user.username)}`);
    } else {
      await remove(user, 'removedTaken');
    }
  }
  return counts;
}

function formatSummary(counts, { apply }) {
  const verb = apply ? '' : ' (dry run, nothing written)';
  return [
    `Username migration${verb}`,
    `  user documents:            ${counts.users}`,
    `  with a username:           ${counts.withUsername}`,
    `  claimed:                   ${counts.claimed}`,
    `  already claimed:           ${counts.alreadyClaimed}`,
    `  removed, invalid/reserved: ${counts.removedInvalid}`,
    `  removed, taken earlier:    ${counts.removedTaken}`,
  ].join('\n');
}

async function main(argv) {
  let options;
  try {
    options = parseArgs(argv);
  } catch (error) {
    console.error(error.message);
    return 2;
  }

  const { initializeApp } = requireFromFunctions('firebase-admin/app');
  const { getFirestore } = requireFromFunctions('firebase-admin/firestore');
  const emulator = process.env.FIRESTORE_EMULATOR_HOST;
  console.log(emulator
    ? `Project ${options.project} on the Firestore emulator at ${emulator}`
    : `Project ${options.project}`);

  const db = getFirestore(initializeApp({ projectId: options.project }));
  const log = options.verbose ? line => console.log(`  ${line}`) : () => {};
  const counts = await migrateUsernames(db, { apply: options.apply, log });
  console.log(formatSummary(counts, options));
  if (!options.apply) console.log('Run again with --apply to write these changes.');
  return 0;
}

// Errors can name a document path, so only the code is printed unless --verbose is given.
function formatFailure(error, { verbose }) {
  if (verbose) return `Username migration stopped: ${error && error.message}`;
  const code = error && error.code !== undefined ? error.code : 'unknown';
  return `Username migration stopped (code ${code}). Run with --verbose for details.`;
}

if (require.main === module) {
  const argv = process.argv.slice(2);
  main(argv).then(code => {
    process.exitCode = code;
  }, error => {
    console.error(formatFailure(error, { verbose: argv.includes('--verbose') }));
    process.exitCode = 1;
  });
}

module.exports = {
  isValidNewUsername, parseArgs, compareByCreatedAt, migrateUsernames, formatSummary, formatFailure,
  RESERVED_USERNAMES, RESERVED_PREFIX,
};
