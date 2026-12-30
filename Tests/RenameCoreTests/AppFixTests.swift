#if DIRECT_UI_TESTS
import XCTest
import AppKit
import Combine
import RenameCore

/// Regressions for the 0.1.5 app-layer fixes, driven through the real `Model` and table coordinator.
final class AppFixTests: ScratchTestCase {
    private let front = "2026_1024_222430_004409F.MP4", rear = "2026_1024_222430_004409R.MP4"
    private func url(_ path: String) -> URL { URL(fileURLWithPath: path) }
    private func append(_ text: String, to path: String) throws {
        let handle = try FileHandle(forWritingTo: url(path))
        try handle.seekToEnd(); try handle.write(contentsOf: Data(text.utf8)); try handle.close()
    }
    @MainActor private func row(_ model: Model, _ original: String) throws -> Row {
        try XCTUnwrap(model.rows.first { $0.original == original }, "\(original) is not listed: \(model.rows.map(\.original))")
    }
    @MainActor private func model(_ paths: [String], text: String = "X", folders: Bool = false, companions: Bool = false) async throws -> Model {
        let model = makeModel(journalURL)
        model.folders = folders; model.companions = companions; try await waitForIdle(model)
        model.operation.text = text
        model.add(paths.map(url)); try await waitForIdle(model)
        return model
    }
    /// Renames `count` items, then cancels.
    @MainActor private func apply(_ model: Model, cancelAfter count: Int) async throws {
        var moves = 0
        model.beforeMoveForTesting = { _ in
            moves += 1
            if moves == count { DispatchQueue.main.sync { MainActor.assumeIsolated { model.cancel() } } }
        }
        model.apply(); try await waitForIdle(model)
        model.beforeMoveForTesting = nil
    }
    @MainActor private func remove(_ model: Model, _ originals: String...) async throws {
        model.selection = Set(model.rows.filter { originals.contains($0.original) }.map(\.id))
        XCTAssertEqual(model.selection.count, originals.count)
        model.removeSelected(); try await waitForIdle(model)
    }

    // MARK: 1. Typed names follow a renamed or restored parent folder

    @MainActor func testTypedNameSurvivesParentFolderRename() async throws {
        let trip = root.appendingPathComponent("trip"); try file("a.txt", in: trip)
        let m = try await model([trip.path], folders: true)
        m.setOverride(try row(m, "a.txt").id, to: "a described.txt"); try await waitForIdle(m)
        m.setType("txt", enabled: false); try await waitForIdle(m)
        m.apply(); try await waitForIdle(m)
        m.showAllTypes(); try await waitForIdle(m)
        XCTAssertEqual(try row(m, "a.txt").proposed, "a described.txt")
        m.apply(); try await waitForIdle(m)
        XCTAssertEqual(try names(root.appendingPathComponent("tripX")), ["a described.txt"])
        XCTAssertTrue(m.overrides.isEmpty)
    }
    @MainActor func testTypedNameSurvivesParentFolderRenameWhileFilesAreOff() async throws {
        let trip = root.appendingPathComponent("trip"); try file("a.txt", in: trip)
        let m = try await model([trip.path], folders: true)
        m.setOverride(try row(m, "a.txt").id, to: "a described.txt"); try await waitForIdle(m)
        m.files = false; try await waitForIdle(m)
        m.apply(); try await waitForIdle(m)
        m.files = true; try await waitForIdle(m)
        XCTAssertEqual(try row(m, "a.txt").proposed, "a described.txt")
    }
    @MainActor func testTypedNameSurvivesParentFolderUndo() async throws {
        let trip = root.appendingPathComponent("trip"); try file("a.txt", in: trip)
        let m = try await model([trip.path], folders: true)
        m.files = false; try await waitForIdle(m)
        m.apply(); try await waitForIdle(m)
        m.files = true; try await waitForIdle(m)
        m.setOverride(try row(m, "a.txt").id, to: "a described.txt"); try await waitForIdle(m)
        m.undo(); try await waitForIdle(m)
        XCTAssertTrue(exists(trip.path))
        XCTAssertEqual(try row(m, "a.txt").proposed, "a described.txt")
    }
    @MainActor func testAutomaticChoiceSurvivesParentFolderRename() async throws {
        let trip = root.appendingPathComponent("trip"); try file(front, in: trip); try file(rear, in: trip)
        let m = try await model([trip.path], folders: true, companions: true)
        m.setOverride(try row(m, front).id, to: front.replacingOccurrences(of: "F.", with: "F nightX.")); try await waitForIdle(m)
        m.useAutomaticName([try row(m, rear).id]); try await waitForIdle(m)
        m.setType("mp4", enabled: false); try await waitForIdle(m)
        m.apply(); try await waitForIdle(m)
        m.showAllTypes(); try await waitForIdle(m)
        XCTAssertTrue(try row(m, front).proposed.contains("F night"))
        XCTAssertEqual(try row(m, rear).proposed, rear.replacingOccurrences(of: "R.", with: "RX."))
    }

    // MARK: 2. Companions keep their followed name when only the edited clip was renamed

    @MainActor func testUnfinishedCompanionKeepsFollowedNameAfterCancel() async throws {
        let f = try file(front); try file(rear)
        let m = try await model([f], text: ", T340", companions: true)
        m.setOverride(try row(m, front).id, to: "2026_1024_222430_004409F night, T340.MP4"); try await waitForIdle(m)
        try await apply(m, cancelAfter: 1)
        XCTAssertTrue(try row(m, front).done)
        XCTAssertEqual(try row(m, rear).proposed, "2026_1024_222430_004409R night, T340.MP4")
        m.apply(); try await waitForIdle(m)
        XCTAssertTrue(exists(root.appendingPathComponent("2026_1024_222430_004409R night, T340.MP4").path))
    }
    @MainActor func testBlockedCompanionKeepsFollowedNameAfterCollision() async throws {
        let f = try file(front); try file(rear)
        let taken = try file("2026_1024_222430_004409R night, T340.MP4", in: root)
        let m = try await model([f], text: ", T340", companions: true)
        m.setOverride(try row(m, front).id, to: "2026_1024_222430_004409F night, T340.MP4"); try await waitForIdle(m)
        m.apply(); try await waitForIdle(m)
        XCTAssertTrue(try row(m, front).done)
        XCTAssertEqual(try row(m, rear).proposed, "2026_1024_222430_004409R night, T340.MP4")
        try FileManager.default.removeItem(atPath: taken)
        m.rebuild(); try await waitForIdle(m)
        m.apply(); try await waitForIdle(m)
        XCTAssertEqual(try String(contentsOfFile: taken, encoding: .utf8), rear)
    }
    @MainActor func testUnfinishedCompanionStaysListedAfterRescanAndUndo() async throws {
        let f = try file(front); try file(rear); let other = try file("other.MP4")
        let m = try await model([f], text: ", T340", companions: true)
        try await apply(m, cancelAfter: 1)
        m.add([url(other)]); try await waitForIdle(m)
        XCTAssertFalse(try row(m, rear).done, "The renamed clip no longer matches its rear clip by name")
        m.undo(); try await waitForIdle(m)
        XCTAssertEqual(Set(m.rows.map(\.original)), [front, rear, "other.MP4"])
    }
    @MainActor func testUnfinishedCompanionStaysVisibleWhenItsTypeIsHidden() async throws {
        let f = try file(front); try file("2026_1024_222430_004409F.THM")
        let m = try await model([f], text: ", T340", companions: true)
        m.setType("thm", enabled: false); try await waitForIdle(m)
        XCTAssertEqual(m.visibleRows.count, 2)
        try await apply(m, cancelAfter: 1)
        XCTAssertTrue(try row(m, front).done)
        XCTAssertEqual(m.visibleRows.count, 2); XCTAssertEqual(m.pendingCount, 1)
    }

    // MARK: 3. Removing one row removes only that row

    @MainActor func testRemovingClipKeepsItsCompanions() async throws {
        let f = try file(front); try file(rear); try file("2026_1024_222430_004409F.LRV"); let other = try file("other.MP4")
        let m = try await model([f], companions: true)
        try await remove(m, front)
        m.add([url(other)]); try await waitForIdle(m)
        XCTAssertEqual(Set(m.rows.map(\.original)), [rear, "2026_1024_222430_004409F.LRV", "other.MP4"])
        m.apply(); try await waitForIdle(m); m.undo(); try await waitForIdle(m)
        XCTAssertEqual(Set(m.rows.map(\.original)), [rear, "2026_1024_222430_004409F.LRV", "other.MP4"])
        XCTAssertTrue(exists(f))
        m.add([url(f)]); try await waitForIdle(m)
        XCTAssertEqual(m.rows.count, 4, "Dropping the clip again restores it")
    }
    @MainActor func testRemovingFolderRowKeepsItsContents() async throws {
        let trip = root.appendingPathComponent("trip"); try file("a.txt", in: trip); try file("b.txt", in: trip); let other = try file("other.MP4")
        let m = try await model([trip.path], folders: true)
        try await remove(m, "trip")
        m.apply(); try await waitForIdle(m); m.undo(); try await waitForIdle(m)
        XCTAssertEqual(Set(m.rows.map(\.original)), ["a.txt", "b.txt"])
        m.add([url(other)]); try await waitForIdle(m)
        XCTAssertEqual(Set(m.rows.map(\.original)), ["a.txt", "b.txt", "other.MP4"])
        m.add([trip]); try await waitForIdle(m)
        XCTAssertEqual(Set(m.rows.map(\.original)), ["trip", "a.txt", "b.txt", "other.MP4"])
    }
    @MainActor func testRootIsForgottenOnceNothingItAddedRemains() async throws {
        let trip = root.appendingPathComponent("trip"); let a = try file("a.txt", in: trip); let b = try file("b.txt", in: trip); let other = try file("other.MP4")
        let m = try await model([trip.path], folders: true)
        try await remove(m, "trip"); try await remove(m, "a.txt"); try await remove(m, "b.txt")
        try FileManager.default.removeItem(atPath: a); try FileManager.default.removeItem(atPath: b); try FileManager.default.removeItem(at: trip)
        m.add([url(other)]); try await waitForIdle(m)
        XCTAssertEqual(m.rows.map(\.original), ["other.MP4"])
        XCTAssertTrue(m.scanIssues.isEmpty, "A removed folder must not be reported as missing: \(m.message)")
    }
    @MainActor func testDroppingFullyRemovedClipAgainRestoresItsCompanions() async throws {
        let f = try file(front); try file(rear)
        let m = try await model([f], companions: true)
        try await remove(m, rear)
        m.add([url(f)]); try await waitForIdle(m)
        XCTAssertEqual(m.rows.map(\.original), [front], "A removed companion stays removed while its clip is listed")
        try await remove(m, front)
        m.add([url(f)]); try await waitForIdle(m)
        XCTAssertEqual(Set(m.rows.map(\.original)), [front, rear])
    }

    // MARK: 4. A failed rename rescans, so a retry works

    @MainActor func testRetryAfterFileChangedSincePreview() async throws {
        let a = try file("a.txt"), b = try file("b.txt")
        let m = try await model([a, b])
        m.setOverride(try row(m, "a.txt").id, to: "typed.txt"); try await waitForIdle(m)
        try append(" more", to: a)
        m.apply(); try await waitForIdle(m)
        XCTAssertTrue(m.message.hasPrefix("Stopped: "), m.message)
        XCTAssertEqual(try row(m, "a.txt").proposed, "typed.txt")
        m.apply(); try await waitForIdle(m)
        XCTAssertEqual(m.message, "Renamed 2 files.")
        XCTAssertTrue(exists(root.appendingPathComponent("typed.txt").path)); XCTAssertTrue(exists(root.appendingPathComponent("bX.txt").path))
    }
    @MainActor func testRetryKeepsCompletedRowsAndNamesOfReplacedFiles() async throws {
        let a = try file("a.txt"), b = try file("b.txt")
        let m = try await model([a, b])
        let id = try row(m, "b.txt").id
        m.setOverride(id, to: "typed.txt"); try await waitForIdle(m)
        // Most editors save by replacing the file, which changes its identity.
        try FileManager.default.removeItem(atPath: b); try file("b.txt", contents: "saved again")
        m.selection = [id]
        m.apply(); try await waitForIdle(m)
        XCTAssertTrue(m.message.hasPrefix("Renamed 1 file. Stopped: "), m.message)
        XCTAssertTrue(m.message.hasSuffix("Undo is available."), m.message)
        XCTAssertTrue(try row(m, "a.txt").done)
        XCTAssertEqual(try row(m, "b.txt").proposed, "typed.txt"); XCTAssertEqual(m.selection, [id])
        m.apply(); try await waitForIdle(m)
        XCTAssertEqual(try String(contentsOfFile: root.appendingPathComponent("typed.txt").path, encoding: .utf8), "saved again")
    }
    @MainActor func testTypedNameDoesNotMoveToAnotherFolderAtTheSamePath() async throws {
        let card = root.appendingPathComponent("card"); try file("IMG_1.jpg", in: card)
        let m = try await model([card.path])
        m.setOverride(try row(m, "IMG_1.jpg").id, to: "party.jpg"); try await waitForIdle(m)
        try FileManager.default.moveItem(at: card, to: root.appendingPathComponent("ejected"))
        try file("IMG_1.jpg", in: card)
        m.rebuild(); try await waitForIdle(m)
        XCTAssertEqual(try row(m, "IMG_1.jpg").proposed, "IMG_1X.jpg")
    }

    // MARK: 5. Completed paths are never read on the main thread

    @MainActor func testCompletedPathsAreReadOnlyByScansOffTheMainThread() async throws {
        let a = try file("a.txt"), b = try file("b.txt")
        let lock = NSLock(); var reads: [(path: String, main: Bool)] = []
        Model.inspectionForTesting = { path in lock.lock(); reads.append((path, Thread.isMainThread)); lock.unlock() }
        defer { Model.inspectionForTesting = nil }
        var m: Model? = try await model([a])
        m!.apply(); try await waitForIdle(m)
        m!.rebuild(); try await waitForIdle(m)
        XCTAssertTrue(m!.rows[0].done)
        // The scan finds nothing now, so the listed row itself must be checked.
        m!.files = false; try await waitForIdle(m)
        XCTAssertEqual(m!.rows.map(\.done), [true])
        m!.files = true; try await waitForIdle(m)
        m!.add([url(b)]); try await waitForIdle(m); m!.apply(); try await waitForIdle(m)
        m!.undo(); try await waitForIdle(m)
        XCTAssertEqual(reads.filter(\.main).map(\.path), [])
        XCTAssertFalse(reads.isEmpty)
        m = nil; reads = []
        m = makeModel(journalURL)
        XCTAssertTrue(m!.startupHealthy); XCTAssertEqual(reads.map(\.path), [], "Launch must not touch completed files")
        // Unrelated completed files stay untouched by later scans too, so a sleeping disk cannot delay them.
        m!.operation.text = "X"; m!.add([url(b)]); try await waitForIdle(m)
        XCTAssertEqual(reads.map(\.path), [])
    }
    @MainActor func testCompletedRowIsNeverPublishedAsPending() async throws {
        let a = try file("a.txt"), renamed = root.appendingPathComponent("aX.txt")
        var m: Model? = try await model([a])
        var early = 0
        let applying = m!.$rows.sink { early += $0.filter { $0.entry.name == "aX.txt" && !$0.done }.count }
        m!.apply(); try await waitForIdle(m)
        applying.cancel()
        XCTAssertEqual(early, 0)
        for relaunch in [false, true] {
            if relaunch { m = nil; m = makeModel(journalURL); m!.operation.text = "Y"; m!.add([renamed]) }
            var pending = 0
            let watch = m!.$rows.sink { pending += $0.filter { $0.entry.name == "aX.txt" && !$0.done }.count }
            if !relaunch { m!.operation.text = "Y"; m!.rebuild() }
            try await waitForIdle(m)
            watch.cancel()
            XCTAssertEqual(pending, 0); XCTAssertTrue(try XCTUnwrap(m!.rows.first).done); XCTAssertEqual(m!.pendingCount, 0)
        }
    }

    // MARK: 6. Edit New Name commits an open editor

    @MainActor private func table(_ model: Model) -> (NSWindow, PreviewNativeTable, PreviewTable.Coordinator) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let coordinator = PreviewTable.Coordinator(model), scroll = PreviewTable.makeScroll(coordinator: coordinator)
        scroll.frame = NSRect(x: 0, y: 0, width: 660, height: 300)
        window.contentView!.addSubview(scroll)
        let table = scroll.documentView as! PreviewNativeTable
        PreviewTable.sync(table, coordinator: coordinator, model: model); scroll.layoutSubtreeIfNeeded()
        return (window, table, coordinator)
    }
    @MainActor private func type(_ text: String, _ coordinator: PreviewTable.Coordinator) throws {
        let editor = try XCTUnwrap(coordinator.editor?.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
    }
    @MainActor func testEditNewNameCommitsTheOpenEditor() async throws {
        let m = try await model([try file(front), try file(rear)], companions: true)
        let (window, table, c) = table(m); defer { window.close() }
        c.beginEditing(row: 0, in: table); try type("2026_1024_222430_004409F nightX.MP4", c)
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        c.editNewName()
        XCTAssertEqual(Array(m.overrides.values), ["2026_1024_222430_004409F nightX.MP4"])
        XCTAssertEqual(c.editor?.stringValue, "2026_1024_222430_004409R nightX.MP4", "The next editor opens on the selected row's current name")
        XCTAssertTrue(m.inlineEditing)
        c.endEditing(commit: false); try await waitForIdle(m)
    }

    // MARK: 7. An open editor follows its row

    @MainActor func testOpenEditorFollowsItsRow() async throws {
        let m = try await model([try file("a.lrv"), try file("b.txt"), try file("c.txt")])
        let (window, table, c) = table(m); defer { window.close() }
        c.beginEditing(row: 1, in: table); try type("typed.txt", c)
        func check(_ index: Int, line: UInt = #line) {
            PreviewTable.sync(table, coordinator: c, model: m)
            XCTAssertEqual(m.visibleRows[index].original, "b.txt", line: line)
            XCTAssertEqual(c.editor?.frame, table.frameOfCell(atColumn: 1, row: index), line: line)
            XCTAssertEqual(c.editor?.stringValue, "typed.txt", line: line)
        }
        m.setType("lrv", enabled: false); check(0)
        m.showAllTypes(); check(1)
        m.operation.action = .number; m.listOrder = .nameReversed; XCTAssertEqual(m.visibleRows.first?.original, "c.txt"); check(1)
        m.setType("txt", enabled: true); m.setType("lrv", enabled: false); m.listOrder = .name; check(0)
        m.listOrder = .nameReversed; check(1)
        try await waitForIdle(m)
        c.endEditing(commit: true); try await waitForIdle(m)
        XCTAssertEqual(try row(m, "b.txt").proposed, "typed.txt")
    }

    // MARK: 8. Undo that continues past items it could not restore

    func testPartialUndoWording() {
        XCTAssertEqual(ModelText.restored(8, missing: 1, failures: ["reason"]), "Restored 8 items. 1 item no longer exists. 1 item could not be restored: reason")
        XCTAssertEqual(ModelText.restored(1, missing: 1200, failures: []), "Restored 1 item. 1,200 items no longer exist.")
        XCTAssertEqual(ModelText.restored(0, missing: 0, failures: ["same", "same"]), "Nothing was restored. 2 items could not be restored: same")
        XCTAssertEqual(ModelText.restored(3, missing: 0, failures: ["one", "two"]), "Restored 3 items. 2 items could not be restored. First problem: one")
        XCTAssertEqual(ModelText.restored(2, missing: 0, failures: []), ModelText.restored(2))
    }

    // MARK: 9. Tests leave no preference files behind

    func testScratchDefaultsNeverReachDisk() throws {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences")
        let list = { Set(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("BatchRenameTests.") }) }
        let before = try list(), marker = UUID().uuidString
        let defaults = scratchDefaults(), store = SettingsStore(defaults: defaults)
        store.recentTexts = [marker]; store.companions = true; store.presets = [Preset(name: marker, operation: operation())]
        defaults.synchronize()
        // Other test runs on this Mac may add files too, so look only for this marker.
        let mine = try list().subtracting(before).filter { NSDictionary(contentsOf: folder.appendingPathComponent($0))?["RecentTexts"] as? [String] == [marker] }
        XCTAssertEqual(mine, [])
        let again = SettingsStore(defaults: defaults)
        XCTAssertEqual(again.recentTexts, [marker]); XCTAssertTrue(again.companions); XCTAssertEqual(again.presets.map(\.name), [marker])
        XCTAssertEqual(SettingsStore(defaults: scratchDefaults()).recentTexts, [])
        XCTAssertNil(UserDefaults.standard.stringArray(forKey: "RecentTexts"))
    }
    @MainActor func testIntegratedPartialUndo() async throws {
        let m = try await model(try ["a.txt", "b.txt", "c.txt"].map { try file($0) })
        m.apply(); try await waitForIdle(m)
        try FileManager.default.removeItem(at: root.appendingPathComponent("aX.txt"))
        try append("edited", to: root.appendingPathComponent("bX.txt").path)
        m.undo(); try await waitForIdle(m)
        XCTAssertTrue(m.message.hasPrefix("Restored 1 item. 1 item no longer exists. 1 item could not be restored: "), m.message)
        XCTAssertFalse(m.message.contains("Skipped"), m.message)
        XCTAssertEqual(Set(m.rows.map { "\($0.entry.name) \($0.done)" }), ["bX.txt true", "c.txt false"])
        // Everything restorable goes, the gone item alone is left: its batch may be pruned.
        let d = root.appendingPathComponent("two"); let x = try file("x.txt", in: d), y = try file("y.txt", in: d)
        let n = makeModel(root.appendingPathComponent("j2/undo.json")); n.operation.text = "X"
        n.add([url(x), url(y)]); try await waitForIdle(n); n.apply(); try await waitForIdle(n)
        try FileManager.default.removeItem(at: d.appendingPathComponent("xX.txt"))
        n.undo(); try await waitForIdle(n)
        XCTAssertEqual(n.rows.map(\.entry.name), ["y.txt"])
    }
}
#endif
