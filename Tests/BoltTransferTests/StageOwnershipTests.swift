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

    private final class Sender: Wire {
        let manifest: Manifest
        let bytes = Data([1])
        var onSend: (Frame) -> Void = { _ in }

        init(_ manifest: Manifest) { self.manifest = manifest }
        func start() throws -> String { "1234 5678" }
        func cancel() {}
        func check() throws {}
        func send(_ frame: Frame, _ data: Data) throws { onSend(frame) }

        func read(_ expected: Frame) throws -> Data {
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

    private func receive(_ sender: Sender) throws -> URL {
        let session = Session(wire: sender, name: "Receiver", ask: { request in
            if case .receive = request { return .save(self.root) }
            return .allow
        }, update: { _ in })
        return try XCTUnwrap(session.run(.receive).destination)
    }

    func testExclusiveFromEmptyPartialThroughVerificationAndPublication() throws {
        let sender = Sender(manifest)
        var checked = [Frame]()
        sender.onSend = { frame in
            if frame == .accept || frame == .offset || frame == .verified {
                self.assertBusy(self.manifest)
                checked.append(frame)
            }
        }
        let saved = try receive(sender)
        XCTAssertEqual(checked, [.accept, .offset, .verified])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [item.path])
        let next = try Destination(manifest, in: root)
        let nextWriter = try next.partial(item)
        try nextWriter.write(contentsOf: Data([2]))
        try nextWriter.close()
        XCTAssertEqual(try Data(contentsOf: next.payload), Data([2]))
        XCTAssertEqual(try Data(contentsOf: saved), sender.bytes)
    }

    func testAbandonedWriterCannotModifyAResumedPublication() throws {
        let abandoned: FileHandle
        do {
            let interrupted = try Destination(manifest, in: root)
            abandoned = try interrupted.partial(item)
            XCTAssertEqual(try abandoned.offset(), 0)
            withExtendedLifetime(interrupted) { assertBusy(manifest) }
        }
        let sender = Sender(manifest)
        let saved = try receive(sender)
        XCTAssertThrowsError(try abandoned.write(contentsOf: Data([2])))
        XCTAssertEqual(try Data(contentsOf: saved), sender.bytes)
    }

    func testDisplacedOwnerCannotWriteOrPublishTheReplacementStage() throws {
        let previous = try Destination(manifest, in: root)
        let writer = try previous.partial(item)
        try writer.write(contentsOf: Data([1]))
        try FileManager.default.moveItem(at: previous.stage, to: root.appendingPathComponent("moved"))
        let next = try Destination(manifest, in: root)
        let nextWriter = try next.partial(item)
        XCTAssertThrowsError(try previous.publish())
        XCTAssertThrowsError(try writer.write(contentsOf: Data([2])))
        XCTAssertThrowsError(try previous.partial(item))
        try nextWriter.close()
        XCTAssertEqual(try Data(contentsOf: next.payload), Data())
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
