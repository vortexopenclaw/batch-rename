import Foundation
import Darwin
import CryptoKit

public struct UpdateConfiguration: Codable {
    public let manifestURL: URL
    public let downloadURL: URL
    public let publicKey: String
    public var trust: UpdateTrust { UpdateTrust(publicKey: Data(base64Encoded: publicKey) ?? Data(), downloadURL: downloadURL) }
    public static func load(bundle: Bundle = .main) throws -> Self {
        guard let url = bundle.url(forResource: "UpdateConfiguration", withExtension: "json") else { throw RenameError("This build has no update service configured.") }
        let config = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        for url in [config.manifestURL, config.downloadURL] {
            guard url.scheme == "https", url.host != nil, url.user == nil, url.password == nil, url.fragment == nil else { throw RenameError("Invalid update endpoint") }
        }
        guard Data(base64Encoded: config.publicKey)?.count == 32 else { throw RenameError("Invalid update public key") }
        return config
    }
}

/// Redirects are rejected: only the two explicitly configured HTTPS endpoints are contacted.
public final class UpdateFetcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public let userAgent: String
    let retryDelays: [TimeInterval]
    public init(userAgent: String, retryDelays: [TimeInterval] = [1, 3]) { self.userAgent = userAgent; self.retryDelays = retryDelays }
    public convenience init(bundle: Bundle = .main) { self.init(userAgent: Self.userAgent(info: bundle.infoDictionary)) }
    /// Identifies the running bundle; malformed metadata is reported as `unknown`, never copied into the header.
    public static func userAgent(info: [String: Any]?) -> String {
        let version = (info?["CFBundleShortVersionString"] as? String).flatMap { UpdatePolicy.version($0) != nil ? $0 : nil } ?? "unknown"
        let build = (info?["CFBundleVersion"] as? String).flatMap { !$0.isEmpty && $0.utf8.allSatisfy({ (48...57).contains($0) }) ? $0 : nil } ?? "unknown"
        return "BatchRename/\(version) (\(build)) CFNetwork/Darwin"
    }
    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    /// The server answered, but with a status that says to try again.
    private struct Unavailable: Error {}
    private static let transientCodes: Set<URLError.Code> = [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed]
    /// Repeats `attempt` only for connection problems and busy servers, once per entry in `retryDelays`.
    /// Rejected content, other statuses, and cancellation end it at once.
    func retrying<T>(_ attempt: () async throws -> T) async throws -> T {
        var delays = retryDelays.makeIterator()
        while true {
            try Task.checkCancellation()
            do { return try await attempt() }
            catch let error where error is Unavailable || (error as? URLError).map({ Self.transientCodes.contains($0.code) }) == true {
                guard let delay = delays.next() else { throw RenameError("The update server could not be reached. Try again in a few minutes.") }
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }
    func open(_ url: URL, limit: Int, configuration: URLSessionConfiguration) async throws -> (URLSession.AsyncBytes, URLSession) {
        guard url.scheme == "https" else { throw RenameError("HTTPS is required") }
        configuration.timeoutIntervalForRequest = 30; configuration.timeoutIntervalForResource = 180
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, application/zip, application/octet-stream", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            if let status = (response as? HTTPURLResponse)?.statusCode, status == 429 || (500...599).contains(status) { throw Unavailable() }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, response.expectedContentLength <= limit else { throw RenameError("Update download rejected") }
            return (bytes, session)
        } catch { session.invalidateAndCancel(); throw error }
    }
    public func fetch(_ url: URL, limit: Int, configuration: URLSessionConfiguration = .ephemeral) async throws -> Data {
        try await retrying { try await fetchOnce(url, limit: limit, configuration: configuration) }
    }
    private func fetchOnce(_ url: URL, limit: Int, configuration: URLSessionConfiguration) async throws -> Data {
        let (bytes, session) = try await open(url, limit: limit, configuration: configuration)
        defer { session.invalidateAndCancel() }
        var data = Data()
        for try await byte in bytes { guard data.count < limit else { throw RenameError("Update exceeds size limit") }; data.append(byte) }
        return data
    }
}

extension UpdateFetcher {
    /// Streams to a new owner-only file while hashing, so memory stays bounded by one chunk.
    /// Returns the lowercase hex SHA-256. Refuses existing paths and links; removes partial output on failure.
    public func download(_ url: URL, to file: URL, limit: Int, configuration: URLSessionConfiguration = .ephemeral) async throws -> String {
        // Each attempt creates the file and removes it on failure, so a retry never appends.
        try await retrying { try await downloadOnce(url, to: file, limit: limit, configuration: configuration) }
    }
    private func downloadOnce(_ url: URL, to file: URL, limit: Int, configuration: URLSessionConfiguration) async throws -> String {
        let descriptor = Darwin.open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw RenameError("Cannot create update download file: \(errno)") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            let (bytes, session) = try await open(url, limit: limit, configuration: configuration)
            defer { session.invalidateAndCancel() }
            var hasher = SHA256(), buffer = Data(), total = 0
            let chunk = 64 * 1024
            buffer.reserveCapacity(chunk)
            func flush() throws { hasher.update(data: buffer); try handle.write(contentsOf: buffer); buffer.removeAll(keepingCapacity: true) }
            for try await byte in bytes {
                total += 1
                guard total <= limit else { throw RenameError("Update exceeds size limit") }
                buffer.append(byte)
                if buffer.count == chunk { try flush() }
            }
            try flush()
            try handle.close()
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        } catch {
            try? handle.close()
            unlink(file.path)
            throw error
        }
    }
}

/// Finds other running copies of the app. Fails closed when a copy might be running.
public enum UpdateProcesses {
    public enum Finding { case none, running, uncertain }
    public static func requireOnlyInstance(_ original: URL, allowed: Set<pid_t>, registered: [pid_t]) throws {
        switch otherInstance(of: original, allowed: allowed, registered: registered) {
        case .none: return
        case .running: throw RenameError("Another instance of this app is running. Quit all instances and retry. Original retained.")
        case .uncertain: throw RenameError("Cannot verify all running processes. Quit other instances and retry. Original retained.")
        }
    }
    /// `registered` holds the LaunchServices process IDs for `original`.
    public static func otherInstance(of original: URL, allowed: Set<pid_t>, registered: [pid_t]) -> Finding {
        let bytes = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0)
        guard bytes > 0 else { return .uncertain }
        var pids = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.size + 128)
        let capacity = pids.count * MemoryLayout<pid_t>.size
        let used = pids.withUnsafeMutableBytes { proc_listpids(UInt32(PROC_UID_ONLY), getuid(), $0.baseAddress, Int32(capacity)) }
        guard used > 0, used < capacity else { return .uncertain }
        let executable = original.appendingPathComponent("Contents/MacOS/BatchRename").path
        var finding = Finding.none
        for pid in pids.prefix(Int(used) / MemoryLayout<pid_t>.size) where pid > 0 && !allowed.contains(pid) {
            if let path = path(of: pid) {
                if path == executable { return .running }
            } else if mightBeBatchRename(pid) { finding = .uncertain }
        }
        // LaunchServices can still list an app that has already exited.
        if registered.contains(where: { !allowed.contains($0) && !hasExited($0) }) { return .running }
        return finding
    }
    public static func path(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
    }
    /// True only when the kernel confirms the exit. Uncertainty counts as still running.
    public static func hasExited(_ pid: pid_t) -> Bool {
        if kill(pid, 0) != 0 && errno == ESRCH { return true }
        if case .gone = kernel(pid) { return true }
        return false
    }
    /// Kernel start time, which together with the ID identifies one process.
    public static func startTime(_ pid: pid_t) -> Date? {
        guard case .process(let info) = kernel(pid) else { return nil }
        let time = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / 1_000_000)
    }
    /// False once that exact process has exited, even if its ID has been reused.
    public static func isRunning(_ pid: pid_t, startedAt start: Date) -> Bool {
        if hasExited(pid) { return false }
        guard let current = startTime(pid) else { return !hasExited(pid) }
        return current == start
    }
    enum Kernel { case gone, process(kinfo_proc), unknown }
    /// A zombie counts as gone: it has exited and only its exit status remains.
    static func kernel(_ pid: pid_t) -> Kernel {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride, name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0 else { return .unknown }
        return size == 0 || Int32(info.kp_proc.p_stat) == SZOMB ? .gone : .process(info)
    }
    /// For a process without a readable path, such as one whose binary was deleted.
    /// `p_comm` is the executed file name, so other programs can be ruled out.
    private static func mightBeBatchRename(_ pid: pid_t) -> Bool {
        switch kernel(pid) {
        case .gone: return false
        case .unknown: return true
        case .process(let info):
            let name = withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return name.isEmpty || name == "BatchRename"
        }
    }
}

/// Hidden `.batch-rename-update-UUID` directories beside the app.
public enum UpdateTransactions {
    public static let prefix = ".batch-rename-update-"
    /// Refuses translocated, linked, or unwritable installations before anything is downloaded.
    public static func checkInstallLocation(_ original: URL) throws {
        // First, because translocated paths also fail the link check below.
        guard !original.path.contains("/AppTranslocation/") else { throw RenameError("Move Batch Rename to the Applications folder and reopen it, then check for updates again.") }
        try UpdateInstaller.physical(original)
        let parent = original.deletingLastPathComponent()
        guard original.pathExtension == "app",
              access(parent.path, W_OK) == 0, access(original.path, W_OK) == 0 else { throw RenameError("Move the app to a writable installation folder before updating.") }
    }
    /// Creates a private transaction holding only the authenticated `release.zip`.
    /// The parent validates a scratch extraction and deletes it; the helper extracts again.
    /// Any failure removes the whole transaction, since no helper can be using it yet.
    public static func prepare(original: URL, manifest: UpdateManifest, download: (URL) async throws -> String) async throws -> URL {
        try checkInstallLocation(original)
        let transaction = original.deletingLastPathComponent().appendingPathComponent(prefix + UUID().uuidString)
        try FileManager.default.createDirectory(at: transaction, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let archive = transaction.appendingPathComponent("release.zip")
            guard try await download(archive) == manifest.sha256 else { throw RenameError("Update checksum mismatch.") }
            let stage = transaction.appendingPathComponent("stage")
            try UpdateArchive.extract(Data(contentsOf: archive, options: .alwaysMapped), to: stage)
            try UpdateInstaller.validateBundle(stage.appendingPathComponent("Batch Rename.app"), manifest: manifest)
            try FileManager.default.removeItem(at: stage)
            return transaction
        } catch {
            discard(transaction)
            throw error
        }
    }
    /// Fields of the app's `plan.json` (written by this and earlier helpers) used for housekeeping.
    struct Record: Decodable { let original: URL; let transaction: URL; let token: String; let manifest: UpdateManifest }
    static let recoveryMarker = "NEEDS-RECOVERY.txt"
    static func same(_ a: URL, _ b: URL) -> Bool { a.standardizedFileURL.path == b.standardizedFileURL.path }
    /// Physical transactions beside `original` whose plan names this app and this directory.
    static func records(original: URL) -> [(URL, Record)] {
        let parent = original.deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { return [] }
        return names.filter { $0.hasPrefix(prefix) }.compactMap { name in
            let directory = parent.appendingPathComponent(name, isDirectory: true)
            var metadata = stat()
            guard lstat(directory.path, &metadata) == 0, metadata.st_mode & UInt16(S_IFMT) == UInt16(S_IFDIR), (try? UpdateInstaller.physical(directory)) != nil,
                  let data = try? Data(contentsOf: directory.appendingPathComponent("plan.json")),
                  let record = try? JSONDecoder().decode(Record.self, from: data),
                  same(record.original, original), same(record.transaction, directory) else { return nil }
            return (directory, record)
        }
    }
    static func needsRecovery(_ directory: URL) -> Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent(recoveryMarker).path) }
    /// The original app was moved aside, so something was replaced. Any doubt counts as a backup.
    public static func hasBackup(_ directory: URL) -> Bool { !isMissing(directory.appendingPathComponent("previous.app")) }
    static func isMissing(_ url: URL) -> Bool { var metadata = stat(); return lstat(url.path, &metadata) != 0 && errno == ENOENT }
    /// Records that the user may have to restore the previous app.
    @discardableResult
    public static func recordRecovery(_ notice: String, in transaction: URL) -> Bool {
        guard hasBackup(transaction) else { return false }
        return (try? Data(notice.utf8).write(to: transaction.appendingPathComponent(recoveryMarker), options: .atomic)) != nil
    }
    /// After a healthy launch: keep the acknowledged transaction with the highest manifest build, and
    /// any whose manifest matches the app now at `original` (its backup is the only rollback), removing
    /// their downloads and staging. Order never depends on file dates, which clock skew can corrupt.
    /// Unacknowledged, recovery-flagged, foreign, or unreadable transactions are never touched.
    public static func cleanUpAfterHealthyLaunch(original: URL) {
        let info = NSDictionary(contentsOf: original.appendingPathComponent("Contents/Info.plist"))
        let runningVersion = info?["CFBundleShortVersionString"] as? String, runningBuild = info?["CFBundleVersion"] as? String
        let acknowledged = records(original: original).compactMap { directory, record -> (URL, Record, Int)? in
            guard UpdateHealth.confirmed(at: directory, token: record.token), !needsRecovery(directory),
                  let build = Int(record.manifest.build) else { return nil }
            return (directory, record, build)
        }.sorted { $0.2 > $1.2 }
        for (index, (directory, record, _)) in acknowledged.enumerated() {
            let running = UpdatePolicy.sameVersion(record.manifest.version, runningVersion) && record.manifest.build == runningBuild
            if index == 0 || running {
                for remnant in remnants { try? FileManager.default.removeItem(at: directory.appendingPathComponent(remnant)) }
            } else {
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }
    static let remnants = ["release.zip", "install", "stage"]
    /// Small files that mean nothing once an attempt has replaced nothing.
    static let attemptRecords: Set<String> = ["plan.json", "ready", "original-info.plist", "original-code.sha256", UpdateHandoff.failureFile, UpdateHealth.engineFailedBefore, recoveryMarker]
    static let failedAttemptAge: TimeInterval = 24 * 60 * 60
    /// Removes the leftovers of attempts that replaced nothing, once nothing in them has changed for a day.
    /// Anything unknown stays: a backup, an acknowledgment, another app's or an unreadable plan, or extra files.
    public static func removeFailedAttempts(original: URL, active: URL?, now: Date = Date()) {
        let parent = original.deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { return }
        let ours = Set(records(original: original).map(\.0.lastPathComponent))
        for name in names where name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil {
            let directory = parent.appendingPathComponent(name, isDirectory: true)
            var metadata = stat()
            guard active?.lastPathComponent != name,
                  lstat(directory.path, &metadata) == 0, metadata.st_mode & UInt16(S_IFMT) == UInt16(S_IFDIR), metadata.st_uid == getuid(),
                  (try? UpdateInstaller.physical(directory)) != nil,
                  // A download interrupted before the plan was written has no plan at all.
                  ours.contains(name) || isMissing(directory.appendingPathComponent("plan.json")),
                  isMissing(directory.appendingPathComponent("healthy")), !hasBackup(directory),
                  let newest = newestChange(in: directory), now.timeIntervalSince(newest) > failedAttemptAge else { continue }
            for remnant in remnants { try? FileManager.default.removeItem(at: directory.appendingPathComponent(remnant)) }
            guard let left = try? FileManager.default.contentsOfDirectory(atPath: directory.path), attemptRecords.isSuperset(of: left) else { continue }
            for record in left { unlink(directory.appendingPathComponent(record).path) }
            // Fails harmlessly if anything new appeared.
            rmdir(directory.path)
        }
    }
    /// Latest modification of the folder or a direct entry. Nil when any of them cannot be read.
    private static func newestChange(in directory: URL) -> Date? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return nil }
        var newest = Date.distantPast
        for path in [directory.path] + names.map({ directory.appendingPathComponent($0).path }) {
            var metadata = stat()
            guard lstat(path, &metadata) == 0 else { return nil }
            newest = max(newest, Date(timeIntervalSince1970: TimeInterval(metadata.st_mtimespec.tv_sec)))
        }
        return newest
    }
    /// Clears the recovery marker when the running app is the acknowledged result of that transaction
    /// (for example, the helper timed out before a slow but successful startup acknowledged), or when
    /// nothing was replaced. Versions through 0.1.4 also wrote the marker in that second case.
    public static func clearResolvedRecovery(original: URL, runningVersion: String?, runningBuild: String?) {
        for (directory, record) in records(original: original) where needsRecovery(directory) {
            let isResult = UpdateHealth.confirmed(at: directory, token: record.token)
                && UpdatePolicy.sameVersion(record.manifest.version, runningVersion) && record.manifest.build == runningBuild
            guard isResult || !hasBackup(directory) else { continue }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(recoveryMarker))
        }
    }
    public static func recoveryNotices(original: URL) -> [(transaction: URL, notice: String)] {
        records(original: original).compactMap { directory, _ in
            guard hasBackup(directory), let notice = try? String(contentsOf: directory.appendingPathComponent(recoveryMarker), encoding: .utf8) else { return nil }
            return (directory, notice)
        }
    }
    /// Removes only the notice. Backups and every other recovery file stay in place.
    public static func dismissRecovery(_ transaction: URL, original: URL) throws {
        guard records(original: original).contains(where: { same($0.0, transaction) }) else { throw RenameError("Not an update transaction for this app") }
        try FileManager.default.removeItem(at: transaction.appendingPathComponent(recoveryMarker))
    }
    /// Removes a transaction that no helper has been given.
    public static func discard(_ transaction: URL) {
        guard transaction.lastPathComponent.hasPrefix(prefix), (try? UpdateInstaller.physical(transaction)) != nil else { return }
        try? FileManager.default.removeItem(at: transaction)
    }
}

/// Deliberately restricted ZIP: stored entries, no extras, descriptors, links, ZIP64 or compression.
/// Releases use scripts/release-update.py, not a general-purpose ZIP tool.
public enum UpdateArchive {
    public static func extract(_ data: Data, to destination: URL) throws {
        func fail() -> RenameError { RenameError("Unsafe or unsupported update archive") }
        func n(_ offset: Int, _ size: Int) throws -> Int {
            guard offset >= 0, offset + size <= data.count else { throw fail() }
            return (0..<size).reduce(0) { $0 | Int(data[offset + $1]) << ($1 * 8) }
        }
        guard data.count <= 256 * 1024 * 1024, data.count >= 22 else { throw fail() }
        let end = data.count - 22
        guard (try n(end, 4)) == 0x06054b50, (try n(end+4, 4)) == 0, (try n(end+20, 2)) == 0 else { throw fail() }
        let count = (try n(end+10, 2)), central = (try n(end+16, 4))
        guard count > 0, count < 10000, (try n(end+8, 2)) == count, central + (try n(end+12, 4)) == end else { throw fail() }
        var cursor = central, nextLocal = 0, paths = Set<String>(), entries: [(String, Data, Bool, Bool)] = []
        for _ in 0..<count {
            guard (try n(cursor, 4)) == 0x02014b50, (try n(cursor+8, 2)) == 0, (try n(cursor+10, 2)) == 0,
                  (try n(cursor+30, 2)) == 0, (try n(cursor+32, 2)) == 0, (try n(cursor+34, 2)) == 0 else { throw fail() }
            let size = (try n(cursor+24, 4)), length = (try n(cursor+28, 2)), local = (try n(cursor+42, 4)), mode = (try n(cursor+38, 4)) >> 16
            guard size == ((try n(cursor+20, 4))), local == nextLocal, cursor+46+length <= end,
                  let path = String(data: data[(cursor+46)..<(cursor+46+length)], encoding: .utf8) else { throw fail() }
            let directory = path.hasSuffix("/")
            let clean = directory ? String(path.dropLast()) : path
            let components = clean.split(separator: "/", omittingEmptySubsequences: false)
            guard components.first == "Batch Rename.app", components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains(":") && !$0.contains("\\") && !$0.contains("\0") }),
                  paths.insert(clean.precomposedStringWithCanonicalMapping.lowercased()).inserted,
                  mode & 0o170000 == (directory ? 0o040000 : 0o100000),
                  (try n(local, 4)) == 0x04034b50, (try n(local+6, 2)) == 0, (try n(local+8, 2)) == 0,
                  (try n(local+18, 4)) == size, (try n(local+22, 4)) == size, (try n(local+26, 2)) == length, (try n(local+28, 2)) == 0,
                  (try n(local+14, 4)) == (try n(cursor+16, 4)) else { throw fail() }
            let start = local+30+length
            guard start+size <= central, data[(local+30)..<start] == data[(cursor+46)..<(cursor+46+length)], !directory || size == 0 else { throw fail() }
            entries.append((clean, Data(data[start..<(start+size)]), directory, mode & 0o111 != 0))
            nextLocal = start+size; cursor += 46+length
        }
        guard cursor == end, nextLocal == central, !FileManager.default.fileExists(atPath: destination.path) else { throw fail() }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // Entire archive has been validated before any entry is written. Private destination contains no existing links.
        for (path, bytes, directory, executable) in entries {
            let target = destination.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: directory ? target : target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !directory { try bytes.write(to: target, options: .withoutOverwriting); try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: target.path) }
        }
    }
}

public enum UpdateInstaller {
    static func minimumMacOS(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let count = text.split(separator: ".", omittingEmptySubsequences: false).count
        guard count == 2 || count == 3,
              let parts = UpdatePolicy.version(count == 2 ? text + ".0" : text) else { return nil }
        return parts.map(String.init).joined(separator: ".")
    }
    public static func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process(); process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        try process.run(); process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw RenameError("Update command failed: \(executable)") }
    }
    public static func validateBundle(_ app: URL, manifest: UpdateManifest) throws {
        let info = app.appendingPathComponent("Contents/Info.plist")
        guard let dict = try PropertyListSerialization.propertyList(from: Data(contentsOf: info), format: nil) as? [String: Any],
              dict["CFBundleIdentifier"] as? String == manifest.bundleIdentifier,
              UpdatePolicy.sameVersion(dict["CFBundleShortVersionString"] as? String, manifest.version),
              dict["CFBundleVersion"] as? String == manifest.build,
              dict["CFBundleExecutable"] as? String == "BatchRename" else { throw RenameError("Update bundle identity mismatch") }
        guard let minimum = minimumMacOS(dict["LSMinimumSystemVersion"]),
              let required = UpdatePolicy.version(manifest.minimumMacOS),
              minimum == required.map(String.init).joined(separator: ".") else { throw RenameError("Update bundle compatibility mismatch") }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
    }
    public static func physical(_ url: URL) throws {
        guard url.path == url.resolvingSymlinksInPath().standardizedFileURL.path else { throw RenameError("Update paths must not contain symbolic links") }
    }
    /// Never deletes the backup. Only `UpdateTransactions.cleanUpAfterHealthyLaunch` prunes
    /// backups, and only for older acknowledged transactions.
    public static func replace(original: URL, staged: URL, backup: URL, launch: () throws -> Void) throws {
        for url in [original, staged, backup] { try physical(url) }
        guard !FileManager.default.fileExists(atPath: backup.path) else { throw RenameError("Backup already exists") }
        func move(_ source: URL, _ destination: URL) throws {
            guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw RenameError("Exclusive update move failed: \(errno)") }
        }
        func restore() throws {
            let copy = backup.deletingLastPathComponent().appendingPathComponent("restore-" + UUID().uuidString + ".app")
            try FileManager.default.copyItem(at: backup, to: copy)
            try move(copy, original)
        }
        try move(original, backup)
        do { try move(staged, original) }
        catch { try? restore(); throw error }
        do { try launch() }
        catch {
            // Preserve the failed candidate too; never overwrite another process's destination.
            let failed = backup.deletingLastPathComponent().appendingPathComponent("failed-" + UUID().uuidString + ".app")
            do { try move(original, failed); try restore() } catch { /* Original remains in backup if rollback cannot complete. */ }
            throw error
        }
    }
}

/// The steps between the app that is quitting and the helper that replaces it.
public enum UpdateHandoff {
    static let readyFile = "ready"
    static let failureFile = "failure.txt"
    /// Generous, because a slow Mac verifies the archive and signature first. A helper that stops ends the wait at once.
    public static let readyTimeout: TimeInterval = 60
    /// Run by the app after starting the helper. Throws the helper's own reason when there is one.
    public static func waitUntilReady(_ transaction: URL, timeout: TimeInterval = readyTimeout, isRunning: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while true {
            // Sampled first, so a reason written just before the helper exited is still seen.
            let running = isRunning()
            // A helper that died after `ready` cannot replace or reopen the app, so the app must not quit for it.
            if running, !UpdateTransactions.isMissing(transaction.appendingPathComponent(readyFile)) { return }
            if let reason = try? String(contentsOf: transaction.appendingPathComponent(failureFile), encoding: .utf8), !reason.isEmpty { throw RenameError(reason) }
            guard running else { throw RenameError("The update helper stopped before it could check this app. Nothing was changed. Try again.") }
            guard Date() < end else { throw RenameError("The update helper took too long to start. Nothing was changed. Try again.") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
    /// Run by a failing helper. True when the app that started it is still waiting and shows the reason,
    /// so the helper must exit without an alert. After `ready` the app is quitting and the helper reports.
    public static func leaveFailureToApp(_ reason: String, transaction: URL?, parentPath: String?, ownPath: String?) -> Bool {
        guard let parentPath, parentPath == ownPath else { return false }
        guard let transaction else { return true }
        guard UpdateTransactions.isMissing(transaction.appendingPathComponent(readyFile)) else { return false }
        // If this cannot be written, the app still reports that the helper stopped.
        try? Data(reason.utf8).write(to: transaction.appendingPathComponent(failureFile), options: .atomic)
        return true
    }
    /// Tells the app it may quit. The records that allow reopening it are written first,
    /// because any later check can fail after the app has quit.
    public static func announceReady(original: URL, transaction: URL, token: String) throws {
        let info = try Data(contentsOf: original.appendingPathComponent("Contents/Info.plist"))
        let code = try Data(contentsOf: original.appendingPathComponent("Contents/MacOS/BatchRename"))
        try info.write(to: transaction.appendingPathComponent("original-info.plist"), options: .withoutOverwriting)
        try Data(SHA256.hash(data: code)).write(to: transaction.appendingPathComponent("original-code.sha256"), options: .withoutOverwriting)
        guard isUnchanged(original, since: transaction) else { throw RenameError("This app could not be verified, so it was not updated. Original retained.") }
        try Data(token.utf8).write(to: transaction.appendingPathComponent(readyFile), options: .withoutOverwriting)
    }
    /// The app at `original` is still the one recorded by `announceReady`, never a candidate.
    public static func isUnchanged(_ original: URL, since transaction: URL) -> Bool {
        guard let expected = try? Data(contentsOf: transaction.appendingPathComponent("original-info.plist")),
              let actual = try? Data(contentsOf: original.appendingPathComponent("Contents/Info.plist")), expected == actual,
              let expectedCode = try? Data(contentsOf: transaction.appendingPathComponent("original-code.sha256")),
              let actualCode = try? Data(contentsOf: original.appendingPathComponent("Contents/MacOS/BatchRename")) else { return false }
        return expectedCode == Data(SHA256.hash(data: actualCode))
            && (try? UpdateInstaller.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", original.path])) != nil
    }
    /// Whether a failed helper may open `original` again after the app has quit.
    public static func canReopen(_ original: URL, transaction: URL, others: UpdateProcesses.Finding) -> Bool {
        switch others {
        case .running: return false
        // Before a replacement, the worst case is a second copy of the same app.
        case .uncertain where UpdateTransactions.hasBackup(transaction): return false
        case .uncertain, .none: return isUnchanged(original, since: transaction)
        }
    }
}

public enum UpdateHealth {
    static let engineFailedBefore = "engine-unavailable-before-update"
    /// Run by the app being updated.
    public static func recordEngineBeforeUpdate(healthy: Bool, at transaction: URL) throws {
        if !healthy { try Data().write(to: transaction.appendingPathComponent(engineFailedBefore), options: .withoutOverwriting) }
    }
    /// Run by the updated app. An engine failure means the update failed, unless the previous version
    /// already had one: then going back would not help, and the update may be a step toward the fix.
    public static func isAcceptable(engineHealthy: Bool, at transaction: URL) -> Bool {
        engineHealthy || FileManager.default.fileExists(atPath: transaction.appendingPathComponent(engineFailedBefore).path)
    }
    public static func acknowledge(at directory: URL, token: String, expectedToken: String, healthy: Bool) throws {
        guard healthy, UUID(uuidString: token) != nil, token == expectedToken else { throw RenameError("Startup acknowledgment rejected") }
        try UpdateInstaller.physical(directory)
        try Data(token.utf8).write(to: directory.appendingPathComponent("healthy"), options: .withoutOverwriting)
    }
    public static func confirmed(at directory: URL, token: String) -> Bool {
        (try? String(contentsOf: directory.appendingPathComponent("healthy"), encoding: .utf8)) == token
    }
}
