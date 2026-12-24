import Foundation
import XCTest
@testable import SoulClipCore

final class StoreTests: XCTestCase {
    private var directory: URL!
    private var store: ClipboardStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("soul-clip-tests-\(UUID().uuidString)", isDirectory: true)
        store = try ClipboardStore(directory: directory)
    }

    override func tearDownWithError() throws {
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func insertText(
        _ text: String,
        source: String = "Test",
        now: Int64? = nil
    ) throws -> ItemRow {
        let item = ClipboardStore.newTextItem(text, sourceName: source)
        if let now {
            return try store.insert(item, now: now)
        }
        return try store.insert(item)
    }

    private func itemForHTML(_ html: String, plain: String) -> NewItem {
        NewItem(
            kind: "html",
            text: html,
            plainText: plain,
            preview: previewText(plain),
            hash: sha256Hex(Data("html\u{1e}\(html)\u{1e}\(plain)".utf8)),
            imagePng: nil,
            files: nil,
            meta: nil,
            byteSize: UInt64(html.utf8.count),
            truncated: false,
            source: Source(bundle: nil, name: "Test", icon: nil)
        )
    }

    func testInsertDedupesAndPreservesPin() throws {
        let first = try insertText("hello world")
        try store.setPinned(id: first.id, pinned: true)
        let second = try insertText("hello world")
        XCTAssertEqual(first.id, second.id)
        XCTAssertTrue(second.pinned)
        XCTAssertEqual(try store.count(), 1)
        let (items, total) = try store.list(query: nil, kind: nil)
        XCTAssertEqual(total, 1)
        XCTAssertEqual(items.first?.pinned, true)
    }

    func testSearchAndKindFilters() throws {
        _ = try insertText("Alpha Beta")
        _ = try insertText("gamma")
        _ = try store.insert(itemForHTML("<p>hello</p>", plain: "Hello HTML"))
        let file = directory.appendingPathComponent("sample.txt")
        try "sample file".write(to: file, atomically: true, encoding: .utf8)
        _ = try store.insert(ClipboardStore.newFileItem(paths: [file.path], sourceName: "Test"))

        let (search, total) = try store.list(query: "alpha", kind: nil)
        XCTAssertEqual(total, 1)
        XCTAssertEqual(search.first?.preview, "Alpha Beta")

        let (rich, richTotal) = try store.list(query: nil, kind: "rich")
        XCTAssertEqual(richTotal, 1)
        XCTAssertEqual(rich.first?.kind, "html")

        let (files, fileTotal) = try store.list(query: nil, kind: "file")
        XCTAssertEqual(fileTotal, 1)
        XCTAssertEqual(files.first?.meta?.files, 1)
        XCTAssertEqual(files.first?.source.name, "Test")
    }

    func testClearKeepsPinned() throws {
        let pinned = try insertText("keep me")
        try store.setPinned(id: pinned.id, pinned: true)
        _ = try insertText("remove me")
        let report = try store.clear()
        XCTAssertEqual(report.deleted, 1)
        XCTAssertEqual(try store.count(), 1)
        let remaining = try store.get(pinned.id)
        XCTAssertEqual(remaining?.preview, "keep me")
    }

    func testPauseAndResume() throws {
        XCTAssertFalse(try store.pauseInfo().paused)
        let info = try store.pauseFor(minutes: 15)
        XCTAssertTrue(info.paused)
        XCTAssertFalse(info.untilRestart)
        XCTAssertTrue(try store.pauseInfo().paused)
        let untilRestart = try store.pauseUntilRestart()
        XCTAssertTrue(untilRestart.untilRestart)
        XCTAssertTrue(try store.pauseInfo().untilRestart)
        _ = try store.resume()
        XCTAssertFalse(try store.pauseInfo().paused)
    }

    func testOpenRequestsAreConsumedOnce() throws {
        try store.enqueueOpen(query: "clip", selectId: 42)
        XCTAssertTrue(try store.hasPendingOpen())
        let requests = try store.takeOpenRequests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.query, "clip")
        XCTAssertEqual(requests.first?.selectId, 42)
        XCTAssertFalse(try store.hasPendingOpen())
        XCTAssertTrue(try store.takeOpenRequests().isEmpty)
    }

    func testFileItemValidation() throws {
        XCTAssertThrowsError(try ClipboardStore.newFileItem(paths: [], sourceName: "Test"))
        XCTAssertThrowsError(
            try ClipboardStore.newFileItem(
                paths: [directory.appendingPathComponent("missing.txt").path],
                sourceName: "Test"
            )
        )
    }

    func testExcludedAppsAndSettings() throws {
        _ = try store.setExcludedApps(["  Safari ", "safari", ""])
        XCTAssertEqual(try store.excludedApps(), ["Safari"])
        try store.setHotkey("cmd+option+v")
        XCTAssertEqual(try store.hotkey(), "cmd+option+v")
    }

    func testExplicitEmptyExcludedAppsStaysEmpty() throws {
        XCTAssertFalse(try store.excludedApps().isEmpty)
        let saved = try store.setExcludedApps([])
        XCTAssertEqual(saved, [])
        XCTAssertEqual(try store.excludedApps(), [])
        XCTAssertEqual(
            try store.status(secureInput: false, accessibility: false, hotkeyRegistered: false)
                .excludedApps,
            []
        )
    }

    func testDedupeKeepsMostRecentAtTopWithinSameSecond() throws {
        _ = try insertText("A", now: 1_700_000_000)
        _ = try insertText("B", now: 1_700_000_000)
        let copiedAgain = try insertText("A", now: 1_700_000_000)
        let (items, total) = try store.list(query: nil, kind: nil)
        XCTAssertEqual(total, 2)
        XCTAssertEqual(items.first?.id, copiedAgain.id)
        XCTAssertEqual(items.first?.preview, "A")
        XCTAssertEqual(items.map(\.preview), ["A", "B"])
    }

    func testByteCapacityEvictsOneItemInsteadOfDeletingEverything() throws {
        try store.setSettingString("capacity_bytes", "4096")
        let first = try insertText(String(repeating: "a", count: 1_200))
        let second = try insertText(String(repeating: "b", count: 1_200))
        XCTAssertEqual(try store.count(), 1)
        XCTAssertNil(try store.get(first.id))
        XCTAssertNotNil(try store.get(second.id))
        let third = try insertText(String(repeating: "c", count: 1_200))
        XCTAssertEqual(try store.count(), 1)
        XCTAssertNotNil(try store.get(third.id))
        let (items, _) = try store.list(query: nil, kind: nil)
        XCTAssertEqual(items.first?.id, third.id)
    }

    func testPlainTextConversion() {
        XCTAssertEqual(htmlToPlain("<b>Hello</b> &amp; <i>world</i>"), "Hello & world")
        XCTAssertEqual(collapseWhitespace(" a   b\n c "), "a b c")
        XCTAssertEqual(truncateForStorage("short").0, "short")
        XCTAssertFalse(truncateForStorage("short").1)
    }
}
