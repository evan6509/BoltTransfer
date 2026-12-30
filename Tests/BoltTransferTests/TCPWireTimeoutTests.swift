import Network
import XCTest
@testable import BoltTransfer

final class TCPWireTimeoutTests: XCTestCase {
    private func withLoopback(_ timeouts: TCPWire.Timeouts, stallStart: Bool = false,
                              _ test: (TCPWire, NWConnection, NWConnection?) throws -> Void) throws {
        let interface = try XCTUnwrap(IPv4Address("127.0.0.1%lo0")?.interface)
        let parameters = SecureLink.parameters(interface: interface, identity: try SecureLink.identity())
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "TimeoutTests.listener")
        let port = Completion<NWEndpoint.Port>()
        var peer: NWConnection?
        listener.stateUpdateHandler = { [weak listener] state in
            if case .ready = state, let value = listener?.port { port.finish(.success(value)) }
            if case .failed(let error) = state { port.finish(.failure(error)) }
        }
        listener.newConnectionHandler = { connection in
            peer = connection
            // Withhold the TLS handshake until the client's start deadline expires.
            if !stallStart { connection.start(queue: queue) }
        }
        listener.start(queue: queue)
        defer {
            listener.cancel()
            queue.sync { peer?.cancel() }
        }
        let client = NWConnection(host: "127.0.0.1", port: try port.wait(until: .now() + 3),
                                  using: SecureLink.parameters(interface: interface))
        let wire = TCPWire(client, interface: interface, timeouts: timeouts)
        defer { wire.cancel() }
        if !stallStart { _ = try wire.start() }
        try test(wire, client, queue.sync { peer })
    }

    private func assertTimeout(_ wire: TCPWire, _ operation: () throws -> Void) {
        XCTAssertThrowsError(try operation()) { error in
            XCTAssertEqual((error as? BoltError)?.message, "The other Mac stopped responding. Check the cable and retry.")
        }
        XCTAssertThrowsError(try wire.check())
    }

    private func runSession(_ wire: TCPWire, _ operation: TransferOperation) {
        let session = Session(wire: TimeoutProbe(wire), name: "Local", ask: { _ in
            XCTFail("Reached consent after a stalled handshake")
            return .deny
        }, update: { _ in })
        assertTimeout(wire) { _ = try session.run(operation) }
    }

    func testStalledReceiptPreventsReuseOfEstablishedConnection() throws {
        try withLoopback(.init(send: 0.1, readDeadline: { _ in .now() + 0.03 })) { wire, _, _ in
            assertTimeout(wire) { try wire.expect(.receipt) }
            XCTAssertThrowsError(try wire.start())
            XCTAssertThrowsError(try wire.signal(.failure))
            XCTAssertThrowsError(try wire.expect(.receipt)) { error in
                XCTAssertEqual((error as? BoltError)?.message, "The wired connection closed.")
            }
        }
    }

    func testStalledStartClosesBeforeSessionCleanup() throws {
        try withLoopback(.init(start: 0.03, send: 0.1), stallStart: true) { wire, _, _ in
            runSession(wire, .receive)
        }
    }

    func testStalledSendClosesBeforeSessionCleanup() throws {
        try withLoopback(.init(send: 0.03)) { wire, client, _ in
            // Suppress contentProcessed deterministically without filling TCP buffers.
            let callbacks = try XCTUnwrap(client.queue)
            callbacks.suspend()
            defer { callbacks.resume() }
            runSession(wire, .benchmark)
        }
    }

    func testStalledHelloReadClosesBeforeSessionCleanup() throws {
        try withLoopback(.init(send: 0.1, readDeadline: { _ in .now() + 0.03 })) { wire, _, _ in
            runSession(wire, .receive)
        }
    }

    func testStalledBodyClosesUnderlyingConnection() throws {
        try withLoopback(.init(readDeadline: { _ in .now() + 0.1 })) { wire, _, server in
            let server = try XCTUnwrap(server)
            let closed = expectation(description: "Peer sees connection close")
            server.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, complete, error in
                XCTAssertTrue(complete || error != nil)
                closed.fulfill()
            }
            // A valid v1 header promises one payload byte which never arrives.
            let header = Data([0x42, 0x54, 1, Frame.payload.rawValue, 0, 0, 0, 1])
            let sent = expectation(description: "Payload header sent")
            server.send(content: header, completion: .contentProcessed { error in
                XCTAssertNil(error)
                sent.fulfill()
            })
            wait(for: [sent], timeout: 2)
            assertTimeout(wire) { _ = try wire.read(.payload) }
            wait(for: [closed], timeout: 2)
        }
    }

    func testStalledHeaderInheritedFromConsentIsTerminal() throws {
        try withLoopback(.init(readDeadline: { _ in .now() + 0.03 })) { wire, _, _ in
            let decision = Completion<Decision>()
            _ = try wire.withConsent(pairing: true, decision: decision) {
                decision.finish(.success(.allow))
                return try decision.wait(until: .now())
            }
            assertTimeout(wire) { try wire.expect(.paired) }
        }
    }
}

// Observe the boundary before Session.run's deferred cancel can hide an open wire.
private final class TimeoutProbe: Wire {
    let wire: TCPWire
    init(_ wire: TCPWire) { self.wire = wire }

    func start() throws -> String { try wire.start() }
    func check() throws { try wire.check() }
    func read(_ expected: Frame) throws -> Data { try wire.read(expected) }
    func send(_ frame: Frame, _ data: Data) throws {
        XCTAssertNotEqual(frame, .failure, "A timed-out session must not attempt a second send")
        try wire.send(frame, data)
    }
    func cancel() {
        XCTAssertThrowsError(try wire.check(), "Timeout left the connection open")
        wire.cancel()
    }
}
