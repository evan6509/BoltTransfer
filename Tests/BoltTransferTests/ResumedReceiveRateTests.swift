import XCTest
import CryptoKit
@testable import BoltTransfer

final class ResumedReceiveRateTests: XCTestCase {
    func testOneBlockResumeTimesFirstReadAndCountsOnlyNewBytes() throws {
        let (result, rates) = try receive(savedBytes: 6)
        XCTAssertEqual(rates, [1]) // Two new bytes in two seconds.
        XCTAssertEqual(result.rate, 1)
    }

    func testFullResumeSkipsPayload() throws {
        let (result, rates) = try receive(savedBytes: 8)
        XCTAssertTrue(rates.isEmpty)
        XCTAssertEqual(result.rate, 0)
        XCTAssertEqual(result.elapsed, 5) // Only the digest wait.
    }

    func testFreshReceiveTimesFirstRead() throws {
        let (result, rates) = try receive(savedBytes: 0)
        XCTAssertEqual(rates, [4])
        XCTAssertEqual(result.rate, 4)
    }

    private func receive(savedBytes: Int) throws -> (Outcome, [Double]) {
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: inbox) }
        let wire = DelayedPayloadWire()
        if savedBytes > 0 {
            let destination = try Destination(wire.manifest, in: inbox)
            try wire.bytes.prefix(savedBytes).write(to: destination.payload)
        }
        var rates = [Double]()
        let receiver = Session(wire: wire, name: "Receiver", ask: {
            if case .receive = $0 { return .save(inbox) }
            return .allow
        }, update: {
            if $0.label == "Receiving" { rates.append($0.rate) }
        })
        receiver.uptime = { wire.time }
        let result = try receiver.run(.receive)
        XCTAssertEqual(result.resumed, Int64(savedBytes))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(result.destination)), wire.bytes)
        return (result, rates)
    }
}

private final class DelayedPayloadWire: Wire {
    let bytes = Data("abcdefgh".utf8)
    var manifest: Manifest {
        Manifest(entries: [Entry(path: "file.bin", size: Int64(bytes.count), directory: false, modified: 1)])
    }
    var time: TimeInterval = 100
    private var offset = 0

    func start() throws -> String { "1234 5678" }
    func cancel() {}
    func check() throws {}

    func send(_ frame: Frame, _ data: Data) throws {
        if frame == .offset { offset = try JSONDecoder().decode(Int.self, from: data) }
    }

    func read(_ expected: Frame) throws -> Data {
        switch expected {
        case .hello:
            return Data(#"{"name":"Sender","transports":["tcp-tls-1"],"benchmark":false}"#.utf8)
        case .paired, .receipt:
            return Data()
        case .offer:
            struct Offer: Encodable {
                let id: String
                let manifest: Manifest
            }
            return try JSONEncoder().encode(Offer(id: manifest.transferID(), manifest: manifest))
        case .payload:
            time += 2
            return bytes.dropFirst(offset)
        case .digest:
            time += 5
            return Data(SHA256.hash(data: bytes))
        default:
            throw BoltError("Unexpected frame requested.")
        }
    }
}
