import XCTest
import Network
import CryptoKit
@testable import BoltTransfer

final class TransferTests: XCTestCase {
    var base: URL!
    var inbox: URL!
    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        inbox = base.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        if let base { try FileManager.default.removeItem(at: base) }
    }

    func loopback() throws -> NWInterface {
        let monitor = NWPathMonitor(requiredInterfaceType: .loopback)
        let ready = expectation(description: "Loopback interface")
        monitor.pathUpdateHandler = { _ in ready.fulfill() }
        monitor.start(queue: .global())
        defer { monitor.cancel() }
        wait(for: [ready], timeout: 3)
        return try XCTUnwrap(monitor.currentPath.availableInterfaces.first { $0.type == .loopback })
    }

    // Exercise the same interface binding as the app without using a physical network.
    func exchange(_ operation: TransferOperation, deny: Bool = false, interrupt: Bool = false, corrupt: Bool = false) throws -> (Outcome?, Outcome?) {
        let interface = try loopback()
        let ready = expectation(description: "Listening")
        let finished = expectation(description: "Receiver finished")
        let parameters = SecureLink.parameters(interface: interface, identity: try SecureLink.identity())
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.fulfill()
            case .failed(let error): XCTFail(error.localizedDescription)
            default: break
            }
        }
        let destination = inbox!
        var received: Outcome?
        var receiverCode = ""
        var senderCode = ""
        var receiverError: Error?
        listener.newConnectionHandler = { connection in
            let wire = TCPWire(connection, interface: interface)
            let receiver = Session(wire: wire, name: "Receiver", ask: {
                switch $0 {
                case .pair(_, let code): receiverCode = code
                case .receive: return deny ? .deny : .save(destination)
                case .benchmark: break
                }
                return .allow
            }, update: {
                if interrupt && $0.label == "Receiving" && $0.completed > 0 { wire.cancel() }
            })
            do { received = try receiver.run(.receive) } catch { receiverError = error }
            finished.fulfill()
        }
        listener.start(queue: DispatchQueue(label: "Tests.listener"))
        wait(for: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port)
        let connection = NWConnection(host: "127.0.0.1", port: port, using: SecureLink.parameters(interface: interface))
        let sender = Session(wire: TCPWire(connection, interface: interface), name: "Sender", ask: {
            if case .pair(_, let code) = $0 { senderCode = code }
            return .allow
        }, update: { _ in })
        var sent: Outcome?
        var senderError: Error?
        do { sent = try sender.run(operation) } catch { senderError = error }
        wait(for: [finished], timeout: 30)
        XCTAssertFalse(senderCode.isEmpty)
        XCTAssertEqual(senderCode, receiverCode)
        if deny || interrupt || corrupt {
            XCTAssertNotNil(receiverError)
            XCTAssertNotNil(senderError)
        } else {
            if let receiverError { throw receiverError }
            if let senderError { throw senderError }
        }
        return (sent, received)
    }

    func testTLSResumeAndConflict() throws {
        let url = base.appendingPathComponent("video.mov")
        let bytes = Data((0..<(TCPWire.chunk * 3 + 37)).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: url)
        let original = inbox.appendingPathComponent("video.mov")
        try Data([1]).write(to: original)
        _ = try exchange(.send([url]), interrupt: true)
        let (sent, received) = try exchange(.send([url]))
        XCTAssertEqual(sent?.resumed, Int64(TCPWire.chunk))
        XCTAssertEqual(received?.destination?.lastPathComponent, "video 2.mov")
        XCTAssertEqual(try Data(contentsOf: original), Data([1]))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(received?.destination)), bytes)
    }

    func testFoldersAndDenial() throws {
        let folder = base.appendingPathComponent("Photos")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        let empty = base.appendingPathComponent("empty.txt")
        try Data().write(to: empty)
        try Data([4,5]).write(to: folder.appendingPathComponent("a.png"))
        _ = try exchange(.send([empty, folder]), deny: true)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: inbox.path).isEmpty)
        let (_, result) = try exchange(.send([empty, folder]))
        let root = try XCTUnwrap(result?.destination)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Photos/a.png")), Data([4,5]))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("empty.txt")), Data())
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Photos/Empty").path))
    }

    func testBenchmark() throws {
        let (sent, received) = try exchange(.benchmark)
        XCTAssertEqual(sent?.bytes, Session.testSize)
        XCTAssertEqual(received?.bytes, Session.testSize)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: inbox.path).isEmpty)
    }
}

extension TransferTests {
    func testCorruptCheckpointMustNotPublish() throws {
        let url = base.appendingPathComponent("resumed.bin")
        try Data([10,20,30,40]).write(to: url)
        let manifest = try Selection.scan([url]).manifest
        let destination = try Destination(manifest, in: inbox)
        try Data([99,99]).write(to: destination.payload)
        _ = try exchange(.send([url]), corrupt: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("resumed.bin").path))
        XCTAssertEqual(try Data(contentsOf: destination.payload).count, 0)
        let (_, received) = try exchange(.send([url]))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(received?.destination)), Data([10,20,30,40]))
    }

    func testLargeStream() throws {
        let file = base.appendingPathComponent("Video.bin")
        try Data().write(to: file)
        let block = Data(repeating: 42, count: TCPWire.chunk)
        let blocks = ProcessInfo.processInfo.environment["BOLT_STRESS"] == "1" ? 2049 : 256
        let writer = try FileHandle(forWritingTo: file)
        for _ in 0..<blocks { try writer.write(contentsOf: block) }
        try writer.close()
        let (sent, received) = try exchange(.send([file]))
        let result = try XCTUnwrap(received)
        XCTAssertEqual(result.bytes, Int64(blocks * block.count))
        XCTAssertEqual(sent?.bytes, result.bytes)
        let reader = try FileHandle(forReadingFrom: XCTUnwrap(result.destination))
        defer { try? reader.close() }
        for _ in 0..<blocks {
            try autoreleasepool {
                let data = try reader.read(upToCount: block.count)
                XCTAssertEqual(data, block)
            }
        }
        XCTAssertEqual(try reader.read(upToCount: 1)?.count ?? 0, 0)
    }
}

extension TransferTests {
    func testScopedBonjour() throws {
        // Exercise the same scoped-address lookup used for direct bridges.
        let interface = try XCTUnwrap(Hardware.activeInterface(named: "lo0") { key in
            key.hasSuffix("/Link") ? ["Active": true] : ["Addresses": ["127.0.0.1"]]
        })
        XCTAssertEqual(interface, try loopback())
        XCTAssertTrue(Hardware.candidates(.thunderbolt, interfaces: [interface]).isEmpty)
        XCTAssertTrue(Hardware.candidates(.ethernet, interfaces: [interface]).isEmpty)
        let parameters = SecureLink.parameters(interface: interface, identity: try SecureLink.identity())
        let listener = try NWListener(using: parameters)
        let type = "_bolttest._tcp"
        let id = UUID().uuidString
        listener.service = NWListener.Service(name: id, type: type, domain: nil,
            txtRecord: NWTXTRecord(["v":"1", "id":id, "name":"Test Mac", "mode":"tcp-tls-1"]))
        let connected = expectation(description: "TLS on discovered endpoint")
        var serverCode: String?
        var endpoint: NWEndpoint?
        let destination = inbox!
        listener.newConnectionHandler = { connection in
            let server = TCPWire(connection, interface: interface)
            guard (try? server.prepareIncoming()) != nil else { server.cancel(); return }
            defer { connected.fulfill() }
            let receiver = Session(wire: server, name: "Test Mac", ask: { request in
                switch request {
                case .pair(let name, let code):
                    XCTAssertEqual(name, "Sender")
                    serverCode = code
                    return .allow
                case .receive: return .save(destination)
                case .benchmark: return .deny
                }
            }, update: { _ in })
            do { _ = try receiver.run(.receive) }
            catch { XCTFail(error.localizedDescription) }
        }
        let params = NWParameters()
        params.requiredInterface = interface
        params.prohibitedInterfaceTypes = [.wifi, .cellular]
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: type, domain: nil), using: params)
        let found = expectation(description: "Scoped test advertisement")
        browser.browseResultsChangedHandler = { results, _ in
            for result in results {
                guard case .bonjour(let txt) = result.metadata, txt.dictionary["id"] == id else { continue }
                XCTAssertTrue(result.interfaces.contains(interface))
                XCTAssertEqual(txt.dictionary["name"], "Test Mac")
                endpoint = result.endpoint
                found.fulfill()
                browser.cancel()
                return
            }
        }
        listener.start(queue: .global())
        browser.start(queue: .global())
        defer {
            browser.cancel()
            listener.cancel()
        }
        wait(for: [found], timeout: 5)
        let connection = NWConnection(to: try XCTUnwrap(endpoint), using: SecureLink.parameters(interface: interface))
        var senderCode: String?
        let sender = Session(wire: TCPWire(connection, interface: interface), name: "Sender", ask: { request in
            guard case .pair(let name, let code) = request else { return .deny }
            XCTAssertEqual(name, "Test Mac")
            senderCode = code
            return .allow
        }, update: { _ in })
        let file = base.appendingPathComponent("hello.txt")
        try Data("Hello".utf8).write(to: file)
        _ = try sender.run(.send([file]))
        wait(for: [connected], timeout: 5)
        XCTAssertNotNil(senderCode)
        XCTAssertEqual(senderCode, serverCode)
    }
}
