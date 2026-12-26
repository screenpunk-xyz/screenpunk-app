import Foundation
import StoreKit
import XCTest
@testable import DeviceAuthoring

final class DeviceBillingWireTests: XCTestCase {

    func testRestoreFiltersOtherAccountsInEitherOrderAndDeduplicatesOwnedPurchases() {
        let owner = UUID(), previous = UUID()
        for tokens in [[previous, owner], [owner, previous]] {
            var selection = DeviceRestoreSelection(owner: owner, annual: "annual", credits: "credits")
            for token in tokens {
                XCTAssertEqual(selection.select(id: 1, product: "annual", token: token, unfinished: true), token == owner)
            }
            XCTAssertFalse(selection.select(id: 1, product: "annual", token: owner, unfinished: false))
            XCTAssertTrue(selection.hasCurrentAnnual)
            XCTAssertTrue(selection.sawUnmatchedAnnual)
        }
    }

    func testRestoreIsScopedToTheCurrentWalletAndKnownProducts() {
        let owner = UUID(), next = UUID()
        var selection = DeviceRestoreSelection(owner: next, annual: "annual", credits: "credits")
        XCTAssertFalse(selection.select(id: 1, product: "other", token: owner, unfinished: true))
        XCTAssertFalse(selection.sawUnmatchedAnnual)
        XCTAssertFalse(selection.select(id: 2, product: "annual", token: nil, unfinished: false))
        XCTAssertFalse(selection.select(id: 3, product: "annual", token: owner, unfinished: false))
        XCTAssertFalse(selection.select(id: 4, product: "credits", token: next, unfinished: false))
        XCTAssertFalse(selection.hasCurrentAnnual)
        XCTAssertTrue(selection.sawUnmatchedAnnual)
        XCTAssertTrue(selection.select(id: 5, product: "credits", token: next, unfinished: true))
        XCTAssertTrue(selection.select(id: 6, product: "annual", token: next, unfinished: false))
    }

    func testUnfinishedPurchasesCannotHideSyncForMissingPro() {
        let owner = UUID()
        var selection = DeviceRestoreSelection(owner: owner, annual: "annual", credits: "credits")
        XCTAssertFalse(selection.select(id: 1, product: "credits", token: UUID(), unfinished: true))
        XCTAssertFalse(selection.sawUnmatchedAnnual)
        XCTAssertTrue(selection.select(id: 2, product: "credits", token: owner, unfinished: true))
        XCTAssertTrue(selection.select(id: 3, product: "annual", token: owner, unfinished: true))
        XCTAssertFalse(selection.hasCurrentAnnual)
        XCTAssertFalse(selection.select(id: 3, product: "annual", token: owner, unfinished: false))
        XCTAssertTrue(selection.hasCurrentAnnual)
    }

    func testMismatchedAnnualCheckoutCannotConsumeCredits() {
        let owner = UUID()
        var selection = DeviceRestoreSelection(owner: owner, annual: "annual", credits: nil)
        XCTAssertFalse(selection.select(id: 1, product: "credits", token: owner, unfinished: true))
        XCTAssertFalse(selection.hasCurrentAnnual)
    }

    @MainActor func testReissuedProofCanFindEarlierDeliveryForExactOwnerAndTransaction() async throws {
        let suite = "screenpunk-expired-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let journal = DeviceBillingOperationJournal(preferences: defaults)
        journal.record(id: "a_rejected", owner: "me", transactionID: "1", proofDigest: "replay")
        journal.record(id: "b_delivered", owner: "me", transactionID: "1", proofDigest: "original")
        journal.record(id: "other", owner: "other", transactionID: "1", proofDigest: "original")
        journal.record(id: "renewal", owner: "me", transactionID: "2", proofDigest: "next")
        var checks = [String]()
        let id = await journal.confirmedFulfillment(owner: "me", transactionID: "1", current: { true }) { id in
            checks.append(id)
            return .init(schema_version: 1, operation: .init(operation_id: id,
                status: id == "b_delivered" ? .fulfilled : .rejected, safe_to_finish: id == "b_delivered"))
        }
        XCTAssertEqual(checks, ["a_rejected", "b_delivered"])
        XCTAssertEqual(id, "b_delivered")
        journal.clearFinished(owner: "me", transactionID: "1", confirmedID: try XCTUnwrap(id))
        XCTAssertFalse(journal.contains(owner: "me", transactionID: "1"))
        XCTAssertTrue(journal.contains(owner: "me", transactionID: "2"))
        XCTAssertTrue(journal.contains(owner: "other", transactionID: "1"))
    }

    @MainActor func testExpiredProofFailsClosedOnRejectedUnsafeMismatchedOrStaleReply() async throws {
        let suite = "screenpunk-expired-invalid-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let journal = DeviceBillingOperationJournal(preferences: defaults)
        journal.record(id: "expected", owner: "me", transactionID: "1", proofDigest: "original")
        for reason in ["rejected", "unsafe", "wrongID", "stale", "badSchema", "offline", "cleared"] {
            var current = true
            let id = await journal.confirmedFulfillment(owner: "me", transactionID: "1", current: { current }) { id in
                if reason == "offline" { throw AppUnavailable() }
                if reason == "stale" { current = false }
                if reason == "cleared" { journal.clear(owner: "me", transactionID: "1", proofDigest: "original") }
                return .init(schema_version: reason == "badSchema" ? 2 : 1, operation: .init(
                    operation_id: reason == "wrongID" ? "different" : id,
                    status: reason == "rejected" ? .rejected : .fulfilled, safe_to_finish: reason != "unsafe"))
            }
            XCTAssertNil(id, reason)
        }
    }

    private let bundleID = "xyz.screenpunk.ios"
    private let apiOrigin = "https://api.screenpunk.xyz"

    @MainActor func testLiveCheckoutRequiresProductionAppWalletAndOrigin() async {
        for (environment, bundle, origin, expected) in [
            (AppStore.Environment.production, bundleID, apiOrigin, DeviceCheckout.Outcome.allowed),
            (.sandbox, bundleID, apiOrigin, .environmentMismatch),
            (.production, "xyz.other", apiOrigin, .environmentMismatch),
            (.production, bundleID, "https://staging.screenpunk.xyz", .environmentMismatch),
            (.xcode, bundleID, apiOrigin, .xcode)
        ] {
            let result = await DeviceCheckout.check(
                installedBundleID: bundle, realm: .live, origin: origin,
                loadApp: { .verified(environment: environment, bundleID: bundle) },
                refreshApp: { XCTFail("Unexpected refresh"); return .unverified },
                syncStore: { XCTFail("Unexpected sync") }, sessionIsCurrent: { true })
            XCTAssertEqual(result, expected)
        }
    }

    func testWalletRealmRequiresExplicitLiveValue() throws {
        let decoder = JSONDecoder()
        func realm(_ extra: String) throws -> DeviceBillingRealm? {
            let json = #"{"schema_version":1,"availability":"unavailable","sales_enabled":false,"verification_available":false\#(extra)}"#
            return try decoder.decode(DeviceBillingStatusResponse.self, from: Data(json.utf8)).wallet_realm
        }
        XCTAssertNil(try realm(""))
        XCTAssertEqual(try realm(#","wallet_realm":"live""#), .live)
        XCTAssertEqual(try realm(#","wallet_realm":"test""#), .test)
        XCTAssertThrowsError(try realm(#","wallet_realm":"unknown""#))
    }

    private struct AppUnavailable: Error {}

    @MainActor func testCheckoutChecksVerifiedEvidenceWithoutRefresh() async {
        let cases: [(DeviceCheckout.Evidence, DeviceCheckout.Outcome)] = [
            (.verified(environment: .sandbox, bundleID: bundleID), .allowed),
            (.verified(environment: .production, bundleID: bundleID), .environmentMismatch),
            (.verified(environment: .xcode, bundleID: bundleID), .xcode),
            (.verified(environment: .sandbox, bundleID: "xyz.other"), .bundleMismatch),
        ]
        for (evidence, expected) in cases {
            let outcome = await DeviceCheckout.check(
                installedBundleID: bundleID, realm: .test, origin: apiOrigin, loadApp: { evidence },
                refreshApp: { XCTFail("A verified transaction must not be refreshed"); return .unverified },
                syncStore: { XCTFail("Unexpected App Store sync") }, sessionIsCurrent: { true }
            )
            XCTAssertEqual(outcome, expected)
        }
    }

    @MainActor func testCheckoutRefreshesOnceAfterRetrievalFailureOrUnverifiedEvidence() async {
        let cases: [(DeviceCheckout.Evidence, DeviceCheckout.Outcome)] = [
            (.verified(environment: .sandbox, bundleID: bundleID), .allowedAfterRefresh),
            (.verified(environment: .production, bundleID: bundleID), .environmentMismatch),
            (.verified(environment: .xcode, bundleID: bundleID), .xcode),
            (.verified(environment: .sandbox, bundleID: "xyz.other"), .bundleMismatch),
            (.unverified, .unverified),
        ]
        for sharedWasUnavailable in [true, false] {
            for (evidence, expected) in cases {
                var refreshes = 0
                let outcome = await DeviceCheckout.check(
                    installedBundleID: bundleID, realm: .test, origin: apiOrigin,
                    loadApp: {
                        if sharedWasUnavailable { throw AppUnavailable() }
                        return .unverified
                    },
                    refreshApp: { refreshes += 1; return evidence }, syncStore: { XCTFail("Unexpected App Store sync") }, sessionIsCurrent: { true }
                )
                XCTAssertEqual(outcome, expected)
                XCTAssertEqual(refreshes, 1)
            }
        }
        var refreshes = 0
        let failure = await DeviceCheckout.check(
            installedBundleID: bundleID, realm: .test, origin: apiOrigin, loadApp: { throw AppUnavailable() },
            refreshApp: { refreshes += 1; throw AppUnavailable() }, syncStore: { throw AppUnavailable() }, sessionIsCurrent: { true }
        )
        XCTAssertEqual(failure, .refreshFailed)
        XCTAssertEqual(refreshes, 1)
    }

    @MainActor func testCheckoutRequiresFreshSignedSandboxEvidenceAfterSync() async {
        let cases: [(DeviceCheckout.Evidence, DeviceCheckout.Outcome)] = [
            (.verified(environment: .sandbox, bundleID: bundleID), .allowedAfterSync),
            (.verified(environment: .sandbox, bundleID: "xyz.other"), .bundleMismatch),
            (.verified(environment: .production, bundleID: bundleID), .environmentMismatch),
            (.verified(environment: .xcode, bundleID: bundleID), .xcode),
            (.unverified, .unverified),
        ]
        for (evidence, expected) in cases {
            var steps: [String] = []
            let result = await DeviceCheckout.check(
                installedBundleID: bundleID, realm: .test, origin: apiOrigin,
                loadApp: {
                    steps.append("read")
                    if steps.count == 1 { throw AppUnavailable() }
                    return evidence
                },
                refreshApp: { steps.append("refresh"); throw AppUnavailable() },
                syncStore: { steps.append("sync") }, sessionIsCurrent: { true }
            )
            XCTAssertEqual(steps, ["read", "refresh", "sync", "read"])
            XCTAssertEqual(result, expected)
        }
    }

    @MainActor func testCheckoutStopsOnSyncCancellationStaleSessionOrFailedRead() async {
        for expected in [DeviceCheckout.Outcome.cancelled, .staleSession, .refreshFailed] {
            var current = true
            var reads = 0
            var syncs = 0
            let result = await DeviceCheckout.check(
                installedBundleID: bundleID, realm: .test, origin: apiOrigin,
                loadApp: { reads += 1; throw AppUnavailable() },
                refreshApp: { throw AppUnavailable() },
                syncStore: {
                    syncs += 1
                    if expected == .cancelled { throw StoreKitError.userCancelled }
                    if expected == .staleSession { current = false }
                }, sessionIsCurrent: { current }
            )
            XCTAssertEqual(result, expected)
            XCTAssertEqual(syncs, 1)
            XCTAssertEqual(reads, expected == .refreshFailed ? 2 : 1)
        }
    }

    @MainActor func testCheckoutCancelsWithoutRetryingOrAcceptingLateSuccess() async {
        let errors: [Error] = [
            StoreKitError.userCancelled,
            StoreKitError.systemError(CancellationError()),
            StoreKitError.networkError(URLError(.cancelled)),
            SKError(.paymentCancelled),
        ]
        for error in errors {
            let outcome = await DeviceCheckout.check(
                installedBundleID: bundleID, realm: .test, origin: apiOrigin, loadApp: { throw error },
                refreshApp: { XCTFail("A cancelled retrieval must not be refreshed"); return .unverified },
                syncStore: { XCTFail("Unexpected App Store sync") }, sessionIsCurrent: { true }
            )
            XCTAssertEqual(outcome, .cancelled)
        }

        let cancelledRefresh = await DeviceCheckout.check(
            installedBundleID: bundleID, realm: .test, origin: apiOrigin, loadApp: { throw AppUnavailable() },
            refreshApp: { throw StoreKitError.userCancelled }, syncStore: { XCTFail("Unexpected App Store sync") }, sessionIsCurrent: { true }
        )
        XCTAssertEqual(cancelledRefresh, .cancelled)

        let cancelledTask = await Task { @MainActor in
            await DeviceCheckout.check(
                installedBundleID: bundleID, realm: .test, origin: apiOrigin, loadApp: { throw AppUnavailable() },
                refreshApp: {
                    await Task.yield()
                    withUnsafeCurrentTask { $0?.cancel() }
                    return .verified(environment: .sandbox, bundleID: bundleID)
                },
                syncStore: { XCTFail("Unexpected App Store sync") }, sessionIsCurrent: { true }
            )
        }.value
        XCTAssertEqual(cancelledTask, .cancelled)
    }

    @MainActor func testCheckoutFencesSessionBeforeAndAfterRefresh() async {
        var currentSession = true
        let staleLoad = await DeviceCheckout.check(
            installedBundleID: bundleID, realm: .test, origin: apiOrigin,
            loadApp: { await Task.yield(); currentSession = false; throw AppUnavailable() },
            refreshApp: { XCTFail("A stale checkout must not prompt"); return .unverified },
            syncStore: { XCTFail("Unexpected App Store sync") }, sessionIsCurrent: { currentSession }
        )
        XCTAssertEqual(staleLoad, .staleSession)

        currentSession = true
        let staleRefresh = await DeviceCheckout.check(
            installedBundleID: bundleID, realm: .test, origin: apiOrigin, loadApp: { throw AppUnavailable() },
            refreshApp: {
                await Task.yield()
                currentSession = false
                return .verified(environment: .sandbox, bundleID: bundleID)
            },
            syncStore: { XCTFail("Unexpected App Store sync") }, sessionIsCurrent: { currentSession }
        )
        XCTAssertEqual(staleRefresh, .staleSession)
    }

    func testCreditsPanelAndNewPurchasePolicyFollowVerifiedPlan() {
        let emptyFree = DeviceBillingFinancial(proActive: false, monthlyCredits: 0, purchasedCredits: 0, version: 1)
        XCTAssertFalse(emptyFree.showsCredits)
        XCTAssertTrue(emptyFree.allowsNewPurchase(.proAnnual))
        XCTAssertFalse(emptyFree.allowsNewPurchase(.credits1000))

        let freeWithCredits = DeviceBillingFinancial(proActive: false, monthlyCredits: 0, purchasedCredits: 37, version: 2)
        XCTAssertTrue(freeWithCredits.showsCredits)
        XCTAssertNil(freeWithCredits.visibleMonthlyCredits)
        XCTAssertEqual(freeWithCredits.purchasedCredits, 37)
        XCTAssertFalse(freeWithCredits.allowsNewPurchase(.credits1000))

        let pro = DeviceBillingFinancial(proActive: true, monthlyCredits: 0, purchasedCredits: 0, version: 3)
        XCTAssertTrue(pro.showsCredits)
        XCTAssertEqual(pro.visibleMonthlyCredits, 0)
        XCTAssertFalse(pro.allowsNewPurchase(.proAnnual))
        XCTAssertTrue(pro.allowsNewPurchase(.credits1000))
    }

    private let customer = "{\"app_account_token\":\"6E715884-53C9-4F1B-84F0-DF4713A47B17\"}"
    private let catalog = "{\"pro_annual_product_id\":\"test.pro\",\"credits_1000_product_id\":\"test.credits\"}"

    private func status(availability: String = "ready", sales: Bool = true, verification: Bool = true,
                        entitlements: String = "{\"customer_id\":\"c\",\"wallet_version\":3,\"entitlements\":[]}",
                        balance: String = "{\"customer_id\":\"c\",\"wallet_version\":3,\"included\":{\"available\":\"0\"},\"purchased\":{\"available\":\"120\"}}") throws -> DeviceBillingStatusResponse {
        try JSONDecoder().decode(DeviceBillingStatusResponse.self, from: Data("""
        {"schema_version":1,"availability":"\(availability)","sales_enabled":\(sales),"verification_available":\(verification),"customer":\(customer),"catalog":\(catalog),"entitlements":\(entitlements),"balance":\(balance)}
        """.utf8))
    }

    func testFreeAccountUsesActualZeroAllowanceAndExistingPurchasedBalance() throws {
        let value = try status()
        XCTAssertTrue(value.ready)
        XCTAssertEqual(value.entitlements?.proActive, false)
        XCTAssertEqual(value.balance?.included.available, 0)
        XCTAssertEqual(value.balance?.purchased.available, 120)
    }

    func testBackupAccessUsesExactActiveGrantAndDistinguishesUnknown() throws {
        let formatter = ISO8601DateFormatter()
        let from = try XCTUnwrap(formatter.date(from: "2026-11-01T00:00:00Z"))
        let until = try XCTUnwrap(formatter.date(from: "2026-11-08T00:00:00Z"))
        func access(key: String = "screenpunk_cloud_backups", end: String = "2026-11-08T00:00:00.000Z",
                    at date: Date) throws -> DeviceBackupAccess? {
            let response = """
            {"customer_id":"c","wallet_version":3,"entitlements":[{"key":"\(key)","tier":"pro","valid_from":"2026-11-01T00:00:00.000Z","valid_until":"\(end)"}]}
            """
            return try status(entitlements: response).entitlements?.backupAccess(at: date)
        }

        XCTAssertEqual(try access(at: from.addingTimeInterval(-1)), .inactive)
        XCTAssertEqual(try access(at: from), .active(until: until))
        XCTAssertEqual(try access(at: until.addingTimeInterval(-1)), .active(until: until))
        XCTAssertEqual(try access(at: until), .inactive)
        XCTAssertEqual(try access(key: "screenpunk_cloud_devices_over_three", at: from), .inactive)
        XCTAssertEqual(try access(end: "malformed", at: from), .unknown)
        XCTAssertEqual(DeviceBackupAccess.active(until: until).current(at: until), .unknown)
        XCTAssertEqual(DeviceBackupAccess.inactive.current(at: until), .inactive)
    }

    func testOnlyAuthoritativeBackupDenialsDisableConsent() {
        XCTAssertTrue(DeviceBackupAccess.isVerifiedDenial(enabled: false, reason: "pro_required"))
        XCTAssertFalse(DeviceBackupAccess.isVerifiedDenial(enabled: true, reason: "pro_required"))
        XCTAssertFalse(DeviceBackupAccess.isVerifiedDenial(enabled: false, reason: "billing_unavailable"))
        XCTAssertFalse(DeviceBackupAccess.isVerifiedDenial(enabled: false, reason: "storage_unavailable"))
        XCTAssertTrue(DeviceBackupAccess.isVerifiedDenial(status: 403, code: "not_entitled"))
        XCTAssertFalse(DeviceBackupAccess.isVerifiedDenial(status: 503, code: "offline"))
        XCTAssertFalse(DeviceBackupAccess.isVerifiedDenial(status: 403, code: "unauthorized"))
    }

    func testBackupPromptRequiresExplicitMatchingProPurchaseAndVerifiedGrant() throws {
        let now = Date(timeIntervalSince1970: 1000)
        var consent = DeviceBackupUpgradeConsent()
        consent.match(productID: "annual", transactionID: 1, purchasedAt: now, isNewPurchase: true)
        consent.confirmFulfillment(transactionID: 1)
        consent.offerIfReady(hasProGrant: true, backupsEnabled: false)
        XCTAssertNil(consent.promptID)

        consent.start(productID: "annual", at: now)
        consent.match(productID: "annual", transactionID: 2, purchasedAt: now.addingTimeInterval(-1), isNewPurchase: true)
        consent.match(productID: "credits", transactionID: 3, purchasedAt: now, isNewPurchase: true)
        consent.match(productID: "annual", transactionID: 4, purchasedAt: now, isNewPurchase: false)
        consent.confirmFulfillment(transactionID: 4)
        consent.acceptCheckout()
        consent.offerIfReady(hasProGrant: true, backupsEnabled: false)
        XCTAssertNil(consent.promptID)

        consent.match(productID: "annual", transactionID: 5, purchasedAt: now, isNewPurchase: true)
        consent.confirmFulfillment(transactionID: 5)
        consent.offerIfReady(hasProGrant: false, backupsEnabled: false)
        XCTAssertNil(consent.promptID)
        consent.offerIfReady(hasProGrant: true, backupsEnabled: false)
        let prompt = try XCTUnwrap(consent.promptID)
        consent.confirmFulfillment(transactionID: 5)
        consent.offerIfReady(hasProGrant: true, backupsEnabled: false)
        XCTAssertEqual(consent.promptID, prompt)
        XCTAssertFalse(consent.consume(UUID()))
        XCTAssertTrue(consent.consume(prompt))
        consent.confirmFulfillment(transactionID: 5)
        consent.offerIfReady(hasProGrant: true, backupsEnabled: false)
        XCTAssertNil(consent.promptID)
    }

    func testBackupPromptWaitsForCheckoutAndDiscardsCancelledOrSupersededMatch() {
        let now = Date(timeIntervalSince1970: 1000)
        var consent = DeviceBackupUpgradeConsent()
        consent.start(productID: "annual", at: now)
        consent.match(productID: "annual", transactionID: 1, purchasedAt: now, isNewPurchase: true)
        consent.confirmFulfillment(transactionID: 1)
        consent.offerIfReady(hasProGrant: true, backupsEnabled: false)
        XCTAssertNil(consent.promptID)
        consent.abandonPurchase()
        consent.acceptCheckout()
        consent.offerIfReady(hasProGrant: true, backupsEnabled: false)
        XCTAssertNil(consent.promptID)

        consent.start(productID: "annual", at: now)
        consent.match(productID: "annual", transactionID: 1, purchasedAt: now, isNewPurchase: true)
        consent.confirmFulfillment(transactionID: 1)
        consent.acceptCheckout(transactionID: 2)
        consent.offerIfReady(hasProGrant: true, backupsEnabled: false)
        XCTAssertNil(consent.promptID)
        consent.match(productID: "annual", transactionID: 2, purchasedAt: now, isNewPurchase: true)
        consent.confirmFulfillment(transactionID: 2)
        consent.offerIfReady(hasProGrant: true, backupsEnabled: true)
        consent.offerIfReady(hasProGrant: true, backupsEnabled: false)
        XCTAssertNil(consent.promptID)
    }

    func testPinnedLegacyCheckoutCanMatchFreshResubscribeButNotAnOldOrDifferentPurchase() {
        let storeDate = Date(timeIntervalSince1970: 1000)
        var consent = DeviceBackupUpgradeConsent()
        consent.start(productID: "annual", at: storeDate.addingTimeInterval(0.0008))
        consent.acceptCheckout(transactionID: 2)
        consent.match(productID: "annual", transactionID: 2, purchasedAt: storeDate.addingTimeInterval(-0.001),
                      isNewPurchase: false, allowPinnedCheckout: true)
        consent.match(productID: "annual", transactionID: 1, purchasedAt: storeDate,
                      isNewPurchase: false, allowPinnedCheckout: true)
        consent.match(productID: "annual", transactionID: 2, purchasedAt: storeDate, isNewPurchase: false)
        consent.confirmFulfillment(transactionID: 1)
        consent.confirmFulfillment(transactionID: 2)
        consent.offerIfReady(hasProGrant: true, backupsEnabled: false)
        XCTAssertNil(consent.promptID)

        consent.match(productID: "annual", transactionID: 2, purchasedAt: storeDate,
                      isNewPurchase: false, allowPinnedCheckout: true)
        consent.confirmFulfillment(transactionID: 2)
        consent.offerIfReady(hasProGrant: true, backupsEnabled: false)
        XCTAssertNotNil(consent.promptID)
    }

    func testProAndWalletMustBeCoherentBeforeDisplayingFinancialState() throws {
        let entitlements = "{\"customer_id\":\"c\",\"wallet_version\":3,\"entitlements\":[{\"key\":\"screenpunk_cloud_backups\",\"tier\":\"pro\"}]}"
        XCTAssertEqual(try status(entitlements: entitlements).entitlements?.proActive, true)
        XCTAssertFalse(try status(entitlements: entitlements, balance: "{\"customer_id\":\"other\",\"wallet_version\":3,\"included\":{\"available\":\"0\"},\"purchased\":{\"available\":\"120\"}}").ready)
        XCTAssertFalse(try status(entitlements: entitlements, balance: "{\"customer_id\":\"c\",\"wallet_version\":4,\"included\":{\"available\":\"0\"},\"purchased\":{\"available\":\"120\"}}").ready)
    }

    func testMissingWalletStillCarriesVerificationCatalogWithoutInventingBalance() throws {
        let value = try status(availability: "unavailable", sales: false, entitlements: "null", balance: "null")
        XCTAssertFalse(value.ready)
        XCTAssertFalse(value.sales_enabled)
        XCTAssertTrue(value.verification_available)
        XCTAssertNotNil(value.customer)
        XCTAssertNotNil(value.knownCatalog)
        XCTAssertNil(value.balance)
    }

    func testMalformedCreditUnitsAreRejected() {
        for units in ["-1", "+1", "01", "9007199254740992", "1.0"] {
            XCTAssertThrowsError(try status(balance: "{\"customer_id\":\"c\",\"wallet_version\":3,\"included\":{\"available\":\"\(units)\"},\"purchased\":{\"available\":\"0\"}}"))
        }
    }

    func testFinishRequiresBothFulfillmentAndServerPermission() throws {
        for (status, flag, expected) in [("pending", true, false), ("review_required", true, false), ("fulfilled", false, false), ("fulfilled", true, true)] {
            let wire = "{\"schema_version\":1,\"operation\":{\"operation_id\":\"op_1\",\"status\":\"\(status)\",\"safe_to_finish\":\(flag)}}"
            let result = try JSONDecoder().decode(DeviceBillingOperationResponse.self, from: Data(wire.utf8))
            XCTAssertEqual(result.operation.safeToFinish, expected)
        }
        for id in ["../other", "other/id", "other?query=1", ".", "x\n"] {
            XCTAssertFalse(DeviceBillingOperationResponse.Operation.validID(id))
        }
    }

    func testBillingCompletionHintRequiresVersionAndScopedOperationShape() {
        func decode(_ event: String) -> DeviceBillingUpdateNotice? { DeviceBillingUpdateNotice.decode(Data(event.utf8)) }
        XCTAssertEqual(decode(#"{"type":"billing.updated","schema_version":1,"event_id":"event-1","operation_id":"op-1"}"#)?.operation_id, "op-1")
        XCTAssertNil(decode(#"{"type":"billing.updated","schema_version":2,"event_id":"event-1","operation_id":"op-1"}"#))
        XCTAssertNil(decode(#"{"type":"billing.updated","schema_version":1,"event_id":"event-1","operation_id":"../../op-1"}"#))
        XCTAssertNil(decode(#"{"type":"billing.updated","schema_version":1,"operation_id":"op-1"}"#))
    }

    func testPendingOperationJournalSeparatesAccountRealmAndSignedSnapshot() throws {
        let suite = "ScreenpunkBillingTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = DeviceBillingOperationJournal.digest("signed transaction")
        let updated = DeviceBillingOperationJournal.digest("updated signed transaction")
        let journal = DeviceBillingOperationJournal(preferences: defaults)
        journal.record(id: "op_1", owner: "A-staging", transactionID: "7", proofDigest: first)
        journal.record(id: "op_2", owner: "A-staging", transactionID: "7", proofDigest: updated)
        let reopened = DeviceBillingOperationJournal(preferences: defaults)
        XCTAssertEqual(reopened.operationID(owner: "A-staging", transactionID: "7", proofDigest: first), "op_1")
        XCTAssertNil(reopened.operationID(owner: "A-production", transactionID: "7", proofDigest: first))
        XCTAssertNil(reopened.operationID(owner: "B-staging", transactionID: "7", proofDigest: first))
        XCTAssertTrue(reopened.contains(owner: "A-staging", transactionID: "7", operationID: "op_2"))
        reopened.clear(owner: "A-staging", transactionID: "7", proofDigest: first)
        XCTAssertFalse(reopened.contains(owner: "A-staging", transactionID: "7", operationID: "op_1"))
        XCTAssertEqual(reopened.operationID(owner: "A-staging", transactionID: "7", proofDigest: updated), "op_2")
    }
    func testDeletedAccountJournalRetiresOnlyKnownOwnersAndFencesLateWrites() throws {
        let suite = "screenpunk-deletion-journal-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let journal = DeviceBillingOperationJournal(preferences: defaults)
        let origin = "https://staging.screenpunk.xyz"
        let target = origin + "\u{0}A\u{0}old-account-token"
        let other = origin + "\u{0}B\u{0}other-token"
        let fresh = origin + "\u{0}A\u{0}new-account-token"
        let unknownKey = "screenpunk.billing.operation.v1.unknown"
        defaults.set(["proof": "legacy-unknown"], forKey: unknownKey)
        journal.record(id: "op_1", owner: target, transactionID: "1", proofDigest: "proof")
        journal.record(id: "op_2", owner: other, transactionID: "2", proofDigest: "proof")
        journal.removeAccount(origin: origin, accountID: "A", activeOwner: target)
        XCTAssertFalse(journal.contains(owner: target, transactionID: "1"))
        XCTAssertTrue(journal.contains(owner: other, transactionID: "2"))
        XCTAssertNotNil(defaults.dictionary(forKey: unknownKey))
        journal.record(id: "op_late", owner: target, transactionID: "3", proofDigest: "proof")
        XCTAssertFalse(journal.contains(owner: target, transactionID: "3"))
        journal.record(id: "op_fresh", owner: fresh, transactionID: "4", proofDigest: "proof")
        XCTAssertTrue(journal.contains(owner: fresh, transactionID: "4"))
    }

}
