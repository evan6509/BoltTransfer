import CryptoKit
import Darwin
import XCTest
@testable import BoltTransfer

final class StageOwnershipTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let item = Entry(path: "one", size: 1, directory: false, modified: 1)
    private var manifest: Manifest { Manifest(entries: [item]) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func assertBusy(_ manifest: Manifest, line: UInt = #line) {
        XCTAssertThrowsError(try Destination(manifest, in: root), line: line) {
            XCTAssertTrue(($0 as? BoltError)?.message.contains("already receiving") == true, "\($0)", line: line)
        }
    }

    private func digest(_ file: FileHandle, _ item: Entry) throws -> Data {
        Data(SHA256.hash(data: try XCTUnwrap(file.read(upToCount: Int(item.size)))))
    }

    func testDisplacedOwnerCannotWriteOrPublishTheReplacementStage() throws {
        let previous = try Destination(manifest, in: root)
        let writer = try previous.partial(item)
        try writer.write(contentsOf: Data([1]))
        try FileManager.default.moveItem(at: previous.stage, to: root.appendingPathComponent("moved"))
        let next = try Destination(manifest, in: root)
        let nextWriter = try next.partial(item)
        XCTAssertThrowsError(try previous.publish(rehash: digest))
        XCTAssertThrowsError(try writer.write(contentsOf: Data([2])))
        XCTAssertThrowsError(try previous.partial(item))
        try nextWriter.close()
        XCTAssertEqual(try Data(contentsOf: next.payload), Data())
    }

    func testExclusiveFromEmptyPartialThroughVerificationAndPublication() throws {
        let owner = try Destination(manifest, in: root)
        assertBusy(manifest)
        let writer = try owner.partial(item)
        XCTAssertEqual(try writer.offset(), 0)
        assertBusy(manifest)
        let bytes = Data([1])
        try writer.write(contentsOf: bytes)
        try owner.verify(writer, item: item, expected: Data(SHA256.hash(data: bytes))) { file, entry in
            self.assertBusy(self.manifest)
            return try self.digest(file, entry)
        }
        try writer.close()
        assertBusy(manifest)
        let saved = try owner.publish(rehash: digest)
        XCTAssertFalse(FileManager.default.fileExists(atPath: owner.stage.path))
        let next = try Destination(manifest, in: root)
        let nextWriter = try next.partial(item)
        XCTAssertThrowsError(try owner.partial(item))
        try nextWriter.write(contentsOf: Data([2]))
        try nextWriter.close()
        XCTAssertEqual(try Data(contentsOf: next.payload), Data([2]))
        XCTAssertEqual(try Data(contentsOf: saved), bytes)
    }

    func testAbandonedWriterCannotModifyAResumedPublication() throws {
        let abandoned: FileHandle
        do {
            let interrupted = try Destination(manifest, in: root)
            abandoned = try interrupted.partial(item)
        }
        let retry = try Destination(manifest, in: root)
        let writer = try retry.partial(item)
        let bytes = Data([1])
        try writer.write(contentsOf: bytes)
        try retry.verify(writer, item: item, expected: Data(SHA256.hash(data: bytes)), digest: digest)
        let saved = try retry.publish(rehash: digest)
        XCTAssertThrowsError(try abandoned.write(contentsOf: Data([2])))
        XCTAssertThrowsError(try writer.write(contentsOf: Data([2])))
        XCTAssertEqual(try Data(contentsOf: saved), bytes)
    }

    func testDirectoryLockBlocksPreflightBeforeCreatingPayload() throws {
        let folder = Entry(path: "box", size: 0, directory: true, modified: 1)
        let offer = Manifest(entries: [folder])
        let stage = root.appendingPathComponent(".bolttransfer-\(try offer.transferID()).partial")
        XCTAssertEqual(mkdir(stage.path, 0o700), 0)
        let fd = Darwin.open(stage.path, O_RDONLY | O_DIRECTORY | O_EXLOCK | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return XCTFail("Could not lock the test directory") }
        defer { Darwin.close(fd) }
        assertBusy(offer)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stage.path), [])
    }

    func testIndependentManifestsAndFoldersCanReceiveConcurrently() throws {
        let otherFolder = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: false)
        let other = Entry(path: "two", size: 1, directory: false, modified: 1)
        let first = try Destination(manifest, in: root)
        let second = try Destination(Manifest(entries: [other]), in: root)
        let third = try Destination(manifest, in: otherFolder)
        try first.partial(item).close()
        try second.partial(other).close()
        try third.partial(item).close()
    }
}
