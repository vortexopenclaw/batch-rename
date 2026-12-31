import Foundation
import Darwin

public struct RenameError: LocalizedError {
    public let message: String
    /// The system error behind it, or 0.
    public let code: Int32
    public init(_ message: String, code: Int32 = 0) { self.message = message; self.code = code }
    public var errorDescription: String? { message }
}
public enum Action: String, CaseIterable, Codable { case append = "Add text to end", prepend = "Add text to beginning", replace = "Find & replace", number = "Rename and number" }
public enum Scope: String, CaseIterable, Codable { case base = "Base name", ext = "Extension", full = "Full filename" }
public enum Occurrences: String, CaseIterable { case all = "All occurrences", first = "First occurrence" }
/// Whether a volume is the one recorded with a step.
enum SameDisk {
    case yes, no, unknown
    /// macOS 15 gives a FAT card a random (version 4) UUID at every mount, which proves nothing.
    init(stored: String, now: String?, msdos: Bool) {
        func random(_ id: String) -> Bool { id.count == 36 && Array(id.utf8)[14] == UInt8(ascii: "4") }
        if stored == now { self = .yes }
        else if msdos, let now, random(stored) || random(now) { self = .unknown }
        else { self = .no }
    }
}
public struct NamePreview {
    public var name: String
    public var sourceMatches: [NSRange] = []
    public var replacements: [NSRange] = []
    public var skipped = false
    public var deletion = false
}

func errnoText(_ code: Int32) -> String { String(cString: strerror(code)) }

/// What the engine needs to know about the volume holding a folder.
struct VolumeFacts {
    var type = "", source = "", network = false
    var fat: Bool { type == "msdos" || type == "exfat" }
    /// File servers, and FAT cards on macOS 15, can correct a modification time seconds after a
    /// file was written or renamed. A changed size still shows an edit there.
    var looseTimes: Bool { network || type == "msdos" }
    init(_ folder: String) { var fs = statfs(); self.init(statfs(folder, &fs) == 0 ? fs : nil) }
    init(fd: Int32) { var fs = statfs(); self.init(fstatfs(fd, &fs) == 0 ? fs : nil) }
    private init(_ facts: statfs?) {
        guard var fs = facts else { return }
        func text<T>(_ field: inout T) -> String {
            withUnsafeBytes(of: &field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        type = text(&fs.f_fstypename); source = text(&fs.f_mntfromname)
        network = fs.f_flags & UInt32(MNT_LOCAL) == 0
    }
    /// Names a network share across reconnects, which change its device number and mount folder.
    /// The account name is left out.
    var shareID: String? {
        guard network, !source.isEmpty else { return nil }
        var share = source.lowercased()
        if let scheme = share.range(of: "//") { share = String(share[scheme.upperBound...]) }
        let slash = share.firstIndex(of: "/") ?? share.endIndex
        var host = String(share[..<slash])
        if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
        for ending in [".", "._smb._tcp.local", "._afpovertcp._tcp.local", ".local"] where host.hasSuffix(ending) { host.removeLast(ending.count) }
        return "\(type)://\(host)\(share[slash...])"
    }
}

/// Name equivalence used by case-insensitive APFS, HFS+, and exFAT lookups:
/// Unicode case folding (ς/σ, ſ/s, ϐ/β) plus canonical composition.
public func filesystemNameKey(_ name: String) -> String {
    name.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil).precomposedStringWithCanonicalMapping
}

/// Per-item values for `{#}`, `{date}`, and `{time}` tokens.
public struct TokenContext: Sendable, Equatable {
    /// 1-based position of the item in the list.
    public var index: Int
    /// Modification date (dashcam clips keep their recording time there).
    public var modified: Date?
    public init(index: Int = 1, modified: Date? = nil) { self.index = index; self.modified = modified }
}

public struct RenameOperation: Equatable {
    public var action: Action = .append
    public var scope: Scope = .base
    public var text = ""
    public var search = ""
    public var skipExistingSuffix = true
    public var ignoreCase = false
    public var occurrences: Occurrences = .all
    /// Value of `{#}` for the first item.
    public var sequenceStart = 1
    /// Minimum digits of the number the `number` action adds.
    public var sequencePadding = 1
    public init() {}
    /// `text` places the number itself, for example `Photo {##} final`.
    public var hasSequenceToken: Bool { text.range(of: #"\{#{1,4}\}"#, options: .regularExpression) != nil }
    /// The whole new base name for the `number` action. Without a sequence token the number
    /// goes last, after a space unless the text already ends with a separator.
    private func numberedText(_ context: TokenContext) -> String {
        guard !hasSequenceToken, let last = text.last else { return expandedText(context) }
        var copy = self
        let separated = last.isWhitespace || "_-.([{#~+=".contains(last)
        copy.text += (separated ? "" : " ") + "{" + String(repeating: "#", count: min(max(sequencePadding, 1), 4)) + "}"
        return copy.expandedText(context)
    }
    public func name(_ original: String, folder: Bool = false, context: TokenContext = TokenContext()) throws -> String {
        try preview(original, folder: folder, context: context).name
    }
    /// Expands tokens in `text` only. Unknown `{...}` stays literal.
    public func expandedText(_ context: TokenContext) -> String {
        guard text.contains("{") else { return text }
        var result = "", rest = Substring(text)
        while let open = rest.firstIndex(of: "{") {
            result += rest[..<open]
            let after = rest[rest.index(after: open)...]
            if let close = after.firstIndex(of: "}"), let value = tokenValue(String(after[..<close]), context) {
                result += value
                rest = after[after.index(after: close)...]
            } else {
                result += "{"
                rest = after
            }
        }
        return result + rest
    }
    private func tokenValue(_ token: String, _ context: TokenContext) -> String? {
        if (1...4).contains(token.count), token.allSatisfy({ $0 == "#" }) {
            let (offset, o1) = context.index.subtractingReportingOverflow(1)
            let (n, o2) = sequenceStart.addingReportingOverflow(offset)
            if o1 || o2 { return nil } // Out of range: leave the token literal.
            let digits = String(n.magnitude)
            return (n < 0 ? "-" : "") + String(repeating: "0", count: max(0, token.count - digits.count)) + digits
        }
        guard token == "date" || token == "time", let date = context.modified else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return token == "date"
            ? String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
            : String(format: "%02d.%02d.%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }
    /// Produces the proposed name. Filesystem-dependent validation lives in `Planner`.
    public func preview(_ original: String, folder: Bool = false, context: TokenContext = TokenContext()) throws -> NamePreview {
        // Numbering always replaces the base name and never touches the extension.
        let scope = action == .number ? Scope.base : self.scope
        // Folders have no extension: extension scope leaves them unchanged.
        if folder && scope == .ext { return NamePreview(name: original) }
        let text = expandedText(context)
        var target = original.startIndex..<original.endIndex
        if !folder, scope != .full {
            let dot = original.lastIndex(of: ".").flatMap { $0 == original.startIndex ? nil : $0 }
            if scope == .base { target = original.startIndex..<(dot ?? original.endIndex) }
            else { target = (dot.map { original.index(after: $0) } ?? original.endIndex)..<original.endIndex }
        }
        let value = String(original[target])
        var prefix = String(original[..<target.lowerBound])
        let suffix = String(original[target.upperBound...])
        var result = NamePreview(name: original)
        var transformed = ""
        switch action {
        case .append:
            // Exact suffix comparison after canonical composition: no case folding or word deduplication.
            if skipExistingSuffix && !text.isEmpty && value.precomposedStringWithCanonicalMapping.utf8.reversed().starts(with: text.precomposedStringWithCanonicalMapping.utf8.reversed()) {
                result.skipped = true; return result
            }
            transformed = value + text
            if !text.isEmpty {
                result.sourceMatches = [NSRange(location: prefix.utf16.count + value.utf16.count, length: 0)]
                result.replacements = [NSRange(location: prefix.utf16.count + value.utf16.count, length: text.utf16.count)]
            }
        case .prepend:
            transformed = text + value
            if !text.isEmpty {
                result.sourceMatches = [NSRange(location: prefix.utf16.count, length: 0)]
                result.replacements = [NSRange(location: prefix.utf16.count, length: text.utf16.count)]
            }
        case .replace:
            guard !search.isEmpty else { throw RenameError("Enter text to find.") }
            // Canonical equivalence (not .literal): NFD names match NFC search text.
            let options: String.CompareOptions = ignoreCase ? [.caseInsensitive] : []
            var cursor = target.lowerBound
            while cursor < target.upperBound,
                  let match = original.range(of: search, options: options, range: cursor..<target.upperBound, locale: Locale(identifier: "en_US_POSIX")),
                  !match.isEmpty {
                transformed += original[cursor..<match.lowerBound]
                result.sourceMatches.append(NSRange(match, in: original))
                result.replacements.append(NSRange(location: prefix.utf16.count + transformed.utf16.count, length: text.utf16.count))
                transformed += text
                cursor = match.upperBound
                if occurrences == .first { break }
            }
            transformed += original[cursor..<target.upperBound]
            result.deletion = !result.sourceMatches.isEmpty && text.isEmpty
        case .number:
            guard !self.text.trimmingCharacters(in: .whitespaces).isEmpty else { throw RenameError("Enter a name to put before the number.") }
            transformed = numberedText(context)
            if transformed != value {
                result.sourceMatches = [NSRange(location: 0, length: value.utf16.count)]
                result.replacements = [NSRange(location: 0, length: transformed.utf16.count)]
            }
        }
        if !folder, scope == .ext {
            if transformed.isEmpty && prefix.hasSuffix(".") { prefix.removeLast() }
            else if !transformed.isEmpty && target.isEmpty && !prefix.hasSuffix(".") {
                prefix += "."
                result.replacements = result.replacements.map { NSRange(location: $0.location + 1, length: $0.length) }
            }
        }
        result.name = prefix + transformed + suffix
        if let problem = Self.nameProblem(result.name, original: original) { throw RenameError(problem) }
        return result
    }
    /// Name-only validity, independent of the volume.
    static func nameProblem(_ name: String, original: String) -> String? {
        if name.isEmpty || name == "." || name == ".." { return "Invalid name." }
        let bytes = name.utf8
        if bytes.contains(0x2F) { return "Names cannot contain “/”." }
        if bytes.contains(0) { return "Names cannot contain a null character." }
        // Finder shows “:” as “/”; allow existing colons but never add new ones.
        if bytes.filter({ $0 == 0x3A }).count > original.utf8.filter({ $0 == 0x3A }).count { return "Names cannot contain “:”." }
        return nil
    }
}

public struct Identity: Codable, Equatable, Sendable {
    public let device: Int32
    public let inode: UInt64
    public let birth: Int64
    public let nanos: Int64
    public let kind: UInt16
    public let size: Int64
    public let modified: Int64
    public let modifiedNanos: Int64
    public var folder: Bool { kind == UInt16(S_IFDIR) }
    public var link: Bool { kind == UInt16(S_IFLNK) }
    init(_ s: stat) { device = s.st_dev; inode = s.st_ino; birth = Int64(s.st_birthtimespec.tv_sec); nanos = Int64(s.st_birthtimespec.tv_nsec); kind = s.st_mode & UInt16(S_IFMT); size = kind == UInt16(S_IFREG) ? s.st_size : 0; modified = kind == UInt16(S_IFREG) ? Int64(s.st_mtimespec.tv_sec) : 0; modifiedNanos = kind == UInt16(S_IFREG) ? Int64(s.st_mtimespec.tv_nsec) : 0 }
    /// The same entry seen under another device number, which changes when a disk is reinserted.
    func onDevice(_ device: Int32) -> Identity { Identity(self, device: device) }
    func withInode(_ inode: UInt64) -> Identity { Identity(self, device: device, inode: inode) }
    func withModified(_ modified: Int64) -> Identity { Identity(self, device: device, modified: modified) }
    private init(_ i: Identity, device: Int32, inode: UInt64? = nil, modified: Int64? = nil) { self.device = device; self.inode = inode ?? i.inode; birth = i.birth; nanos = i.nanos; kind = i.kind; size = i.size; self.modified = modified ?? i.modified; modifiedNanos = i.modifiedNanos }
    public static func read(_ path: String) throws -> Identity {
        var s = stat()
        guard lstat(path, &s) == 0 else { throw RenameError("Cannot inspect \(path): \(errnoText(errno))") }
        return Identity(s)
    }
    /// The same item with the same content, going by size alone where times are not reliable.
    func unchanged(_ other: Identity, looseTimes: Bool) -> Bool {
        sameLocation(other) && size == other.size && (looseTimes || (modified == other.modified && modifiedNanos == other.modifiedNanos))
    }
    /// The same directory entry object, ignoring content edits (size and modification time).
    public func sameLocation(_ other: Identity) -> Bool {
        guard device == other.device, birth == other.birth, nanos == other.nanos, kind == other.kind else { return false }
        return inode == other.inode || becamePermanent(other)
    }
    /// FAT and exFAT number a new file from the top until it is mounted again (macOS 15). Then its
    /// first block becomes the inode. Only equal content details show that it is the same file.
    var temporaryInode: Bool { inode > UInt64.max / 2 }
    private func becamePermanent(_ other: Identity) -> Bool {
        temporaryInode != other.temporaryInode && kind == UInt16(S_IFREG) && size > 0
            && size == other.size && modified == other.modified && modifiedNanos == other.modifiedNanos
    }
}
public struct Entry: Identifiable, Equatable, Sendable {
    public var path: String
    public let identity: Identity
    public let parent: Identity
    /// Modification time read when the entry was inspected.
    public let modified: Date?
    public var id: String { path }
    public var name: String { URL(fileURLWithPath: path).lastPathComponent }
    public init(_ path: String) throws {
        self.path = URL(fileURLWithPath: path).standardizedFileURL.path
        let fd = try directoryFD(URL(fileURLWithPath: self.path).deletingLastPathComponent().path)
        defer { close(fd) }
        var sourceStat = stat(), parentStat = stat()
        guard fstat(fd, &parentStat) == 0, fstatat(fd, URL(fileURLWithPath: self.path).lastPathComponent, &sourceStat, AT_SYMLINK_NOFOLLOW) == 0 else { let code = errno; throw RenameError("Cannot inspect \(self.path): \(errnoText(code))", code: code) }
        identity = Identity(sourceStat)
        parent = Identity(parentStat)
        modified = Date(timeIntervalSince1970: Double(sourceStat.st_mtimespec.tv_sec) + Double(sourceStat.st_mtimespec.tv_nsec) / 1_000_000_000)
        guard identity != parent, identity.device == parent.device else { throw RenameError("Volume roots are not allowed.") }
    }
}
// A directory entry is a parent plus a name, not an inode: hardlinks remain distinct.
private func locationKey(_ entry: Entry) throws -> String {
    guard let name = try URL(fileURLWithPath: entry.path).resourceValues(forKeys: [.nameKey]).name else {
        throw RenameError("Cannot determine directory entry name: \(entry.path)")
    }
    // Ask the filesystem for the actual spelling rather than guessing its case
    // or Unicode comparison policy. Byte encoding preserves distinct hardlinks.
    return "\(entry.parent.device)|\(entry.parent.inode)|\(entry.parent.birth)|\(entry.parent.nanos)|\(Data(name.utf8).base64EncodedString())"
}

private let companionCamera = try! NSRegularExpression(pattern: "^(.*[0-9](?:_[A-Z]?)?)[FRI]$")
/// Dashcam companion grouping: front/rear/interior clips and sidecars share a key.
/// The stem drops its extension and a trailing camera letter that follows a digit
/// (Viofo `…004409F`, Thinkware `…_00_F`, BlackVue `…_123456_NF`), then is lowercased.
/// Language or variant suffixes such as `Manual_FR` keep their letters.
public func companionGroupKey(for name: String) -> String {
    var stem = name
    if let dot = name.lastIndex(of: "."), dot != name.startIndex { stem = String(name[..<dot]) }
    let ns = stem as NSString
    if let match = companionCamera.firstMatch(in: stem, range: NSRange(location: 0, length: ns.length)) {
        stem = ns.substring(with: match.range(at: 1))
    }
    return stem.lowercased()
}
/// Files a camera writes next to a clip. Generic types such as `.log` and `.txt` are left out on
/// purpose: any app writes them, and a wrong companion would be renamed without being asked for.
/// `.gps` and `.3gf` are BlackVue location and sensor data.
enum CompanionTypes {
    static let videos: Set<String> = ["mp4", "mov", "avi", "mkv", "ts", "m4v", "insv", "360"]
    static let sidecars: Set<String> = ["lrv", "thm", "srt", "gpx", "nmea", "sub", "gps", "3gf"]
    static let stills: Set<String> = ["jpg", "jpeg"]
    private static func type(_ name: String) -> String { (name as NSString).pathExtension.lowercased() }
    /// An added file that brings its companions along.
    static func leads(_ name: String) -> Bool { let t = type(name); return videos.contains(t) || sidecars.contains(t) }
    static func follows(_ name: String) -> Bool { leads(name) || stills.contains(type(name)) }
}

public struct ScanReport: Sendable {
    public var entries: [Entry]
    /// Explicit roots that are missing or cannot be inspected.
    public var missingRoots: [String]
    /// Explicit roots that exist but could not be opened, for example without permission.
    public var blockedRoots: [(path: String, code: Int32, message: String)] = []
    /// Skipped descendants, each naming the path and the system error.
    public var issues: [String]
}
public struct Inventory: Sendable {
    public var roots: [String] = []
    public var files = true, folders = false, recursive = false
    /// Explicitly added clips and camera sidecars also add sibling camera files with the same
    /// `companionGroupKey`.
    public var includeCompanions = false
    public init() {}
    public mutating func append(_ paths: [String]) {
        var known = Set(roots)
        for p in paths { let p = URL(fileURLWithPath: p).standardizedFileURL.path; if known.insert(p).inserted { roots.append(p) } }
    }
    public mutating func removeRoots(matching entries: [Entry]) {
        let paths = Set(entries.map(\.path))
        let keys = Set(entries.compactMap { try? locationKey($0) })
        roots.removeAll { path in
            if paths.contains(path) { return true }
            guard let entry = try? Entry(path), let key = try? locationKey(entry) else { return false }
            return keys.contains(key)
        }
    }
    /// Throws only for missing explicit roots; unreadable descendants are skipped.
    public func scan() throws -> [Entry] {
        let report = scanReport()
        if let missing = report.missingRoots.first { throw RenameError("Cannot find or inspect \(missing).") }
        return report.entries
    }
    public func scanReport() -> ScanReport {
        var result: [Entry] = [], seen = Set<String>(), missing: [String] = [], issues: [String] = []
        var blocked: [(path: String, code: Int32, message: String)] = []
        var listings: [String: [String]] = [:]
        func list(_ path: String) -> [String]? {
            if let cached = listings[path] { return cached }
            do { let names = try directoryNames(path).sorted(); listings[path] = names; return names }
            catch { issues.append(error.localizedDescription); return nil }
        }
        var companions: [String: [String: [String]]] = [:]
        /// Camera files by group, built once per folder.
        func groups(_ path: String) -> [String: [String]] {
            if let cached = companions[path] { return cached }
            let names = (list(path) ?? []).filter { !$0.hasPrefix(".") && CompanionTypes.follows($0) }
            let index = Dictionary(grouping: names, by: companionGroupKey)
            companions[path] = index
            return index
        }
        func visit(_ path: String, explicit: Bool, device: Int32?) {
            let e: Entry
            do { e = try Entry(path) } catch {
                let code = (error as? RenameError)?.code ?? 0
                if explicit, code != 0, code != ENOENT, code != ENOTDIR { blocked.append((path, code, error.localizedDescription)) }
                else if explicit { missing.append(path) } else { issues.append(error.localizedDescription) }
                return
            }
            if let device, e.identity.device != device { return }
            if !explicit && e.name.hasPrefix(".") { return }
            guard let key = try? locationKey(e) else { issues.append("Cannot determine directory entry name: \(path)"); return }
            let newlySeen = seen.insert(key).inserted
            if !newlySeen && !explicit { return }
            if newlySeen && (e.identity.folder ? folders : files) { result.append(e) }
            if explicit && includeCompanions && e.identity.kind == UInt16(S_IFREG) && CompanionTypes.leads(e.name) {
                let parent = URL(fileURLWithPath: e.path).deletingLastPathComponent().path
                for name in groups(parent)[companionGroupKey(for: e.name)] ?? [] {
                    let child = URL(fileURLWithPath: parent).appendingPathComponent(name).path
                    guard let ci = try? Identity.read(child), ci.kind == UInt16(S_IFREG), ci.device == e.identity.device else { continue }
                    visit(child, explicit: false, device: e.identity.device)
                }
            }
            guard e.identity.folder else { return }
            do {
                let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [.isPackageKey, .isAliasFileKey])
                if values.isPackage == true || values.isAliasFile == true { return }
            } catch { issues.append("Cannot inspect \(path): \(error.localizedDescription)"); return }
            guard explicit || recursive, let names = list(path) else { return }
            for name in names where !name.hasPrefix(".") {
                let child = URL(fileURLWithPath: path).appendingPathComponent(name).path
                let ci: Identity
                do { ci = try Identity.read(child) } catch { issues.append(error.localizedDescription); continue }
                if ci.device != e.identity.device { continue }
                if ci.folder && !recursive {
                    guard folders else { continue }
                    do {
                        let entry = try Entry(child)
                        if seen.insert(try locationKey(entry)).inserted { result.append(entry) }
                    } catch { issues.append(error.localizedDescription) }
                } else { visit(child, explicit: false, device: e.identity.device) }
            }
        }
        for root in roots { visit(root, explicit: true, device: nil) }
        return ScanReport(entries: result, missingRoots: missing, blockedRoots: blocked, issues: issues)
    }
}
public struct PlanItem: Sendable {
    public let entry: Entry
    public let destination: String
    public init(entry: Entry, destination: String) { self.entry = entry; self.destination = destination }
}
/// A requested name for one entry (for example a per-clip description).
public struct Proposal: Sendable {
    public var entry: Entry
    public var name: String
    public init(entry: Entry, name: String) { self.entry = entry; self.name = name }
}
public struct PlanResult: Sendable {
    /// Valid renames, descendants before their parents.
    public var items: [PlanItem]
    /// User-readable problems keyed by entry path. Problem rows are excluded from `items`.
    public var problems: [String: String]
    public init(items: [PlanItem], problems: [String: String]) { self.items = items; self.problems = problems }
}
public enum Planner {
    private struct Folder { let nameMax: Int; let fat: Bool; let hfs: Bool; var names: Set<[UInt8]>? }
    private static func folder(_ path: String, _ cache: inout [String: Folder]) -> Folder {
        if let cached = cache[path] { return cached }
        let max = pathconf(path, _PC_NAME_MAX)
        // Same test as Engine.apply's preflight, so planning and execution agree.
        let volume = VolumeFacts(path)
        let folder = Folder(nameMax: max > 0 ? max : 255, fat: volume.fat, hfs: volume.type == "hfs", names: nil)
        cache[path] = folder
        return folder
    }
    /// HFS+ stores accented letters decomposed, which counts against its limit.
    private static func decomposedLength(_ name: String) -> Int {
        var buffer = [CChar](repeating: 0, count: CFStringGetMaximumSizeOfFileSystemRepresentation(name as CFString))
        guard CFStringGetFileSystemRepresentation(name as CFString, &buffer, buffer.count) else { return name.decomposedStringWithCanonicalMapping.utf16.count }
        return String(cString: buffer).utf16.count
    }
    static let emptyFileProblem = "Empty files can't be renamed safely on this disk."
    /// FAT/exFAT derive an empty file's inode from its directory entry, so it changes on
    /// every rename and the engine cannot verify the move.
    static func emptyFile(_ identity: Identity) -> Bool { identity.kind == UInt16(S_IFREG) && identity.size == 0 }
    static func fatProblem(_ name: String) -> String? {
        let forbidden: Set<Unicode.Scalar> = ["\"", "*", "/", ":", "<", ">", "?", "\\", "|"]
        if name.unicodeScalars.contains(where: { forbidden.contains($0) || $0.value < 0x20 || $0.value == 0x7F }) {
            return "SD card (FAT/exFAT) names cannot contain \" * / : < > ? \\ | or control characters."
        }
        if let last = name.unicodeScalars.last, last == " " || last == "." { return "SD card (FAT/exFAT) names cannot end with a space or period." }
        return nil
    }
    public static func plan(proposals: [Proposal]) -> PlanResult {
        var problems: [String: String] = [:], folders: [String: Folder] = [:]
        var candidates: [(entry: Entry, name: String, parent: String, key: String)] = []
        var owners: [String: [String]] = [:]
        for proposal in proposals {
            let e = proposal.entry, name = proposal.name
            if name.utf8.elementsEqual(e.name.utf8) { continue }
            let parent = URL(fileURLWithPath: e.path).deletingLastPathComponent().path
            let facts = folder(parent, &folders)
            var problem = facts.fat && Self.emptyFile(e.identity) ? emptyFileProblem : nil
            if problem == nil { problem = RenameOperation.nameProblem(name, original: e.name) }
            if problem == nil, name.hasPrefix("."), !e.name.hasPrefix(".") { problem = "Would hide this item (name would start with a period)" }
            if problem == nil, facts.fat { problem = fatProblem(name) }
            if problem == nil {
                let length = facts.hfs ? decomposedLength(name) : name.utf16.count
                if length > facts.nameMax { problem = "Name is too long (\(length) of \(facts.nameMax) characters)." }
            }
            if problem == nil, (parent as NSString).appendingPathComponent(name).utf8.count >= Int(PATH_MAX) { problem = "Path is too long." }
            if let problem { problems[e.path] = problem; continue }
            // Conservative alias rejection catches equivalent planned names even on case-sensitive disks.
            let key = "\(e.parent.device)|\(e.parent.inode)|\(filesystemNameKey(name))"
            owners[key, default: []].append(e.path)
            candidates.append((e, name, parent, key))
        }
        var items: [(depth: Int, item: PlanItem)] = []
        for c in candidates {
            if owners[c.key, default: []].count > 1 { problems[c.entry.path] = "Another item would get the same name (“\(c.name)”)."; continue }
            let destination = (c.parent as NSString).appendingPathComponent(c.name)
            if let existing = try? Identity.read(destination) {
                // The filesystem itself resolved the name. Only an equivalent spelling of this
                // same entry (case or Unicode form) is a rename; anything else is occupied.
                var facts = folder(c.parent, &folders)
                if facts.names == nil {
                    facts.names = (try? directoryNames(c.parent)).map { Set($0.map { Array($0.utf8) }) } ?? []
                    folders[c.parent] = facts
                }
                let equivalent = filesystemNameKey(c.name) == filesystemNameKey(c.entry.name) && existing.sameLocation(c.entry.identity)
                guard equivalent, !(facts.names ?? []).contains(Array(c.name.utf8)) else {
                    problems[c.entry.path] = "An item named “\(c.name)” already exists."; continue
                }
            }
            items.append((c.entry.path.utf8.reduce(0) { $1 == 0x2F ? $0 + 1 : $0 }, PlanItem(entry: c.entry, destination: destination)))
        }
        items.sort { $0.depth == $1.depth ? $0.item.entry.path < $1.item.entry.path : $0.depth > $1.depth }
        return PlanResult(items: items.map(\.item), problems: problems)
    }
    /// Legacy all-or-nothing planning: throws the first problem in entry order.
    /// Token indices follow entry order.
    public static func plan(_ entries: [Entry], operation: RenameOperation) throws -> [PlanItem] {
        var proposals: [Proposal] = []
        for (i, e) in entries.enumerated() {
            let name = try operation.name(e.name, folder: e.identity.folder, context: TokenContext(index: i + 1, modified: e.modified))
            proposals.append(Proposal(entry: e, name: name))
        }
        let result = plan(proposals: proposals)
        if let first = entries.first(where: { result.problems[$0.path] != nil }) { throw RenameError(result.problems[first.path]!) }
        return result.items
    }
}

// Open every ancestor without following symlinks. Hold the parent descriptor through rename.
func directoryFD(_ path: String) throws -> Int32 {
    var fd = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard fd >= 0 else { throw RenameError("Cannot open filesystem root: \(errnoText(errno))") }
    for component in path.split(separator: "/") {
        let next = openat(fd, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        let code = errno
        close(fd)
        guard next >= 0 else {
            throw RenameError("Cannot open folder \(path): \(errnoText(code))" + (code == ELOOP ? " (an ancestor is a symlink)" : ""), code: code)
        }
        fd = next
    }
    return fd
}
public struct Step: Codable {
    public var source: String, destination: String
    public var identity: Identity, parent: Identity
    public var batch = UUID()
    public var done = false
    public var undone = false
    public var id = UUID()
    /// Batch start time. Absent in journals written before 0.2.
    public var date: Date? = nil
    /// Placeholder reserved at the target of an in-flight move on volumes without exclusive rename.
    public var reserved: Identity? = nil
    /// UUID of the volume, which outlives `identity.device`. Absent before 0.1.5 or when the volume has none.
    public var volume: String? = nil
    /// An undo of this step was started and its result is not confirmed yet.
    public var undoing: Bool? = nil
    /// The item no longer exists, so undo gave up on it.
    public var abandoned: Bool? = nil
    /// The rename is confirmed and still in effect.
    public var applied: Bool { !finished && done && undoing != true }
    /// An interrupted rename or undo whose result could not be confirmed yet.
    public var unresolved: Bool { !finished && (!done || undoing == true) }
    /// Nothing is left to undo or settle.
    var finished: Bool { undone || abandoned == true }
    /// The journal it was read from has no identifier for it yet. Not stored.
    var needsIdentifier = false
    enum CodingKeys: String, CodingKey { case source, destination, identity, parent, batch, done, undone, id, date, reserved, volume, undoing, abandoned }
}
extension Step {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decode(String.self, forKey: .source)
        destination = try c.decode(String.self, forKey: .destination)
        identity = try c.decode(Identity.self, forKey: .identity)
        parent = try c.decode(Identity.self, forKey: .parent)
        batch = try c.decode(UUID.self, forKey: .batch)
        done = try c.decode(Bool.self, forKey: .done)
        undone = try c.decode(Bool.self, forKey: .undone)
        // Steps from older journals receive an identifier at the next compaction.
        let stored = try c.decodeIfPresent(UUID.self, forKey: .id)
        id = stored ?? UUID()
        needsIdentifier = stored == nil
        date = try c.decodeIfPresent(Date.self, forKey: .date)
        reserved = try c.decodeIfPresent(Identity.self, forKey: .reserved)
        volume = try c.decodeIfPresent(String.self, forKey: .volume)
        undoing = try c.decodeIfPresent(Bool.self, forKey: .undoing)
        abandoned = try c.decodeIfPresent(Bool.self, forKey: .abandoned)
    }
}
/// Snapshot format. Version 1 stays readable by 0.1.x: fields are only ever added as optional.
/// `undoing` and `recoveryRequired` are only read, from journals written before 0.1.5.
struct Journal: Codable { var version = 1; var steps: [Step] = []; var undoing = false; var recoveryRequired: String? = nil; var merged: UUID? = nil }
/// Append-only records in `<journal>.log`, merged into the snapshot at compaction.
enum LogRecord: Codable {
    case begin(UUID)
    case intent(Step)
    /// The identity is present when the file changed while it was being renamed.
    case done(UUID, Identity? = nil)
    case undone(UUID)
    /// Before 0.1.5: some step is being undone, without naming it.
    case undoing(Bool)
    /// Before 0.1.5: blocked the engine until manual recovery.
    case recovery(String)
    case reserved(UUID, Identity?)
    case undoingStep(UUID, Bool)
    case abandoned(UUID)
}
/// Why a move did not complete.
struct MoveFailure: LocalizedError {
    /// The move may have happened: only a later look at both names can tell.
    var uncertain = false
    /// The folder is there and the item is not.
    var missing = false
    let message: String
    var errorDescription: String? { message }
    init(_ message: String, uncertain: Bool = false, missing: Bool = false) { self.message = message; self.uncertain = uncertain; self.missing = missing }
}
/// An item undo could not restore.
public struct SkippedItem: Equatable, Sendable {
    /// Where the item was expected.
    public var path: String
    public var reason: String
    /// The item no longer exists there, so undo will not try it again.
    public var missing: Bool
    public init(path: String, reason: String, missing: Bool) { self.path = path; self.reason = reason; self.missing = missing }
}
public struct ApplyOutcome: Equatable, Sendable {
    /// User items completed (a case-only rename counts once).
    public var renamed: Int
    public var total: Int
    public var cancelled: Bool
    /// Items undo left where they are.
    public var skipped: [SkippedItem]
    public init(renamed: Int, total: Int, cancelled: Bool, skipped: [SkippedItem] = []) { self.renamed = renamed; self.total = total; self.cancelled = cancelled; self.skipped = skipped }
}
public struct BatchSummary: Identifiable {
    public let id: UUID
    public let date: Date?
    /// User items whose rename is still in effect.
    public let count: Int
    public let examples: [(from: String, to: String)]
    /// Any rename in the batch is still in effect.
    public let applied: Bool
}
/// Completed entries by path component, so a folder rename moves its contents in one operation.
private final class PathTree {
    typealias Value = (identity: Identity, volume: String?)
    final class Node { var children: [Substring: Node] = [:]; var value: Value? }
    private let root = Node()
    func node(_ path: String) -> Node? {
        var node = root
        for part in path.split(separator: "/") { guard let next = node.children[part] else { return nil }; node = next }
        return node
    }
    func create(_ path: String) -> Node {
        var node = root
        for part in path.split(separator: "/") {
            if let next = node.children[part] { node = next } else { let next = Node(); node.children[part] = next; node = next }
        }
        return node
    }
    func move(_ source: String, to destination: String) {
        guard let moved = node(source) else { return }
        moved.value = nil
        let children = moved.children
        moved.children = [:]
        merge(children, into: create(destination))
    }
    private func merge(_ children: [Substring: Node], into target: Node) {
        for (name, child) in children {
            guard let existing = target.children[name] else { target.children[name] = child; continue }
            if let value = child.value { existing.value = value }
            merge(child.children, into: existing)
        }
    }
    func values() -> [String: Value] {
        var result: [String: Value] = [:], pending: [(path: String, node: Node)] = [("", root)]
        while let (path, node) = pending.popLast() {
            if let value = node.value { result[path] = value }
            for (name, child) in node.children { pending.append((path + "/" + name, child)) }
        }
        return result
    }
}
public final class Engine {
    public static let maxBatches = 50
    static let temporaryPrefix = ".batch-rename-"
    private let journalURL: URL
    private let logURL: URL
    private var journal = Journal()
    private var positions: [UUID: Int] = [:]
    private var lockFD: Int32 = -1
    private var logFD: Int32 = -1
    private var replayedLog = false
    /// The files on disk need a new snapshot before another record can extend them.
    private var snapshotDue = false
    private var launching = true
    private var generation = UUID()
    private var volumes: [Int32: String?] = [:]
    // Internal deterministic test seam, after the final identity check
    // (after the reservation on volumes without exclusive rename).
    var beforeRename: (() throws -> Void)?
    // Test seam between creating a placeholder and journaling it.
    var afterReserve: (() -> Void)?
    // Test seam between the rename and its verification.
    var afterRename: (() -> Void)?
    public var steps: [Step] { journal.steps }
    /// Paths of renames in effect. Identities carry the device number their volume has now.
    public var completedPaths: [String: Identity] {
        let tree = PathTree()
        for step in journal.steps where step.applied {
            // Completed items inside a renamed folder move along with it.
            if step.identity.folder { tree.move(step.source, to: step.destination) } else { tree.node(step.source)?.value = nil }
            tree.create(step.destination).value = (step.identity, step.volume)
        }
        let paths = tree.values()
        // Every folder tells its own device, since two connected cards can have the same UUID.
        // The UUID is looked up once per device.
        var devices: [String: Int32?] = [:], volumes: [Int32: (id: String, msdos: Bool)] = [:]
        return Dictionary(uniqueKeysWithValues: paths.map { path, item in
            guard let volume = item.volume else { return (path, item.identity) }
            let folder = (path as NSString).deletingLastPathComponent
            if devices[folder] == nil { devices[folder] = .some(try? Identity.read(folder).device) }
            guard let device = devices[folder]! else { return (path, item.identity) }
            if volumes[device] == nil { volumes[device] = (Self.volumeUUID(folder) ?? "", VolumeFacts(folder).type == "msdos") }
            let now = volumes[device]!
            return (path, SameDisk(stored: volume, now: now.id, msdos: now.msdos) != .no ? item.identity.onDevice(device) : item.identity)
        })
    }
    public var canUndo: Bool { journal.steps.contains(where: \.applied) }
    /// Batches with renames in effect, newest first.
    public var history: [BatchSummary] {
        var order: [UUID] = [], members: [UUID: [Step]] = [:]
        for step in journal.steps {
            if members[step.batch] == nil { order.append(step.batch) }
            members[step.batch, default: []].append(step)
        }
        let name = { (path: String) in (path as NSString).lastPathComponent }
        return order.reversed().compactMap { batch in
            let steps = members[batch]!
            guard steps.contains(where: \.applied) else { return nil }
            // The first hop of a case change stands for the item, as undo counts it.
            let items = steps.filter { $0.applied && !Self.isTemporary($0.source) }
            let examples = items.prefix(3).map { step -> (from: String, to: String) in
                let final = Self.isTemporary(step.destination) ? (steps.first { $0.source == step.destination }?.destination ?? step.source) : step.destination
                return (from: name(step.source), to: name(final))
            }
            return BatchSummary(id: batch, date: steps.first?.date, count: items.count, examples: examples, applied: true)
        }
    }
    public init(journalURL: URL) throws {
        self.journalURL = journalURL
        logURL = URL(fileURLWithPath: journalURL.path + ".log")
        try FileManager.default.createDirectory(at: journalURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        lockFD = open(journalURL.path + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { if lockFD >= 0 { close(lockFD) }; lockFD = -1; throw RenameError("Another app instance owns undo history.") }
        do {
            if FileManager.default.fileExists(atPath: journalURL.path) { journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalURL)) }
            guard journal.version == 1 else { throw RenameError("Unsupported journal version.") }
            rebuildPositions()
            try replayLog()
            // Identifiers for steps from older journals only become usable once they are saved.
            let adopted = adoptLegacyState()
            snapshotDue = adopted || replayedLog || journal.steps.contains(where: \.needsIdentifier)
            let count = journal.steps.count
            prune()
            // A full disk must not stop the launch: what is on disk already says the same.
            if snapshotDue || journal.steps.count != count { try? compact(force: true) }
            // An unresolved step stays in the journal and is looked at again before later work.
            try? reconcile()
            try? compact()
            launching = false
        } catch {
            if logFD >= 0 { close(logFD); logFD = -1 }
            close(lockFD); lockFD = -1
            throw error
        }
    }
    deinit {
        if logFD >= 0 { close(logFD) }
        if lockFD >= 0 { close(lockFD) }
    }
    private func rebuildPositions() {
        positions = Dictionary(journal.steps.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
    }
    static func isTemporary(_ path: String) -> Bool { (path as NSString).lastPathComponent.hasPrefix(temporaryPrefix) }

    // MARK: Durable storage

    private func save() throws {
        let data = try JSONEncoder().encode(journal)
        let tmp = journalURL.path + "." + UUID().uuidString
        let fd = open(tmp, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw RenameError("Cannot create durable undo record.") }
        defer { close(fd); unlink(tmp) }
        try writeAll(fd, data)
        // F_FULLFSYNC flushes the drive cache; fall back where unsupported.
        guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw RenameError("Undo journal sync failed.") }
        guard rename(tmp, journalURL.path) == 0 else { throw RenameError("Undo journal commit failed.") }
        // Replaced, but perhaps not durably: the log can neither be removed nor extended.
        do { try syncJournalDirectory() } catch { snapshotDue = true; throw error }
    }
    private func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < data.count {
                let n = write(fd, bytes.baseAddress!.advanced(by: offset), data.count - offset)
                guard n > 0 else { throw RenameError("Undo journal write failed: \(errnoText(errno))") }
                offset += n
            }
        }
    }
    private func syncJournalDirectory() throws {
        let parent = try directoryFD(journalURL.deletingLastPathComponent().path)
        defer { close(parent) }
        guard fsync(parent) == 0 else { throw RenameError("Undo directory sync failed.") }
    }
    private func replayLog() throws {
        guard FileManager.default.fileExists(atPath: logURL.path) else { return }
        let data = try Data(contentsOf: logURL)
        replayedLog = true
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        let terminated = data.last == 0x0A
        if terminated { lines.removeLast() }
        var records: [LogRecord] = []
        for (n, line) in lines.enumerated() {
            do { records.append(try JSONDecoder().decode(LogRecord.self, from: Data(line))) }
            catch {
                // Only the final, unterminated record can be torn by a crash.
                if n == lines.count - 1 && !terminated { break }
                throw RenameError("The undo journal log is damaged. Preserve \(logURL.path) and inspect files before recovery.")
            }
        }
        // 0.1.4 could lose the header when its disk was full. Replay is idempotent without it.
        if case .begin(let logGeneration)? = records.first {
            generation = logGeneration
            if journal.merged == logGeneration { return } // Compacted before the log was unlinked.
        }
        // 0.1.3 rewrites snapshots without step ids or `merged`, so an already merged
        // log is recognized by step content as well.
        var byContent: [String: Int]?
        let contentKey = { (s: Step) in "\(s.batch)|\(s.source)|\(s.destination)|\(s.identity)" }
        for record in records {
            if case .intent(let step) = record, positions[step.id] == nil {
                if byContent == nil { byContent = Dictionary(journal.steps.enumerated().map { (contentKey($0.element), $0.offset) }, uniquingKeysWith: { first, _ in first }) }
                if let i = byContent?[contentKey(step)] { positions[step.id] = i; continue }
            }
            apply(record)
        }
    }
    private func apply(_ record: LogRecord) {
        switch record {
        case .begin: break
        case .intent(let step):
            if positions[step.id] == nil { positions[step.id] = journal.steps.count; journal.steps.append(step) }
        case .done(let id, let observed):
            if let i = positions[id] {
                journal.steps[i].done = true; journal.steps[i].reserved = nil
                if let observed { journal.steps[i].identity = observed }
            }
        case .undone(let id):
            if let i = positions[id] { journal.steps[i].undone = true; journal.steps[i].undoing = nil; journal.steps[i].reserved = nil }
            journal.undoing = false
        case .undoing(let value): journal.undoing = value
        case .recovery(let reason): journal.recoveryRequired = reason
        case .reserved(let id, let placeholder):
            if let i = positions[id] { journal.steps[i].reserved = placeholder }
        case .abandoned(let id):
            if let i = positions[id] { journal.steps[i].abandoned = true }
        case .undoingStep(let id, let value):
            if let i = positions[id] {
                journal.steps[i].undoing = value ? true : nil
                if !value { journal.steps[i].reserved = nil }
            }
        }
    }
    /// Older journals blocked the engine as a whole. Hand their state to the steps concerned,
    /// which then resolve one by one.
    private func adoptLegacyState() -> Bool {
        let blocked = journal.recoveryRequired != nil
        journal.recoveryRequired = nil
        guard journal.undoing else { return blocked }
        journal.undoing = false
        // A reservation names the step. Otherwise it was the newest applied one, or a case hop
        // being rolled back; marking a step that was not being undone resolves to no change.
        let applied = journal.steps.indices.filter { journal.steps[$0].applied }
        let named = applied.filter { journal.steps[$0].reserved != nil }
        for i in named.isEmpty ? Array(applied.suffix(1)) + strandedHops() : named { journal.steps[i].undoing = true }
        return true
    }
    /// Durably appends one record (fsync), then applies it in memory.
    private func record(_ record: LogRecord) throws {
        if snapshotDue { try compact(force: true) }
        if logFD < 0 {
            let fd = open(logURL.path, O_CREAT | O_EXCL | O_WRONLY | O_APPEND | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw RenameError("Cannot create undo journal log: \(errnoText(errno))") }
            do { try append(.begin(generation), to: fd); try syncJournalDirectory() }
            catch { close(fd); unlink(logURL.path); throw error } // Never leave a log without its header.
            logFD = fd
        }
        try append(record, to: logFD)
        apply(record)
    }
    private func append(_ record: LogRecord, to fd: Int32) throws {
        var data = try JSONEncoder().encode(record)
        data.append(0x0A)
        let start = lseek(fd, 0, SEEK_END)
        do {
            try writeAll(fd, data)
            guard fsync(fd) == 0 else { throw RenameError("Undo journal sync failed.") }
        } catch { ftruncate(fd, start); throw error }
    }
    /// Writes the full snapshot atomically, then removes the log. Replay is idempotent,
    /// and the snapshot names the merged log generation, so a crash in between is harmless.
    private func compact(force: Bool = false) throws {
        let hasLog = logFD >= 0 || replayedLog
        guard force || hasLog else { return }
        prune()
        if hasLog { journal.merged = generation }
        try save()
        if logFD >= 0 { close(logFD); logFD = -1 }
        if hasLog {
            guard unlink(logURL.path) == 0 || errno == ENOENT else {
                replayedLog = true; snapshotDue = true
                throw RenameError("Cannot remove undo journal log: \(errnoText(errno))")
            }
        }
        replayedLog = false; snapshotDue = false
        for i in journal.steps.indices { journal.steps[i].needsIdentifier = false }
        generation = UUID()
        if hasLog { try? syncJournalDirectory() } // A merged log that reappears is ignored.
    }
    /// Drops finished batches and keeps the newest `maxBatches`. Callers take a step that
    /// disappears during a session as undone, so abandoned ones only go at launch.
    private func prune() {
        var order: [UUID] = [], live: [UUID: Bool] = [:], abandoned = Set<UUID>()
        for step in journal.steps {
            if live[step.batch] == nil { order.append(step.batch) }
            live[step.batch] = (live[step.batch] ?? false) || !step.finished
            if step.abandoned == true && !launching { abandoned.insert(step.batch) }
        }
        // Never drop a batch whose case hop is, or while unresolved may be, stranded at a temporary name.
        let stranded = strandedHops().map { journal.steps[$0].batch }
            + journal.steps.filter { $0.unresolved && (Self.isTemporary($0.source) || Self.isTemporary($0.destination)) }.map(\.batch)
        let keep = Set(order.filter { live[$0]! }.suffix(Self.maxBatches)).union(stranded).union(abandoned)
        guard keep.count < order.count else { return }
        journal.steps.removeAll { !keep.contains($0.batch) }
        rebuildPositions()
    }

    // MARK: Recovery

    private static func volumeUUID(_ folder: String) -> String? {
        (try? URL(fileURLWithPath: folder, isDirectory: true).resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString ?? VolumeFacts(folder).shareID
    }
    /// Read once per device and public call, not per file.
    private func volumeUUID(_ folder: String, device: Int32) -> String? {
        if let known = volumes[device] { return known }
        let uuid = Self.volumeUUID(folder)
        volumes[device] = .some(uuid)
        return uuid
    }
    /// A step's open folder, and the device number its volume has now.
    private struct Parent {
        let fd: Int32, device: Int32, step: Step
        /// The volume carries the UUID journaled with the step.
        let confirmed: Bool
        /// Identity in terms of the device number journaled with the step.
        func identity(_ s: stat) -> Identity { Identity(s).onDevice(s.st_dev == device ? step.identity.device : -1) }
    }
    /// What a journaled name holds right now.
    private enum Found { case item(Identity), other(Identity), absent, unknown }
    private func look(_ path: String, in parent: Parent) -> Found {
        var s = stat()
        guard fstatat(parent.fd, (path as NSString).lastPathComponent, &s, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT ? .absent : .unknown }
        // Location identity only: a content edit does not change which entry it is.
        let id = parent.identity(s)
        return id.sameLocation(parent.step.identity) ? .item(id) : .other(id)
    }
    /// Opens the folder a step worked in. Fails when its disk or folder is unavailable or was replaced.
    private func openParent(_ step: Step) throws -> Parent {
        let path = (step.source as NSString).deletingLastPathComponent
        let fd: Int32
        do { fd = try directoryFD(path) } catch { throw MoveFailure(error.localizedDescription) }
        var s = stat()
        if fstat(fd, &s) == 0 {
            // Another disk can reuse a device number, and the same disk can return with a new one.
            let sameVolume: Bool, confirmed: Bool
            // A disk does not lose its UUID, so one without is not the disk of a step that has one.
            if let stored = step.volume {
                let same = SameDisk(stored: stored, now: volumeUUID(path, device: s.st_dev), msdos: VolumeFacts(fd: fd).type == "msdos")
                sameVolume = same != .no; confirmed = same == .yes
            } else { sameVolume = s.st_dev == step.parent.device; confirmed = false }
            if sameVolume, Identity(s).onDevice(step.parent.device) == step.parent { return Parent(fd: fd, device: s.st_dev, step: step, confirmed: confirmed) }
        }
        close(fd)
        throw MoveFailure("The folder was replaced or its disk is not connected: \(path)")
    }
    /// Settles interrupted steps one at a time. A step whose folder is unavailable, or whose
    /// item is at neither name, is left as it is without affecting any other work.
    private func reconcile() throws {
        volumes = [:]
        for i in journal.steps.indices where journal.steps[i].unresolved { try resolve(i) }
        // A first case-change hop without its completed follow-up returns to the original name.
        // A failure keeps the hop in history so the next attempt or Undo can retry it.
        for i in strandedHops() { recoverHop(i) }
    }
    /// Ends a public call. A check that failed for a moment may already be possible now.
    private func finish() {
        if journal.steps.contains(where: \.unresolved) { try? reconcile() }
        try? compact()
    }
    private func resolve(_ i: Int) throws {
        let s = journal.steps[i]
        guard let parent = try? openParent(s) else { return }
        defer { close(parent.fd) }
        let source = look(s.source, in: parent), destination = look(s.destination, in: parent)
        /// Only the exact empty placeholder this engine created is ever removed.
        func clear(_ found: Found, _ path: String) -> Bool {
            guard case .other(let id) = found, let placeholder = s.reserved ?? (isMarked(path, s, in: parent) ? id : nil), Self.isPlaceholder(id, placeholder) else { return true }
            return (try? removePlaceholder(path, placeholder, in: parent)) != nil
        }
        switch (source, destination) {
        case (.unknown, _), (_, .unknown): return
        case (.item, .item): if s.done { try record(.undoingStep(s.id, false)) } // Hard links: nothing moved back.
        case (.item, _):
            if s.done || clear(destination, s.destination) { try record(.undone(s.id)) }
        case (_, .item):
            if !s.done { try record(.done(s.id)) } // Undo still refuses content edited after the interruption.
            else if clear(source, s.source) { try record(.undoingStep(s.id, false)) }
        default: return // Moved or deleted by someone else: never guess.
        }
    }
    /// First hops of a case change whose item is still at the temporary name.
    private func strandedHops() -> [Int] {
        // An unresolved follow-up may have moved the item on.
        let continued = Set(journal.steps.lazy.filter { !$0.finished && Self.isTemporary($0.source) }.map(\.source))
        return journal.steps.indices.filter { i in
            let s = journal.steps[i]
            return s.applied && Self.isTemporary(s.destination) && !continued.contains(s.destination)
        }
    }
    /// FAT and exFAT invent a new inode for an empty file at every mount. The journaled name,
    /// emptiness, and creation and modification times still identify the one made here.
    private static func isPlaceholder(_ found: Identity, _ placeholder: Identity) -> Bool {
        guard placeholder.size == 0, found.size == 0, !found.link else { return false }
        if found == placeholder { return true }
        return found.kind == UInt16(S_IFREG) && found.kind == placeholder.kind && found.device == placeholder.device && found.temporaryInode && placeholder.temporaryInode
            && found.birth == placeholder.birth && found.nanos == placeholder.nanos
            && found.modified == placeholder.modified && found.modifiedNanos == placeholder.modifiedNanos
    }
    /// Modification time given to a step's placeholders, so that a crash before the reservation
    /// is journaled still leaves them recognizable. Even seconds from 1980 on fit FAT.
    private static func mark(_ s: Step) -> Int {
        let id = s.id.uuid
        return 315_619_200 + 2 * (Int(id.0) << 20 | Int(id.1) << 12 | Int(id.2) << 4 | Int(id.3) >> 4)
    }
    private func isMarked(_ path: String, _ step: Step, in parent: Parent) -> Bool {
        var s = stat()
        return fstatat(parent.fd, (path as NSString).lastPathComponent, &s, AT_SYMLINK_NOFOLLOW) == 0
            && s.st_mtimespec.tv_sec == Self.mark(step) && s.st_mtimespec.tv_nsec == 0
    }
    private func removePlaceholder(_ path: String, _ placeholder: Identity, in parent: Parent) throws {
        let name = (path as NSString).lastPathComponent
        var s = stat()
        // rmdir refuses a folder that is no longer empty.
        guard fstatat(parent.fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0, Self.isPlaceholder(parent.identity(s), placeholder),
              unlinkat(parent.fd, name, placeholder.folder ? AT_REMOVEDIR : 0) == 0 else {
            throw MoveFailure("Cannot remove reserved placeholder \(path): \(errnoText(errno))")
        }
        guard fsync(parent.fd) == 0 else { throw MoveFailure("Directory sync failed: \(path)") }
    }

    // MARK: Moves

    /// A checked move holding its parent folder open.
    private struct Move { let parent: Parent; var fd: Int32 { parent.fd }; let source: String, destination: String; let sourceName: String, destinationName: String; let exclusive: Bool, looseTimes: Bool }
    /// Errors after which a rename may still have reached the disk.
    private static let uncertainErrors: Set<Int32> = [EIO, ENXIO, ENODEV, EINTR, ETIMEDOUT, ESTALE, EBADF, ENOTCONN, ECONNRESET, EPIPE]

    /// Between the two hops of a case change the file must reach a visible name even while it is
    /// being written. Everywhere else a content change since the preview or rename stops the move.
    private static func ignoresContent(_ s: Step, undo: Bool) -> Bool { isTemporary(undo ? s.destination : s.source) }
    /// Validates a move without changing anything. The caller closes `fd`.
    private func prepare(_ s: Step, undo: Bool) throws -> Move {
        let source = undo ? s.destination : s.source, destination = undo ? s.source : s.destination
        let parent = try openParent(s)
        do {
            let move = Move(parent: parent, source: source, destination: destination, sourceName: (source as NSString).lastPathComponent, destinationName: (destination as NSString).lastPathComponent,
                            exclusive: try exclusiveRename(in: (source as NSString).deletingLastPathComponent), looseTimes: VolumeFacts(fd: parent.fd).looseTimes)
            try checkSource(move, s, undo: undo)
            var occupant = stat()
            // Equivalent spellings always go through a temporary hop, so any entry is in the way.
            guard fstatat(parent.fd, move.destinationName, &occupant, AT_SYMLINK_NOFOLLOW) != 0 else {
                throw MoveFailure("An item named “\(move.destinationName)” already exists: \(destination)")
            }
            return move
        } catch { close(parent.fd); throw error }
    }
    private func exclusiveRename(in folder: String) throws -> Bool {
        do { return try URL(fileURLWithPath: folder).resourceValues(forKeys: [.volumeSupportsExclusiveRenamingKey]).volumeSupportsExclusiveRenaming == true }
        catch { throw MoveFailure(error.localizedDescription) }
    }
    private func checkSource(_ m: Move, _ s: Step, undo: Bool) throws {
        var current = stat()
        guard fstatat(m.fd, m.sourceName, &current, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            // Only a folder that is still in place proves that the item is gone.
            guard code == ENOENT, let again = try? openParent(s) else { throw MoveFailure("Cannot inspect \(m.source): \(errnoText(code))") }
            close(again.fd)
            // The top folder of every FAT card looks the same. Without a matching UUID this may be another card.
            guard again.confirmed || s.parent.birth != 0 else { throw MoveFailure("This item is not on the connected disk: \(m.source)") }
            throw MoveFailure("This item no longer exists: \(m.source)", missing: true)
        }
        let id = m.parent.identity(current)
        guard Self.ignoresContent(s, undo: undo) ? id.sameLocation(s.identity) : id.unchanged(s.identity, looseTimes: m.looseTimes) else {
            throw MoveFailure(id.sameLocation(s.identity) ? "The file changed: \(m.source)" : "A different item is now at \(m.source)")
        }
    }
    /// Returns the identity seen at the new name, which can have newer content.
    private func perform(_ m: Move, _ s: Step, undo: Bool) throws -> Identity {
        if m.exclusive {
            // Darwin has no inode-conditional rename. RENAME_EXCL protects the destination,
            // not source identity. Keep this gap small, then detect substitution below.
            try checkSource(m, s, undo: undo)
            try callBeforeRename()
            guard try unlocked(m, s, { renameatx_np(m.fd, m.sourceName, m.fd, m.destinationName, UInt32(RENAME_EXCL)) }) == 0 else { throw renameFailure(m) }
        } else { try reserveAndRename(m, s, undo: undo) }
        afterRename?()
        // From here the item has moved. A check that cannot run proves nothing, and an observed
        // substitute must not be raced back. Both leave the step for `reconcile` to settle.
        var moved = stat()
        guard fstatat(m.fd, m.destinationName, &moved, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw MoveFailure("Could not confirm the rename because the disk or folder stopped responding (\(errnoText(errno))). It will be checked again later: \(m.source)", uncertain: true)
        }
        guard m.parent.identity(moved).sameLocation(s.identity) else {
            throw MoveFailure("Another item took this file's place during the rename. Files were left in place: \(m.source) → \(m.destination)", uncertain: true)
        }
        do { close(try openParent(s).fd) }
        catch { throw MoveFailure("Could not confirm the rename. Files were left in place and will be checked again later. \(error.localizedDescription)", uncertain: true) }
        // Post-checks detect observed races only; hostile concurrent namespace changes
        // after a check cannot be excluded, and a batch is not atomic.
        guard fsync(m.fd) == 0 else { throw MoveFailure("Could not save the rename to disk (\(errnoText(errno))). It will be checked again later: \(m.source)", uncertain: true) }
        return m.parent.identity(moved)
    }
    private func callBeforeRename() throws {
        do { try beforeRename?() } catch { throw MoveFailure(error.localizedDescription) }
    }
    private func renameFailure(_ m: Move) -> MoveFailure {
        let code = errno
        var folder = stat()
        if code == EPERM, fstat(m.fd, &folder) == 0, folder.st_flags & Self.lockFlags != 0 {
            return MoveFailure("The folder is locked. Unlock it in Finder with Get Info, then try again: \((m.source as NSString).deletingLastPathComponent)")
        }
        return MoveFailure("\(errnoText(code)) · \(m.source)", uncertain: Self.uncertainErrors.contains(code))
    }
    /// Finder's Locked checkbox. Dashcams set it on protected clips.
    private static let lockFlags = UInt32(UF_IMMUTABLE | UF_APPEND)
    /// Takes the item's lock off for good and renames it, so it can be edited afterwards.
    /// Only a failed rename puts the lock back.
    /// The open descriptor stays with the item, so only the checked item is ever unlocked.
    private func unlocked(_ m: Move, _ s: Step, _ rename: () -> Int32) throws -> Int32 {
        var current = stat()
        guard fstatat(m.fd, m.sourceName, &current, AT_SYMLINK_NOFOLLOW) == 0, current.st_flags & Self.lockFlags != 0 else { return rename() }
        let item = openat(m.fd, m.sourceName, O_RDONLY | O_SYMLINK | O_NONBLOCK)
        guard item >= 0 else { throw MoveFailure("Cannot unlock this item: \(errnoText(errno)) · \(m.source)") }
        defer { close(item) }
        var opened = stat()
        guard fstat(item, &opened) == 0, m.parent.identity(opened).sameLocation(s.identity) else { throw MoveFailure("A different item is now at \(m.source)") }
        guard fchflags(item, opened.st_flags & ~Self.lockFlags) == 0 else { throw MoveFailure("Cannot unlock this item: \(errnoText(errno)) · \(m.source)") }
        let result = rename(), code = errno
        if result != 0 { fchflags(item, opened.st_flags) }
        errno = code
        return result
    }
    /// FAT-family fallback: plain rename() overwrites, so first create the destination
    /// exclusively, journal it, re-check both ends, then rename over that placeholder.
    private func reserveAndRename(_ m: Move, _ s: Step, undo: Bool) throws {
        if s.identity.folder {
            guard mkdirat(m.fd, m.destinationName, 0o700) == 0 else { throw renameFailure(m) }
        } else {
            let created = openat(m.fd, m.destinationName, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard created >= 0 else { throw renameFailure(m) }
            close(created)
        }
        let mark = timespec(tv_sec: Self.mark(s), tv_nsec: 0)
        utimensat(m.fd, m.destinationName, [mark, mark], AT_SYMLINK_NOFOLLOW)
        var rs = stat()
        let placeholder: Identity? = fstatat(m.fd, m.destinationName, &rs, AT_SYMLINK_NOFOLLOW) == 0 ? m.parent.identity(rs) : nil
        afterReserve?()
        /// Whether the placeholder is known to be gone.
        func discard() -> Bool {
            guard let placeholder else { return false }
            var cs = stat()
            guard fstatat(m.fd, m.destinationName, &cs, AT_SYMLINK_NOFOLLOW) == 0 else {
                // A forced unmount also reports ENOENT, which proves nothing.
                guard errno == ENOENT, let again = try? openParent(s) else { return false }
                close(again.fd)
                return true
            }
            guard m.parent.identity(cs).unchanged(placeholder, looseTimes: m.looseTimes) else { return true }
            guard unlinkat(m.fd, m.destinationName, placeholder.folder ? AT_REMOVEDIR : 0) == 0 else { return false }
            fsync(m.fd)
            return true
        }
        do {
            guard let placeholder else { throw MoveFailure("Cannot inspect reserved destination: \(m.destination)") }
            try record(.reserved(s.id, placeholder))
            try callBeforeRename()
            var cp = stat()
            try checkSource(m, s, undo: undo)
            guard fstatat(m.fd, m.destinationName, &cp, AT_SYMLINK_NOFOLLOW) == 0, m.parent.identity(cp).unchanged(placeholder, looseTimes: m.looseTimes) else { throw MoveFailure("Destination changed while reserved; nothing was overwritten: \(m.destination)") }
            guard try unlocked(m, s, { renameat(m.fd, m.sourceName, m.fd, m.destinationName) }) == 0 else { throw renameFailure(m) }
        } catch {
            // Keep the reservation journaled until its placeholder is known to be gone.
            guard discard() else { throw MoveFailure(error.localizedDescription, uncertain: true) }
            throw error
        }
    }
    @discardableResult
    private func execute(_ source: String, _ destination: String, _ identity: Identity, _ parent: Identity, _ batch: UUID, _ date: Date) throws -> (id: UUID, identity: Identity) {
        var step = Step(source: source, destination: destination, identity: identity, parent: parent, batch: batch, date: date)
        let move = try prepare(step, undo: false)
        defer { close(move.fd) }
        step.volume = volumeUUID((source as NSString).deletingLastPathComponent, device: move.parent.device)
        try record(.intent(step))
        let observed: Identity
        do { observed = try perform(move, step, undo: false) }
        catch {
            if (error as? MoveFailure)?.uncertain != true { try record(.undone(step.id)) }
            throw error
        }
        try record(.done(step.id, observed == identity ? nil : observed))
        return (step.id, observed)
    }
    /// Returns an item to its visible name. One retry covers a passing failure.
    private func recoverHop(_ i: Int) {
        do { try undoStep(i) } catch { if journal.steps[i].applied { try? undoStep(i) } }
    }
    private func undoStep(_ i: Int) throws {
        let step = journal.steps[i]
        // Nothing is journaled unless the undo can start.
        let move = try prepare(step, undo: true)
        defer { close(move.fd) }
        try record(.undoingStep(step.id, true))
        do { _ = try perform(move, step, undo: true) }
        catch {
            if (error as? MoveFailure)?.uncertain != true { try record(.undoingStep(step.id, false)) }
            throw error
        }
        try record(.undone(step.id))
    }
    @discardableResult
    public func apply(_ plan: [PlanItem], cancelled: () -> Bool = { false }, beforeMove: ((PlanItem) throws -> Void)? = nil, progress: ((Int, Int) -> Void)? = nil) throws -> ApplyOutcome {
        // Preflight the whole batch: moving this storage (or any ancestor) would
        // detach the journal/lock after an earlier rename had already succeeded.
        func storageKey(_ path: String) -> String {
            filesystemNameKey(URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path)
        }
        let storage = [journalURL.path, journalURL.path + ".lock", logURL.path].map(storageKey)
        for item in plan {
            let parent = URL(fileURLWithPath: item.entry.path).deletingLastPathComponent()
            let destination = URL(fileURLWithPath: item.destination).standardizedFileURL
            guard destination.path == item.destination, destination.deletingLastPathComponent().path == parent.path,
                  RenameOperation.nameProblem(destination.lastPathComponent, original: item.entry.name) == nil else {
                throw RenameError("Destination must be a valid name in the same folder: \(item.destination)")
            }
            if Planner.emptyFile(item.entry.identity), VolumeFacts(parent.path).fat {
                throw RenameError("\(Planner.emptyFileProblem) \(item.entry.path)")
            }
            for path in [item.entry.path, item.destination] {
                let key = storageKey(path)
                guard !storage.contains(where: { $0 == key || $0.hasPrefix(key + "/") }) else {
                    throw RenameError("Cannot rename undo storage or a directory containing it.")
                }
            }
        }
        defer { finish() }
        try reconcile()
        let batch = UUID(), date = Date()
        var renamed = 0
        progress?(0, plan.count)
        for item in plan {
            if cancelled() { return ApplyOutcome(renamed: renamed, total: plan.count, cancelled: true) }
            try beforeMove?(item)
            let sourceName = (item.entry.path as NSString).lastPathComponent, destinationName = (item.destination as NSString).lastPathComponent
            // Journal a temporary hop only for filesystem-equivalent case/Unicode changes of this same entry.
            if filesystemNameKey(sourceName) == filesystemNameKey(destinationName),
               let id = try? Identity.read(item.destination), id.sameLocation(item.entry.identity) {
                let temporary = (item.entry.path as NSString).deletingLastPathComponent + "/" + Self.temporaryPrefix + UUID().uuidString
                let hop = try execute(item.entry.path, temporary, item.entry.identity, item.entry.parent, batch, date)
                do { try execute(temporary, item.destination, hop.identity, item.entry.parent, batch, date) }
                catch {
                    // Never strand the item under the temporary name.
                    if let i = positions[hop.id], strandedHops().contains(i) { recoverHop(i) }
                    throw error
                }
            } else { try execute(item.entry.path, item.destination, item.entry.identity, item.entry.parent, batch, date) }
            renamed += 1
            progress?(renamed, plan.count)
        }
        return ApplyOutcome(renamed: renamed, total: plan.count, cancelled: false)
    }
    /// Undoes the newest batch that still has renames in effect. Throws the first reason when
    /// nothing in it could be restored or given up as missing.
    @discardableResult
    public func undo(progress: ((Int, Int) -> Void)? = nil) throws -> ApplyOutcome {
        defer { finish() }
        try reconcile()
        guard let batch = journal.steps.last(where: \.applied)?.batch else { return ApplyOutcome(renamed: 0, total: 0, cancelled: false) }
        let outcome = try restore([batch], progress: progress)
        if outcome.renamed == 0, let first = outcome.skipped.first, !outcome.skipped.contains(where: \.missing) { throw RenameError(first.reason) }
        return outcome
    }
    /// Undoes every newer applied batch, then `batchID`, continuing past items it cannot restore.
    @discardableResult
    public func undo(through batchID: UUID, progress: ((Int, Int) -> Void)? = nil) throws -> ApplyOutcome {
        defer { finish() }
        try reconcile()
        let applied = history.map(\.id)
        guard let position = applied.firstIndex(of: batchID) else { throw RenameError("That batch is no longer in undo history.") }
        return try restore(Array(applied[...position]), progress: progress)
    }
    /// Throws only when the journal cannot be written.
    private func restore(_ targets: [UUID], progress: ((Int, Int) -> Void)?) throws -> ApplyOutcome {
        let targetSet = Set(targets)
        let total = journal.steps.filter { targetSet.contains($0.batch) && $0.applied && !Self.isTemporary($0.source) }.count
        var outcome = ApplyOutcome(renamed: 0, total: total, cancelled: false)
        var skippedHops: [String: Bool] = [:] // Temporary names of reported case changes, and whether the item is missing.
        var movesByItem: [String: [Int]]?
        let itemKey = { (i: Identity) in "\(i.birth)|\(i.nanos)|\(i.kind)" }
        let canBeSameItem = { (a: Identity, b: Identity) in a.inode == b.inode || a.temporaryInode != b.temporaryInode }
        progress?(0, total)
        for batch in targets {
            // Restore ancestors before children within each batch.
            for i in journal.steps.indices.reversed() where journal.steps[i].batch == batch && journal.steps[i].applied {
                let step = journal.steps[i]
                // The original name can be another spelling of the current one, so a case change
                // is settled by its second hop alone.
                if let missing = skippedHops[step.destination] {
                    if missing { try record(.abandoned(step.id)) }
                    continue
                }
                var failure: MoveFailure?
                do {
                    do { try undoStep(i) }
                    // Do not leave the item under its temporary name because of a passing failure.
                    catch is MoveFailure where Self.isTemporary(step.destination) && journal.steps[i].applied { try undoStep(i) }
                } catch let error as MoveFailure { failure = error }
                if var problem = failure, problem.missing {
                    if isAtSource(step) { try record(.undone(step.id)); failure = nil } // Someone already renamed it back.
                    else {
                        if movesByItem == nil { movesByItem = Dictionary(grouping: journal.steps.indices, by: { itemKey(journal.steps[$0].identity) }) }
                        if movesByItem![itemKey(step.identity)]!.contains(where: { $0 > i && !journal.steps[$0].finished && canBeSameItem(journal.steps[$0].identity, step.identity) }) {
                            problem = MoveFailure("A later rename of this item was not undone: \(step.destination)")
                        } else { try record(.abandoned(step.id)) }
                        failure = problem
                    }
                }
                if let failure {
                    let path = Self.isTemporary(step.destination) ? step.source : step.destination
                    outcome.skipped.append(SkippedItem(path: path, reason: failure.message, missing: failure.missing))
                    if Self.isTemporary(step.source) { skippedHops[step.source] = failure.missing }
                } else if !Self.isTemporary(step.source) { outcome.renamed += 1; progress?(outcome.renamed, total) }
            }
        }
        return outcome
    }
    private func isAtSource(_ step: Step) -> Bool {
        guard let parent = try? openParent(step) else { return false }
        defer { close(parent.fd) }
        if case .item = look(step.source, in: parent) { return true }
        return false
    }
}

func directoryNames(_ path: String) throws -> [String] {
    let fd = try directoryFD(path)
    guard let directory = fdopendir(fd) else { let code = errno; close(fd); throw RenameError("Cannot list folder \(path): \(errnoText(code))") }
    defer { closedir(directory) }
    var names: [String] = []
    errno = 0
    while let entry = readdir(directory) {
        let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
        }
        if name != "." && name != ".." { names.append(name) }
        errno = 0
    }
    guard errno == 0 else { throw RenameError("Cannot list folder \(path): \(errnoText(errno))") }
    return names
}
