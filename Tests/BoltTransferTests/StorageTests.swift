import XCTest
@testable import BoltTransfer

final class StorageTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    func entry(_ path: String, size: Int64 = 1, folder: Bool = false) -> Entry {
        Entry(path: path, size: folder ? 0 : size, directory: folder, modified: 1)
    }

    func testUnsafeManifest() {
        for bad in ["..", ".", "/private", "a//b", "a:b", "a\\b", "a\0b", "a\u{202E}b", "absent/file", ""] {
            XCTAssertThrowsError(try Manifest(entries: [entry(bad)]).validate(), bad)
        }
        XCTAssertThrowsError(try Manifest(entries: [entry("A"), entry("a")]).validate())
        XCTAssertThrowsError(try Manifest(entries: [entry("size", size: -1)]).validate())
        XCTAssertThrowsError(try Manifest(entries: [entry("one", size: .max), entry("two")]).validate())
        XCTAssertThrowsError(try Manifest(entries: [entry("file"), entry("file/nested")]).validate())
    }

    func testNoSpaceAnd64GBOffsets() throws {
        let item = entry("movie.mov", size: 64_000_000_000)
        let manifest = Manifest(entries: [item])
        XCTAssertThrowsError(try Destination(manifest, in: root, capacity: 63_999_999_999))
        let payload = try Destination(manifest, in: root, capacity: item.size).payload
        XCTAssertFalse(FileManager.default.fileExists(atPath: payload.path))
        try Data([42]).write(to: payload)
        let resumed = try Destination(manifest, in: root, capacity: item.size - 1)
        XCTAssertEqual(resumed.offsets[item.path], 1)
    }

    func testLinkRejection() throws {
        let manifest = Manifest(entries: [entry("sample")])
        let other = root.appendingPathComponent("private")
        try Data([7]).write(to: other)
        do {
            let destination = try Destination(manifest, in: root)
            try FileManager.default.createSymbolicLink(at: destination.payload, withDestinationURL: other)
            XCTAssertThrowsError(try Selection.scan([destination.payload]))
            XCTAssertThrowsError(try destination.partial(entry("sample")))
        }
        XCTAssertThrowsError(try Destination(manifest, in: root)) {
            XCTAssertTrue($0.localizedDescription.contains("unsafe partial file"))
        }
        XCTAssertEqual(try Data(contentsOf: other), Data([7]))
    }

    func testStaleStageContents() throws {
        let destination = try Destination(Manifest(entries: [entry("folder", folder: true)]), in: root)
        try Data().write(to: destination.payload.appendingPathComponent("extra"))
        XCTAssertThrowsError(try destination.publish { _, _ in
            XCTFail("Expected no files")
            return Data()
        })
    }

    func testChangedSource() throws {
        let url = root.appendingPathComponent("sample")
        try Data([1]).write(to: url)
        let selection = try Selection.scan([url])
        try Data([1, 2]).write(to: url)
        XCTAssertThrowsError(try selection.source(selection.manifest.entries[0]))
    }
}
