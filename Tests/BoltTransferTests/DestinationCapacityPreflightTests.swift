import CryptoKit
import XCTest
@testable import BoltTransfer

final class DestinationCapacityPreflightTests: XCTestCase {
    private let files = FileManager.default
    private var root: URL!

    override func setUpWithError() throws {
        root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let root { try files.removeItem(at: root) }
    }

    private func folder(_ path: String) -> Entry {
        Entry(path: path, size: 0, directory: true, modified: 1)
    }

    // Exercise normal receiver verification and publication without a network connection.
    private final class Sender: Wire {
        let manifest: Manifest
        let contents: [Data]
        var offsets = [Int]()

        init(_ manifest: Manifest, contents: [Data]) {
            self.manifest = manifest
            self.contents = contents
        }

        func start() throws -> String { "1234 5678" }
        func cancel() {}
        func check() throws {}

        func send(_ frame: Frame, _ data: Data) throws {
            if frame == .offset { offsets.append(try JSONDecoder().decode(Int.self, from: data)) }
        }

        func read(_ expected: Frame) throws -> Data {
            switch expected {
            case .hello: return Data(#"{"name":"Sender","transports":["tcp-tls-1"],"benchmark":false}"#.utf8)
            case .paired, .receipt: return Data()
            case .offer:
                struct Offer: Encodable { let id: String; let manifest: Manifest }
                return try JSONEncoder().encode(Offer(id: manifest.transferID(), manifest: manifest))
            case .payload, .digest:
                let index = offsets.count - 1
                guard contents.indices.contains(index) else { throw BoltError("Missing file offset.") }
                let bytes = contents[index]
                return expected == .payload ? bytes.dropFirst(offsets[index]) : Data(SHA256.hash(data: bytes))
            default: throw BoltError("Unexpected test frame.")
            }
        }
    }

    private func receive(_ sender: Sender) throws -> URL {
        let session = Session(wire: sender, name: "Receiver", ask: {
            if case .receive = $0 { return .save(self.root) }
            return .allow
        }, update: { _ in })
        return try XCTUnwrap(session.run(.receive).destination)
    }

    private func assertRejectedWithoutChanges(_ manifest: Manifest, capacity: Int64) throws {
        let before = try files.subpathsOfDirectory(atPath: root.path).sorted()
        XCTAssertThrowsError(try Destination(manifest, in: root, capacity: capacity)) {
            XCTAssertTrue($0.localizedDescription.contains("Insufficient free space"))
        }
        XCTAssertEqual(try files.subpathsOfDirectory(atPath: root.path).sorted(), before)
    }

    func testNestedBatchRejectionLeavesNoStageAndRetryPublishes() throws {
        let item = Entry(path: "album/trip/photo", size: 2, directory: false, modified: 1)
        let manifest = Manifest(entries: [folder("album"), folder("album/trip"), item, folder("empty")])
        let unrelated = root.appendingPathComponent("keep")
        try Data([9]).write(to: unrelated)
        try assertRejectedWithoutChanges(manifest, capacity: manifest.total - 1)

        let stage = try Destination(manifest, in: root, capacity: manifest.total).stage
        let sender = Sender(manifest, contents: [Data([1, 2])])
        let published = try receive(sender)
        XCTAssertEqual(sender.offsets, [0])
        XCTAssertEqual(try Data(contentsOf: published.appendingPathComponent(item.path)), Data([1, 2]))
        XCTAssertTrue(try files.contentsOfDirectory(atPath: published.appendingPathComponent("empty").path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([9]))
        XCTAssertFalse(files.fileExists(atPath: stage.path))
    }

    func testRejectedResumePreservesPrefixAndDoesNotRecreateMissingFolders() throws {
        let saved = Entry(path: "album/photo", size: 4, directory: false, modified: 1)
        let pending = Entry(path: "album/trip/day/photo", size: 3, directory: false, modified: 1)
        let manifest = Manifest(entries: [
            folder("album"), saved, folder("album/empty"), folder("album/trip"), folder("album/trip/day"), pending
        ])
        let payload = try Destination(manifest, in: root, capacity: manifest.total).payload
        let prefix = payload.appendingPathComponent("photo")
        try Data([1, 2]).write(to: prefix)
        try files.removeItem(at: payload.appendingPathComponent("trip"))
        let unrelated = payload.deletingLastPathComponent().appendingPathComponent("keep")
        try Data([9]).write(to: unrelated)

        try assertRejectedWithoutChanges(manifest, capacity: pending.size - 1)
        XCTAssertEqual(try Data(contentsOf: prefix), Data([1, 2]))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([9]))

        let offsets = try Destination(manifest, in: root, capacity: manifest.total - 2).offsets
        XCTAssertEqual(offsets[saved.path], 2)
        let sender = Sender(manifest, contents: [Data([1, 2, 3, 4]), Data([5, 6, 7])])
        let published = try receive(sender)
        XCTAssertEqual(sender.offsets, [2, 0])
        XCTAssertEqual(try Data(contentsOf: published.appendingPathComponent("photo")), Data([1, 2, 3, 4]))
        XCTAssertEqual(try Data(contentsOf: published.appendingPathComponent("trip/day/photo")), Data([5, 6, 7]))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([9]))
    }

    func testPreflightRejectsLinkedFolderBeforeCheckingSpace() throws {
        let item = Entry(path: "album/trip/photo", size: 2, directory: false, modified: 1)
        let manifest = Manifest(entries: [folder("album"), folder("album/trip"), item])
        let trip = try Destination(manifest, in: root, capacity: manifest.total).payload.appendingPathComponent("trip")
        let other = root.appendingPathComponent("other")
        try files.createDirectory(at: other, withIntermediateDirectories: false)
        try files.removeItem(at: trip)
        try files.createSymbolicLink(at: trip, withDestinationURL: other)

        XCTAssertThrowsError(try Destination(manifest, in: root, capacity: 0)) {
            XCTAssertTrue($0.localizedDescription.contains("unsafe staging folder"))
        }
        XCTAssertTrue(try files.contentsOfDirectory(atPath: other.path).isEmpty)
    }

    func testCancellationStopsDeferredFolderCreation() throws {
        let manifest = Manifest(entries: [folder("album"), folder("album/one"), folder("album/two")])
        let stage = root.appendingPathComponent(".bolttransfer-\(try manifest.transferID()).partial")
        let payload = stage.appendingPathComponent("contents")
        let first = payload.appendingPathComponent("one")
        XCTAssertThrowsError(try Destination(manifest, in: root, capacity: 0) {
            if self.files.fileExists(atPath: first.path) { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: payload.path), ["one"])
    }

    func testCheckpointSavedBetweenInitialSpaceCheckAndScanIsResumed() throws {
        let item = Entry(path: "photo", size: 2, directory: false, modified: 1)
        let manifest = Manifest(entries: [item])
        var saved = false
        let retry = try Destination(manifest, in: root, capacity: manifest.total) {
            guard !saved else { return }
            let interrupted = try Destination(manifest, in: self.root, capacity: manifest.total)
            defer { withExtendedLifetime(interrupted) {} }
            let writer = try interrupted.partial(item)
            try writer.write(contentsOf: Data([1]))
            try writer.close()
            saved = true
        }
        XCTAssertEqual(retry.offsets[item.path], 1)
        let writer = try retry.partial(item)
        XCTAssertEqual(try writer.offset(), 1)
        try writer.close()
        XCTAssertEqual(try Data(contentsOf: retry.payload), Data([1]))
    }
}
