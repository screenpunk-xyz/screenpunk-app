import Foundation
import ScreenpunkCore
import WebKit

/// Only the top-level package frame may invoke approved native operations. No
/// origin, credential, path or executable payload is accepted from JavaScript.
@MainActor
final class HomeAssistantWebBridge: NSObject, WKScriptMessageHandler {
    private weak var webView: WKWebView?
    private let runtime: HomeAssistantDeviceRuntime?
    private let connections: ConnectionRuntime?
    private let navigation: DashboardEventRuntime?
    private let revision: String
    #if os(iOS)
    func galleryChanged() {
        dispatch(["protocolVersion": 1, "kind": "event", "id": "gallery-settings", "method": "gallery.changed"])
    }
    var configureGallery: GalleryConfiguration?
    var media: MediaPlaybackController?
    private var mediaTasks: [String: Task<Void, Never>] = [:]
    #endif
    private var supportsMedia: Int {
        #if os(iOS)
        media == nil ? 0 : 1
        #else
        0
        #endif
    }
    let videoBudget: VideoPlaybackBudget
    private let cameras: CameraPlaybackController?
    private let publicReads: PublicReadRuntime?
    private let resources: PublicRasterResources?
    private let screenData: (any ScreenDataProvider)?
    private let customHTTP: CustomHTTPDeviceRuntime?
    private var customHTTPTasks: [String: (generation: UUID, task: Task<Void, Never>)] = [:]
    private var screenDataTasks: [String: Task<Void, Never>] = [:]
    private var publicTasks: [String: Task<Void, Never>] = [:]
    private let onHealth: (Bool) -> Void
    private var tasks: [String: Task<Void, Never>] = [:]
    private var documentGeneration = UUID()
    private var active = true
    private let maps = AppleMapPreview()
    private let interactiveMaps = InteractiveMapController()
    private let mapApproval = MapPreviewApproval()
    private let mapManifest: DashboardManifest?
    private let preferenceStore: ScreenPreferenceStore
    private let preferenceGeneration: UUID?
    private let stateReadOnly: Bool
    private let googleTV = GoogleTVScreenConnection()
    private let googleTVADB = GoogleTVADBScreenConnection()
    private var voiceTapAt: TimeInterval?
    fileprivate func recordVoiceTap() { if active { voiceTapAt = ProcessInfo.processInfo.systemUptime } }
    func installVoiceTapGate(_ controller: WKUserContentController) {
        let world = WKContentWorld.world(name: "ScreenpunkVoiceTap")
        controller.add(GoogleTVTapHandler(self), contentWorld: world, name: "screenpunkVoiceTap")
        controller.addUserScript(WKUserScript(source: """
        document.addEventListener('click', function(event) {
          if (event.isTrusted) window.webkit.messageHandlers.screenpunkVoiceTap.postMessage('tap');
        }, true);
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: world))
    }
    func setActive(_ value: Bool) {
        guard active != value else { return }
        active = value
        #if os(iOS)
        if !value { resetMedia() }
        #endif
        if !value { voiceTapAt = nil; googleTV.close(); googleTVADB.close(); cancelScreenData(); cancelCustomHTTP() }
        status(navigation?.status ?? [:])
    }

    init(runtime: HomeAssistantDeviceRuntime?, connections: ConnectionRuntime? = nil, navigation: DashboardEventRuntime? = nil,
         revision: String, mapManifest: DashboardManifest? = nil, preferenceStore: ScreenPreferenceStore = .shared, stateReadOnly: Bool = false, publicReads: PublicReadRuntime? = nil, resources: PublicRasterResources? = nil, screenData: (any ScreenDataProvider)? = nil, customHTTP: CustomHTTPDeviceRuntime? = nil, onHealth: @escaping (Bool) -> Void) {
        let budget = VideoPlaybackBudget(limit: VideoPlaybackBudget.platformLimit)
        self.videoBudget = budget
        self.cameras = runtime.map { CameraPlaybackController(resolver: $0, revision: revision, budget: budget) }
        self.publicReads = publicReads; self.resources = resources
        self.screenData = stateReadOnly ? nil : screenData
        self.customHTTP = stateReadOnly ? nil : customHTTP
        self.runtime = runtime; self.connections = connections; self.navigation = navigation
        self.mapManifest = mapManifest
        self.preferenceStore = preferenceStore; self.stateReadOnly = stateReadOnly
        self.preferenceGeneration = try? preferenceStore.generation()
        self.revision = revision; self.onHealth = onHealth
    }
    func attach(to webView: WKWebView) { self.webView = webView; cameras?.attach(webView); interactiveMaps.attach(webView)
        #if os(iOS)
        cameras?.onHistory = { [weak self] id, token in
            self?.dispatch(["protocolVersion": 1, "kind": "event", "method": "gallery.history",
                            "id": id, "value": token])
        }
        media?.attach(webView)
        #endif
        interactiveMaps.onTap = { [weak self] id in
            guard let self, self.active else { return }
            self.webView?.callAsyncJavaScript(
                "window.dispatchEvent(new CustomEvent('screenpunk:appleMapsTap', {detail: {id: id}}));",
                arguments: ["id": id], in: nil, in: .page, completionHandler: { _ in })
        }
    }
    func cancel() {
        voiceTapAt = nil; googleTV.close(); googleTVADB.close(); maps.cancel(); interactiveMaps.close()
        documentGeneration = UUID()
        #if os(iOS)
        resetMedia()
        #endif
        cancelScreenData()
        cancelCustomHTTP()
        for task in publicTasks.values { task.cancel() }; publicTasks.removeAll(); resources?.clear()
        let reads = publicReads; Task { await reads?.cancel() }
        cameras?.stopAll()
        for task in tasks.values { task.cancel() }; tasks.removeAll()
    }

    #if os(iOS)
    private func resetMedia() {
        for task in mediaTasks.values { task.cancel() }
        mediaTasks.removeAll()
        media?.reset()
    }

    private func handleMedia(id: String, method: String, body: [String: Any]) {
        guard let media else { reply(id: id, error: "unsupported"); return }
        guard active else { reply(id: id, error: "permission_required"); return }
        guard mediaTasks[id] == nil, mediaTasks.count < 24 else {
            reply(id: id, error: "size_limit")
            return
        }
        let generation = documentGeneration
        mediaTasks[id] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if current(generation), !Task.isCancelled { mediaTasks[id] = nil } }
            do {
                let result = try await media.request(method: method, body: body)
                guard current(generation), active, !Task.isCancelled else { return }
                reply(id: id, value: result)
            } catch {
                guard current(generation), active, !Task.isCancelled else { return }
                reply(id: id, error: (error as? MediaHistoryError)?.rawValue ??
                      (error as? ConnectionFailure)?.rawValue ?? "device_offline")
            }
        }
    }
    #endif

    func status(_ value: [String: Any]) {
        dispatch(["protocolVersion": 1, "id": "runtime-status", "kind": "event", "method": "runtime.onStatus",
                  "value": ["active": active, "navigation": value, "homeAssistantTransport": "websocket-with-http", "homeAssistantServiceCalls": 1, "cameraPlayback": 1, "media": supportsMedia, "maxVideoPlayers": videoBudget.limit, "publicReadHTTP": 1, "publicPageText": publicReads?.allowsPageText == true ? 1 : 0, "customHTTP": customHTTP == nil ? 0 : 1, "customHTTPJSONPost": customHTTP == nil ? 0 : 1, "googleCalendar": 1, "appleMaps": 1, "appleMapsInteractive": 1, "appleMapsTap": 1, "appleMapsLocation": 1, "persistentState": 1, "persistentStateWritable": stateReadOnly ? 0 : 1, "screenData": screenData == nil ? 0 : 1, "googleTVRemote": 1, "googleTVVoice": 1, "googleTVDirectChannels": 1, "googleTVDirectPower": 1, "macIsRuntimeProxy": false]])
    }

    deinit { let cameras = cameras; let interactiveMaps = interactiveMaps; Task { @MainActor in cameras?.cancel(); interactiveMaps.cancel() } }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              let url = message.frameInfo.request.url?.absoluteString,
              IsolationEvaluator.isLocalPackageURL(url),
              let body = message.body as? [String: Any], let id = body["id"] as? String, (1...128).contains(id.utf8.count) else { return }
        let method = body["method"] as? String
        let isScreenData = ["data.publish", "data.remove", "data.query"].contains { $0 == method }
        guard
              JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes]), data.count <= 64 * 1024 else {
            if isScreenData { reply(id: id, error: ScreenDataError.invalidRequest.rawValue) }; return
        }
        guard body["protocolVersion"] as? Int == 1, body["kind"] as? String == "request" else {
            reply(id: id, error: isScreenData ? ScreenDataError.invalidRequest.rawValue : "validation_failed"); return
        }
        if let method, method.hasPrefix("media.") {
            #if os(iOS)
            handleMedia(id: id, method: method, body: body)
            #else
            reply(id: id, error: "unsupported")
            #endif
            return
        }
        switch method {
        #if os(iOS)
        case "gallery.finishHistory":
            guard let token = body["token"] as? String else { reply(id: id, error: "validation_failed"); return }
            cameras?.finishHistory(token: token, restore: body["restore"] as? Bool == true)
            reply(id: id, value: NSNull())
        case "gallery.configure":
            guard active, !stateReadOnly, let configureGallery, let manifest = navigation?.manifest,
                  let rows = body["feeds"] as? [[String: String]], (1...16).contains(rows.count) else {
                reply(id: id, error: "unsupported"); return
            }
            let sources = manifest.media?.sources ?? []
            let feeds = rows.compactMap { row -> GalleryFeed? in
                guard let key = row["id"], (1...512).contains(key.utf8.count),
                      let label = row["label"], label.count <= 80 else { return nil }
                let history = sources.contains { $0.alias == row["history"] &&
                    Set([MediaOperation.coverage, .recordings, .playback]).isSubset(of: $0.operations) }
                return GalleryFeed(id: key, label: label, history: history)
            }
            guard feeds.count == rows.count, Set(feeds.map(\.id)).count == feeds.count else {
                reply(id: id, error: "validation_failed"); return
            }
            do {
                let prefs = try configureGallery(feeds)
                reply(id: id, value: ["order": prefs.order, "refresh": prefs.showRefresh,
                                      "history": prefs.showHistory ? feeds.filter(\.history).map(\.id) : []])
            } catch { reply(id: id, error: "device_offline") }
        #endif
        case "runtime.ready": reply(id: id, value: NSNull())
        case "runtime.onStatus":
            reply(id: id, value: ["media": supportsMedia, "maxVideoPlayers": videoBudget.limit, "publicReadHTTP": 1, "publicPageText": publicReads?.allowsPageText == true ? 1 : 0, "customHTTP": customHTTP == nil ? 0 : 1, "customHTTPJSONPost": customHTTP == nil ? 0 : 1, "appleMaps": 1, "appleMapsInteractive": 1, "appleMapsTap": 1, "appleMapsLocation": 1, "persistentState": 1, "persistentStateWritable": stateReadOnly ? 0 : 1, "screenData": screenData == nil ? 0 : 1]); status(navigation?.status ?? [:])
        case "navigation.get": reply(id: id, value: navigation?.status ?? ["pageId": "default"])
        case "navigation.open":
            guard let parameters = body["parameters"] as? [String: String], parameters.count == 1,
                  let page = parameters["pageId"], let navigation,
                  navigation.manifest.resolvedPages.contains(where: { $0.id == page }) else {
                reply(id: id, error: "permission_required"); return
            }
            // Acknowledge in this document before starting its replacement load.
            reply(id: id, value: NSNull()); _ = navigation.open(pageId: page)
        case "state.get", "state.set", "state.remove":
            guard active, let dashboard = (navigation?.manifest ?? mapManifest)?.dashboardId else {
                reply(id: id, error: "permission_required"); return
            }
            guard let method = body["method"] as? String, let key = body["key"] as? String,
                  Set(body.keys).isSubset(of: ["protocolVersion", "kind", "id", "method", "key", "value", "parameters"]),
                  body["parameters"] == nil || body["parameters"] is NSNull,
                  method == "state.set" ? body["value"] != nil : body["value"] == nil else {
                reply(id: id, error: "validation_failed"); return
            }
            guard let generation = preferenceGeneration else { reply(id: id, error: "device_offline"); return }
            do {
                if method == "state.get" {
                    reply(id: id, value: try preferenceStore.get(dashboard: dashboard, key: key, generation: generation))
                } else {
                    guard !stateReadOnly else { throw ConnectionFailure.permissionRequired }
                    if method == "state.set" { try preferenceStore.set(dashboard: dashboard, key: key, value: body["value"]!, generation: generation) }
                    else { try preferenceStore.remove(dashboard: dashboard, key: key, generation: generation) }
                    reply(id: id, value: NSNull())
                }
            } catch { reply(id: id, error: (error as? ConnectionFailure)?.rawValue ?? "device_offline") }
        case "data.publish", "data.remove", "data.query": handleScreenData(id: id, body: body)
        case "connections.cancel":
            if let target = (body["parameters"] as? [String: String])?["requestId"] { publicTasks.removeValue(forKey: target)?.cancel(); tasks.removeValue(forKey: target)?.cancel(); customHTTPTasks.removeValue(forKey: target)?.task.cancel() }
            reply(id: id, value: NSNull())
        case "connections.release":
            if let url = (body["parameters"] as? [String: String])?["resourceURL"] { resources?.release(url: url) }
            reply(id: id, value: NSNull())
        case "connections.unsubscribe":
            guard let parameters = body["parameters"] as? [String: String], let subscription = parameters["subscriptionId"] else {
                reply(id: id, error: "validation_failed"); return
            }
            tasks.removeValue(forKey: subscription)?.cancel(); reply(id: id, value: NSNull())
        case "connections.request", "connections.subscribe":
            guard let alias = body["alias"] as? String, let operation = body["operation"] as? String,
                  tasks.count < 16, tasks[id] == nil else {
                reply(id: id, error: "validation_failed"); return
            }
            let subscribe = body["method"] as? String == "connections.subscribe"
            let generation = documentGeneration
            if let customHTTP, customHTTP.declares(alias: alias) {
                guard !subscribe, active else { reply(id: id, error: "permission_required"); return }
                if customHTTP.permitsJSONPost(alias: alias, operation: operation) {
                    guard Set(body.keys).isSubset(of: ["protocolVersion", "kind", "id", "method", "alias", "operation", "parameters"]),
                          let parameters = body["parameters"] as? [String: Any],
                          parameters.count == 1, let jsonBody = parameters["body"] else {
                        reply(id: id, error: "validation_failed"); return
                    }
                    handleCustomHTTP(id: id) {
                        try await customHTTP.requestJSONPost(alias: alias, operation: operation, body: jsonBody)
                    }
                } else {
                    guard let parameters = body["parameters"] as? [String: String] else {
                        reply(id: id, error: "validation_failed"); return
                    }
                    handleCustomHTTP(id: id) {
                        try await customHTTP.request(alias: alias, operation: operation, parameters: parameters)
                    }
                }
                return
            }
            guard let parameters = body["parameters"] as? [String: String] else {
                reply(id: id, error: "validation_failed"); return
            }
            if alias == "appleMaps" {
                guard !subscribe, active, let manifest = navigation?.manifest ?? mapManifest,
                      AppleMapPreview.isDeclared(in: manifest, operation: operation),
                      let resources else { reply(id: id, error: "permission_required"); return }
                if operation != "snapshot" {
                    do {
                        try InteractiveMapController.validate(operation: operation, parameters: parameters)
                        if operation == "present", !mapApproval.allowed(dashboard: manifest.dashboardId, revision: manifest.revision, view: webView) {
                            reply(id: id, error: "permission_required"); return
                        }
                        reply(id: id, value: try interactiveMaps.request(operation: operation, parameters: parameters))
                    } catch { reply(id: id, error: (error as? ConnectionFailure)?.rawValue ?? "device_offline") }
                    return
                }
                let request: MapPreviewRequest
                do { request = try MapPreviewRequest(parameters) }
                catch { reply(id: id, error: "validation_failed"); return }
                guard mapApproval.allowed(dashboard: manifest.dashboardId, revision: manifest.revision, view: webView) else {
                    reply(id: id, error: "permission_required"); return
                }
                tasks[id] = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer { if self.documentGeneration == generation { self.tasks.removeValue(forKey: id) } }
                    let deadline = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 12_000_000_000)
                        if !Task.isCancelled { self.maps.cancel() }
                    }
                    defer { deadline.cancel() }
                    do {
                        let (data, state) = try await self.maps.render(request)
                        guard self.current(generation), self.active else { return }
                        var value: [String: Any] = ["state": data == nil ? "unavailable" : "fresh", "status": 200, "code": state]
                        if let data {
                            value["resourceURL"] = try resources.put(.init(state: "fresh", body: data, mime: "image/png", status: 200))
                        }
                        self.reply(id: id, value: value)
                    } catch {
                        guard self.current(generation), self.active else { return }
                        self.reply(id: id, error: (error as? ConnectionFailure)?.rawValue ?? "device_offline")
                    }
                }
                return
            }
            if ["googleCalendar", "google-calendar"].contains(alias) {
                guard !subscribe, active, operation == "events", let manifest = navigation?.manifest,
                      manifest.connections.contains(where: { $0.alias == alias && ($0.operations == nil || $0.operations?.contains(where: { $0.name == "events" && $0.kind == "http" }) == true) }) else {
                    reply(id: id, error: "permission_required"); return
                }
                let service = GoogleCalendarDeviceService.shared
                let accessGeneration = service.generation
                tasks[id] = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer { if self.documentGeneration == generation { self.tasks.removeValue(forKey: id) } }
                    do {
                        let result = try await service.events(dashboard: manifest.dashboardId, parameters: parameters)
                        guard self.current(generation), self.active, service.generation == accessGeneration else { return }
                        self.onHealth(!result.stale)
                        self.reply(id: id, value: result.value, stale: result.stale)
                    } catch {
                        guard self.current(generation), self.active else { return }
                        self.reply(id: id, error: (error as? GoogleCalendarError)?.rawValue ?? "device_offline")
                    }
                }
                return
            }
            if !subscribe && alias == "googleTV" {
                guard active, let dashboardID = navigation?.manifest.dashboardId else { reply(id: id, error: "permission_required"); return }
                if operation == "voice" || operation == "launchChannel" || operation == "togglePower" {
                    let tap = voiceTapAt; voiceTapAt = nil
                    guard let tap, ProcessInfo.processInfo.systemUptime - tap <= 1 else {
                        reply(id: id, error: "Google TV voice, channel launch, and direct power require an explicit tap."); return
                    }
                }
                tasks[id] = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer { if self.documentGeneration == generation { self.tasks.removeValue(forKey: id) } }
                    do {
                        let value: [String: Any]
                        if operation == "launchChannel" { value = try await self.googleTVADB.launch(dashboard: dashboardID, parameters: parameters) }
                        else if operation == "togglePower" { value = try await self.googleTVADB.togglePower(dashboard: dashboardID, parameters: parameters) }
                        else { value = try await self.googleTV.request(dashboardID: dashboardID, operation: operation, parameters: parameters) }
                        guard self.current(generation) else { return }
                        self.reply(id: id, value: value)
                    } catch {
                        guard self.current(generation) else { return }
                        self.reply(id: id, error: error.localizedDescription)
                    }
                }
                return
            }
            if !subscribe, let publicReads, publicReads.aliases.contains(alias) {
                guard publicTasks.count < 16, publicTasks[id] == nil else { reply(id: id, error: "size_limit"); return }
                publicTasks[id] = Task { @MainActor [weak self] in
                    defer { if self?.documentGeneration == generation { self?.publicTasks.removeValue(forKey: id) } }
                    do {
                        let result = try await publicReads.request(alias: alias, operation: operation, parameters: parameters)
                        guard let self, self.current(generation) else { return }
                        var value: [String: Any] = ["state": result.state, "status": result.status]
                        if let date = result.fetchedAt { value["fetchedAt"] = ISO8601DateFormatter().string(from: date) }
                        if let valid = result.lastModified { value["lastModified"] = valid }
                        if let retry = result.retryAfter { value["retryAfterSeconds"] = retry }
                        if let code = result.code { value["code"] = code }
                        if let data = result.body {
                            if result.mime == "text/plain" {
                                value["text"] = String(decoding: data, as: UTF8.self)
                            } else if result.mime == "image/png" || result.mime == "image/jpeg" {
                                value["resourceURL"] = try self.resources?.put(result)
                            } else { value["data"] = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) }
                        }
                        self.onHealth(result.state == "fresh" || result.state == "unavailable")
                        self.reply(id: id, value: value, stale: result.state == "stale")
                    } catch {
                        guard self?.current(generation) == true else { return }
                        self?.reply(id: id, error: (error as? ConnectionFailure)?.rawValue ?? "device_offline")
                    }
                }
                return
            }
            if !subscribe && alias == "home" && (operation == "cameraPresent" || operation == "cameraClose") {
                guard alias == "home", let cameras else { reply(id: id, error: "permission_required"); return }
                var presentation = parameters
                if let alias = presentation["historySource"],
                   navigation?.manifest.media?.sources.contains(where: {
                       $0.alias == alias && Set([MediaOperation.coverage, .recordings, .playback]).isSubset(of: $0.operations)
                   }) != true { presentation.removeValue(forKey: "historySource") }
                do { reply(id: id, value: try cameras.request(operation: operation, parameters: presentation)) }
                catch { reply(id: id, error: (error as? ConnectionFailure)?.rawValue ?? "device_offline") }
                return
            }
            tasks[id] = Task { [weak self] in
                guard let self else { return }
                defer { if self.documentGeneration == generation { self.tasks.removeValue(forKey: id) } }
                do {
                    if subscribe { try await self.subscribe(id: id, alias: alias, operation: operation, parameters: parameters, generation: generation) }
                    else {
                        let result: ConnectionHTTPResult
                        if alias == "home", let runtime = self.runtime {
                            result = try await runtime.request(revision: self.revision, alias: alias, operation: operation, parameters: parameters)
                        } else if let connections = self.connections {
                            result = try await connections.request(alias: alias, operation: operation, parameters: parameters)
                        } else { throw ConnectionFailure.permissionRequired }
                        guard self.current(generation) else { return }
                        let value = try JSONSerialization.jsonObject(with: result.body, options: .fragmentsAllowed)
                        self.onHealth(!result.stale); self.reply(id: id, value: value, stale: result.stale)
                    }
                } catch {
                    guard self.current(generation) else { return }
                    self.onHealth(false)
                    self.reply(id: id, error: (error as? ConnectionFailure)?.rawValue ?? "device_offline")
                }
            }
        default: reply(id: id, error: "permission_required")
        }
    }

    private func current(_ generation: UUID) -> Bool { generation == documentGeneration && !Task.isCancelled }

    private func cancelCustomHTTP() {
        for pending in customHTTPTasks.values { pending.task.cancel() }
        customHTTPTasks.removeAll()
    }

    private func handleCustomHTTP(id: String, run: @escaping @MainActor () async throws -> Data) {
        guard customHTTPTasks[id] == nil else { return }
        guard customHTTPTasks.count < 4 else { reply(id: id, error: "size_limit"); return }
        let request = UUID()
        let document = documentGeneration
        customHTTPTasks[id] = (request, Task { @MainActor [weak self] in
            guard let self, self.active, self.current(document) else { return }
            defer {
                if self.customHTTPTasks[id]?.generation == request { self.customHTTPTasks.removeValue(forKey: id) }
            }
            do {
                let data = try await run()
                guard self.active, self.current(document), !Task.isCancelled else { return }
                let value = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
                self.onHealth(true)
                self.reply(id: id, value: value)
            } catch {
                guard self.active, self.current(document), !Task.isCancelled else { return }
                if let failure = error as? CustomHTTPPostFailure {
                    self.onHealth(failure != .unavailable)
                    self.reply(id: id, error: failure.rawValue)
                    return
                }
                let failure = error as? ConnectionFailure ?? .deviceOffline
                // Local access review does not tell us whether the source is reachable.
                if failure != .permissionRequired { self.onHealth(false) }
                self.reply(id: id, error: failure.rawValue)
            }
        })
    }

    private func cancelScreenData() {
        for task in screenDataTasks.values { task.cancel() }
        screenDataTasks.removeAll()
    }

    private func handleScreenData(id: String, body: [String: Any]) {
        // Preserve the waiter on an ID that already has an outstanding query.
        guard screenDataTasks[id] == nil else { return }
        do {
            let request = try ScreenDataBridgeRequest(body: body)
            let provider = try request.authorizedProvider(screenData, declaration: navigation?.manifest.screenData, active: active)
            switch request {
            case .publish(let name, let value):
                try provider.publish(name: name, value: value)
                reply(id: id)
            case .remove(let name):
                try provider.remove(name: name)
                reply(id: id)
            case .query(let alias):
                guard screenDataTasks.count < 4 else { throw ScreenDataError.rateLimited }
                let generation = documentGeneration
                screenDataTasks[id] = Task { @MainActor [weak self] in
                    guard let self, self.active, self.current(generation) else { return }
                    defer { if self.current(generation) { self.screenDataTasks.removeValue(forKey: id) } }
                    do {
                        let snapshot = try await provider.query(alias: alias)
                        guard self.active, self.current(generation) else { return }
                        guard (1...ScreenDataContract.maxVersion).contains(snapshot.version) else { throw ScreenDataError.unavailable }
                        do { try ScreenDataContract.validateValue(snapshot.value) } catch { throw ScreenDataError.unavailable }
                        let value = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot))
                        self.reply(id: id, value: value)
                    } catch {
                        guard self.active, self.current(generation) else { return }
                        self.reply(id: id, error: (error as? ScreenDataError ?? .unavailable).rawValue)
                    }
                }
            }
        } catch { reply(id: id, error: (error as? ScreenDataError ?? .unavailable).rawValue) }
    }

    private func subscribe(id: String, alias: String, operation: String, parameters: [String: String], generation: UUID) async throws {
        if alias == "home", let runtime {
            let stream = try await runtime.subscribeStates(revision: revision, alias: alias, operation: operation, parameters: parameters)
            guard current(generation) else { return }
            reply(id: id, value: NSNull())
            for try await update in stream {
                guard current(generation) else { return }
                onHealth(true)
                event(id: id, alias: alias, operation: operation, data: update.data, snapshot: update.isSnapshot)
            }
        } else if let connections {
            let subscription = try await connections.subscribe(alias: alias, operation: operation, parameters: parameters)
            guard current(generation) else { await connections.unsubscribe(id: subscription); return }
            reply(id: id, value: NSNull())
            do {
                try await withTaskCancellationHandler(operation: {
                    while current(generation) {
                        let data = try await connections.receive(id: subscription)
                        guard current(generation) else { break }
                        onHealth(true); event(id: id, alias: alias, operation: operation, data: data, snapshot: false)
                    }
                }, onCancel: { Task { await connections.unsubscribe(id: subscription) } })
                await connections.unsubscribe(id: subscription)
            } catch { await connections.unsubscribe(id: subscription); throw error }
        } else { throw ConnectionFailure.permissionRequired }
    }

    private func event(id: String, alias: String, operation: String, data: Data, snapshot: Bool) {
        guard let value = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else { return }
        dispatch(["protocolVersion": 1, "id": id, "kind": "event", "method": "connections.subscribe", "alias": alias,
                  "operation": operation, "value": value, "snapshot": snapshot])
    }

    private func reply(id: String, value: Any = NSNull(), stale: Bool = false, error: String? = nil) {
        var message: [String: Any] = ["protocolVersion": 1, "id": id, "kind": error == nil ? "response" : "error",
                                      "ok": error == nil, "stale": stale]
        if let error { message["code"] = error; message["message"] = error }
        else { message["value"] = value }
        dispatch(message)
    }

    private func dispatch(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: .fragmentsAllowed),
              let json = String(data: data, encoding: .utf8) else { return }
        webView?.callAsyncJavaScript("if (typeof globalThis.__screenpunkDispatch === 'function') globalThis.__screenpunkDispatch(JSON.parse(message));",
                                    arguments: ["message": json], in: nil, in: .page, completionHandler: { _ in })
    }
}

/// Page JavaScript cannot invoke this handler in the isolated content world.
@MainActor
private final class GoogleTVTapHandler: NSObject, WKScriptMessageHandler {
    weak var bridge: HomeAssistantWebBridge?
    init(_ bridge: HomeAssistantWebBridge) { self.bridge = bridge }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let url = message.frameInfo.request.url?.absoluteString,
              IsolationEvaluator.isLocalPackageURL(url) else { return }
        bridge?.recordVoiceTap()
    }
}
