import XCTest
@testable import BoltTransfer

private final class AcknowledgmentWire: Wire {
    var incoming: [(Frame, Data)]
    var outgoing = [(Frame, Data)]()
    var writes = [Frame]()
    var reads = [Frame]()
    var failSend: Frame?
    var onVerified: (() throws -> Void)?

    init(_ incoming: [(Frame, Data)]) {
        self.incoming = incoming
    }

    func start() throws -> String { "1234 5678" }
    func cancel() {}
    func check() throws {}

    func send(_ frame: Frame, _ data: Data) throws {
        writes.append(frame)
        if frame == failSend { throw BoltError("Disconnected while sending.") }
        outgoing.append((frame, data))
        if frame == .verified { XCTAssertNoThrow(try onVerified?()) }
    }

    func read(_ expected: Frame) throws -> Data {
        reads.append(expected)
        guard !incoming.isEmpty else { throw BoltError("Disconnected while receiving.") }
        let (frame, data) = incoming.removeFirst()
        if frame == .failure { throw PeerFailure(errorDescription: String(decoding: data, as: UTF8.self)) }
        XCTAssertEqual(frame, expected)
        return data
    }
}

final class TransferAcknowledgmentTests: XCTestCase {
    private var root: URL!
    private var source: URL!
    private var inbox: URL!
    private let bytes = Data([1, 2, 3])

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        inbox = root.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        source = root.appendingPathComponent("example.bin")
        try bytes.write(to: source)
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    // Replay the real sender's frames to the receiver without relying on socket timing.
    private func senderWire() -> AcknowledgmentWire {
        let hello = Data(#"{"name":"Receiver","transports":["tcp-tls-1"],"benchmark":false}"#.utf8)
        return AcknowledgmentWire([(.hello, hello), (.paired, Data()), (.accept, Data()),
                                   (.offset, Data("0".utf8)), (.verified, Data())])
    }

    private func send(_ wire: AcknowledgmentWire) throws -> Outcome {
        try Session(wire: wire, name: "Sender", ask: { _ in .allow }, update: { _ in }).run(.send([source]))
    }

    private func receiverWire() throws -> AcknowledgmentWire {
        let sender = senderWire()
        sender.incoming.append((.done, Data()))
        _ = try send(sender)
        return AcknowledgmentWire(sender.outgoing)
    }

    private func receive(_ wire: AcknowledgmentWire) throws -> Outcome {
        try Session(wire: wire, name: "Receiver", ask: { request in
            if case .receive = request { return .save(self.inbox) }
            return .allow
        }, update: { _ in }).run(.receive)
    }

    func testFailedDonePreservesPublishedFileWithoutConfirmingSender() throws {
        let sender = senderWire()
        XCTAssertThrowsError(try send(sender)) { XCTAssertTrue($0 is DeliveryUnconfirmed) }
        XCTAssertEqual(sender.reads.last, .done)
        XCTAssertFalse(sender.writes.contains(.receipt))
        XCTAssertFalse(sender.writes.contains(.failure))

        let receiver = AcknowledgmentWire(sender.outgoing)
        receiver.failSend = .done
        let original = inbox.appendingPathComponent(source.lastPathComponent)
        try Data([9]).write(to: original)
        let result = try receive(receiver)
        let saved = try XCTUnwrap(result.destination)
        XCTAssertEqual(saved.lastPathComponent, "example 2.bin")
        XCTAssertEqual(try Data(contentsOf: saved), bytes)
        XCTAssertEqual(try Data(contentsOf: original), Data([9]))
        XCTAssertEqual(receiver.writes.last, .done)
        XCTAssertFalse(receiver.reads.contains(.receipt))
        XCTAssertFalse(receiver.writes.contains(.failure))

        let history = try JSONEncoder().encode([result.record(sent: false, route: "Test")])
        let record = try XCTUnwrap(JSONDecoder().decode([Record].self, from: history).first)
        XCTAssertEqual(record.destination, saved)
        XCTAssertEqual(record.receiptWarning, .missing)
    }

    func testFailedReceiptPreservesBothSuccessfulResults() throws {
        let sender = senderWire()
        sender.incoming.append((.done, Data()))
        sender.failSend = .receipt
        let sent = try send(sender)
        XCTAssertEqual(sent.bytes, Int64(bytes.count))
        XCTAssertEqual(sent.receiptWarning, .sendFailed)
        XCTAssertEqual(sender.writes.last, .receipt)
        XCTAssertFalse(sender.writes.contains(.failure))

        let receiver = AcknowledgmentWire(sender.outgoing)
        let received = try receive(receiver)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(received.destination)), bytes)
        XCTAssertEqual(received.receiptWarning, .missing)
        XCTAssertEqual(receiver.reads.last, .receipt)
        XCTAssertFalse(receiver.writes.contains(.failure))
    }

    func testPublicationFailureIsReportedToSender() throws {
        let receiver = try receiverWire()
        let payload = try Destination(Selection.scan([source]).manifest, in: inbox).payload
        // Force publication to fail after verification, before any rename can succeed.
        receiver.onVerified = { try FileManager.default.removeItem(at: payload) }
        XCTAssertThrowsError(try receive(receiver))
        XCTAssertEqual(receiver.writes.suffix(2), [.verified, .failure])
        XCTAssertFalse(receiver.writes.contains(.done))
        XCTAssertFalse(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("example.bin").path))

        let replay = AcknowledgmentWire(receiver.outgoing)
        XCTAssertThrowsError(try send(replay)) { XCTAssertTrue($0 is PeerFailure) }
        XCTAssertEqual(replay.reads.last, .done)
        XCTAssertFalse(replay.writes.contains(.receipt))
    }

    func testNonemptyDoneDoesNotConfirmDelivery() throws {
        let sender = senderWire()
        sender.incoming.append((.done, bytes))
        XCTAssertThrowsError(try send(sender)) { XCTAssertTrue($0 is DeliveryUnconfirmed) }
        XCTAssertFalse(sender.writes.contains(.receipt))
    }

    func testNormalAcknowledgmentHasNoWarning() throws {
        let sender = senderWire()
        sender.incoming.append((.done, Data()))
        XCTAssertNil(try send(sender).receiptWarning)
        let receiver = AcknowledgmentWire(sender.outgoing)
        let received = try receive(receiver)
        XCTAssertNil(received.receiptWarning)
        XCTAssertTrue(receiver.incoming.isEmpty)
        XCTAssertEqual(receiver.reads.last, .receipt)

        // Older history entries have no receipt warning field.
        let history = try JSONEncoder().encode(received.record(sent: false, route: "Test"))
        XCTAssertFalse(String(decoding: history, as: UTF8.self).contains("receiptWarning"))
        XCTAssertNil(try JSONDecoder().decode(Record.self, from: history).receiptWarning)
    }

    func testFailedVerificationSignalStillStopsBeforePublication() throws {
        let receiver = try receiverWire()
        receiver.failSend = .verified
        XCTAssertThrowsError(try receive(receiver))
        XCTAssertTrue(receiver.writes.contains(.verified))
        XCTAssertEqual(receiver.writes.last, .failure)
        XCTAssertFalse(receiver.writes.contains(.done))
        XCTAssertFalse(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("example.bin").path))
    }
}
