// Run with firebase emulators:exec --only auth,firestore --project demo-bingeable 'node --test firebase/library-rules.test.cjs'
const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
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
let guest;

async function signUp(body) {
  const response = await fetch(`${auth}/identitytoolkit.googleapis.com/v1/accounts:signUp?key=emulator`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ ...body, returnSecureToken: true }),
  });
  assert.equal(response.status, 200);
  return response.json();
}

function signInProvider(user) {
  const claims = JSON.parse(Buffer.from(user.idToken.split('.')[1], 'base64url').toString());
  return claims.firebase?.sign_in_provider;
}

// Email accounts own their profile and Library. Emulator-only throwaway values.
const account = () => signUp({ email: `qa-${randomUUID()}@example.test`, password: randomUUID() });
// A sign-up without credentials is an anonymous user, as the app's guests will be.
const anonymous = () => signUp({});

before(async () => {
  [owner, other, guest] = await Promise.all([account(), account(), anonymous()]);
  assert.equal(signInProvider(owner), 'password');
  assert.equal(signInProvider(other), 'password');
  assert.equal(signInProvider(guest), 'anonymous');
});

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
  for (const viewer of [null, guest, owner]) {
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
  for (const viewer of [null, guest, owner, other]) {
    const who = viewer === null ? 'signed-out' : viewer === guest ? 'anonymous' : 'signed-in';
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
    for (const who of ['signed-out', 'anonymous', 'signed-in']) {
      for (const id of [`qa-created-${who}`, `qa-upserted-${who}`]) {
        assert.equal((await fetch(`${documents}/${collection}/${id}`, { headers: admin })).status, 404, `${collection}/${id}`);
      }
    }
  }
});

const admin = { Authorization: 'Bearer owner', 'Content-Type': 'application/json' };
const profile = { schemaVersion: version, createdAt: savedAt, updatedAt: savedAt, displayName: { stringValue: 'Guest' } };

// Profile documents are created with the server clock, as the app does.
const createProfile = user => ({ writes: [{
  update: { name: `projects/${project}/databases/(default)/documents/users/${user.localId}`,
    fields: { schemaVersion: version, displayName: { stringValue: 'Guest' } } },
  updateTransforms: ['createdAt', 'updatedAt'].map(fieldPath => ({ fieldPath, setToServerValue: 'REQUEST_TIME' })),
  currentDocument: { exists: false },
}] });

async function asUser(user, method, path, body) {
  const headers = { 'Content-Type': 'application/json' };
  if (user) headers.Authorization = `Bearer ${user.idToken}`;
  return fetch(documents + path, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) });
}

async function seed(path, fields) {
  const response = await fetch(documents + path, { method: 'PATCH', headers: admin, body: JSON.stringify({ fields }) });
  assert.equal(response.status, 200, path);
}

async function current(path) {
  const response = await fetch(documents + path, { headers: admin });
  return response.status === 200 ? (await response.json()).fields : response.status;
}

test('anonymous users are denied every operation on their own profile and Library', async () => {
  // A second anonymous user has no documents, so its create attempts can't be
  // mistaken for updates.
  const fresh = await anonymous();
  assert.equal(signInProvider(fresh), 'anonymous');
  const home = `/users/${guest.localId}`;
  const saved = { ...entry('501'), schemaVersion: version };
  await seed(home, profile);
  await seed(`${home}/library/501`, saved);

  const expectDenied = async (user, method, path, body, label) => {
    const response = await asUser(user, method, path, body);
    assert.equal(response.status, 403, `anonymous ${label ?? method} ${path}: ${await response.text()}`);
  };
  const listLibrary = { structuredQuery: { from: [{ collectionId: 'library' }] } };

  // users/{uid}
  await expectDenied(guest, 'GET', home);
  await expectDenied(guest, 'POST', ':runQuery', { structuredQuery: { from: [{ collectionId: 'users' }] } }, 'list users');
  await expectDenied(fresh, 'POST', `/users?documentId=${fresh.localId}`, { fields: profile }, 'create');
  await expectDenied(fresh, 'PATCH', `/users/${fresh.localId}`, { fields: profile }, 'upsert');
  await expectDenied(fresh, 'POST', ':commit', createProfile(fresh), 'create with server timestamps');
  await expectDenied(guest, 'PATCH', `${home}?currentDocument.exists=true`,
    { fields: { ...profile, displayName: { stringValue: 'Changed' } } }, 'update');
  await expectDenied(guest, 'DELETE', home);

  // users/{uid}/library
  await expectDenied(guest, 'GET', `${home}/library/501`);
  await expectDenied(guest, 'POST', `${home}:runQuery`, listLibrary, 'list library');
  await expectDenied(guest, 'GET', `${home}/library`, undefined, 'list library (GET)');
  await expectDenied(guest, 'POST', `${home}/library?documentId=502`, { fields: { ...entry('502'), schemaVersion: version } },
    'create');
  await expectDenied(fresh, 'PATCH', `/users/${fresh.localId}/library/503`, { fields: { ...entry('503'), schemaVersion: version } },
    'upsert');
  await expectDenied(guest, 'PATCH', `${home}/library/501?currentDocument.exists=true`,
    { fields: { ...saved, shelf: { stringValue: 'watching' } } }, 'update');
  await expectDenied(guest, 'DELETE', `${home}/library/501`);
  await expectDenied(guest, 'POST', ':commit', { writes: [{ delete: `projects/${project}/databases/(default)/documents${home}/library/501` }] },
    'commit delete');

  // Nothing changed.
  assert.deepEqual(await current(home), profile);
  assert.deepEqual(await current(`${home}/library/501`), saved);
  assert.equal(await current(`${home}/library/502`), 404);
  assert.equal(await current(`/users/${fresh.localId}`), 404);
  assert.equal(await current(`/users/${fresh.localId}/library/503`), 404);

  // The same requests from an email account on its own documents succeed, so
  // the denials above come from the provider check, not the payloads.
  const member = await account();
  const memberHome = `/users/${member.localId}`;
  assert.equal((await asUser(member, 'POST', ':commit', createProfile(member))).status, 200);
  assert.equal((await asUser(member, 'GET', memberHome)).status, 200);
  assert.equal((await asUser(member, 'PATCH', `${memberHome}/library/503`,
    { fields: { ...entry('503'), schemaVersion: version } })).status, 200);
  assert.equal((await asUser(member, 'POST', `${memberHome}:runQuery`, listLibrary)).status, 200);
  assert.equal((await asUser(member, 'DELETE', `${memberHome}/library/503`)).status, 200);
});

test('library showID is capped at the server maximum of 10,000,000', async () => {
  const fields = id => ({ ...entry(id), schemaVersion: version });
  await write(owner, '10000000', fields('10000000'), 200);
  await request(owner, 'DELETE', '/library/10000000', undefined, 200);
  for (const id of ['10000001', '99999999', '9223372036854775807']) {
    await write(owner, id, fields(id), 403);
    await write(owner, id, entry(id), 403);
    await request(owner, 'GET', `/library/${id}`, undefined, 404);
  }
  // An existing in-range save can't be moved to an out-of-range showID either.
  await write(owner, '407', fields('407'), 200);
  await write(owner, '407', { ...fields('407'), showID: { integerValue: '10000001' } }, 403);
});

test('the kill switch and Search cache and budget documents are server-only', async () => {
  const seeded = {
    '/config/catalogKillSwitch': { showDetail: { booleanValue: false }, searchCatalog: { booleanValue: false } },
    '/catalogSearchCache/qa-search-entry': { v: version, payload: { stringValue: 'cards' } },
    '/catalogSearchBudgets/hour': { window: { integerValue: '1' }, count: { integerValue: '1' } },
  };
  for (const [path, fields] of Object.entries(seeded)) await seed(path, fields);
  // A client turning the switch off (or a forged budget) must never land.
  const forged = { fields: { showDetail: { booleanValue: true }, searchCatalog: { booleanValue: true },
    count: { integerValue: '0' } } };
  for (const viewer of [null, guest, owner]) {
    const who = viewer === null ? 'signed-out' : viewer === guest ? 'anonymous' : 'signed-in';
    for (const [path] of Object.entries(seeded)) {
      const collection = path.split('/')[1];
      const expect = async (method, target, body, label) => {
        const response = await asUser(viewer, method, target, body);
        assert.equal(response.status, 403, `${who} ${label ?? method} ${target}`);
      };
      await expect('GET', path);
      await expect('GET', `/${collection}/qa-missing-doc`);
      await expect('GET', `/${collection}`, undefined, 'list');
      for (const allDescendants of [false, true]) {
        await expect('POST', ':runQuery', { structuredQuery: { from: [{ collectionId: collection, allDescendants }] } },
          `query(allDescendants=${allDescendants})`);
      }
      await expect('POST', `/${collection}?documentId=qa-created-${who}`, forged, 'create');
      await expect('PATCH', `/${collection}/qa-upserted-${who}`, forged, 'upsert');
      await expect('PATCH', path, forged, 'update');
      await expect('DELETE', path);
      await expect('POST', ':batchGet', { documents: [`projects/${project}/databases/(default)/documents${path}`] }, 'batchGet');
    }
  }
  for (const [path, fields] of Object.entries(seeded)) assert.deepEqual(await current(path), fields, path);
  for (const collection of ['config', 'catalogSearchCache', 'catalogSearchBudgets']) {
    for (const who of ['signed-out', 'anonymous', 'signed-in']) {
      for (const id of [`qa-created-${who}`, `qa-upserted-${who}`]) {
        assert.equal(await current(`/${collection}/${id}`), 404, `${collection}/${id}`);
      }
    }
  }
});

// Marks an account's deletion as started, as functions/deletion-marker.js does.
async function setMarker(user, fields) {
  const response = await fetch(`${documents}/deletions/${user.localId}`, {
    method: 'PATCH', headers: { Authorization: 'Bearer owner', 'Content-Type': 'application/json' },
    body: JSON.stringify({ fields }),
  });
  assert.equal(response.status, 200);
}
const minutesFromNow = minutes => ({ timestampValue: new Date(Date.now() + minutes * 60_000).toISOString() });

// Saves `ids` to the user's Library in one commit and resolves to the status.
async function saveAll(user, ids) {
  const response = await fetch(`${documents}:commit`, {
    method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${user.idToken}` },
    body: JSON.stringify({ writes: ids.map(id => ({ update: {
      name: `projects/${project}/databases/(default)/documents/users/${user.localId}/library/${id}`,
      fields: { ...entry(id), schemaVersion: version },
    } })) }),
  });
  await response.arrayBuffer();
  return response.status;
}

test('a deletion marker blocks saves and moves until it expires, and never removals', async () => {
  const markers = {
    none: [null, 200],
    live: [{ expiresAt: minutesFromNow(60) }, 403],
    expired: [{ expiresAt: minutesFromNow(-1) }, 200],
    'without expiresAt': [{ deletedAt: minutesFromNow(0) }, 403],
  };
  for (const [label, [marker, expected]] of Object.entries(markers)) {
    const user = await account();
    assert.equal(await saveAll(user, ['1']), 200, label);
    if (marker) await setMarker(user, marker);
    assert.equal(await saveAll(user, ['1']), expected, `${label}: update`);
    assert.equal(await saveAll(user, ['2']), expected, `${label}: create`);
    const path = `${documents}/users/${user.localId}/library/1`;
    const headers = { Authorization: `Bearer ${user.idToken}` };
    assert.equal((await fetch(path, { headers })).status, 200, `${label}: read`);
    assert.equal((await fetch(path, { method: 'DELETE', headers })).status, 200, `${label}: remove`);
  }
  // Someone else's marker changes nothing.
  assert.equal(await saveAll(await account(), ['1']), 200);
});

test('a batch of library saves still fits the limit on document reads', async () => {
  // Every save checks the same marker. Counted once each, ten saves reach 20
  // reads with an expired marker; the app sends one save at a time.
  for (const marker of [null, { expiresAt: minutesFromNow(-1) }]) {
    const user = await account();
    if (marker) await setMarker(user, marker);
    assert.equal(await saveAll(user, Array.from({ length: 10 }, (_, i) => String(i + 1))), 200);
  }
});
