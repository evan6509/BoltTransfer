import XCTest
@testable import BoltTransfer

final class ModelCancelDeliveryWarningTests: XCTestCase {
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func makeModel() throws -> Model {
        let suite = "ModelCancelDeliveryWarningTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let model = Model(defaults: defaults)
        model.files = [file]
        model.status = Status(label: "Sending")
        return model
    }

    func testLocalCancelPreservesUnconfirmedDeliveryWarning() throws {
        let model = try makeModel()
        model.cancel()
        model.finish(.failure(DeliveryUnconfirmed()), sent: true, route: "Test")

        let issue = try XCTUnwrap(model.issue as? DeliveryUnconfirmed)
        XCTAssertTrue(issue.localizedDescription.contains("before sending again"))
        XCTAssertNil(model.status)
        XCTAssertNil(model.result)
        XCTAssertTrue(model.history.isEmpty)
        XCTAssertEqual(model.files, [file])
    }

    func testOrdinaryLocalCancelStaysSilent() throws {
        let model = try makeModel()
        model.cancel()
        model.finish(.failure(BoltError("The wired connection closed.")), sent: true, route: "Test")

        XCTAssertFalse(model.overlay)
        XCTAssertTrue(model.history.isEmpty)
        XCTAssertEqual(model.files, [file])
    }

    func testExplicitPeerDeclineIsReportedAsPeerFailure() throws {
        let model = try makeModel()
        let decline = PeerFailure(errorDescription: "Transfer declined.")
        model.finish(.failure(decline), sent: true, route: "Test")

        XCTAssertTrue(model.issue is PeerFailure)
        XCTAssertEqual(model.issue?.localizedDescription, decline.localizedDescription)
        XCTAssertTrue(model.history.isEmpty)
    }

    func testPeerDeclineAfterLocalCancelStaysSilent() throws {
        let model = try makeModel()
        model.cancel()
        model.finish(.failure(PeerFailure(errorDescription: "Transfer declined.")), sent: true, route: "Test")

        XCTAssertFalse(model.overlay)
    }

    func testLocalCancelDoesNotDiscardConfirmedDelivery() throws {
        let model = try makeModel()
        let outcome = Outcome(title: "File", peer: "Receiver", bytes: 1, rate: 1, elapsed: 1,
                              destination: nil, benchmark: false, resumed: 0, receiptWarning: .sendFailed)
        model.cancel()
        model.finish(.success(outcome), sent: true, route: "Test")

        XCTAssertNil(model.issue)
        let result = try XCTUnwrap(model.result)
        XCTAssertEqual(result.receiptWarning, .sendFailed)
        XCTAssertEqual(model.history.map(\.id), [result.id])
        XCTAssertTrue(model.files.isEmpty)
    }
}
