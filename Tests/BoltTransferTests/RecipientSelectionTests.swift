import XCTest
import Network
@testable import BoltTransfer

final class RecipientSelectionTests: XCTestCase {
    private let a = Peer(id: "A", name: "Mac", endpoint: .hostPort(host: "127.0.0.1", port: 10001))
    private let b = Peer(id: "B", name: "Mac", endpoint: .hostPort(host: "127.0.0.1", port: 10002))
    private var selection = RecipientSelection.awaitingDiscovery

    private func refresh(_ peers: [Peer]) -> Peer? {
        selection.update(for: peers)
        return peers.first { $0.id == selection.id }
    }

    func testInitialSolePeerIsSelectedAfterEmptyDiscovery() {
        XCTAssertNil(refresh([]))
        XCTAssertEqual(refresh([a]), a)
        XCTAssertEqual(refresh([b, a]), a)
    }

    func testMultipleInitialPeersRequireAChoice() {
        XCTAssertNil(refresh([a, b]))
        XCTAssertNil(refresh([b]))
    }

    func testRemainingPeerRequiresExplicitSelection() {
        XCTAssertNil(refresh([a, b]))
        selection = .selected(a.id)
        XCTAssertEqual(refresh([b, a]), a)
        XCTAssertNil(refresh([b]))
        XCTAssertEqual(selection.id, a.id)
        selection = .selected(b.id)
        XCTAssertEqual(refresh([b, a]), b)
    }

    func testSameNameReplacementIsNotSelected() {
        XCTAssertEqual(refresh([a]), a)
        XCTAssertNil(refresh([b]))
    }

    func testEmptyRefreshDoesNotResetSelection() {
        XCTAssertEqual(refresh([a]), a)
        XCTAssertNil(refresh([]))
        XCTAssertEqual(selection.id, a.id)
        XCTAssertNil(refresh([b]))
        XCTAssertEqual(refresh([b, a]), a)
    }

    func testSameIDUsesRefreshedPeer() {
        let updated = Peer(id: a.id, name: "Renamed", endpoint: .hostPort(host: "127.0.0.1", port: 10003))
        XCTAssertEqual(refresh([a]), a)
        XCTAssertEqual(refresh([b, updated]), updated)
    }
}
