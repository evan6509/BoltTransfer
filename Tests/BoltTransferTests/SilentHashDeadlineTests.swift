import CryptoKit
import Network
import XCTest
@testable import BoltTransfer

private final class DelayedHashPeer: Wire {
    typealias Reply = (frame: Frame, body: Data, delay: Int)
    struct Timeout: Error { let frame: Frame }

    var incoming: [Reply]
    var sent = [Frame]()
    var hashSizes = [Int64]()
    private var pendingHashes = [Frame: Int64]()
    var time: TimeInterval = 0

    init(_ replies: [Reply]) {
        let hello = Data(#"{"name":"Peer","transports":["tcp-tls-1"],"benchmark":false}"#.utf8)
        incoming = [(.hello, hello, 0), (.paired, Data(), 0)] + replies
    }

    func start() throws -> String { "1234 5678" }
    func check() throws {}
    func cancel() {}
    func send(_ frame: Frame, _ data: Data) throws { sent.append(frame) }
    func allowHashing(_ bytes: Int64, before frame: Frame) { pendingHashes[frame] = bytes }

    func read(_ expected: Frame) throws -> Data {
        let bytes = pendingHashes.removeValue(forKey: expected) ?? 0
        let reply = try XCTUnwrap(incoming.first)
        incoming.removeFirst()
        XCTAssertEqual(reply.frame, expected)
        if bytes > 0 { hashSizes.append(bytes) }
        // Each real byte stands for a GiB when computing the production deadline.
        // 100 GiB at 100 MiB/s takes 1,024 seconds, beyond the old 900-second wait.
        let limit = expected.headerTimeout(afterHashing: bytes << 30)
        guard reply.delay <= limit else { throw Timeout(frame: expected) }
        time += Double(reply.delay)
        return reply.body
    }
}

final class SilentHashDeadlineTests: XCTestCase {
    private var root: URL!
    private let bytes = Data(0..<100)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    private func receive(suffix: Data, secondDelay: Int = 0) throws {
        struct Offer: Encodable {
            let id: String
            let manifest: Manifest
        }
        let contents = bytes + suffix
        let item = Entry(path: "file.bin", size: Int64(contents.count), directory: false, modified: 1)
        let manifest = Manifest(entries: [item])
        let checkpoint = try Destination(manifest, in: root).payload
        try bytes.write(to: checkpoint)
        let offer = try JSONEncoder().encode(Offer(id: manifest.transferID(), manifest: manifest))
        var replies: [DelayedHashPeer.Reply] = [(.offer, offer, 0)]
        if !suffix.isEmpty {
            replies.append((.payload, suffix.prefix(1), 1024))
            replies.append((.payload, suffix.dropFirst(), secondDelay))
        }
        replies.append((.digest, Data(SHA256.hash(data: contents)), suffix.isEmpty ? 1024 : 0))
        replies.append((.receipt, Data(), 0))
        let peer = DelayedHashPeer(replies)
        let receiver = Session(wire: peer, name: "Receiver", ask: {
            if case .receive = $0 { return .save(self.root) }
            return .allow
        }, update: { _ in })
        let outcome = try receiver.run(.receive)
        XCTAssertEqual(peer.time, 1024)
        XCTAssertEqual(outcome.resumed, 100)
        XCTAssertEqual(peer.hashSizes, [100])
        XCTAssertEqual(peer.sent, [.hello, .paired, .accept, .offset, .verified, .done])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(outcome.destination)), contents)
    }

    func testDelayedPrefixExtendsOnlyFirstPayloadWait() throws {
        try receive(suffix: Data([100, 101]))
    }

    func testFullResumeExtendsDigestWaitWithoutPayload() throws {
        try receive(suffix: Data())
    }

    func testStalledSecondPayloadStillTimesOut() {
        XCTAssertThrowsError(try receive(suffix: Data([100, 101]), secondDelay: 901)) {
            XCTAssertEqual(($0 as? DelayedHashPeer.Timeout)?.frame, .payload)
        }
    }

    func testVerificationUsesWholeFileAndPublicationAllowsBatchRehash() throws {
        let first = root.appendingPathComponent("a")
        let second = root.appendingPathComponent("b")
        try bytes.write(to: first)
        try bytes.prefix(50).write(to: second)
        let peer = DelayedHashPeer([
            (.accept, Data(), 0),
            (.offset, Data("100".utf8), 0), (.verified, Data(), 1024),
            (.offset, Data("0".utf8), 0), (.verified, Data(), 512),
            (.done, Data(), 1536)
        ])
        let sender = Session(wire: peer, name: "Sender",
                             ask: { _ in .allow }, update: { _ in })
        let outcome = try sender.run(.send([first, second]))
        XCTAssertEqual(peer.time, 3072)
        XCTAssertEqual(peer.hashSizes, [100, 50, 150])
        XCTAssertEqual(peer.sent, [.hello, .paired, .offer, .digest, .payload, .digest, .receipt])
        XCTAssertEqual(outcome.resumed, 100)
    }

    func testTimeoutBoundsAndOrdinaryReads() {
        XCTAssertEqual(Frame.hello.headerTimeout(afterHashing: .max), 20)
        XCTAssertEqual(Frame.receipt.headerTimeout(afterHashing: .max), 20)
        XCTAssertEqual(Frame.offset.headerTimeout(afterHashing: .max), 900)
        XCTAssertEqual(Frame.payload.headerTimeout(afterHashing: 0), 900)
        XCTAssertEqual(Frame.verified.headerTimeout(afterHashing: 1), 900)
        XCTAssertEqual(Frame.verified.headerTimeout(afterHashing: 100 << 30), 3200)
        XCTAssertEqual(Frame.done.headerTimeout(afterHashing: .max), 24 * 60 * 60)
        XCTAssertEqual(Frame.payload.readTimeout, 900)
    }
}

extension TransferTests {
    func testLongHashDeadlineCancelsPendingHeaderRead() throws {
        let interface = try loopback()
        let parameters = SecureLink.parameters(interface: interface, identity: try SecureLink.identity())
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let ready = expectation(description: "Loopback listener ready")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { connection in
            let server = TCPWire(connection, interface: interface)
            defer { server.cancel() }
            do {
                _ = try server.start()
                try server.send(.payload, Data([42]))
                try server.send(.payload, Data([43]))
                _ = try? server.read(.receipt) // Stay silent until the client cancels.
            } catch { XCTFail(error.localizedDescription) }
        }
        listener.start(queue: DispatchQueue(label: "Tests.hashDeadline"))
        wait(for: [ready], timeout: 5)

        let connection = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(listener.port),
                                      using: SecureLink.parameters(interface: interface))
        let pending = expectation(description: "Waiting for verification")
        let finished = expectation(description: "Read cancelled")
        var limits = [Int]()
        let client: Wire = TCPWire(connection, interface: interface) { seconds in
            limits.append(seconds)
            if limits.count == 5 { pending.fulfill() }
            return ProcessInfo.processInfo.systemUptime + Double(seconds)
        }
        defer { client.cancel() }
        _ = try client.start()
        client.allowHashing(.max, before: .verified)
        client.allowHashing(100 << 30, before: .payload)
        XCTAssertEqual(try client.read(.payload), Data([42]))
        XCTAssertEqual(try client.read(.payload), Data([43]))
        XCTAssertEqual(limits, [3200, 900, 900, 900]) // Only the first header gets extra time.
        DispatchQueue.global().async {
            do {
                _ = try client.read(.verified)
                XCTFail("Unexpected verification")
            } catch { finished.fulfill() }
        }
        wait(for: [pending], timeout: 5)
        client.cancel()
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(limits.last, 24 * 60 * 60)
    }
}
