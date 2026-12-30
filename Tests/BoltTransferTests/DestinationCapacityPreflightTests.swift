import XCTest
import CryptoKit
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

    private func digest(_ file: FileHandle, _ item: Entry) throws -> Data {
        Data(SHA256.hash(data: try file.readToEnd() ?? Data()))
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

        let retry = try Destination(manifest, in: root, capacity: manifest.total)
        let writer = try retry.partial(item)
        try writer.write(contentsOf: Data([1, 2]))
        try retry.verify(writer, item: item, expected: Data(SHA256.hash(data: Data([1, 2]))), digest: digest)
        try writer.close()
        let published = try retry.publish(rehash: digest)
        XCTAssertEqual(try Data(contentsOf: published.appendingPathComponent(item.path)), Data([1, 2]))
        XCTAssertTrue(try files.contentsOfDirectory(atPath: published.appendingPathComponent("empty").path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([9]))
        XCTAssertFalse(files.fileExists(atPath: retry.stage.path))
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

        let retry = try Destination(manifest, in: root, capacity: manifest.total - 2)
        XCTAssertEqual(retry.offsets[saved.path], 2)
        let writer = try retry.partial(saved)
        try writer.write(contentsOf: Data([3, 4]))
        try retry.verify(writer, item: saved, expected: Data(SHA256.hash(data: Data([1, 2, 3, 4]))), digest: digest)
        try writer.close()
        let next = try retry.partial(pending)
        try next.write(contentsOf: Data([5, 6, 7]))
        try retry.verify(next, item: pending, expected: Data(SHA256.hash(data: Data([5, 6, 7]))), digest: digest)
        try next.close()
        let published = try retry.publish(rehash: digest)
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
}
