import XCTest
import ScreenpunkCore
@testable import DeviceAuthoring

final class DeviceAuthoringContractTests: XCTestCase {
    func testRemoteConnectionAndDevicePublicPageTextNegotiation() {
        for remote in [false, true] {
            for route in [AuthoringRoute.local, .cloud] {
                for preparingV2 in [false, true] {
                    for advertised in [false, true] {
                        let contract = deviceAuthoringContract(isRemoteIntent: remote, route: route, preparingV2: preparingV2,
                            cloudSupportsPublicPageText: advertised, supportsScreenData: remote, supportsCustomHTTP: remote,
                            supportsConnectionPrefill: remote, supportsCredentialRegistration: remote, supportsCustomHTTPJSONPost: remote)
                        let pageText = route == .local || (preparingV2 && advertised)
                        XCTAssertEqual(contract.runtime, AuthoringContract.runtime(supportsScreenData: false,
                            supportsCustomHTTP: remote, supportsConnectionPrefill: remote, supportsPublicPageText: pageText,
                            supportsCustomHTTPJSONPost: remote))
                        XCTAssertEqual(contract.designGuidance, AuthoringContract.designGuidance(supportsScreenData: false,
                            supportsCustomHTTP: remote, supportsConnectionPrefill: remote, supportsPublicPageText: pageText,
                            supportsCustomHTTPJSONPost: remote))
                    }
                }
            }
        }
    }
}
