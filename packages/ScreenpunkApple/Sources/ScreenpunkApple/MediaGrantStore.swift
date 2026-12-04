import Foundation
import ScreenpunkCore

/// Only native Settings can create grants. The bridge can use an existing
/// grant for its exact profile, installed screen, source and operation.
@MainActor
public struct MediaGrantStore: Sendable {
    let store: any CredentialStore

    public nonisolated init(store: any CredentialStore = KeychainCredentialStore(service: "xyz.screenpunk.device.media")) {
        self.store = store
    }

    struct Grant: Codable, Sendable {
        let generation: UUID
        let origin: String
        let provider: MediaDeclaration.Provider
        let resource: String
        let user: String
        let secret: String
        let pin: ReviewedCertificatePin?
        let timeZone: String
        let operations: Set<MediaOperation>

        func providerClient() throws -> any MediaHistoryProvider {
            guard let origin = CloudOriginScope(origin: origin) else { throw MediaHistoryError.invalidRequest }
            switch provider {
            case .synology:
                guard let camera = Int(resource), camera > 0 else { throw MediaHistoryError.invalidRequest }
                return SynologyMediaProvider(origin: origin, account: user, password: secret, cameraID: camera, pin: pin)
            case .recordingService:
                return ReferenceMediaProvider(http: .init(origin: origin, pin: pin), resource: resource, credential: secret)
            case .homeAssistant:
                throw MediaHistoryError.invalidRequest
            }
        }
    }

    public func connect(owner: String, screen: String, source: MediaDeclaration.Source, endpoint: String,
                        resource: String, user: String, secret: String, fingerprint: String,
                        timeZone: String, operations: Set<MediaOperation>) async throws {
        guard !owner.isEmpty, !screen.isEmpty, source.provider != .homeAssistant, !operations.isEmpty,
              operations.isSubset(of: Set(source.operations)), !secret.isEmpty, secret.utf8.count <= 4096,
              !secret.contains(where: \.isNewline), (1...128).contains(resource.utf8.count), user.utf8.count <= 256,
              TimeZone(identifier: timeZone) != nil, let origin = CloudOriginScope(origin: endpoint) else {
            throw MediaHistoryError.invalidRequest
        }
        let pin = fingerprint.isEmpty ? nil : try ReviewedCertificatePin(origin: origin.canonicalOrigin, fingerprint: fingerprint)
        let value = Grant(generation: UUID(), origin: origin.canonicalOrigin, provider: source.provider, resource: resource,
                          user: user, secret: secret, pin: pin, timeZone: timeZone, operations: operations)
        let previous = try records(owner)[screen]?[source.alias]?.generation
        let provider = try value.providerClient()
        if operations.contains(.coverage) || operations.contains(.recordings) {
            let now = Date()
            if let window = MediaUTCInterval(start: now.addingTimeInterval(-3600), end: now) {
                _ = try await provider.recordings(in: window, offset: 0)
            }
        }
        try Task.checkCancellation()
        var current = try records(owner)
        guard current[screen]?[source.alias]?.generation == previous else { throw MediaHistoryError.superseded }
        var screenGrants = current[screen] ?? [:]
        screenGrants[source.alias] = value
        current[screen] = screenGrants
        try write(current, owner: owner)
    }

    public func approved(owner: String, screen: String, source: MediaDeclaration.Source) -> Set<MediaOperation> {
        (try? grant(owner: owner, screen: screen, source: source).operations) ?? []
    }

    public func revoke(owner: String, screen: String, alias: String) throws {
        var current = try records(owner)
        current[screen]?[alias] = nil
        if current[screen]?.isEmpty == true { current[screen] = nil }
        try write(current, owner: owner)
    }

    func grant(owner: String, screen: String, source: MediaDeclaration.Source) throws -> Grant {
        guard !owner.isEmpty, let value = try records(owner)[screen]?[source.alias], value.provider == source.provider,
              value.operations.isSubset(of: Set(source.operations)) else { throw MediaHistoryError.permissionRequired }
        return value
    }

    public func removeScreen(owner: String, screen: String) throws {
        guard !owner.isEmpty else { return }
        var current = try records(owner)
        guard current.removeValue(forKey: screen) != nil else { return }
        try write(current, owner: owner)
    }

    public func removeOwner(_ owner: String) throws {
        guard !owner.isEmpty else { return }
        try store.delete(Self.key(owner))
    }

    private typealias Records = [String: [String: Grant]]

    private func records(_ owner: String) throws -> Records {
        guard let data = try store.secret(for: Self.key(owner)) else { return [:] }
        return try JSONDecoder().decode(Records.self, from: data)
    }

    private func write(_ records: Records, owner: String) throws {
        if records.isEmpty { try removeOwner(owner) }
        else { try store.put(JSONEncoder().encode(records), for: Self.key(owner)) }
    }

    private static func key(_ owner: String) -> String {
        AuthoringContract.contentDigest(Data(owner.utf8))
    }
}
