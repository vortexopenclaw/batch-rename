#if DIRECT_UI_TESTS
import XCTest
@testable import RenameCore

/// Files that were already renamed can be renamed again.
final class RenameAgainTests: ScratchTestCase {
    private func replace(_ search: String, _ text: String) -> RenameOperation {
        var o = RenameOperation(); o.action = .replace; o.search = search; o.text = text; return o
    }
    @MainActor private func renamed(_ names: [String], _ text: String) async throws -> (Model, [URL]) {
        let urls = try names.map { URL(fileURLWithPath: try file($0)) }, m = makeModel(journalURL)
        m.operation.text = text
        m.add(urls); try await waitForIdle(m); m.apply(); try await waitForIdle(m)
        return (m, urls.map { let n = $0.deletingPathExtension().lastPathComponent; return $0.deletingLastPathComponent().appendingPathComponent(n + text + "." + $0.pathExtension) })
    }
    private let clips = ["2026_1231_133442_015626PF.MP4", "2026_1231_133733_015628PF.MP4"]
    private let fixed = ["2026_1231_133442_015626PF A329S.MP4", "2026_1231_133733_015628PF A329S.MP4"]
    @MainActor private func check(_ m: Model, line: UInt = #line) async throws {
        XCTAssertEqual(m.pendingCount, 2, m.message, line: line)
        m.apply(); try await waitForIdle(m)
        XCTAssertTrue(fixed.allSatisfy { exists(root.appendingPathComponent($0).path) }, line: line)
    }

    @MainActor func testFindAndReplaceFixesNamesJustGiven() async throws {
        let (m, _) = try await renamed(clips, " A329 S")
        m.operation = replace("A329 S", "A329S"); try await waitForIdle(m)
        XCTAssertEqual(m.rows.map(\.original).sorted(), clips.map { $0.replacingOccurrences(of: ".MP4", with: " A329 S.MP4") })
        try await check(m)
        XCTAssertEqual(m.pendingCount, 0); XCTAssertEqual(m.completedCount, 2)
        m.undo(); try await waitForIdle(m); m.undo(); try await waitForIdle(m)
        XCTAssertTrue(clips.allSatisfy { exists(root.appendingPathComponent($0).path) })
    }
    @MainActor func testClearedAndAddedAgain() async throws {
        let (m, now) = try await renamed(clips, " A329 S")
        m.clear(); m.operation = replace("A329 S", "A329S"); m.add(now); try await waitForIdle(m)
        try await check(m)
    }
    @MainActor func testAddedAfterRelaunch() async throws {
        var first: Model?, now: [URL]
        (first, now) = try await renamed(clips, " A329 S"); XCTAssertNotNil(first); first = nil
        try await Task.sleep(nanoseconds: 100_000_000)
        let m = makeModel(journalURL)
        m.operation = replace("A329 S", "A329S"); m.add(now); try await waitForIdle(m)
        try await check(m)
    }
    @MainActor func testRemovedAndAddedAgain() async throws {
        let (m, now) = try await renamed(clips, " A329 S")
        m.selection = Set(m.rows.map(\.id)); m.removeSelected(); try await waitForIdle(m)
        m.operation.text = " new"; m.add(now); try await waitForIdle(m)
        XCTAssertEqual(m.pendingCount, 2)
    }
    @MainActor func testTheSameReplacementNeverAppliesTwice() async throws {
        let urls = [URL(fileURLWithPath: try file("a.txt"))], m = makeModel(journalURL)
        m.operation = replace("a", "aa"); m.add(urls); try await waitForIdle(m)
        m.apply(); try await waitForIdle(m)
        XCTAssertEqual(m.pendingCount, 0)
        m.add([URL(fileURLWithPath: try file("b.txt"))]); try await waitForIdle(m)
        XCTAssertEqual(m.pendingCount, 0); XCTAssertTrue(exists(root.appendingPathComponent("aa.txt").path))
        m.files = false; try await waitForIdle(m); m.files = true; try await waitForIdle(m)
        XCTAssertEqual(m.pendingCount, 0)
    }
    @MainActor func testOtherActionsLeaveCompletedRowsAloneUntilRenameAgain() async throws {
        let (m, _) = try await renamed(clips, " A329 S")
        m.operation = replace("A329", "x"); try await waitForIdle(m); XCTAssertEqual(m.pendingCount, 2)
        var append = RenameOperation(); append.text = " trip"
        m.operation = append; try await waitForIdle(m)
        XCTAssertEqual(m.pendingCount, 0); XCTAssertEqual(m.rows.map(\.original).sorted(), clips)
        XCTAssertEqual(m.message, "These 2 items were already renamed. Click Rename Again to change them.")
        m.selection = [m.rows[0].id]; m.renameAgain(); try await waitForIdle(m)
        XCTAssertEqual(m.pendingCount, 1); XCTAssertEqual(m.completedCount, 1)
        m.selection = []; m.renameAgain(); try await waitForIdle(m)
        XCTAssertEqual(m.pendingCount, 2)
        m.apply(); try await waitForIdle(m)
        XCTAssertTrue(exists(root.appendingPathComponent("2026_1231_133442_015626PF A329 S trip.MP4").path))
    }
    @MainActor func testFileEditedSinceItsRenameCanBeReplaced() async throws {
        let (m, now) = try await renamed(clips, " A329 S")
        let h = try FileHandle(forWritingTo: now[0]); try h.seekToEnd(); try h.write(contentsOf: Data("more".utf8)); try h.close()
        m.operation = replace("A329 S", "A329S"); try await waitForIdle(m)
        m.apply(); try await waitForIdle(m)
        if m.pendingCount > 0 { m.apply(); try await waitForIdle(m) }
        XCTAssertTrue(fixed.allSatisfy { exists(root.appendingPathComponent($0).path) }, m.message)
    }
    @MainActor func testNoMatchSaysSo() async throws {
        let m = makeModel(journalURL)
        m.operation = replace("zzz", "y"); m.add([URL(fileURLWithPath: try file("a.txt"))]); try await waitForIdle(m)
        XCTAssertEqual(m.message, "No names contain “zzz”.")
    }
}
#endif
