#if DIRECT_UI_TESTS
import XCTest
import Foundation

/// Waits until the model has no file operation in flight and its preview is validated.
@MainActor func waitForIdle(_ model: Model?, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if model?.isIdle ?? true { return }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
    XCTFail("Model did not become idle", file: file, line: line)
}

/// Defaults kept in memory. A real suite leaves an empty plist in ~/Library/Preferences:
/// `cfprefsd` writes it again seconds after the domain and the file are removed.
final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    init() { super.init(suiteName: nil)! }
    override func object(forKey key: String) -> Any? { values[key] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func set(_ value: Int, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func integer(forKey key: String) -> Int { values[key] as? Int ?? 0 }
}

extension XCTestCase {
    /// Private defaults that are never written to disk.
    func scratchDefaults() -> UserDefaults { MemoryDefaults() }
    @MainActor func makeModel(_ journal: URL, defaults: UserDefaults? = nil) -> Model {
        Model(journalURL: journal, defaults: defaults ?? scratchDefaults())
    }
}
#endif
