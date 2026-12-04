#if os(iOS)
import AVFoundation
import Foundation
import ScreenpunkCore
import UIKit
import WebKit

@MainActor
final class MediaPlaybackController {
    private final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    @MainActor
    private final class Slot {
        let surface = Surface()
        let player = AVPlayer()
        let key: String
        let session = UUID()
        let isLive: Bool
        let recording: MediaUTCInterval?
        let loader: MediaAssetLoader?
        let liveOutput: AVPlayerItemVideoOutput?
        var liveProgress = CameraPlaybackProgress()
        let authorize: @MainActor () async throws -> Void
        var seekID = UUID()

        init(key: String, isLive: Bool, recording: MediaUTCInterval?, loader: MediaAssetLoader?,
             authorize: @escaping @MainActor () async throws -> Void) {
            self.key = key
            self.isLive = isLive
            self.recording = recording
            self.loader = loader
            liveOutput = isLive ? AVPlayerItemVideoOutput(pixelBufferAttributes: nil) : nil
            self.authorize = authorize
            surface.backgroundColor = .black
            surface.isUserInteractionEnabled = false
            surface.accessibilityElementsHidden = true
            surface.playerLayer.player = player
            player.isMuted = true
            player.actionAtItemEnd = .pause
        }

        func close() {
            loader?.invalidate()
            player.pause()
            player.currentItem?.cancelPendingSeeks()
            player.replaceCurrentItem(with: nil)
            surface.removeFromSuperview()
        }
    }

    private struct ProviderContext {
        let grant: MediaGrantStore.Grant
        let client: any MediaHistoryProvider
    }

    private struct CachedRecording {
        let alias: String
        let grant: UUID
        let recording: MediaRecording
        let expires: Date
    }

    private let manifest: DashboardManifest
    private let assets: PackageAssetStore
    private let owner: String
    private let screen: String
    private let camera: (any CameraStreamResolver)?
    private let budget: VideoPlaybackBudget
    private let grants = MediaGrantStore()
    private var slots: [String: Slot] = [:]
    private var openings: [String: UUID] = [:]
    private var providers: [String: ProviderContext] = [:]
    private var recordingIDs: [String: CachedRecording] = [:]
    private weak var webView: WKWebView?
    private var generation = UUID()

    init(manifest: DashboardManifest, assets: PackageAssetStore, owner: String, screen: String,
         camera: (any CameraStreamResolver)?, budget: VideoPlaybackBudget) {
        self.manifest = manifest
        self.assets = assets
        self.owner = owner
        self.screen = screen
        self.camera = camera
        self.budget = budget
    }

    func attach(_ view: WKWebView) { webView = view }

    func reset() {
        generation = UUID()
        for slot in slots.values { slot.close() }
        slots.removeAll()
        openings.removeAll()
        budget.releaseAll(.media)
        providers.removeAll()
        recordingIDs.removeAll()
    }

    func request(method: String, body: [String: Any]) async throws -> [String: Any] {
        switch method {
        case "media.describe":
            if let asset = body["asset"] as? String {
                _ = try package(asset)
                return ["kind": "vod", "operations": ["playback"]]
            }
            let source = try declaration(body)
            let provider = try? provider(source)
            let operations: [String]
            if source.provider == .homeAssistant {
                operations = camera == nil ? [] : ["live"]
            } else {
                operations = provider?.grant.operations.map(\.rawValue).sorted() ?? []
            }
            var description: [String: Any] = ["kind": source.provider == .homeAssistant ? "live" : "recordings",
                                               "operations": operations]
            if let provider { description["timeZone"] = provider.grant.timeZone }
            return description
        case "media.calendar":
            let source = try declaration(body)
            let context = try provider(source, operation: .coverage)
            guard let instant = parseTime(body["instant"]), let zone = TimeZone(identifier: context.grant.timeZone),
                  let day = MediaTimeline.day(containing: instant, in: zone) else { throw MediaHistoryError.invalidRequest }
            return ["day": wireInterval(day), "hours": MediaTimeline.hours(in: day, zone: zone).map(wireInterval),
                    "timeZone": zone.identifier]
        case "media.coverage", "media.recordings":
            return try await history(method: method, body: body)
        case "media.mount":
            return try await mount(body)
        default:
            return try await playerCommand(method: method, body: body)
        }
    }

    private func declaration(_ body: [String: Any]) throws -> MediaDeclaration.Source {
        guard let alias = body["source"] as? String,
              let source = manifest.media?.sources.first(where: { $0.alias == alias }) else {
            throw MediaHistoryError.invalidRequest
        }
        return source
    }

    private func package(_ asset: String) throws -> Data {
        guard manifest.files.contains(where: { $0.path == asset }),
              let file = assets.assets[asset], file.mime == "video/mp4", !file.data.isEmpty else {
            throw MediaHistoryError.invalidRequest
        }
        return file.data
    }

    private func provider(_ source: MediaDeclaration.Source, operation: MediaOperation? = nil) throws -> ProviderContext {
        let approved = try grants.grant(owner: owner, screen: screen, source: source)
        if let operation, !approved.operations.contains(operation) { throw MediaHistoryError.permissionRequired }
        if let cached = providers[source.alias], cached.grant.generation == approved.generation { return cached }
        let result = ProviderContext(grant: approved, client: try approved.providerClient())
        providers[source.alias] = result
        return result
    }

    private func history(method: String, body: [String: Any]) async throws -> [String: Any] {
        let source = try declaration(body)
        let operation: MediaOperation = method == "media.coverage" ? .coverage : .recordings
        let context = try provider(source, operation: operation)
        guard let start = parseTime(body["from"]), let end = parseTime(body["to"]),
              end.timeIntervalSince(start) <= 7 * 86_400,
              let interval = MediaUTCInterval(start: start, end: end) else { throw MediaHistoryError.invalidRequest }
        let offset = body["cursor"] as? Int ?? 0
        guard (0...10_000).contains(offset) else { throw MediaHistoryError.invalidRequest }
        let before = generation
        let page = try await context.client.recordings(in: interval, offset: offset)
        try Task.checkCancellation()
        guard generation == before else { throw MediaHistoryError.superseded }
        guard try provider(source, operation: operation).grant.generation == context.grant.generation else {
            throw MediaHistoryError.permissionRequired
        }
        let now = Date()
        var result: [String: Any] = ["complete": page.complete, "fetchedAt": now.timeIntervalSince1970,
                                     "timeZone": context.grant.timeZone]
        if let next = page.nextOffset { result["nextCursor"] = next }
        if operation == .coverage {
            result["intervals"] = MediaTimeline.coverage(page.recordings.map(\.interval), within: interval).map(wireInterval)
        } else {
            recordingIDs = recordingIDs.filter {
                $0.value.expires > now && ($0.value.alias != source.alias || $0.value.grant == context.grant.generation)
            }
            if recordingIDs.count + page.recordings.count > 2_000 { recordingIDs.removeAll() }
            result["recordings"] = page.recordings.map { recording -> [String: Any] in
                let id = UUID().uuidString
                recordingIDs[id] = CachedRecording(alias: source.alias, grant: context.grant.generation,
                                                   recording: recording, expires: now.addingTimeInterval(600))
                var result = wireInterval(recording.interval)
                result["id"] = id
                return result
            }
        }
        return result
    }

    private func mount(_ body: [String: Any]) async throws -> [String: Any] {
        let id = try identifier(body)
        let asset = body["asset"] as? String
        let handle = body["recordingId"] as? String
        let alias = body["source"] as? String
        let key = [asset ?? "", alias ?? "", handle ?? ""].joined(separator: "\n")
        if let slot = slots[id], slot.key == key {
            try await authorize(slot, id: id)
            try place(slot, body: body)
            return status(slot)
        }
        guard openings[id] == nil else { throw MediaHistoryError.superseded }
        try budget.reserve(.media, id: id)
        let opening = UUID()
        openings[id] = opening
        defer {
            if openings[id] == opening {
                openings.removeValue(forKey: id)
                if slots[id] == nil { budget.release(.media, id: id) }
            }
        }
        let slot: Slot
        let item: AVPlayerItem
        if let asset, alias == nil, handle == nil {
            let loader = MediaAssetLoader(source: .package(try package(asset)))
            slot = Slot(key: key, isLive: false, recording: nil, loader: loader, authorize: {})
            item = AVPlayerItem(asset: loader.asset())
        } else {
            guard asset == nil else { throw MediaHistoryError.invalidRequest }
            let source = try declaration(body)
            if source.provider == .homeAssistant {
                guard handle == nil, let camera, let entity = source.cameraEntity else { throw MediaHistoryError.unsupported }
                let stream = try await camera.resolveCamera(.init(entityId: entity), revision: manifest.revision)
                slot = Slot(key: key, isLive: true, recording: nil, loader: nil) {
                    guard await stream.isAuthorized() else { throw MediaHistoryError.permissionRequired }
                }
                item = AVPlayerItem(url: stream.url)
            } else {
                let context = try provider(source, operation: .playback)
                guard let handle, let cached = recordingIDs[handle], cached.alias == source.alias,
                      cached.grant == context.grant.generation, cached.expires > Date() else {
                    throw MediaHistoryError.expired
                }
                let approve: @MainActor () throws -> Void = { [weak self] in
                    guard let self, try self.provider(source, operation: .playback).grant.generation == context.grant.generation else {
                        throw MediaHistoryError.permissionRequired
                    }
                }
                let request = try await context.client.playbackRequest(for: cached.recording)
                let loader = MediaAssetLoader(source: .remote(request, authorize: approve))
                slot = Slot(key: key, isLive: false, recording: cached.recording.interval, loader: loader, authorize: approve)
                item = AVPlayerItem(asset: loader.asset())
            }
        }
        try await slot.authorize()
        try Task.checkCancellation()
        guard openings[id] == opening else { throw MediaHistoryError.superseded }
        try place(slot, body: body)
        slots[id]?.close()
        slots[id] = slot
        if let output = slot.liveOutput { item.add(output) }
        slot.player.replaceCurrentItem(with: item)
        return status(slot)
    }

    private func playerCommand(method: String, body: [String: Any]) async throws -> [String: Any] {
        let id = try identifier(body)
        if method == "media.dispose" {
            openings[id] = nil
            slots.removeValue(forKey: id)?.close()
            budget.release(.media, id: id)
            return [:]
        }
        guard let slot = slots[id] else { throw MediaHistoryError.invalidRequest }
        try await authorize(slot, id: id)
        switch method {
        case "media.state": break
        case "media.play": slot.player.play()
        case "media.pause": slot.player.pause()
        case "media.seek":
            let requested: TimeInterval
            if let instant = parseTime(body["instant"]), let recording = slot.recording {
                guard recording.contains(instant) else { throw MediaHistoryError.gap }
                requested = instant.timeIntervalSince(recording.start)
            } else if let instant = parseTime(body["instant"]), slot.isLive {
                guard let item = slot.player.currentItem, let date = item.currentDate() else { throw MediaHistoryError.unsupported }
                requested = item.currentTime().seconds + instant.timeIntervalSince(date)
            } else if let seconds = body["seconds"] as? Double, seconds.isFinite {
                requested = seconds
            } else { throw MediaHistoryError.invalidRequest }
            guard seekRanges(slot).contains(where: { $0.start.seconds <= requested && requested < $0.end.seconds }) else {
                throw MediaHistoryError.gap
            }
            try await seek(slot, to: CMTime(seconds: requested, preferredTimescale: 600))
        case "media.goLive":
            guard slot.isLive else { throw MediaHistoryError.unsupported }
            if !seekRanges(slot).isEmpty { try await seek(slot, to: .positiveInfinity) }
            slot.player.play()
        default: throw MediaHistoryError.unsupported
        }
        try await authorize(slot, id: id)
        return status(slot)
    }

    private func authorize(_ slot: Slot, id: String) async throws {
        do {
            try await slot.authorize()
            guard slots[id] === slot else { throw MediaHistoryError.superseded }
        } catch {
            if slots[id] === slot {
                slots.removeValue(forKey: id)?.close()
                if openings[id] == nil { budget.release(.media, id: id) }
            }
            throw error
        }
    }

    private func seek(_ slot: Slot, to target: CMTime) async throws {
        let id = UUID()
        slot.seekID = id
        slot.player.currentItem?.cancelPendingSeeks()
        let done = await slot.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        guard done, slot.seekID == id else { throw MediaHistoryError.superseded }
    }

    private func seekRanges(_ slot: Slot) -> [CMTimeRange] {
        guard let item = slot.player.currentItem, item.status == .readyToPlay else { return [] }
        let ranges = item.seekableTimeRanges.map(\.timeRangeValue).filter { $0.start.seconds.isFinite && $0.end.seconds.isFinite }
        if !ranges.isEmpty || slot.isLive { return ranges }
        guard item.duration.seconds.isFinite, item.duration.seconds > 0 else { return [] }
        return [.init(start: .zero, duration: item.duration)]
    }

    private func status(_ slot: Slot) -> [String: Any] {
        let ranges = seekRanges(slot)
        let item = slot.player.currentItem
        var state: [String: Any] = [
            "session": slot.session.uuidString,
            "mode": slot.isLive ? (ranges.isEmpty ? "live" : "dvr") : (slot.recording == nil ? "vod" : "recording"),
            "state": item?.status == .failed ? "failed" : (item?.status != .readyToPlay ? "loading" :
                (slot.player.timeControlStatus == .waitingToPlayAtSpecifiedRate ? "buffering" :
                (slot.player.rate == 0 ? "paused" : "playing"))),
            "seekable": ranges.map { ["start": $0.start.seconds, "end": $0.end.seconds] }
        ]
        if let failure = slot.loader?.failure, item?.status == .failed { state["code"] = failure.rawValue }
        let currentTime = slot.player.currentTime()
        if let output = slot.liveOutput {
            let now = Date().timeIntervalSinceReferenceDate
            slot.liveProgress.sample(output, at: currentTime, now: now)
            if state["state"] as? String == "playing",
               !slot.surface.playerLayer.isReadyForDisplay || !slot.liveProgress.isLive(now: now) {
                state["state"] = "buffering"
            }
            if let frameTime = slot.liveProgress.lastPresentationTime { state["frameTime"] = frameTime }
        }
        let position = currentTime.seconds
        if position.isFinite {
            state["position"] = position
            if let recording = slot.recording {
                state["instant"] = recording.start.timeIntervalSince1970 + position
            } else if let positionDate = item?.currentDate() { state["instant"] = positionDate.timeIntervalSince1970 }
        }
        if let duration = item?.duration.seconds, duration.isFinite {
            state["duration"] = duration
            if !slot.isLive, slot.player.rate == 0, duration > 0, position >= duration {
                state["state"] = "ended"
            }
        }
        if slot.isLive, slot.player.rate == 0, let first = ranges.map(\.start.seconds).min(), position < first {
            state["windowExpired"] = true
        }
        if slot.isLive, let liveEdge = ranges.map(\.end.seconds).max() { state["liveEdge"] = liveEdge }
        return state
    }

    private func place(_ slot: Slot, body: [String: Any]) throws {
        guard let webView, let rect = body["rect"] as? [String: Double],
              let x = rect["x"], let y = rect["y"], let width = rect["width"], let height = rect["height"],
              let viewport = rect["viewportWidth"], [x, y, width, height, viewport].allSatisfy(\.isFinite),
              x >= 0, y >= 0, width > 0, height > 0, viewport > 0 else { throw MediaHistoryError.invalidRequest }
        let scale = webView.bounds.width / viewport
        guard scale.isFinite, scale > 0 else { throw MediaHistoryError.invalidRequest }
        let frame = CGRect(x: x * scale, y: y * scale, width: width * scale, height: height * scale)
        guard webView.bounds.insetBy(dx: -1, dy: -1).contains(frame) else { throw MediaHistoryError.invalidRequest }
        slot.surface.frame = frame
        if slot.surface.superview == nil { webView.addSubview(slot.surface) }
    }

    private func identifier(_ body: [String: Any]) throws -> String {
        guard let id = body["player"] as? String, UUID(uuidString: id) != nil else { throw MediaHistoryError.invalidRequest }
        return id
    }

    private func parseTime(_ input: Any?) -> Date? {
        guard let seconds = input as? Double, seconds.isFinite,
              (0...32_503_680_000).contains(seconds) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private func wireInterval(_ interval: MediaUTCInterval) -> [String: Any] {
        ["start": interval.start.timeIntervalSince1970, "end": interval.end.timeIntervalSince1970]
    }
}
#endif
