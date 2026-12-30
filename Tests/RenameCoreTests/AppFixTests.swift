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
}
#endif
