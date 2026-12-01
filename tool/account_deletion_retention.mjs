import { pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';

const minimumMinutes = 65;
const projectPattern = /^[a-z][a-z0-9-]{4,28}[a-z0-9]$/;
const uidPattern = /^[A-Za-z0-9_-]{1,128}$/;

function emulatorOrigin(value) {
  if (typeof value !== 'string' || !/^(?:localhost|127\.0\.0\.1|\[::1\]):[0-9]+$/.test(value)) {
    throw new Error('Use a loopback address and port for both Firebase emulators.');
  }
  const url = new URL(`http://${value}`);
  return url.origin;
}

function operatorConfig(projectId, env) {
  if (env.FIRESTORE_EMULATOR_HOST || env.FIREBASE_AUTH_EMULATOR_HOST) {
    if (!projectId.startsWith('demo-')) throw new Error('Use a demo project for emulators.');
    return {
      auth: `${emulatorOrigin(env.FIREBASE_AUTH_EMULATOR_HOST)}/identitytoolkit.googleapis.com`,
      firestore: emulatorOrigin(env.FIRESTORE_EMULATOR_HOST),
      token: 'owner',
    };
  }
  if (projectId.startsWith('demo-')) throw new Error('Start both Firebase emulators for a demo project.');
  const token = env.GOOGLE_OAUTH_ACCESS_TOKEN?.trim();
  if (!token || /\s/.test(token)) throw new Error('Set GOOGLE_OAUTH_ACCESS_TOKEN in the current terminal.');
  return {
    auth: 'https://identitytoolkit.googleapis.com',
    firestore: 'https://firestore.googleapis.com',
    token,
  };
}

function timestamp(value) {
  const time = Date.parse(typeof value === 'string' ? value : '');
  if (!Number.isFinite(time)) throw new Error('Missing or invalid Firestore timestamp.');
  return time;
}

function readRows(value) {
  if (!Array.isArray(value) || value.length === 0) {
    throw new Error('Unexpected Firestore read response.');
  }
  return value;
}

export async function runRetention({
  mode, projectId, uid, apply = false, retainMinutes,
  env = process.env, fetchImplementation = globalThis.fetch,
}) {
  if (!['verify', 'purge'].includes(mode) || !projectPattern.test(projectId ?? '') ||
      !uidPattern.test(uid ?? '') || typeof apply !== 'boolean') {
    throw new Error('Provide verify or purge, a valid project ID, and one target UID.');
  }
  if (mode === 'purge' && (!Number.isSafeInteger(retainMinutes) ||
      retainMinutes < minimumMinutes || !Number.isSafeInteger(retainMinutes * 60_000))) {
    throw new Error(`Specify an approved retention period of at least ${minimumMinutes} minutes.`);
  }
  if (mode === 'verify' && retainMinutes !== undefined) {
    throw new Error('Set a retention period only for purge.');
  }
  const configuration = operatorConfig(projectId, env);
  const documents = `projects/${projectId}/databases/(default)/documents`;
  const firestore = `${configuration.firestore}/v1/${documents}`;
  const markerName = `${documents}/account_deletion_requests/${uid}`;
  const webName = `${documents}/web_account_deletion_requests/${uid}`;
  const userDocs = [
    `users/${uid}`, `user_profiles/${uid}`, `plan_entitlements/${uid}`,
  ].map(path => `${documents}/${path}`);

  async function request(url, body, operation) {
    let response;
    try {
      response = await fetchImplementation(url, {
        method: 'POST',
        headers: {
          Authorization: `Bearer ${configuration.token}`,
          'Content-Type': 'application/json',
        },
        body: JSON.stringify(body),
        redirect: 'error',
        signal: AbortSignal.timeout(15000),
      });
    } catch {
      throw new Error(`${operation} could not be confirmed. No further writes were attempted.`);
    }
    if (!response.ok) throw new Error(`${operation} failed (HTTP ${response.status}).`);
    try {
      return await response.json();
    } catch {
      throw new Error(`${operation} returned invalid JSON.`);
    }
  }

  async function assertAuthDeleted() {
    const data = await request(
      `${configuration.auth}/v1/projects/${projectId}/accounts:lookup`,
      { localId: [uid] },
      'Firebase Auth lookup',
    );
    if (!data || typeof data !== 'object' || Array.isArray(data) ||
        'error' in data || ('users' in data && !Array.isArray(data.users))) {
      throw new Error('Unexpected Firebase Auth lookup response.');
    }
    if ((data.users?.length ?? 0) !== 0) throw new Error('The Firebase Auth account still exists.');
  }

  async function inspectDocuments() {
    const names = [markerName, webName, ...userDocs];
    const rows = readRows(await request(`${firestore}:batchGet`, { documents: names }, 'Firestore inspection'));
    const revisions = new Map();
    let readTime = Infinity;
    for (const row of rows) {
      const found = row.found;
      const name = found?.name ?? row.missing;
      if (Boolean(found) === Boolean(row.missing) || !names.includes(name) || revisions.has(name)) {
        throw new Error('Unexpected Firestore document in verification.');
      }
      if (found) timestamp(found.updateTime);
      readTime = Math.min(readTime, timestamp(row.readTime));
      revisions.set(name, found ?? null);
    }
    if (revisions.size !== names.length) throw new Error('Incomplete Firestore verification.');
    if (userDocs.some(name => revisions.get(name) !== null)) {
      throw new Error('Account data remains in Firestore.');
    }
    return { marker: revisions.get(markerName), web: revisions.get(webName), readTime };
  }

  async function assertCollectionEmpty(path, collectionId, where) {
    const rows = readRows(await request(
      `${firestore}${path}:runQuery`,
      { structuredQuery: { from: [{ collectionId }], limit: 1, ...(where ? { where } : {}) } },
      `Firestore ${collectionId} check`,
    ));
    for (const row of rows) {
      if ('document' in row) throw new Error(`Account data remains in ${collectionId}.`);
      timestamp(row.readTime);
    }
  }

  const { marker, web, readTime } = await inspectDocuments();
  const fields = marker?.fields;
  const status = fields?.status?.stringValue;
  if (fields?.uid?.stringValue !== uid || fields?.schemaVersion?.integerValue !== '1' ||
      !['REQUESTED', 'COMPLETED'].includes(status)) {
    throw new Error('A valid account deletion marker is required.');
  }
  const requestedAt = timestamp(fields.requestedAt?.timestampValue);
  const completedAt = fields.completedAt?.timestampValue;
  if (status === 'COMPLETED') {
    const completedTime = timestamp(completedAt);
    if (completedTime < requestedAt || completedTime > readTime) {
      throw new Error('The completion timestamp is inconsistent with Firestore.');
    }
  } else if (completedAt !== undefined) {
    throw new Error('A pending marker cannot have a completion timestamp.');
  }
  if (mode === 'purge' && (status !== 'COMPLETED' ||
      readTime - timestamp(completedAt) < retainMinutes * 60_000)) {
    throw new Error('The verified completion and retention period must be satisfied before purge.');
  }

  const parent = `/users/${uid}`;
  await Promise.all([
    assertCollectionEmpty(parent, 'records'),
    assertCollectionEmpty(parent, 'sync_receipts'),
    assertCollectionEmpty('', 'nickname_claims', {
      fieldFilter: { field: { fieldPath: 'uid' }, op: 'EQUAL', value: { stringValue: uid } },
    }),
  ]);
  await assertAuthDeleted();

  if (mode === 'verify' && status === 'COMPLETED') {
    return { outcome: 'already-verified', completedAt };
  }
  if (!apply) return { outcome: 'eligible', mode, ...(completedAt ? { completedAt } : {}) };

  const writes = mode === 'verify'
    ? [{
        update: { name: markerName, fields: { status: { stringValue: 'COMPLETED' } } },
        updateMask: { fieldPaths: ['status'] },
        updateTransforms: [{ fieldPath: 'completedAt', setToServerValue: 'REQUEST_TIME' }],
        currentDocument: { updateTime: marker.updateTime },
      }]
    : [marker, web].filter(Boolean).map(document => ({
        delete: document.name,
        currentDocument: { updateTime: document.updateTime },
      }));
  const commit = await request(`${firestore}:commit`, { writes }, 'Firestore commit');
  timestamp(commit?.commitTime);
  return { outcome: mode === 'verify' ? 'verified' : 'purged', commitTime: commit.commitTime };
}

async function main() {
  const { positionals, values } = parseArgs({
    allowPositionals: true,
    options: {
      project: { type: 'string' },
      uid: { type: 'string' },
      'retain-minutes': { type: 'string' },
      apply: { type: 'boolean', default: false },
    },
  });
  if (positionals.length !== 1) throw new Error('Provide exactly one command: verify or purge.');
  const retention = values['retain-minutes'];
  if (retention !== undefined && !/^\d+$/.test(retention)) {
    throw new Error('Use a whole number for --retain-minutes.');
  }
  console.log(JSON.stringify(await runRetention({
    mode: positionals[0],
    projectId: values.project,
    uid: values.uid,
    apply: values.apply,
    retainMinutes: retention === undefined ? undefined : Number(retention),
  })));
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch(error => {
    // Parse errors can contain arbitrary command arguments. Keep them out of logs.
    console.error(error.code?.startsWith('ERR_PARSE_ARGS') ? 'Invalid command options.' : error.message);
    process.exitCode = 1;
  });
}
