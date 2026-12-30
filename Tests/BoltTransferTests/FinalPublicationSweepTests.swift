import CryptoKit
import XCTest
@testable import BoltTransfer

final class FinalPublicationSweepTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let bytes = Data([1, 2, 3])
    private let changed = Data([3, 2, 1])

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func digest(_ handle: FileHandle, _ item: Entry) throws -> Data {
        Data(SHA256.hash(data: try XCTUnwrap(handle.readToEnd())))
    }

    private func batch(in folder: URL, check: @escaping () throws -> Void) throws -> Destination {
        let album = Entry(path: "album", size: 0, directory: true, modified: 1)
        let files = (0..<40).map {
            Entry(path: "file\($0)", size: Int64(bytes.count), directory: false, modified: 1)
        }
        let destination = try Destination(Manifest(entries: files + [album]), in: folder, check: check)
        for item in files {
            let file = try destination.partial(item)
            let offset = destination.offsets[item.path, default: 0]
            try file.write(contentsOf: bytes.dropFirst(Int(offset)))
            try destination.verify(file, item: item, expected: Data(SHA256.hash(data: bytes)), digest: digest)
            try file.close()
        }
        return destination
    }

    // Measure the last cancellation point with the same batch, without depending
    // on directory order, filesystem write counters or elapsed time.
    private func publicationChecks() throws -> Int {
        let folder = root.appendingPathComponent("control")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        var checks = 0
        let destination = try batch(in: folder) { checks += 1 }
        checks = 0
        let output = try destination.publish(rehash: digest)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("file0")), bytes)
        return checks
    }

    private func rejectMutation(checksBeforeEnd: Int, change: @escaping (URL) throws -> Void) throws -> URL {
        let trigger = try publicationChecks() - checksBeforeEnd
        var payload: URL?
        var checks = 0
        var mutated = false
        let destination = try batch(in: root) {
            guard let payload else { return }
            checks += 1
            if checks == trigger {
                try change(payload)
                mutated = true
            }
        }
        payload = destination.payload
        XCTAssertThrowsError(try destination.publish(rehash: digest)) { XCTAssertTrue($0 is BoltError) }
        XCTAssertTrue(mutated)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("BoltTransfer Files").path))
        XCTAssertEqual(try Data(contentsOf: destination.payload.appendingPathComponent("file39")), bytes)
        return destination.payload
    }

    func testChildAddedToEnumeratedFolderWhileCheckingLaterFiles() throws {
        // The folder is last in the manifest. It must still be checked when
        // other files are being revisited near the end of the reverse pass.
        let payload = try rejectMutation(checksBeforeEnd: 1) { url in
            try self.changed.write(to: url.appendingPathComponent("album/.extra"))
        }
        XCTAssertEqual(try Data(contentsOf: payload.appendingPathComponent("album/.extra")), changed)
    }

    func testFirstFileEditedInPlaceWhileCheckingLaterFiles() throws {
        // Mutate during the forward file checks, before the five batches of metadata lookups.
        let payload = try rejectMutation(checksBeforeEnd: 6) { url in
            let file = try FileHandle(forWritingTo: url.appendingPathComponent("file0"))
            try file.write(contentsOf: self.changed)
            try file.close()
        }
        XCTAssertEqual(try Data(contentsOf: payload.appendingPathComponent("file0")), changed)
    }

    func testReplacementAtLastCancellationCheck() throws {
        let payload = try rejectMutation(checksBeforeEnd: 0) { url in
            try self.changed.write(to: url.appendingPathComponent("file0"), options: .atomic)
        }
        XCTAssertEqual(try Data(contentsOf: payload.appendingPathComponent("file0")), changed)
    }

    func testExtraChildInBatchRootAtLastCancellationCheck() throws {
        let payload = try rejectMutation(checksBeforeEnd: 0) { url in
            try self.changed.write(to: url.appendingPathComponent(".extra"))
        }
        XCTAssertEqual(try Data(contentsOf: payload.appendingPathComponent(".extra")), changed)
    }

    func testCancelAfterStageCheckBeforeRename() throws {
        let destination = try batch(in: root) {}
        XCTAssertThrowsError(try destination.publish(beforeRename: {
            throw CancellationError()
        }, rehash: digest)) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.payload.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("BoltTransfer Files").path))
    }

    func testCancelAtLastCheckAfterExclusiveCollisionThenResume() throws {
        let original = root.appendingPathComponent("BoltTransfer Files")
        let next = root.appendingPathComponent("BoltTransfer Files 2")
        let perAttempt = try publicationChecks()
        do {
            var publishing = false
            var checks = 0
            let destination = try batch(in: root) {
                guard publishing else { return }
                checks += 1
                if checks == perAttempt { try self.changed.write(to: original, options: .withoutOverwriting) }
                if checks == 2 * perAttempt { throw CancellationError() }
            }
            publishing = true
            XCTAssertThrowsError(try destination.publish(rehash: digest)) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: next.path))
        }
        let retry = try batch(in: root, check: {})
        XCTAssertEqual(retry.offsets.values.reduce(0, +), retry.manifest.total)
        let published = try retry.publish(rehash: digest)
        XCTAssertEqual(published.lastPathComponent, next.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: original), changed)
        XCTAssertEqual(try Data(contentsOf: published.appendingPathComponent("file0")), bytes)
    }
}
