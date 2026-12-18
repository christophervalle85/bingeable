// Unit tests run anywhere. The migration test needs the Firestore emulator:
// firebase emulators:exec --project demo-bingeable --only auth,firestore 'node --test scripts/migrate-usernames.test.cjs'
'use strict';

const assert = require('node:assert/strict');
const path = require('node:path');
const { execFile } = require('node:child_process');
const { createRequire } = require('node:module');
const { promisify } = require('node:util');
const { test } = require('node:test');

const {
  isValidNewUsername, parseArgs, compareByCreatedAt, formatFailure, RESERVED_USERNAMES,
} = require('./migrate-usernames.cjs');

const script = path.join(__dirname, 'migrate-usernames.cjs');
const run = promisify(execFile);

test('new usernames follow the same shape and reserved names as the rules', () => {
  for (const name of ['abc', 'abcdefghij0123456789', 'sam_99', 'my_admin', 'modern', 'model', 'team_a', 'teamster']) {
    assert.equal(isValidNewUsername(name), true, name);
  }
  const rejected = ['ab', 'a'.repeat(21), '1abc', '_abc', 'abc_', 'a__b', 'Sam', 'sâm', 'sam.99', '', 'mod', 'mods',
    'team', 'bingeable_fan', 123, null, undefined, ...RESERVED_USERNAMES];
  for (const name of rejected) assert.equal(isValidNewUsername(name), false, JSON.stringify(name));
});

test('a failure prints only its code unless --verbose is given', () => {
  const error = Object.assign(new Error('No document to update: projects/p/databases/(default)/documents/users/uid-1'),
    { code: 5 });
  const quiet = formatFailure(error, { verbose: false });
  assert.match(quiet, /code 5/);
  assert.doesNotMatch(quiet, /users\/uid-1/);
  assert.match(formatFailure(new Error('plain'), { verbose: false }), /code unknown/);
  assert.match(formatFailure(error, { verbose: true }), /users\/uid-1/);
});

test('arguments default to a dry run and keep production behind --allow-prod', () => {
  assert.deepEqual(parseArgs(['--project', 'demo-bingeable']),
    { project: 'demo-bingeable', apply: false, verbose: false, allowProd: false });
  assert.equal(parseArgs(['--project=bingeable-b8e5e', '--apply']).apply, true);
  assert.equal(parseArgs(['--project', 'bingeable-prod', '--allow-prod']).project, 'bingeable-prod');
  assert.throws(() => parseArgs([]), /--project/);
  assert.throws(() => parseArgs(['--apply']), /--project/);
  assert.throws(() => parseArgs(['--project']), /--project/);
  assert.throws(() => parseArgs(['--project', 'Not A Project']), /--project/);
  assert.throws(() => parseArgs(['--project', 'bingeable-prod']), /--allow-prod/);
  assert.throws(() => parseArgs(['--project', 'bingeable-prod', '--apply']), /--allow-prod/);
  assert.throws(() => parseArgs(['--project', 'demo-bingeable', '--force']), /Unknown argument/);
});

test('users are ordered by createdAt, then without one, then by uid', () => {
  const at = millis => ({ toMillis: () => millis });
  const users = [
    { uid: 'd', createdAt: null }, { uid: 'c', createdAt: at(2) }, { uid: 'b', createdAt: at(1) },
    { uid: 'a', createdAt: at(2) }, { uid: 'e', createdAt: null },
  ];
  assert.deepEqual(users.sort(compareByCreatedAt).map(user => user.uid), ['b', 'a', 'c', 'd', 'e']);
});

test('the script refuses production before connecting', async () => {
  const env = { ...process.env, FIRESTORE_EMULATOR_HOST: '127.0.0.1:1' };
  await assert.rejects(run(process.execPath, [script, '--project', 'bingeable-prod'], { env }),
    error => error.code === 2 && /--allow-prod/.test(error.stderr));
});

const emulator = process.env.FIRESTORE_EMULATOR_HOST;

test('the migration keeps the earliest claim and removes names it cannot keep', { skip: !emulator && 'needs the Firestore emulator' },
  async t => {
    // A separate project keeps the other suites' profiles out of this run.
    const project = 'demo-bingeable-usernames';
    const cleared = await fetch(`http://${emulator}/emulator/v1/projects/${project}/databases/(default)/documents`,
      { method: 'DELETE' });
    assert.equal(cleared.status, 200);

    const requireFromFunctions = createRequire(path.join(__dirname, '..', 'functions', 'package.json'));
    const { initializeApp } = requireFromFunctions('firebase-admin/app');
    const { getFirestore, Timestamp } = requireFromFunctions('firebase-admin/firestore');
    const db = getFirestore(initializeApp({ projectId: project }, 'migration-test'));
    t.after(() => db.terminate());

    const at = day => Timestamp.fromDate(new Date(Date.UTC(2026, 0, day)));
    const profile = (day, extra = {}) => ({ schemaVersion: 1, createdAt: at(day), updatedAt: at(day), ...extra });
    const seeded = {
      // Created later, but listed first by ID.
      'a-later': profile(5, { username: 'samuel', displayName: 'Later Sam' }),
      'z-earlier': profile(1, { username: 'samuel' }),
      'legacy-digit': profile(2, { username: '1sam' }),
      'legacy-reserved': profile(2, { username: 'admin' }),
      'legacy-double': profile(2, { username: 'a__b' }),
      'legacy-prefix': profile(2, { username: 'support_team' }),
      'no-username': profile(3, { displayName: 'Nameless' }),
      'claimed-before': profile(4, { username: 'gina' }),
    };
    await Promise.all(Object.entries(seeded).map(([uid, data]) => db.doc(`users/${uid}`).set(data)));
    await db.doc('usernames/gina').set({ uid: 'claimed-before', createdAt: at(4) });

    const migrate = (...flags) => run(process.execPath, [script, '--project', project, ...flags], { env: process.env });
    const snapshot = async () => {
      const [users, claims] = await Promise.all([db.collection('users').get(), db.collection('usernames').get()]);
      return {
        users: Object.fromEntries(users.docs.map(doc => [doc.id, doc.data()])),
        claims: Object.fromEntries(claims.docs.map(doc => [doc.id, doc.data()])),
      };
    };
    const summary = stdout => Object.fromEntries(stdout.split('\n')
      .map(line => line.match(/^\s+([a-z ,/]+):\s+(\d+)$/)).filter(Boolean).map(match => [match[1], Number(match[2])]));
    const expected = {
      'user documents': 8, 'with a username': 7, claimed: 1, 'already claimed': 1,
      'removed, invalid/reserved': 4, 'removed, taken earlier': 1,
    };

    const before = await snapshot();
    const dryRun = await migrate();
    assert.match(dryRun.stdout, /dry run, nothing written/);
    assert.deepEqual(summary(dryRun.stdout), expected);
    assert.deepEqual(await snapshot(), before, 'a dry run writes nothing');

    const applied = await migrate('--apply');
    assert.deepEqual(summary(applied.stdout), expected);
    for (const hidden of [...Object.keys(seeded), 'samuel', '1sam', 'gina']) {
      assert.doesNotMatch(applied.stdout, new RegExp(hidden), `summary hides ${hidden}`);
    }

    const after = await snapshot();
    assert.equal(after.claims.samuel.uid, 'z-earlier', 'the earliest account wins');
    assert.equal(after.claims.samuel.migrated, true);
    assert.ok(after.claims.samuel.createdAt instanceof Timestamp);
    assert.equal(after.users['z-earlier'].username, 'samuel');
    assert.equal(after.users['a-later'].username, undefined, 'the later account loses the name');
    assert.equal(after.users['a-later'].displayName, 'Later Sam', 'other fields stay');
    for (const uid of ['legacy-digit', 'legacy-reserved', 'legacy-double', 'legacy-prefix']) {
      assert.equal(after.users[uid].username, undefined, `${uid} loses an invalid or reserved name`);
    }
    assert.deepEqual(Object.keys(after.claims).sort(), ['gina', 'samuel']);
    assert.deepEqual(after.users['no-username'], before.users['no-username']);
    assert.deepEqual(after.users['claimed-before'], before.users['claimed-before']);
    assert.deepEqual(after.claims.gina, before.claims.gina);

    // A second run finds nothing left to do.
    const again = await migrate('--apply', '--verbose');
    assert.deepEqual(summary(again.stdout), {
      'user documents': 8, 'with a username': 2, claimed: 0, 'already claimed': 2,
      'removed, invalid/reserved': 0, 'removed, taken earlier': 0,
    });
    assert.match(again.stdout, /already claimed z-earlier "samuel"/, '--verbose lists each account');
    assert.deepEqual(await snapshot(), after);
  });
