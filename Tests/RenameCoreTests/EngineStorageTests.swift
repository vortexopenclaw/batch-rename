import XCTest
@testable import RenameCore

/// Undo storage on a full or read-only disk (findings 7 and 8).
final class EngineStorageTests: VolumeTestCase {
    /// Takes every free byte and returns the files to delete again.
    private func fill(_ disk: Disk) -> [String] {
        var made: [String] = []
        let buffer = [UInt8](repeating: 1, count: 1 << 16)
        for k in 0..<60 {
            let path = disk.mount.path + "/fill\(k)", fd = open(path, O_CREAT | O_WRONLY | O_APPEND, 0o644)
            guard fd >= 0 else { break }
            made.append(path)
            var chunk = buffer.count
            while chunk > 0 { if write(fd, buffer, chunk) <= 0 { chunk /= 2 } }
            fsync(fd); close(fd)
        }
        return made
    }
    func testLogKeepsItsHeaderAfterTheDiskWasFull() throws {
        for fs in ["ExFAT", "HFS+"] {
            let card = try disk(fs), a = try file("a-\(fs)"), b = try file("b-\(fs)")
            let folder = card.mount.appendingPathComponent("j"), crashed = root.appendingPathComponent("crashed-\(fs)")
            var e: Engine? = try Engine(journalURL: folder.appendingPathComponent("undo.json"))
            let filler = fill(card)
            // macOS 15 can still fit a small log on a full exFAT disk.
            if (try? e!.apply(Planner.plan([Entry(a)], operation: operation("X")))) != nil { XCTAssertTrue(exists(a + "X"), fs); e = nil; card.pull(); continue }
            XCTAssertTrue(exists(a), fs)
            filler.forEach { unlink($0) }
            e!.afterRename = { try! FileManager.default.copyItem(at: folder, to: crashed) }
            try e!.apply(Planner.plan([Entry(b)], operation: operation("X")))
            e = nil
            let recovered = try Engine(journalURL: crashed.appendingPathComponent("undo.json"))
            XCTAssertTrue(recovered.canUndo, fs)
            try recovered.undo(); XCTAssertTrue(exists(b), fs)
            card.pull()
        }
    }
    func testHealthyJournalOnAFullDiskStillLaunches() throws {
        let card = try disk("HFS+"), a = try file("a"), journal = card.mount.appendingPathComponent("j/undo.json")
        var e: Engine? = try Engine(journalURL: journal)
        try e!.apply(Planner.plan([Entry(a)], operation: operation("X")))
        e = nil
        let filler = fill(card)
        e = try Engine(journalURL: journal)
        XCTAssertTrue(e!.canUndo)
        XCTAssertThrowsError(try e!.undo()); XCTAssertTrue(exists(a + "X"))
        filler.forEach { unlink($0) }
        try e!.undo(); XCTAssertTrue(exists(a))
        e = nil
    }
    func testHealthyJournalIsNotRewrittenAtLaunch() throws {
        let a = try file("a")
        var e: Engine? = try engine()
        try e!.apply(Planner.plan([Entry(a)], operation: operation("X")))
        e = nil
        let before = try Identity.read(journalURL.path)
        e = try engine()
        XCTAssertEqual(try Identity.read(journalURL.path), before)
    }
    func testFailedCompactionAtLaunchLosesNothing() throws {
        let a = try file("a"), b = try file("b"), other = try file("other"), folder = journalURL.deletingLastPathComponent().path
        let done = try step(a), pending = try step(b)
        try writeJournal(Journal()); try writeLog([.intent(done), .done(done.id), .intent(pending)])
        try move(a, a + "X"); try move(b, b + "X")
        FileManager.default.createFile(atPath: journalURL.path + ".lock", contents: nil)
        chmod(folder, 0o500); defer { chmod(folder, 0o700) }
        var e: Engine? = try engine()
        XCTAssertTrue(e!.canUndo); XCTAssertNotNil(e!.completedPaths[a + "X"])
        // Nothing is renamed that could not be recorded.
        let plan = try Planner.plan([Entry(other)], operation: operation("X"))
        XCTAssertThrowsError(try e!.apply(plan)); XCTAssertThrowsError(try e!.undo())
        XCTAssertTrue(exists(other)); XCTAssertTrue(exists(a + "X"))
        chmod(folder, 0o700)
        try e!.apply(plan)
        e = nil
        e = try engine()
        XCTAssertEqual(Set(e!.completedPaths.keys), [a + "X", b + "X", other + "X"])
        try e!.undo(); while e!.canUndo { try e!.undo() }
        XCTAssertTrue(exists(a) && exists(b) && exists(other))
    }
    func testHeaderlessLogFromAFullDiskIsReplayed() throws {
        // 0.1.4 could leave this after its disk had been full.
        let a = try file("a"), s = try step(a)
        try writeJournal(Journal())
        var data = Data()
        for record in [LogRecord.intent(s), .done(s.id)] { data += try JSONEncoder().encode(record) + Data("\n".utf8) }
        try data.write(to: logURL); try move(a, a + "X")
        let e = try engine()
        try e.undo(); XCTAssertTrue(exists(a))
    }
}
