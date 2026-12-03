// Run with firebase emulators:exec --only auth,firestore --project demo-bingeable 'node --test firebase/library-rules.test.cjs'
const assert = require('node:assert/strict');
const { before, test } = require('node:test');

function emulatorOrigin(variable) {
  const address = process.env[variable];
  assert.ok(address, `Start the local emulators and set ${variable}`);
  const url = new URL(`http://${address}`);
  assert.ok(['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname) && url.port,
    `${variable} must point to a local emulator`);
  return url.origin;
}

const project = process.env.GCLOUD_PROJECT || 'demo-bingeable';
const documents = `${emulatorOrigin('FIRESTORE_EMULATOR_HOST')}/v1/projects/${project}/databases/(default)/documents`;
const auth = emulatorOrigin('FIREBASE_AUTH_EMULATOR_HOST');
const savedAt = { timestampValue: '2026-01-01T00:00:00Z' };
const version = { integerValue: '1' };
let owner;
let other;

async function account() {
  const response = await fetch(`${auth}/identitytoolkit.googleapis.com/v1/accounts:signUp?key=emulator`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ returnSecureToken: true }),
  });
  assert.equal(response.status, 200);
  return response.json();
}

before(async () => { [owner, other] = await Promise.all([account(), account()]); });

function entry(id) {
  return {
    showID: { integerValue: id }, name: { stringValue: 'Test show' },
    shelf: { stringValue: 'waiting' }, overview: { stringValue: '' },
    addedAt: savedAt, updatedAt: savedAt,
  };
}

async function request(user, method, path, body, expected) {
  const headers = { 'Content-Type': 'application/json' };
  if (user) headers.Authorization = `Bearer ${user.idToken}`;
  const response = await fetch(`${documents}/users/${owner.localId}${path}`, {
    method, headers, body: body === undefined ? undefined : JSON.stringify(body),
  });
  const data = await response.json();
  assert.equal(response.status, expected, `${method} ${path} returned ${JSON.stringify(data)}`);
  return data;
}

const write = (user, id, fields, status) => request(user, 'PATCH', `/library/${id}`, { fields }, status);
const list = (user, status) => request(user, 'POST', ':runQuery', {
  structuredQuery: { from: [{ collectionId: 'library' }] },
}, status);

test('owner can create, retrieve the shelf collection, move and remove a versioned save', async () => {
  const fields = { ...entry('401'), schemaVersion: version };
  await write(owner, '401', fields, 200);
  const found = await list(owner, 200);
  assert.ok(found.some(row => row.document?.name.endsWith('/library/401')));
  const moved = await write(owner, '401', { ...fields, shelf: { stringValue: 'watching' } }, 200);
  assert.equal(moved.fields.shelf.stringValue, 'watching');
  await request(owner, 'DELETE', '/library/401', undefined, 200);
  await request(owner, 'GET', '/library/401', undefined, 404);
});

test('legacy clients can save and update; a versioned client can upgrade the same document', async () => {
  const legacy = entry('402');
  await write(owner, '402', legacy, 200);
  const edited = { ...legacy, shelf: { stringValue: 'finished' } };
  await write(owner, '402', edited, 200);
  await write(owner, '402', { ...edited, schemaVersion: version }, 200);
  await write(owner, '402', edited, 403);
});

test('library writes preserve identity, date added and the supported schema', async () => {
  const fields = { ...entry('403'), schemaVersion: version };
  await write(owner, '403', fields, 200);
  await write(owner, '404', fields, 403);
  await write(owner, '403', { ...fields, schemaVersion: { integerValue: '2' } }, 403);
  const changedDate = { timestampValue: '2026-01-02T00:00:00Z' };
  await write(owner, '403', { ...fields, addedAt: changedDate, updatedAt: changedDate }, 403);
});

test('signed-out clients and other accounts cannot read or mutate private shelves', async () => {
  const fields = { ...entry('405'), schemaVersion: version };
  await write(owner, '405', fields, 200);
  for (const stranger of [null, other]) {
    await list(stranger, 403);
    await request(stranger, 'GET', '/library/405', undefined, 403);
    await write(stranger, '405', fields, 403);
    await request(stranger, 'DELETE', '/library/405', undefined, 403);
  }
});
