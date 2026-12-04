import Foundation

public enum MediaOperation: String, Codable, Hashable, Sendable {
    case live, coverage, recordings, playback
}

public struct MediaDeclaration: Codable, Equatable, Sendable {
    public enum Provider: String, Codable, Sendable {
        case homeAssistant, recordingService, synology
    }

    public let sources: [Source]

    public init(sources: [Source]) { self.sources = sources }

    public init(from decoder: Decoder) throws {
        try Self.checkKeys(decoder, allowed: ["sources"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sources = try container.decode([Source].self, forKey: .sources)
    }

    private enum CodingKeys: String, CodingKey { case sources }

    public struct Source: Codable, Equatable, Sendable {
        public let alias: String
        public let provider: Provider
        public let operations: [MediaOperation]
        /// The existing manifest-granted camera entity, for the Home Assistant provider only.
        public let cameraEntity: String?

        public init(alias: String, provider: Provider, operations: [MediaOperation], cameraEntity: String? = nil) {
            self.alias = alias
            self.provider = provider
            self.operations = operations
            self.cameraEntity = cameraEntity
        }

        public init(from decoder: Decoder) throws {
            try MediaDeclaration.checkKeys(decoder, allowed: ["alias", "provider", "operations", "cameraEntity"])
            let container = try decoder.container(keyedBy: CodingKeys.self)
            alias = try container.decode(String.self, forKey: .alias)
            provider = try container.decode(Provider.self, forKey: .provider)
            operations = try container.decode([MediaOperation].self, forKey: .operations)
            cameraEntity = try container.decodeIfPresent(String.self, forKey: .cameraEntity)
        }

        private enum CodingKeys: String, CodingKey { case alias, provider, operations, cameraEntity }
    }

    private struct Field: CodingKey {
        let stringValue: String
        init(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { return nil }
    }

    private static func checkKeys(_ decoder: Decoder, allowed: Set<String>) throws {
        let container = try decoder.container(keyedBy: Field.self)
        guard container.allKeys.allSatisfy({ allowed.contains($0.stringValue) }) else {
            throw ConnectionFailure.validationFailed
        }
    }

    static func validateManifest(_ content: String) throws {
        struct Manifest: Decodable {
            let connections: [ManifestConnection]?
            let media: MediaDeclaration?

            private enum CodingKeys: String, CodingKey { case connections, media }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                media = container.contains(.media) ? try container.decode(MediaDeclaration.self, forKey: .media) : nil
                connections = media == nil ? nil : try container.decodeIfPresent([ManifestConnection].self, forKey: .connections)
            }
        }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(content.utf8))
        try manifest.media?.validate(connections: manifest.connections ?? [])
    }

    public func validate(connections: [ManifestConnection]) throws {
        guard (1...16).contains(sources.count), Set(sources.map(\.alias)).count == sources.count else {
            throw ConnectionFailure.validationFailed
        }
        let permittedCameras = connections.first { $0.alias == "home" }?.cameraEntities ?? []
        for source in sources {
            let operations = Set(source.operations)
            guard (1...48).contains(source.alias.utf8.count),
                  source.alias.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  !operations.isEmpty, operations.count == source.operations.count else {
                throw ConnectionFailure.validationFailed
            }
            switch source.provider {
            case .homeAssistant:
                guard operations == [.live], let entity = source.cameraEntity, permittedCameras.contains(entity) else {
                    throw ConnectionFailure.validationFailed
                }
            case .recordingService, .synology:
                guard source.cameraEntity == nil, !operations.contains(.live) else {
                    throw ConnectionFailure.validationFailed
                }
            }
        }
    }
}
