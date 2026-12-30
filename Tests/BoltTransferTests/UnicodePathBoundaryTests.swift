import CryptoKit
import XCTest
@testable import BoltTransfer

final class UnicodePathBoundaryTests: XCTestCase {
    private func entry(_ path: String, directory: Bool = false) -> Entry {
        Entry(path: path, size: directory ? 0 : 1, directory: directory, modified: 1)
    }

    private func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    func testNestedMarksPreserveRootsAndVersionOneID() throws {
        let album = entry("album", directory: true)
        let trip = entry("album/\u{301}trip", directory: true)
        let photo = entry("album/\u{301}trip/\u{301}photo")
        let manifest = Manifest(entries: [album, trip, photo])
        try manifest.validate()
        XCTAssertEqual(manifest.roots, [album])
        XCTAssertEqual(manifest.title, "album")
        XCTAssertEqual(try manifest.transferID(), "913220a300a69c847bc925143f868a707dcd4a5a987aa586edc23fc12a6a8db7")

        let other = entry("\u{301}other")
        let batch = Manifest(entries: manifest.entries + [other])
        try batch.validate()
        XCTAssertEqual(batch.roots, [album, other])
        XCTAssertEqual(batch.title, "2 items")
    }

    func testCombiningMarkLeafRequiresAnEarlierDirectory() {
        let parent = entry("album", directory: true)
        let child = entry("album/\u{301}photo")
        for entries in [[child], [child, parent], [entry("album"), child],
                        [parent, entry("album/\u{301}trip/\u{301}photo")]] {
            XCTAssertThrowsError(try Manifest(entries: entries).validate()) {
                XCTAssertEqual(($0 as? BoltError)?.message, "A file has no matching parent folder.")
            }
        }
    }

    func testDepthCountsEverySlashBeforeAMark() throws {
        // Even with 65 components, the entire path fits in the byte limit for one name.
        let folders = (1...65).map { depth in
            entry(Array(repeating: "\u{301}", count: depth).joined(separator: "/"), directory: true)
        }
        try Manifest(entries: Array(folders.prefix(64))).validate()
        XCTAssertThrowsError(try Manifest(entries: folders).validate())
    }

    func testEmptyAndDotComponentsStayInvalidAndNameLimitsApplyPerComponent() throws {
        let album = entry("album", directory: true)
        for path in ["/\u{301}a", "album//\u{301}a", "album/\u{301}a/", "album/./\u{301}a", "album/../\u{301}a"] {
            XCTAssertThrowsError(try Manifest(entries: [album, entry(path)]).validate(), path)
        }
        let path = "album/\u{301}" + String(repeating: "a", count: 253)
        try Manifest(entries: [album, entry(path)]).validate()
        XCTAssertThrowsError(try Manifest(entries: [album, entry(path + "a")]).validate())
    }

    func testMarkCannotHideForbiddenNameSeparatorsFromEitherPeer() throws {
        XCTAssertTrue(Manifest.safeName("\u{301}leaf"))
        XCTAssertFalse(Manifest.safeName("album/\u{301}leaf"))
        let root = try temporaryFolder()
        let album = root.appendingPathComponent("album")
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: false)
        for name in ["a:\u{301}b", "a\\\u{301}b"] {
            XCTAssertFalse(Manifest.safeName(name))
            let file = album.appendingPathComponent(name)
            try Data([1]).write(to: file)
            XCTAssertThrowsError(try Selection.scan([file]))
            XCTAssertThrowsError(try Selection.scan([album]))
            let manifest = Manifest(entries: [entry("album", directory: true), entry("album/" + name)])
            XCTAssertThrowsError(try manifest.validate())
            try FileManager.default.removeItem(at: file)
        }
    }

    func testScanAndPublishKeepNestedCombiningMarkNames() throws {
        let root = try temporaryFolder()
        let album = root.appendingPathComponent("album")
        let trip = album.appendingPathComponent("\u{301}trip")
        let inbox = root.appendingPathComponent("inbox")
        try FileManager.default.createDirectory(at: trip, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: false)
        let bytes = Data([1, 2, 3])
        try bytes.write(to: trip.appendingPathComponent("\u{301}photo"))

        let selection = try Selection.scan([album])
        let manifest = try JSONDecoder().decode(Manifest.self, from: JSONEncoder().encode(selection.manifest))
        XCTAssertEqual(manifest.entries.map(\.path), ["album", "album/\u{301}trip", "album/\u{301}trip/\u{301}photo"])
        let destination = try Destination(manifest, in: inbox)
        XCTAssertTrue(destination.single)
        let item = try XCTUnwrap(manifest.files.first)
        let reader = try selection.source(item)
        defer { try? reader.close() }
        let writer = try destination.partial(item)
        try writer.write(contentsOf: XCTUnwrap(reader.readToEnd()))
        func digest(_ file: FileHandle, _ item: Entry) throws -> Data {
            Data(SHA256.hash(data: try file.readToEnd() ?? Data()))
        }
        try destination.verify(writer, item: item, expected: Data(SHA256.hash(data: bytes)), digest: digest)
        let published = try destination.publish(rehash: digest)
        XCTAssertEqual(published.lastPathComponent, "album")
        XCTAssertEqual(try Data(contentsOf: inbox.appendingPathComponent(item.path)), bytes)
    }
}
