import XCTest
@testable import RenameCore

/// Minor findings: HFS+ name length, completedPaths and stranded-hop cost.
final class EngineScaleTests: VolumeTestCase {
    func testHFSPlusLengthIsCheckedOnTheDecomposedName() throws {
        let volume = try disk("HFS+").mount, a = try Entry(try file("a.mp4", in: volume))
        func plan(_ count: Int, _ entry: Entry) -> PlanResult { Planner.plan(proposals: [Proposal(entry: entry, name: String(repeating: "\u{E9}", count: count) + ".mp4")]) }
        XCTAssertTrue(plan(150, a).problems[a.path]?.contains("too long") == true)
        // 125 decomposed pairs and the extension fit, and the engine agrees.
        XCTAssertEqual(plan(125, a).items.count, 1)
        try engine().apply(plan(125, a).items)
        // APFS counts the name as given.
        let b = try Entry(try file("a.mp4"))
        XCTAssertEqual(plan(150, b).items.count, 1)
    }
    func testCompletedPathsScalesWithFolders() throws {
        let seed = try Entry(try file("seed")), directory = try Entry(journalFolder()), batch = UUID()
        var steps: [Step] = []
        for f in 0..<2000 {
            for i in 0..<10 { steps.append(Step(source: "/nonexistent/f\(f)/\(i)", destination: "/nonexistent/f\(f)/\(i)X", identity: seed.identity, parent: seed.parent, batch: batch, done: true)) }
            steps.append(Step(source: "/nonexistent/f\(f)", destination: "/nonexistent/f\(f)X", identity: directory.identity, parent: seed.parent, batch: batch, done: true))
        }
        try writeJournal(Journal(steps: steps))
        let e = try engine(), start = Date(), paths = e.completedPaths, elapsed = Date().timeIntervalSince(start)
        print("COMPLETED PATHS 2,000 folders of 10: \(elapsed) seconds")
        XCTAssertEqual(paths.count, 22_000); XCTAssertEqual(paths["/nonexistent/f7X/3X"], seed.identity); XCTAssertNil(paths["/nonexistent/f7/3X"])
        XCTAssertLessThan(elapsed, 1)
    }
    private func journalFolder() throws -> String { let u = root.appendingPathComponent("folder"); try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u.path }
    /// The fast version must agree with a plain replay for any order of file and folder moves.
    func testCompletedPathsMatchesAPlainReplay() throws {
        let fileIdentity = try Entry(try file("seed")).identity, parent = try Entry(try file("seed")).parent, folderIdentity = try Entry(journalFolder()).identity
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            func path() -> String { "/n/" + (0..<Int.random(in: 1...3, using: &generator)).map { _ in ["a", "b", "ab"].randomElement(using: &generator)! }.joined(separator: "/") }
            var steps: [Step] = [], expected: [String: Identity] = [:]
            for _ in 0..<12 {
                let source = path(), destination = (source as NSString).deletingLastPathComponent + "/" + ["a", "b", "ab", "c"].randomElement(using: &generator)!
                guard source != destination else { continue }
                let folder = Bool.random(using: &generator), identity = folder ? folderIdentity : fileIdentity
                steps.append(Step(source: source, destination: destination, identity: identity, parent: parent, done: true))
                if folder {
                    let moved = expected.filter { $0.key.hasPrefix(source + "/") }
                    for (p, _) in moved { expected[p] = nil }
                    for (p, i) in moved { expected[destination + p.dropFirst(source.count)] = i }
                }
                expected[source] = nil; expected[destination] = identity
            }
            try writeJournal(Journal(steps: steps))
            XCTAssertEqual(try engine().completedPaths, expected, "\(steps.map { ($0.source, $0.destination, $0.identity.folder) })")
        }
    }
    func testLaunchScalesWithCaseOnlyHistory() throws {
        let seed = try Entry(try file("seed")), batch = UUID()
        var steps: [Step] = []
        for i in 0..<8000 {
            let temporary = "/nonexistent/.batch-rename-\(UUID().uuidString)"
            steps.append(Step(source: "/nonexistent/clip\(i)", destination: temporary, identity: seed.identity, parent: seed.parent, batch: batch, done: true))
            steps.append(Step(source: temporary, destination: "/nonexistent/CLIP\(i)", identity: seed.identity, parent: seed.parent, batch: batch, done: true))
        }
        // One stranded hop at the end of the search order.
        steps.append(Step(source: "/nonexistent/last", destination: "/nonexistent/.batch-rename-\(UUID().uuidString)", identity: seed.identity, parent: seed.parent, batch: batch, done: true))
        try writeJournal(Journal(steps: steps))
        let start = Date(), e = try engine(), elapsed = Date().timeIntervalSince(start)
        print("LAUNCH with 8,000 case-only renames: \(elapsed) seconds")
        XCTAssertEqual(e.steps.count, 16_001); XCTAssertLessThan(elapsed, 1.5)
    }
}
