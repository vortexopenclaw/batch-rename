import XCTest
import Darwin
@testable import RenameCore

/// Uses real spawned processes, because the check depends on what the kernel reports.
final class UpdateProcessTests: ScratchTestCase {
    private let own: Set<pid_t> = [getpid()]
    /// Echoes its input. Built here because macOS kills copies of its own command line tools.
    private static let echo = Result { () throws -> Data in
        let base = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!).appendingPathComponent("updater-echo-" + UUID().uuidString)
        defer { for suffix in ["", ".c"] { try? FileManager.default.removeItem(atPath: base.path + suffix) } }
        try Data("#include <unistd.h>\nint main(void) { char c; while (read(0, &c, 1) == 1) write(1, &c, 1); return 0; }\n".utf8).write(to: URL(fileURLWithPath: base.path + ".c"))
        try UpdateInstaller.run("/usr/bin/cc", ["-o", base.path, base.path + ".c"])
        return try Data(contentsOf: base)
    }
    /// An app bundle whose executable is a long-running program with the given name.
    private func app(_ name: String, executable: String = "BatchRename") throws -> (bundle: URL, executable: URL) {
        let bundle = root.appendingPathComponent(name + ".app"), macOS = bundle.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let target = macOS.appendingPathComponent(executable)
        try Self.echo.get().write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        return (bundle, target)
    }
    /// Spawned without Foundation, which would reap the child as soon as it exits.
    /// Returns after the child echoes a byte: deleting the binary of a program that is
    /// still loading kills it, which would test a zombie instead of a live process.
    private func spawn(_ executable: URL) throws -> pid_t {
        var input: [Int32] = [0, 0], output: [Int32] = [0, 0], pid: pid_t = 0
        guard pipe(&input) == 0, pipe(&output) == 0 else { throw RenameError("pipe failed") }
        for descriptor in input + output { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, input[0], 0)
        posix_spawn_file_actions_adddup2(&actions, output[1], 1)
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup(executable.path), nil]
        defer { arguments.compactMap { $0 }.forEach { free($0) } }
        let status = posix_spawn(&pid, executable.path, &actions, nil, &arguments, environ)
        close(input[0]); close(output[1])
        // The write end stays open until teardown so the child keeps waiting for input.
        let keepAlive = input[1], echo = output[0]
        addTeardownBlock { close(keepAlive); close(echo) }
        guard status == 0 else { throw RenameError("posix_spawn failed: \(status)") }
        var byte: UInt8 = 65
        guard write(keepAlive, &byte, 1) == 1, read(echo, &byte, 1) == 1 else { end(pid); throw RenameError("Fixture process did not start") }
        return pid
    }
    /// Reads the kernel record, proving the fixture is alive under the name under test.
    private func liveName(_ pid: pid_t) -> String? {
        guard case .process(let info) = UpdateProcesses.kernel(pid) else { return nil }
        return withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
    private func end(_ pid: pid_t) { kill(pid, SIGKILL); var status: Int32 = 0; waitpid(pid, &status, 0) }
    /// Leaves the child exited but not reaped.
    private func makeZombie(_ pid: pid_t) {
        kill(pid, SIGKILL)
        var info = siginfo_t()
        XCTAssertEqual(waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT), 0)
    }
    private func hasPath(_ pid: pid_t) -> Bool {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0
    }
    private func check(_ original: URL, registered: [pid_t] = []) throws {
        try UpdateProcesses.requireOnlyInstance(original, allowed: own, registered: registered)
    }

    func testZombieDoesNotBlock() throws {
        let original = try app("Batch Rename"), pid = try spawn(original.executable)
        defer { end(pid) }
        makeZombie(pid)
        XCTAssertFalse(hasPath(pid))
        XCTAssertNoThrow(try check(original.bundle))
    }
    /// NSWorkspace can list the app that just quit for a moment after it is gone.
    func testExitedRegisteredInstanceDoesNotBlock() throws {
        let original = try app("Batch Rename"), pid = try spawn(original.executable)
        makeZombie(pid)
        XCTAssertNoThrow(try check(original.bundle, registered: [pid]), "exited but not yet reaped")
        end(pid)
        XCTAssertEqual(kill(pid, 0), -1); XCTAssertEqual(errno, ESRCH)
        XCTAssertNoThrow(try check(original.bundle, registered: [pid]), "gone")
    }
    func testExitIsRecognizedByProcessIdentity() throws {
        let original = try app("Batch Rename"), pid = try spawn(original.executable)
        let start = try XCTUnwrap(UpdateProcesses.startTime(pid))
        XCTAssertLessThan(abs(start.timeIntervalSinceNow), 60)
        XCTAssertTrue(UpdateProcesses.isRunning(pid, startedAt: start))
        XCTAssertFalse(UpdateProcesses.isRunning(pid, startedAt: start.addingTimeInterval(-1)), "a reused ID is another process")
        makeZombie(pid)
        XCTAssertFalse(UpdateProcesses.isRunning(pid, startedAt: start))
        end(pid)
        XCTAssertFalse(UpdateProcesses.isRunning(pid, startedAt: start))
        XCTAssertNil(UpdateProcesses.startTime(pid))
    }
    func testUnrelatedProgramWithDeletedBinaryDoesNotBlock() throws {
        let original = try app("Batch Rename"), other = try app("Other", executable: "Other"), pid = try spawn(other.executable)
        defer { end(pid) }
        try FileManager.default.removeItem(at: other.bundle)
        XCTAssertFalse(hasPath(pid))
        XCTAssertEqual(liveName(pid), "Other")
        XCTAssertNoThrow(try check(original.bundle))
    }
    func testDeletedBinaryNamedBatchRenameStillBlocks() throws {
        let original = try app("Batch Rename"), copy = try app("Copy"), pid = try spawn(copy.executable)
        defer { end(pid) }
        try FileManager.default.removeItem(at: copy.bundle)
        XCTAssertFalse(hasPath(pid))
        XCTAssertEqual(liveName(pid), "BatchRename")
        XCTAssertThrowsError(try check(original.bundle)) { XCTAssertTrue($0.localizedDescription.contains("Cannot verify")) }
    }
    func testLiveSecondInstanceBlocksButAnotherCopyDoesNot() throws {
        let original = try app("Batch Rename"), copy = try app("Copy"), pid = try spawn(original.executable)
        defer { end(pid) }
        XCTAssertThrowsError(try check(original.bundle)) { XCTAssertTrue($0.localizedDescription.contains("Another instance")) }
        XCTAssertNoThrow(try UpdateProcesses.requireOnlyInstance(original.bundle, allowed: own.union([pid]), registered: [pid]))
        XCTAssertNoThrow(try check(copy.bundle))
        XCTAssertThrowsError(try check(copy.bundle, registered: [pid]), "a live registered instance blocks")
    }
}
