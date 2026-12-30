import Darwin
import XCTest
@testable import BoltTransfer

final class SelectionSourceIdentityTests: XCTestCase {
    private var root: URL!
    private var folder: URL { root.appendingPathComponent("Files") }
    private var file: URL { folder.appendingPathComponent("sample") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: file)
        try restoreTime(file)
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    private func restoreTime(_ url: URL) throws {
        let time = timespec(tv_sec: 1_700_000_000, tv_nsec: 500_000_000)
        guard utimensat(AT_FDCWD, url.path, [time, time], 0) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func testAtomicReplacementWithSameSizeAndTimeBeforeOpen() throws {
        let selection = try Selection.scan([file])
        let replacement = folder.appendingPathComponent("replacement")
        try Data([4, 5, 6]).write(to: replacement)
        try restoreTime(replacement)
        XCTAssertEqual(rename(replacement.path, file.path), 0)

        XCTAssertEqual(try Selection.scan([file]).manifest, selection.manifest)
        XCTAssertThrowsError(try selection.source(selection.manifest.entries[0]))
    }

    func testInPlaceWriteWithRestoredTimeDuringRead() throws {
        let selection = try Selection.scan([file])
        let item = selection.manifest.entries[0]
        let reader = try selection.source(item)
        defer { try? reader.close() }
        XCTAssertEqual(try reader.read(upToCount: 1), Data([1]))

        let writer = try FileHandle(forWritingTo: file)
        try writer.seek(toOffset: 1)
        try writer.write(contentsOf: Data([9]))
        try writer.close()
        try restoreTime(file)

        XCTAssertEqual(try reader.readToEnd(), Data([9, 3]))
        XCTAssertEqual(try Selection.scan([file]).manifest, selection.manifest)
        XCTAssertThrowsError(try selection.verifySource(reader, item))
    }

    func testPathAndOpenDescriptorMustBothMatchSelection() throws {
        let selection = try Selection.scan([file])
        let item = selection.manifest.entries[0]
        let reader = try selection.source(item)
        defer { try? reader.close() }

        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("Old"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([4, 5, 6]).write(to: file)
        try restoreTime(file)

        XCTAssertEqual(try reader.readToEnd(), Data([1, 2, 3]))
        let replacement = try Selection.scan([file])
        XCTAssertEqual(replacement.manifest, selection.manifest)
        // The old selection matches only the descriptor, the new one only the path.
        XCTAssertThrowsError(try selection.verifySource(reader, item))
        XCTAssertThrowsError(try replacement.verifySource(reader, item))
    }

    func testUnchangedSourceStillVerifiesAndResumes() throws {
        let selection = try Selection.scan([file])
        let item = selection.manifest.entries[0]
        let reader = try selection.source(item)
        defer { try? reader.close() }
        XCTAssertEqual(try reader.readToEnd(), Data([1, 2, 3]))
        try selection.verifySource(reader, item)

        // Version 1 resume ID for sample, 3 bytes, modified at 1700000000.5.
        let id = try selection.manifest.transferID()
        XCTAssertEqual(id, "4d35000772bbdf29d1f8df660d2a0d502460e9de12f7d023a9212accc7376af2")
        XCTAssertEqual(try Selection.scan([file]).manifest.transferID(), id)
    }
}
