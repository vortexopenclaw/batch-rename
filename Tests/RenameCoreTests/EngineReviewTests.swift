import XCTest
@testable import RenameCore

/// Regressions from the independent 0.1.5 engine review.
final class EngineReviewTests: VolumeTestCase {
    /// A crash after a FAT placeholder is created but before it is journaled.
    func testCrashBeforeThePlaceholderIsJournaledLeavesNothingBehind() throws {
        var caseOp = operation("CLIP"); caseOp.action = .replace; caseOp.search = "clip"
        for fs in ["ExFAT", "MS-DOS"] {
            let card = try disk(fs)
            for folder in [false, true] {
                // Reservation 1: a plain rename or first hop. 2: the second hop. 3 and 4: the hops of its undo.
                for (op, crash) in [(operation("X"), 1), (operation("X"), 2), (caseOp, 1), (caseOp, 2), (caseOp, 3), (caseOp, 4)] {
                    let label = "\(fs) folder \(folder) case \(op.action == .replace) crash \(crash)"
                    let tag = UUID().uuidString, dcim = card.mount.appendingPathComponent(tag)
                    let item = dcim.appendingPathComponent("clip").path
                    if folder { try file("clip/inside", in: dcim) } else { try file("clip", in: dcim) }
                    let live = root.appendingPathComponent("live-" + tag), crashed = root.appendingPathComponent("crashed-" + tag)
                    var e: Engine? = try Engine(journalURL: live.appendingPathComponent("undo.json"))
                    var count = 0
                    e!.afterReserve = {
                        count += 1
                        guard count == crash else { return }
                        try! FileManager.default.copyItem(at: live, to: crashed)
                        card.pull()
                    }
                    _ = try? e!.apply(Planner.plan([Entry(item)], operation: op))
                    if count < crash { _ = try? e!.undo() }
                    XCTAssertEqual(count, crash, label)
                    e = nil
                    try card.attach()
                    e = try Engine(journalURL: crashed.appendingPathComponent("undo.json"))
                    let left = try names(dcim)
                    XCTAssertEqual(left.count, 1, "\(label): \(left)"); XCTAssertEqual(try temporaries(dcim), [], label)
                    if e!.canUndo { _ = try? e!.undo() }
                    XCTAssertEqual(try names(dcim), ["clip"], label)
                    XCTAssertEqual(folder ? text(item + "/inside") : text(item), folder ? "clip/inside" : "clip", label)
                    e = nil
                }
            }
            card.pull()
        }
    }
    /// Only a placeholder made by the interrupted step is removed, never an empty file of someone else.
    func testEmptyFileOfSomeoneElseSurvivesRecovery() throws {
        for fs in ["ExFAT", "MS-DOS"] {
            let card = try disk(fs, "foreign"), clip = try file("clip", in: card.mount), folder = card.mount.appendingPathComponent("trip").path
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
            let steps = try [step(clip), step(folder)]
            try file("clipX", in: card.mount, contents: ""); try FileManager.default.createDirectory(atPath: folder + "X", withIntermediateDirectories: false)
            try writeJournal(Journal(steps: steps))
            var e: Engine? = try engine()
            XCTAssertFalse(e!.steps.contains(where: \.unresolved), fs)
            XCTAssertTrue([clip, clip + "X", folder, folder + "X"].allSatisfy(exists), fs)
            e = nil; card.pull()
        }
    }

    /// A case change cut off by a pulled card can leave the clip hidden. Its record must outlive
    /// the history limit, or nothing ever returns the clip to a visible name.
    func testHistoryLimitKeepsAnUnresolvedCaseHop() throws {
        for (label, hopDone) in [("first hop pending", false), ("second hop pending", true)] {
            let folder = root.appendingPathComponent("SD \(label)"), clip = try file("clip.MP4", in: folder)
            let temporary = folder.appendingPathComponent(".batch-rename-" + UUID().uuidString).path
            let entry = try Entry(clip), batch = UUID()
            var steps = [Step(source: clip, destination: temporary, identity: entry.identity, parent: entry.parent, batch: batch, done: hopDone)]
            if hopDone { steps.append(Step(source: temporary, destination: folder.appendingPathComponent("clip.mp4").path, identity: entry.identity, parent: entry.parent, batch: batch)) }
            for n in 0..<Engine.maxBatches { steps.append(Step(source: "/nonexistent/\(n)", destination: "/nonexistent/\(n)X", identity: entry.identity, parent: entry.parent, done: true)) }
            try move(clip, temporary); try move(folder.path, folder.path + "-away")
            try writeJournal(Journal(steps: steps))
            var e: Engine? = try engine()
            XCTAssertFalse(e!.steps.isEmpty)
            XCTAssertEqual(try temporaries(URL(fileURLWithPath: folder.path + "-away")).count, 1)
            e = nil
            try move(folder.path + "-away", folder.path)
            e = try engine()
            XCTAssertEqual(try names(folder), ["clip.MP4"], label)
            e = nil
        }
    }

    /// Clears the volume serial of an unpartitioned FAT image, as some cameras format cards.
    private func fatCard(_ name: String, serial: Bool) throws -> Disk {
        let image = root.appendingPathComponent(name + ".dmg"), mount = root.appendingPathComponent("mnt-card")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        guard Disk.hdiutil(["create", "-size", "40m", "-layout", "NONE", "-fs", "MS-DOS FAT16", "-volname", "BRT", "-o", image.path, "-quiet"]) == 0 else { throw XCTSkip("Cannot create a FAT image here") }
        if !serial {
            let h = try FileHandle(forUpdating: image)
            try h.seek(toOffset: 0x36); XCTAssertEqual(try h.read(upToCount: 5), Data("FAT16".utf8))
            try h.seek(toOffset: 0x27); try h.write(contentsOf: Data([0, 0, 0, 0])); try h.close()
        }
        let disk = Disk("FAT16", image: image, mount: mount)
        addTeardownBlock { disk.pull() }
        return disk
    }
    /// A different card in the slot says nothing about files on the one that was renamed.
    func testAnotherCardWithoutUUIDNeverAbandonsARename() throws {
        for serial in [true, false] {
            let mine = try fatCard("mine-\(serial)", serial: serial), other = try fatCard("other-\(serial)", serial: false)
            try mine.attach()
            let clip = try file("clip.mp4", in: mine.mount), journal = root.appendingPathComponent("c-\(serial)/undo.json")
            var e: Engine? = try Engine(journalURL: journal)
            try e!.apply(Planner.plan([Entry(clip)], operation: operation("X")))
            let device = mine.device
            mine.pull(); try other.attach()
            XCTAssertThrowsError(try e!.undo(), "serial \(serial)")
            XCTAssertTrue(e!.canUndo, "serial \(serial)")
            other.pull(); try mine.attach()
            // Without a UUID, a card that returns under another device number is not recognized.
            guard mine.device == device || e!.steps[0].volume != nil else {
                XCTAssertThrowsError(try e!.undo()); XCTAssertTrue(exists(clip + "X")); e = nil; mine.pull(); continue
            }
            if e!.canUndo { try e!.undo() }
            XCTAssertTrue(exists(clip), "serial \(serial)")
            e = nil; mine.pull()
        }
    }

    /// Two cards with one UUID (cloned, or formatted by a camera that always writes the same serial).
    func testCompletedPathsKeepsCardsWithTheSameUUIDApart() throws {
        let one = try disk("ExFAT", "one")
        one.pull()
        let image = root.appendingPathComponent("two.dmg"), mount = root.appendingPathComponent("mnt-two")
        try FileManager.default.copyItem(at: one.image, to: image)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        let two = Disk("ExFAT", image: image, mount: mount)
        addTeardownBlock { two.pull() }
        try one.attach(); try two.attach()
        let uuids = try [one, two].map { try $0.mount.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString }
        guard uuids[0] != nil, uuids[0] == uuids[1], one.device != two.device else { throw XCTSkip("The copies did not mount with one UUID") }
        let clips = try [file("DCIM/a.mp4", in: one.mount), file("DCIM/b.mp4", in: two.mount)]
        let e = try engine()
        try e.apply(Planner.plan(clips.map { try Entry($0) }, operation: operation("X")))
        let completed = e.completedPaths
        XCTAssertEqual(completed.count, 2)
        for (path, identity) in completed { XCTAssertEqual(identity, try Identity.read(path), path) }
        try e.undo(); XCTAssertTrue(clips.allSatisfy(exists))
    }
}
