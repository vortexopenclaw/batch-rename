import XCTest
@testable import RenameCore

/// Runs against a real mounted share when BATCH_RENAME_NETWORK_FOLDER names an existing writable folder on it.
/// Creates and removes only its own subfolder.
final class NetworkShareTests: ScratchTestCase {
    private var share: URL!
    override func setUpWithError() throws {
        try super.setUpWithError()
        guard let folder = ProcessInfo.processInfo.environment["BATCH_RENAME_NETWORK_FOLDER"] else { throw XCTSkip("No network folder configured") }
        share = URL(fileURLWithPath: folder).appendingPathComponent("batch-rename-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws {
        if let share { try FileManager.default.removeItem(at: share) }
        try super.tearDownWithError()
    }
    private func plan(_ paths: [String], _ names: [String]) throws -> [PlanItem] {
        let result = Planner.plan(proposals: try zip(paths, names).map { Proposal(entry: try Entry($0), name: $1) })
        XCTAssertEqual(result.problems, [:])
        return result.items
    }
    func testRenameUndoAndReopen() throws {
        let paths = try ["a.txt", "Ünï côdé.mp4", "clip.MP4"].map { try file($0, in: share) }
        let engine = try engine()
        XCTAssertEqual(try engine.apply(plan(paths, ["N 1.txt", "N 2.mp4", "clip.mp4"])).renamed, 3)
        XCTAssertEqual(Set(try names(share)), ["N 1.txt", "N 2.mp4", "clip.mp4"])
        XCTAssertEqual(try engine.undo().renamed, 3)
        XCTAssertEqual(Set(try names(share).map(\.precomposedStringWithCanonicalMapping)), ["a.txt", "Ünï côdé.mp4", "clip.MP4"])
    }
    func testFolderWithContents() throws {
        let inner = try file("trip/x.txt", in: share)
        let engine = try engine()
        XCTAssertEqual(try engine.apply(plan([inner, share.appendingPathComponent("trip").path], ["y.txt", "Trip 1"])).renamed, 2)
        XCTAssertTrue(exists(share.appendingPathComponent("Trip 1/y.txt").path))
        XCTAssertEqual(try engine.undo().renamed, 2)
        XCTAssertTrue(exists(inner))
    }
    func testEmptyFile() throws {
        let path = try file("empty.txt", in: share, contents: "")
        let engine = try engine()
        XCTAssertEqual(try engine.apply(plan([path], ["still empty.txt"])).renamed, 1)
        XCTAssertEqual(try engine.undo().renamed, 1)
        XCTAssertTrue(exists(path))
    }
    func testOccupiedNameIsNeverReplaced() throws {
        let path = try file("a.txt", in: share), engine = try engine()
        let items = try plan([path], ["b.txt"])
        try file("b.txt", in: share, contents: "keep")
        XCTAssertThrowsError(try engine.apply(items))
        XCTAssertEqual(try String(contentsOfFile: share.appendingPathComponent("b.txt").path, encoding: .utf8), "keep")
        XCTAssertTrue(exists(path))
    }
    func testManyFiles() throws {
        let paths = try (1...100).map { try file("shot \($0).png", in: share) }
        let engine = try engine(), start = Date()
        XCTAssertEqual(try engine.apply(plan(paths, (1...100).map { "N \($0).png" })).renamed, 100)
        print("NETWORK 100 renames", Date().timeIntervalSince(start))
        XCTAssertEqual(try engine.undo().renamed, 100)
    }
    func testServerTimeCorrectionIsNotAnEditButANewSizeIs() throws {
        let paths = try ["a.txt", "b.txt"].map { try file($0, in: share) }
        let engine = try engine(); _ = try engine.apply(plan(paths, ["x.txt", "y.txt"]))
        let later = timeval(tv_sec: time(nil) + 60, tv_usec: 0)
        var times = [later, later]
        XCTAssertEqual(utimes(share.appendingPathComponent("x.txt").path, &times), 0)
        try Data("longer content".utf8).write(to: share.appendingPathComponent("y.txt"), options: [])
        let outcome = try engine.undo()
        XCTAssertEqual(outcome.renamed, 1); XCTAssertEqual(outcome.skipped.count, 1)
        XCTAssertTrue(exists(paths[0]))
    }
    /// Reconnecting a share gives it a new device number.
    func testUndoAfterReconnect() throws {
        let path = try file("a.txt", in: share)
        var engine: Engine? = try self.engine()
        _ = try engine!.apply(plan([path], ["b.txt"]))
        let volume = try XCTUnwrap(engine!.steps[0].volume, "A share needs an identity that survives reconnecting")
        XCTAssertFalse(volume.contains("@"), "No account name in the journal")
        engine = nil
        var journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalURL))
        journal.steps[0].identity = journal.steps[0].identity.onDevice(12345)
        journal.steps[0].parent = journal.steps[0].parent.onDevice(12345)
        try writeJournal(journal)
        engine = try self.engine()
        XCTAssertEqual(engine!.completedPaths.values.first?.device, try Identity.read(share.path).device)
        XCTAssertEqual(try engine!.undo().renamed, 1)
        XCTAssertTrue(exists(path))
    }
}
