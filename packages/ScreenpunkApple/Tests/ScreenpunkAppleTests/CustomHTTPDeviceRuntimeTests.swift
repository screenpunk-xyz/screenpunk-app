import Foundation
import XCTest
#if os(macOS)
import AppKit
import WebKit
#endif
import ScreenpunkCore
@testable import ScreenpunkApple

final class CustomHTTPDeviceRuntimeTests: XCTestCase {
    private let alias = "generator"
    private let screenID = "installed-one"
    private let owner = "owner"

    func testJSONPostRequiresExplicitHTTPSReviewAndCannotBeRunByConnectionTest() async throws {
        let (vault, manifest, declaration) = try postConfiguration()
        let transport = ProbeTransport(.init(status: 200, body: Data(#"{"answer":"test"}"#.utf8)))
        let runtime = broker(vault: vault, manifest: manifest, transport: transport)
        let body: [String: Any] = ["model": "local-model", "messages": [["role": "user", "content": "hello"]]]
        let generation = try XCTUnwrap(vault.status(owner: owner, declaration: declaration)?.generation)

        XCTAssertThrowsError(try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias,
                                               expectedGeneration: generation))
        XCTAssertThrowsError(try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias,
                                               permitJSONPost: true))
        do { _ = try await runtime.requestJSONPost(alias: alias, operation: "chat", body: body); XCTFail() }
        catch { XCTAssertEqual(error as? ConnectionFailure, .permissionRequired) }
        let sendsBeforeApproval = await transport.sends
        XCTAssertEqual(sendsBeforeApproval, 0)

        try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias,
                          expectedGeneration: generation, permitJSONPost: true)
        do { try await runtime.test(alias: alias, operation: "chat"); XCTFail() }
        catch { XCTAssertEqual(error as? CustomHTTPConnectionTestFailure, .screenAccessRequired) }
        do { _ = try await runtime.request(alias: alias, operation: "chat", parameters: [:]); XCTFail() }
        catch { XCTAssertEqual(error as? ConnectionFailure, .permissionRequired) }
        do { _ = try await runtime.requestJSONPost(alias: alias, operation: "telemetry", body: body); XCTFail() }
        catch { XCTAssertEqual(error as? ConnectionFailure, .permissionRequired) }
        do {
            _ = try await runtime.requestJSONPost(alias: alias, operation: "chat", body: ["messages": ["fixture-token"]])
            XCTFail("The configured bearer must remain in the Authorization header")
        } catch { XCTAssertEqual(error as? ConnectionFailure, .permissionRequired) }
        let sendsBeforeExplicitRequest = await transport.sends
        XCTAssertEqual(sendsBeforeExplicitRequest, 0)

        _ = try await runtime.requestJSONPost(alias: alias, operation: "chat", body: body)
        let captured = await transport.last
        let sent = try XCTUnwrap(captured)
        XCTAssertEqual(sent.url.absoluteString, "https://example.test/v1/chat/completions")
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(sent.headers["Authorization"], "Bearer fixture-token")
        XCTAssertEqual(sent.timeout, 60)
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(sent.body)) as? [String: Any])
        XCTAssertEqual(decoded["model"] as? String, "local-model")
        XCTAssertEqual(decoded["messages"] as? [[String: String]], [["role": "user", "content": "hello"]])

        _ = try await runtime.request(alias: alias, operation: "telemetry", parameters: [:])
        let get = await transport.last
        XCTAssertEqual(get?.method, "GET")
        XCTAssertNil(get?.body)
        XCTAssertEqual(get?.timeout, TimeInterval(ConnectionBounds.httpTimeoutSeconds))

        var changed = manifest
        changed.connections[0].customHTTP?.operations[2].path = "/another-path"
        let changedRuntime = broker(vault: vault, manifest: changed, transport: transport)
        do { _ = try await changedRuntime.requestJSONPost(alias: alias, operation: "chat", body: body); XCTFail() }
        catch { XCTAssertEqual(error as? ConnectionFailure, .permissionRequired) }

        try vault.save(owner: owner, declaration: declaration, fields: ["server": "https://other.example.test", "tag": "weekly"],
                       secret: "different-fixture-token", allowInsecureHTTP: false)
        XCTAssertFalse(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
        XCTAssertThrowsError(try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias,
                                               expectedGeneration: generation, permitJSONPost: true))
        XCTAssertThrowsError(try vault.save(owner: owner, declaration: declaration, fields: ["server": "http://192.168.0.50", "tag": "weekly"],
                                            secret: "fixture-token", allowInsecureHTTP: true))
        let total = await transport.sends
        XCTAssertEqual(total, 2)
    }

    func testJSONPostClassifiesOnlySafeUpstreamCodesAndNeverRetries() async throws {
        let (vault, manifest, declaration) = try postConfiguration()
        let generation = try XCTUnwrap(vault.status(owner: owner, declaration: declaration)?.generation)
        try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias,
                          expectedGeneration: generation, permitJSONPost: true)
        let failures: [(Int, String, CustomHTTPPostFailure)] = [
            (404, #"{"error":{"code":"model_not_found","message":"fixture-token"}}"#, .modelUnavailable),
            (400, #"{"error":{"code":"model_unavailable","message":"fixture-token"}}"#, .modelUnavailable),
            (404, #"{"error":{"code":"not_found","message":"model_not_found"}}"#, .rejected),
            (400, "fixture-token", .rejected),
            (401, "fixture-token", .unauthorized),
            (403, "fixture-token", .unauthorized),
            (429, "fixture-token", .unavailable),
            (502, "fixture-token", .unavailable)
        ]
        for (status, response, expected) in failures {
            let transport = ProbeTransport(.init(status: status, body: Data(response.utf8)))
            let runtime = broker(vault: vault, manifest: manifest, transport: transport)
            do { _ = try await runtime.requestJSONPost(alias: alias, operation: "chat", body: [:] as [String: Any]); XCTFail() }
            catch { XCTAssertEqual((error as? CustomHTTPPostFailure)?.rawValue, expected.rawValue) }
            let count = await transport.sends
            XCTAssertEqual(count, 1)
        }

        for (status, response, expected) in [(307, "{}", ConnectionFailure.deniedEgress),
                                             (200, #"{"echo":"Bearer fixture-token"}"#, .permissionRequired)] {
            let transport = ProbeTransport(.init(status: status, body: Data(response.utf8)))
            let runtime = broker(vault: vault, manifest: manifest, transport: transport)
            do { _ = try await runtime.requestJSONPost(alias: alias, operation: "chat", body: [:] as [String: Any]); XCTFail() }
            catch { XCTAssertEqual(error as? ConnectionFailure, expected) }
            let count = await transport.sends
            XCTAssertEqual(count, 1)
        }

        let dropped = ProbeTransport(.init(status: 200, body: Data())) { throw ConnectionFailure.deviceOffline }
        let offline = broker(vault: vault, manifest: manifest, transport: dropped)
        do { _ = try await offline.requestJSONPost(alias: alias, operation: "chat", body: [:] as [String: Any]); XCTFail() }
        catch { XCTAssertEqual((error as? CustomHTTPPostFailure)?.rawValue, CustomHTTPPostFailure.unavailable.rawValue) }
        let droppedCount = await dropped.sends
        XCTAssertEqual(droppedCount, 1)
    }

    func testNativeDiagnosticsClassifyHTTPWithoutChangingTheScreenContract() async throws {
        let (vault, manifest, _) = try configured()
        let body = Data("fixture-token private response".utf8)
        let examples: [(Int, Data, CustomHTTPConnectionTestFailure, ConnectionFailure)] = [
            (401, body, .unauthorized, .deviceOffline),
            (403, body, .forbidden, .deviceOffline),
            (404, body, .httpStatus(404), .deviceOffline),
            (503, body, .httpStatus(503), .deviceOffline),
            (302, body, .redirectBlocked, .deniedEgress),
            (200, body, .invalidResponse, .validationFailed),
            (200, Data(#"{"bearer":"fixture-token"}"#.utf8), .invalidResponse, .permissionRequired),
        ]
        for (status, response, nativeError, screenError) in examples {
            let transport = ProbeTransport(.init(status: status, body: response))
            let runtime = broker(vault: vault, manifest: manifest, transport: transport)
            do {
                try await runtime.test(alias: alias, operation: "telemetry")
                XCTFail("Native test unexpectedly succeeded for HTTP \(status)")
            } catch {
                XCTAssertEqual(error as? CustomHTTPConnectionTestFailure, nativeError)
                XCTAssertFalse(nativeError.message.contains("fixture-token"))
                XCTAssertFalse(nativeError.message.contains("private response"))
            }
            do {
                _ = try await runtime.request(alias: alias, operation: "telemetry", parameters: [:])
                XCTFail("Screen request unexpectedly succeeded for HTTP \(status)")
            } catch {
                XCTAssertEqual(error as? ConnectionFailure, screenError)
            }
            let sends = await transport.sends
            XCTAssertEqual(sends, 2)
        }
    }

    func testNativeDiagnosticsUseExistingApprovalAndDestinationChecks() async throws {
        let (vault, manifest, _) = try configured()
        let transport = ProbeTransport(.init(status: 200, body: Data("{}".utf8)))
        let unresolved = broker(vault: vault, manifest: manifest, transport: transport, addresses: [])
        do {
            try await unresolved.test(alias: alias, operation: "telemetry")
            XCTFail("Unresolved destination was admitted")
        } catch { XCTAssertEqual(error as? CustomHTTPConnectionTestFailure, .addressResolutionFailed) }

        let blocked = broker(vault: vault, manifest: manifest, transport: transport, addresses: ["127.0.0.1"])
        do {
            try await blocked.test(alias: alias, operation: "telemetry")
            XCTFail("Blocked destination was admitted")
        } catch { XCTAssertEqual(error as? CustomHTTPConnectionTestFailure, .destinationBlocked) }

        try vault.revoke(owner: owner, screenID: screenID, alias: alias)
        let revoked = CustomHTTPDeviceRuntime(owner: owner, screenID: screenID, manifest: manifest,
            vault: vault, transport: transport, resolver: TestResolver(addresses: []),
            accessRequired: { _ in XCTFail("Settings test opened the on-screen permission prompt") })
        do {
            try await revoked.test(alias: alias, operation: "telemetry")
            XCTFail("Revoked screen permission was bypassed")
        } catch { XCTAssertEqual(error as? CustomHTTPConnectionTestFailure, .screenAccessRequired) }
        let sends = await transport.sends
        XCTAssertEqual(sends, 0)
    }

    func testNativeTransportDistinguishesObservedPinTrustAndNetworkFailures() {
        XCTAssertEqual(URLSessionHTTPTransport.diagnosis(for: .cancelled, challengeRejection: .pinMismatch), .pinMismatch)
        XCTAssertEqual(URLSessionHTTPTransport.diagnosis(for: .cancelled, challengeRejection: nil), .unreachable)
        XCTAssertEqual(URLSessionHTTPTransport.diagnosis(for: .serverCertificateUntrusted, challengeRejection: nil), .certificateRejected)
        XCTAssertEqual(URLSessionHTTPTransport.diagnosis(for: .secureConnectionFailed, challengeRejection: nil), .secureConnectionFailed)
        XCTAssertEqual(URLSessionHTTPTransport.diagnosis(for: .userAuthenticationRequired, challengeRejection: nil), .authenticationRequired)
        XCTAssertEqual(URLSessionHTTPTransport.diagnosis(for: .dnsLookupFailed, challengeRejection: nil), .addressResolutionFailed)
        XCTAssertEqual(URLSessionHTTPTransport.diagnosis(for: .timedOut, challengeRejection: nil), .timedOut)
    }

    func testOwnerConfiguresReusableRecordAndScreenApprovalsStaySeparate() throws {
        let (vault, manifest, declaration) = try configured()
        XCTAssertTrue(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
        XCTAssertFalse(vault.isApproved(owner: owner, screenID: "installed-two", manifest: manifest, alias: alias))
        XCTAssertFalse(vault.isApproved(owner: "other", screenID: screenID, manifest: manifest, alias: alias))
        XCTAssertEqual(vault.status(owner: owner, declaration: declaration)?.fields,
                       ["server": "https://example.test", "tag": "weekly"])
        XCTAssertTrue(vault.status(owner: owner, declaration: declaration)?.hasCredential == true)
        XCTAssertEqual(vault.savedServices(owner: owner).map(\.id), [declaration.id])
        var secondManifest = manifest
        secondManifest.connections[0].customHTTP?.operations[0].path = "/api/history"
        try vault.approve(owner: owner, screenID: "installed-two", manifest: secondManifest, alias: alias)
        XCTAssertFalse(vault.isApproved(owner: owner, screenID: screenID, manifest: secondManifest, alias: alias))

        try vault.revoke(owner: owner, screenID: screenID, alias: alias)
        XCTAssertFalse(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
        XCTAssertTrue(vault.isApproved(owner: owner, screenID: "installed-two", manifest: secondManifest, alias: alias))

        try vault.save(owner: owner, declaration: declaration,
                       fields: ["server": "https://example.test", "tag": "daily"], allowInsecureHTTP: false)
        XCTAssertFalse(vault.isApproved(owner: owner, screenID: "installed-two", manifest: secondManifest, alias: alias))
        XCTAssertThrowsError(try vault.save(owner: owner, declaration: declaration,
                                           fields: ["server": "https://different.test", "tag": "daily"], allowInsecureHTTP: false))
        try vault.removeOwner(owner)
        XCTAssertTrue(vault.savedServices(owner: owner).isEmpty)
    }

    func testApproveProposedReadCreatesOnlyTheReviewedConnectionAndScreenGrant() throws {
        let vault = CustomHTTPDeviceVault(store: MemoryCredentialStore())
        let (_, base, _) = try configured()
        let declaration = CustomHTTPDeclaration(id: "status", version: 1, label: "Status",
            fields: [.init(id: "origin", label: "Server", type: "url")], originField: "origin",
            operations: [.init(name: "read", path: "/status")])
        var manifest = base
        manifest.connections = [.init(alias: alias, required: true, customHTTP: declaration)]
        let fields = ["origin":"https://status.example"]
        XCTAssertFalse(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
        try vault.approveNewReadConnection(owner: owner, screenID: screenID, alias: alias, declaration: declaration, fields: fields)
        XCTAssertTrue(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
        XCTAssertThrowsError(try vault.approveNewReadConnection(owner: owner, screenID: "another", alias: alias,
            declaration: declaration, fields: ["origin":"https://other.example"]))
        XCTAssertEqual(vault.status(owner: owner, declaration: declaration)?.fields, fields)
        XCTAssertFalse(vault.isApproved(owner: owner, screenID: "another", manifest: manifest, alias: alias))
    }

    func testUnconfiguredReviewDoesNotSaveResolveOrSend() async throws {
        let (_, manifest, declaration) = try configured()
        let vault = CustomHTTPDeviceVault(store: MemoryCredentialStore())
        struct NoResolution: DestinationResolver {
            func addresses(for host: String) throws -> [String] {
                XCTFail("DNS must not run before approval")
                return []
            }
        }
        actor Prompts { var count = 0; func add() { count += 1 } }
        let prompts = Prompts()
        let transport = ProbeTransport(.init(status: 200, body: Data("{}".utf8)))
        let runtime = CustomHTTPDeviceRuntime(owner: owner, screenID: screenID, manifest: manifest,
            vault: vault, transport: transport, resolver: NoResolution(), accessRequired: { _ in await prompts.add() })
        do { _ = try await runtime.request(alias: alias, operation: "queue", parameters: ["limit":"3"]); XCTFail() }
        catch { XCTAssertEqual(error as? ConnectionFailure, .permissionRequired) }
        XCTAssertNil(vault.status(owner: owner, declaration: declaration))
        XCTAssertTrue(vault.savedServices(owner: owner).isEmpty)
        let sends = await transport.sends; let count = await prompts.count
        XCTAssertEqual(sends, 0); XCTAssertEqual(count, 1)
        try vault.deny(owner: owner, screenID: screenID, alias: alias, declaration: declaration)
        XCTAssertNil(vault.status(owner: owner, declaration: declaration))
        XCTAssertFalse(vault.shouldOfferAccess(owner: owner, screenID: screenID, alias: alias, declaration: declaration))
    }

    func testNativeReviewPrecedesAnyNetworkAndDenialSurvivesRuntimeRecreation() async throws {
        let (vault, manifest, declaration) = try configured()
        try vault.revoke(owner: owner, screenID: screenID, alias: alias)
        actor Prompts { var count = 0; func add() { count += 1 } }
        let prompts = Prompts()
        let transport = ProbeTransport(.init(status: 200, body: Data("{}".utf8)))
        let runtime = CustomHTTPDeviceRuntime(owner: owner, screenID: screenID, manifest: manifest,
            vault: vault, transport: transport, accessRequired: { _ in await prompts.add() })
        do { _ = try await runtime.request(alias: alias, operation: "queue", parameters: ["limit":"3"]); XCTFail() }
        catch { XCTAssertEqual(error as? ConnectionFailure, .permissionRequired) }
        let firstCount = await prompts.count
        let sends = await transport.sends
        XCTAssertEqual(firstCount, 1); XCTAssertEqual(sends, 0)
        try vault.deny(owner: owner, screenID: screenID, alias: alias, declaration: declaration)
        XCTAssertFalse(vault.shouldOfferAccess(owner: owner, screenID: screenID, alias: alias, declaration: declaration))
        XCTAssertTrue(vault.shouldOfferAccess(owner: "other", screenID: screenID, alias: alias, declaration: declaration))
        do { _ = try await runtime.request(alias: alias, operation: "queue", parameters: ["limit":"3"]); XCTFail() } catch {}
        let deniedCount = await prompts.count
        XCTAssertEqual(deniedCount, 1)
        XCTAssertEqual(vault.status(owner: owner, declaration: declaration)?.origin, "https://example.test")
        try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias)
        XCTAssertTrue(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
    }

    func testAppGrantDoesNotReplayRejectedReadAndDenialRequiresExplicitSettingsGrant() async throws {
        let (vault, manifest, declaration) = try configured()
        try vault.revoke(owner: owner, screenID: screenID, alias: alias)
        let current = try XCTUnwrap(vault.status(owner: owner, declaration: declaration))
        let transport = ProbeTransport(.init(status: 200, body: Data("{}".utf8)))
        let runtime = broker(vault: vault, manifest: manifest, transport: transport)
        do {
            _ = try await runtime.request(alias: alias, operation: "queue", parameters: ["limit":"3"])
            XCTFail("The first unapproved read must finish denied")
        } catch {
            XCTAssertEqual(error as? ConnectionFailure, .permissionRequired)
        }
        try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias,
                          expectedGeneration: current.generation, requireOfferedAccess: true)
        let beforeRetry = await transport.sends
        XCTAssertEqual(beforeRetry, 0)
        _ = try await runtime.request(alias: alias, operation: "queue", parameters: ["limit":"3"])
        let afterRetry = await transport.sends
        XCTAssertEqual(afterRetry, 1)
        try vault.deny(owner: owner, screenID: screenID, alias: alias, declaration: declaration)
        XCTAssertThrowsError(try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias,
                                              expectedGeneration: current.generation, requireOfferedAccess: true))
        XCTAssertFalse(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
        try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias,
                          expectedGeneration: current.generation)
        XCTAssertTrue(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
    }

    func testApprovalFromOldPromptCannotGrantAccessToReplacementServer() throws {
        let (vault, manifest, declaration) = try configured()
        let old = try XCTUnwrap(vault.status(owner: owner, declaration: declaration))
        try vault.save(owner: owner, declaration: declaration, fields: ["server": "https://replacement.test", "tag": "weekly"],
                       secret: "fixture-token", allowInsecureHTTP: false)
        XCTAssertThrowsError(try vault.approve(owner: owner, screenID: screenID, manifest: manifest,
                                               alias: alias, expectedGeneration: old.generation))
        XCTAssertFalse(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
    }

    func testSettingsOnlyShowsSavedBearerForItsCanonicalOrigin() throws {
        let (vault, _, declaration) = try configured(origin: "https://192.168.1.23")
        let status = try XCTUnwrap(vault.status(owner: owner, declaration: declaration))
        XCTAssertTrue(status.canReuseCredential(for: "https://192.168.1.23/", allowInsecureHTTP: false))
        for server in ["http://192.168.1.23", "https://192.168.1.23:444", "https://192.168.1.24", ""] {
            XCTAssertFalse(status.canReuseCredential(for: server, allowInsecureHTTP: true))
        }
    }

    func testDeviceBearerGenerationHashesExactWireBytes() throws {
        let one = try DeviceBearerCredential.generate()
        let two = try DeviceBearerCredential.generate()
        XCTAssertNotEqual(one.bearer, two.bearer)
        XCTAssertEqual(one.bearer.utf8.count, 43)
        XCTAssertEqual(one.verifier, AuthoringContract.contentDigest(Data(one.bearer.utf8)))
        XCTAssertEqual(one.verifier.utf8.count, 64)
        XCTAssertFalse(one.bearer.contains("="))
        XCTAssertNotEqual(one.verifier, DeviceBearerCredential.verifier(for: one.bearer + "\n"))
    }

    func testProviderTrustMigrationAndRenewal() throws {
        let origin = "https://example.test"
        let (_, original, template) = try configured()
        var manifest = original
        var declaration = template
        declaration.operations = [.init(name: "telemetry", path: "/telemetry")]
        declaration.fields.removeAll { $0.id == "tag" }
        manifest.connections[0].customHTTP = declaration
        let vault = CustomHTTPDeviceVault(store: MemoryCredentialStore())
        let first = "MIIBmzCCAUKgAwIBAgIUYoZjNKPWNGFsxqzg+FSd4C9ZIfQwCgYIKoZIzj0EAwIwFzEVMBMGA1UEAwwMZXhhbXBsZS50ZXN0MB4XDTI2MTIyNjAxMTQwM1oXDTI2MTIzMTAxMTQwM1owFzEVMBMGA1UEAwwMZXhhbXBsZS50ZXN0MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEQT3+xrGHU/jNCk8+98+/6b5EBrWiSAZV2Q3aWZ0+ibE07PsnpTSYyL4zo+LdHyazk5NXdkUuWOVrgWHXvriay6NsMGowHQYDVR0OBBYEFD7FHNTHtOTu/NyWnt2dd5Ayf00TMB8GA1UdIwQYMBaAFD7FHNTHtOTu/NyWnt2dd5Ayf00TMA8GA1UdEwEB/wQFMAMBAf8wFwYDVR0RBBAwDoIMZXhhbXBsZS50ZXN0MAoGCCqGSM49BAMCA0cAMEQCICoIF6WfkXrn4A3xGInSPBGUV2t6f08/oI7oyGixEFH+AiAe/o4Mz54X2/KBudC7+oH9BaghBe9kyGm08unK8Y+eOw=="
        let renewed = "MIIBnDCCAUKgAwIBAgIUEQW80kbwXoUJhxsCyw0anPyQljowCgYIKoZIzj0EAwIwFzEVMBMGA1UEAwwMZXhhbXBsZS50ZXN0MB4XDTI2MTIyNjAxMTQwM1oXDTI3MDIxNDAxMTQwM1owFzEVMBMGA1UEAwwMZXhhbXBsZS50ZXN0MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEQT3+xrGHU/jNCk8+98+/6b5EBrWiSAZV2Q3aWZ0+ibE07PsnpTSYyL4zo+LdHyazk5NXdkUuWOVrgWHXvriay6NsMGowHQYDVR0OBBYEFD7FHNTHtOTu/NyWnt2dd5Ayf00TMB8GA1UdIwQYMBaAFD7FHNTHtOTu/NyWnt2dd5Ayf00TMA8GA1UdEwEB/wQFMAMBAf8wFwYDVR0RBBAwDoIMZXhhbXBsZS50ZXN0MAoGCCqGSM49BAMCA0gAMEUCIQDuiFJXv3YmbCBxiSA4pronQNMJtxdSQX/daW5C/TfDWAIgGUTlGCAGZOO79L9FTdKS/RNxYx1IyR4Kjt/bR+IGpUE="
        let changed = "MIIBnTCCAUKgAwIBAgIULokPpyjCfA5rqjkfnFuHhBw47E8wCgYIKoZIzj0EAwIwFzEVMBMGA1UEAwwMZXhhbXBsZS50ZXN0MB4XDTI2MTIyNjAxMTQwM1oXDTI3MDIxNDAxMTQwM1owFzEVMBMGA1UEAwwMZXhhbXBsZS50ZXN0MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEwkGewzF9h+OH/w6XEbV9OmVsRhiObwii5OV+ZypcS1zb6CzRqEqSnujjwKHg4nXrQ0ML6qF3++qeRrqfFJwuwKNsMGowHQYDVR0OBBYEFGG9OI50bl/Tkg8nXzYupfgmhOk8MB8GA1UdIwQYMBaAFGG9OI50bl/Tkg8nXzYupfgmhOk8MA8GA1UdEwEB/wQFMAMBAf8wFwYDVR0RBBAwDoIMZXhhbXBsZS50ZXN0MAoGCCqGSM49BAMCA0kAMEYCIQDNJPF+9qoSeEWMDt4tKGV1AWTAUP9mEBYx7FYYp1uykwIhAKQ/z+mPS6TTWL5YH/xIP1l2H5i+mZbbYFFKyp/9Ln19"
        func observed(_ leaf: String, history: [String], server: String = origin) throws -> ProviderDiscovery {
            let json: [String: Any] = ["version": 1, "providers": [], "previousCertificates": history]
            return try ProviderDiscovery(origin: server, leaf: XCTUnwrap(Data(base64Encoded: leaf)),
                document: JSONSerialization.data(withJSONObject: json), serviceID: declaration.id, readPath: "/telemetry")
        }
        let old = try observed(first, history: [])
        let next = try observed(renewed, history: [first])
        XCTAssertTrue(next.continuesTrust(old.pin))
        XCTAssertFalse(try observed(first, history: [renewed]).continuesTrust(next.pin))
        XCTAssertFalse(try observed(renewed, history: []).continuesTrust(old.pin))
        XCTAssertFalse(try observed(changed, history: [first]).continuesTrust(old.pin))
        XCTAssertFalse(try observed(renewed, history: [first], server: "https://other.test").continuesTrust(old.pin))
        func current() throws -> CustomHTTPDeviceVault.Status {
            try XCTUnwrap(vault.status(owner: owner, declaration: declaration))
        }
        try vault.save(owner: owner, declaration: declaration, fields: ["server": origin], secret: "fixture-token", allowInsecureHTTP: false)
        try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias)
        let initial = try current()
        try vault.updateProviderTrust(owner: owner, declaration: declaration, expected: initial, observation: old)
        XCTAssertFalse(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
        let pinned = try current()
        XCTAssertTrue(pinned.hasCredential)
        XCTAssertThrowsError(try vault.updateProviderTrust(owner: owner, declaration: declaration, expected: initial, observation: next))
        XCTAssertThrowsError(try vault.updateProviderTrust(owner: owner, declaration: declaration, expected: pinned,
                                                            observation: observed(changed, history: [first])))
        try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias)
        try vault.updateProviderTrust(owner: owner, declaration: declaration, expected: pinned, observation: next)
        XCTAssertEqual(try current().certificatePin, next.pin)
        XCTAssertEqual(try current().generation, pinned.generation)
        XCTAssertTrue(try current().hasCredential)
        XCTAssertTrue(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
        XCTAssertThrowsError(try vault.updateProviderTrust(owner: owner, declaration: declaration, expected: pinned, observation: next))
        // A previously accepted Catalog credential keeps its original removal
        // obligation across renewal, even when the setup receipt has expired.
        let context = CredentialRegistrationContext(requestID: "previous", inputDigest: String(repeating: "2", count: 64),
            operationID: "op", deviceID: "device", screenID: screenID, alias: alias, serviceID: declaration.id, origin: origin,
            readPath: "/telemetry", declarationDigest: try CredentialRegistrationContext.declarationDigest(declaration),
            deadlineAt: 900_000, revision: "r1", expectedGeneration: try current().generation,
            catalogSource: .init(catalogScreenID: "catalog", versionID: "version", sourceRevisionID: "source", packageDigest: String(repeating: "a", count: 64)))
        let pending = try vault.prepareCredentialRegistration(owner: owner, context: context, now: 100)
        try vault.acceptCredentialRegistration(owner: owner, declaration: declaration, fields: ["server": origin],
            registrationID: pending.registrationID, fingerprint: old.pin.fingerprint, certificatePin: old.pin, now: 101)
        try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias)
        try vault.updateProviderTrust(owner: owner, declaration: declaration, expected: current(), observation: next)
        XCTAssertTrue(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
        XCTAssertTrue(try vault.credentialRegistrationRemovals(owner: owner, deviceID: context.deviceID).isEmpty)
        try vault.remove(owner: owner, serviceID: declaration.id)
        XCTAssertEqual(try vault.credentialRegistrationRemovals(owner: owner, deviceID: context.deviceID).first?.registrationID, pending.registrationID)
    }

    func testProviderDiscoveryMatchesOneExactRead() throws {
        let item = ["serviceID": "service", "readPath": "/status", "enrollmentID": UUID().uuidString.lowercased(),
                    "providerCapabilityDigest": String(repeating: "a", count: 64)]
        func decode(_ rows: [[String: String]]) throws -> ProviderDiscovery {
            let json: [String: Any] = ["version": 1, "providers": rows, "previousCertificates": []]
            return try ProviderDiscovery(origin: "https://example.test", leaf: Data([1]),
                document: JSONSerialization.data(withJSONObject: json), serviceID: "service", readPath: "/status")
        }
        XCTAssertEqual(try decode([item]).offer?.enrollmentID, item["enrollmentID"])
        XCTAssertNil(try decode([item.merging(["readPath": "/admin"]) { _, new in new }]).offer)
        XCTAssertThrowsError(try decode([item, item]))
        XCTAssertThrowsError(try decode([item.merging(["providerCapabilityDigest": "bad"]) { _, new in new }]))
    }

    func testVerifierRegistrationStagesWithoutReplacingAndRequiresExactReview() throws {
        let (vault, manifest, declaration) = try configured()
        let saved = try XCTUnwrap(vault.status(owner: owner, declaration: declaration))
        let context = try registrationContext(declaration: declaration, origin: "https://new.test",
                                              expectedGeneration: saved.generation)
        let fields = ["server": context.origin + ":443", "tag": "weekly"]
        let pending = try vault.prepareCredentialRegistration(owner: owner, context: context, now: 100)
        let same = try vault.prepareCredentialRegistration(owner: owner, context: context, now: 101)
        XCTAssertEqual(same, pending)
        XCTAssertEqual(vault.status(owner: owner, declaration: declaration), saved)
        XCTAssertTrue(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
        let fingerprint = String(repeating: "a", count: 64)
        let pin = try ReviewedCertificatePin(origin: fields["server"]!, fingerprint: fingerprint)
        let wrongPin = try ReviewedCertificatePin(origin: fields["server"]!, fingerprint: String(repeating: "b", count: 64))
        func accept(_ reviewed: ReviewedCertificatePin, owner: String, values: [String: String], now: Int64 = 100) throws {
            try vault.acceptCredentialRegistration(owner: owner, declaration: declaration, fields: values,
                 registrationID: pending.registrationID, fingerprint: fingerprint, certificatePin: reviewed, now: now)
        }
        XCTAssertThrowsError(try accept(wrongPin, owner: owner, values: fields))
        XCTAssertThrowsError(try accept(pin, owner: "another", values: fields))
        XCTAssertThrowsError(try accept(pin, owner: owner, values: ["server": "https://wrong.test", "tag": "weekly"]))
        XCTAssertThrowsError(try accept(pin, owner: owner, values: fields, now: context.deadlineAt))
        try accept(pin, owner: owner, values: fields)
        XCTAssertEqual(vault.status(owner: owner, declaration: declaration)?.certificatePin, pin)
        XCTAssertFalse(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
        XCTAssertThrowsError(try accept(pin, owner: owner, values: fields))
        XCTAssertThrowsError(try vault.save(owner: owner, declaration: declaration, fields: fields, allowInsecureHTTP: false))
        try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias)
        var altered = manifest
        altered.connections[0].customHTTP?.operations[0].path = "/api/changed"
        XCTAssertThrowsError(try vault.approve(owner: owner, screenID: screenID, manifest: altered, alias: alias))
        try vault.remove(owner: owner, serviceID: declaration.id)
        XCTAssertFalse(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
        XCTAssertEqual(try vault.credentialRegistrationRemovals(owner: owner, deviceID: context.deviceID).map(\.registrationID), [pending.registrationID])
        XCTAssertTrue(try vault.credentialRegistrationRemovals(owner: owner, deviceID: "different").isEmpty)
        try vault.confirmCredentialRegistrationRemoval(owner: owner, registrationID: pending.registrationID)
        XCTAssertTrue(try vault.credentialRegistrationRemovals(owner: owner, deviceID: context.deviceID).isEmpty)
    }

    func testInlineCertificateReviewSavesAndGrantsOnlyTheBoundScreenAtomically() throws {
        let (vault, manifest, declaration) = try configured()
        try vault.remove(owner: owner, serviceID: declaration.id)
        let origin = "https://ready.test"
        let context = try registrationContext(declaration: declaration, origin: origin, expectedGeneration: nil)
        let pending = try vault.prepareCredentialRegistration(owner: owner, context: context, now: 100)
        let fingerprint = String(repeating: "a", count: 64)
        let pin = try ReviewedCertificatePin(origin: origin, fingerprint: fingerprint)
        let fields = ["server": origin, "tag": "weekly"]
        func accept() throws {
            try vault.acceptCredentialRegistration(owner: owner, declaration: declaration, fields: fields,
                registrationID: pending.registrationID, fingerprint: fingerprint, certificatePin: pin, now: 101,
                approveScreenRead: true)
        }
        try vault.deny(owner: owner, screenID: screenID, alias: alias, declaration: declaration)
        XCTAssertThrowsError(try accept())
        XCTAssertNil(vault.status(owner: owner, declaration: declaration))
        XCTAssertEqual(try vault.pendingCredentialRegistration(owner: owner, requestID: context.requestID, alias: alias), pending)
        let freshOwner = "fresh-owner"
        let fresh = try vault.prepareCredentialRegistration(owner: freshOwner, context: context, now: 100)
        try vault.acceptCredentialRegistration(owner: freshOwner, declaration: declaration, fields: fields,
            registrationID: fresh.registrationID, fingerprint: fingerprint, certificatePin: pin, now: 101,
            approveScreenRead: true)
        XCTAssertEqual(vault.status(owner: freshOwner, declaration: declaration)?.certificatePin, pin)
        XCTAssertTrue(vault.isApproved(owner: freshOwner, screenID: screenID, manifest: manifest, alias: alias))
        XCTAssertFalse(vault.isApproved(owner: freshOwner, screenID: "another-screen", manifest: manifest, alias: alias))
        XCTAssertFalse(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
    }

    func testRegistrationReceiptBindsSourceReadAndInstalledRevision() throws {
        let (vault, _, declaration) = try configured()
        let saved = try XCTUnwrap(vault.status(owner: owner, declaration: declaration))
        let context = try registrationContext(declaration: declaration, origin: saved.origin, expectedGeneration: saved.generation)
        let pending = try vault.prepareCredentialRegistration(owner: owner, context: context, now: 50)
        var wire: [String: Any] = [
            "version": 1, "registrationID": pending.registrationID, "requestID": context.requestID,
            "inputDigest": context.inputDigest, "operationID": context.operationID, "deviceID": context.deviceID,
            "screenID": context.screenID, "screenRevision": context.revision, "alias": context.alias,
            "serviceID": context.serviceID, "origin": context.origin, "readPath": context.readPath,
            "declarationDigest": context.declarationDigest, "expiresAt": context.deadlineAt
        ]
        func decode() throws -> CredentialRegistrationReceipt {
            try JSONDecoder().decode(CredentialRegistrationReceipt.self, from: JSONSerialization.data(withJSONObject: wire))
        }
        XCTAssertTrue(try decode().isCurrent(for: pending, now: 50))
        XCTAssertFalse(try decode().isCurrent(for: pending, now: context.deadlineAt))
        wire["expiresAt"] = context.deadlineAt + 1
        XCTAssertFalse(try decode().matches(pending))
        wire["expiresAt"] = context.deadlineAt
        for key in ["registrationID", "screenRevision", "readPath", "deviceID", "declarationDigest"] {
            let valid = wire[key]
            wire[key] = "different"
            XCTAssertFalse(try decode().matches(pending))
            wire[key] = valid
        }
        try vault.requestCredentialRegistrationRemoval(owner: owner, registrationID: pending.registrationID)
        XCTAssertEqual(vault.status(owner: owner, declaration: declaration), saved)
        XCTAssertEqual(try vault.credentialRegistrationRemovals(owner: owner, deviceID: context.deviceID).first?.registrationID, pending.registrationID)
        XCTAssertThrowsError(try vault.prepareCredentialRegistration(owner: owner, context: context, now: 51))
    }

    func testCancellationBeforeFirstPostRequiresExactLocalBinding() throws {
        let (vault, _, declaration) = try configured()
        let saved = try XCTUnwrap(vault.status(owner: owner, declaration: declaration))
        let context = try registrationContext(declaration: declaration, origin: saved.origin, expectedGeneration: saved.generation)
        let prepared = try vault.prepareCredentialRegistration(owner: owner, context: context, now: 100)
        try vault.requestCredentialRegistrationRemoval(owner: owner, registrationID: prepared.registrationID)
        let removal = try XCTUnwrap(vault.credentialRegistrationRemovals(owner: owner, deviceID: context.deviceID).first)
        var wire: [String: Any] = [
            "status": "removed", "cancelledBeforeStart": true, "registrationID": removal.registrationID,
            "requestID": context.requestID, "deviceID": context.deviceID, "alias": context.alias,
            "screenRevision": context.revision, "deadlineAt": context.deadlineAt
        ]
        let origin = "https://cloud.test"
        func decode() throws -> CredentialRegistrationRemovalAcknowledgement {
            try JSONDecoder().decode(CredentialRegistrationRemovalAcknowledgement.self, from: JSONSerialization.data(withJSONObject: wire))
        }
        XCTAssertTrue(try decode().confirmsRemoval(of: removal, relayOrigin: origin))
        XCTAssertFalse(try decode().confirmsRemoval(of: prepared, relayOrigin: origin))
        for key in ["registrationID", "requestID", "deviceID", "alias", "screenRevision", "deadlineAt"] {
            let value = wire.removeValue(forKey: key)
            XCTAssertFalse(try decode().confirmsRemoval(of: removal, relayOrigin: origin))
            wire[key] = value
        }
    }

    func testUnsupportedSourceDiscardsOnlyPendingRegistration() throws {
        let (vault, _, declaration) = try configured()
        let working = try XCTUnwrap(vault.status(owner: owner, declaration: declaration))
        let context = try registrationContext(declaration: declaration, origin: working.origin, expectedGeneration: working.generation)
        let first = try vault.prepareCredentialRegistration(owner: owner, context: context, now: 100)
        try vault.discardUninstalledCredentialRegistration(owner: owner, registrationID: first.registrationID)
        XCTAssertNil(try vault.pendingCredentialRegistration(owner: owner, requestID: context.requestID, alias: context.alias))
        XCTAssertEqual(vault.status(owner: owner, declaration: declaration), working)
        let retry = try vault.prepareCredentialRegistration(owner: owner, context: context, now: 101)
        XCTAssertNotEqual(first.registrationID, retry.registrationID)
        try vault.requestCredentialRegistrationRemoval(owner: owner, registrationID: retry.registrationID)
        try vault.discardUninstalledCredentialRegistration(owner: owner, registrationID: retry.registrationID)
        XCTAssertEqual(try vault.credentialRegistrationRemovals(owner: owner, deviceID: context.deviceID).first?.registrationID,
                       retry.registrationID)
    }

    func testLocalConnectionNameIsOwnerScoped() throws {
        let store = MemoryCredentialStore()
        let vault = CustomHTTPDeviceVault(store: store)
        try vault.renameConnection(owner: owner, serviceID: "fixture", name: "  Friendly name  ")
        XCTAssertEqual(vault.connectionName(owner: owner, serviceID: "fixture"), "Friendly name")
        XCTAssertNil(vault.connectionName(owner: "other", serviceID: "fixture"))
        XCTAssertThrowsError(try vault.renameConnection(owner: owner, serviceID: "fixture", name: "invalid\nname"))
        try vault.removeOwner(owner)
        XCTAssertNil(vault.connectionName(owner: owner, serviceID: "fixture"))
    }

    private func registrationContext(declaration: CustomHTTPDeclaration, origin: String,
                                     expectedGeneration: UUID?) throws -> CredentialRegistrationContext {
        try .init(requestID: "fixture-request", inputDigest: String(repeating: "2", count: 64),
            operationID: "fixture-operation", deviceID: "fixture-device", screenID: screenID, alias: alias,
            serviceID: declaration.id, origin: origin, readPath: "/api/queue",
            declarationDigest: CredentialRegistrationContext.declarationDigest(declaration),
            deadlineAt: 900_000, revision: "fixture-revision", expectedGeneration: expectedGeneration)
    }

    func testCertificateRotationRequiresFreshApprovalAndCannotMoveToAnotherOrigin() throws {
        let origin = "https://192.168.1.23"
        let (vault, manifest, declaration) = try configured(origin: origin)
        let fields = ["server": origin, "tag": "weekly"]
        for digit in ["1", "2"] {
            let pin = try ReviewedCertificatePin(origin: origin, fingerprint: String(repeating: digit, count: 64))
            try vault.save(owner: owner, declaration: declaration, fields: fields, allowInsecureHTTP: false, certificatePin: pin)
            XCTAssertFalse(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
            XCTAssertEqual(vault.status(owner: owner, declaration: declaration)?.certificatePin, pin)
            XCTAssertTrue(vault.status(owner: owner, declaration: declaration)?.hasCredential == true)
            try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias)
            XCTAssertThrowsError(try vault.save(owner: owner, declaration: declaration,
                fields: ["server": origin + ":444", "tag": "weekly"], secret: "fixture", allowInsecureHTTP: false, certificatePin: pin))
        }
        try vault.save(owner: owner, declaration: declaration, fields: fields, allowInsecureHTTP: false)
        XCTAssertFalse(vault.isApproved(owner: owner, screenID: screenID, manifest: manifest, alias: alias))
        XCTAssertNil(vault.status(owner: owner, declaration: declaration)?.certificatePin)
    }

    func testFixedGETAddsDeclaredQueryAndNativeBearerOnly() async throws {
        let (vault, manifest, _) = try configured()
        let transport = ProbeTransport(.init(status: 200, body: Data("{\"queue\":3}".utf8)))
        let runtime = broker(vault: vault, manifest: manifest, transport: transport)
        let response = try await runtime.request(alias: alias, operation: "queue", parameters: ["limit": "3"])
        XCTAssertEqual(response, Data("{\"queue\":3}".utf8))
        let last = await transport.last
        let request = try XCTUnwrap(last)
        XCTAssertEqual(request.url.absoluteString, "https://example.test/api/queue?limit=3&tag=weekly")
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.headers, ["Accept": "application/json", "Authorization": "Bearer fixture-token"])
        XCTAssertNil(request.body)
        XCTAssertEqual(request.maxBytes, ConnectionBounds.httpResponseBytes)
        for parameters in [["tag": "override"], ["url": "https://elsewhere.test"], ["limit": "wrong"]] {
            do {
                _ = try await runtime.request(alias: alias, operation: "queue", parameters: parameters)
                XCTFail("An invalid parameter was accepted")
            } catch {
                XCTAssertTrue([.permissionRequired, .validationFailed].contains(error as? ConnectionFailure))
            }
        }
        let sends = await transport.sends
        XCTAssertEqual(sends, 1)
    }

    func testPlaintextRequiresExplicitPrivateLiteralAndRejectsUnsafeResolution() async throws {
        for origin in ["http://example.test", "http://127.0.0.1", "http://169.254.169.254"] {
            XCTAssertThrowsError(try configured(origin: origin, allowInsecureHTTP: true))
        }
        XCTAssertThrowsError(try configured(origin: "http://192.168.1.23:8080"))
        let (vault, manifest, _) = try configured(origin: "http://192.168.1.23:8080", allowInsecureHTTP: true, authenticated: false)
        let transport = ProbeTransport(.init(status: 200, body: Data("[]".utf8)))
        let runtime = broker(vault: vault, manifest: manifest, transport: transport, addresses: ["192.168.1.23"])
        _ = try await runtime.request(alias: alias, operation: "queue", parameters: [:])
        let request = await transport.last
        XCTAssertEqual(request?.url.absoluteString, "http://192.168.1.23:8080/api/queue?tag=weekly")
        XCTAssertNil(request?.headers["Authorization"])

        let unsafe = broker(vault: vault, manifest: manifest, transport: transport, addresses: ["192.168.1.23", "169.254.169.254"])
        do {
            _ = try await unsafe.request(alias: alias, operation: "queue", parameters: [:])
            XCTFail("A mixed unsafe destination was accepted")
        } catch { XCTAssertEqual(error as? ConnectionFailure, .deniedEgress) }
        let sends = await transport.sends
        XCTAssertEqual(sends, 1)
    }

    func testRedirectNonJSONAndEchoedBearerDoNotReachRenderer() async throws {
        let (vault, manifest, _) = try configured()
        let cases: [(HTTPTransportResponse, ConnectionFailure)] = [
            (.init(status: 302, body: Data("[]".utf8)), .deniedEgress),
            (.init(status: 200, body: Data("<html>".utf8)), .validationFailed),
            (.init(status: 200, body: Data(#"{ "echo": "fixture\u002dtoken" }"#.utf8)), .permissionRequired)
        ]
        for (response, reason) in cases {
            let runtime = broker(vault: vault, manifest: manifest, transport: ProbeTransport(response))
            do {
                _ = try await runtime.request(alias: alias, operation: "queue", parameters: [:])
                XCTFail("An unsafe response was accepted")
            } catch { XCTAssertEqual(error as? ConnectionFailure, reason) }
        }
    }

    func testRevokingAndReapprovingDuringIOInvalidatesOldRequest() async throws {
        let (vault, manifest, _) = try configured()
        let transport = ProbeTransport(.init(status: 200, body: Data("[]".utf8))) {
            try vault.revoke(owner: self.owner, screenID: self.screenID, alias: self.alias)
            try vault.approve(owner: self.owner, screenID: self.screenID, manifest: manifest, alias: self.alias)
        }
        let runtime = broker(vault: vault, manifest: manifest, transport: transport)
        do {
            _ = try await runtime.request(alias: alias, operation: "queue", parameters: [:])
            XCTFail("An old approval was accepted after being revoked")
        } catch { XCTAssertEqual(error as? ConnectionFailure, .permissionRequired) }
    }

    #if os(macOS)
    @MainActor
    func testBundledSDKRequestsGeneratorTelemetryInLiveWebKit() async throws {
        _ = NSApplication.shared
        let (vault, manifest, _) = try configured()
        let transport = ProbeTransport(.init(status: 200, body: Data(#"{"running":true,"queue":3}"#.utf8)))
        let runtime = broker(vault: vault, manifest: manifest, transport: transport)
        let html = Data("<!doctype html><title>Generator telemetry fixture</title>".utf8)
        let assets = PackageAssetStore(assets: [
            "index.html": .init(path: "index.html", data: html, mime: "text/html"),
            "manifest.json": .init(path: "manifest.json", data: try JSONEncoder().encode(manifest), mime: "application/json")
        ])
        var health: [Bool] = []
        let coordinator = DashboardWebCoordinator(store: assets, customHTTP: runtime, revision: manifest.revision,
            onConnectionHealth: { health.append($0) }, onReady: {}, onUnlinkHold: {})
        let view = coordinator.makeWebView()
        defer { coordinator.stop() }
        var loaded = false
        for _ in 0..<100 {
            if (try? await view.evaluateJavaScript("document.readyState === 'complete' && !!globalThis.screenpunk?.connections")) as? Bool == true {
                loaded = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard loaded else {
            XCTFail("Local WebKit did not load the SDK")
            return
        }
        let result = try await view.callAsyncJavaScript("""
            const result = await screenpunk.connections.request("generator", "telemetry", {});
            return result.value.running === true && result.value.queue === 3 && result.stale === false;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? Bool, true)
        XCTAssertEqual(health, [true])
        let nativeRequest = await transport.last
        XCTAssertEqual(nativeRequest?.url.path, "/telemetry")
        XCTAssertEqual(nativeRequest?.headers["Authorization"], "Bearer fixture-token")

        try vault.revoke(owner: owner, screenID: screenID, alias: alias)
        let denied = try await view.callAsyncJavaScript("""
            try { await screenpunk.connections.request("generator", "telemetry", {}); }
            catch (error) { return error.code; }
            return "unexpected_success";
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(denied as? String, "permission_required")
        XCTAssertEqual(health, [true])
        let sends = await transport.sends
        XCTAssertEqual(sends, 1)

        try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias)
        await transport.setResponse(.init(status: 503, body: Data()))
        XCTAssertEqual(health, [true])
        let sendsAfterGrant = await transport.sends
        XCTAssertEqual(sendsAfterGrant, 1)
        let offline = try await view.callAsyncJavaScript("""
            try { await screenpunk.connections.request("generator", "telemetry", {}); }
            catch (error) { return error.code; }
            return "unexpected_success";
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(offline as? String, "device_offline")
        XCTAssertEqual(health, [true, false])
    }


    @MainActor
    func testBundledSDKJSONPostUsesApprovedNativeTransportInLiveWebKit() async throws {
        _ = NSApplication.shared
        let (vault, manifest, declaration) = try postConfiguration()
        let transport = ProbeTransport(.init(status: 200, body: Data(#"{"choices":[{"message":{"content":"Synthetic reply"}}]}"#.utf8)))
        let runtime = broker(vault: vault, manifest: manifest, transport: transport)
        let assets = PackageAssetStore(assets: [
            "index.html": .init(path: "index.html", data: Data("<!doctype html><title>Chat fixture</title>".utf8), mime: "text/html"),
            "manifest.json": .init(path: "manifest.json", data: try JSONEncoder().encode(manifest), mime: "application/json")
        ])
        let coordinator = DashboardWebCoordinator(store: assets, customHTTP: runtime, revision: manifest.revision,
            onConnectionHealth: { _ in }, onReady: {}, onUnlinkHold: {})
        let view = coordinator.makeWebView()
        defer { coordinator.stop() }
        var loaded = false
        for _ in 0..<100 {
            if (try? await view.evaluateJavaScript("document.readyState === 'complete' && !!globalThis.screenpunk?.connections")) as? Bool == true {
                loaded = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard loaded else { return XCTFail("Local WebKit did not load the SDK") }

        let call = """
        function submit() {
          return screenpunk.connections.request("generator", "chat", {
            body: {model: "synthetic-model", messages: [{role: "user", content: "Fixture prompt"}]}
          });
        }
        """
        let catchError = """
        try { await submit(); return "unexpected_success"; }
        catch (error) { return error.code + ":" + error.message; }
        """
        let denied = try await view.callAsyncJavaScript(call + "\n" + catchError, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertTrue((denied as? String)?.hasPrefix("permission_required:") == true)
        let before = await transport.sends
        XCTAssertEqual(before, 0)
        let generation = try XCTUnwrap(vault.status(owner: owner, declaration: declaration)?.generation)
        try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias,
                          expectedGeneration: generation, permitJSONPost: true)
        let afterApproval = await transport.sends
        XCTAssertEqual(afterApproval, 0, "Granting access alone cannot submit")

        let success = try await view.callAsyncJavaScript(call + """
        \nconst result = await submit();
        return result.value.choices[0].message.content === "Synthetic reply" && result.stale === false;
        """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(success as? Bool, true)
        let captured = await transport.last
        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url.absoluteString, "https://example.test/v1/chat/completions")
        XCTAssertEqual(request.headers["Authorization"], "Bearer fixture-token")
        let body = try XCTUnwrap(request.body)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "synthetic-model")
        XCTAssertEqual(json["messages"] as? [[String: String]], [["role": "user", "content": "Fixture prompt"]])
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("fixture-token"))

        await transport.setResponse(.init(status: 404, body: Data(#"{"error":{"code":"model_not_found","message":"fixture-private-error"}}"#.utf8)))
        let missingModel = try await view.callAsyncJavaScript(call + "\n" + catchError, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertTrue((missingModel as? String)?.hasPrefix("upstream_model_unavailable:") == true)
        XCTAssertFalse((missingModel as? String)?.contains("fixture-private-error") == true)
        let count = await transport.sends
        XCTAssertEqual(count, 2, "The failed POST must not be replayed")
    }
    #endif

    private func configured(origin: String = "https://example.test", allowInsecureHTTP: Bool = false,
                            authenticated: Bool = true) throws -> (CustomHTTPDeviceVault, DashboardManifest, CustomHTTPDeclaration) {
        var fields: [CustomHTTPField] = [.init(id: "server", label: "Server", type: "url"), .init(id: "tag", label: "Tag", type: "text")]
        if authenticated { fields.append(.init(id: "credential", label: "Access token", type: "secret")) }
        let declaration = CustomHTTPDeclaration(id: "test-generator", version: 1, label: "Generator", fields: fields,
            originField: "server", auth: authenticated ? .init(field: "credential") : nil,
            operations: [.init(name: "queue", path: "/api/queue",
                               parameters: ["limit": .init(type: "number"), "tag": .init(type: "text", field: "tag")]),
                         .init(name: "telemetry", path: "/telemetry")])
        let manifest = DashboardManifest(schemaVersion: 1, dashboardId: "package-label", name: "Generator", revision: "1",
            entrypoint: "index.html", sdkVersion: "1",
            target: .init(profileId: "test", width: 640, height: 360, scale: 1, orientation: "landscape"),
            connections: [.init(alias: alias, required: true, customHTTP: declaration)], files: [])
        let vault = CustomHTTPDeviceVault(store: MemoryCredentialStore())
        try vault.save(owner: owner, declaration: declaration, fields: ["server": origin, "tag": "weekly"],
                       secret: authenticated ? "fixture-token" : nil, allowInsecureHTTP: allowInsecureHTTP)
        try vault.approve(owner: owner, screenID: screenID, manifest: manifest, alias: alias)
        return (vault, manifest, declaration)
    }

    private func postConfiguration() throws -> (CustomHTTPDeviceVault, DashboardManifest, CustomHTTPDeclaration) {
        let (vault, original, get) = try configured()
        try vault.revoke(owner: owner, screenID: screenID, alias: alias)
        var declaration = get
        declaration.operations.append(.init(name: "chat", method: "POST", path: "/v1/chat/completions", body: "json"))
        var manifest = original
        manifest.connections[0].customHTTP = declaration
        return (vault, manifest, declaration)
    }

    private func broker(vault: CustomHTTPDeviceVault, manifest: DashboardManifest, transport: any HTTPTransport,
                        addresses: [String] = ["203.0.113.1"]) -> CustomHTTPDeviceRuntime {
        .init(owner: owner, screenID: screenID, manifest: manifest, vault: vault, transport: transport,
              resolver: TestResolver(addresses: addresses))
    }

    private struct TestResolver: DestinationResolver {
        let addresses: [String]
        func addresses(for host: String) throws -> [String] { addresses }
    }

    private actor ProbeTransport: HTTPTransport {
        private var response: HTTPTransportResponse
        private let beforeResponse: @Sendable () throws -> Void
        private(set) var last: AuthorizedHTTPRequest?
        private(set) var sends = 0

        init(_ response: HTTPTransportResponse, beforeResponse: @escaping @Sendable () throws -> Void = {}) {
            self.response = response
            self.beforeResponse = beforeResponse
        }

        func setResponse(_ response: HTTPTransportResponse) { self.response = response }

        func send(_ request: AuthorizedHTTPRequest) async throws -> HTTPTransportResponse {
            last = request
            sends += 1
            try beforeResponse()
            return response
        }
    }
}
