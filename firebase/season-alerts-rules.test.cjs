// Run with firebase emulators:exec --only auth,firestore --project demo-bingeable 'node firebase/season-alerts-rules.test.cjs'
const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const { test } = require('node:test');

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
const admin = { Authorization: 'Bearer owner' };

async function signUp(body) {
  const response = await fetch(`${auth}/identitytoolkit.googleapis.com/v1/accounts:signUp?key=emulator`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ ...body, returnSecureToken: true }),
  });
  assert.equal(response.status, 200);
  return response.json();
}

function send(method, path, headers, body) {
  return fetch(documents + path, {
    method,
    headers: { 'Content-Type': 'application/json', ...headers },
    body: body && JSON.stringify(body),
  });
}

test('clients cannot read, list or write phone records, followed shows, their limits and schedule or the alerts switch', async () => {
  const account = await signUp({ email: `qa-${randomUUID()}@example.test`, password: randomUUID() });
  const guest = await signUp({});
  const bearer = user => ({ Authorization: `Bearer ${user.idToken}` });
  const callers = { 'signed out': {}, guest: bearer(guest), account: bearer(account) };
  // Naming the account in a record grants nothing either.
  const record = { fields: { uid: { stringValue: account.localId }, showID: { integerValue: '1396' }, enabled: { booleanValue: true } } };
  const phone = 'a'.repeat(64);
  for (const [collection, id] of [['alertShows', '1396'], ['catalogJobs', 'seasonAlerts'], ['config', 'seasonAlerts'],
    ['alertDevices', phone], ['alertUsedKeys', phone], ['alertLimits', 'owner-' + phone]]) {
    const path = `/${collection}/${id}`;
    assert.equal((await send('PATCH', path, admin, record)).status, 200);
    for (const [caller, headers] of Object.entries(callers)) {
      const attempts = {
        get: send('GET', path, headers),
        list: send('GET', `/${collection}`, headers),
        query: send('POST', ':runQuery', headers, { structuredQuery: {
          from: [{ collectionId: collection }],
          where: { fieldFilter: { field: { fieldPath: 'uid' }, op: 'EQUAL', value: { stringValue: account.localId } } },
        } }),
        create: send('POST', `/${collection}?documentId=${randomUUID()}`, headers, record),
        update: send('PATCH', path, headers, record),
        delete: send('DELETE', path, headers),
      };
      for (const [action, response] of Object.entries(attempts)) {
        assert.equal((await response).status, 403, `${caller} ${action} ${collection}`);
      }
    }
    assert.equal((await send('DELETE', path, admin)).status, 200);
  }
});
