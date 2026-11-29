import XCTest
import ScreenpunkCore
@testable import DeviceAuthoring

final class DeviceAuthoringContractTests: XCTestCase {
    func testRemoteBaselineAndDevicePublicPageTextNegotiation() {
        for remote in [false, true] {
            for route in [AuthoringRoute.local, .cloud] {
                for preparingV2 in [false, true] {
                    for advertised in [false, true] {
                        let contract = deviceAuthoringContract(isRemoteIntent: remote, route: route, preparingV2: preparingV2,
                            cloudSupportsPublicPageText: advertised, supportsScreenData: remote, supportsCustomHTTP: remote,
                            supportsConnectionPrefill: remote, supportsCredentialRegistration: remote, supportsCustomHTTPJSONPost: remote)
                        let includesPageText = !remote && (route == .local || (preparingV2 && advertised))
                        var runtime = AuthoringContract.runtime
                        var guidance = AuthoringContract.designGuidance
                        if includesPageText {
                            runtime.features.append(AuthoringContract.publicPageTextFeature)
                            guidance.rules.append(AuthoringContract.publicPageTextRule)
                        }
                        XCTAssertEqual(contract.runtime, runtime)
                        XCTAssertEqual(contract.designGuidance, guidance)
                    }
                }
            }
        }
    }
}
