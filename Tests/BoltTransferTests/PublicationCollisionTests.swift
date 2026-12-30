import XCTest
@testable import BoltTransfer

extension TransferTests {
    private func publishFile(_ name: String, byte: UInt8) throws -> URL {
        let source = base.appendingPathComponent(name)
        try Data([byte]).write(to: source)
        let (_, received) = try exchange(.send([source]))
        return try XCTUnwrap(received?.destination)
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

    func testPublicationCollisionMaximumFileNameThroughTwoDigitSuffix() throws {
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

    func testPublicationCollisionMaximumDirectoryNameTreatsDotsAsPartOfName() throws {
        let prefix = String(repeating: "d", count: 251)
        let name = prefix + ".zip"
        let original = inbox.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        try Data([1]).write(to: original.appendingPathComponent("child"))
        let source = base.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try Data([2]).write(to: source.appendingPathComponent("child"))

        let (_, received) = try exchange(.send([source]))
        let published = try XCTUnwrap(received?.destination)
        XCTAssertEqual(published.lastPathComponent, prefix + ".z 2")
        XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("child")), Data([1]))
        XCTAssertEqual(try Data(contentsOf: published.appendingPathComponent("child")), Data([2]))
    }

    func testPublicationCollisionTruncationPreservesWholeCharactersAndMultibyteExtension() throws {
        let prefix = String(repeating: "猫", count: 80) + "ab"
        try checkCollision(prefix + "🇺🇸x.絵", expected: prefix + " 2.絵")
    }

    func testPublicationCollisionOversizedExtensionLeavesRoomForStemAndSuffix() throws {
        let name = "a." + String(repeating: "界", count: 84) + "x"
        try checkCollision(name, expected: "a 2." + String(repeating: "界", count: 83))
    }

    func testPublicationCollisionSingleCharacterLargerThanRemainingBudget() throws {
        // Consecutive leading Hangul jamo form one extended grapheme cluster.
        let name = String(repeating: "\u{1100}", count: 85)
        XCTAssertEqual(name.count, 1)
        try checkCollision(name, expected: "File 2")
    }
}
