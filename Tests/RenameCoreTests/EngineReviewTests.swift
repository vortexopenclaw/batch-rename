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
}
