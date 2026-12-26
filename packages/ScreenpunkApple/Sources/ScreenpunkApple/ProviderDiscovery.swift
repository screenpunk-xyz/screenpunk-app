import Foundation
import ScreenpunkCore
import Security
import X509

/// An observation is never a trust decision. Only Settings can apply it.
public struct ProviderDiscovery: Sendable {
    public struct Offer: Decodable, Sendable {
        public let serviceID: String
        public let readPath: String
        public let enrollmentID: String
        public let providerCapabilityDigest: String
    }
    private struct Document: Decodable {
        let version: Int
        let providers: [Offer]
        let previousCertificates: [Data]
    }
    public let pin: ReviewedCertificatePin
    public let offer: Offer?
    private let leaf: Data
    private let history: [Data]
    private let observed = Date()

    public var current: Bool { (0..<300).contains(Date().timeIntervalSince(observed)) }

    init(origin: String, leaf: Data, document: Data, serviceID: String, readPath: String) throws {
        let body = try JSONDecoder().decode(Document.self, from: document)
        let matches = body.providers.filter { $0.serviceID == serviceID && $0.readPath == readPath }
        guard body.version == 1, matches.count <= 1, body.providers.count <= 64,
              body.previousCertificates.count <= 32 else { throw ConnectionFailure.validationFailed }
        if let match = matches.first {
            guard UUID(uuidString: match.enrollmentID)?.uuidString.lowercased() == match.enrollmentID,
                  match.providerCapabilityDigest.utf8.count == 64,
                  match.providerCapabilityDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw ConnectionFailure.validationFailed }
        }
        self.leaf = leaf
        history = body.previousCertificates
        offer = matches.first
        pin = try ReviewedCertificatePin(origin: origin, fingerprint: AuthoringContract.contentDigest(leaf))
    }

    public func continuesTrust(_ previous: ReviewedCertificatePin) -> Bool {
        guard previous.origin == pin.origin, previous != pin,
              let old = history.first(where: { AuthoringContract.contentDigest($0) == previous.fingerprint }),
              let prior = try? Certificate(derEncoded: Array(old)),
              let next = try? Certificate(derEncoded: Array(leaf)) else { return false }
        return prior.publicKey == next.publicKey && prior.notValidAfter < next.notValidAfter
    }

    public static func inspect(server: String, serviceID: String, readPath: String) async throws -> Self {
        let origin = try CredentialRegistrationContext.canonicalHTTPSOrigin(server)
        guard let url = URL(string: origin + "/.well-known/screenpunk-provider") else {
            throw ConnectionFailure.validationFailed
        }
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForResource = 12
        let observer = LeafObserver(origin: origin)
        let session = URLSession(configuration: config, delegate: observer, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: URLRequest(url: url), delegate: observer)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url,
              http.mimeType == "application/json", let leaf = observer.snapshot() else {
            throw ConnectionFailure.certificateRejected
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 65536 else { throw ConnectionFailure.sizeLimit }
            data.append(byte)
        }
        return try Self(origin: server, leaf: leaf, document: data, serviceID: serviceID, readPath: readPath)
    }
}

// This session is single-use, carries no app headers, and can only fetch the
// fixed public discovery document. Never share it with credentialed transport.
final class LeafObserver: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let origin: String
    private let lock = NSLock()
    private var observed: Data?
    private let now: @Sendable () -> Date
    init(origin: String, now: @escaping @Sendable () -> Date = { Date() }) {
        self.origin = origin
        self.now = now
    }
    func snapshot() -> Data? { lock.lock(); defer { lock.unlock() }; return observed }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, !space.isProxy(),
              let trust = space.serverTrust, SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        let der = SecCertificateCopyData(leaf) as Data
        guard let candidate = try? ReviewedCertificatePin(origin: origin, fingerprint: AuthoringContract.contentDigest(der)),
              candidate.matches(scheme: space.protocol, host: space.host, port: space.port),
              candidate.accepts(trust, host: space.host, now: now()) else {
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        lock.lock()
        let same = observed == nil || observed == der
        if same { observed = der }
        lock.unlock()
        if same { completionHandler(.useCredential, URLCredential(trust: trust)) }
        else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }
}
