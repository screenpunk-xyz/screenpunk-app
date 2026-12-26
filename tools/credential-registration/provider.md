# Pair a read-only source

A source operator can support installed screens without giving an agent administrator access. The native device must be signed into the intended Cloud account for pairing. A saved connection can update trust locally without pairing. Compatible declarations use a single parameter-free HTTPS GET returning JSON, one origin and bearer authentication.

## Publish discovery

Serve an anonymous, nonredirecting GET at `/.well-known/screenpunk-provider` on the read origin. Return HTTP 200, `Content-Type: application/json`, no-store and at most 65,536 bytes. Generate a unique enrollment UUIDv4 and a separate random 32-byte capability per authorized source policy. Keep the unpadded base64url capability in source secret storage. Expose only its SHA-256 digest over the ASCII encoding. Never publish account or screen identifiers, private keys, read tokens or operator credentials.

```js
import { discoveryEntry } from './outbound-provider.mjs';
const document = {
  version: 1,
  providers: [discoveryEntry({
    serviceID: 'weather', readPath: '/status', enrollmentID: config.enrollmentID
  }, secrets.pollCapability)],
  previousCertificates: config.oldLeafDER.map(bytes => bytes.toString('base64'))
};
```

Use a single entry per exact service and path, up to 64 entries and 32 prior certificates. Empty arrays are valid. Discovery validates HTTPS host and validity and observes the live leaf. It conveys no authority. Provide both SHA-256 values independently to the person pairing the source.

## Pair and provision

1. Open the installed screen’s connection settings. Enter its HTTPS origin, choose **Check provider**, compare both digests with the operator’s values, and choose **Pair verified provider**. Pairing is limited to this device enrollment, installed revision, declaration and exact read for 24 hours. This fresh decision works after a previous setup proposal expires.
2. Use an independently preauthorized policy or share the displayed scope privately with the administrator. Compare it with the authorized account route, environment, device, screen revision, alias, declaration, service, method, origin, path, live leaf and enrollment ID. A Catalog install adds catalogScreenID, versionID, sourceRevisionID, packageDigest, screenID and declarationDigest under catalog. Never approve arbitrary jobs from the queue or use them to select management endpoints.
3. Choose **Set up connection**. The device keeps its new bearer in Keychain. Poll the approved relay using GET `/api/catalog-credential-provider/{accountRoute}/{enrollmentID}` and Authorization Bearer with the poll capability. Use normal HTTPS validation, no redirects, bounded timeouts and backoff. Process each item in registrations using [processAssignment](outbound-provider.mjs). POST its returned JSON to the same URL with `/{registrationID}` appended. This wire format uses camelCase. A registration lasts at most 15 minutes. The pending assignment includes a verifier. A removal has no verifier and must be processed even after expiration.
4. The example requires trusted local storage callbacks. Atomically enforce the deadline at installation, compare the complete scope and verifier on retry, refuse changed IDs or tombstones, and persist revocations across restarts, including for absent registrations. Bind the exact reviewed policy to the local record. On uncertainty retry safely or confirm a durable tombstone before reporting failed. Keep old queues available for cleanup after rotation. Enforce GET and exact path at the source and compare the digest of the presented token in constant time. Never accept the digest itself. Polling, serving reads, source administration and certificate issuance require distinct permissions.
5. After source readback, review the certificate in Settings and approve only the intended screen. Unpairing stops new setup. Delete the saved connection to start revocation. Keep polling through confirmed removal.

## Renew trust

Issue the new certificate under the source’s own authorized certificate management process. For continuity keep the same public key, extend the expiry, include the correct host SAN and publish the old leaf DER in previousCertificates. In Settings choose **Check provider** then **Use renewed certificate**. The device matches the saved SHA-256 pin to the old DER and compares public keys with the live TLS leaf. It preserves the bearer and prior screen decisions. A different key requires independent manual trust review. For an unpinned saved service compare the live fingerprint independently, then choose **Trust verified certificate** and reapprove the screen. No secret or pin needs to be typed. Never reuse a suspected compromised key.

Run `node --test tools/credential-registration/outbound-provider.test.mjs` from the repository root to exercise the example with synthetic data.

### Offline self-signed example

On a POSIX source host with Node 24, OpenSSL 3 and a trusted PATH, run the following as the key owner in a protected working directory. Use a self-signed non-CA server leaf with SANs and its dedicated unencrypted owner-only P-256 key. Use the issuer’s normal renewal process for CA-issued leaves. Only the local operator can issue certificates. Never expose this command as a web route.

```sh
node tools/credential-registration/renew-leaf.mjs current.pem server.key review-directory
```

The [example](renew-leaf.mjs) stages a 90-day candidate and previous.der in a new directory and prints the candidate fingerprint. It rejects a key change or non-extending expiry. Inspect the SANs, serverAuth usage, validity and fingerprint independently. Append previous.der to the discovery history, deploy candidate.pem through the server’s controlled certificate reload, and verify the served fingerprint before updating device trust. Preserve the prior file for rollback. Keep any new-registration policy’s live leaf fingerprint current. Retain old registration IDs and tombstone access. A read token or polling capability cannot trigger renewal.

Run `node --test tools/credential-registration/renew-leaf.test.mjs` for the offline synthetic issuance check.
