import XCTest
import Network
@testable import BoltTransfer

extension TransferTests {
    func testOnlyValidGreetingAdmittedAfterMalformedCandidates() throws {
        let invalid = [
            Data(),
            Data("{".utf8),
            Data(#"{"name":"Sender","transports":["tcp-tls-1"]}"#.utf8),
            Data(#"{"name":"Sender","transports":["other"],"benchmark":false}"#.utf8),
            Data(#"{"name":"Bad/Name","transports":["tcp-tls-1"],"benchmark":false}"#.utf8)
        ]
        let valid = Data(#"{"name":"Sender","transports":["other","tcp-tls-1"],"benchmark":true}"#.utf8)
        let interface = try loopback()
        let parameters = SecureLink.parameters(interface: interface, identity: try SecureLink.identity())
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let ready = expectation(description: "Listening on loopback")
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        let processed = DispatchSemaphore(value: 0)
        var admitted = [Data]()
        listener.newConnectionHandler = { connection in
            let server = TCPWire(connection, interface: interface)
            defer { server.cancel(); processed.signal() }
            guard (try? server.prepareIncoming()) != nil else { return }
            do { admitted.append(try server.read(.hello)) }
            catch { XCTFail("Could not replay admitted greeting: \(error)") }
        }
        listener.start(queue: DispatchQueue(label: "Tests.incomingHello"))
        wait(for: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port)
        for greeting in invalid + [valid] {
            let connection = NWConnection(host: "127.0.0.1", port: port, using: SecureLink.parameters(interface: interface))
            let client = TCPWire(connection, interface: interface)
            defer { client.cancel() }
            _ = try client.start()
            try client.send(.hello, greeting)
            // Keep each candidate connected until the listener has made its decision.
            guard processed.wait(timeout: .now() + 5) == .success else { return XCTFail("Candidate stalled") }
        }
        XCTAssertEqual(admitted, [valid])
    }

    func testSenderRejectsInvalidRepliesBeforePairing() {
        for reply in [
            Hello(name: "Bad/Name", transports: ["tcp-tls-1"], benchmark: true),
            Hello(name: "Receiver", transports: ["other", "tcp-tls-1"], benchmark: true),
            Hello(name: "Receiver", transports: ["tcp-tls-1"], benchmark: false)
        ] {
            let sender = Session(wire: HelloReplyWire(reply), name: "Sender", ask: { _ in
                XCTFail("Invalid reply reached pairing: \(reply)")
                return .deny
            }, update: { _ in })
            XCTAssertThrowsError(try sender.run(.benchmark))
        }
    }
}

private final class HelloReplyWire: Wire {
    let reply: Hello
    init(_ reply: Hello) { self.reply = reply }
    func start() throws -> String { "0000 0000" }
    func cancel() {}
    func check() throws {}
    func send(_ frame: Frame, _ data: Data) throws {
        XCTAssertTrue(frame == .hello || frame == .failure)
    }
    func read(_ expected: Frame) throws -> Data {
        XCTAssertEqual(expected, .hello)
        return try JSONEncoder().encode(reply)
    }
}
