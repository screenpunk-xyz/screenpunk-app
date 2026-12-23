import Foundation
import ScreenpunkApple
import ScreenpunkCore

/// Read-only app resources. Each library installs its own ordinary, editable package.
enum StarterScreens {
    struct Template { let id: String; let artifact: ScreenArtifact }
    static let ids = ["starter-weather", "starter-nasa"]
    static func bundledArtifact(named name: String) throws -> ScreenArtifact {
#if SWIFT_PACKAGE
        let bundle = Bundle.module
#else
        let bundle = Bundle.main
#endif
        guard let url = bundle.url(forResource: name, withExtension: "json", subdirectory: "StarterScreens") else {
            throw DeviceError.message("The starter screens could not be opened.")
        }
        return try JSONDecoder().decode(ScreenArtifact.self, from: Data(contentsOf: url))
    }

    // Always read shipped resources. Installed copies may include a user's edits or location.
    struct Sample {
        let store: PackageAssetStore
        let sources: PublicReadProvisioning

        enum Kind { case weather, nasa }

        @MainActor init(_ kind: Kind) throws {
            let artifact = try kind == .weather ? StarterWeather.defaultArtifact() : bundledArtifact(named: "nasa")
            try ScreenLibrary.validate(artifact)
            store = try PackageAssetStore(files: artifact.files)
            guard let data = store.assets["manifest.json"]?.data else { throw PackageAssetError.missingFile }
            let manifest = try JSONDecoder().decode(DashboardManifest.self, from: data)
            try PackageValidator.validate(manifest)
            sources = try PublicReadProvisioning(manifest: manifest)
            guard !sources.connections.isEmpty, sources.connections.count == manifest.connections.count else {
                throw PackageAssetError.denied
            }
        }

        var origins: [String] {
            Set(sources.connections.compactMap { $0.publicHTTP?.origin }).sorted()
        }
    }

    @MainActor static func templates() throws -> [Template] {
        let artifacts = [try StarterWeather.defaultArtifact(), try bundledArtifact(named: "nasa")]
        return try zip(ids, artifacts).map { id, artifact in
            try ScreenLibrary.validate(artifact)
            return Template(id: id, artifact: artifact)
        }
    }
}
