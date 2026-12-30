import XCTest
@testable import RenameCore

/// A reinserted card gets a new device number (findings 2 and 4).
final class EngineReinsertTests: VolumeTestCase {
    /// Pulls the card and reinserts it behind another disk so its device number changes.
    private func reinsert(_ card: Disk, _ label: String) throws {
        let before = card.device
        card.pull()
        for n in 0..<3 {
            _ = try disk("ExFAT", "other-\(label)-\(n)")
            try card.attach()
            if card.device != before { return }
            card.pull()
        }
        throw XCTSkip("The device number did not change")
    }
    func testUndoAndCompletedPathsSurviveReinsertion() throws {
        for fs in ["ExFAT", "MS-DOS", "APFS"] {
            let card = try disk(fs), clip = try file("DCIM/clip.mp4", in: card.mount), top = try file("top.mp4", in: card.mount)
            var op = operation("CLIP"); op.action = .replace; op.search = "clip"
            let journal = root.appendingPathComponent("r-\(fs)/undo.json"), dcim = card.mount.appendingPathComponent("DCIM")
            var e: Engine? = try Engine(journalURL: journal)
            try e!.apply(Planner.plan([Entry(clip), Entry(top)], operation: operation("X")))
            try e!.apply(Planner.plan([Entry(dcim.appendingPathComponent("clipX.mp4").path)], operation: op)) // A case change.
            try reinsert(card, fs)
            for relaunch in [false, true] {
                if relaunch { e = nil; e = try Engine(journalURL: journal) }
                let completed = e!.completedPaths
                XCTAssertEqual(completed.count, 2, fs)
                for (path, identity) in completed { XCTAssertEqual(identity, try Identity.read(path), "\(fs) \(path)") }
            }
            try e!.undo(); try e!.undo()
            XCTAssertEqual(try names(dcim), ["clip.mp4"], fs); XCTAssertTrue(exists(top), fs); XCTAssertFalse(e!.canUndo, fs)
            e = nil; card.pull()
        }
    }
    func testInterruptedStepsResolveAfterReinsertion() throws {
        for fs in ["ExFAT", "MS-DOS", "APFS"] {
            for undoing in [false, true] {
                let card = try disk(fs, "crash-\(undoing)"), clip = try file("DCIM/clip.mp4", in: card.mount)
                let live = root.appendingPathComponent("live-\(fs)-\(undoing)"), crashed = root.appendingPathComponent("crashed-\(fs)-\(undoing)")
                var e: Engine? = try Engine(journalURL: live.appendingPathComponent("undo.json"))
                let plan = try Planner.plan([Entry(clip)], operation: operation("X"))
                if undoing { try e!.apply(plan) }
                // The journal exactly as a crash after the rename, before its completion record, leaves it.
                e!.afterRename = { try! FileManager.default.copyItem(at: live, to: crashed) }
                if undoing { try e!.undo() } else { try e!.apply(plan) }
                e = nil
                card.pull()
                let journal = crashed.appendingPathComponent("undo.json")
                e = try Engine(journalURL: journal); XCTAssertFalse(e!.canUndo, fs)
                e = nil
                try reinsert(card, "\(fs)-\(undoing)")
                e = try Engine(journalURL: journal)
                XCTAssertEqual(e!.canUndo, !undoing, "\(fs) undoing \(undoing)")
                if !undoing { try e!.undo() }
                XCTAssertTrue(exists(clip), fs)
                e = nil; card.pull()
            }
        }
    }
    func testAnotherVolumeWithTheSameDeviceNumberIsNotTouched() throws {
        // The stored volume differs although path, device, and inode agree: never act on a guess.
        let a = try file("a")
        var pending = try step(a), finished = try step(try file("b"), done: true)
        pending.volume = UUID().uuidString; finished.volume = pending.volume
        try move(finished.source, finished.destination)
        try writeJournal(Journal(steps: [finished, pending]))
        let e = try engine()
        XCTAssertEqual(e.steps.filter(\.unresolved).map(\.source), [a])
        XCTAssertThrowsError(try e.undo())
        XCTAssertTrue(exists(a)); XCTAssertTrue(exists(finished.destination)); XCTAssertTrue(e.canUndo)
    }
    func testVolumeIsStoredOptionallyAndOldStepsFallBackToTheDevice() throws {
        let a = try file("a")
        var e: Engine? = try engine()
        try e!.apply(Planner.plan([Entry(a)], operation: operation("X")))
        XCTAssertEqual(e!.steps.first?.volume, try root.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        e = nil
        var saved = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalURL))
        XCTAssertEqual(saved.version, 1)
        saved.steps[0].volume = nil
        try writeJournal(saved)
        e = try engine()
        XCTAssertEqual(e!.completedPaths[a + "X"], try Identity.read(a + "X"))
        try e!.undo(); XCTAssertTrue(exists(a))
    }
}
