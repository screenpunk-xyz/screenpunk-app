// Offline example for a POSIX source operator using Node 24 and OpenSSL 3.
// No network listener, relay capability, device bearer or service restart.
import { constants, openSync, closeSync, fstatSync, readFileSync, mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { randomBytes, X509Certificate } from 'node:crypto';
import { spawnSync } from 'node:child_process';

function requireValid(ok) {
  if (!ok) throw Error('Refusing renewal. Check the existing leaf, owner-only key, SAN and expiry.');
}

export function prepareRenewal(leafPath, keyPath, destination) {
  const old = new X509Certificate(readFileSync(leafPath));
  requireValid(!old.ca && old.subjectAltName && old.subject === old.issuer && old.verify(old.publicKey));
  const key = openSync(keyPath, constants.O_RDONLY | constants.O_NOFOLLOW);
  let output;
  try {
    const stat = fstatSync(key);
    requireValid(stat.isFile() && stat.uid === process.geteuid() && (stat.mode & 0o077) === 0 && stat.nlink === 1);
    // Pass the open key on a dedicated descriptor. Preserve reviewed extensions
    // from the prior self-signed leaf. No request can choose a host or new SAN.
    const result = spawnSync('openssl', ['x509', '-signkey', '/dev/fd/3', '-days', '90', '-sha256',
      '-set_serial', '0x01' + randomBytes(18).toString('hex')], {
      input: old.toString(), stdio: ['pipe','pipe','pipe',key], timeout: 10000, maxBuffer: 65536
    });
    requireValid(result.status === 0);
    output = result.stdout;
  } finally { closeSync(key); }
  const next = new X509Certificate(output);
  requireValid(!next.ca && next.subject === old.subject && next.issuer === old.issuer &&
    next.subjectAltName === old.subjectAltName && next.publicKey.equals(old.publicKey) &&
    next.verify(old.publicKey) && next.validToDate > old.validToDate &&
    next.validFromDate <= new Date() && next.validToDate > new Date());
  mkdirSync(destination, {mode:0o700});
  writeFileSync(join(destination,'candidate.pem'), next.toString(), {flag:'wx',mode:0o600});
  writeFileSync(join(destination,'previous.der'), old.raw, {flag:'wx',mode:0o600});
  return next.fingerprint256.replaceAll(':','').toLowerCase();
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (process.argv.length !== 5) throw Error('Expected current.pem owner-only.key new-directory');
  console.log(prepareRenewal(...process.argv.slice(2)));
}
