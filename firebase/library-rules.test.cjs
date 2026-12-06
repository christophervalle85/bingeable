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
  // The older client merges the whole legacy payload and omits schemaVersion.
  const legacyEdit = { ...edited, shelf: { stringValue: 'watching' }, posterPath: { nullValue: null } };
  const mask = new URLSearchParams(Object.keys(legacyEdit).map(key => ['updateMask.fieldPaths', key]));
  const moved = await request(owner, 'PATCH', '/library/402?' + mask, { fields: legacyEdit }, 200);
  assert.deepEqual(moved.fields.schemaVersion, version);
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

test('a move on a restored save preserves its exact Firestore timestamp', async () => {
  const addedAt = { timestampValue: '2026-01-01T00:00:00.123457Z' };
  const fields = { ...entry('406'), schemaVersion: version, addedAt, updatedAt: addedAt };
  await write(owner, '406', fields, 200);
  const edits = { shelf: { stringValue: 'watching' }, updatedAt: { timestampValue: '2026-01-02T00:00:00Z' } };
  const result = await request(owner, 'PATCH', '/library/406?updateMask.fieldPaths=shelf&updateMask.fieldPaths=updatedAt',
    { fields: edits }, 200);
  assert.deepEqual(result.fields.addedAt, addedAt);
  // Older clients can re-encode the restored Date with different nanoseconds.
  const rounded = { timestampValue: '2026-01-01T00:00:00.123456954Z' };
  await write(owner, '406', { ...fields, ...edits, addedAt: rounded }, 403);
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

test('guests and accounts can get the published catalog and cannot modify it', async () => {
  const page = '/catalogPages/discover-v1';
  const response = await fetch(documents + page, { headers: { Authorization: 'Bearer owner' } });
  if (response.status === 404) {
    const seed = await fetch(documents + page, {
      method: 'PATCH', headers: { Authorization: 'Bearer owner', 'Content-Type': 'application/json' },
      body: JSON.stringify({fields: {schemaVersion: version, cards: {arrayValue: {values: []}},
        publishedAt: {stringValue: '2026-12-01T00:00:00.000Z'}}}),
    });
    assert.equal(seed.status, 200);
  } else assert.equal(response.status, 200);
  const browse = ['discover-v2', 'browse-v2-ready-0', 'browse-v2-genre-35-1',
    'browse-v2-genre-10765-41', 'browse-v2-other-0'].map(id => '/catalogPages/' + id);
  for (const path of browse) {
    const seed = await fetch(documents + path, {
      method: 'PATCH', headers: {Authorization: 'Bearer owner', 'Content-Type': 'application/json'},
      body: JSON.stringify({fields: {schemaVersion: version}}),
    });
    assert.equal(seed.status, 200);
  }
  for (const viewer of [null, owner]) {
    const headers = {'Content-Type': 'application/json'};
    if (viewer) headers.Authorization = 'Bearer ' + viewer.idToken;
    const read = await fetch(documents + page, {headers});
    assert.equal(read.status, 200);
    assert.equal((await read.json()).fields.schemaVersion.integerValue, '1');
    for (const path of browse) {
      assert.equal((await fetch(documents + path, {headers})).status, 200, path);
    }
    for (const privatePath of ['/catalogPages/other', '/catalogPages/discover-v1/private/record',
      '/catalogPages/discover-v2/private/record', '/catalogPages/browse-v2-genre-35-1/private/record',
      '/catalogPages/browse-v2-genre-35-42', '/catalogPages/browse-v2-ready-01',
      '/catalogPages/browse-v2-genre-0-0', '/catalogPages/browse-v2-genre-1000000-0',
      '/catalogPages/browse-v2-private-0', '/catalogPages/browse-v2-ready-0-backup',
      '/catalogSearchCache/query', '/catalogReadinessWork/1396',
      '/shows/1396', '/catalogReadinessWork/1396/evidence/a-show', '/catalogJobs/sixHour']) {
      const denied = await fetch(documents + privatePath, {headers});
      assert.equal(denied.status, 403, privatePath);
    }
    const list = await fetch(documents + ':runQuery', {headers, method: 'POST',
      body: JSON.stringify({structuredQuery: {from: [{collectionId: 'catalogPages'}]}})});
    assert.equal(list.status, 403);
    for (const path of [page, ...browse, '/catalogPages/other']) {
      const put = await fetch(documents + path, {headers, method: 'PATCH', body: JSON.stringify({fields: {schemaVersion: version}})});
      assert.equal(put.status, 403);
      const remove = await fetch(documents + path, {headers, method: 'DELETE'});
      assert.equal(remove.status, 403);
    }
  }
});

test('Show Detail cache, budget and change index documents are server-only for guests and accounts', async () => {
  const admin = { Authorization: 'Bearer owner', 'Content-Type': 'application/json' };
  const seeded = {
    '/catalogDetailCache/qa-detail-entry': { fields: { v: version, fetchedAt: { integerValue: '1' },
      payload: { mapValue: { fields: { id: { integerValue: '1399' } } } } } },
    '/catalogDetailBudgets/hour': { fields: { window: { integerValue: '1' }, count: { integerValue: '1' } } },
    '/catalogDetailBudgets/peer-abc': { fields: { window: { integerValue: '1' }, count: { integerValue: '1' } } },
    '/catalogDetailBudgets/breaker': { fields: { retryAt: { integerValue: '1' } } },
    '/catalogDetailShows/1399': { fields: { showID: { integerValue: '1399' }, changedAt: { integerValue: '1' },
      seasons: { arrayValue: { values: [{ integerValue: '1' }] } },
      languages: { arrayValue: { values: [{ stringValue: 'en-US' }] } } } },
  };
  for (const [path, body] of Object.entries(seeded)) {
    const seed = await fetch(documents + path, { method: 'PATCH', headers: admin, body: JSON.stringify(body) });
    assert.equal(seed.status, 200, path);
  }
  // A forged changedAt of 0 would make a changed finished show look current.
  const forged = { fields: { count: { integerValue: '0' }, payload: { stringValue: 'forged' },
    changedAt: { integerValue: '0' } } };
  for (const viewer of [null, owner, other]) {
    const who = viewer ? 'signed-in' : 'signed-out';
    const headers = { 'Content-Type': 'application/json' };
    if (viewer) headers.Authorization = `Bearer ${viewer.idToken}`;
    const expect = async (method, path, body, label) => {
      const response = await fetch(documents + path, { method, headers,
        body: body === undefined ? undefined : JSON.stringify(body) });
      assert.equal(response.status, 403, `${who} ${label ?? method} ${path}`);
    };
    for (const collection of ['catalogDetailCache', 'catalogDetailBudgets', 'catalogDetailShows']) {
      const existing = Object.keys(seeded).find(path => path.startsWith(`/${collection}/`));
      await expect('GET', existing);
      await expect('GET', `/${collection}/qa-missing-doc`);
      await expect('GET', `/${collection}`, undefined, 'list');
      for (const allDescendants of [false, true]) {
        await expect('POST', ':runQuery', { structuredQuery: { from: [{ collectionId: collection, allDescendants }] } },
          `query(allDescendants=${allDescendants}) ${collection}`);
      }
      await expect('POST', `/${collection}?documentId=qa-created-${who}`, forged, 'create');
      await expect('PATCH', `/${collection}/qa-upserted-${who}`, forged, 'upsert');
      await expect('PATCH', `${existing}?updateMask.fieldPaths=count`, forged, 'update');
      await expect('PATCH', `${existing}?currentDocument.exists=true`, forged, 'replace');
      await expect('DELETE', existing);
      await expect('POST', ':commit', { writes: [{ update: { name: `projects/${project}/databases/(default)/documents${existing}`,
        ...forged } }] }, 'commit');
      await expect('POST', ':batchGet', { documents: [`projects/${project}/databases/(default)/documents${existing}`] },
        'batchGet');
    }
  }
  // Nothing a client sent changed or created a document.
  for (const [path, body] of Object.entries(seeded)) {
    const current = await fetch(documents + path, { headers: admin });
    assert.equal(current.status, 200, path);
    assert.deepEqual((await current.json()).fields, body.fields, path);
  }
  for (const collection of ['catalogDetailCache', 'catalogDetailBudgets', 'catalogDetailShows']) {
    for (const who of ['signed-out', 'signed-in']) {
      for (const id of [`qa-created-${who}`, `qa-upserted-${who}`]) {
        assert.equal((await fetch(`${documents}/${collection}/${id}`, { headers: admin })).status, 404, `${collection}/${id}`);
      }
    }
  }
});
