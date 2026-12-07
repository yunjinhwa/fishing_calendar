import { pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';

const sessionGuardMinutes = 65;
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
  mode, projectId, uid, apply = false,
  env = process.env, fetchImplementation = globalThis.fetch,
}) {
  if (!['verify', 'purge'].includes(mode) || !projectPattern.test(projectId ?? '') ||
      !uidPattern.test(uid ?? '') || typeof apply !== 'boolean') {
    throw new Error('Provide verify or purge, a valid project ID, and one target UID.');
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
  const version = fields?.schemaVersion?.integerValue;
  const legacy = version === '1' && fields?.uid?.stringValue === uid;
  const compact = version === '2' && status === 'COMPLETED' &&
    Object.keys(fields).length === 3;
  if ((!legacy && !compact) || !['REQUESTED', 'COMPLETED'].includes(status)) {
    throw new Error('A valid account deletion marker is required.');
  }
  const requestedAt = legacy ? timestamp(fields.requestedAt?.timestampValue) : null;
  const completedAt = fields.completedAt?.timestampValue;
  let purgeAvailableAt;
  if (status === 'COMPLETED') {
    const completedTime = timestamp(completedAt);
    if ((requestedAt !== null && completedTime < requestedAt) || completedTime > readTime) {
      throw new Error('The completion timestamp is inconsistent with Firestore.');
    }
    purgeAvailableAt = new Date(completedTime + sessionGuardMinutes * 60_000).toISOString();
  } else if (completedAt !== undefined) {
    throw new Error('A pending marker cannot have a completion timestamp.');
  }
  if (mode === 'purge') {
    if (!purgeAvailableAt) throw new Error('Verify deletion before purging the marker.');
    if (readTime < timestamp(purgeAvailableAt)) {
      throw new Error(`The ${sessionGuardMinutes}-minute session guard ends at ${purgeAvailableAt}.`);
    }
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

  const timing = completedAt ? { completedAt, purgeAvailableAt } : {};
  if (mode === 'verify' && compact && !web) {
    return { outcome: 'already-verified', ...timing };
  }
  if (!apply) return { outcome: 'eligible', mode, ...timing };

  const markerPrecondition = { updateTime: marker.updateTime };
  const markerWrite = mode === 'verify'
    ? {
        update: {
          name: markerName,
          fields: {
            schemaVersion: { integerValue: '2' },
            status: { stringValue: 'COMPLETED' },
            ...(completedAt ? { completedAt: { timestampValue: completedAt } } : {}),
          },
        },
        ...(completedAt ? {} : {
          updateTransforms: [{ fieldPath: 'completedAt', setToServerValue: 'REQUEST_TIME' }],
        }),
        currentDocument: markerPrecondition,
      }
    : { delete: markerName, currentDocument: markerPrecondition };
  // An intake created after inspection must not be silently deleted or left
  // behind when an otherwise successful finalization makes it unreachable.
  const webDelete = {
    delete: webName,
    currentDocument: web ? { updateTime: web.updateTime } : { exists: false },
  };
  const commit = await request(
    `${firestore}:commit`,
    { writes: [markerWrite, webDelete] },
    'Firestore commit',
  );
  timestamp(commit?.commitTime);
  return { outcome: mode === 'verify' ? 'verified' : 'purged', commitTime: commit.commitTime };
}

async function main() {
  const { positionals, values } = parseArgs({
    allowPositionals: true,
    options: {
      project: { type: 'string' },
      uid: { type: 'string' },
      apply: { type: 'boolean', default: false },
    },
  });
  if (positionals.length !== 1) throw new Error('Provide exactly one command: verify or purge.');
  console.log(JSON.stringify(await runRetention({
    mode: positionals[0],
    projectId: values.project,
    uid: values.uid,
    apply: values.apply,
  })));
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch(error => {
    // Parse errors can contain arbitrary command arguments. Keep them out of logs.
    console.error(error.code?.startsWith('ERR_PARSE_ARGS') ? 'Invalid command options.' : error.message);
    process.exitCode = 1;
  });
}
