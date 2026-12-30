import XCTest
@testable import RenameCore

/// Undo continues past items it cannot restore (approved change to the first-failure rule).
final class EngineSkippedUndoTests: VolumeTestCase {
    private func rename(_ e: Engine, _ paths: [String], _ suffix: String) throws { try e.apply(Planner.plan(paths.map { try Entry($0) }, operation: operation(suffix))) }
    private func caseOp() -> RenameOperation { var op = operation("CLIP"); op.action = .replace; op.search = "clip"; return op }

    func testUndoContinuesPastAnEditedItemAndReportsIt() throws {
        let paths = try ["a", "b", "c"].map { try file($0) }, e = try engine()
        try rename(e, paths, "X")
        try append(paths[1] + "X")
        let outcome = try e.undo()
        XCTAssertEqual(outcome.renamed, 2); XCTAssertEqual(outcome.total, 3)
        XCTAssertEqual(outcome.skipped.map(\.path), [paths[1] + "X"]); XCTAssertEqual(outcome.skipped.map(\.missing), [false])
        XCTAssertFalse(outcome.skipped[0].reason.isEmpty)
        XCTAssertTrue(exists(paths[0])); XCTAssertTrue(exists(paths[2])); XCTAssertTrue(exists(paths[1] + "X"))
        // The edited item stays undoable, and a retry says why instead of moving on.
        XCTAssertTrue(e.canUndo); XCTAssertThrowsError(try e.undo())
    }
    func testDeletedItemIsAbandonedSoOlderBatchesAreReachable() throws {
        let old = try file("old"), gone = try file("gone"), kept = try file("kept")
        var e: Engine? = try engine()
        try rename(e!, [old], "X"); try rename(e!, [gone, kept], "X"); try rename(e!, [kept + "X"], "Y")
        try FileManager.default.removeItem(atPath: gone + "X")
        try e!.undo()
        let outcome = try e!.undo()
        XCTAssertEqual(outcome.renamed, 1); XCTAssertEqual(outcome.skipped.map(\.path), [gone + "X"]); XCTAssertEqual(outcome.skipped.map(\.missing), [true])
        // Callers tell restored steps by `undone`, so an abandoned one must not look restored.
        XCTAssertEqual(e!.steps.first { $0.source == gone }?.undone, false)
        XCTAssertEqual(e!.steps.first { $0.source == gone }?.applied, false)
        XCTAssertEqual(e!.history.count, 1); XCTAssertNil(e!.completedPaths[gone + "X"])
        e = nil
        e = try engine()
        try e!.undo()
        XCTAssertTrue(exists(old)); XCTAssertTrue(exists(kept)); XCTAssertFalse(e!.canUndo)
    }
    func testOnlyDeletedItemsReportWithoutTouchingTheOlderBatch() throws {
        let old = try file("old"), gone = try file("clip.txt")
        let e = try engine()
        try rename(e, [old], "X")
        try e.apply(Planner.plan([Entry(gone)], operation: caseOp())) // Two journaled hops, one item.
        try FileManager.default.removeItem(atPath: root.appendingPathComponent("CLIP.txt").path)
        let outcome = try e.undo()
        XCTAssertEqual(outcome.renamed, 0); XCTAssertEqual(outcome.total, 1)
        XCTAssertEqual(outcome.skipped.map(\.path), [root.appendingPathComponent("CLIP.txt").path]); XCTAssertEqual(outcome.skipped.map(\.missing), [true])
        XCTAssertTrue(exists(old + "X"), "One undo never moves on to an older batch by itself")
        try e.undo(); XCTAssertTrue(exists(old)); XCTAssertFalse(e.canUndo)
    }
    func testNothingIsAbandonedWhileTheReasonCanGoAway() throws {
        let a = try file("SD/a"), folder = root.appendingPathComponent("SD").path, old = try file("old"), e = try engine()
        try rename(e, [old], "X"); try rename(e, [a], "X")
        // Unavailable folder.
        try move(folder, folder + "-away")
        XCTAssertThrowsError(try e.undo()); XCTAssertTrue(exists(old + "X"))
        // Another folder in its place.
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        XCTAssertThrowsError(try e.undo()); XCTAssertTrue(e.steps.allSatisfy(\.applied))
        try FileManager.default.removeItem(atPath: folder); try move(folder + "-away", folder)
        // Occupied original name.
        try file("SD/a", contents: "occupant")
        XCTAssertThrowsError(try e.undo()); XCTAssertEqual(text(a), "occupant"); XCTAssertEqual(text(a + "X"), "SD/a")
        try FileManager.default.removeItem(atPath: a)
        try e.undo(); try e.undo()
        XCTAssertTrue(exists(a)); XCTAssertTrue(exists(old))
    }
    func testPulledCardIsSkippedByHistoryUndoAndKept() throws {
        let card = try disk("ExFAT"), clip = try file("clip.mp4", in: card.mount), old = try file("old"), e = try engine()
        try rename(e, [old], "X"); try rename(e, [clip], "X")
        card.pull()
        XCTAssertThrowsError(try e.undo())
        let outcome = try e.undo(through: e.history.last!.id)
        XCTAssertEqual(outcome.renamed, 1); XCTAssertEqual(outcome.skipped.map(\.missing), [false])
        XCTAssertTrue(exists(old)); XCTAssertTrue(e.canUndo)
        try card.attach()
        try e.undo(); XCTAssertTrue(exists(clip)); XCTAssertFalse(e.canUndo)
    }
    func testChainedRenameIsNotAbandonedWhenItsNewerStepIsSkipped() throws {
        let a = try file("a"), e = try engine()
        try rename(e, [a], "1"); try rename(e, [a + "1"], "2")
        try append(a + "12")
        let outcome = try e.undo(through: e.history.last!.id)
        XCTAssertEqual(outcome.renamed, 0); XCTAssertEqual(outcome.total, 2)
        XCTAssertEqual(outcome.skipped.map(\.path), [a + "12", a + "1"]); XCTAssertEqual(outcome.skipped.map(\.missing), [false, false])
        XCTAssertTrue(exists(a + "12")); XCTAssertEqual(e.steps.filter(\.applied).count, 2)
    }
    func testChainedRenamesOfADeletedFileAreAllAbandoned() throws {
        let a = try file("a"), other = try file("other"), e = try engine()
        try rename(e, [a, other], "1"); try rename(e, [a + "1"], "2")
        try FileManager.default.removeItem(atPath: a + "12")
        let outcome = try e.undo(through: e.history.last!.id)
        XCTAssertEqual(outcome.renamed, 1); XCTAssertEqual(outcome.skipped.map(\.missing), [true, true])
        XCTAssertTrue(exists(other)); XCTAssertFalse(e.canUndo)
    }
    func testEditedCaseRenameIsReportedOnceAndNeverHidden() throws {
        let a = try file("clip.txt"), e = try engine(), upper = root.appendingPathComponent("CLIP.txt").path
        let other = try file("clip2.txt")
        try e.apply(Planner.plan([Entry(a), Entry(other)], operation: caseOp()))
        try append(upper)
        let outcome = try e.undo()
        XCTAssertEqual(outcome.renamed, 1); XCTAssertEqual(outcome.total, 2)
        XCTAssertEqual(outcome.skipped.map(\.path), [upper]); XCTAssertEqual(outcome.skipped.map(\.missing), [false])
        XCTAssertTrue(try names().contains("CLIP.txt")); XCTAssertEqual(try temporaries(), [])
    }
    func testPassingFailureBetweenUndoHopsNeverHidesTheItem() throws {
        let a = try file("clip.txt"), e = try engine()
        try e.apply(Planner.plan([Entry(a)], operation: caseOp()))
        var calls = 0
        e.beforeRename = { calls += 1; if calls == 2 { throw RenameError("injected") } }
        XCTAssertEqual(try e.undo().renamed, 1)
        XCTAssertTrue(try names().contains("clip.txt")); XCTAssertEqual(try temporaries(), []); XCTAssertFalse(e.canUndo)
    }
    func testItemAlreadyBackAtItsOriginalNameCountsAsRestored() throws {
        let a = try file("a"), e = try engine()
        try rename(e, [a], "X"); try move(a + "X", a)
        XCTAssertEqual(try e.undo(), ApplyOutcome(renamed: 1, total: 1, cancelled: false))
        XCTAssertTrue(exists(a)); XCTAssertFalse(e.canUndo)
    }
    func testJournalFailureStopsUndoInsteadOfSkipping() throws {
        let a = try file("a"), e = try engine()
        try rename(e, [a], "X")
        let folder = journalURL.deletingLastPathComponent().path
        chmod(folder, 0o500); defer { chmod(folder, 0o700) }
        XCTAssertThrowsError(try e.undo(through: e.history[0].id)); XCTAssertTrue(exists(a + "X"))
        chmod(folder, 0o700)
        try e.undo(); XCTAssertTrue(exists(a))
    }
}
