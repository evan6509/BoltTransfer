import XCTest
import Network
@testable import BoltTransfer

final class ConsentLifecycleTests: XCTestCase {
    private func withPeers(_ body: (TCPWire, TCPWire) throws -> Void) throws {
        let interface = try XCTUnwrap(IPv4Address("127.0.0.1%lo0")?.interface)
        let parameters = SecureLink.parameters(interface: interface, identity: try SecureLink.identity())
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let listening = expectation(description: "Loopback listener ready")
        let connected = expectation(description: "TLS ready")
        var server: Result<TCPWire, Error>?
        listener.stateUpdateHandler = { state in
            if case .ready = state { listening.fulfill() }
            if case .failed(let error) = state { XCTFail(error.localizedDescription) }
        }
        listener.newConnectionHandler = { connection in
            server = Result {
                let wire = TCPWire(connection, interface: interface)
                _ = try wire.start()
                return wire
            }
            connected.fulfill()
        }
        listener.start(queue: DispatchQueue(label: "ConsentTests.listener"))
        wait(for: [listening], timeout: 3)
        let connection = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(listener.port),
                                      using: SecureLink.parameters(interface: interface))
        let client = TCPWire(connection, interface: interface)
        defer { client.cancel() }
        _ = try client.start()
        wait(for: [connected], timeout: 3)
        let receiver = try XCTUnwrap(server).get()
        defer { receiver.cancel() }
        try body(client, receiver)
    }

    private func interruptPairing(_ interrupt: (TCPWire, TCPWire) throws -> Void) throws {
        try withPeers { peer, local in
            let prompt = Prompt(.pair(name: "Peer", code: try local.start()))
            let shown = expectation(description: "Pairing displayed")
            let removed = expectation(description: "Pairing dismissed")
            let finished = expectation(description: "Worker released")
            DispatchQueue.global().async {
                let result = Result {
                    try prompt.wait(on: local, present: { shown.fulfill() }, dismiss: { removed.fulfill() })
                }
                if case .success = result { XCTFail("Interrupted prompt returned a decision") }
                XCTAssertFalse(prompt.pending)
                finished.fulfill()
            }
            wait(for: [shown], timeout: 3)
            try interrupt(peer, local)
            wait(for: [removed, finished], timeout: 3)
        }
    }

    func testDeclineWithoutWaitingForEOF() throws {
        try interruptPairing { peer, _ in
            try peer.send(.failure, Data("Pairing declined.".utf8))
        }
    }

    func testCloseAfterEarlyPairingApproval() throws {
        try interruptPairing { peer, _ in
            try peer.signal(.paired)
            peer.cancel()
        }
    }

    func testLocalCancellation() throws {
        try interruptPairing { _, local in local.cancel() }
    }

    func testDisconnectBeforeMainQueuePresents() throws {
        try withPeers { peer, local in
            let prompt = Prompt(.pair(name: "Peer", code: try local.start()))
            let removed = expectation(description: "Queued prompt discarded")
            let finished = DispatchSemaphore(value: 0)
            // Keep the main queue occupied until the worker has observed EOF.
            XCTAssertTrue(Thread.isMainThread)
            DispatchQueue.global().async {
                defer { finished.signal() }
                let result = Result {
                    try prompt.wait(on: local, present: { XCTFail("Presented a stale prompt") },
                                    dismiss: { removed.fulfill() })
                }
                if case .success = result { XCTFail("Interrupted prompt returned a decision") }
            }
            peer.cancel()
            XCTAssertEqual(finished.wait(timeout: .now() + 3), .success)
            XCTAssertFalse(prompt.pending)
            wait(for: [removed], timeout: 3)
        }
    }

    func testSenderCancelsDuringDestinationChoice() throws {
        try exchange(cancel: true)
    }

    func testSenderCancelsDuringLinkTestConsent() throws {
        try exchange(cancel: true, benchmark: true)
    }

    func testPairingBeforeOfferAndSuccessfulTransfer() throws {
        try exchange(cancel: false)
    }

    private func exchange(cancel: Bool, benchmark: Bool = false) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let inbox = root.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("sample")
        if !benchmark { try Data([1, 2, 3]).write(to: file) }

        try withPeers { client, server in
            let sent = expectation(description: "Sender finished")
            let received = expectation(description: "Receiver finished")
            let approved = expectation(description: "Sender signalled pairing")
            let shown = expectation(description: "Receiver pairing displayed")
            let consent = expectation(description: "Transfer prompt displayed")
            let removed = expectation(description: "Transfer prompt dismissed")
            var pairing: Prompt?
            let probe = PairingProbe(client, approved: approved)
            let sender = Session(wire: probe, name: "Sender", ask: { request in
                let prompt = Prompt(request)
                return try prompt.wait(on: client, present: { prompt.resolve(.allow) }, dismiss: {})
            }, update: { _ in })
            let receiver = Session(wire: server, name: "Receiver", ask: { request in
                let prompt = Prompt(request)
                return try prompt.wait(on: server, present: {
                    if case .pair = request {
                        pairing = prompt
                        shown.fulfill()
                    } else {
                        if case .benchmark = request { XCTAssertTrue(benchmark) } else { XCTAssertFalse(benchmark) }
                        consent.fulfill()
                        if cancel { client.cancel() } else { prompt.resolve(.save(inbox)) }
                    }
                }, dismiss: {
                    if case .pair = request { return }
                    XCTAssertFalse(prompt.pending)
                    if case .receive = request, cancel {
                        XCTAssertFalse(prompt.resolve(.save(inbox)), "Late panel result was accepted")
                    }
                    removed.fulfill()
                })
            }, update: { _ in })
            DispatchQueue.global().async {
                let result = Result { try receiver.run(.receive) }
                self.check(result, cancelled: cancel)
                received.fulfill()
            }
            DispatchQueue.global().async {
                let result = Result { try sender.run(benchmark ? .benchmark : .send([file])) }
                self.check(result, cancelled: cancel)
                sent.fulfill()
            }
            // The sender must be able to signal first, while the receiver is still deciding.
            wait(for: [shown, approved], timeout: 3)
            XCTAssertTrue(try XCTUnwrap(pairing).resolve(.allow))
            wait(for: [consent, removed, received, sent], timeout: 5)
            if cancel {
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: inbox.path).isEmpty)
            } else {
                XCTAssertEqual(try Data(contentsOf: inbox.appendingPathComponent("sample")), Data([1, 2, 3]))
            }
        }
    }

    private func check(_ result: Result<Outcome, Error>, cancelled: Bool) {
        if cancelled { XCTAssertThrowsError(try result.get()) }
        else { XCTAssertEqual(try result.get().bytes, 3) }
    }
}

// Observe the sender's actual wire order without delaying either .paired signal.
private final class PairingProbe: Wire {
    let wire: TCPWire
    let approved: XCTestExpectation
    var sentPair = false
    var receivedPair = false

    init(_ wire: TCPWire, approved: XCTestExpectation) {
        self.wire = wire
        self.approved = approved
    }
    func start() throws -> String { try wire.start() }
    func cancel() { wire.cancel() }
    func check() throws { try wire.check() }

    func send(_ frame: Frame, _ data: Data) throws {
        if frame == .offer { XCTAssertTrue(sentPair && receivedPair) }
        try wire.send(frame, data)
        if frame == .paired {
            sentPair = true
            approved.fulfill()
        }
    }

    func read(_ expected: Frame) throws -> Data {
        if expected == .paired { XCTAssertTrue(sentPair) }
        let data = try wire.read(expected)
        if expected == .paired { receivedPair = true }
        return data
    }
}
