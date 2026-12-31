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
                for (path, identity) in completed { XCTAssertTrue(try Identity.read(path).sameLocation(identity), "\(fs) \(path)") }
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
    /// macOS 15 gives a file just copied to a card a temporary inode, replaced at the next mount.
    func testFreshCopyKeepsItsRecordWhenItsTemporaryInodeIsReplaced() throws {
        let temporary = UInt64.max - 1
        for fs in ["ExFAT", "MS-DOS"] {
            let card = try disk(fs, "fresh"), paths = try ["undo", "pending", "edited"].map { try file($0, in: card.mount) }
            var steps = try paths.map { try step($0, done: true) }
            for i in steps.indices { steps[i].identity = steps[i].identity.withInode(temporary - UInt64(i)); try move(steps[i].source, steps[i].destination) }
            steps[1].done = false
            try append(steps[2].destination)
            try writeJournal(Journal(steps: steps))
            var e: Engine? = try engine()
            XCTAssertEqual(e!.steps.filter(\.unresolved).count, 0, fs)
            XCTAssertEqual(try Identity.read(steps[0].destination).sameLocation(steps[0].identity), true, fs)
            for _ in 0..<3 { _ = try? e!.undo(through: e!.history.last!.id) }
            XCTAssertTrue(exists(paths[0]), fs); XCTAssertTrue(exists(paths[1]), fs)
            XCTAssertFalse(exists(paths[2]), "\(fs): other content is never taken for the recorded file")
            e = nil; card.pull()
        }
    }
    /// macOS 15 gives a FAT card a new random UUID at every mount and can move a renamed file's
    /// modification time by seconds. The folder and file details still identify it.
    func testFATCardWithARandomUUIDIsRecognizedByItsContents() throws {
        let card = try disk("MS-DOS", "random")
        let paths = try ["DCIM/undo.mp4", "top.mp4", "DCIM/edited.mp4", "gone.mp4"].map { try file($0, in: card.mount) }
        var steps = try paths.map { try step($0, done: true) }
        for i in steps.indices {
            steps[i].volume = "33199574-3BC8-4CE9-8EC9-1A5CB7987ADE"
            steps[i].identity = steps[i].identity.onDevice(12345).withModified(steps[i].identity.modified - 4); steps[i].parent = steps[i].parent.onDevice(12345)
            try move(steps[i].source, steps[i].destination)
        }
        try append(steps[2].destination); unlink(steps[3].destination)
        try writeJournal(Journal(steps: steps))
        var e: Engine? = try engine()
        let device = card.device
        XCTAssertTrue(e!.completedPaths.values.allSatisfy { $0.device == device })
        for id in steps.reversed().map(\.batch) { _ = try? e!.undo(through: id) }
        XCTAssertTrue(exists(paths[0])); XCTAssertTrue(exists(paths[1])); XCTAssertFalse(exists(paths[2]), "Edited")
        XCTAssertEqual(e!.steps.first { $0.source == paths[3] }?.abandoned, nil, "An unconfirmed card does not prove a deletion")
        e = nil; card.pull()
    }
    func testRandomFATUUIDsProveNothing() {
        let random = "33199574-3BC8-4CE9-8EC9-1A5CB7987ADE", other = "50273B5D-1157-4586-80C7-1745259F24A6"
        let derived = "01814969-74AC-3156-95AC-2BB9C8823041", another = "8D19BDB0-0238-3A2F-974F-F407C345E635"
        for fat in [true, false] {
            XCTAssertEqual(SameDisk(stored: random, now: random, msdos: fat), .yes)
            XCTAssertEqual(SameDisk(stored: derived, now: another, msdos: fat), .no)
            XCTAssertEqual(SameDisk(stored: derived, now: nil, msdos: fat), .no)
            XCTAssertEqual(SameDisk(stored: random, now: other, msdos: fat), fat ? .unknown : .no)
            XCTAssertEqual(SameDisk(stored: derived, now: random, msdos: fat), fat ? .unknown : .no)
        }
    }
    func testOnlyOneTemporaryInodeWithEqualDetailsMatches() throws {
        let id = try Identity.read(file("a")), other = try Identity.read(file("b", contents: "other"))
        let a = id.withInode(.max - 1)
        XCTAssertTrue(a.sameLocation(id)); XCTAssertTrue(id.sameLocation(a)); XCTAssertTrue(a.unchanged(id, looseTimes: false))
        XCTAssertFalse(a.sameLocation(id.withInode(.max - 2)), "Two temporary inodes in one mount are two files")
        XCTAssertFalse(id.sameLocation(id.withInode(id.inode + 1)))
        XCTAssertFalse(a.sameLocation(other))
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
