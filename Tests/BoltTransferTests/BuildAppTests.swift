import XCTest

final class BuildAppTests: XCTestCase {
    func testRepeatBuildReplacesOnlyThePackagedAppAndZip() throws {
        let files = FileManager.default
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let sources = root.appendingPathComponent("Sources/BoltTransfer")
        try files.createDirectory(at: sources, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        for name in ["Scripts", "Resources"] {
            try files.copyItem(at: repo.appendingPathComponent(name), to: root.appendingPathComponent(name))
        }
        // Give SwiftPM a tiny executable in its own package and build directory.
        try Data("""
            // swift-tools-version: 5.10
            import PackageDescription
            let package = Package(name: "BoltTransfer", targets: [.executableTarget(name: "BoltTransfer")])
            """.utf8).write(to: root.appendingPathComponent("Package.swift"))
        try Data("print(1)".utf8).write(to: sources.appendingPathComponent("main.swift"))

        func run(_ command: String, _ arguments: [String] = [], version: String? = nil) throws -> Int32 {
            let process = Process()
            process.currentDirectoryURL = root
            process.executableURL = URL(fileURLWithPath: command, relativeTo: root)
            process.arguments = arguments
            if let version {
                var environment = ProcessInfo.processInfo.environment
                environment["RELEASE_VERSION"] = version
                process.environment = environment
            }
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }

        let build = "Scripts/build-app.sh"
        let app = root.appendingPathComponent("dist/BoltTransfer.app")
        let zip = root.appendingPathComponent("dist/BoltTransfer.zip")
        let sibling = root.appendingPathComponent("dist/keep")
        XCTAssertEqual(try run(build, version: "1.0.0"), 0)
        try Data([1]).write(to: sibling)
        let stale = "Contents/Resources/Old.icns"
        try Data([2]).write(to: app.appendingPathComponent(stale))

        XCTAssertEqual(try run(build, version: "1.0.1"), 0)
        XCTAssertEqual(try Data(contentsOf: sibling), Data([1]))
        XCTAssertEqual(try run("/usr/bin/ditto", ["-x", "-k", zip.path, "unzipped"]), 0)
        for bundle in [app, root.appendingPathComponent("unzipped/BoltTransfer.app")] {
            XCTAssertFalse(files.fileExists(atPath: bundle.appendingPathComponent(stale).path))
            XCTAssertEqual(try run("/usr/bin/codesign", ["--verify", "--strict", bundle.path]), 0)
            let plist = try Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
            let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
            XCTAssertEqual(info?["CFBundleShortVersionString"] as? String, "1.0.1")
        }

        let archive = try Data(contentsOf: zip)
        let plist = app.appendingPathComponent("Contents/Info.plist")
        let original = try Data(contentsOf: plist)

        // Force archive installation to fail after the app has been swapped.
        do {
            try files.setAttributes([.immutable: true], ofItemAtPath: zip.path)
            defer { try? files.setAttributes([.immutable: false], ofItemAtPath: zip.path) }
            XCTAssertNotEqual(try run(build, version: "1.0.2"), 0)
        }
        XCTAssertEqual(try Data(contentsOf: plist), original)
        XCTAssertEqual(try Data(contentsOf: zip), archive)

        // A link to a real bundle must not redirect the copy or change either output.
        let saved = root.appendingPathComponent("saved.app")
        try files.moveItem(at: app, to: saved)
        try files.createSymbolicLink(at: app, withDestinationURL: saved)
        XCTAssertNotEqual(try run(build, version: "1.0.2"), 0)
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: app.path), saved.path)
        XCTAssertEqual(try Data(contentsOf: plist), original)
        XCTAssertEqual(try Data(contentsOf: zip), archive)
    }
}
