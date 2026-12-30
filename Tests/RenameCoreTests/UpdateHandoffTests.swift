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

    // MARK: Waiting for the helper

    /// A stand-in helper: a real process running `script` with the transaction as `$1`.
    private func helper(_ script: String, _ transaction: URL) throws -> Process {
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/sh"); process.arguments = ["-c", script, "helper", transaction.path]
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate() } }
        return process
    }
    private func wait(_ transaction: URL, _ process: Process, timeout: TimeInterval = 20) async -> (message: String?, seconds: TimeInterval) {
        let start = Date()
        do { try await UpdateHandoff.waitUntilReady(transaction, timeout: timeout) { process.isRunning }; return (nil, -start.timeIntervalSinceNow) }
        catch { return (error.localizedDescription, -start.timeIntervalSinceNow) }
    }
    func testWaitingEndsWhenReadyAndAllowsASlowHelper() async throws {
        let (_, transaction) = try fixture()
        // Slower than the previous fixed limit, scaled down: only a dead helper or the timeout ends the wait.
        let result = await wait(transaction, try helper("sleep 1; echo token > \"$1/ready\"; sleep 30", transaction))
        XCTAssertNil(result.message)
        XCTAssertGreaterThanOrEqual(UpdateHandoff.readyTimeout, 60)
    }
    func testHelperReasonIsShownPromptly() async throws {
        let (_, transaction) = try fixture()
        // The helper lingers, as it did behind its own alert.
        let lingering = await wait(transaction, try helper("printf 'Another instance is running.' > \"$1/failure.txt\"; sleep 30", transaction))
        XCTAssertEqual(lingering.message, "Another instance is running.")
        XCTAssertLessThan(lingering.seconds, 10)
        let exited = await wait(transaction, try helper("exit 1", transaction))
        XCTAssertEqual(exited.message, "Another instance is running.", "a reason written before exit is still used")
    }
    func testHelperThatStopsOrHangsWithoutAReason() async throws {
        let (_, transaction) = try fixture()
        let stopped = await wait(transaction, try helper("exit 1", transaction))
        XCTAssertEqual(stopped.message, "The update helper stopped before it could check this app. Nothing was changed. Try again.")
        XCTAssertLessThan(stopped.seconds, 10)
        let hung = await wait(transaction, try helper("sleep 30", transaction), timeout: 0.5)
        XCTAssertEqual(hung.message, "The update helper took too long to start. Nothing was changed. Try again.")
    }
    /// `ready` lets the app quit, but only a live helper can replace and reopen it. The helper never
    /// exits on its own between `ready` and the app quitting, so an exit there is a crash.
    func testAppDoesNotQuitForAHelperThatDiedAfterReady() async throws {
        let (_, transaction) = try fixture()
        let process = try helper("echo token > \"$1/ready\"; kill -KILL $$", transaction)
        process.waitUntilExit()
        let result = await wait(transaction, process)
        XCTAssertEqual(result.message, "The update helper stopped before it could check this app. Nothing was changed. Try again.")
        XCTAssertLessThan(result.seconds, 10)
    }
    /// Exactly one of the two processes shows the alert.
    func testOnlyOneProcessReportsAFailure() throws {
        let (original, transaction) = try fixture(), app = "/Applications/Batch Rename.app/Contents/MacOS/BatchRename"
        let failure = transaction.appendingPathComponent("failure.txt")
        XCTAssertFalse(UpdateHandoff.leaveFailureToApp("reason", transaction: transaction, parentPath: "/sbin/launchd", ownPath: app), "the app is gone, so the helper reports")
        XCTAssertFalse(UpdateHandoff.leaveFailureToApp("reason", transaction: transaction, parentPath: nil, ownPath: nil))
        XCTAssertFalse(exists(failure.path))
        XCTAssertTrue(UpdateHandoff.leaveFailureToApp("reason", transaction: nil, parentPath: app, ownPath: app), "the app reports the early exit itself")
        XCTAssertTrue(UpdateHandoff.leaveFailureToApp("reason", transaction: transaction, parentPath: app, ownPath: app))
        XCTAssertEqual(try String(contentsOf: failure, encoding: .utf8), "reason")
        try FileManager.default.removeItem(at: failure)
        try UpdateHandoff.announceReady(original: original, transaction: transaction, token: "token")
        XCTAssertFalse(UpdateHandoff.leaveFailureToApp("reason", transaction: transaction, parentPath: app, ownPath: app), "the app stops watching once ready exists")
        XCTAssertFalse(exists(failure.path))
    }

    // MARK: Engine health

    /// An update installed because the engine was failing must not be reported as failed when it
    /// still fails, but an engine that worked before the update has to work after it.
    func testAcknowledgmentComparesEngineHealthWithTheVersionBefore() throws {
        let (_, transaction) = try fixture()
        XCTAssertTrue(UpdateHealth.isAcceptable(engineHealthy: true, at: transaction))
        XCTAssertFalse(UpdateHealth.isAcceptable(engineHealthy: false, at: transaction), "the update broke a working engine")
        try UpdateHealth.recordEngineBeforeUpdate(healthy: true, at: transaction)
        XCTAssertFalse(UpdateHealth.isAcceptable(engineHealthy: false, at: transaction))
        try UpdateHealth.recordEngineBeforeUpdate(healthy: false, at: transaction)
        XCTAssertTrue(UpdateHealth.isAcceptable(engineHealthy: false, at: transaction), "no worse than before")
        XCTAssertTrue(UpdateHealth.isAcceptable(engineHealthy: true, at: transaction))
    }
    #if DIRECT_UI_TESTS
    @MainActor func testUpdateCheckContinuesWhenTheEngineIsUnhealthy() async throws {
        let journal = URL(fileURLWithPath: try file("invalid.json", contents: "invalid journal")), previous = AppDelegate.model
        defer { AppDelegate.model = previous }
        let model = makeModel(journal)
        AppDelegate.model = model
        XCTAssertFalse(model.startupHealthy)
        try await AppUpdater().waitForIdle()
    }
    #endif
}
