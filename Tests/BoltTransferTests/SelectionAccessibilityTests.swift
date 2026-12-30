import Network
import SwiftUI
import XCTest
@testable import BoltTransfer

final class SelectionAccessibilityTests: XCTestCase {
    private let a = Peer(id: "A", name: "Mac", endpoint: .hostPort(host: "127.0.0.1", port: 10001))
    private let b = Peer(id: "B", name: "Mac", endpoint: .hostPort(host: "127.0.0.1", port: 10002))

    func testOnlyCurrentPageHasSelectedTrait() {
        for current in Page.allCases {
            let options = current.sidebarOptions
            XCTAssertEqual(options.map(\.accessibilityLabel), ["Send page", "Receive page", "Link Test page", "History page"])
            XCTAssertEqual(options.filter { $0.accessibilityTraits.contains(.isSelected) }.map(\.id), [current])
        }
    }

    func testSameNameRecipientsHaveDistinctLabelsAndSelectionFollowsID() {
        for peers in [[a, b], [b, a]] {
            for peer in peers {
                let options = RecipientOptions(peers: peers, selection: .selected(peer.id))
                XCTAssertEqual(options.rows.map(\.accessibilityLabel), ["Recipient 1, Mac", "Recipient 2, Mac"])
                let selected = options.rows.filter { $0.accessibilityTraits.contains(.isSelected) }
                XCTAssertEqual(selected.map(\.id), [peer.id])
                XCTAssertEqual(options.accessibilityValue, selected.first?.accessibilityLabel)
            }
        }
    }

    func testNoSelectionWhileWaitingForAChoiceOrAfterPeerDisappears() {
        for options in [
            RecipientOptions(peers: [], selection: .awaitingDiscovery),
            RecipientOptions(peers: [a, b], selection: .unselected),
            RecipientOptions(peers: [], selection: .selected(a.id)),
            RecipientOptions(peers: [b], selection: .selected(a.id))
        ] {
            XCTAssertFalse(options.rows.contains { $0.accessibilityTraits.contains(.isSelected) })
            XCTAssertEqual(options.accessibilityValue, "No recipient selected")
        }
    }

    func testSoleDiscoveredRecipientIsAnnouncedAsSelected() {
        var selection = RecipientSelection.awaitingDiscovery
        selection.update(for: [a])
        let options = RecipientOptions(peers: [a], selection: selection)
        XCTAssertEqual(options.rows.map(\.accessibilityTraits), [.isSelected])
        XCTAssertEqual(options.accessibilityValue, "Recipient, Mac")
    }
}
