import Foundation
import ScreenpunkCore

/// One renderer shares its decoder budget across the legacy Cameras API and
/// Media v1. Reserving before resolution also budgets streams still opening.
@MainActor
final class VideoPlaybackBudget {
    enum Client: Hashable { case cameras, media }

    struct Lease: Hashable {
        let client: Client
        let id: String
    }

    static let platformLimit: Int = {
        #if os(iOS)
        return 12
        #else
        return 3
        #endif
    }()

    let limit: Int
    private var leases: Set<Lease> = []

    init(limit: Int) { self.limit = limit }

    func reserve(_ client: Client, id: String) throws {
        let lease = Lease(client: client, id: id)
        if leases.contains(lease) { return }
        guard leases.count < limit else { throw ConnectionFailure.sizeLimit }
        leases.insert(lease)
    }

    func release(_ client: Client, id: String) {
        leases.remove(Lease(client: client, id: id))
    }

    func releaseAll(_ client: Client) {
        leases = leases.filter { $0.client != client }
    }
}
