import XCTest
@testable import BoltTransfer

private final class PublicationWire: Wire {
    struct Disconnect: Error { let frame: Frame }
    private var incoming: [(Frame, Data)]
    private(set) var lastRead: Frame?
    var sent = [(Frame, Data)]()
    var afterSend: ((Frame) throws -> Void)?

    init(_ incoming: [(Frame, Data)]) { self.incoming = incoming }

    func start() throws -> String { "1234 5678" }
    func cancel() {}
    func check() throws {}

    func send(_ frame: Frame, _ data: Data) throws {
        sent.append((frame, data))
        try afterSend?(frame)
    }

    func read(_ expected: Frame) throws -> Data {
        lastRead = expected
        guard !incoming.isEmpty else { throw Disconnect(frame: expected) }
        let (frame, data) = incoming.removeFirst()
        if frame == .failure { throw PeerFailure(errorDescription: "Declined") }
        XCTAssertEqual(frame, expected)
        return data
    }
}

final class SenderPublicationBoundaryTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var file: URL { root.appendingPathComponent("a.bin") }
    private var empty: URL { root.appendingPathComponent("empty.bin") }
    private var folder: URL { root.appendingPathComponent("folder") }
    private let bytes = Data([1, 2, 3])

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try bytes.write(to: file)
        try Data().write(to: empty)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func sender(_ replies: [Frame]) -> PublicationWire {
        let hello = Data(#"{"name":"Receiver","transports":["tcp-tls-1"],"benchmark":false}"#.utf8)
        return PublicationWire([(.hello, hello), (.paired, Data())] + replies.map {
            ($0, $0 == .offset ? Data("0".utf8) : Data())
        })
    }

    private func send(_ urls: [URL], over wire: PublicationWire) throws -> Outcome {
        try Session(wire: wire, name: "Sender", ask: { _ in .allow }, update: { _ in }).run(.send(urls))
    }

    // Replay only what the sender submitted. The real receiver can publish without another frame.
    private func published(_ urls: [URL], over wire: PublicationWire) throws -> URL {
        XCTAssertThrowsError(try send(urls, over: wire)) { XCTAssertTrue($0 is DeliveryUnconfirmed) }
        XCTAssertFalse(wire.sent.contains { $0.0 == .failure || $0.0 == .receipt })
        let inbox = root.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: false)
        let receiver = Session(wire: PublicationWire(wire.sent), name: "Receiver", ask: {
            if case .receive = $0 { return .save(inbox) }
            return .allow
        }, update: { _ in })
        let outcome = try receiver.run(.receive)
        XCTAssertEqual(outcome.receiptWarning, .missing)
        return try XCTUnwrap(outcome.destination)
    }

    func testLostLastVerifiedCanLeavePublishedBatch() throws {
        let wire = sender([.accept, .offset, .verified, .offset])
        let saved = try published([file, empty, folder], over: wire)
        XCTAssertEqual(wire.lastRead, .verified)
        XCTAssertEqual(try Data(contentsOf: saved.appendingPathComponent("a.bin")), bytes)
        XCTAssertEqual(try Data(contentsOf: saved.appendingPathComponent("empty.bin")), Data())
    }

    func testLostEarlierVerifiedStillNeedsEmptyFileDigest() {
        let wire = sender([.accept, .offset])
        XCTAssertThrowsError(try send([file, empty], over: wire)) {
            XCTAssertEqual(($0 as? PublicationWire.Disconnect)?.frame, .verified)
        }
    }

    func testLostDirectoryOnlyAcceptCanLeavePublishedFolder() throws {
        let wire = sender([])
        let saved = try published([folder], over: wire)
        XCTAssertEqual(wire.lastRead, .accept)
        XCTAssertEqual(saved.lastPathComponent, "folder")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: saved.path).isEmpty)
    }

    func testLostAcceptForFilesStillRequiresDigest() {
        for url in [file, empty] {
            XCTAssertThrowsError(try send([url], over: sender([]))) {
                XCTAssertEqual(($0 as? PublicationWire.Disconnect)?.frame, .accept)
            }
        }
    }

    func testLostFinalDigestSendCompletionCanLeavePublishedFile() throws {
        let wire = sender([.accept, .offset])
        wire.afterSend = { if $0 == .digest { throw PublicationWire.Disconnect(frame: $0) } }
        XCTAssertEqual(try Data(contentsOf: published([file], over: wire)), bytes)
        XCTAssertEqual(wire.lastRead, .offset)
    }

    func testLostDirectoryOfferSendCompletionCanLeavePublishedFolder() throws {
        let wire = sender([])
        wire.afterSend = { if $0 == .offer { throw PublicationWire.Disconnect(frame: $0) } }
        XCTAssertEqual(try published([folder], over: wire).lastPathComponent, "folder")
        XCTAssertEqual(wire.lastRead, .paired)
    }

    func testFailedFileOfferPayloadAndEarlierDigestRemainOrdinary() {
        for frame in [Frame.offer, .payload, .digest] {
            let wire = sender([.accept, .offset])
            wire.afterSend = { if $0 == frame { throw PublicationWire.Disconnect(frame: frame) } }
            XCTAssertThrowsError(try send([file, empty], over: wire)) {
                XCTAssertEqual(($0 as? PublicationWire.Disconnect)?.frame, frame)
            }
        }
    }

    func testExplicitRejectionRemainsDefinitive() {
        XCTAssertThrowsError(try send([folder], over: sender([.failure]))) { XCTAssertTrue($0 is PeerFailure) }
        XCTAssertThrowsError(try send([file], over: sender([.accept, .offset, .failure]))) {
            XCTAssertTrue($0 is PeerFailure)
        }
    }

    func testSourceChangeBeforeFinalDigestRemainsLocalFailure() {
        let wire = sender([.accept, .offset])
        wire.afterSend = { if $0 == .payload { try Data().write(to: self.file) } }
        XCTAssertThrowsError(try send([file], over: wire)) { XCTAssertTrue($0 is BoltError) }
        XCTAssertFalse(wire.sent.contains { $0.0 == .digest })
        XCTAssertEqual(wire.sent.last?.0, .failure)
    }
}
