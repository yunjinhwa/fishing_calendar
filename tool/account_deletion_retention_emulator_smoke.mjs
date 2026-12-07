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

async function createMember(label) {
  const { localId: uid, idToken } = await authRequest('signUp', {
    email: `deletion-${label}-${Date.now()}@example.test`,
    password: 'LocalDeletionTest123',
    returnSecureToken: true,
  });
  return {
    uid, idToken,
    marker: `account_deletion_requests/${uid}`,
    web: `web_account_deletion_requests/${uid}`,
    markerFields: { ...webFields, uid: { stringValue: uid } },
    verify: { mode: 'verify', projectId, uid },
    purge: { mode: 'purge', projectId, uid },
  };
}

function submitWebRequest(member) {
  return request(`${database}:commit`, {
    method: 'POST',
    token: member.idToken,
    body: {
      writes: [{
        update: {
          name: `${documents}/${member.web}`,
          fields: { schemaVersion: webFields.schemaVersion, status: webFields.status },
        },
        updateTransforms: [{ fieldPath: 'requestedAt', setToServerValue: 'REQUEST_TIME' }],
        currentDocument: { exists: false },
      }],
    },
  });
}

async function readMarker(path) {
  const response = await adminRequest(path);
  assert.equal(response.status, 200);
  return (await response.json()).fields;
}

const member = await createMember('current');
const { uid, idToken, marker, web, markerFields, verify, purge } = member;
const record = `users/${uid}/records/leftover`;
const claim = `nickname_claims/${uid}`;

assert.equal((await adminRequest(marker, 'PATCH', markerFields)).status, 200);
assert.equal((await submitWebRequest(member)).status, 200,
  'Pending app deletion can still be followed by a web request.');
await assert.rejects(runRetention({ ...verify, apply: true }), /account still exists/);
assert.equal((await adminRequest(web)).status, 200);
await authRequest('delete', { idToken });

assert.equal((await adminRequest(record, 'PATCH', {})).status, 200);
await assert.rejects(runRetention(verify), /data remains in records/);
assert.equal((await adminRequest(record, 'DELETE')).status, 200);
assert.equal((await adminRequest(claim, 'PATCH', { uid: markerFields.uid })).status, 200);
await assert.rejects(runRetention(verify), /data remains in nickname_claims/);
assert.equal((await adminRequest(claim, 'DELETE')).status, 200);

assert.equal((await runRetention(verify)).outcome, 'eligible');
assert.equal((await readMarker(marker)).status.stringValue, 'REQUESTED');
assert.equal((await adminRequest(web)).status, 200);

await assert.rejects(runRetention({
  ...verify,
  apply: true,
  fetchImplementation: async (url, init) => {
    if (url === `${database}:commit`) {
      const revised = { ...webFields, requestedAt: minutesAgo(170) };
      assert.equal((await adminRequest(web, 'PATCH', revised)).status, 200);
    }
    return fetch(url, init);
  },
}), /Firestore commit failed/);
assert.equal((await readMarker(marker)).status.stringValue, 'REQUESTED',
  'A concurrent web request edit must abort the whole finalization.');
assert.equal((await adminRequest(web)).status, 200);

assert.equal((await runRetention({ ...verify, apply: true })).outcome, 'verified');
const compact = await readMarker(marker);
assert.deepEqual(Object.keys(compact).sort(), ['completedAt', 'schemaVersion', 'status']);
assert.equal(compact.schemaVersion.integerValue, '2');
assert.equal(compact.status.stringValue, 'COMPLETED');
assert.ok(Date.parse(compact.completedAt.timestampValue) >= Date.parse(markerFields.requestedAt.timestampValue));
assert.equal((await adminRequest(web)).status, 404, 'Completed web intake must be removed immediately.');
assert.equal((await runRetention({ ...verify, apply: true })).outcome, 'already-verified');
assert.deepEqual(await readMarker(marker), compact, 'Verifying again must preserve the completion time.');
await assert.rejects(runRetention({ ...purge, apply: true }), /65-minute session guard/);

// Age the fixture to exercise the cutoff independently of Auth token expiry.
assert.equal((await adminRequest(marker, 'PATCH', {
  ...compact,
  completedAt: minutesAgo(64),
})).status, 200);
await assert.rejects(runRetention({ ...purge, apply: true }), /65-minute session guard/);
assert.equal((await adminRequest(marker, 'PATCH', {
  ...compact,
  completedAt: minutesAgo(120),
})).status, 200);
assert.equal((await runRetention(purge)).outcome, 'eligible');
assert.equal((await readMarker(marker)).status.stringValue, 'COMPLETED');

await assert.rejects(runRetention({
  ...purge,
  apply: true,
  fetchImplementation: async (url, init) => {
    if (url === `${database}:commit`) {
      assert.equal((await adminRequest(web, 'PATCH', webFields)).status, 200);
    }
    return fetch(url, init);
  },
}), /Firestore commit failed/);
assert.equal((await readMarker(marker)).status.stringValue, 'COMPLETED',
  'A newly found web request must abort a purge that observed no request.');
assert.equal((await adminRequest(web)).status, 200);
assert.equal((await runRetention({ ...purge, apply: true })).outcome, 'purged');
assert.equal((await adminRequest(marker)).status, 404);
assert.equal((await adminRequest(web)).status, 404);

const legacy = await createMember('legacy');
assert.equal((await adminRequest(legacy.marker, 'PATCH', {
  ...legacy.markerFields,
  status: { stringValue: 'COMPLETED' },
  completedAt: minutesAgo(70),
})).status, 200);
assert.equal((await submitWebRequest(legacy)).status, 403,
  'Completed deletion blocks new intake for the same UID.');
const previousCompletion = (await readMarker(legacy.marker)).completedAt;
assert.equal((await adminRequest(legacy.web, 'PATCH', webFields)).status, 200);
await authRequest('delete', { idToken: legacy.idToken });
assert.equal((await runRetention(legacy.purge)).outcome, 'eligible',
  'An existing v1 completed marker must still be eligible for purge.');
await runRetention({ ...legacy.verify, apply: true });
const migrated = await readMarker(legacy.marker);
assert.deepEqual(Object.keys(migrated).sort(), ['completedAt', 'schemaVersion', 'status']);
assert.equal(migrated.schemaVersion.integerValue, '2');
assert.deepEqual(migrated.completedAt, previousCompletion,
  'Legacy marker migration must preserve its original completion time.');
assert.equal((await adminRequest(legacy.web)).status, 404);
assert.equal((await runRetention({ ...legacy.purge, apply: true })).outcome, 'purged');
assert.equal((await adminRequest(legacy.marker)).status, 404);

console.log('Account deletion verification and purge passed on local Firebase emulators.');
