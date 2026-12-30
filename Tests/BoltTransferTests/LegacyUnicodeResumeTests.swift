import CryptoKit
import XCTest
@testable import BoltTransfer

final class LegacyUnicodeResumeTests: XCTestCase {
    private let files = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let album = Entry(path: "album", size: 0, directory: true, modified: 1)
    private let photo = Entry(path: "album/\u{301}photo", size: 3, directory: false, modified: 1)

    override func setUpWithError() throws {
        try files.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try files.removeItem(at: root)
    }

    private func digest(_ file: FileHandle, _ item: Entry) throws -> Data {
        Data(SHA256.hash(data: try file.readToEnd() ?? Data()))
    }

    func testInterruptedLegacyBatchSurvivesRepeatedSingleRootResumeAndPublication() throws {
        let manifest = Manifest(entries: [album, photo])
        let id = "ee1770f0b12523df93d962a6f479209c74e5b6371f03fe45e423379c0bc766c4"
        XCTAssertEqual(try manifest.transferID(), id)
        let legacy = root.appendingPathComponent(".bolttransfer-\(id).partial")
        let oldPhoto = legacy.appendingPathComponent("contents/album/\u{301}photo")
        try files.createDirectory(at: oldPhoto.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([9, 8]).write(to: oldPhoto)
        let unrelated = legacy.appendingPathComponent("keep")
        try Data([7]).write(to: unrelated)
        let original = try files.subpathsOfDirectory(atPath: legacy.path).sorted()

        let bytes = Data([1, 2, 3])
        for (offset, byte) in bytes.prefix(2).enumerated() {
            let attempt = try Destination(manifest, in: root)
            XCTAssertEqual(attempt.offsets[photo.path, default: 0], Int64(offset))
            let writer = try attempt.partial(photo)
            try writer.write(contentsOf: Data([byte]))
            try writer.close()
            XCTAssertEqual(attempt.stage.lastPathComponent, ".bolttransfer-\(id)-unicode.partial")
        }
        let retry = try Destination(manifest, in: root)
        XCTAssertEqual(retry.offsets[photo.path], 2)
        let writer = try retry.partial(photo)
        try writer.write(contentsOf: bytes.dropFirst(2))
        try retry.verify(writer, item: photo, expected: Data(SHA256.hash(data: bytes)), digest: digest)
        let saved = try retry.publish(rehash: digest)

        XCTAssertEqual(saved.lastPathComponent, "album")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: saved.path), ["\u{301}photo"])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(photo.path)), bytes)
        XCTAssertFalse(files.fileExists(atPath: retry.stage.path))
        XCTAssertEqual(try files.subpathsOfDirectory(atPath: legacy.path).sorted(), original)
        XCTAssertEqual(try Data(contentsOf: oldPhoto), Data([9, 8]))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([7]))
    }

    func testFreshCheckpointStillResumesIfACollidingLegacyPartialAppears() throws {
        let manifest = Manifest(entries: [album, photo])
        let payload = try Destination(manifest, in: root).payload
        let checkpoint = payload.appendingPathComponent("\u{301}photo")
        try Data([1]).write(to: checkpoint)

        // An earlier retry may have written the corrected relative path in the old stage.
        let legacy = root.appendingPathComponent(".bolttransfer-\(try manifest.transferID()).partial/contents")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        let collision = legacy.appendingPathComponent("\u{301}photo")
        try Data([8, 9]).write(to: collision, options: .withoutOverwriting)

        let retry = try Destination(manifest, in: root)
        XCTAssertEqual(retry.offsets[photo.path], 1)
        let writer = try retry.partial(photo)
        try writer.write(contentsOf: Data([2]))
        try writer.close()
        XCTAssertEqual(retry.payload, payload)
        XCTAssertEqual(try Data(contentsOf: checkpoint), Data([1, 2]))
        XCTAssertEqual(try Data(contentsOf: collision), Data([8, 9]))
    }

    func testOrdinarySingleRootAndMultiRootCheckpointsKeepTheirLayout() throws {
        let plain = Entry(path: "album/photo", size: 3, directory: false, modified: 1)
        let trip = Entry(path: "album/trip", size: 0, directory: true, modified: 1)
        let nested = Entry(path: "album/trip/\u{301}photo", size: 3, directory: false, modified: 1)
        let other = Entry(path: "other", size: 0, directory: true, modified: 1)
        for (entries, relative) in [
            ([album, plain], "photo"),
            ([album, trip, nested], "trip/\u{301}photo"),
            ([album, photo, other], photo.path)
        ] {
            let manifest = Manifest(entries: entries)
            let stage = root.appendingPathComponent(".bolttransfer-\(try manifest.transferID()).partial")
            let checkpoint = stage.appendingPathComponent("contents/" + relative)
            try files.createDirectory(at: checkpoint.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: checkpoint)
            let retry = try Destination(manifest, in: root)
            XCTAssertEqual(retry.stage.lastPathComponent, stage.lastPathComponent)
            XCTAssertEqual(retry.offsets, [try XCTUnwrap(manifest.files.first).path: 1])
        }
    }
}
