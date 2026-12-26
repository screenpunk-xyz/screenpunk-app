import { test } from 'node:test';
import assert from 'node:assert/strict';
import { randomBytes, randomUUID } from 'node:crypto';
import { discoveryEntry, processAssignment } from './outbound-provider.mjs';

test('public discovery, exact assignment, expiry and durable revocation boundary', async () => {
  const scope = {version:1,accountRoute:'a'.repeat(64),relayOrigin:'https://relay.example',deviceID:'device',screenID:'screen',
    screenRevision:'current',alias:'weather',serviceID:'weather',origin:'https://weather.example',
    readPath:'/status',declarationDigest:'d'.repeat(64)};
  const policy = {scope,enrollmentID:randomUUID(),certificateFingerprint:'c'.repeat(64)};
  const capability = randomBytes(32).toString('base64url');
  const entry = discoveryEntry({...scope,enrollmentID:policy.enrollmentID},capability);
  assert.deepEqual(Object.keys(entry),['serviceID','readPath','enrollmentID','providerCapabilityDigest']);
  assert.ok(!JSON.stringify(entry).includes(capability));
  const job = {status:'pending',verifier:'b'.repeat(64),scope:{...scope,registrationID:randomUUID(),
    requestID:randomUUID(),operationID:randomUUID(),inputDigest:'e'.repeat(64),expiresAt:100}};
  let record;
  const store = {liveLeafSHA256:()=>policy.certificateFingerprint,read:()=>record,
    installUnlessRevoked(scope,verifier){ assert.ok(!record?.revoked); record={scope,verifier}; },
    tombstone(scope){ record={scope,revoked:true}; }};
  for (const key of Object.keys(scope))
    await assert.rejects(processAssignment(policy,{...job,scope:{...job.scope,[key]:'changed'}},store,10));
  await assert.rejects(processAssignment(policy,{...job,catalog:{}},store,10));
  await assert.rejects(processAssignment(policy,job,store,100));
  await assert.rejects(processAssignment(policy,job,{...store,liveLeafSHA256:()=> 'f'.repeat(64)},10));
  assert.equal(record,undefined);
  assert.equal((await processAssignment(policy,job,store,10)).verifierReadback,job.verifier);
  const removal = {status:'removal_pending',scope:job.scope};
  assert.equal((await processAssignment(policy,removal,store,101)).tombstoneVerified,true);
  await assert.rejects(processAssignment(policy,job,store,10));
});
