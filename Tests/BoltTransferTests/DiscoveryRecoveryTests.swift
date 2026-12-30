import XCTest
import Network
import Combine
@testable import BoltTransfer

final class DiscoveryRecoveryTests: XCTestCase {
    // Keep the configured services unstarted. Drive the same callbacks and
    // periodic refresh as the app, without timers or Bonjour advertisements.
    private final class Link {
        let interface: NWInterface
        var connected = true
        var failSetup = false
        var attempts = 0
        var listeners = [NWListener]()
        var browsers = [NWBrowser]()
        var disconnects = 0

        init() throws {
            interface = try XCTUnwrap(IPv4Address("127.0.0.1%lo0")?.interface)
        }

        func discovery() -> Discovery {
            let discovery = Discovery(environment: .init(
                interfaces: { _, _ in (true, self.connected ? [self.interface] : []) },
                makeListener: { parameters in
                    self.attempts += 1
                    if self.failSetup { throw BoltError("Listener setup failed") }
                    return try NWListener(using: parameters)
                },
                startListener: { self.listeners.append($0) },
                startBrowser: { self.browsers.append($0) }
            ))
            discovery.disconnected = { self.disconnects += 1 }
            return discovery
        }
    }

    private let error = NWError.posix(.ENETDOWN)

    func testSetupFailureRetriesOncePerPollOnSameLink() throws {
        let link = try Link()
        let discovery = link.discovery()
        link.failSetup = true
        discovery.refresh()
        XCTAssertEqual(discovery.active, link.interface)
        XCTAssertEqual(discovery.problem, "Listener setup failed")
        XCTAssertFalse(discovery.ready)
        for _ in 0..<20 { discovery.refresh() }
        XCTAssertEqual(link.attempts, 1)
        discovery.refresh(retryFailed: true)
        XCTAssertEqual(link.attempts, 2)

        link.failSetup = false
        discovery.refresh(retryFailed: true)
        let listener = try XCTUnwrap(link.listeners.first)
        listener.stateUpdateHandler?(.ready)
        discovery.refresh(retryFailed: true)
        XCTAssertTrue(discovery.ready)
        XCTAssertNil(discovery.problem)
        XCTAssertEqual(link.attempts, 3)
        XCTAssertEqual(link.browsers.count, 1)
        XCTAssertEqual(link.disconnects, 0)
    }

    func testFailedServicesRestartIndependentlyAndIgnoreStaleCallbacks() throws {
        let link = try Link()
        let discovery = link.discovery()
        discovery.refresh()
        let oldListener = try XCTUnwrap(link.listeners.first?.stateUpdateHandler)
        let oldBrowser = try XCTUnwrap(link.browsers.first?.stateUpdateHandler)
        let oldResults = try XCTUnwrap(link.browsers.first?.browseResultsChangedHandler)
        oldListener(.ready)
        oldBrowser(.ready)

        oldListener(.failed(error))
        oldListener(.ready)
        XCTAssertFalse(discovery.ready)
        XCTAssertEqual(discovery.problem, error.localizedDescription)
        discovery.refresh()
        XCTAssertEqual(link.attempts, 1)
        discovery.refresh(retryFailed: true)
        XCTAssertEqual(link.listeners.count, 2)
        XCTAssertEqual(link.browsers.count, 1)
        let listener = try XCTUnwrap(link.listeners.last)
        listener.stateUpdateHandler?(.ready)
        oldListener(.failed(error))
        XCTAssertTrue(discovery.ready)
        XCTAssertNil(discovery.problem)

        oldBrowser(.failed(error))
        oldBrowser(.ready)
        XCTAssertTrue(discovery.ready)
        XCTAssertEqual(discovery.problem, error.localizedDescription)
        discovery.refresh()
        XCTAssertEqual(link.browsers.count, 1)
        discovery.refresh(retryFailed: true)
        XCTAssertEqual(link.browsers.count, 2)
        let browser = try XCTUnwrap(link.browsers.last)
        browser.stateUpdateHandler?(.ready)
        oldBrowser(.failed(error))
        let changes = discovery.$peers.dropFirst().sink { _ in XCTFail("Stale results changed peers") }
        withExtendedLifetime(changes) { oldResults([], []) }
        discovery.refresh(retryFailed: true)
        XCTAssertNil(discovery.problem)
        XCTAssertEqual(link.listeners.count, 2)
        XCTAssertEqual(link.browsers.count, 2)
        XCTAssertEqual(link.disconnects, 0)
        for parameters in [listener.parameters, browser.parameters] {
            XCTAssertEqual(parameters.requiredInterface, link.interface)
            let prohibited = try XCTUnwrap(parameters.prohibitedInterfaceTypes)
            XCTAssertTrue(prohibited.contains(.wifi))
            XCTAssertTrue(prohibited.contains(.cellular))
            XCTAssertFalse(parameters.includePeerToPeer)
        }
    }

    func testWaitingServicesRecoverInPlace() throws {
        let link = try Link()
        let discovery = link.discovery()
        discovery.refresh()
        let listener = try XCTUnwrap(link.listeners.first?.stateUpdateHandler)
        let browser = try XCTUnwrap(link.browsers.first?.stateUpdateHandler)
        listener(.ready)
        listener(.waiting(error))
        browser(.waiting(error))
        XCTAssertFalse(discovery.ready)
        for _ in 0..<3 { discovery.refresh(retryFailed: true) }
        XCTAssertEqual(link.listeners.count, 1)
        XCTAssertEqual(link.browsers.count, 1)
        listener(.ready)
        XCTAssertTrue(discovery.ready)
        XCTAssertNotNil(discovery.problem)
        browser(.ready)
        XCTAssertNil(discovery.problem)
        XCTAssertEqual(link.disconnects, 0)
    }

    func testLinkLossDuringRecoveryDisconnectsOnceAndInvalidatesCallbacks() throws {
        let link = try Link()
        let discovery = link.discovery()
        discovery.refresh()
        let listener = try XCTUnwrap(link.listeners.first?.stateUpdateHandler)
        let browser = try XCTUnwrap(link.browsers.first?.stateUpdateHandler)
        listener(.ready)
        browser(.failed(error))
        link.connected = false
        discovery.refresh(retryFailed: true)
        XCTAssertEqual(link.browsers.count, 1)
        link.listeners.removeAll()
        link.browsers.removeAll()
        listener(.ready)
        browser(.failed(error))
        discovery.refresh(retryFailed: true)
        XCTAssertNil(discovery.active)
        XCTAssertFalse(discovery.ready)
        XCTAssertNil(discovery.problem)
        XCTAssertTrue(link.browsers.isEmpty)
        XCTAssertEqual(link.attempts, 1)
        XCTAssertEqual(link.disconnects, 1)

        link.connected = true
        discovery.refresh()
        XCTAssertEqual(discovery.active, link.interface)
        XCTAssertEqual(link.attempts, 2)
        XCTAssertEqual(link.browsers.count, 1)
        XCTAssertEqual(link.disconnects, 1)
    }
}
