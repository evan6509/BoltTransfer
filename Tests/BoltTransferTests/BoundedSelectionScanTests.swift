import XCTest
@testable import BoltTransfer

final class BoundedSelectionScanTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    private func assertLimit(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual((error as? BoltError)?.message, "The selection is too large or deeply nested.",
                       file: file, line: line)
    }

    func testStopsAtFirstChildBeyond64Components() throws {
        var leaf = root!
        for _ in 1..<64 { leaf.appendPathComponent("d") }
        try FileManager.default.createDirectory(at: leaf, withIntermediateDirectories: true)
        var checksAtLimit = 0
        let selection = try Selection.scan([root]) { checksAtLimit += 1 }
        XCTAssertEqual(selection.manifest.entries.count, 64)

        for _ in 64..<71 { leaf.appendPathComponent("d") }
        try FileManager.default.createDirectory(at: leaf, withIntermediateDirectories: true)
        var checks = 0
        XCTAssertThrowsError(try Selection.scan([root]) { checks += 1 }) { self.assertLimit($0) }
        XCTAssertLessThanOrEqual(checks, checksAtLimit + 1)
    }

    func testOversizedRootListFailsBeforeVisitingMissingFiles() {
        let roots = Array(repeating: root.appendingPathComponent("missing"), count: 50_001)
        XCTAssertThrowsError(try Selection.scan(roots)) { self.assertLimit($0) }
    }

    func testSiblingDirectoriesCanEachReachTheDepthLimit() throws {
        for name in ["a", "b"] {
            var leaf = root.appendingPathComponent(name)
            for _ in 2..<64 { leaf.appendPathComponent("d") }
            try FileManager.default.createDirectory(at: leaf, withIntermediateDirectories: true)
        }
        XCTAssertEqual(try Selection.scan([root]).manifest.entries.count, 1 + 2 * 63)
    }

    func testWideDirectoryStopsDuringEnumerationAndHonorsCancellation() throws {
        var emptyChecks = 0
        _ = try Selection.scan([root]) { emptyChecks += 1 }
        // Visiting the first sorted child would fail with a link error instead.
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("a"), withDestinationURL: root)
        for index in 0..<32 { try Data().write(to: root.appendingPathComponent("z\(index)")) }

        var checks = 0
        XCTAssertThrowsError(try Selection.scan([root], maxEntries: 4) { checks += 1 }) { self.assertLimit($0) }
        XCTAssertLessThanOrEqual(checks, emptyChecks + 4)

        checks = 0
        XCTAssertThrowsError(try Selection.scan([root]) {
            checks += 1
            if checks == emptyChecks + 3 { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertThrowsError(try Selection.scan([root])) {
            XCTAssertTrue(($0 as? BoltError)?.message.contains("Links and special files") == true)
        }
    }

    func testSortedPackageAndHiddenFilesCountPendingSiblingsAndRoots() throws {
        let package = root.appendingPathComponent("Sample.app")
        let contents = package.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let other = root.appendingPathComponent("z")
        try Data().write(to: other)
        try Data().write(to: package.appendingPathComponent("z"))
        try Data([1]).write(to: contents.appendingPathComponent("B %20.txt"))
        try Data().write(to: contents.appendingPathComponent(".hidden"))

        let selection = try Selection.scan([other, package], maxEntries: 6)
        XCTAssertEqual(selection.manifest.entries.map(\.path), [
            "Sample.app", "Sample.app/Contents", "Sample.app/Contents/.hidden",
            "Sample.app/Contents/B %20.txt", "Sample.app/z", "z"
        ])
        XCTAssertEqual(try Selection.scan([package, other]).manifest, selection.manifest)
        let item = try XCTUnwrap(selection.manifest.files.first { $0.path == "Sample.app/Contents/B %20.txt" })
        let file = try selection.source(item)
        defer { try? file.close() }
        XCTAssertEqual(try file.readToEnd(), Data([1]))

        // Both z entries must already be reserved while enumerating Contents.
        try FileManager.default.createSymbolicLink(at: contents.appendingPathComponent(".a"), withDestinationURL: root)
        XCTAssertThrowsError(try Selection.scan([other, package], maxEntries: 6)) { self.assertLimit($0) }
    }

    func testUnreadableDirectoryFailsInsteadOfAppearingEmpty() throws {
        try XCTSkipIf(geteuid() == 0, "Root can read directories without permission.")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        XCTAssertThrowsError(try Selection.scan([root])) { XCTAssertEqual(($0 as? POSIXError)?.code, .EACCES) }
    }
}
