import { test } from 'node:test';
import assert from 'node:assert/strict';
import { X509Certificate } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { prepareRenewal } from './renew-leaf.mjs';

test('offline same-key candidate retains SAN, rejects key substitution and never overwrites', () => {
  const dir = mkdtempSync(join(tmpdir(),'screenpunk-renew-'));
  try {
    const key = join(dir,'key'), other = join(dir,'other'), leaf = join(dir,'leaf'), output = join(dir,'output');
    for (const path of [key,other]) writeFileSync(path, execFileSync('openssl',
      ['genpkey','-algorithm','EC','-pkeyopt','ec_paramgen_curve:P-256']), {mode:0o600});
    execFileSync('openssl',['req','-new','-x509','-key',key,'-days','1','-subj','/CN=weather.example',
      '-addext','subjectAltName=DNS:weather.example,IP:192.0.2.10','-addext','basicConstraints=critical,CA:FALSE',
      '-addext','extendedKeyUsage=serverAuth','-out',leaf]);
    const old = new X509Certificate(readFileSync(leaf));
    assert.throws(()=>prepareRenewal(leaf,other,output));
    chmodSync(key,0o644);
    assert.throws(()=>prepareRenewal(leaf,key,output));
    chmodSync(key,0o600);
    const fingerprint = prepareRenewal(leaf,key,output);
    const next = new X509Certificate(readFileSync(join(output,'candidate.pem')));
    assert.equal(fingerprint,next.fingerprint256.replaceAll(':','').toLowerCase());
    assert.equal(next.checkIP('192.0.2.10'),'192.0.2.10');
    assert.equal(next.checkHost('weather.example'),'weather.example');
    assert.ok(next.publicKey.equals(old.publicKey) && next.validToDate > old.validToDate);
    assert.deepEqual(readFileSync(join(output,'previous.der')),old.raw);
    assert.throws(()=>prepareRenewal(leaf,key,output));
    assert.deepEqual(new X509Certificate(readFileSync(leaf)).raw,old.raw);
  } finally { rmSync(dir,{recursive:true,force:true}); }
});
