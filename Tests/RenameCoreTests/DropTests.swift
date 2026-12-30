#if DIRECT_UI_TESTS
import XCTest
import AppKit
@testable import RenameCore

/// Files dropped from any mounted volume, and honest reasons when one cannot be opened.
final class DropTests: ScratchTestCase {
    private func pasteboard(_ objects: [NSPasteboardWriting]) -> NSPasteboard {
        let board = NSPasteboard(name: .init("BatchRenameTests." + UUID().uuidString))
        board.clearContents(); board.writeObjects(objects)
        addTeardownBlock { board.releaseGlobally() }
        return board
    }
    func testReadsPathAndReferenceURLsAndCountsOtherItems() throws {
        let a = try file("a b.txt"), b = try file("b.txt")
        let reference = try XCTUnwrap(NSURL(fileURLWithPath: b).fileReferenceURL())
        let other = NSPasteboardItem(); other.setString("text", forType: .string)
        let found = DropLoader.files(on: pasteboard([NSURL(fileURLWithPath: a), reference as NSURL, other]))
        XCTAssertEqual(found.compactMap { $0?.path }, [a, b])
        XCTAssertEqual(found.count, 3)
        XCTAssertEqual(DropLoader.files(on: pasteboard([])).count, 0)
    }
    @MainActor func testDropFromANetworkFolder() async throws {
        guard let folder = ProcessInfo.processInfo.environment["BATCH_RENAME_NETWORK_FOLDER"] else { throw XCTSkip("No network folder configured") }
        let share = URL(fileURLWithPath: folder).appendingPathComponent("batch-rename-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: share) }
        let shots = try (1...3).map { try file("Shot \($0).png", in: share) }
        let model = makeModel(journalURL)
        model.operation.action = .number; model.operation.text = "VR Hardwire Tutorial"; model.listOrder = .name
        model.receiveDrop(DropLoader.files(on: pasteboard(shots.map { NSURL(fileURLWithPath: $0) }))); try await waitForIdle(model)
        XCTAssertEqual(model.message, "3 changes ready. No files are overwritten.")
        model.apply(); try await waitForIdle(model, timeout: 60)
        XCTAssertEqual(try names(share).sorted(), (1...3).map { "VR Hardwire Tutorial \($0).png" })
        model.undo(); try await waitForIdle(model, timeout: 60)
        XCTAssertEqual(try names(share).sorted(), (1...3).map { "Shot \($0).png" })
    }
    @MainActor func testBlockedFileIsNotCalledMissingOrNotAFile() async throws {
        let path = try file("locked/a.txt")
        chmod(root.appendingPathComponent("locked").path, 0)
        let model = makeModel(journalURL)
        model.receiveDrop([URL(fileURLWithPath: path)]); try await waitForIdle(model)
        XCTAssertEqual(model.message, "1 item couldn't be opened: Permission denied.")
        XCTAssertTrue(model.scanIssues.contains { $0.contains(path) || $0.contains("locked") })
        chmod(root.appendingPathComponent("locked").path, 0o755)
        model.receiveDrop([URL(fileURLWithPath: path)]); try await waitForIdle(model)
        XCTAssertEqual(model.rows.map(\.original), ["a.txt"])
    }
    func testPrivacyBlockExplainsWhereToAllowIt() {
        XCTAssertEqual(ModelText.blocked(2, code: EPERM), "macOS blocked access to 2 items. Allow Batch Rename in System Settings > Privacy & Security > Files & Folders, then add them again.")
    }
}
#endif
