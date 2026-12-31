import XCTest
@testable import RenameCore

/// Disk images that can be pulled and reinserted like an SD card.
class VolumeTestCase: ScratchTestCase {
    final class Disk {
        let fs: String, image: URL, mount: URL
        private(set) var attached = false
        init(_ fs: String, image: URL, mount: URL) { self.fs = fs; self.image = image; self.mount = mount }
        @discardableResult static func hdiutil(_ arguments: [String]) -> Int32 {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil"); p.arguments = arguments
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return -1 }
            p.waitUntilExit(); return p.terminationStatus
        }
        func attach() throws {
            guard !attached else { return }
            for _ in 0..<5 {
                if Disk.hdiutil(["attach", image.path, "-nobrowse", "-mountpoint", mount.path, "-quiet"]) == 0 { attached = true; return }
                usleep(500_000)
            }
            throw XCTSkip("Cannot attach a \(fs) disk image here")
        }
        /// Forced, like pulling the card.
        func pull() {
            guard attached else { return }
            // A busy machine can unmount the disk but fail to eject it. The mount folder no longer names it then.
            let node = VolumeFacts(mount.path).source
            for _ in 0..<20 {
                let unmounted = node.hasPrefix("/dev/disk") && VolumeFacts(mount.path).source != node
                if Disk.hdiutil(["detach", unmounted ? node : mount.path, "-force", "-quiet"]) == 0 { attached = false; return }
                usleep(500_000)
            }
            XCTFail("Cannot detach \(mount.path)")
        }
        var device: Int32 { (try? Identity.read(mount.path).device) ?? -1 }
    }
    func disk(_ fs: String, _ name: String = "card", size: String = "40m") throws -> Disk {
        let tag = name + "-" + fs.replacingOccurrences(of: "+", with: "")
        let disk = Disk(fs, image: root.appendingPathComponent(tag + ".dmg"), mount: root.appendingPathComponent("mnt-" + tag))
        try FileManager.default.createDirectory(at: disk.mount, withIntermediateDirectories: true)
        guard Disk.hdiutil(["create", "-size", size, "-fs", fs, "-volname", "BRT", "-o", disk.image.path, "-quiet"]) == 0 else { throw XCTSkip("Cannot create a \(fs) disk image here") }
        addTeardownBlock { disk.pull() }
        try disk.attach()
        return disk
    }
    var logURL: URL { URL(fileURLWithPath: journalURL.path + ".log") }
    func writeLog(_ records: [LogRecord]) throws {
        var data = Data()
        for record in [LogRecord.begin(UUID())] + records { data += try JSONEncoder().encode(record); data += Data("\n".utf8) }
        try FileManager.default.createDirectory(at: journalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: logURL)
    }
    func step(_ path: String, _ suffix: String = "X", done: Bool = false) throws -> Step {
        let entry = try Entry(path)
        return Step(source: path, destination: path + suffix, identity: entry.identity, parent: entry.parent, done: done)
    }
    func move(_ a: String, _ b: String) throws { try FileManager.default.moveItem(atPath: a, toPath: b) }
    func append(_ path: String, _ text: String = " more") throws {
        let h = try FileHandle(forWritingTo: URL(fileURLWithPath: path)); try h.seekToEnd(); try h.write(contentsOf: Data(text.utf8)); try h.close()
    }
    func text(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
    func temporaries(_ directory: URL? = nil) throws -> [String] { try names(directory).filter { $0.hasPrefix(".batch-rename-") } }
}

/// One interrupted rename must never disable the app (findings 1, 2, 6).
final class EngineRecoveryTests: VolumeTestCase {
    func testMissingFileOfInterruptedStepNeverBlocksTheApp() throws {
        for undoing in [false, true] {
            let gone = try file("gone-\(undoing)"), other = try file("other-\(undoing)")
            try writeJournal(Journal(steps: [step(gone, done: undoing)], undoing: undoing))
            try FileManager.default.removeItem(atPath: gone)
            var e: Engine? = try engine()
            XCTAssertFalse(e!.canUndo); XCTAssertTrue(e!.completedPaths.isEmpty)
            XCTAssertFalse(e!.history.contains(where: \.applied))
            try e!.apply(Planner.plan([Entry(other)], operation: operation("X")))
            XCTAssertTrue(exists(other + "X"))
            e = nil
            e = try engine()
            XCTAssertEqual(e!.steps.filter { $0.source == gone }.count, 1, "Kept so it can still resolve")
            try e!.undo()
            XCTAssertTrue(exists(other)); XCTAssertFalse(e!.canUndo)
            e = nil
            try FileManager.default.removeItem(at: journalURL)
        }
    }
    func testUnavailableFolderIsRetriedInTheSameSession() throws {
        let clip = try file("SD/clip"), other = try file("other")
        let folder = root.appendingPathComponent("SD").path
        try writeJournal(Journal(steps: [step(clip)]))
        try move(clip, clip + "X"); try move(folder, folder + "-away")
        let e = try engine()
        XCTAssertFalse(e.canUndo)
        try move(folder + "-away", folder)
        try e.apply(Planner.plan([Entry(other)], operation: operation("X")))
        XCTAssertNotNil(e.completedPaths[clip + "X"])
        try e.undo(); try e.undo()
        XCTAssertTrue(exists(clip)); XCTAssertTrue(exists(other))
    }
    func testUnresolvedUndoResolvesItsOwnStepAfterNewerWork() throws {
        let clip = try file("SD/clip"), other = try file("other")
        let folder = root.appendingPathComponent("SD").path
        try writeJournal(Journal(steps: [step(clip, done: true)], undoing: true)) // The undo had already moved it back.
        try move(folder, folder + "-away")
        var e: Engine? = try engine()
        try e!.apply(Planner.plan([Entry(other)], operation: operation("X")))
        e = nil
        try move(folder + "-away", folder)
        e = try engine()
        XCTAssertEqual(Set(e!.completedPaths.keys), [other + "X"])
        try e!.undo()
        XCTAssertTrue(exists(other)); XCTAssertTrue(exists(clip)); XCTAssertFalse(e!.canUndo)
    }
    func testPoisonedJournalsFromOlderVersionsHeal() throws {
        for (undoing, moved, log) in [(false, true, false), (false, false, false), (true, true, false), (true, false, false), (false, true, true), (true, false, true)] {
            let label = "undoing \(undoing) moved \(moved) log \(log)"
            let a = try file("a-\(UUID().uuidString)"), s = try step(a, done: undoing)
            if moved { try move(a, a + "X") }
            if log {
                try writeJournal(Journal(steps: undoing ? [s] : []))
                try writeLog((undoing ? [.undoing(true)] : [.intent(s)]) + [.recovery("Identity changed during rename")])
            } else { try writeJournal(Journal(steps: [s], undoing: undoing, recoveryRequired: "Identity changed during rename")) }
            var e: Engine? = try engine()
            XCTAssertEqual(e!.canUndo, moved, label)
            e = nil
            let saved = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalURL))
            XCTAssertNil(saved.recoveryRequired, label); XCTAssertFalse(saved.undoing, label)
            e = try engine()
            if moved { try e!.undo() }
            XCTAssertEqual(text(a), URL(fileURLWithPath: a).lastPathComponent, label)
            e = nil
            try FileManager.default.removeItem(at: journalURL)
        }
    }
    func testCrashBetweenUndoneAndUndoingFalse() throws {
        let a = try file("a"), b = try file("b")
        let older = try step(a, done: true), newer = try step(b, done: true)
        try writeJournal(Journal(steps: [older, newer]))
        try writeLog([.undoing(true), .undone(newer.id)])
        try FileManager.default.removeItem(atPath: a) // Its renamed file was deleted since.
        let e = try engine()
        XCTAssertTrue(e.steps.contains { $0.id == older.id && $0.done && !$0.undone })
        XCTAssertTrue(e.canUndo)
    }
    func testObservedSubstitutionLeavesTheAppUsableInTheSameSession() throws {
        for undo in [false, true] {
            let a = try file("sub-\(undo)"), other = try file("other-\(undo)")
            let journal = root.appendingPathComponent("s-\(undo)/undo.json")
            var e: Engine? = try Engine(journalURL: journal)
            let plan = try Planner.plan([Entry(a)], operation: operation("X"))
            if undo { try e!.apply(plan) }
            let from = undo ? a + "X" : a, to = undo ? a : a + "X"
            e!.beforeRename = { try self.move(from, from + "-original"); try Data("substitute".utf8).write(to: URL(fileURLWithPath: from)) }
            if undo { XCTAssertThrowsError(try e!.undo()) } else { XCTAssertThrowsError(try e!.apply(plan)) }
            e!.beforeRename = nil
            XCTAssertFalse(e!.canUndo)
            try e!.apply(Planner.plan([Entry(other)], operation: operation("X")))
            e = nil
            e = try Engine(journalURL: journal)
            try e!.undo()
            XCTAssertTrue(exists(other))
            XCTAssertEqual(text(to), "substitute"); XCTAssertTrue(exists(from + "-original"))
        }
    }
    func testPulledCardAtThePostCheckHeals() throws {
        for fs in ["ExFAT", "MS-DOS", "APFS"] {
            for undo in [false, true] {
                let card = try disk(fs, "pull-\(undo)")
                let clip = try file("DCIM/clip.mp4", in: card.mount, contents: "clip"), local = try file("local-\(fs)-\(undo).txt")
                let renamed = card.mount.appendingPathComponent("DCIM/clipX.mp4").path
                let journal = root.appendingPathComponent("p-\(fs)-\(undo)/undo.json")
                var e: Engine? = try Engine(journalURL: journal)
                let plan = try Planner.plan([Entry(clip)], operation: operation("X"))
                if undo { try e!.apply(plan) }
                e!.afterRename = { card.pull() }
                if undo { XCTAssertThrowsError(try e!.undo(), fs) } else { XCTAssertThrowsError(try e!.apply(plan), fs) }
                e!.afterRename = nil
                XCTAssertFalse(e!.canUndo, fs)
                // Same session, card still out.
                try e!.apply(Planner.plan([Entry(local)], operation: operation("X")))
                e = nil
                e = try Engine(journalURL: journal)
                try e!.undo(); XCTAssertTrue(exists(local), fs)
                e = nil
                // Card back: the journal agrees with whichever name survived the pull.
                try card.attach()
                e = try Engine(journalURL: journal)
                XCTAssertNotEqual(exists(clip), exists(renamed), fs)
                XCTAssertEqual(text(exists(clip) ? clip : renamed), "clip", fs)
                XCTAssertEqual(e!.canUndo, exists(renamed), fs)
                if e!.canUndo { try e!.undo() }
                XCTAssertEqual(text(clip), "clip", fs)
                e = nil; card.pull()
            }
        }
    }
    func testCardPulledMidBatchHeals() throws {
        for fs in ["ExFAT", "APFS"] {
            let card = try disk(fs, "batch")
            let clips = try (0..<30).map { try file("DCIM/c\($0).mp4", in: card.mount) }
            let journal = root.appendingPathComponent("b-\(fs)/undo.json"), dcim = card.mount.appendingPathComponent("DCIM")
            var e: Engine? = try Engine(journalURL: journal)
            var count = 0
            e!.beforeRename = { count += 1; if count == 12 { card.pull() } }
            XCTAssertThrowsError(try e!.apply(Planner.plan(clips.map { try Entry($0) }, operation: operation("X"))))
            e = nil
            XCTAssertNoThrow(try Engine(journalURL: journal), fs)
            try card.attach()
            e = try Engine(journalURL: journal)
            let left = try names(dcim).filter { !$0.hasPrefix(".") }
            XCTAssertEqual(left.count, 30, "\(fs): no clip lost and no placeholder left \(left)")
            XCTAssertEqual(e!.completedPaths.count, left.filter { $0.hasSuffix("X.mp4") }.count, fs)
            try e!.undo()
            XCTAssertTrue(clips.allSatisfy(exists), fs)
            e = nil; card.pull()
        }
    }
}
