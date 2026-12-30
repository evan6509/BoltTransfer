import CryptoKit
import Darwin
import XCTest
@testable import BoltTransfer

final class StagedIntegrityTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let bytes = Data([1, 2, 3, 4])
    private let other = Data([4, 3, 2, 1])

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    // Run the real receiver synchronously. A mutation on .verified happens after
    // SHA-256, while .digest for file two comes after file one has been closed.
    private final class Sender: Wire {
        let manifest: Manifest
        let bytes: Data
        var sent: [Frame] = []
        var mutate: (Frame, Int) throws -> Void = { _, _ in }
        var verified = 0

        init(_ manifest: Manifest, bytes: Data) {
            self.manifest = manifest
            self.bytes = bytes
        }

        func start() throws -> String { "12345678" }
        func cancel() {}
        func check() throws {}

        func send(_ frame: Frame, _ data: Data) throws {
            sent.append(frame)
            if frame == .verified { verified += 1 }
            try mutate(frame, verified)
        }

        func read(_ expected: Frame) throws -> Data {
            try mutate(expected, verified)
            switch expected {
            case .hello: return Data(#"{"name":"Sender","transports":["tcp-tls-1"],"benchmark":false}"#.utf8)
            case .paired, .receipt: return Data()
            case .offer:
                struct Offer: Encodable { let id: String; let manifest: Manifest }
                return try JSONEncoder().encode(Offer(id: manifest.transferID(), manifest: manifest))
            case .payload: return bytes
            case .digest: return Data(SHA256.hash(data: bytes))
            default: throw BoltError("Unexpected test frame.")
            }
        }
    }

    private func receive(_ sender: Sender) throws -> Outcome {
        try Session(wire: sender, name: "Receiver", ask: { request in
            if case .receive = request { return .save(self.root) }
            return .allow
        }, update: { _ in }).run(.receive)
    }

    private func file(_ name: String) -> Entry {
        Entry(path: name, size: Int64(bytes.count), directory: false, modified: 1)
    }

    private func rejectChange(_ entries: [Entry], on frame: Frame = .verified, after count: Int = 1,
                              change: @escaping (URL) throws -> Void) throws -> URL {
        let manifest = Manifest(entries: entries)
        let payload = try Destination(manifest, in: root).payload
        let sender = Sender(manifest, bytes: bytes)
        var changed = false
        sender.mutate = { current, verified in
            if current == frame && verified == count {
                try change(payload)
                changed = true
            }
        }
        XCTAssertThrowsError(try receive(sender))
        XCTAssertTrue(changed)
        XCTAssertEqual(sender.verified, count == 0 ? 0 : manifest.files.count)
        XCTAssertTrue(sender.sent.contains(.failure))
        XCTAssertFalse(sender.sent.contains(.done))
        let stageName = payload.deletingLastPathComponent().lastPathComponent
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [stageName])
        return payload
    }

    func testSameSizeReplacementAfterVerification() throws {
        let payload = try rejectChange([file("one")]) { url in
            try self.other.write(to: url, options: .atomic)
        }
        XCTAssertEqual(try Data(contentsOf: payload), other)
    }

    func testIdenticalBytesInDifferentFileAreRejected() throws {
        let payload = try rejectChange([file("one")]) { url in
            try self.bytes.write(to: url, options: .atomic)
        }
        XCTAssertEqual(try Data(contentsOf: payload), bytes)
    }

    func testInPlaceChangeAfterVerification() throws {
        let payload = try rejectChange([file("one")]) { url in
            let writer = try FileHandle(forWritingTo: url)
            try writer.write(contentsOf: self.other)
            try writer.close()
        }
        XCTAssertEqual(try Data(contentsOf: payload), other)
    }

    func testAppendAfterVerification() throws {
        let payload = try rejectChange([file("one")]) { url in
            let writer = try FileHandle(forWritingTo: url)
            try writer.seekToEnd()
            try writer.write(contentsOf: self.other)
            try writer.close()
        }
        XCTAssertEqual(try Data(contentsOf: payload), bytes + other)
    }

    func testValidPrefixWithTrailingBytesIsNeverVerified() throws {
        let payload = try rejectChange([file("one")], on: .digest, after: 0) { url in
            let writer = try FileHandle(forWritingTo: url)
            try writer.seekToEnd()
            try writer.write(contentsOf: self.other)
            try writer.close()
        }
        XCTAssertEqual(try Data(contentsOf: payload), bytes + other)
    }

    func testEarlyFileReplacedWhileReceivingSecondFile() throws {
        let payload = try rejectChange([file("one"), file("two")], on: .digest) { url in
            try self.other.write(to: url.appendingPathComponent("one"), options: .atomic)
        }
        XCTAssertEqual(try Data(contentsOf: payload.appendingPathComponent("one")), other)
        XCTAssertEqual(try Data(contentsOf: payload.appendingPathComponent("two")), bytes)
    }

    func testEarlyFileEditedInPlaceWithModificationTimeRestored() throws {
        let payload = try rejectChange([file("one"), file("two")], on: .digest) { url in
            let writer = try FileHandle(forWritingTo: url.appendingPathComponent("one"))
            var info = stat()
            XCTAssertEqual(fstat(writer.fileDescriptor, &info), 0)
            try writer.write(contentsOf: self.other)
            XCTAssertEqual(futimens(writer.fileDescriptor, [info.st_atimespec, info.st_mtimespec]), 0)
            try writer.close()
        }
        XCTAssertEqual(try Data(contentsOf: payload.appendingPathComponent("one")), other)
    }

    func testMappedFileChangeIsRejectedWithoutAWriteCounter() throws {
        let item = file("one")
        let destination = try Destination(Manifest(entries: [item]), in: root)
        let writer = try destination.partial(item)
        try writer.write(contentsOf: bytes)
        let mapping = try XCTUnwrap(mmap(nil, bytes.count, PROT_READ | PROT_WRITE, MAP_SHARED, writer.fileDescriptor, 0))
        guard mapping != MAP_FAILED else { return XCTFail("Could not map the staged file") }
        defer { munmap(mapping, bytes.count) }

        func digest(_ file: FileHandle, _ item: Entry) throws -> Data {
            Data(SHA256.hash(data: try XCTUnwrap(file.read(upToCount: Int(item.size)))))
        }
        try destination.verify(writer, item: item, expected: Data(SHA256.hash(data: bytes)), digest: digest)
        try writer.close()
        mapping.storeBytes(of: UInt8(99), as: UInt8.self)
        XCTAssertThrowsError(try destination.publish(rehash: digest))
        XCTAssertEqual(try Data(contentsOf: destination.payload), Data([99, 2, 3, 4]))
    }

    func testSymlinkToVerifiedFileIsRejected() throws {
        let payload = try rejectChange([file("one")]) { url in
            let original = url.deletingLastPathComponent().appendingPathComponent("original")
            try FileManager.default.moveItem(at: url, to: original)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: original)
        }
        XCTAssertEqual(try Data(contentsOf: payload), bytes)
    }

    func testHardLinkAddedAfterVerification() throws {
        let payload = try rejectChange([file("one")]) { url in
            try FileManager.default.linkItem(at: url, to: url.deletingLastPathComponent().appendingPathComponent("link"))
        }
        XCTAssertEqual(try Data(contentsOf: payload), bytes)
    }

    func testRelinkDuringFailedHashDoesNotTruncateOtherLink() throws {
        let item = file("one")
        let destination = try Destination(Manifest(entries: [item]), in: root)
        let writer = try destination.partial(item)
        defer { try? writer.close() }
        try writer.write(contentsOf: bytes)
        let link = root.appendingPathComponent("keep")
        let wrongDigest = Data(SHA256.hash(data: other))
        XCTAssertThrowsError(try destination.verify(writer, item: item, expected: wrongDigest) { file, _ in
            let digest = Data(SHA256.hash(data: try XCTUnwrap(file.read(upToCount: self.bytes.count))))
            try FileManager.default.linkItem(at: destination.payload, to: link)
            return digest
        })
        XCTAssertEqual(try Data(contentsOf: link), bytes)
    }

    func testNestedFileReplacedByDirectory() throws {
        let folder = Entry(path: "box", size: 0, directory: true, modified: 1)
        let payload = try rejectChange([folder, file("box/one")]) { url in
            let child = url.appendingPathComponent("one")
            try FileManager.default.removeItem(at: child)
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: payload.appendingPathComponent("one").path).isEmpty)
    }

    func testEmptyDirectoryReplacedByFile() throws {
        let empty = Entry(path: "empty", size: 0, directory: true, modified: 1)
        let payload = try rejectChange([file("one"), empty]) { url in
            let child = url.appendingPathComponent("empty")
            try FileManager.default.removeItem(at: child)
            try self.other.write(to: child)
        }
        XCTAssertEqual(try Data(contentsOf: payload.appendingPathComponent("empty")), other)
    }

    func testNormalBatch() throws {
        let manifest = Manifest(entries: [file("one"), file("two")])
        let sender = Sender(manifest, bytes: bytes)
        let output = try XCTUnwrap(receive(sender).destination)
        XCTAssertEqual(sender.verified, 2)
        XCTAssertTrue(sender.sent.contains(.done))
        for file in manifest.files {
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent(file.path)), bytes)
        }
    }
}
