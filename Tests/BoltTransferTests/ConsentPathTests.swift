import SwiftUI
import XCTest
@testable import BoltTransfer

final class ConsentPathTests: XCTestCase {
    @MainActor
    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    @MainActor
    func testFullPathsInMinimumWindow() throws {
        let repeated = String(repeating: "W", count: 125)
        let files = ["A", "B"].map {
            Entry(path: repeated + $0 + repeated + ".txt", size: 1_000_000, directory: false, modified: 0)
        }
        let folder = String(repeating: "W", count: 214)
        let parents = (1...3).map {
            Entry(path: Array(repeating: folder, count: $0).joined(separator: "/"),
                  size: 0, directory: true, modified: 0)
        }
        let nested = Entry(path: parents[2].path + "/" + files[0].path, size: 1, directory: false, modified: 0)
        XCTAssertEqual(nested.path.utf8.count, 900)
        let manifest = Manifest(entries: files + parents + [nested])
        try manifest.validate()

        _ = NSApplication.shared
        // Exercise the real manifest and panel dimensions without creating a transfer prompt.
        let actions = HStack(spacing: 12) {
            Button("Decline", role: .cancel) {}
            Button("Choose Destination…") {}.buttonStyle(.borderedProminent)
        }.controlSize(.large)
        let panel = VStack(spacing: 17) {
            Image(systemName: "tray.and.arrow.down.fill").font(.system(size: 38))
            IncomingManifestView(name: "Test Mac", manifest: manifest)
            Text("Choose the same folder to resume. Existing files will be kept.")
            actions
        }.sessionPanelStyle()
        let minimum = NSSize(width: 780, height: 580)
        let controller = NSHostingController(rootView: panel)
        let panelSize = controller.sizeThatFits(in: minimum)
        XCTAssertEqual(panelSize.width, 415)
        XCTAssertLessThanOrEqual(panelSize.height, minimum.height)

        let window = NSWindow(contentRect: NSRect(origin: .zero, size: minimum),
                              styleMask: .titled, backing: .buffered, defer: true)
        window.contentView = controller.view
        controller.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(controller.view.bounds.size, minimum)
        let list = try XCTUnwrap(descendants(of: controller.view).compactMap { $0 as? NSTableView }.first)
        let scroll = try XCTUnwrap(list.enclosingScrollView)
        XCTAssertTrue(list.canBecomeKeyView)
        XCTAssertTrue(window.makeFirstResponder(list))
        XCTAssertTrue(window.firstResponder === list)
        XCTAssertEqual(list.numberOfRows, manifest.entries.count)
        XCTAssertEqual(scroll.frame.height, 158)

        // Both buttons must still fit below the list at their uncompressed sizes.
        let buttonSize = NSHostingController(rootView: actions.fixedSize()).sizeThatFits(in: minimum)
        let listFrame = controller.view.convert(scroll.bounds, from: scroll)
        let panelBottom = controller.view.bounds.midY + panelSize.height / 2
        XCTAssertLessThanOrEqual(buttonSize.width, listFrame.width)
        XCTAssertLessThanOrEqual(listFrame.maxY + buttonSize.height, panelBottom)

        for (row, entry) in manifest.entries.enumerated() {
            let cell = try XCTUnwrap(list.view(atColumn: 0, row: row, makeIfNecessary: true))
            cell.layoutSubtreeIfNeeded()
            let path = try XCTUnwrap(descendants(of: cell).first { $0.accessibilityValue() as? String == entry.path })
            XCTAssertTrue(path.acceptsFirstResponder)

            // Even truncated text can expose its full accessibility value. Check the visible layout too.
            let reference = NSHostingController(rootView: Text(verbatim: entry.path)
                .fixedSize(horizontal: false, vertical: true).controlSize(.large))
            let full = reference.sizeThatFits(in: NSSize(width: path.frame.width, height: .greatestFiniteMagnitude))
            XCTAssertGreaterThanOrEqual(path.frame.height, full.height)
            XCTAssertTrue(cell.bounds.contains(cell.convert(path.bounds, from: path)))
        }

        let bottom = NSRect(x: 0, y: list.bounds.maxY - 1, width: 1, height: 1)
        XCTAssertTrue(list.scrollToVisible(bottom))
        XCTAssertTrue(scroll.documentVisibleRect.contains(bottom))
    }
}
