import Darwin
import XCTest
@testable import BoltTransfer

final class ResumeAllocationTests: XCTestCase {
    private let mib: Int64 = 1 << 20
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    private func allocated(_ url: URL) throws -> Int64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info.st_blocks * Int64(S_BLKSIZE)
    }

    func testRepeatedInterruptionsReuseReservation() throws {
        let item = Entry(path: "movie", size: 32 * mib, directory: false, modified: 1)
        let manifest = Manifest(entries: [item])
        var prefix = Data()
        var firstAllocation: Int64 = 0
        for attempt in 0..<4 {
            let destination = try Destination(manifest, in: root, capacity: item.size)
            XCTAssertEqual(destination.offsets[item.path, default: 0], Int64(prefix.count))
            let file = try destination.partial(item)
            XCTAssertEqual(try file.offset(), UInt64(prefix.count))
            let chunk = Data(repeating: UInt8(attempt + 1), count: Int(mib))
            try file.write(contentsOf: chunk)
            try file.close()
            prefix.append(chunk)
            XCTAssertEqual(try Data(contentsOf: destination.payload), prefix)
            let bytes = try allocated(destination.payload)
            if attempt == 0 { firstAllocation = bytes }
            XCTAssertLessThanOrEqual(bytes, max(firstAllocation, item.size))
        }
    }

    func testTightCapacityCountsOnlyMissingBlocksEvenAtZeroEOF() throws {
        let item = Entry(path: "movie", size: 8 * mib, directory: false, modified: 1)
        let manifest = Manifest(entries: [item])
        let initial = try Destination(manifest, in: root, capacity: item.size)
        try Data().write(to: initial.payload)
        let file = try FileHandle(forWritingTo: initial.payload)
        var request = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE,
                               fst_offset: 0, fst_length: 3 * mib, fst_bytesalloc: 0)
        let result = fcntl(file.fileDescriptor, F_PREALLOCATE, &request)
        try file.close()
        let reserved = try allocated(initial.payload)
        try XCTSkipUnless(result == 0 && reserved > 0 && reserved < item.size,
                          "Temporary volume did not retain a partial reservation.")

        let needed = item.size - reserved
        XCTAssertThrowsError(try Destination(manifest, in: root, capacity: needed - 1)) {
            XCTAssertTrue($0.localizedDescription.contains("Insufficient free space"))
        }
        XCTAssertEqual(try allocated(initial.payload), reserved)
        let resumed = try Destination(manifest, in: root, capacity: needed)
        XCTAssertEqual(resumed.offsets[item.path], 0)
        let writer = try resumed.partial(item)
        XCTAssertEqual(try writer.seekToEnd(), 0)
        try writer.write(contentsOf: Data([42]))
        try writer.close()
        XCTAssertEqual(try allocated(initial.payload), item.size)
        let retry = try Destination(manifest, in: root, capacity: 0)
        XCTAssertEqual(retry.offsets[item.path], 1)
        let reopened = try retry.partial(item)
        XCTAssertEqual(try reopened.offset(), 1)
        try reopened.close()
        XCTAssertEqual(try allocated(initial.payload), item.size)
        XCTAssertEqual(try Data(contentsOf: initial.payload), Data([42]))
    }

    func testSparseCheckpointRequiresOnlyUnwrittenSuffix() throws {
        let item = Entry(path: "sparse", size: 8 * mib, directory: false, modified: 1)
        let manifest = Manifest(entries: [item])
        let initial = try Destination(manifest, in: root, capacity: item.size)
        try Data().write(to: initial.payload)
        let file = try FileHandle(forWritingTo: initial.payload)
        try file.truncate(atOffset: UInt64(6 * mib))
        try file.close()
        let bytes = try allocated(initial.payload)
        try XCTSkipUnless(bytes < 6 * mib, "Temporary volume did not create a sparse file.")

        XCTAssertThrowsError(try Destination(manifest, in: root, capacity: 2 * mib - 1))
        for _ in 0..<2 {
            let destination = try Destination(manifest, in: root, capacity: 2 * mib)
            XCTAssertEqual(destination.offsets[item.path], 6 * mib)
            let writer = try destination.partial(item)
            XCTAssertEqual(try writer.offset(), UInt64(6 * mib))
            try writer.close()
            XCTAssertEqual(try allocated(initial.payload), bytes)
        }
    }

    func testExtraBlocksCannotCoverAnotherFile() throws {
        let first = Entry(path: "first", size: 1, directory: false, modified: 1)
        let second = Entry(path: "second", size: mib, directory: false, modified: 1)
        let manifest = Manifest(entries: [first, second])
        let destination = try Destination(manifest, in: root, capacity: manifest.total)
        try Data([1]).write(to: destination.payload.appendingPathComponent(first.path))
        XCTAssertThrowsError(try Destination(manifest, in: root, capacity: second.size - 1))
        XCTAssertNoThrow(try Destination(manifest, in: root, capacity: second.size))
    }
}
