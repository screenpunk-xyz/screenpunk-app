#if canImport(Security)
import Foundation
import ScreenpunkCore
@testable import ScreenpunkApple
import Security

extension TLSIdentity {
    // Test peers live only for this process. A headless test must never require
    // an unlocked login Keychain or leave a private key and certificate there.
    static func make(role: PairingRole, commonName: String) throws -> TLSIdentityMaterial {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: false]
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
              let publicKey = SecKeyCopyPublicKey(key),
              let point = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?
        else { throw TransferFailure.validationFailed }
        let der = try SelfSignedCertificate.make(
            commonName: "\(commonName).\(UUID().uuidString)",
            publicPoint: [UInt8](point),
            privateKey: key
        )
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let identity = SecIdentityCreate(nil, certificate, key)
        else { throw TransferFailure.validationFailed }
        return TLSIdentityMaterial(identity: identity, pin: PeerPin.sha256(point), role: role)
    }
}
#endif
