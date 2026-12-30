import XCTest
@testable import RenameCore

/// A clip that is still being written while it is renamed (finding 3).
final class EngineLiveFileTests: VolumeTestCase {
    private func caseChange() -> RenameOperation { var op = operation("mp4"); op.action = .replace; op.search = "MP4"; op.scope = .ext; return op }

    func testAppendDuringRenameSucceedsAndCanBeUndone() throws {
        for base in [root!, try disk("ExFAT").mount] {
            let a = try file("DCIM/clip.MP4", in: base), journal = root.appendingPathComponent("j-\(UUID().uuidString)/undo.json")
            var e: Engine? = try Engine(journalURL: journal)
            e!.afterRename = { try! self.append(base.appendingPathComponent("DCIM/clipX.MP4").path) }
            try e!.apply(Planner.plan([Entry(a)], operation: operation("X")))
            e = nil
            e = try Engine(journalURL: journal)
            try e!.undo()
            XCTAssertEqual(text(a), "DCIM/clip.MP4 more")
            e = nil
        }
    }
    func testAppendBetweenCaseHopsCompletesAndCanBeUndone() throws {
        for base in [root!, try disk("ExFAT").mount] {
            let folder = base.appendingPathComponent("DCIM"), a = try file("clip.MP4", in: folder)
            let journal = root.appendingPathComponent("j-\(UUID().uuidString)/undo.json")
            var e: Engine? = try Engine(journalURL: journal)
            let grow = { for name in try! self.temporaries(folder) { try! self.append(folder.appendingPathComponent(name).path) } }
            e!.afterRename = grow
            try e!.apply(Planner.plan([Entry(a)], operation: caseChange()))
            XCTAssertEqual(try names(folder), ["clip.mp4"])
            e = nil
            e = try Engine(journalURL: journal)
            e!.afterRename = grow // The writer appends between the hops of the undo as well.
            try e!.undo()
            XCTAssertEqual(try names(folder), ["clip.MP4"])
            XCTAssertEqual(text(a), "clip.MP4 more more"); XCTAssertFalse(e!.canUndo)
            e = nil
        }
    }
    func testFailedSecondHopRollsBackAGrowingClip() throws {
        let folder = root.appendingPathComponent("DCIM"), a = try file("clip.MP4", in: folder)
        let e = try engine()
        var calls = 0
        e.beforeRename = {
            calls += 1
            guard calls == 2 else { return }
            for name in try self.temporaries(folder) { try self.append(folder.appendingPathComponent(name).path) }
            throw RenameError("injected")
        }
        XCTAssertThrowsError(try e.apply(Planner.plan([Entry(a)], operation: caseChange())))
        XCTAssertEqual(try names(folder), ["clip.MP4"]); XCTAssertFalse(e.canUndo)
    }
    func testLaunchRecoversGrownClipLeftUnderItsTemporaryName() throws {
        for poisoned in [false, true] {
            let folder = root.appendingPathComponent("DCIM-\(poisoned)"), a = try file("clip.MP4", in: folder)
            let temporary = folder.appendingPathComponent(".batch-rename-" + UUID().uuidString).path
            var s = try step(a, done: !poisoned); s.destination = temporary
            try move(a, temporary); try append(temporary)
            try writeJournal(Journal(steps: [s], recoveryRequired: poisoned ? "Identity changed during rename" : nil))
            let e = try engine()
            XCTAssertEqual(try names(folder), ["clip.MP4"], "poisoned \(poisoned)"); XCTAssertFalse(e.canUndo)
        }
    }
    /// The unhooked race: a writer appends as soon as the old name disappears.
    func testWriterRaceNeverHidesTheClip() throws {
        for t in 0..<15 {
            let folder = root.appendingPathComponent("race-\(t)"), a = try file("clip.MP4", in: folder), path = a
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: a)); try handle.seekToEnd()
            let journal = root.appendingPathComponent("race-j-\(t)/undo.json")
            var e: Engine? = try Engine(journalURL: journal)
            let ready = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
            Thread {
                ready.signal()
                let end = Date().addingTimeInterval(2)
                while Date() < end { if (try? directoryNames(folder.path).contains("clip.MP4")) != true { break } }
                handle.write(Data(" more".utf8)); finished.signal()
            }.start()
            ready.wait()
            try? e!.apply(Planner.plan([Entry(path)], operation: caseChange()))
            finished.wait(); e = nil
            XCTAssertNoThrow(e = try Engine(journalURL: journal))
            XCTAssertEqual(try temporaries(folder), [], "trial \(t)")
        }
    }
    func testDoneRecordsFromOlderLogsStillDecode() throws {
        let id = UUID()
        guard case .done(let decoded, let identity) = try JSONDecoder().decode(LogRecord.self, from: Data("{\"done\":{\"_0\":\"\(id.uuidString)\"}}".utf8)) else { return XCTFail("record") }
        XCTAssertEqual(decoded, id); XCTAssertNil(identity)
    }
}
