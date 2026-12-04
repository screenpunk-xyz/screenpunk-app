import Foundation
import ScreenpunkCore

/// Implements read-only Surveillance Station recording operations. A camera ID
/// comes from host setup and is checked again in every recording response.
actor SynologyMediaProvider: MediaHistoryProvider {
    private let http: MediaProviderHTTP
    private let account: String
    private let password: String
    private let cameraID: Int
    private var session: Session?
    private var advertised: [String: Endpoint]?
    private static let recordingAPI = "SYNO.SurveillanceStation.Recording"
    private static let authAPI = "SYNO.API.Auth"
    private static let pageSize = 50

    init(origin: CloudOriginScope, account: String, password: String, cameraID: Int, pin: ReviewedCertificatePin?) {
        http = .init(origin: origin, pin: pin)
        self.account = account
        self.password = password
        self.cameraID = cameraID
    }

    private struct Envelope<T: Decodable>: Decodable {
        struct Failure: Decodable { let code: Int }
        let success: Bool
        let data: T?
        let error: Failure?
    }

    private struct Session: Decodable {
        let sid: String
        let synotoken: String?
        var authentication: [URLQueryItem] {
            var result = [URLQueryItem(name: "_sid", value: sid)]
            if let synotoken { result.append(.init(name: "SynoToken", value: synotoken)) }
            return result
        }
    }

    private struct Endpoint: Decodable {
        let path: String
        let minVersion: Int
        let maxVersion: Int

        func supports(_ version: Int) -> Bool { minVersion <= version && version <= maxVersion }
        var apiPath: String { "/webapi/" + path }
    }

    private struct Listing: Decodable {
        let events: [Event]?
        let recordings: [Event]?
        let total: Int
    }

    private struct Event: Decodable {
        let id: Int
        let cameraId: Int
        let dsId: Int?
        let startTime: Double?
        let stopTime: Double?
    }

    private struct EventStatus: Decodable { let itemStatus: Int }

    func recordings(in window: MediaUTCInterval, offset: Int) async throws -> MediaRecordingPage {
        guard (0...10_000).contains(offset), cameraID > 0 else { throw MediaHistoryError.invalidRequest }
        let parameters = [
            "offset": String(offset), "limit": String(Self.pageSize), "cameraIds": String(cameraID),
            "fromTime": String(format: "%.0f", floor(window.start.timeIntervalSince1970)),
            "toTime": String(format: "%.0f", ceil(window.end.timeIntervalSince1970))
        ]
        let endpoint = try await endpoint(for: Self.recordingAPI)
        var page: Listing
        if endpoint.supports(6) {
            page = try await invoke(method: "List", version: 6, parameters: parameters)
            if endpoint.supports(5), let events = page.events ?? page.recordings,
               events.contains(where: { $0.startTime == nil || $0.stopTime == nil }) {
                page = try await invoke(method: "List", version: 5, parameters: parameters)
            }
        } else {
            page = try await invoke(method: "List", version: 5, parameters: parameters)
        }
        guard let events = page.events ?? page.recordings, page.total >= 0, events.count <= Self.pageSize,
              !events.isEmpty || offset >= page.total else { throw MediaHistoryError.offline }
        var complete = true
        let recordings = events.compactMap { event -> MediaRecording? in
            guard event.cameraId == cameraID, event.id > 0, (event.dsId ?? 0) >= 0,
                  let start = event.startTime, let end = event.stopTime,
                  let interval = MediaUTCInterval(start: Date(timeIntervalSince1970: start),
                                                  end: Date(timeIntervalSince1970: end)) else {
                complete = false
                return nil
            }
            guard interval.intersection(window) != nil else { return nil }
            return .init(providerID: "\(event.dsId ?? 0):\(event.id)", interval: interval)
        }
        let next = offset + events.count
        return .init(recordings: recordings, nextOffset: next < page.total ? next : nil, complete: complete)
    }

    func playbackRequest(for recording: MediaRecording) async throws -> MediaPlaybackRequest {
        let parts = recording.providerID.split(separator: ":")
        guard parts.count == 2, let device = Int(parts[0]), device >= 0,
              let recordingID = Int(parts[1]), recordingID > 0 else { throw MediaHistoryError.invalidRequest }
        let endpoint = try await endpoint(for: Self.recordingAPI)
        guard endpoint.supports(6) else { throw MediaHistoryError.unsupported }
        let status: EventStatus = try await invoke(method: "CheckEventValid", version: endpoint.supports(4) ? 4 : 6, parameters: [
            "dsId": String(device), "eventId": String(recordingID), "chkDetail": "true"
        ])
        switch status.itemStatus {
        case 0: break
        case 1: throw MediaHistoryError.expired
        case 2: throw MediaHistoryError.permissionRequired
        default: throw MediaHistoryError.offline
        }
        let session = try await authenticatedSession()
        let path = try http.url(path: endpoint.apiPath,
                                query: Self.arguments(api: Self.recordingAPI, method: "Stream", version: 6,
                                                      ["recordingId": String(recordingID), "dsId": String(device)])
                                    + session.authentication)
        return MediaPlaybackRequest(transport: http, request: URLRequest(url: path))
    }

    private func authenticatedSession() async throws -> Session {
        if let session { return session }
        let endpoint = try await endpoint(for: Self.authAPI)
        let version = min(6, endpoint.maxVersion)
        guard version >= 3, endpoint.supports(version) else { throw MediaHistoryError.unsupported }
        let fields = Self.arguments(api: Self.authAPI, method: "login", version: version, [
            "account": account, "passwd": password, "format": "sid", "session": "SurveillanceStation",
            "enable_syno_token": "yes"
        ])
        var request = URLRequest(url: try http.url(path: endpoint.apiPath))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let pairs = fields.map { field in
            let encoded = (field.value ?? "").addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            return "\(field.name)=\(encoded)"
        }
        request.httpBody = Data(pairs.joined(separator: "&").utf8)
        let (data, _) = try await http.fetch(request)
        let response = try JSONDecoder().decode(Envelope<Session>.self, from: data)
        guard response.success, let value = response.data, !value.sid.isEmpty else {
            throw MediaHistoryError.permissionRequired
        }
        session = value
        return value
    }

    private func invoke<T: Decodable>(method: String, version: Int, parameters: [String: String]) async throws -> T {
        let endpoint = try await endpoint(for: Self.recordingAPI)
        guard endpoint.supports(version) else { throw MediaHistoryError.unsupported }
        for attempt in 0...1 {
            let session = try await authenticatedSession()
            let fields = Self.arguments(api: Self.recordingAPI, method: method, version: version, parameters)
            let url = try http.url(path: endpoint.apiPath, query: fields + session.authentication)
            let (data, _) = try await http.fetch(URLRequest(url: url))
            let result = try JSONDecoder().decode(Envelope<T>.self, from: data)
            if result.success, let data = result.data { return data }
            switch result.error?.code {
            case 106 where attempt == 0, 107 where attempt == 0:
                if self.session?.sid == session.sid { self.session = nil }
            case 105, 106, 107, 119: throw MediaHistoryError.permissionRequired
            case 102, 103, 104: throw MediaHistoryError.unsupported
            default: throw MediaHistoryError.offline
            }
        }
        throw MediaHistoryError.permissionRequired
    }

    private func endpoint(for api: String) async throws -> Endpoint {
        if advertised == nil {
            let fields = Self.arguments(api: "SYNO.API.Info", method: "Query", version: 1,
                                        ["query": [Self.authAPI, Self.recordingAPI].joined(separator: ",")])
            let url = try http.url(path: "/webapi/query.cgi", query: fields)
            let (data, _) = try await http.fetch(URLRequest(url: url))
            let envelope = try JSONDecoder().decode(Envelope<[String: Endpoint]>.self, from: data)
            guard envelope.success, let endpoints = envelope.data else { throw MediaHistoryError.unsupported }
            advertised = endpoints
        }
        guard let endpoint = advertised?[api], (5...48).contains(endpoint.path.utf8.count),
              endpoint.path.hasSuffix(".cgi"), endpoint.path.dropLast(4).utf8.allSatisfy({
                  (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
              }) else { throw MediaHistoryError.unsupported }
        return endpoint
    }

    private static func arguments(api: String, method: String, version: Int, _ values: [String: String]) -> [URLQueryItem] {
        [.init(name: "api", value: api), .init(name: "method", value: method), .init(name: "version", value: String(version))]
            + values.sorted(by: { $0.key < $1.key }).map { .init(name: $0.key, value: $0.value) }
    }
}
