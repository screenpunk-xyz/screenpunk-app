// Example boundary for a source-controlled worker. All policy and storage
// callbacks come from the operator, never from the discovery document or job.
import { createHash } from 'node:crypto';
import { isDeepStrictEqual } from 'node:util';

const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/u;
const hex = /^[a-f0-9]{64}$/u;
const fields = ['version','accountRoute','relayOrigin','deviceID','screenID','screenRevision','alias',
  'serviceID','origin','readPath','declarationDigest'];
const sameKeys = (object, keys) => isDeepStrictEqual(Object.keys(object).sort(), [...keys].sort());
const check = condition => { if (!condition) throw Error('Provider policy or readback mismatch'); };

export function discoveryEntry({ serviceID, readPath, enrollmentID }, capability) {
  check(typeof capability === 'string' && capability.length === 43 &&
    Buffer.from(capability, 'base64url').toString('base64url') === capability && uuid.test(enrollmentID));
  return { serviceID, readPath, enrollmentID,
    providerCapabilityDigest: createHash('sha256').update(capability, 'ascii').digest('hex') };
}

export async function processAssignment(policy, job, store, now = Date.now()) {
  const {scope, status} = job;
  const expected = policy.scope;
  check(sameKeys(expected, fields) && expected.version === 1 && hex.test(expected.accountRoute) &&
    hex.test(expected.declarationDigest) && hex.test(policy.certificateFingerprint) &&
    fields.every(key => scope[key] === expected[key]) &&
    isDeepStrictEqual(job.catalog, policy.catalog) &&
    sameKeys(scope, [...fields, 'registrationID','requestID','operationID','inputDigest','expiresAt']) &&
    [scope.registrationID,scope.requestID,scope.operationID].every(id => typeof id === 'string' && uuid.test(id)) &&
    hex.test(scope.inputDigest) && Number.isSafeInteger(scope.expiresAt));
  const origin = expected.origin;
  if (status === 'removal_pending') {
    check(!Object.hasOwn(job,'verifier'));
    await store.tombstone(scope);
    check(isDeepStrictEqual(await store.read(scope.registrationID), { scope, revoked: true }));
    return {status:'removed', origin, tombstoneVerified:true};
  }
  check(status === 'pending' && scope.expiresAt > now && scope.expiresAt <= now + 900000 &&
    typeof job.verifier === 'string' && hex.test(job.verifier));
  const fingerprint = await store.liveLeafSHA256();
  check(fingerprint === policy.certificateFingerprint);
  await store.installUnlessRevoked(scope, job.verifier);
  check(isDeepStrictEqual(await store.read(scope.registrationID), { scope, verifier: job.verifier }) &&
    await store.liveLeafSHA256() === fingerprint);
  return {status:'registered', origin, fingerprint, verifierReadback:job.verifier};
}
