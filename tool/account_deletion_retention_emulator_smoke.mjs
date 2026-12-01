import assert from 'node:assert/strict';
import { runRetention } from './account_deletion_retention.mjs';

const projectId = process.env.GCLOUD_PROJECT;
assert.match(projectId ?? '', /^demo-[a-z0-9-]+$/);

function emulatorOrigin(variable) {
  const address = process.env[variable];
  assert.match(address ?? '', /^(?:localhost|127\.0\.0\.1|\[::1\]):[0-9]+$/);
  return new URL(`http://${address}`).origin;
}

const auth = emulatorOrigin('FIREBASE_AUTH_EMULATOR_HOST');
const firestore = emulatorOrigin('FIRESTORE_EMULATOR_HOST');
const documents = `projects/${projectId}/databases/(default)/documents`;
const database = `${firestore}/v1/${documents}`;
const key = `AIza${'a'.repeat(35)}`;

async function request(url, { method = 'GET', body, token } = {}) {
  return fetch(url, {
    method,
    headers: {
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      ...(body ? { 'Content-Type': 'application/json' } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
    redirect: 'error',
    signal: AbortSignal.timeout(10000),
  });
}

async function authRequest(action, body) {
  const response = await request(
    `${auth}/identitytoolkit.googleapis.com/v1/accounts:${action}?key=${key}`,
    { method: 'POST', body },
  );
  assert.equal(response.status, 200, `Local Auth ${action} failed.`);
  return response.json();
}

const { localId: uid, idToken } = await authRequest('signUp', {
  email: `delete-retention-${Date.now()}@example.test`,
  password: 'LocalDeletionTest123',
  returnSecureToken: true,
});
const marker = `account_deletion_requests/${uid}`;
const web = `web_account_deletion_requests/${uid}`;
const record = `users/${uid}/records/leftover`;
const claim = `nickname_claims/${uid}`;
const verify = { mode: 'verify', projectId, uid };
const purge = { ...verify, mode: 'purge', retainMinutes: 65 };

async function adminRequest(path, method = 'GET', fields) {
  return request(`${database}/${path}`, {
    token: 'owner',
    method,
    body: fields ? { fields } : undefined,
  });
}

function minutesAgo(minutes) {
  return { timestampValue: new Date(Date.now() - minutes * 60000).toISOString() };
}

const webFields = {
  schemaVersion: { integerValue: '1' },
  status: { stringValue: 'REQUESTED' },
  requestedAt: minutesAgo(180),
};
const markerFields = { ...webFields, uid: { stringValue: uid } };

assert.equal((await adminRequest(marker, 'PATCH', markerFields)).status, 200);
const intake = await request(`${database}:commit`, {
  method: 'POST',
  token: idToken,
  body: {
    writes: [{
      update: {
        name: `${documents}/${web}`,
        fields: { schemaVersion: webFields.schemaVersion, status: webFields.status },
      },
      updateTransforms: [{ fieldPath: 'requestedAt', setToServerValue: 'REQUEST_TIME' }],
      currentDocument: { exists: false },
    }],
  },
});
assert.equal(intake.status, 200, 'App deletion can still be followed by a web request.');
await assert.rejects(runRetention({ ...verify, apply: true }), /account still exists/);
await authRequest('delete', { idToken });

assert.equal((await adminRequest(record, 'PATCH', {})).status, 200);
await assert.rejects(runRetention(verify), /data remains in records/);
assert.equal((await adminRequest(record, 'DELETE')).status, 200);
assert.equal((await adminRequest(claim, 'PATCH', { uid: markerFields.uid })).status, 200);
await assert.rejects(runRetention(verify), /data remains in nickname_claims/);
assert.equal((await adminRequest(claim, 'DELETE')).status, 200);

async function markerStatus() {
  const response = await adminRequest(marker);
  assert.equal(response.status, 200);
  return (await response.json()).fields.status.stringValue;
}

assert.equal((await runRetention(verify)).outcome, 'eligible');
assert.equal(await markerStatus(), 'REQUESTED', 'Verification preview must be read-only.');
assert.equal((await runRetention({ ...verify, apply: true })).outcome, 'verified');
assert.equal(await markerStatus(), 'COMPLETED');
assert.equal((await runRetention({ ...verify, apply: true })).outcome, 'already-verified');
await assert.rejects(runRetention({ ...purge, retainMinutes: 64 }), /at least 65 minutes/);
await assert.rejects(runRetention({ ...purge, apply: true }), /retention period/);

// Simulate elapsed time by editing the local fixture, independent of Auth expiry.
assert.equal((await adminRequest(marker, 'PATCH', {
  ...markerFields,
  status: { stringValue: 'COMPLETED' },
  completedAt: minutesAgo(120),
})).status, 200);
assert.equal((await runRetention(purge)).outcome, 'eligible');
assert.equal(await markerStatus(), 'COMPLETED', 'Purge preview must be read-only.');
assert.equal((await adminRequest(web)).status, 200);

await assert.rejects(runRetention({
  ...purge,
  apply: true,
  fetchImplementation: async (url, init) => {
    if (url === `${database}:commit`) {
      const revised = { ...webFields, requestedAt: minutesAgo(170) };
      assert.equal((await adminRequest(web, 'PATCH', revised)).status, 200);
    }
    return fetch(url, init);
  },
}), /Firestore commit failed/);
assert.equal(await markerStatus(), 'COMPLETED', 'A concurrent edit must abort the whole purge.');
assert.equal((await adminRequest(web)).status, 200);
assert.equal((await runRetention({ ...purge, apply: true })).outcome, 'purged');
assert.equal((await adminRequest(marker)).status, 404);
assert.equal((await adminRequest(web)).status, 404);

console.log('Account deletion verification and purge passed on local Firebase emulators.');
