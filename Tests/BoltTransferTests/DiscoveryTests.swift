import XCTest
import Network
@testable import BoltTransfer

final class DiscoveryTests: XCTestCase {
    // Use a real interface scope available on every Mac with simulated
    // link-local address records. No traffic is sent to these addresses.
    private func resolve(active: Bool, ipv4: [String] = [], ipv6: [String] = []) -> NWInterface? {
        Hardware.activeInterface(named: "lo0") { key in
            switch key {
            case "State:/Network/Interface/lo0/Link": return ["Active": active]
            case "State:/Network/Interface/lo0/IPv4": return ["Addresses": ipv4]
            case "State:/Network/Interface/lo0/IPv6": return ["Addresses": ipv6]
            default: return nil
            }
        }
    }

    func testLinkLocalAddressesWithoutDefaultRoute() throws {
        let ipv4 = try XCTUnwrap(resolve(active: true, ipv4: ["169.254.12.34"]))
        let ipv6 = try XCTUnwrap(resolve(active: true, ipv6: ["fe80::1234"]))
        XCTAssertEqual(ipv4.name, "lo0")
        XCTAssertEqual(ipv4, ipv6)
        XCTAssertTrue(Hardware.candidates(.thunderbolt, interfaces: [ipv4], verifiedBridges: ["lo0"]).isEmpty)
    }

    func testNoInterfaceWhenLinkIsDownOrAddressMissing() {
        XCTAssertNil(resolve(active: false, ipv4: ["169.254.12.34"], ipv6: ["fe80::1234"]))
        XCTAssertNil(resolve(active: true))
        XCTAssertNil(resolve(active: true, ipv6: ["invalid"]))
        XCTAssertNil(Hardware.activeInterface(named: "lo0") { _ in nil })
    }
}
