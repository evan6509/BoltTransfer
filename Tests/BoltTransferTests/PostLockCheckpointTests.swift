import XCTest
@testable import BoltTransfer

final class PostLockCheckpointTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let item = Entry(path: "sample", size: 2, directory: false, modified: 1)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func resumeAfterInterveningWrite(_ manifest: Manifest) throws -> Destination {
        var checks = 0
        let destination = try Destination(manifest, in: root, capacity: manifest.total) { [root, item] in
            checks += 1
            // One check per entry during validation, then one before the space
            // preflight and one after the absent-stage lookup, just before locking.
            guard checks == manifest.entries.count + 2 else { return }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
            let interrupted = try Destination(manifest, in: root, capacity: manifest.total)
            try withExtendedLifetime(interrupted) {
                let writer = try interrupted.partial(item)
                try writer.write(contentsOf: Data([1]))
                try writer.close()
            }
        }
        XCTAssertEqual(destination.offsets, [item.path: 1])
        let writer = try destination.partial(item)
        XCTAssertEqual(try writer.offset(), 1)
        try writer.write(contentsOf: Data([2]))
        try writer.close()
        return destination
    }

    func testSingleFileResumesCheckpointCreatedBeforeLock() throws {
        let destination = try resumeAfterInterveningWrite(Manifest(entries: [item]))
        XCTAssertEqual(try Data(contentsOf: destination.payload), Data([1, 2]))
    }

    func testBatchResumesCheckpointButRejectsFileAppearingAfterScan() throws {
        let pending = Entry(path: "pending", size: 1, directory: false, modified: 1)
        let destination = try resumeAfterInterveningWrite(Manifest(entries: [item, pending]))
        XCTAssertEqual(try Data(contentsOf: destination.payload.appendingPathComponent(item.path)), Data([1, 2]))

        let unexpected = destination.payload.appendingPathComponent(pending.path)
        try Data([9]).write(to: unexpected, options: .withoutOverwriting)
        XCTAssertThrowsError(try destination.partial(pending)) {
            XCTAssertTrue($0.localizedDescription.contains("partial file changed"))
        }
        XCTAssertEqual(try Data(contentsOf: unexpected), Data([9]))
    }
}
