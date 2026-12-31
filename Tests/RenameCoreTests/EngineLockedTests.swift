import XCTest
@testable import RenameCore

/// Finder's Locked checkbox, which dashcams also set on protected clips.
final class EngineLockedTests: VolumeTestCase {
    private func flags(_ path: String) -> UInt32 { var s = stat(); return lstat(path, &s) == 0 ? s.st_flags : .max }
    private func isLocked(_ path: String) -> Bool { flags(path) != .max && flags(path) & UInt32(UF_IMMUTABLE) != 0 }
    private func lock(_ path: String) { XCTAssertEqual(lchflags(path, UInt32(UF_IMMUTABLE)), 0, path) }
    /// Locked files must be unlocked before the test folder can be removed.
    override func tearDownWithError() throws {
        if let root, let items = FileManager.default.enumerator(atPath: root.path) { for case let item as String in items { lchflags(root.appendingPathComponent(item).path, 0) } }
        try super.tearDownWithError()
    }
    private func check(in folder: URL, _ label: String) throws {
        let locked = try file("clip.MP4", in: folder), plain = try file("other.MP4", in: folder)
        lock(locked)
        let e = try Engine(journalURL: root.appendingPathComponent("locked-\(UUID().uuidString)/undo.json"))
        // A plain rename, then a case change, which moves twice.
        XCTAssertEqual(try e.apply(Planner.plan([Entry(locked), Entry(plain)], operation: operation(" E1"))).renamed, 2, label)
        let renamed = folder.appendingPathComponent("clip E1.MP4").path
        XCTAssertEqual(text(renamed), "clip.MP4", label); XCTAssertFalse(isLocked(renamed), "\(label): unlocked for good")
        XCTAssertFalse(isLocked(folder.appendingPathComponent("other E1.MP4").path), label)
        lock(renamed) // Locked again by someone else: the case change and undo unlock it too.
        var op = operation("CLIP"); op.action = .replace; op.search = "clip"
        XCTAssertEqual(try e.apply(Planner.plan([Entry(renamed)], operation: op)).renamed, 1, label)
        XCTAssertTrue(try names(folder).contains("CLIP E1.MP4"), label)
        XCTAssertFalse(isLocked(folder.appendingPathComponent("CLIP E1.MP4").path), label)
        lock(folder.appendingPathComponent("CLIP E1.MP4").path)
        try e.undo(); try e.undo()
        XCTAssertTrue(try names(folder).contains("clip.MP4"), label); XCTAssertFalse(isLocked(locked), "\(label): unlocked after undo")
        XCTAssertEqual(try temporaries(folder), [], label)
    }
    func testLockedFilesAreRenamedAndUnlocked() throws {
        try check(in: root.appendingPathComponent("local"), "local")
        for fs in ["ExFAT", "MS-DOS", "HFS+"] { let card = try disk(fs, "lock"); try check(in: card.mount.appendingPathComponent("DCIM"), fs); card.pull() }
    }
    func testLockedFileOnANetworkShare() throws {
        guard let folder = ProcessInfo.processInfo.environment["BATCH_RENAME_NETWORK_FOLDER"] else { throw XCTSkip("No network folder configured") }
        let share = URL(fileURLWithPath: folder).appendingPathComponent("batch-rename-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: false)
        defer {
            for name in (try? names(share)) ?? [] { lchflags(share.appendingPathComponent(name).path, 0) }
            try? FileManager.default.removeItem(at: share)
        }
        try check(in: share, "network")
    }
    func testLockedFolderAndLink() throws {
        let inner = try file("trip/a.txt"), folder = root.appendingPathComponent("trip").path, link = root.appendingPathComponent("link").path
        XCTAssertEqual(symlink(inner, link), 0)
        lock(folder); lock(link)
        let e = try engine()
        XCTAssertEqual(try e.apply(Planner.plan([Entry(folder), Entry(link)], operation: operation("X"))).renamed, 2)
        XCTAssertFalse(isLocked(folder + "X")); XCTAssertFalse(isLocked(link + "X"))
        XCTAssertEqual(try e.undo().renamed, 2)
        XCTAssertFalse(isLocked(folder)); XCTAssertFalse(isLocked(link))
    }
    func testFailedRenameLeavesTheLock() throws {
        let clip = try file("clip"), e = try engine(), plan = try Planner.plan([Entry(clip)], operation: operation("X"))
        lock(clip)
        e.beforeRename = { try self.file("clipX", contents: "keep") }
        XCTAssertThrowsError(try e.apply(plan))
        XCTAssertTrue(isLocked(clip)); XCTAssertEqual(text(clip + "X"), "keep")
    }
    func testLockedParentFolderIsNamedInTheError() throws {
        let clip = try file("day/clip"), day = root.appendingPathComponent("day").path, e = try engine()
        let plan = try Planner.plan([Entry(clip)], operation: operation("X"))
        lock(day)
        XCTAssertThrowsError(try e.apply(plan)) { XCTAssertEqual($0.localizedDescription, "The folder is locked. Unlock it in Finder with Get Info, then try again: \(day)") }
        XCTAssertTrue(exists(clip)); XCTAssertTrue(isLocked(day))
    }
}
