#if DIRECT_UI_TESTS
import XCTest
import AppKit
@testable import RenameCore

/// "Rename and number": replace whole names with one name plus an ordered number.
final class NumberingTests: ScratchTestCase {
    private func op(_ text: String, padding: Int = 1, start: Int = 1) -> RenameOperation {
        var o = RenameOperation(); o.action = .number; o.text = text; o.sequencePadding = padding; o.sequenceStart = start; return o
    }
    private func name(_ o: RenameOperation, _ original: String = "Screenshot 1.png", index: Int = 1, folder: Bool = false) throws -> String {
        try o.name(original, folder: folder, context: TokenContext(index: index))
    }
    /// Creates files whose creation dates are `seconds` apart from a fixed base.
    private func shots(_ items: [(String, TimeInterval)]) throws -> [URL] {
        try items.map { item in
            let url = URL(fileURLWithPath: try file(item.0))
            let date = Date(timeIntervalSince1970: 1_700_000_000 + item.1)
            try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
            return url
        }
    }
    @MainActor private func model(_ urls: [URL], _ operation: RenameOperation) async throws -> Model {
        let model = makeModel(journalURL)
        model.operation = operation
        model.add(urls); try await waitForIdle(model)
        return model
    }
    @MainActor private func mapping(_ model: Model) -> [String] { model.visibleRows.map { "\($0.original)>\($0.proposed)" } }

    func testNameReplacesBaseAndKeepsExtension() throws {
        XCTAssertEqual(try name(op("VR Hardwire Tutorial"), index: 7), "VR Hardwire Tutorial 7.png")
        XCTAssertEqual(try name(op("Image_", padding: 2), "x.JPG"), "Image_01.JPG")
        XCTAssertEqual(try name(op("Image_", padding: 2), index: 100), "Image_100.png")
        XCTAssertEqual(try name(op("Shot ", start: 5), index: 2), "Shot 6.png")
        XCTAssertEqual(try name(op("Photo {##} final")), "Photo 01 final.png")
        XCTAssertEqual(try name(op("IMG{#}")), "IMG1.png")
        XCTAssertEqual(try name(op("Trip"), "a.folder", folder: true), "Trip 1")
        XCTAssertEqual(try name(op("Trip"), "noextension"), "Trip 1")
        var ext = op("Trip"); ext.scope = .ext
        XCTAssertEqual(try name(ext), "Trip 1.png", "The hidden Change setting must not apply")
        XCTAssertThrowsError(try name(op(" ")))
        XCTAssertThrowsError(try name(op("a/b")))
    }

    @MainActor func testScreenshotsNumberByCreationDateAcrossMorningAndAfternoon() async throws {
        let urls = try shots([("Screenshot at 2.05.00 PM.png", 300), ("Screenshot at 10.05.00 AM.png", 100), ("Screenshot at 11.30.00 AM.png", 200)])
        let m = try await model(urls, op("VR Hardwire Tutorial"))
        XCTAssertEqual(mapping(m), ["Screenshot at 10.05.00 AM.png>VR Hardwire Tutorial 1.png", "Screenshot at 11.30.00 AM.png>VR Hardwire Tutorial 2.png", "Screenshot at 2.05.00 PM.png>VR Hardwire Tutorial 3.png"])
        m.apply(); try await waitForIdle(m)
        XCTAssertEqual(try String(contentsOfFile: root.appendingPathComponent("VR Hardwire Tutorial 3.png").path, encoding: .utf8), "Screenshot at 2.05.00 PM.png")
        m.undo(); try await waitForIdle(m)
        XCTAssertTrue(urls.allSatisfy { exists($0.path) })
        XCTAssertEqual(m.pendingCount, 3)
    }

    @MainActor func testEveryOrderAndLeavingNumberingRestoresAddedOrder() async throws {
        let m = try await model(try shots([("b10.png", 2), ("b2.png", 3), ("a.png", 1)]), op("N"))
        func order(_ o: ListOrder) -> [String] { m.listOrder = o; return m.visibleRows.map(\.original) }
        XCTAssertEqual(order(.createdNewest), ["b2.png", "b10.png", "a.png"])
        XCTAssertEqual(order(.modified), ["a.png", "b10.png", "b2.png"])
        XCTAssertEqual(order(.modifiedNewest), ["b2.png", "b10.png", "a.png"])
        XCTAssertEqual(order(.name), ["a.png", "b2.png", "b10.png"], "2 sorts before 10")
        XCTAssertEqual(order(.nameReversed), ["b10.png", "b2.png", "a.png"])
        XCTAssertEqual(order(.manual), ["b10.png", "b2.png", "a.png"], "Manual starts from what is shown")
        m.operation.action = .append
        XCTAssertEqual(m.visibleRows.map(\.original), ["b10.png", "b2.png", "a.png"])
        XCTAssertFalse(m.canReorder)
        try await waitForIdle(m)
    }

    @MainActor func testDraggingRowsSetsTheNumbers() async throws {
        let m = try await model(try shots([("a.png", 1), ("b.png", 2), ("c.png", 3)]), op("N"))
        XCTAssertTrue(m.moveRows([m.visibleRows[2].id], before: 0))
        XCTAssertEqual(m.listOrder, .manual)
        XCTAssertEqual(mapping(m), ["c.png>N 1.png", "a.png>N 2.png", "b.png>N 3.png"])
        XCTAssertTrue(m.moveRows([m.visibleRows[0].id, m.visibleRows[1].id], before: 3))
        XCTAssertEqual(mapping(m), ["b.png>N 1.png", "c.png>N 2.png", "a.png>N 3.png"])
        m.add(try shots([("0.png", 0)])); try await waitForIdle(m)
        XCTAssertEqual(mapping(m).last, "0.png>N 4.png", "Later additions go last in manual order")
        m.apply(); try await waitForIdle(m)
        XCTAssertFalse(m.moveRows([m.visibleRows[0].id], before: 2), "Completed rows do not move")
    }

    @MainActor func testClearListReturnsToDateOrderAfterDragging() async throws {
        let m = try await model(try shots([("a.png", 1), ("b.png", 2)]), op("N"))
        XCTAssertTrue(m.moveRows([m.visibleRows[1].id], before: 0)); try await waitForIdle(m)
        m.clear()
        XCTAssertEqual(m.listOrder, .created)
        XCTAssertEqual(m.message, ModelText.clearedList)
        m.add(try shots([("z.png", 5), ("y.png", 6)]).reversed()); try await waitForIdle(m)
        XCTAssertEqual(mapping(m), ["z.png>N 1.png", "y.png>N 2.png"])
    }

    @MainActor func testTableOffersOnlyPendingRowsForDraggingWhileNumbering() async throws {
        let m = try await model(try shots([("a.png", 1), ("b.png", 2)]), op("N"))
        let c = PreviewTable.Coordinator(m), scroll = PreviewTable.makeScroll(coordinator: c)
        let table = scroll.documentView as! NSTableView
        XCTAssertNotNil(c.tableView(table, pasteboardWriterForRow: 0))
        XCTAssertFalse(table.registeredDraggedTypes.contains(.fileURL), "File drops belong to the window")
        m.operation.action = .append
        XCTAssertNil(c.tableView(table, pasteboardWriterForRow: 0))
        m.operation = op("N"); try await waitForIdle(m)
        m.apply(); try await waitForIdle(m)
        XCTAssertNil(c.tableView(table, pasteboardWriterForRow: 0))
    }

    @MainActor func testCancelledBatchKeepsRemainingNumbers() async throws {
        // Renames run in path order, so completed numbers are not simply the first ones.
        let m = try await model(try shots([("d.png", 1), ("c.png", 2), ("b.png", 3), ("a.png", 4)]), op("N"))
        var moves = 0
        m.beforeMoveForTesting = { _ in moves += 1; if moves == 2 { DispatchQueue.main.sync { MainActor.assumeIsolated { m.cancel() } } } }
        m.apply(); try await waitForIdle(m)
        m.beforeMoveForTesting = nil
        XCTAssertEqual(m.pendingCount, 2)
        m.apply(); try await waitForIdle(m)
        for (n, original) in [(1, "d.png"), (2, "c.png"), (3, "b.png"), (4, "a.png")] {
            XCTAssertEqual(try String(contentsOfFile: root.appendingPathComponent("N \(n).png").path, encoding: .utf8), original)
        }
    }

    @MainActor func testAddingMoreContinuesTheSeriesAndANewNameRestartsIt() async throws {
        let m = try await model(try shots([("a.png", 1), ("b.png", 2)]), op("N"))
        m.apply(); try await waitForIdle(m)
        m.add(try shots([("c.png", 0)])); try await waitForIdle(m)
        XCTAssertEqual(m.visibleRows.first { !$0.done }?.proposed, "N 3.png")
        m.operation.text = "Other"; try await waitForIdle(m)
        XCTAssertEqual(m.visibleRows.first { !$0.done }?.proposed, "Other 1.png")
    }

    @MainActor func testExistingNameIsAProblemAndNeverOverwritten() async throws {
        let taken = try file("N 1.png", contents: "keep")
        let m = try await model(try shots([("a.png", 1), ("b.png", 2)]), op("N"))
        XCTAssertNotNil(m.visibleRows[0].issue); XCTAssertEqual(m.pendingCount, 1)
        m.apply(); try await waitForIdle(m)
        XCTAssertEqual(try String(contentsOfFile: taken, encoding: .utf8), "keep")
        XCTAssertTrue(exists(root.appendingPathComponent("N 2.png").path))
    }

    func testPresetsKeepNumberingAndOldPresetsStillLoad() throws {
        let store = SettingsStore(defaults: scratchDefaults())
        store.presets = [Preset(name: "p", operation: op("Image_", padding: 3, start: 4))]
        XCTAssertEqual(store.presets.first?.operation, op("Image_", padding: 3, start: 4))
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Preset(name: "old", operation: operation()))) as! [String: Any]
        old["sequencePadding"] = nil
        let preset = try JSONDecoder().decode(Preset.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(preset.operation, operation())
    }
}
#endif
