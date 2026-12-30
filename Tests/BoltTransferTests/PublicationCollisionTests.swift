import XCTest
import CryptoKit
@testable import BoltTransfer

final class PublicationCollisionTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    private func publishFile(_ name: String, byte: UInt8) throws -> URL {
        let item = Entry(path: name, size: 1, directory: false, modified: 1)
        let destination = try Destination(Manifest(entries: [item]), in: root)
        return try publish(destination, item: item, byte: byte)
    }

    private func publish(_ destination: Destination, item: Entry, byte: UInt8) throws -> URL {
        func digest(_ handle: FileHandle, _ entry: Entry) throws -> Data {
            Data(SHA256.hash(data: try handle.readToEnd() ?? Data()))
        }
        let file = try destination.partial(item)
        let data = Data([byte])
        try file.write(contentsOf: data)
        try destination.verify(file, item: item, expected: Data(SHA256.hash(data: data)), digest: digest)
        try file.close()
        return try destination.publish(rehash: digest)
    }

    private func checkCollision(_ name: String, expected: String, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(name.utf8.count, 255, file: file, line: line)
        let original = try publishFile(name, byte: 1)
        let published = try publishFile(name, byte: 2)
        XCTAssertEqual(original.lastPathComponent, name, file: file, line: line)
        XCTAssertEqual(published.lastPathComponent, expected, file: file, line: line)
        XCTAssertTrue(Manifest.safeName(published.lastPathComponent), file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: original), Data([1]), file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: published), Data([2]), file: file, line: line)
    }

    func testMaximumFileNameThroughTwoDigitSuffix() throws {
        let name = String(repeating: "x", count: 251) + ".txt"
        var published = [URL]()
        for number in 1...10 {
            let url = try publishFile(name, byte: UInt8(number))
            let suffix = number == 1 ? "" : " \(number)"
            let expected = String(repeating: "x", count: 251 - suffix.utf8.count) + suffix + ".txt"
            XCTAssertEqual(url.lastPathComponent, expected)
            published.append(url)
        }
        for (index, url) in published.enumerated() {
            XCTAssertEqual(try Data(contentsOf: url), Data([UInt8(index + 1)]))
        }
    }

    func testMaximumDirectoryNameTreatsDotsAsPartOfName() throws {
        let prefix = String(repeating: "d", count: 251)
        let name = prefix + ".zip"
        let original = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        try Data([1]).write(to: original.appendingPathComponent("child"))
        let directory = Entry(path: name, size: 0, directory: true, modified: 1)
        let child = Entry(path: name + "/child", size: 1, directory: false, modified: 1)
        let destination = try Destination(Manifest(entries: [directory, child]), in: root)
        let published = try publish(destination, item: child, byte: 2)
        XCTAssertEqual(published.lastPathComponent, prefix + ".z 2")
        XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("child")), Data([1]))
        XCTAssertEqual(try Data(contentsOf: published.appendingPathComponent("child")), Data([2]))
    }

    func testTruncationPreservesWholeCharactersAndMultibyteExtension() throws {
        let prefix = String(repeating: "猫", count: 80) + "ab"
        try checkCollision(prefix + "🇺🇸x.絵", expected: prefix + " 2.絵")
    }

    func testOversizedExtensionLeavesRoomForStemAndSuffix() throws {
        let name = "a." + String(repeating: "界", count: 84) + "x"
        try checkCollision(name, expected: "a 2." + String(repeating: "界", count: 83))
    }

    func testSingleCharacterLargerThanRemainingBudget() throws {
        // Consecutive leading Hangul jamo form one extended grapheme cluster.
        let name = String(repeating: "\u{1100}", count: 85)
        XCTAssertEqual(name.count, 1)
        try checkCollision(name, expected: "File 2")
    }
}
