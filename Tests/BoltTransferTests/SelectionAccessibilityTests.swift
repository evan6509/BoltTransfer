import Network
import SwiftUI
import XCTest
@testable import BoltTransfer

final class SelectionAccessibilityTests: XCTestCase {
    private let a = Peer(id: "A", name: "Mac", endpoint: .hostPort(host: "127.0.0.1", port: 10001))
    private let b = Peer(id: "B", name: "Mac", endpoint: .hostPort(host: "127.0.0.1", port: 10002))

    func testOnlyCurrentPageHasSelectedTrait() {
        for current in Page.allCases {
            let options = Page.allCases.map { SelectionAccessibility.page($0, current: current) }
            XCTAssertEqual(options.map(\.label), ["Send page", "Receive page", "Link Test page", "History page"])
            XCTAssertEqual(options.filter { $0.traits.contains(.isSelected) }.map(\.label), ["\(current.rawValue) page"])
        }
    }

    func testSameNameRecipientsHaveDistinctLabelsAndSelectionFollowsID() {
        for peers in [[a, b], [b, a]] {
            for peer in peers {
                let options = RecipientAccessibility(peers: peers, selectedID: peer.id)
                XCTAssertEqual(peers.map { options.option(for: $0).label }, ["Recipient 1, Mac", "Recipient 2, Mac"])
                let selected = peers.filter { options.option(for: $0).traits.contains(.isSelected) }
                XCTAssertEqual(selected, [peer])
                XCTAssertEqual(options.value, options.option(for: peer).label)
            }
        }
    }

    func testNoSelectionWhileWaitingForAChoiceOrAfterPeerDisappears() {
        let cases: [([Peer], Peer.ID?)] = [([], nil), ([a, b], nil), ([], a.id), ([b], a.id)]
        for (peers, id) in cases {
            let options = RecipientAccessibility(peers: peers, selectedID: id)
            XCTAssertFalse(peers.contains { options.option(for: $0).traits.contains(.isSelected) })
            XCTAssertEqual(options.value, "No recipient selected")
        }
    }

    func testSoleSelectedRecipientIsAnnouncedByName() {
        let options = RecipientAccessibility(peers: [a], selectedID: a.id)
        XCTAssertEqual(options.option(for: a).traits, .isSelected)
        XCTAssertEqual(options.value, "Recipient, Mac")
    }
}
