#if os(iOS)
import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Bridges AVFoundation's bounded reads to package bytes or an authenticated
/// MP4 range endpoint. The provider URL and credentials stay in native memory.
@MainActor
final class MediaAssetLoader: NSObject, @preconcurrency AVAssetResourceLoaderDelegate {
    // The delegate is registered on DispatchQueue.main in asset().
    enum Source {
        case package(Data)
        case remote(MediaPlaybackRequest, authorize: @MainActor () throws -> Void)
    }

    private static let chunkSize = 256 * 1024
    private let source: Source
    private(set) var failure: MediaHistoryError?
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(source: Source) { self.source = source }

    func asset() -> AVURLAsset {
        let url = URL(string: "screenpunk-media://asset/\(UUID().uuidString).mp4")!
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: .main)
        return asset
    }

    func invalidate() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard tasks.count < 8 else {
            request.finishLoading(with: MediaHistoryError.tooLarge)
            return true
        }
        let id = ObjectIdentifier(request)
        tasks[id] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { tasks[id] = nil }
            do {
                try await load(request)
                if !Task.isCancelled { request.finishLoading() }
            } catch {
                if !Task.isCancelled {
                    failure = (error as? MediaHistoryError) ?? .offline
                    request.finishLoading(with: error)
                }
            }
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel request: AVAssetResourceLoadingRequest) {
        tasks.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }

    private func load(_ loading: AVAssetResourceLoadingRequest) async throws {
        let dataRequest = loading.dataRequest
        var offset = max(dataRequest?.currentOffset ?? 0, dataRequest?.requestedOffset ?? 0)
        let (requestedEnd, overflow) = (dataRequest?.requestedOffset ?? 0)
            .addingReportingOverflow(Int64(dataRequest?.requestedLength ?? 0))
        guard offset >= 0, !overflow else { throw MediaHistoryError.invalidRequest }
        let openEnded = dataRequest?.requestsAllDataToEndOfResource == true
        repeat {
            try Task.checkCancellation()
            let count = openEnded ? Self.chunkSize : Int(max(1, min(requestedEnd - offset, Int64(Self.chunkSize))))
            let (bytes, length) = try await read(offset: offset, count: count)
            try Task.checkCancellation()
            if let information = loading.contentInformationRequest {
                information.contentType = UTType.mpeg4Movie.identifier
                information.contentLength = length
                information.isByteRangeAccessSupported = true
            }
            guard let dataRequest, !bytes.isEmpty else { return }
            dataRequest.respond(with: bytes)
            offset += Int64(bytes.count)
            if offset >= length { return }
        } while openEnded || offset < requestedEnd
    }

    private func read(offset: Int64, count: Int) async throws -> (Data, Int64) {
        switch source {
        case .package(let data):
            let length = Int64(data.count)
            guard offset < length else { return (Data(), length) }
            let start = Int(offset)
            let end = min(start + count, data.count)
            return (data.subdata(in: start..<end), length)
        case .remote(let link, let authorize):
            try authorize()
            let (end, overflow) = offset.addingReportingOverflow(Int64(count - 1))
            guard !overflow else { throw MediaHistoryError.invalidRequest }
            var request = link.request
            request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
            let (bytes, response) = try await link.transport.fetch(request, maximumBytes: count)
            try authorize()
            let fields = response.value(forHTTPHeaderField: "Content-Range")?.split(whereSeparator: { " -/".contains($0) })
            guard response.statusCode == 206, response.mimeType == "video/mp4", let fields, fields.count == 4,
                  fields[0] == "bytes", Int64(fields[1]) == offset,
                  let last = Int64(fields[2]), let length = Int64(fields[3]), last >= offset,
                  last < length, last <= end, last - offset + 1 == bytes.count else { throw MediaHistoryError.unsupported }
            return (bytes, length)
        }
    }
}
#endif
