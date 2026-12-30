import CryptoKit
import Darwin
import XCTest
@testable import BoltTransfer

final class ResumeCheckpointIdentityTests: XCTestCase {
    private let files = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let item = Entry(path: "sample", size: 4, directory: false, modified: 1)
    private var manifest: Manifest { Manifest(entries: [item]) }
    private let prefix = Data([1, 2])
    private let suffix = Data([3, 4])

    override func setUpWithError() throws {
        try files.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try files.removeItem(at: root)
    }

    private func resume(_ bytes: Data) throws -> Destination {
        let payload = try Destination(manifest, in: root).payload
        try bytes.write(to: payload)
        let destination = try Destination(manifest, in: root)
        XCTAssertEqual(destination.offsets[item.path], Int64(bytes.count))
        return destination
    }

    func testSameLengthReplacementPreservesBothFiles() throws {
        let destination = try resume(prefix)
        let original = root.appendingPathComponent("original")
        try files.moveItem(at: destination.payload, to: original)
        let replacement = Data([9, 8])
        try replacement.write(to: destination.payload)

        // If the replacement is accepted, the suffix and failed digest would reset it.
        XCTAssertThrowsError(try finish(destination)) {
            XCTAssertTrue($0.localizedDescription.contains("partial file changed"))
        }
        XCTAssertEqual(try Data(contentsOf: original), prefix)
        XCTAssertEqual(try Data(contentsOf: destination.payload), replacement)
    }

    func testInPlaceEditWithRestoredModificationTimeIsRejected() throws {
        let destination = try resume(prefix)
        let file = try FileHandle(forWritingTo: destination.payload)
        var info = stat()
        XCTAssertEqual(fstat(file.fileDescriptor, &info), 0)
        let edited = Data([9, 8])
        try file.write(contentsOf: edited)
        XCTAssertEqual(futimens(file.fileDescriptor, [info.st_atimespec, info.st_mtimespec]), 0)
        try file.close()

        XCTAssertThrowsError(try destination.partial(item))
        XCTAssertEqual(try Data(contentsOf: destination.payload), edited)
    }

    func testDisappearedCheckpointIsNeverRecreated() throws {
        for bytes in [prefix, Data()] {
            let destination = try resume(bytes)
            try files.removeItem(at: destination.payload)
            XCTAssertThrowsError(try destination.partial(item)) {
                XCTAssertTrue($0.localizedDescription.contains("partial file changed"))
            }
            XCTAssertFalse(files.fileExists(atPath: destination.payload.path))
        }
    }

    func testNewlyAppearedFileIsNeverAdoptedEvenWhenEmpty() throws {
        for bytes in [Data(), prefix] {
            let destination = try Destination(manifest, in: root)
            XCTAssertNil(destination.offsets[item.path])
            try bytes.write(to: destination.payload)
            XCTAssertThrowsError(try destination.partial(item)) {
                XCTAssertTrue($0.localizedDescription.contains("partial file changed"))
            }
            XCTAssertEqual(try Data(contentsOf: destination.payload), bytes)
            try files.removeItem(at: destination.payload)
        }
    }

    private func finish(_ destination: Destination) throws {
        let file = try destination.partial(item)
        defer { try? file.close() }
        XCTAssertEqual(try file.offset(), UInt64(prefix.count))
        try file.write(contentsOf: suffix)
        let expected = Data(SHA256.hash(data: prefix + suffix))
        try destination.verify(file, item: item, expected: expected) { handle, _ in
            Data(SHA256.hash(data: try XCTUnwrap(handle.readToEnd())))
        }
    }

    func testUnchangedCheckpointResumesAndVerifies() throws {
        let destination = try resume(prefix)
        try finish(destination)
        XCTAssertEqual(try Data(contentsOf: destination.payload), prefix + suffix)
    }

    func testAlreadyCorruptCheckpointStillResetsAfterDigestMismatch() throws {
        let destination = try resume(Data([9, 8]))
        XCTAssertThrowsError(try finish(destination)) {
            XCTAssertTrue($0.localizedDescription.contains("SHA-256 verification failed"))
        }
        XCTAssertEqual(try Data(contentsOf: destination.payload), Data())
    }
}
