import Combine
import XCTest
@testable import BoltTransfer

final class ModelAddTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory

    private func makeModel() throws -> Model {
        let suite = "ModelAddTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return Model(defaults: defaults)
    }

    func testLargeBatchPublishesOnceInInputOrder() throws {
        let model = try makeModel()
        let urls = (0..<8_000).map { root.appending(path: "item-\($0)", directoryHint: .notDirectory) }
        var changes = 0
        let observation = model.$files.dropFirst().sink { _ in changes += 1 }
        defer { observation.cancel() }

        model.add(urls)

        XCTAssertEqual(changes, 1)
        XCTAssertEqual(model.files, urls)
    }

    func testAppendsOnlyFirstOccurrenceOfNewFileURLsAndSkipsNoOpChanges() throws {
        let model = try makeModel()
        let a = root.appending(path: "a", directoryHint: .notDirectory)
        let b = root.appending(path: "b", directoryHint: .notDirectory)
        let c = root.appending(path: "c", directoryHint: .isDirectory)
        let d = root.appending(path: "d", directoryHint: .notDirectory)
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/file"))
        model.files = [b, a]
        var updates = [[URL]]()
        let observation = model.$files.dropFirst().sink { updates.append($0) }
        defer { observation.cancel() }

        model.add([a, d, remote, b, d, c, c])
        model.add([c, a, d, b])
        model.add([remote])
        model.add([])

        XCTAssertEqual(updates, [[b, a, d, c]])
        XCTAssertEqual(model.files, [b, a, d, c])
    }
}
