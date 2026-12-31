#if DIRECT_UI_TESTS
import XCTest
import RenameCore

/// Defects found in the independent review of the 0.1.5 app layer.
final class AppReviewTests: ScratchTestCase {
    private func shot(_ name: String, _ seconds: TimeInterval) throws -> URL {
        let url = URL(fileURLWithPath: try file(name))
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_700_000_000 + seconds)], ofItemAtPath: url.path)
        return url
    }
    /// Unix system calls made by this process so far.
    private func systemCalls() -> Int {
        var info = task_events_info(), count = mach_msg_type_number_t(MemoryLayout<task_events_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_EVENTS_INFO), $0, &count) }
        }
        XCTAssertEqual(result, KERN_SUCCESS)
        return Int(info.syscalls_unix)
    }

    /// Markup and most editors save by replacing the file. A finished screenshot must not be numbered again.
    @MainActor func testCompletedFileSavedByAnEditorKeepsItsNumber() async throws {
        let m = makeModel(journalURL); m.operation.action = .number; m.operation.text = "N"
        m.add([try shot("a.png", 1), try shot("b.png", 2)]); try await waitForIdle(m)
        m.apply(); try await waitForIdle(m)
        let first = root.appendingPathComponent("N 1.png"), id = try XCTUnwrap(m.rows.first { $0.original == "a.png" }).id
        try Data("annotated".utf8).write(to: first, options: .atomic)
        m.add([try shot("c.png", 3)]); try await waitForIdle(m)
        let row = try XCTUnwrap(m.rows.first { $0.entry.path == first.path })
        XCTAssertTrue(row.done); XCTAssertEqual(row.id, id); XCTAssertEqual(row.original, "a.png")
        XCTAssertEqual(m.rows.filter { !$0.done }.map(\.proposed), ["N 3.png"])
        // Later scans, including one that does not list files, must not forget it.
        m.files = false; try await waitForIdle(m); m.files = true; try await waitForIdle(m)
        m.apply(); try await waitForIdle(m)
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "annotated")
        XCTAssertEqual(Set(try names()), ["N 1.png", "N 2.png", "N 3.png", "journal"])
        m.undo(); try await waitForIdle(m); m.undo(); try await waitForIdle(m)
        XCTAssertEqual(Set(try names()), ["N 1.png", "b.png", "c.png", "journal"])
        // Clearing the list and dropping the file again is an explicit request to rename it.
        m.clear(); m.add([first]); try await waitForIdle(m)
        XCTAssertEqual(m.rows.map(\.done), [false])
    }

    /// The preview runs on the main thread, where a sleeping or remote disk would stall typing.
    @MainActor func testPreviewAndSortingDoNotReadTheDisk() async throws {
        let m = makeModel(journalURL); m.operation.action = .number; m.operation.text = "N"
        m.add(try (0..<300).map { try shot("s\($0 * 7 % 300).png", 0) }); try await waitForIdle(m)
        XCTAssertEqual(m.rows.count, 300)
        for (label, change) in [("typing", { m.operation.text = "New" }), ("sorting", { m.listOrder = .nameReversed })] as [(String, () -> Void)] {
            // Other threads of this process also count, so take the quietest of a few tries.
            var calls = Int.max
            for _ in 0..<5 where calls >= 100 {
                m.operation.text = "N"; m.listOrder = .created; try await waitForIdle(m)
                let before = systemCalls(); change(); calls = min(calls, Int(systemCalls() - before))
                try await waitForIdle(m)
            }
            XCTAssertLessThan(calls, 100, label)
        }
    }
}
#endif
