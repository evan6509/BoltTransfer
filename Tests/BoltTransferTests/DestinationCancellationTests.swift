import CryptoKit
import XCTest
@testable import BoltTransfer

final class DestinationCancellationTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let item = Entry(path: "Box/file", size: 3, directory: false, modified: 1)
    private let bytes = Data([1, 2, 3])

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func directory(_ path: String) -> Entry {
        Entry(path: path, size: 0, directory: true, modified: 1)
    }

    // Run the receiver synchronously so cancellation never depends on disk or socket timing.
    private final class Sender: Wire {
        let manifest: Manifest
        let bytes: Data
        var sent = [Frame]()
        var onCheck: (Frame?) throws -> Void = { _ in }
        private var offset = 0

        init(_ manifest: Manifest, bytes: Data) {
            self.manifest = manifest
            self.bytes = bytes
        }

        func start() throws -> String { "12345678" }
        func cancel() {}
        func check() throws { try onCheck(sent.last) }

        func send(_ frame: Frame, _ data: Data) throws {
            try check()
            if frame == .offset { offset = try JSONDecoder().decode(Int.self, from: data) }
            sent.append(frame)
        }

        func read(_ expected: Frame) throws -> Data {
            switch expected {
            case .hello: return Data(#"{"name":"Sender","transports":["tcp-tls-1"],"benchmark":false}"#.utf8)
            case .paired, .receipt: return Data()
            case .offer:
                struct Offer: Encodable { let id: String; let manifest: Manifest }
                return try JSONEncoder().encode(Offer(id: manifest.transferID(), manifest: manifest))
            case .payload: return bytes.dropFirst(offset)
            case .digest: return Data(SHA256.hash(data: bytes))
            default: throw BoltError("Unexpected test frame.")
            }
        }
    }

    private func receive(_ sender: Sender) throws -> Outcome {
        try Session(wire: sender, name: "Receiver", ask: {
            if case .receive = $0 { return .save(self.root) }
            return .allow
        }, update: { _ in }).run(.receive)
    }

    func testCancelDuringPreparationStopsCreatingDirectoriesAndPreservesPrefix() throws {
        let manifest = Manifest(entries: [directory("Box"), item, directory("Box/one"), directory("Box/two")])
        let payload = try Destination(manifest, in: root).payload
        let first = payload.appendingPathComponent("one")
        let second = payload.appendingPathComponent("two")
        try FileManager.default.removeItem(at: first)
        try FileManager.default.removeItem(at: second)
        try bytes.prefix(1).write(to: payload.appendingPathComponent("file"))

        let sender = Sender(manifest, bytes: bytes)
        sender.onCheck = { _ in
            if FileManager.default.fileExists(atPath: first.path) { throw CancellationError() }
        }
        XCTAssertThrowsError(try receive(sender)) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(sender.sent.contains(.accept))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        XCTAssertEqual(try receive(Sender(manifest, bytes: bytes)).resumed, 1)
    }

    func testCancelAsDigestCompletesKeepsVerifiedBytesForResume() throws {
        let manifest = Manifest(entries: [directory("Box"), item])
        do {
            var cancelled = false
            let staged = try Destination(manifest, in: root) {
                if cancelled { throw CancellationError() }
            }
            let file = try staged.partial(item)
            try file.write(contentsOf: bytes)
            let expected = Data(SHA256.hash(data: bytes))
            XCTAssertThrowsError(try staged.verify(file, item: item, expected: expected) { handle, _ in
                let digest = Data(SHA256.hash(data: try XCTUnwrap(handle.readToEnd())))
                cancelled = true
                return digest
            }) { XCTAssertTrue($0 is CancellationError) }
            try file.close()
        }
        XCTAssertEqual(try receive(Sender(manifest, bytes: bytes)).resumed, item.size)
    }

    func testCancelDuringFinalTreeValidationPreventsDoneAndAllowsResume() throws {
        let children = (0..<16).map { directory("Box/.nested/child\($0)") }
        let manifest = Manifest(entries: [directory("Box"), item, directory("Box/.nested")] + children)
        let sender = Sender(manifest, bytes: bytes)
        var checks = 0
        sender.onCheck = { last in
            guard last == .verified else { return }
            checks += 1
            // Pass the identity, expected path and child name checks, then
            // cancel while walking the nested directories, even with a fallback rehash.
            if checks >= 4 * children.count { throw CancellationError() }
        }
        XCTAssertThrowsError(try receive(sender)) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(sender.sent.contains(.done))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Box").path))
        let result = try receive(Sender(manifest, bytes: bytes))
        XCTAssertEqual(result.resumed, item.size)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(result.destination).appendingPathComponent("file")), bytes)
    }

    private func assertCancelledPublication(onCheck: @escaping (Int) throws -> Void) throws {
        var publishing = false
        var checks = 0
        let staged = try Destination(Manifest(entries: [directory("Box")]), in: root) {
            guard publishing else { return }
            checks += 1
            try onCheck(checks)
        }
        publishing = true
        XCTAssertThrowsError(try staged.publish { _, _ in
            XCTFail("No files expected")
            return Data()
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.payload.path))
    }

    func testCancelWhileSkippingKnownCollisions() throws {
        for index in 1...12 {
            try bytes.write(to: root.appendingPathComponent(index == 1 ? "Box" : "Box \(index)"))
        }
        try assertCancelledPublication { checks in
            if checks == 8 { throw CancellationError() }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Box 13").path))
    }

    func testCancelImmediatelyBeforeRenameAfterExclusiveCollision() throws {
        let original = root.appendingPathComponent("Box")
        try assertCancelledPublication { checks in
            // Each empty-folder attempt checks the name, both directory identities,
            // the empty listing, and finally the rename. Race the first rename.
            if checks == 5 { try self.bytes.write(to: original, options: .withoutOverwriting) }
            if checks == 10 { throw CancellationError() }
        }
        XCTAssertEqual(try Data(contentsOf: original), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Box 2").path))
    }

    func testCancelAfterRenamePreservesSuccess() throws {
        let sender = Sender(Manifest(entries: [directory("Box"), item]), bytes: bytes)
        let final = root.appendingPathComponent("Box")
        sender.onCheck = { _ in
            if FileManager.default.fileExists(atPath: final.path) { throw CancellationError() }
        }
        let result = try receive(sender)
        XCTAssertEqual(result.receiptWarning, .missing)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(result.destination).appendingPathComponent("file")), bytes)
    }
}
