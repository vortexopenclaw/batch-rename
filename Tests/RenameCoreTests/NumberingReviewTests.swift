#if DIRECT_UI_TESTS
import XCTest
import RenameCore

/// Interactions of "Rename and number" with undo, folders, type filters, and drag order.
final class NumberingReviewTests: ScratchTestCase {
    private func shots(_ items: [(String, TimeInterval)], in folder: URL? = nil) throws -> [URL] {
        try items.map { item in
            let url = URL(fileURLWithPath: try file(item.0, in: folder))
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_700_000_000 + item.1)], ofItemAtPath: url.path)
            return url
        }
    }
    @MainActor private func model(_ urls: [URL]) async throws -> Model {
        let model = makeModel(journalURL)
        model.operation.action = .number; model.operation.text = "N"
        model.add(urls); try await waitForIdle(model)
        return model
    }
    @MainActor private func mapping(_ model: Model) -> [String] { model.visibleRows.map { "\($0.original)>\($0.proposed)" } }
    @MainActor private func move(_ model: Model, _ original: String, before index: Int) {
        XCTAssertTrue(model.moveRows(Set(model.rows.filter { $0.original == original }.map(\.id)), before: index))
    }

    @MainActor func testUndoingOneBatchKeepsNumbersOfEarlierBatches() async throws {
        let m = try await model(try shots([("a.png", 1), ("b.png", 2)]))
        m.apply(); try await waitForIdle(m)
        m.selection = Set(m.rows.filter { $0.original == "a.png" }.map(\.id)); m.removeSelected()
        m.add(try shots([("c.png", 3)])); try await waitForIdle(m)
        m.apply(); try await waitForIdle(m)
        m.undo(); try await waitForIdle(m)
        XCTAssertEqual(m.visibleRows.first { !$0.done }?.proposed, "N 3.png", "1 and 2 are still in use")
        XCTAssertEqual(m.pendingCount, 1)
        m.undo(); try await waitForIdle(m)
        XCTAssertEqual(m.visibleRows.map(\.proposed).sorted(), ["N 1.png", "N 2.png"])
    }
    @MainActor func testDraggedOrderSurvivesUndoAfterAnotherDrag() async throws {
        let m = try await model(try shots([("a.png", 1), ("b.png", 2), ("c.png", 3)]))
        move(m, "c.png", before: 0); try await waitForIdle(m)
        m.apply(); try await waitForIdle(m)
        m.add(try shots([("d.png", 4), ("e.png", 5)])); try await waitForIdle(m)
        move(m, "e.png", before: 3); try await waitForIdle(m)
        m.undo(); try await waitForIdle(m)
        XCTAssertEqual(m.visibleRows.map(\.original), ["c.png", "a.png", "b.png", "e.png", "d.png"])
    }
    @MainActor func testDraggedOrderSurvivesFolderRename() async throws {
        let trip = root.appendingPathComponent("trip")
        _ = try shots([("a.png", 1), ("b.png", 2), ("c.png", 3)], in: trip)
        let m = try await model([trip])
        move(m, "c.png", before: 0); try await waitForIdle(m)
        m.folders = true; m.files = false; try await waitForIdle(m)
        m.apply(); try await waitForIdle(m)
        m.files = true; try await waitForIdle(m)
        XCTAssertEqual(m.visibleRows.filter { !$0.done }.map(\.original), ["c.png", "a.png", "b.png"])
        m.undo(); try await waitForIdle(m)
        XCTAssertEqual(m.visibleRows.map(\.original).filter { $0 != "trip" }, ["c.png", "a.png", "b.png"])
    }
    @MainActor func testDraggingKeepsPlacesOfHiddenRows() async throws {
        let m = try await model(try shots([("a.png", 1), ("b.jpg", 2), ("c.png", 3), ("d.png", 4)]))
        move(m, "b.jpg", before: 0); try await waitForIdle(m)
        m.setType("jpg", enabled: false); try await waitForIdle(m)
        XCTAssertEqual(mapping(m), ["a.png>N 1.png", "c.png>N 2.png", "d.png>N 3.png"])
        move(m, "d.png", before: 1); try await waitForIdle(m)
        m.showAllTypes(); try await waitForIdle(m)
        XCTAssertEqual(mapping(m), ["b.jpg>N 1.jpg", "a.png>N 2.png", "d.png>N 3.png", "c.png>N 4.png"])
        move(m, "b.jpg", before: 4)
        XCTAssertEqual(m.visibleRows.map(\.original), ["a.png", "d.png", "c.png", "b.jpg"])
        try await waitForIdle(m)
    }
    @MainActor func testRetryAfterFailureKeepsTheSeries() async throws {
        let urls = try shots([("a.png", 3), ("b.png", 2), ("c.png", 1)])
        let m = try await model(urls)
        try Data("changed since preview".utf8).write(to: urls[1])
        m.apply(); try await waitForIdle(m)
        XCTAssertTrue(m.message.contains("Stopped: "), m.message)
        XCTAssertEqual(m.visibleRows.filter(\.done).map(\.proposed), ["N 3.png"])
        XCTAssertEqual(Set(m.visibleRows.filter { !$0.done }.map(\.proposed)), ["N 1.png", "N 2.png"])
        m.apply(); try await waitForIdle(m)
        XCTAssertEqual(m.pendingCount, 0); XCTAssertEqual(m.message, "Renamed 2 files.")
    }
    /// Typing a whole new name used to give every companion that same name, which blocked them all.
    @MainActor func testWholeNewNameForOneClipDoesNotBlockItsCompanions() async throws {
        let front = "2026_1024_222430_004409F.MP4", rear = "2026_1024_222430_004409R.MP4", urls = try shots([(front, 1), (rear, 2)])
        for numbering in [true, false] {
            let m = makeModel(root.appendingPathComponent("journal-\(numbering)/undo.json"))
            m.companions = true; try await waitForIdle(m)
            m.operation.action = numbering ? .number : .append; m.operation.text = "N"
            m.add(urls); try await waitForIdle(m)
            m.setOverride(try XCTUnwrap(m.rows.first { $0.original == front }).id, to: "Dinner.MP4"); try await waitForIdle(m)
            XCTAssertEqual(m.rows.compactMap(\.issue), [])
            XCTAssertEqual(mapping(m), ["\(front)>Dinner.MP4", "\(rear)>\(numbering ? "N 2.MP4" : "2026_1024_222430_004409RN.MP4")"])
        }
        // The same clip's sidecar has the same name, so it still follows.
        XCTAssertEqual(CompanionEdit.propagate(automatic: "clipF.MP4", edited: "Dinner.MP4", companion: "clipF.LRV"), "Dinner.LRV")
    }
}
#endif
