// Run with firebase emulators:exec --only auth,firestore --project demo-bingeable 'node --test firebase/profile-rules.test.cjs'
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
const admin = { Authorization: 'Bearer owner', 'Content-Type': 'application/json' };
const version = { integerValue: '1' };
const fixedTime = { timestampValue: '2026-01-01T00:00:00Z' };

async function signUp(body) {
  const response = await fetch(`${auth}/identitytoolkit.googleapis.com/v1/accounts:signUp?key=emulator`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ ...body, returnSecureToken: true }),
  });
  assert.equal(response.status, 200);
  return response.json();
}

// Emulator-only throwaway values.
const account = () => signUp({ email: `qa-${randomUUID()}@example.test`, password: randomUUID() });
const anonymous = () => signUp({});

let other;
let guest;

before(async () => {
  [other, guest] = await Promise.all([account(), anonymous()]);
});

const name = path => `projects/${project}/databases/(default)/documents${path}`;
const home = user => `/users/${user.localId}`;
const photoPath = user => `${home(user)}/profile/photo`;
const string = value => ({ stringValue: value });
const ints = values => ({ arrayValue: { values: values.map(value => ({ integerValue: String(value) })) } });
const jpeg = size => {
  const bytes = Buffer.alloc(size, 0x11);
  bytes[0] = 0xff; bytes[1] = 0xd8; bytes[2] = 0xff;
  return { bytesValue: bytes.toString('base64') };
};
const serverTime = fieldPath => ({ fieldPath, setToServerValue: 'REQUEST_TIME' });

async function commit(user, writes) {
  const headers = { 'Content-Type': 'application/json' };
  if (user) headers.Authorization = `Bearer ${user.idToken}`;
  const response = await fetch(`${documents}:commit`, { method: 'POST', headers, body: JSON.stringify({ writes }) });
  return { status: response.status, body: await response.json() };
}

async function expectStatus(user, writes, expected, label) {
  const result = await commit(user, writes);
  assert.equal(result.status, expected, `${label}: ${JSON.stringify(result.body)}`);
}

// The first write is a full create stamped by the server clock.
function createProfile(user, fields = {}, { stamped = ['createdAt', 'updatedAt'], target = user } = {}) {
  return {
    update: { name: name(home(target)), fields: { schemaVersion: version, ...fields } },
    updateTransforms: stamped.map(serverTime),
    currentDocument: { exists: false },
  };
}

function updateProfile(user, fields, { stamped = ['updatedAt'], removed = [], target = user } = {}) {
  return {
    update: { name: name(home(target)), fields },
    updateMask: { fieldPaths: [...Object.keys(fields), ...removed] },
    updateTransforms: stamped.map(serverTime),
    currentDocument: { exists: true },
  };
}

function setPhoto(user, bytes, { extra = {}, stamped = true, target = user } = {}) {
  return {
    update: { name: name(photoPath(target)), fields: { schemaVersion: version, jpeg: bytes, ...extra } },
    updateTransforms: stamped ? [serverTime('updatedAt')] : [],
  };
}

async function readAsAdmin(path) {
  const response = await fetch(documents + path, { headers: admin });
  return response.status === 200 ? (await response.json()).fields : response.status;
}

async function asUser(user, method, path, body) {
  const headers = { 'Content-Type': 'application/json' };
  if (user) headers.Authorization = `Bearer ${user.idToken}`;
  return fetch(documents + path, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) });
}

async function newProfile(fields = {}) {
  const user = await account();
  await expectStatus(user, [createProfile(user, fields)], 200, 'create profile');
  return user;
}

test('an owner creates the full profile with server timestamps and edits it', async () => {
  const user = await account();
  await expectStatus(user, [createProfile(user, {
    displayName: string('Sam'), username: string('sam_99'), providerIDs: ints([8, 337]),
  })], 200, 'create');
  const created = await readAsAdmin(home(user));
  assert.equal(created.username.stringValue, 'sam_99');
  assert.equal(created.createdAt.timestampValue, created.updatedAt.timestampValue);

  await expectStatus(user, [updateProfile(user, {
    displayName: string('Samantha'), providerIDs: ints([]),
  })], 200, 'edit');
  const edited = await readAsAdmin(home(user));
  assert.equal(edited.displayName.stringValue, 'Samantha');
  assert.equal(edited.username.stringValue, 'sam_99');
  assert.deepEqual(edited.createdAt, created.createdAt);
  assert.equal((await asUser(user, 'GET', home(user))).status, 200);
});

test('profile writes must use the server clock and keep createdAt', async () => {
  const user = await account();
  const withClientTimes = createProfile(user, { createdAt: fixedTime, updatedAt: fixedTime }, { stamped: [] });
  await expectStatus(user, [withClientTimes], 403, 'create with client timestamps');
  await expectStatus(user, [createProfile(user, { createdAt: fixedTime }, { stamped: ['updatedAt'] })], 403,
    'create with a client createdAt');
  await expectStatus(user, [createProfile(user, {}, { stamped: ['createdAt'] })], 403, 'create without updatedAt');
  // A partial first write is not a full create.
  await expectStatus(user, [{
    update: { name: name(home(user)), fields: { displayName: string('Sam') } },
    updateMask: { fieldPaths: ['displayName'] },
    updateTransforms: [serverTime('updatedAt')],
  }], 403, 'partial create');

  await expectStatus(user, [createProfile(user)], 200, 'create');
  await expectStatus(user, [updateProfile(user, { displayName: string('Sam'), updatedAt: fixedTime }, { stamped: [] })],
    403, 'update with a client updatedAt');
  await expectStatus(user, [updateProfile(user, { displayName: string('Sam') }, { stamped: ['updatedAt', 'createdAt'] })],
    403, 'update that moves createdAt');
  await expectStatus(user, [updateProfile(user, { schemaVersion: { integerValue: '2' } })], 403, 'schema change');
  await expectStatus(user, [updateProfile(user, { displayName: string('Sam') })], 200, 'update');
});

test('unknown fields are rejected on create and update', async () => {
  const user = await account();
  await expectStatus(user, [createProfile(user, { bio: string('Hello') })], 403, 'create with bio');
  await expectStatus(user, [createProfile(user)], 200, 'create');
  for (const field of ['bio', 'email', 'avatarStyle', 'isAdmin']) {
    await expectStatus(user, [updateProfile(user, { [field]: string('x') })], 403, `update with ${field}`);
  }
});

test('display names and usernames follow the documented limits', async () => {
  const user = await newProfile();
  const accepted = ['abc', 'sam_99', 'a'.repeat(20), '___', '123'];
  const rejected = ['ab', 'a'.repeat(21), 'Sam', 'sam.99', 'sam 99', 'sam-99', '', 'sâm', 'sam\n'];
  // A username is set once, so each accepted value gets its own account.
  for (const username of accepted) {
    const owner = await newProfile();
    await expectStatus(owner, [updateProfile(owner, { username: string(username) })], 200, `username ${username}`);
  }
  for (const username of rejected) {
    await expectStatus(user, [updateProfile(user, { username: string(username) })], 403, `username ${JSON.stringify(username)}`);
  }
  await expectStatus(user, [updateProfile(user, { username: { integerValue: '123' } })], 403, 'numeric username');
  await expectStatus(user, [updateProfile(user, { displayName: string('n'.repeat(64)) })], 200, '64 character name');
  await expectStatus(user, [updateProfile(user, { displayName: string('n'.repeat(65)) })], 403, '65 character name');
  await expectStatus(user, [updateProfile(user, { displayName: string('') })], 403, 'empty name');
});

test('a username can be added once and is never changed or removed', async () => {
  const user = await newProfile({ displayName: string('Sam') });
  await expectStatus(user, [updateProfile(user, { username: string('sam_99') })], 200, 'add when absent');
  assert.equal((await readAsAdmin(home(user))).username.stringValue, 'sam_99');

  await expectStatus(user, [updateProfile(user, { username: string('sam_100') })], 403, 'change');
  await expectStatus(user, [updateProfile(user, {}, { removed: ['username'] })], 403, 'remove');
  await expectStatus(user, [updateProfile(user, { displayName: string('Samantha') }, { removed: ['username'] })], 403,
    'remove alongside another edit');
  await expectStatus(user, [updateProfile(user, { username: string('sam_99') })], 200, 'rewrite the same value');

  await expectStatus(user, [updateProfile(user, {
    displayName: string('Samantha'), providerIDs: ints([8, 15]),
  })], 200, 'other fields still update');
  const after = await readAsAdmin(home(user));
  assert.equal(after.username.stringValue, 'sam_99');
  assert.equal(after.displayName.stringValue, 'Samantha');

  const created = await newProfile({ username: string('first_pick') });
  await expectStatus(created, [updateProfile(created, { username: string('second_pick') })], 403,
    'change one set at create');
});

test('providerIDs hold only the curated services, once each', async () => {
  const user = await newProfile();
  const all = [8, 15, 384, 9, 350, 337, 386, 531];
  for (const ids of [[], [8], all]) {
    await expectStatus(user, [updateProfile(user, { providerIDs: ints(ids) })], 200, `providers ${ids}`);
  }
  for (const ids of [[8, 8], [7], [0], [-8], [8, 15, 384, 9, 350, 337, 386, 531, 8], [999999]]) {
    await expectStatus(user, [updateProfile(user, { providerIDs: ints(ids) })], 403, `providers ${ids}`);
  }
  await expectStatus(user, [updateProfile(user, { providerIDs: { arrayValue: { values: [string('8')] } } })], 403,
    'string provider');
  await expectStatus(user, [updateProfile(user, { providerIDs: { integerValue: '8' } })], 403, 'non-list providers');
});

test('photoUpdatedAt is set by the server clock or carried over', async () => {
  const creator = await account();
  await expectStatus(creator, [createProfile(creator, { photoUpdatedAt: fixedTime })], 403, 'client photoUpdatedAt on create');
  await expectStatus(creator, [createProfile(creator, {}, { stamped: ['createdAt', 'updatedAt', 'photoUpdatedAt'] })], 200,
    'server photoUpdatedAt on create');

  const user = await newProfile();
  await expectStatus(user, [updateProfile(user, { photoUpdatedAt: fixedTime })], 403, 'client photoUpdatedAt');
  await expectStatus(user, [updateProfile(user, {}, { stamped: ['updatedAt', 'photoUpdatedAt'] })], 200,
    'server photoUpdatedAt');
  const stamped = (await readAsAdmin(home(user))).photoUpdatedAt;
  await expectStatus(user, [updateProfile(user, { displayName: string('Sam'), photoUpdatedAt: stamped })], 200,
    'carried over');
  await expectStatus(user, [updateProfile(user, { photoUpdatedAt: string('later') })], 403, 'string photoUpdatedAt');
});

test('the owner uploads, replaces and deletes the photo with the profile in one commit', async () => {
  const user = await newProfile();
  await expectStatus(user, [
    setPhoto(user, jpeg(204800)),
    updateProfile(user, {}, { stamped: ['updatedAt', 'photoUpdatedAt'] }),
  ], 200, 'upload at the 200 KB limit');
  const photo = await readAsAdmin(photoPath(user));
  assert.equal(Buffer.from(photo.jpeg.bytesValue, 'base64').length, 204800);
  assert.equal((await asUser(user, 'GET', photoPath(user))).status, 200);

  // Replacing waits 5 seconds after the last change. Age the stored photo instead of sleeping.
  await expectStatus(user, [setPhoto(user, jpeg(1000))], 403, 'replace within 5 s');
  const aged = await fetch(documents + photoPath(user), {
    method: 'PATCH', headers: admin,
    body: JSON.stringify({ fields: { ...photo, updatedAt: fixedTime } }),
  });
  assert.equal(aged.status, 200);
  await expectStatus(user, [setPhoto(user, jpeg(1000))], 200, 'replace after 5 s');

  assert.equal((await asUser(user, 'DELETE', photoPath(user))).status, 200);
  assert.equal(await readAsAdmin(photoPath(user)), 404);
});

test('photo documents must be a small bytes payload with exactly the known fields', async () => {
  const user = await newProfile();
  const cases = [
    ['empty', setPhoto(user, { bytesValue: '' })],
    ['over 200 KB', setPhoto(user, jpeg(204801))],
    ['a string', setPhoto(user, string('/9j/4AAQ'))],
    ['a client timestamp', setPhoto(user, jpeg(10), { extra: { updatedAt: fixedTime }, stamped: false })],
    ['an extra field', setPhoto(user, jpeg(10), { extra: { caption: string('me') } })],
    ['schema 2', setPhoto(user, jpeg(10), { extra: { schemaVersion: { integerValue: '2' } } })],
    ['no schema', { update: { name: name(photoPath(user)), fields: { jpeg: jpeg(10) } },
      updateTransforms: [serverTime('updatedAt')] }],
  ];
  for (const [label, write] of cases) await expectStatus(user, [write], 403, label);
  assert.equal(await readAsAdmin(photoPath(user)), 404);
});

test('only the pinned photo path is writable under profile', async () => {
  const user = await newProfile();
  for (const path of ['/profile/avatar', '/profile/photo2', '/photos/photo', '/profile/photo/history/1']) {
    await expectStatus(user, [{
      update: { name: name(`${home(user)}${path}`), fields: { schemaVersion: version, jpeg: jpeg(10) } },
      updateTransforms: [serverTime('updatedAt')],
    }], 403, path);
    assert.equal((await asUser(user, 'GET', `${home(user)}${path}`)).status, 403, `get ${path}`);
  }
  await expectStatus(user, [setPhoto(user, jpeg(10))], 200, 'photo');
  const list = await asUser(user, 'POST', `${home(user)}:runQuery`,
    { structuredQuery: { from: [{ collectionId: 'profile' }] } });
  assert.equal(list.status, 403, 'list profile');
  assert.equal((await asUser(user, 'DELETE', home(user))).status, 403, 'delete the user document');
});

test('other accounts, anonymous users and signed-out clients cannot read or change a profile', async () => {
  const user = await newProfile({ displayName: string('Sam') });
  await expectStatus(user, [setPhoto(user, jpeg(10))], 200, 'photo');
  const before = await readAsAdmin(home(user));
  const beforePhoto = await readAsAdmin(photoPath(user));

  for (const [who, stranger] of [['other account', other], ['anonymous', guest], ['signed out', null]]) {
    assert.equal((await asUser(stranger, 'GET', home(user))).status, 403, `${who} get profile`);
    assert.equal((await asUser(stranger, 'GET', photoPath(user))).status, 403, `${who} get photo`);
    await expectStatus(stranger, [updateProfile(user, { displayName: string('Taken') }, { target: user })], 403,
      `${who} update profile`);
    await expectStatus(stranger, [setPhoto(user, jpeg(10), { target: user })], 403, `${who} replace photo`);
    assert.equal((await asUser(stranger, 'DELETE', photoPath(user))).status, 403, `${who} delete photo`);
    const query = await asUser(stranger, 'POST', ':runQuery',
      { structuredQuery: { from: [{ collectionId: 'profile', allDescendants: true }] } });
    assert.equal(query.status, 403, `${who} collection group query`);
  }
  assert.deepEqual(await readAsAdmin(home(user)), before);
  assert.deepEqual(await readAsAdmin(photoPath(user)), beforePhoto);

  // Anonymous users own nothing, including their own profile and photo.
  await expectStatus(guest, [createProfile(guest, { displayName: string('Guest') })], 403, 'anonymous create');
  await expectStatus(guest, [setPhoto(guest, jpeg(10))], 403, 'anonymous photo');
  assert.equal(await readAsAdmin(home(guest)), 404);
});
