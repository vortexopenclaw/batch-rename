import XCTest
@testable import RenameCore

/// Companion scan cost and file types (finding 5 and the README mismatch).
final class PlannerCompanionTests: ScratchTestCase {
    private func scan(_ paths: [String]) -> [String] { var inv = Inventory(); inv.includeCompanions = true; inv.append(paths); return inv.scanReport().entries.map(\.name) }

    func testDocumentsNeverPullInOtherFiles() throws {
        let pdf = try file("Invoice 2024.pdf")
        for name in ["Invoice 2024.docx", "Invoice 2024.sqlite", "Invoice 2024R.key", "Invoice 2024.mp4", "Invoice 2024.jpg"] { try file(name) }
        XCTAssertEqual(scan([pdf]), ["Invoice 2024.pdf"])
        // A still alone is not a camera clip either.
        XCTAssertEqual(scan([root.appendingPathComponent("Invoice 2024.jpg").path]), ["Invoice 2024.jpg"])
    }
    func testClipsAndSidecarsOnlyPullInCameraFiles() throws {
        let clip = "2026_1024_222430_004409"
        let camera = ["F.MP4", "R.mp4", "I.TS", "F.LRV", "F.THM", "F.srt", "F.GPX", "F.nmea", "F.sub", "F.JPG", "R.jpeg", "F.insv", "F.360", "F.avi", "F.mkv", "F.m4v", "F.mov"].map { clip + $0 }
        for name in camera { try file(name) }
        for name in ["F.docx", "F.log", "F.txt", "F.sqlite", "F.png", "F", "F.key"] { try file(clip + name) }
        for start in ["F.MP4", "F.srt"] { XCTAssertEqual(Set(scan([root.appendingPathComponent(clip + start).path])), Set(camera), start) }
    }
    func testCompanionScanScales() throws {
        let dir = root.appendingPathComponent("DCIM")
        let clips = try (0..<1500).map { try file(String(format: "2026_1024_222430_%06dF.MP4", $0), in: dir) }
        for i in 0..<1500 { try file(String(format: "2026_1024_222430_%06dF.LRV", i), in: dir) }
        let start = Date()
        XCTAssertEqual(scan(clips).count, 3000)
        let elapsed = Date().timeIntervalSince(start)
        print("COMPANIONS 1,500 clips: \(elapsed) seconds")
        XCTAssertLessThan(elapsed, 5)
    }
}
