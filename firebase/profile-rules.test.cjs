// Run with firebase emulators:exec --only auth,firestore --project demo-bingeable 'node --test firebase/profile-rules.test.cjs'
const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const { readFileSync } = require('node:fs');
const path = require('node:path');
const { RESERVED_USERNAMES, RESERVED_PREFIX } = require('../scripts/migrate-usernames.cjs');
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

// Names are claimed once per emulator run, so most tests use a fresh one.
const freshName = () => `u${randomUUID().replace(/-/g, '').slice(0, 12)}`;
const claimPath = username => `/usernames/${username}`;

function claimDoc(user, username, { fields = { uid: string(user.localId) }, stamped = true } = {}) {
  return {
    update: { name: name(claimPath(username)), fields },
    updateTransforms: stamped ? [serverTime('createdAt')] : [],
    currentDocument: { exists: false },
  };
}

// The claim batch for an account whose profile exists.
const claim = (user, username, extra = {}) => [
  updateProfile(user, { username: string(username), ...extra }),
  claimDoc(user, username),
];

// Writes a profile as an account created before usernames were unique.
async function seedLegacyProfile(user, fields) {
  const response = await fetch(`${documents}/users?documentId=${user.localId}`, {
    method: 'POST', headers: admin,
    body: JSON.stringify({ fields: { schemaVersion: version, createdAt: fixedTime, updatedAt: fixedTime, ...fields } }),
  });
  assert.equal(response.status, 200);
}

async function newProfile(fields = {}) {
  const user = await account();
  await expectStatus(user, [createProfile(user, fields)], 200, 'create profile');
  return user;
}

test('an owner creates the full profile with server timestamps and edits it', async () => {
  const user = await account();
  const username = freshName();
  await expectStatus(user, [createProfile(user, {
    displayName: string('Sam'), username: string(username), providerIDs: ints([8, 337]),
  }), claimDoc(user, username)], 200, 'create');
  const created = await readAsAdmin(home(user));
  assert.equal(created.username.stringValue, username);
  assert.equal(created.createdAt.timestampValue, created.updatedAt.timestampValue);

  await expectStatus(user, [updateProfile(user, {
    displayName: string('Samantha'), providerIDs: ints([]),
  })], 200, 'edit');
  const edited = await readAsAdmin(home(user));
  assert.equal(edited.displayName.stringValue, 'Samantha');
  assert.equal(edited.username.stringValue, username);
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
  await expectStatus(user, [createProfile(user, { pronouns: string('they') })], 403, 'create with pronouns');
  await expectStatus(user, [createProfile(user)], 200, 'create');
  for (const field of ['pronouns', 'email', 'avatarStyle', 'isAdmin', 'favoriteShow']) {
    await expectStatus(user, [updateProfile(user, { [field]: string('x') })], 403, `update with ${field}`);
  }
});

test('display names follow the documented length limits', async () => {
  const user = await newProfile();
  await expectStatus(user, [updateProfile(user, { displayName: string('n'.repeat(64)) })], 200, '64 character name');
  await expectStatus(user, [updateProfile(user, { displayName: string('n'.repeat(65)) })], 403, '65 character name');
  await expectStatus(user, [updateProfile(user, { displayName: string('') })], 403, 'empty name');
  await expectStatus(user, [updateProfile(user, { displayName: { integerValue: '1' } })], 403, 'numeric name');
});

test('a username can be added once and is never changed or removed', async () => {
  const user = await newProfile({ displayName: string('Sam') });
  const username = freshName();
  await expectStatus(user, claim(user, username), 200, 'add when absent');
  assert.equal((await readAsAdmin(home(user))).username.stringValue, username);

  const second = freshName();
  await expectStatus(user, [updateProfile(user, { username: string(second) })], 403, 'change');
  await expectStatus(user, claim(user, second), 403, 'change with a claim');
  await expectStatus(user, [updateProfile(user, {}, { removed: ['username'] })], 403, 'remove');
  await expectStatus(user, [updateProfile(user, { displayName: string('Samantha') }, { removed: ['username'] })], 403,
    'remove alongside another edit');
  await expectStatus(user, [updateProfile(user, { username: string(username) })], 200, 'rewrite the same value');

  await expectStatus(user, [updateProfile(user, {
    displayName: string('Samantha'), providerIDs: ints([8, 15]),
  })], 200, 'other fields still update');
  const after = await readAsAdmin(home(user));
  assert.equal(after.username.stringValue, username);
  assert.equal(after.displayName.stringValue, 'Samantha');
  assert.equal(await readAsAdmin(claimPath(second)), 404);

  const created = await account();
  const first = freshName();
  await expectStatus(created, [createProfile(created, { username: string(first) }), claimDoc(created, first)], 200,
    'set at create');
  await expectStatus(created, claim(created, freshName()), 403, 'change one set at create');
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

test('a username is claimed with a usernames document in the same batch', async () => {
  const user = await newProfile({ displayName: string('Sam') });
  const username = freshName();
  await expectStatus(user, [updateProfile(user, { username: string(username) })], 403, 'profile half alone');
  await expectStatus(user, [claimDoc(user, username)], 403, 'claim half alone');
  assert.equal(await readAsAdmin(claimPath(username)), 404);

  await expectStatus(user, claim(user, username), 200, 'claim batch');
  const profile = await readAsAdmin(home(user));
  const held = await readAsAdmin(claimPath(username));
  assert.equal(profile.username.stringValue, username);
  assert.deepEqual(Object.keys(held).sort(), ['createdAt', 'uid']);
  assert.equal(held.uid.stringValue, user.localId);
  assert.equal(held.createdAt.timestampValue, profile.updatedAt.timestampValue);

  // A new account can claim in the batch that creates its profile.
  const fresh = await account();
  await expectStatus(fresh, [claimDoc(fresh, freshName())], 403, 'claim before the profile exists');
  const first = freshName();
  await expectStatus(fresh, [createProfile(fresh, { username: string(first) }), claimDoc(fresh, first)], 200,
    'claim at create');
});

test('a username held by one account cannot be taken by another', async () => {
  const holder = await newProfile();
  const username = freshName();
  await expectStatus(holder, claim(holder, username), 200, 'first claim');

  const rival = await newProfile({ displayName: string('Rival') });
  const before = await readAsAdmin(home(rival));
  // A create precondition reports a held name as already existing. Without one
  // the write is an update of the held document, which the rules deny.
  await expectStatus(rival, claim(rival, username), 409, 'second claim');
  const overwrite = user => {
    const write = claimDoc(user, username);
    delete write.currentDocument;
    return write;
  };
  await expectStatus(rival, [updateProfile(rival, { username: string(username) }), overwrite(rival)], 403,
    'second claim without a precondition');
  await expectStatus(rival, [updateProfile(rival, { username: string(username) })], 403, 'profile half alone');
  assert.deepEqual(await readAsAdmin(home(rival)), before);
  assert.equal((await readAsAdmin(claimPath(username))).uid.stringValue, holder.localId);

  const newcomer = await account();
  await expectStatus(newcomer, [createProfile(newcomer, { username: string(username) }), overwrite(newcomer)], 403,
    'second claim at create');
  assert.equal(await readAsAdmin(home(newcomer)), 404);
});

test('an account claims one username only', async () => {
  const user = await newProfile();
  const [first, second] = [freshName(), freshName()];
  await expectStatus(user, [...claim(user, first), claimDoc(user, second)], 403, 'two claims in one batch');
  assert.equal(await readAsAdmin(claimPath(first)), 404);
  assert.equal(await readAsAdmin(claimPath(second)), 404);

  await expectStatus(user, claim(user, first), 200, 'first claim');
  await expectStatus(user, claim(user, second), 403, 'second claim later');
  await expectStatus(user, [claimDoc(user, second)], 403, 'second claim document alone');
  assert.equal(await readAsAdmin(claimPath(second)), 404);
});

test('a usernames document cannot be changed or deleted by a client', async () => {
  const user = await newProfile();
  const username = freshName();
  await expectStatus(user, claim(user, username), 200, 'claim');
  const held = await readAsAdmin(claimPath(username));

  await expectStatus(user, [{
    update: { name: name(claimPath(username)), fields: { uid: string(user.localId) } },
    updateTransforms: [serverTime('createdAt')],
  }], 403, 'rewrite');
  await expectStatus(user, [{
    update: { name: name(claimPath(username)), fields: { uid: string(other.localId) } },
    updateMask: { fieldPaths: ['uid'] },
  }], 403, 'hand over');
  for (const [who, client] of [['owner', user], ['other account', other], ['signed out', null]]) {
    assert.equal((await asUser(client, 'DELETE', claimPath(username))).status, 403, `${who} delete`);
  }
  assert.deepEqual(await readAsAdmin(claimPath(username)), held);
});

test('claims must carry the caller uid and the server time only', async () => {
  const user = await newProfile();
  const cases = [
    ['another uid', claimDoc(user, freshName(), { fields: { uid: string(other.localId) } })],
    ['an extra key', claimDoc(user, freshName(), { fields: { uid: string(user.localId), migrated: { booleanValue: true } } })],
    ['a client createdAt', claimDoc(user, freshName(), { fields: { uid: string(user.localId), createdAt: fixedTime },
      stamped: false })],
    ['no createdAt', claimDoc(user, freshName(), { stamped: false })],
    ['a numeric uid', claimDoc(user, freshName(), { fields: { uid: { integerValue: '1' } } })],
  ];
  for (const [label, write] of cases) {
    const username = write.update.name.split('/').pop();
    await expectStatus(user, [updateProfile(user, { username: string(username) }), write], 403, label);
  }
  assert.equal((await readAsAdmin(home(user))).username, undefined);

  const username = freshName();
  await expectStatus(guest, [createProfile(guest, { username: string(username) }), claimDoc(guest, username)], 403,
    'anonymous claim at create');
  await expectStatus(guest, [claimDoc(guest, username)], 403, 'anonymous claim document');
  await expectStatus(null, [claimDoc(user, username)], 403, 'signed-out claim document');
  assert.equal(await readAsAdmin(claimPath(username)), 404);
});

test('new usernames follow the documented shape and avoid reserved names', async () => {
  for (const username of ['abc', 'abcdefghij0123456789', 'my_admin', 'x_team', 'sam_99', 'modern', 'model',
    'team_a', 'teamster']) {
    const user = await newProfile();
    await expectStatus(user, claim(user, username), 200, `accept ${username}`);
  }

  const user = await newProfile();
  const shapes = ['ab', 'a'.repeat(21), '1abc', '_abc', 'abc_', 'a__b', 'Sam', 'SAM', 'sâm', 'sam.99', 'sam-99',
    'sam 99', 'ｓａｍ', 'саm'];
  const reserved = ['admin', 'bingeable', 'support', 'help', 'root', 'null', 'undefined', 'me', 'you', 'settings',
    'moderator', 'mod', 'mods', 'team', 'staff', 'official', 'netflix', 'hulu', 'hbo', 'hbomax', 'primevideo', 'prime', 'amazon', 'appletv', 'disney',
    'disneyplus', 'peacock', 'paramount', 'paramountplus'];
  const prefixed = ['bingeable_fan', 'official_sam', 'admin2', 'supportdesk', 'staffpick'];
  for (const username of [...shapes, ...reserved, ...prefixed]) {
    await expectStatus(user, claim(user, username), 403, `reject ${JSON.stringify(username)}`);
  }
  await expectStatus(user, [updateProfile(user, { username: { integerValue: '123' } })], 403, 'numeric username');
  assert.equal((await readAsAdmin(home(user))).username, undefined);
});

test('a username availability check reveals only free names and the caller own name', async () => {
  const holder = await newProfile();
  const username = freshName();
  await expectStatus(holder, claim(holder, username), 200, 'claim');

  const free = await asUser(other, 'GET', claimPath(freshName()));
  assert.equal(free.status, 404, 'free name');
  assert.equal((await asUser(other, 'GET', claimPath(username))).status, 403, 'name held by someone else');
  const own = await asUser(holder, 'GET', claimPath(username));
  assert.equal(own.status, 200, 'own name');
  assert.equal((await own.json()).fields.uid.stringValue, holder.localId);

  for (const [who, client] of [['anonymous', guest], ['signed out', null]]) {
    assert.equal((await asUser(client, 'GET', claimPath(freshName()))).status, 403, `${who} free name`);
    assert.equal((await asUser(client, 'GET', claimPath(username))).status, 403, `${who} held name`);
  }
  for (const [who, client] of [['holder', holder], ['other account', other]]) {
    const list = await asUser(client, 'POST', ':runQuery', { structuredQuery: { from: [{ collectionId: 'usernames' }] } });
    assert.equal(list.status, 403, `${who} list`);
  }
});

test('an account with a username from before claims keeps editing its profile', async () => {
  const legacy = await account();
  await seedLegacyProfile(legacy, { username: string('1sam'), displayName: string('Sam') });

  await expectStatus(legacy, [updateProfile(legacy, {
    displayName: string('Samantha'), providerIDs: ints([8, 15]),
  })], 200, 'edit other fields');
  assert.equal((await readAsAdmin(home(legacy))).username.stringValue, '1sam');

  await expectStatus(legacy, claim(legacy, '1sam'), 403, 'claim the legacy name');
  await expectStatus(legacy, [claimDoc(legacy, 'sam_legacy')], 403, 'claim a new name alone');
  await expectStatus(legacy, claim(legacy, 'sam_legacy'), 403, 'switch to a new name');
  await expectStatus(legacy, [updateProfile(legacy, {}, { removed: ['username'] })], 403, 'remove');
  assert.equal(await readAsAdmin(claimPath('sam_legacy')), 404);
  assert.equal((await readAsAdmin(home(legacy))).username.stringValue, '1sam');
});

test('a profile update that adds a username without a claim is denied', async () => {
  const user = await newProfile();
  await expectStatus(user, [updateProfile(user, {
    displayName: string('Sam'), username: string(freshName()), providerIDs: ints([8]),
  })], 403, 'with username');
  await expectStatus(user, [updateProfile(user, {
    displayName: string('Sam'), providerIDs: ints([8]),
  })], 200, 'without username');
});

test('display names refuse @ signs, invisible characters and outer whitespace', async () => {
  const user = await newProfile();
  const rejected = {
    'at sign': 'S@m', 'fullwidth at': 'S＠m', 'small at': 'S﹫m', 'right-to-left override': 'Sam‮',
    'zero-width space': 'S​am', 'byte order mark': '﻿Sam', newline: 'Sam\nLee', tab: 'Sam\tLee',
    'two newlines': 'Sam\nLee\nJr', 'two newlines and an at sign': 'Sam\nLee\n@x', 'line separator': 'Sam Lee',
    'leading space': ' Sam', 'trailing space': 'Sam ', 'trailing newline': 'Sam\n', empty: '',
    'leading no-break space': '\u00a0Sam', 'trailing no-break space': 'Sam\u00a0',
    'leading ideographic space': '\u3000Sam', 'trailing ideographic space': 'Sam\u3000',
    'soft hyphen': 'Sa\u00adm', 'left-to-right mark': 'Sam\u200e', 'right-to-left mark': '\u200fSam',
    'left-to-right embedding': '\u202aSam', 'word joiner': 'Sa\u2060m', 'invisible plus': 'Sa\u2064m',
    'left-to-right isolate': '\u2066Sam', 'pop directional isolate': 'Sam\u2069',
    'Arabic number sign': '\u0600Sam', 'tag character': 'Sam\u{E0041}',
  };
  for (const [label, value] of Object.entries(rejected)) {
    await expectStatus(user, [updateProfile(user, { displayName: string(value) })], 403, label);
  }

  // Length is counted in UTF-16 code units: most emoji count as 2.
  const accepted = {
    'emoji at 64 units': '😀'.repeat(32), 'flags': '🇺🇸🇲🇽', 'skin tone': '👍🏽 Sam', 'CJK at 64': '日'.repeat(64),
    'Arabic at 64': 'م'.repeat(64), 'Cyrillic and spaces': 'Саша Петрова', 'accents': 'José Muñoz',
    'joined emoji': '👨‍👩‍👧', 'joined emoji with text': 'Sam 👩‍💻', 'zero-width non-joiner': 'می\u200cخواهم',
    'inner no-break space': 'Sam\u00a0Lee',
  };
  for (const [label, value] of Object.entries(accepted)) {
    await expectStatus(user, [updateProfile(user, { displayName: string(value) })], 200, label);
  }
  await expectStatus(user, [updateProfile(user, { displayName: string('😀'.repeat(32) + 'a') })], 403, 'emoji over 64 units');
  await expectStatus(user, [updateProfile(user, { displayName: string('日'.repeat(65)) })], 403, 'CJK at 65');
});

test('a display name saved before the current checks does not block other edits', async () => {
  const legacy = await account();
  await seedLegacyProfile(legacy, { displayName: string('sam@home ') });

  await expectStatus(legacy, [updateProfile(legacy, { providerIDs: ints([8]) })], 200, 'update providers');
  await expectStatus(legacy, [updateProfile(legacy, {
    displayName: string('sam@home '), providerIDs: ints([8, 15]),
  })], 200, 'resend the unchanged name');
  await expectStatus(legacy, [updateProfile(legacy, { displayName: string('sam@work') })], 403, 'change to a name with @');
  assert.equal((await readAsAdmin(home(legacy))).displayName.stringValue, 'sam@home ');
  await expectStatus(legacy, [updateProfile(legacy, { displayName: string('Sam') })], 200, 'change to a valid name');

  const fresh = await account();
  await expectStatus(fresh, [createProfile(fresh, { displayName: string('sam@home') })], 403, 'create with @');
});

test('a provider list saved before the current list does not block other edits', async () => {
  const legacy = await account();
  await seedLegacyProfile(legacy, { displayName: string('Sam'), providerIDs: ints([8, 2, 2]) });

  await expectStatus(legacy, [updateProfile(legacy, { displayName: string('Samantha') })], 200, 'display name only');
  await expectStatus(legacy, [updateProfile(legacy, { providerIDs: ints([8, 2, 2]) })], 200, 'resend the unchanged list');
  await expectStatus(legacy, [updateProfile(legacy, { providerIDs: ints([8, 2]) })], 403, 'change to another old list');
  assert.deepEqual((await readAsAdmin(home(legacy))).providerIDs, ints([8, 2, 2]));
  await expectStatus(legacy, [updateProfile(legacy, { providerIDs: ints([8]) })], 200, 'change to a valid list');

  const fresh = await account();
  await expectStatus(fresh, [createProfile(fresh, { providerIDs: ints([2]) })], 403, 'create with an old provider');
});

test('the rules and the migration script reserve the same names and prefixes', () => {
  const rules = readFileSync(path.join(__dirname, 'firestore.rules'), 'utf8');
  const list = rules.match(/function reservedUsernames\(\) \{\s*return \[([^\]]*)\]/);
  assert.ok(list, 'reservedUsernames() in firestore.rules');
  const ruleNames = [...list[1].matchAll(/"([^"]+)"/g)].map(match => match[1]).sort();
  assert.deepEqual(ruleNames, [...RESERVED_USERNAMES].sort());

  const prefixes = rules.match(/!n\.matches\('\^\(([^)]*)\)\.\*'\)/);
  assert.ok(prefixes, 'reserved prefixes in isValidNewUsername()');
  const scriptPrefixes = RESERVED_PREFIX.source.match(/^\^\(([^)]*)\)$/);
  assert.ok(scriptPrefixes, 'RESERVED_PREFIX in the migration script');
  assert.deepEqual(prefixes[1].split('|').sort(), scriptPrefixes[1].split('|').sort());
});

test('an owner saves, changes and removes a bio and favorite genres', async () => {
  const user = await account();
  await expectStatus(user, [createProfile(user, {
    displayName: string('Sam'), bio: string('Mostly comedies.'), genreIDs: ints([35, 18]),
  })], 200, 'create with bio and genres');
  await expectStatus(user, [updateProfile(user, { bio: string('Mostly dramas.'), genreIDs: ints([18]) })], 200, 'change');
  const edited = await readAsAdmin(home(user));
  assert.equal(edited.bio.stringValue, 'Mostly dramas.');
  assert.deepEqual(edited.genreIDs, ints([18]));

  await expectStatus(user, [updateProfile(user, {}, { removed: ['bio', 'genreIDs'] })], 200, 'remove both');
  const removed = await readAsAdmin(home(user));
  assert.equal(removed.bio, undefined);
  assert.equal(removed.genreIDs, undefined);
});

test('bios within the limits are accepted', async () => {
  const user = await newProfile();
  const accepted = {
    plain: 'Watching everything twice.',
    'joined emoji': 'Family nights 👨‍👩‍👧 and coding 👩‍💻',
    'two line breaks': 'Line one\nLine two\nLine three',
    'at sign': 'Find me @ the cinema, or @sam elsewhere',
    '300 units': 'b'.repeat(300),
    '300 units of emoji': '😀'.repeat(150),
    'five combining marks': 'é̂̃̄̅',
    'zero-width non-joiner': 'می‌خواهم',
    'inner no-break space': 'Sam Lee',
  };
  for (const [label, value] of Object.entries(accepted)) {
    await expectStatus(user, [updateProfile(user, { bio: string(value) })], 200, label);
    assert.equal((await readAsAdmin(home(user))).bio.stringValue, value, `${label} stored`);
  }
});

test('bios refuse bad lengths, outer whitespace, hidden characters and extra lines', async () => {
  const user = await newProfile({ bio: string('Keep me') });
  const rejected = {
    '301 units': 'b'.repeat(301),
    '301 units with emoji': '😀'.repeat(150) + 'b',
    empty: '',
    'leading space': ' Hello',
    'trailing space': 'Hello ',
    'trailing newline': 'Hello\n',
    'leading newline': '\nHello',
    'leading no-break space': ' Hello',
    'trailing ideographic space': 'Hello　',
    'carriage return line break': 'Line one\r\nLine two',
    'carriage return': 'Line one\rLine two',
    tab: 'Hello\tthere',
    'null character': 'Hel\u0000lo',
    'vertical tab': 'Hel\u000blo',
    'delete character': 'Hel\u007flo',
    'C1 control': 'Hel\u0085lo',
    'line separator': 'Hello there',
    'paragraph separator': 'Hello there',
    'right-to-left override': 'Hello‮',
    'tag character': 'Hello\u{E0041}',
    'soft hyphen': 'Hel­lo',
    'zero-width space': 'Hel​lo',
    'byte order mark': 'Hel﻿lo',
    'three line breaks': 'One\nTwo\nThree\nFour',
    'three line breaks in a row': 'One\n\n\nTwo',
    'six combining marks': 'é̂̃̄̅̆',
  };
  for (const [label, value] of Object.entries(rejected)) {
    await expectStatus(user, [updateProfile(user, { bio: string(value) })], 403, label);
  }
  await expectStatus(user, [updateProfile(user, { bio: { integerValue: '1' } })], 403, 'numeric bio');
  await expectStatus(user, [updateProfile(user, { bio: { nullValue: null } })], 403, 'null bio');
  await expectStatus(user, [updateProfile(user, { bio: ints([1]) })], 403, 'list bio');
  assert.equal((await readAsAdmin(home(user))).bio.stringValue, 'Keep me');

  const fresh = await account();
  await expectStatus(fresh, [createProfile(fresh, { bio: string(' Hello') })], 403, 'create with a leading space');
});

test('genreIDs hold up to 5 curated genres, once each', async () => {
  const user = await newProfile();
  for (const ids of [[], [35], [10759, 16, 35, 80, 99], [37, 10768, 10765, 10764, 9648], [10751, 18]]) {
    await expectStatus(user, [updateProfile(user, { genreIDs: ints(ids) })], 200, `genres ${ids}`);
  }
  assert.deepEqual((await readAsAdmin(home(user))).genreIDs, ints([10751, 18]), 'pick order is kept');

  const rejected = [
    [10759, 16, 35, 80, 99, 18], [10762], [10763], [10766], [10767], [28], [0], [-35], [35, 35], [18, 35, 18],
  ];
  for (const ids of rejected) {
    await expectStatus(user, [updateProfile(user, { genreIDs: ints(ids) })], 403, `genres ${ids}`);
  }
  await expectStatus(user, [updateProfile(user, { genreIDs: { arrayValue: { values: [string('35')] } } })], 403,
    'string genre');
  await expectStatus(user, [updateProfile(user, { genreIDs: { integerValue: '35' } })], 403, 'non-list genres');
  await expectStatus(user, [updateProfile(user, {
    genreIDs: { arrayValue: { values: [{ mapValue: { fields: { id: { integerValue: '35' } } } }] } },
  })], 403, 'map genre');
  assert.deepEqual((await readAsAdmin(home(user))).genreIDs, ints([10751, 18]));
});

test('genreIDs refuse whole-number doubles', async () => {
  const user = await newProfile();
  const doubles = values => ({ arrayValue: { values: values.map(value => ({ doubleValue: value })) } });
  await expectStatus(user, [updateProfile(user, { genreIDs: doubles([35]) })], 403, 'one double');
  await expectStatus(user, [updateProfile(user, { genreIDs: {
    arrayValue: { values: [{ integerValue: '18' }, { doubleValue: 35 }] },
  } })], 403, 'a double after an int');
  await expectStatus(user, [updateProfile(user, { genreIDs: doubles([35.5]) })], 403, 'a fractional double');
});

test('stored values outside today checks still allow a name-only edit', async () => {
  const legacy = await account();
  await seedLegacyProfile(legacy, {
    displayName: string('Sam'),
    bio: string(' an older bio\n\n\nwith extra lines '),
    genreIDs: ints([10762, 35, 35, 10766, 10767, 10763]),
    providerIDs: ints([8, 2, 2]),
  });
  const seeded = await readAsAdmin(home(legacy));

  // The app merges a changed display name into the stored document.
  await expectStatus(legacy, [updateProfile(legacy, { displayName: string('Samantha') })], 200, 'display name only');
  await expectStatus(legacy, [updateProfile(legacy, {
    displayName: string('Samantha Lee'), bio: seeded.bio, genreIDs: seeded.genreIDs, providerIDs: seeded.providerIDs,
  })], 200, 'resend the unchanged values');
  const after = await readAsAdmin(home(legacy));
  assert.equal(after.displayName.stringValue, 'Samantha Lee');
  assert.deepEqual(after.bio, seeded.bio);
  assert.deepEqual(after.genreIDs, seeded.genreIDs);
  assert.deepEqual(after.providerIDs, seeded.providerIDs);

  // A changed value gets the full check.
  await expectStatus(legacy, [updateProfile(legacy, { genreIDs: ints([10762, 35]) })], 403, 'change to other old genres');
  await expectStatus(legacy, [updateProfile(legacy, { providerIDs: ints([8, 2]) })], 403, 'change to other old providers');
  await expectStatus(legacy, [updateProfile(legacy, { bio: string(' still padded ') })], 403, 'change to another bad bio');
  await expectStatus(legacy, [updateProfile(legacy, {
    bio: string('Fixed'), genreIDs: ints([35]), providerIDs: ints([8]),
  })], 200, 'replace with valid values');

  // An unchanged value only counts when it was already stored.
  const fresh = await account();
  await expectStatus(fresh, [createProfile(fresh, { genreIDs: ints([10762]) })], 403, 'create with an old genre');
});

test('other accounts and anonymous users cannot write a bio or genres', async () => {
  const user = await newProfile({ bio: string('Mine') });
  for (const [who, stranger] of [['other account', other], ['anonymous', guest], ['signed out', null]]) {
    await expectStatus(stranger, [updateProfile(user, { bio: string('Theirs') }, { target: user })], 403, `${who} bio`);
    await expectStatus(stranger, [updateProfile(user, { genreIDs: ints([35]) }, { target: user })], 403,
      `${who} genres`);
  }
  const stored = await readAsAdmin(home(user));
  assert.equal(stored.bio.stringValue, 'Mine');
  assert.equal(stored.genreIDs, undefined);
});

test('the rules and the app list the same curated genres', t => {
  const swiftFile = path.join(__dirname, '..', 'bingeable', 'Features', 'Profile', 'ProfileGenreOption.swift');
  let swift;
  try {
    swift = readFileSync(swiftFile, 'utf8');
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
    t.skip('bingeable/Features/Profile/ProfileGenreOption.swift is not in this checkout');
    return;
  }
  const appList = swift.match(/static let curatedIDs: \[Int\] = \[([^\]]*)\]/);
  assert.ok(appList, 'curatedIDs in ProfileGenreOption.swift');
  const rules = readFileSync(path.join(__dirname, 'firestore.rules'), 'utf8');
  const rulesList = rules.match(/function curatedGenreIDs\(\) \{\s*return \[([^\]]*)\]/);
  assert.ok(rulesList, 'curatedGenreIDs() in firestore.rules');
  const ids = list => list.split(',').map(id => Number(id.trim()));
  assert.deepEqual(ids(rulesList[1]), ids(appList[1]));
});

// Marks the account's deletion as started, as functions/deletion-marker.js does.
async function setMarker(user, fields) {
  const response = await fetch(`${documents}/deletions/${user.localId}`, {
    method: 'PATCH', headers: admin, body: JSON.stringify({ fields }),
  });
  assert.equal(response.status, 200);
}
const at = milliseconds => ({ timestampValue: new Date(milliseconds).toISOString() });
const MINUTE = 60_000;

// The same cases as the deletion marker test in functions/test/password-reset.test.js.
test('a deletion marker blocks writes until it expires, or for good without an expiry', async () => {
  const markers = {
    none: [null, 200],
    live: [{ deletedAt: at(Date.now()), expiresAt: at(Date.now() + 60 * MINUTE) }, 403],
    expired: [{ deletedAt: at(Date.now() - 121 * MINUTE), expiresAt: at(Date.now() - MINUTE) }, 200],
    'without expiresAt': [{ deletedAt: at(Date.now()) }, 403],
    'with an unusable expiresAt': [{ expiresAt: { integerValue: '1' } }, 403],
  };
  for (const [label, [marker, expected]] of Object.entries(markers)) {
    const user = await newProfile({ displayName: string('Sam') });
    const withPhoto = await newProfile();
    await expectStatus(withPhoto, [setPhoto(withPhoto, jpeg(10))], 200, 'photo');
    const aged = { fields: { ...await readAsAdmin(photoPath(withPhoto)), updatedAt: fixedTime } };
    assert.equal((await fetch(documents + photoPath(withPhoto),
      { method: 'PATCH', headers: admin, body: JSON.stringify(aged) })).status, 200);
    const fresh = await account();
    const freshWithName = await account();
    if (marker) for (const each of [user, withPhoto, fresh, freshWithName]) await setMarker(each, marker);

    await expectStatus(fresh, [createProfile(fresh)], expected, `${label}: create the profile`);
    await expectStatus(user, [updateProfile(user, { displayName: string('Samantha') })], expected, `${label}: update it`);
    await expectStatus(user, [setPhoto(user, jpeg(10))], expected, `${label}: add a photo`);
    await expectStatus(withPhoto, [setPhoto(withPhoto, jpeg(20))], expected, `${label}: replace the photo`);
    await expectStatus(user, claim(user, freshName()), expected, `${label}: claim a username`);
    const username = freshName();
    await expectStatus(freshWithName, [createProfile(freshWithName, { username: string(username) }),
      claimDoc(freshWithName, username)], expected, `${label}: create the profile with a username`);
    assert.equal(await readAsAdmin(claimPath(username)) === 404, expected === 403, label);
  }
});

// Emulated request times move on, so the edge is checked with markers that expire during the test.
test('writes open again once the marker expires', async () => {
  const user = await newProfile();
  const expiresAt = Date.now() + 1500;
  await setMarker(user, { deletedAt: at(expiresAt - 120 * MINUTE), expiresAt: at(expiresAt) });
  await expectStatus(user, [updateProfile(user, { displayName: string('Sam') })], 403, 'before');
  await new Promise(resolve => setTimeout(resolve, expiresAt - Date.now() + 50));
  await expectStatus(user, [updateProfile(user, { displayName: string('Sam') })], 200, 'after');
});

test('a marker leaves reads, photo removal and other accounts alone, and never allows deleting the account', async () => {
  const user = await newProfile({ displayName: string('Sam') });
  await expectStatus(user, [setPhoto(user, jpeg(10))], 200, 'photo');
  const username = freshName();
  await expectStatus(user, claim(user, username), 200, 'claim');
  await setMarker(user, { expiresAt: at(Date.now() + 60 * MINUTE) });
  assert.equal((await asUser(user, 'GET', home(user))).status, 200);
  assert.equal((await asUser(user, 'GET', photoPath(user))).status, 200);
  assert.equal((await asUser(user, 'GET', claimPath(username))).status, 200);
  assert.equal((await asUser(user, 'DELETE', home(user))).status, 403);
  assert.equal((await asUser(user, 'DELETE', claimPath(username))).status, 403);
  assert.equal((await asUser(user, 'DELETE', photoPath(user))).status, 200);
  const bystander = await newProfile();
  await expectStatus(bystander, claim(bystander, freshName()), 200, 'another account');
});

test('clients cannot read, list or write deletion markers, their own included', async () => {
  const user = await newProfile();
  const fields = { uid: string(user.localId), expiresAt: at(Date.now() - MINUTE) };
  await setMarker(user, fields);
  const path = `/deletions/${user.localId}`;
  for (const [who, client] of [['owner', user], ['other account', other], ['anonymous', guest], ['signed out', null]]) {
    const attempts = {
      get: asUser(client, 'GET', path),
      list: asUser(client, 'GET', '/deletions'),
      query: asUser(client, 'POST', ':runQuery', { structuredQuery: { from: [{ collectionId: 'deletions' }],
        where: { fieldFilter: { field: { fieldPath: 'uid' }, op: 'EQUAL', value: string(user.localId) } } } }),
      create: asUser(client, 'POST', `/deletions?documentId=${client?.localId ?? randomUUID()}x`, { fields }),
      update: asUser(client, 'PATCH', path, { fields }),
      delete: asUser(client, 'DELETE', path),
    };
    for (const [action, response] of Object.entries(attempts)) {
      assert.equal((await response).status, 403, `${who} ${action}`);
    }
  }
});

// The largest writes the app sends, with an expired marker, which takes the most document reads.
test('a full profile with a photo and a username still fits the limits on document reads', async () => {
  const user = await account();
  await setMarker(user, { expiresAt: at(Date.now() - MINUTE) });
  const username = freshName();
  await expectStatus(user, [
    createProfile(user, { displayName: string('Sam'), username: string(username), providerIDs: ints([8, 15, 384, 9]),
      genreIDs: ints([18, 35]), bio: string('Watches everything.') }, { stamped: ['createdAt', 'updatedAt', 'photoUpdatedAt'] }),
    claimDoc(user, username), setPhoto(user, jpeg(1000)),
  ], 200, 'everything at once');
});
