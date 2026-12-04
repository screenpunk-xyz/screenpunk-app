import Foundation
import ScreenpunkCore

/// The reference service returns metadata only. Playback is a byte-range MP4
/// endpoint on the same reviewed origin, authenticated before each transfer.
struct ReferenceMediaProvider: MediaHistoryProvider {
    let http: MediaProviderHTTP
    let resource: String
    let credential: String

    private struct Listing: Decodable {
        let recordings: [Recording]
        let nextOffset: Int?
        let complete: Bool
    }

    private struct Recording: Decodable {
        let id: String
        let start: Double
        let end: Double
    }

    func recordings(in window: MediaUTCInterval, offset: Int) async throws -> MediaRecordingPage {
        let url = try http.url(path: "/media/v1/recordings", query: [
            .init(name: "resource", value: resource), .init(name: "from", value: String(window.start.timeIntervalSince1970)),
            .init(name: "to", value: String(window.end.timeIntervalSince1970)), .init(name: "offset", value: String(offset)),
            .init(name: "limit", value: "50")
        ])
        let (data, _) = try await http.fetch(request(url))
        let page = try JSONDecoder().decode(Listing.self, from: data)
        guard page.recordings.count <= 50, page.nextOffset.map({ $0 > offset && $0 <= 10_000 }) ?? true else {
            throw MediaHistoryError.invalidRequest
        }
        let recordings = try page.recordings.compactMap { entry -> MediaRecording? in
            guard (1...128).contains(entry.id.utf8.count),
                  let interval = MediaUTCInterval(start: Date(timeIntervalSince1970: entry.start),
                                                  end: Date(timeIntervalSince1970: entry.end)) else {
                throw MediaHistoryError.invalidRequest
            }
            guard interval.intersection(window) != nil else { return nil }
            return .init(providerID: entry.id, interval: interval)
        }
        return .init(recordings: recordings, nextOffset: page.nextOffset, complete: page.complete)
    }

    func playbackRequest(for recording: MediaRecording) async throws -> MediaPlaybackRequest {
        let url = try http.url(path: "/media/v1/playback", query: [
            .init(name: "resource", value: resource), .init(name: "recording", value: recording.providerID)
        ])
        return .init(transport: http, request: request(url))
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        return request
    }
}
