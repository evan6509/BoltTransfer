import XCTest
import Network
@testable import BoltTransfer

final class BonjourNameTests: XCTestCase {
    private func checkName(_ computerName: String?, expected: String,
                           file: StaticString = #filePath, line: UInt = #line) {
        let discovery = Discovery(computerName: computerName)
        let txt = NWTXTRecord(discovery.txtRecord.data).dictionary
        XCTAssertEqual(discovery.name, expected, file: file, line: line)
        XCTAssertTrue(Manifest.safeName(discovery.name), file: file, line: line)
        XCTAssertEqual(txt, ["v": "1", "id": discovery.id, "name": discovery.name, "mode": "tcp-tls-1"],
                       file: file, line: line)
    }

    func testRepeatedAdvertisementsKeepLaunchIDWhenShortNamesMatch() {
        let prefix = String(repeating: "界", count: 83)
        let local = Discovery(computerName: prefix + "A")
        let other = Discovery(computerName: prefix + "B")
        let first = NWTXTRecord(local.txtRecord.data).dictionary
        let retry = NWTXTRecord(local.txtRecord.data).dictionary
        let second = NWTXTRecord(other.txtRecord.data).dictionary
        XCTAssertEqual(first, retry)
        XCTAssertEqual(first["name"], prefix)
        XCTAssertEqual(second["name"], prefix)
        XCTAssertEqual(first["id"], local.id)
        XCTAssertEqual(second["id"], other.id)
        XCTAssertNotEqual(local.id, other.id)
    }

    func testNormalNamesAreUnchanged() {
        for name in ["Studio Mac", "Renée’s Mac 💻", "Mac = Air"] {
            checkName(name, expected: name)
        }
    }

    func testASCIIBoundary() {
        let prefix = String(repeating: "A", count: 249)
        for extra in 0...6 {
            let name = prefix + String(repeating: "B", count: extra)
            XCTAssertTrue(Manifest.safeName(name))
            checkName(name, expected: prefix)
        }
    }

    func testMultibyteBoundaryKeepsWholeCharacters() {
        let prefix = String(repeating: "界", count: 82) // 246 UTF-8 bytes
        checkName(prefix + "界", expected: prefix + "界")
        checkName(prefix + "💻", expected: prefix)
        checkName(prefix + "Xe\u{301}", expected: prefix + "X")
        checkName(prefix + "界界界", expected: prefix + "界")
    }

    func testFallbackForInvalidOrUnusableNames() {
        let oversizedCharacter = "a" + String(repeating: "\u{301}", count: 125)
        for name in [nil, "", "Bad/Name", String(repeating: "A", count: 256),
                     oversizedCharacter, "." + oversizedCharacter, ".." + oversizedCharacter,
                     " " + oversizedCharacter] {
            checkName(name, expected: "Mac")
        }
    }

    func testBothHellosMatchBonjourAndAcceptLongPeerNames() throws {
        let discovery = Discovery(computerName: String(repeating: "界", count: 85))
        let advertised = try XCTUnwrap(NWTXTRecord(discovery.txtRecord.data).dictionary["name"])
        for operation in [TransferOperation.send([]), .receive] {
            let wire = HelloWire()
            var pairingName: String?
            let session = Session(wire: wire, name: discovery.name, ask: {
                if case .pair(let name, _) = $0 { pairingName = name }
                return .deny
            }, update: { _ in })
            XCTAssertThrowsError(try session.run(operation)) // Stop at pairing.
            XCTAssertEqual(pairingName, wire.peerName)
            let hello = try JSONSerialization.jsonObject(with: XCTUnwrap(wire.sentHello)) as? [String: Any]
            XCTAssertEqual(hello?["name"] as? String, advertised)
        }
    }

    private final class HelloWire: Wire {
        let peerName = String(repeating: "P", count: 255)
        var sentHello: Data?

        func start() -> String { "0000 0000" }
        func cancel() {}
        func check() {}
        func send(_ frame: Frame, _ data: Data) {
            if frame == .hello { sentHello = data }
        }
        func read(_ expected: Frame) throws -> Data {
            XCTAssertEqual(expected, .hello)
            return try JSONSerialization.data(withJSONObject: [
                "name": peerName, "transports": ["tcp-tls-1"], "benchmark": false
            ])
        }
    }
}
