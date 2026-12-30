import Foundation
import AppKit
import Darwin
import RenameCore

/// Persisted helper input. Field names and types are shared with installed 0.1.x helpers and
/// with `UpdateTransactions` housekeeping; do not rename them.
struct InstallPlan: Codable {
    let original: URL
    let transaction: URL
    let manifest: UpdateManifest
    let parent: Int32
    let token: String
    let parentLaunch: Date
}

@MainActor final class AppUpdater: ObservableObject {
    @Published var busy = false
    private(set) var checkedAtStartup = false
    func checkAtStartup() {
        guard !checkedAtStartup else { return }
        checkedAtStartup = true
        check(automatic: true)
    }
    /// Engine health is deliberately not required: an update may be the fix for an engine that cannot start.
    func waitForIdle() async throws {
        while AppDelegate.model?.busy == true {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
    func check(automatic: Bool = false) {
        guard !busy else { return }
        busy = true
        Task {
            var installationModel: Model?
            defer { installationModel?.endInstallation(); busy = false }
            do {
                let config = try UpdateConfiguration.load()
                let fetcher = UpdateFetcher()
                let manifest = try JSONDecoder().decode(UpdateManifest.self, from: await fetcher.fetch(config.manifestURL, limit: 65536))
                let os = ProcessInfo.processInfo.operatingSystemVersion
                let sequences = UpdateSequenceStore()
                let payload = try UpdatePolicy.validate(manifest, trust: config.trust, currentVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "", osVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)", allowCurrent: true, highestSequence: sequences.highest)
                sequences.record(payload)
                try await waitForIdle()
                if UpdatePolicy.sameVersion(manifest.version, Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) {
                    guard !automatic else { return }
                    let alert = NSAlert(); alert.messageText = "Batch Rename is up to date"; alert.runModal(); return
                }
                let alert = NSAlert(); alert.messageText = "Install Batch Rename \(manifest.version)?"
                alert.informativeText = "The app will quit and reopen. Your current app will be retained in a backup beside it."
                alert.addButton(withTitle: "Install and Restart"); alert.addButton(withTitle: "Later")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                guard let model = AppDelegate.model, model.beginInstallation() else { throw RenameError("Wait for the current file operation to finish, then check again.") }
                installationModel = model
                // Location is checked before downloading; the archive streams to disk while hashing.
                let original = Bundle.main.bundleURL
                let transaction = try await UpdateTransactions.prepare(original: original, manifest: manifest) {
                    try await fetcher.download(manifest.downloadURL, to: $0, limit: 256 * 1024 * 1024)
                }
                let process = Process()
                do {
                    guard AppDelegate.model?.busy != true else { throw RenameError("Wait for the current file operation to finish, then check again.") }
                    guard let parentLaunch = NSRunningApplication.current.launchDate else { throw RenameError("Cannot establish parent identity; original retained.") }
                    try Self.requireOnlyInstance(original, allowed: [getpid()])
                    let plan = InstallPlan(original: original, transaction: transaction, manifest: manifest, parent: getpid(), token: UUID().uuidString, parentLaunch: parentLaunch)
                    try UpdateHealth.recordEngineBeforeUpdate(healthy: model.startupHealthy, at: transaction)
                    let planURL = transaction.appendingPathComponent("plan.json")
                    try JSONEncoder().encode(plan).write(to: planURL, options: .withoutOverwriting)
                    process.executableURL = Bundle.main.executableURL; process.arguments = ["--update-install", planURL.path]
                    try process.run()
                } catch {
                    // No helper owns the transaction yet, so nothing in it is needed for recovery.
                    UpdateTransactions.discard(transaction)
                    throw error
                }
                do { try await UpdateHandoff.waitUntilReady(transaction) { process.isRunning } }
                catch {
                    // Nothing was replaced: the helper only does that after this app has quit.
                    if await Self.stop(process), !UpdateTransactions.hasBackup(transaction) { UpdateTransactions.discard(transaction) }
                    throw error
                }
                NSApplication.shared.terminate(nil)
            } catch {
                // Startup failures are silent; failures after accepting installation are actionable.
                guard !automatic || installationModel != nil else { return }
                while AppDelegate.model?.busy == true { try? await Task.sleep(nanoseconds: 100_000_000) }
                let alert = NSAlert(); alert.messageText = "Update not installed"; alert.informativeText = error.localizedDescription; alert.runModal()
            }
        }
    }
    /// True once the helper has exited.
    private static func stop(_ process: Process) async -> Bool {
        if process.isRunning { process.terminate() }
        for attempt in 0..<50 where process.isRunning {
            if attempt == 25 { kill(process.processIdentifier, SIGKILL) }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return !process.isRunning
    }
    // Invalid fixture configuration must never fall back to the user's undo history.
    nonisolated static func loadFixtureJournal(bundle: Bundle = .main) throws -> URL? {
        guard let resource = bundle.url(forResource: "LifecycleFixture", withExtension: "json") else { return nil }
        let app = bundle.bundleURL
        guard let scratch = ProcessInfo.processInfo.environment["BATCH_RENAME_SCRATCH"] ?? ProcessInfo.processInfo.environment["TMPDIR"],
              app.path.hasPrefix(URL(fileURLWithPath: scratch).standardizedFileURL.path + "/") else { throw RenameError("Fixture app is outside physical scratch") }
        try UpdateInstaller.physical(app)
        let values = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: resource))
        guard let path = values["journal"] else { throw RenameError("Missing fixture journal") }
        let journal = URL(fileURLWithPath: path)
        let parent = app.deletingLastPathComponent().standardizedFileURL.path
        guard journal.standardizedFileURL.path.hasPrefix(parent + "/") else { throw RenameError("Fixture journal escapes fixture directory") }
        // Resolve each existing ancestor too: Foundation can leave a nonexistent leaf unresolved.
        var ancestor = journal
        while ancestor.path != "/" {
            // Inspect only inode metadata. Foundation's attributesOfItem also reads
            // extended attributes, which can block startup on external volumes.
            var metadata = stat()
            if lstat(ancestor.path, &metadata) == 0 {
                guard metadata.st_mode & UInt16(S_IFMT) != UInt16(S_IFLNK) else { throw RenameError("Fixture journal contains a symbolic link") }
            } else if errno != ENOENT {
                throw RenameError("Cannot inspect fixture journal ancestor")
            }
            try UpdateInstaller.physical(ancestor)
            ancestor.deleteLastPathComponent()
        }
        return journal
    }
    nonisolated static var fixtureJournal: URL? { try? loadFixtureJournal() }

    static func reportFixture(_ phase: String) {
        guard let journal = fixtureJournal else { return }
        do {
            let directory = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("lifecycle-status")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        } catch { /* The directory may already exist. The report write below still must succeed. */ }
        do {
            let report: [String: Any] = ["pid": Int(getpid()), "phase": phase,
                "app": Bundle.main.bundleURL.path, "journal": journal.path,
                "healthy": AppDelegate.model?.startupHealthy == true,
                "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""]
            let target = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("lifecycle-status/\(getpid()).json")
            try JSONSerialization.data(withJSONObject: report, options: .sortedKeys).write(to: target, options: .atomic)
        } catch { fputs("Fixture report failed (\(phase)): \(error)\n", stderr) }
    }
    /// LaunchServices omits direct executable launches, so the kernel's process list is checked too.
    nonisolated static func requireOnlyInstance(_ original: URL, allowed: Set<pid_t>) throws {
        try UpdateProcesses.requireOnlyInstance(original, allowed: allowed, registered: registeredInstances(original))
    }
    nonisolated private static func registeredInstances(_ original: URL) -> [pid_t] {
        NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.standardizedFileURL == original.standardizedFileURL }.map(\.processIdentifier)
    }
    nonisolated static func install(_ path: String) throws {
        let plan = try JSONDecoder().decode(InstallPlan.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard plan.original == Bundle.main.bundleURL, plan.transaction.deletingLastPathComponent() == plan.original.deletingLastPathComponent(), plan.transaction.lastPathComponent.hasPrefix(".batch-rename-update-") else { throw RenameError("Invalid install plan") }
        try UpdateInstaller.physical(plan.transaction)
        let start = UpdateProcesses.startTime(plan.parent)
        guard plan.parent > 1, plan.parent != getpid(), UUID(uuidString: plan.token) != nil,
              let parent = NSRunningApplication(processIdentifier: plan.parent),
              parent.bundleURL == plan.original, parent.executableURL == Bundle.main.executableURL,
              parent.launchDate == plan.parentLaunch, !parent.isTerminated, let parentStart = start else { throw RenameError("Parent identity could not be verified. Original retained.") }
        try requireOnlyInstance(plan.original, allowed: [plan.parent, getpid()])
        let config = try UpdateConfiguration.load()
        let os = ProcessInfo.processInfo.operatingSystemVersion
        try UpdatePolicy.validate(plan.manifest, trust: config.trust, currentVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "", osVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)", highestSequence: UpdateSequenceStore().highest)
        // One mapped read: the archive is hashed and extracted from the same bytes.
        let archive = try Data(contentsOf: plan.transaction.appendingPathComponent("release.zip"), options: .alwaysMapped)
        try UpdatePolicy.validateArchive(archive, manifest: plan.manifest)
        // Re-extract authenticated bytes in the helper, never trust an earlier staged directory.
        let stage = plan.transaction.appendingPathComponent("install")
        try UpdateArchive.extract(archive, to: stage)
        let app = stage.appendingPathComponent("Batch Rename.app")
        try UpdateInstaller.validateBundle(app, manifest: plan.manifest)
        try UpdateHandoff.announceReady(original: plan.original, transaction: plan.transaction, token: plan.token)
        // Ask the kernel, not NSRunningApplication, which can drop the app shortly before it has exited.
        for _ in 0..<120 where UpdateProcesses.isRunning(plan.parent, startedAt: parentStart) { Thread.sleep(forTimeInterval: 0.5) }
        guard !UpdateProcesses.isRunning(plan.parent, startedAt: parentStart) else { throw RenameError("The app did not quit. Original retained.") }
        try requireOnlyInstance(plan.original, allowed: [getpid()])
        let backup = plan.transaction.appendingPathComponent("previous.app")
        guard UpdateHandoff.isUnchanged(plan.original, since: plan.transaction) else { throw RenameError("This app changed while it was quitting. Original retained.") }
        let fixtureLaunchFailure = fixtureJournal != nil && FileManager.default.fileExists(atPath: plan.original.appendingPathComponent("Contents/Resources/FixtureLaunchFailure").path)
        try UpdateInstaller.replace(original: plan.original, staged: app, backup: backup) {
            if fixtureLaunchFailure {
                try UpdateInstaller.run("/usr/bin/open", ["-g", plan.transaction.appendingPathComponent("missing-fixture.app").path])
                throw RenameError("Fixture launch unexpectedly succeeded")
            }
            try UpdateInstaller.run("/usr/bin/open", ["-g", "-n", plan.original.path, "--args", "--update-health", path, plan.token])
        }
        for _ in 0..<(fixtureJournal == nil ? 120 : 12) {
            if UpdateHealth.confirmed(at: plan.transaction, token: plan.token) { return }
            Thread.sleep(forTimeInterval: 0.5)
        }
        // open success is not startup success. Leave both versions available rather than racing a live app.
        throw RenameError("Startup was not acknowledged. Quit the updated app and recover the previous version from \(backup.path).")
    }
    nonisolated private static func validatedPlan(_ path: String) -> InstallPlan? {
        guard let plan = try? JSONDecoder().decode(InstallPlan.self, from: Data(contentsOf: URL(fileURLWithPath: path))),
              plan.original == Bundle.main.bundleURL,
              plan.transaction.deletingLastPathComponent() == plan.original.deletingLastPathComponent(),
              plan.transaction.lastPathComponent.hasPrefix(".batch-rename-update-"),
              (try? UpdateInstaller.physical(plan.transaction)) != nil else { return nil }
        return plan
    }
    @MainActor static func installFailed(_ path: String, error: Error) {
        var detail = error.localizedDescription
        let plan = validatedPlan(path)
        if UpdateHandoff.leaveFailureToApp(detail, transaction: plan?.transaction, parentPath: UpdateProcesses.path(of: getppid()), ownPath: UpdateProcesses.path(of: getpid())) {
            fputs("Update install failed: \(detail)\n", stderr); return
        }
        let replaced = plan.map { UpdateTransactions.hasBackup($0.transaction) } ?? false
        var appShowsNotice = false
        if let plan {
            // Without previous.app nothing was replaced, so there is nothing to recover.
            if replaced {
                detail += "\n\nYour previous version is saved in \(plan.transaction.path). To restore it, quit all Batch Rename windows, then move previous.app back to \(plan.original.path)."
                appShowsNotice = UpdateTransactions.recordRecovery(detail, in: plan.transaction)
            }
            // Reopen the original if it was never replaced or replace() restored it. Never open the candidate.
            // -n, because LaunchServices could otherwise activate this helper instead.
            let others = UpdateProcesses.otherInstance(of: plan.original, allowed: [getpid()], registered: registeredInstances(plan.original))
            if UpdateHandoff.canReopen(plan.original, transaction: plan.transaction, others: others) {
                do { try UpdateInstaller.run("/usr/bin/open", ["-g", "-n", plan.original.path]) } catch { appShowsNotice = false }
            } else { appShowsNotice = false }
        }
        fputs("Update install failed: \(detail)\n", stderr)
        // The reopened app shows the recorded notice, so a second alert here would repeat it.
        // Fixture runs persist the same notice without presenting a modal dialog or stealing focus.
        if appShowsNotice || fixtureJournal != nil { return }
        let alert = NSAlert(); alert.messageText = replaced ? "Update needs attention" : "Update not installed"; alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        if replaced { alert.addButton(withTitle: "Show Recovery Files") }
        if alert.runModal() == .alertSecondButtonReturn, let plan {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: plan.transaction.path)
        }
    }
    private static var showedRecovery = false
    /// Shown on each launch until dismissed. Dismiss removes only the marker; backups stay.
    static func showRecoveryNotice() {
        guard !showedRecovery else { return }; showedRecovery = true
        let original = Bundle.main.bundleURL
        for (transaction, notice) in UpdateTransactions.recoveryNotices(original: original) {
            if fixtureJournal != nil { AppDelegate.model?.message = "Update recovery needed. " + notice; continue }
            let alert = NSAlert(); alert.messageText = "Previous update needs attention"
            alert.informativeText = notice + "\n\nDismiss removes only this notice. Backups and recovery files stay in \(transaction.path)."
            alert.addButton(withTitle: "Show in Finder"); alert.addButton(withTitle: "Dismiss")
            if alert.runModal() == .alertSecondButtonReturn {
                do { try UpdateTransactions.dismissRecovery(transaction, original: original) }
                catch { AppDelegate.model?.message = "Update recovery notice could not be dismissed: \(error.localizedDescription)" }
            } else {
                AppDelegate.model?.message = "Update recovery needed. " + notice
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: transaction.path)
            }
        }
    }
    private static var cleanedUp = false
    static func acknowledge() {
        guard let model = AppDelegate.model else { return }
        let args = CommandLine.arguments
        var active: URL?
        if args.count == 4, args[1] == "--update-health" {
            do {
                let plan = try JSONDecoder().decode(InstallPlan.self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
                active = plan.transaction
                guard plan.original == Bundle.main.bundleURL, plan.token == args[3], UpdatePolicy.sameVersion(plan.manifest.version, Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String),
                      plan.transaction.deletingLastPathComponent() == plan.original.deletingLastPathComponent() else { throw RenameError("Install plan does not describe this app") }
                try UpdateInstaller.physical(plan.transaction)
                try UpdateInstaller.validateBundle(plan.original, manifest: plan.manifest)
                try UpdateHealth.acknowledge(at: plan.transaction, token: args[3], expectedToken: plan.token, healthy: UpdateHealth.isAcceptable(engineHealthy: model.startupHealthy, at: plan.transaction))
            } catch { /* No acknowledgment means the backup remains available for recovery. */ }
        }
        // Housekeeping runs once per healthy launch, after any acknowledgment above.
        guard model.startupHealthy, !cleanedUp else { return }; cleanedUp = true
        let original = Bundle.main.bundleURL, info = Bundle.main.infoDictionary
        // Before clearing markers, which would make an old attempt look recent.
        UpdateTransactions.removeFailedAttempts(original: original, active: active)
        UpdateTransactions.clearResolvedRecovery(original: original, runningVersion: info?["CFBundleShortVersionString"] as? String, runningBuild: info?["CFBundleVersion"] as? String)
        UpdateTransactions.cleanUpAfterHealthyLaunch(original: original)
    }
}
