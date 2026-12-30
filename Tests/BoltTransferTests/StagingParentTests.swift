import CryptoKit
import XCTest
@testable import BoltTransfer

final class StagingParentTests: XCTestCase {
    private let files = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var inbox: URL { root.appendingPathComponent("inbox") }
    private var outside: URL { root.appendingPathComponent("outside") }
    private let item = Entry(path: "album/trip/day/photo", size: 2, directory: false, modified: 1)
    private var entries: [Entry] { [folder("album"), folder("album/trip"), folder("album/trip/day"), item] }

    override func setUpWithError() throws {
        try files.createDirectory(at: inbox, withIntermediateDirectories: true)
        try files.createDirectory(at: outside, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try files.removeItem(at: root)
    }

    private func folder(_ path: String) -> Entry {
        Entry(path: path, size: 0, directory: true, modified: 1)
    }

    private func digest(_ file: FileHandle, _ item: Entry) throws -> Data {
        Data(SHA256.hash(data: try file.readToEnd() ?? Data()))
    }

    private func redirect(_ directory: URL) throws {
        try files.moveItem(at: directory, to: root.appendingPathComponent("original"))
        try files.createSymbolicLink(at: directory, withDestinationURL: outside)
    }

    func testMovedAncestorCannotRedirectNextFileEvenWhenParentIdentityMatches() throws {
        let first = Entry(path: "album/trip/day/first", size: 1, directory: false, modified: 1)
        let manifest = Manifest(entries: entries.dropLast() + [first, item])
        let destination = try Destination(manifest, in: inbox)
        let writer = try destination.partial(first)
        let bytes = Data([7])
        try writer.write(contentsOf: bytes)
        try destination.verify(writer, item: first, expected: Data(SHA256.hash(data: bytes)), digest: digest)
        try writer.close()

        let trip = destination.payload.appendingPathComponent("trip")
        let moved = outside.appendingPathComponent("trip")
        try files.moveItem(at: trip, to: moved)
        try files.createSymbolicLink(at: trip, withDestinationURL: moved)

        XCTAssertThrowsError(try destination.partial(item))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: moved.appendingPathComponent("day").path), ["first"])
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("day/first")), bytes)
    }

    func testResumeDoesNotCreateMissingDirectoriesThroughLink() throws {
        let manifest = Manifest(entries: entries)
        let payload = try Destination(manifest, in: inbox).payload
        try redirect(payload.appendingPathComponent("trip"))

        XCTAssertThrowsError(try Destination(manifest, in: inbox))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: outside.path), [])
    }

    func testReplacedBatchPayloadCannotAppendToMatchingCheckpointOutsideStage() throws {
        let manifest = Manifest(entries: entries + [folder("empty")])
        let payload = try Destination(manifest, in: inbox).payload
        try Data([1]).write(to: payload.appendingPathComponent(item.path))
        let destination = try Destination(manifest, in: inbox)
        XCTAssertEqual(destination.offsets[item.path], 1)
        let other = outside.appendingPathComponent(item.path)
        try files.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([9]).write(to: other)
        try redirect(payload)

        if let writer = try? destination.partial(item) {
            XCTFail("Opened a writer through the replaced payload")
            try writer.write(contentsOf: Data([2]))
            try writer.close()
        }
        XCTAssertEqual(try Data(contentsOf: other), Data([9]))
    }

    func testReplacedRealParentIsRejectedBeforeCreation() throws {
        let destination = try Destination(Manifest(entries: entries), in: inbox)
        let parent = destination.payload.appendingPathComponent("trip/day")
        try files.moveItem(at: parent, to: outside.appendingPathComponent("original"))
        try files.createDirectory(at: parent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

        XCTAssertThrowsError(try destination.partial(item))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: parent.path), [])
    }

    func testRedirectDuringVerificationCannotTruncateMovedFile() throws {
        let destination = try Destination(Manifest(entries: entries), in: inbox)
        let writer = try destination.partial(item)
        let bytes = Data([1, 2])
        try writer.write(contentsOf: bytes)
        let parent = destination.payload.appendingPathComponent("trip/day")
        let moved = outside.appendingPathComponent("day")
        XCTAssertThrowsError(try destination.verify(writer, item: item, expected: Data()) { file, entry in
            let result = try self.digest(file, entry)
            try self.files.moveItem(at: parent, to: moved)
            try self.files.createSymbolicLink(at: parent, withDestinationURL: moved)
            return result
        })
        try writer.close()
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("photo")), bytes)
    }

    func testMovedStageCannotPublishThroughReplacedInbox() throws {
        let destination = try Destination(Manifest(entries: [folder("album")]), in: inbox)
        try files.moveItem(at: destination.stage, to: outside.appendingPathComponent(destination.stage.lastPathComponent))
        try redirect(inbox)

        XCTAssertThrowsError(try destination.publish(rehash: digest))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: outside.path), [destination.stage.lastPathComponent])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: root.appendingPathComponent("original").path), [])
    }

    func testReplacedInboxLinkToOriginalCannotRedirectPublication() throws {
        let destination = try Destination(Manifest(entries: [folder("album")]), in: inbox)
        let moved = outside.appendingPathComponent("moved")
        try files.moveItem(at: inbox, to: moved)
        try files.createSymbolicLink(at: inbox, withDestinationURL: moved)

        XCTAssertThrowsError(try destination.publish(rehash: digest))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: moved.path), [destination.stage.lastPathComponent])
    }

    func testSelectedFolderAliasStillSupportsNestedPublication() throws {
        let alias = root.appendingPathComponent("alias")
        try files.createSymbolicLink(at: alias, withDestinationURL: inbox)
        let destination = try Destination(Manifest(entries: entries), in: alias)
        try files.removeItem(at: alias)
        try files.createSymbolicLink(at: alias, withDestinationURL: outside)
        let writer = try destination.partial(item)
        let bytes = Data([1, 2])
        try writer.write(contentsOf: bytes)
        try destination.verify(writer, item: item, expected: Data(SHA256.hash(data: bytes)), digest: digest)

        let published = try destination.publish(rehash: digest)
        XCTAssertEqual(published.lastPathComponent, "album")
        XCTAssertEqual(try Data(contentsOf: inbox.appendingPathComponent(item.path)), bytes)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: outside.path), [])
    }
}
