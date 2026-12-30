import XCTest
import Darwin
@testable import RenameCore

final class UpdateHandoffTests: ScratchTestCase {
    /// A small signed app and an empty transaction beside it.
    private func fixture() throws -> (original: URL, transaction: URL) {
        let original = root.appendingPathComponent("Batch Rename.app"), transaction = root.appendingPathComponent(UpdateTransactions.prefix + UUID().uuidString)
        try makeApp(original, version: "1.4.0")
        try FileManager.default.createDirectory(at: transaction, withIntermediateDirectories: false)
        return (original, transaction)
    }
    private func makeApp(_ app: URL, version: String) throws {
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: app.appendingPathComponent("Contents/MacOS/BatchRename"))
        try Data("resource".utf8).write(to: app.appendingPathComponent("Contents/Resources/data"))
        let info: [String: Any] = ["CFBundleIdentifier": UpdateFixture.bundleIdentifier, "CFBundleShortVersionString": version, "CFBundleVersion": "14", "CFBundleExecutable": "BatchRename", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        try UpdateInstaller.run("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", app.path])
    }

    // MARK: Reopening the original

    /// The app quits once `ready` exists, so everything needed to reopen it must exist by then.
    func testOriginalCanBeReopenedAsSoonAsTheHelperIsReady() throws {
        let (original, transaction) = try fixture()
        XCTAssertFalse(UpdateHandoff.canReopen(original, transaction: transaction, others: .none), "nothing recorded")
        try UpdateHandoff.announceReady(original: original, transaction: transaction, token: "token")
        XCTAssertEqual(try String(contentsOf: transaction.appendingPathComponent("ready"), encoding: .utf8), "token")
        XCTAssertTrue(UpdateHandoff.canReopen(original, transaction: transaction, others: .none))
        XCTAssertTrue(UpdateHandoff.canReopen(original, transaction: transaction, others: .uncertain), "an unclear process list must not leave the untouched app closed")
        XCTAssertFalse(UpdateHandoff.canReopen(original, transaction: transaction, others: .running), "already open")
    }
    func testReadyIsNotAnnouncedForAnOriginalThatCannotBeVerified() throws {
        let (original, transaction) = try fixture()
        try Data("changed".utf8).write(to: original.appendingPathComponent("Contents/Resources/data"))
        XCTAssertThrowsError(try UpdateHandoff.announceReady(original: original, transaction: transaction, token: "token"))
        XCTAssertFalse(exists(transaction.appendingPathComponent("ready").path))
    }
    func testNeverReopensACandidateOrAChangedOriginal() throws {
        let (original, transaction) = try fixture(), backup = transaction.appendingPathComponent("previous.app")
        try UpdateHandoff.announceReady(original: original, transaction: transaction, token: "token")
        try FileManager.default.moveItem(at: original, to: backup)
        XCTAssertFalse(UpdateHandoff.canReopen(original, transaction: transaction, others: .none), "missing")
        try makeApp(original, version: "1.5.0")
        XCTAssertFalse(UpdateHandoff.canReopen(original, transaction: transaction, others: .none), "candidate")
        // Restored after a failed launch: fine, unless another copy might be running.
        try FileManager.default.removeItem(at: original)
        try FileManager.default.copyItem(at: backup, to: original)
        XCTAssertTrue(UpdateHandoff.canReopen(original, transaction: transaction, others: .none))
        XCTAssertFalse(UpdateHandoff.canReopen(original, transaction: transaction, others: .uncertain), "the candidate may still be running")
        try Data("changed".utf8).write(to: original.appendingPathComponent("Contents/Resources/data"))
        XCTAssertFalse(UpdateHandoff.canReopen(original, transaction: transaction, others: .none), "signature no longer matches")
    }
}
