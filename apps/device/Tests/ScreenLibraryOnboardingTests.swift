import Foundation
import XCTest
import ScreenpunkApple
@testable import DeviceAuthoring

final class ScreenLibraryOnboardingTests: XCTestCase {
    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("screenpunk-onboarding-" + UUID().uuidString)
    }

    @MainActor func testBundledSamplesWorkWithoutAnAccountOrAgentAndLeaveOnboardingIntact() throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try ScreenLibrary(accountID: "local", rootDirectory: root, onboardNewLibrary: true)
        try library.installStarterScreensIfNeeded(StarterScreens.templates())
        try library.install(.init(title: "Private", files: [.init(path: "index.html", content: "Private edit")]),
                            requestID: "edit", replacing: "starter-nasa", selectInstalled: false)
        let revisions = library.state.screens.map(\.revision)
        let weather = try StarterScreens.Sample(.weather)
        let nasa = try StarterScreens.Sample(.nasa)
        XCTAssertEqual(weather.origins, ["https://api.weather.gov", "https://basemap.nationalmap.gov", "https://mapservices.weather.noaa.gov"])
        XCTAssertEqual(nasa.origins, ["https://images-assets.nasa.gov", "https://www.nasa.gov"])
        for sample in [weather, nasa] {
            let html = try XCTUnwrap(sample.store.assets["index.html"])
            XCTAssertEqual(html.mime, "text/html")
            XCTAssertFalse(String(decoding: html.data, as: UTF8.self).contains("Private edit"))
            XCTAssertEqual(sample.store.assets["app.js"]?.mime, "text/javascript")
            let session = try PublicReadSession(provisioning: sample.sources)
            session.cancel()
        }
        XCTAssertTrue(library.needsAgentSetup)
        XCTAssertNil(library.selectedForPresentation(hasCloudSession: false, localAgent: nil))
        XCTAssertEqual(library.state.screens.map(\.revision), revisions)
        XCTAssertTrue(library.instructionsSelected)
    }

    @MainActor func testGallerySettingsSurviveReopenAndStayWithInstalledScreen() throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try ScreenLibrary(accountID: "owner", rootDirectory: root)
        try library.installStarterScreensIfNeeded(StarterScreens.templates())
        let saved = try XCTUnwrap(library.state.screens.first)
        let other = try XCTUnwrap(library.state.screens.last)
        let feeds = try JSONDecoder().decode([GalleryFeed].self, from: Data(
            #"[{"id":"a","label":"First","history":false},{"id":"b","label":"Second","history":true}]"#.utf8))
        var prefs = GalleryPreferences()
        XCTAssertTrue(prefs.order.isEmpty)
        prefs.order = ["b", "a"]
        prefs.showRefresh = false
        let gallery = ScreenLibrary.Gallery(revision: saved.revision, feeds: feeds, preferences: prefs)
        try library.setGallery(gallery, for: saved.id)

        let reopened = try ScreenLibrary(accountID: "owner", rootDirectory: root)
        XCTAssertEqual(reopened.state.galleries?[saved.id], gallery)
        XCTAssertNil(reopened.state.galleries?[other.id])
        XCTAssertThrowsError(try reopened.setGallery(.init(revision: "old", feeds: feeds, preferences: prefs), for: saved.id))
        XCTAssertEqual(reopened.state.galleries?[saved.id], gallery)
    }

    @MainActor func testNewGuidePersistsAcrossSeedingNavigationAndGalleryDismissal() throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let initial = try ScreenLibrary(accountID: "one", rootDirectory: root, onboardNewLibrary: true)
        XCTAssertTrue(initial.needsAgentSetup)
        try initial.installStarterScreensIfNeeded(StarterScreens.templates())

        let library = try ScreenLibrary(accountID: "one", rootDirectory: root, onboardNewLibrary: true)
        let weather = StarterScreens.ids[0]
        XCTAssertEqual(library.rotationIDs, [ScreenLibrary.instructionsID])
        try library.select(offset: 1)
        try library.selectVisible(weather)
        try library.setScreenShown(false, id: ScreenLibrary.instructionsID)
        XCTAssertTrue(library.instructionsSelected)
        XCTAssertTrue(library.isScreenShown(ScreenLibrary.instructionsID))

        try library.activateTemporarily(id: "alert", screenID: weather, expiresAt: Date().addingTimeInterval(60))
        XCTAssertEqual(library.selected?.id, weather)
        try library.finishAgentSetup()
        XCTAssertTrue(library.needsAgentSetup)
        try library.endTemporary(id: "alert")
        XCTAssertTrue(library.instructionsSelected)

        try library.finishAgentSetup()
        XCTAssertTrue(library.galleryIntroPending)
        XCTAssertTrue(library.instructionsSelected)
        XCTAssertEqual(library.rotationIDs, StarterScreens.ids + [ScreenLibrary.instructionsID])
        try library.dismissGalleryIntro()

        let reopened = try ScreenLibrary(accountID: "one", rootDirectory: root, onboardNewLibrary: true)
        XCTAssertEqual(reopened.state.onboarding, .complete)
        XCTAssertTrue(reopened.instructionsSelected)
        try reopened.select(offset: 1)
        XCTAssertEqual(reopened.selected?.id, weather)
    }

    @MainActor func testExistingLibraryPreservesSelectionAndVisibilityWithoutGuide() throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = try ScreenLibrary(accountID: "one", rootDirectory: root)
        try legacy.installStarterScreensIfNeeded(StarterScreens.templates())
        let weather = StarterScreens.ids[0]
        try legacy.selectVisible(weather)
        try legacy.setScreenShown(false, id: ScreenLibrary.instructionsID)

        let reopened = try ScreenLibrary(accountID: "one", rootDirectory: root, onboardNewLibrary: true)
        XCTAssertFalse(reopened.needsAgentSetup)
        XCTAssertFalse(reopened.galleryIntroPending)
        XCTAssertEqual(reopened.selected?.revision, legacy.selected?.revision)
        XCTAssertFalse(reopened.isScreenShown(ScreenLibrary.instructionsID))
    }

    @MainActor func testRouteRequiresAnObservedListenerOrVerifiedLocalConnection() {
        let guide = ScreenLibrary.Onboarding.self
        XCTAssertFalse(guide.agentIsReady(route: .automatic, verifiedLocal: false, cloudListenerConnected: false))
        XCTAssertTrue(guide.agentIsReady(route: .automatic, verifiedLocal: true, cloudListenerConnected: false))
        XCTAssertTrue(guide.agentIsReady(route: .automatic, verifiedLocal: false, cloudListenerConnected: true))
        XCTAssertFalse(guide.agentIsReady(route: .local, verifiedLocal: false, cloudListenerConnected: true))
        XCTAssertFalse(guide.agentIsReady(route: .cloud, verifiedLocal: true, cloudListenerConnected: false))
        XCTAssertTrue(guide.agentIsReady(route: .local, verifiedLocal: true, cloudListenerConnected: false))
        XCTAssertTrue(guide.agentIsReady(route: .cloud, verifiedLocal: false, cloudListenerConnected: true))
    }

    #if DEBUG
    @MainActor func testDebugGuideResetChangesOnlyOnboarding() throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try ScreenLibrary(accountID: "one", rootDirectory: root, onboardNewLibrary: true)
        try library.installStarterScreensIfNeeded(StarterScreens.templates())
        try library.finishAgentSetup()
        try library.dismissGalleryIntro()
        try library.selectVisible(StarterScreens.ids[0])
        try library.setScreenShown(false, id: StarterScreens.ids[1])

        let before = library.state
        let receiptURL = root.appendingPathComponent("ScreenpunkOnboardingTestReceipt.json")
        try library.restartGuideForTesting(receiptURL: receiptURL)
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL)) as? [String: Any])
        XCTAssertEqual(receipt["stage"] as? String, "connectAgent")
        XCTAssertEqual(receipt["libraryMetadataPreserved"] as? Bool, true)
        XCTAssertEqual(receipt["screensPreserved"] as? Bool, true)
        XCTAssertEqual(receipt["selectionPreserved"] as? Bool, true)
        XCTAssertEqual(receipt["showPreferencesPreserved"] as? Bool, true)
        XCTAssertEqual(receipt["backupConsentPreserved"] as? Bool, true)
        XCTAssertEqual(receipt.count, 6)
        let reopened = try ScreenLibrary(accountID: "one", rootDirectory: root, onboardNewLibrary: true)
        XCTAssertEqual(reopened.state.onboarding, .connectAgent)
        XCTAssertEqual(reopened.state.selectedID, before.selectedID)
        XCTAssertEqual(reopened.state.hiddenScreenIDs, before.hiddenScreenIDs)
        XCTAssertEqual(reopened.state.bundledScreenSeeds, before.bundledScreenSeeds)
        XCTAssertEqual(reopened.state.screens.map(\.id), before.screens.map(\.id))
        XCTAssertEqual(reopened.state.screens.map(\.revision), before.screens.map(\.revision))
    }
    #endif
}
