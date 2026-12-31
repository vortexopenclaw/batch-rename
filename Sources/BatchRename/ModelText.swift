import Foundation
@preconcurrency import RenameCore

/// User-facing model copy. Counts use explicit singular and plural forms so each
/// string can be localized as a whole sentence.
enum ModelText {
    static func number(_ n: Int) -> String { n.formatted(.number) }
    static func items(_ n: Int) -> String {
        n == 1 ? String(localized: "1 item") : String(localized: "\(number(n)) items")
    }
    static func ready(changes: Int, problems: Int) -> String {
        if changes == 0 && problems == 0 { return String(localized: "No changes to make.") }
        let lead = changes == 1 ? String(localized: "1 change ready.")
            : changes == 0 ? String(localized: "No changes ready.")
            : String(localized: "\(number(changes)) changes ready.")
        let tail = problems == 0 ? String(localized: "No files are overwritten.")
            : problems == 1 ? String(localized: "1 has a problem.")
            : String(localized: "\(number(problems)) have problems.")
        return lead + " " + tail
    }
    static func alreadyRenamed(_ n: Int) -> String {
        n == 1 ? String(localized: "This item was already renamed. Click Rename Again to change it.")
            : String(localized: "These \(number(n)) items were already renamed. Click Rename Again to change them.")
    }
    static func notFound(_ search: String) -> String { String(localized: "No names contain “\(search)”.") }
    static func renameTitle(_ n: Int) -> String {
        n == 1 ? String(localized: "Rename 1 Item") : String(localized: "Rename \(number(n)) Items")
    }
    static func renamed(files: Int, folders: Int) -> String {
        let f = files == 1 ? String(localized: "1 file") : String(localized: "\(number(files)) files")
        let d = folders == 1 ? String(localized: "1 folder") : String(localized: "\(number(folders)) folders")
        switch (files > 0, folders > 0) {
        case (true, true): return String(localized: "Renamed \(f) and \(d).")
        case (false, true): return String(localized: "Renamed \(d).")
        default: return String(localized: "Renamed \(f).")
        }
    }
    static func progress(undoing: Bool, done: Int, total: Int) -> String {
        undoing ? String(localized: "Undoing \(number(done)) of \(number(total))")
            : String(localized: "Renaming \(number(done)) of \(number(total))")
    }
    static let undoAvailable = String(localized: "Undo is available.")
    static func cancelled(renamed: Int, total: Int, undo: Bool) -> String {
        guard renamed > 0 else { return String(localized: "Cancelled. Nothing was renamed.") }
        let text = String(localized: "Cancelled after \(number(renamed)) of \(number(total)).")
        return undo ? text + " " + undoAvailable : text
    }
    static func stopped(_ error: String, renamed: String?, undo: Bool) -> String {
        var parts: [String] = []
        if let renamed { parts.append(renamed) }
        parts.append(String(localized: "Stopped: \(error)"))
        if undo { parts.append(undoAvailable) }
        return parts.joined(separator: " ")
    }
    static func restored(_ n: Int) -> String {
        n == 1 ? String(localized: "Restored 1 original name.") : String(localized: "Restored \(number(n)) original names.")
    }
    /// Outcome of an undo that continued past items it could not restore. `missing` counts items
    /// that no longer exist, and `failures` holds the reason for every other skipped item.
    static func restored(_ n: Int, missing: Int, failures: [String]) -> String {
        guard missing > 0 || !failures.isEmpty else { return restored(n) }
        var parts = [n == 0 ? String(localized: "Nothing was restored.") : String(localized: "Restored \(items(n)).")]
        if missing > 0 {
            parts.append(missing == 1 ? String(localized: "1 item no longer exists.") : String(localized: "\(number(missing)) items no longer exist."))
        }
        if let reason = failures.first {
            if failures.count == 1 { parts.append(String(localized: "1 item could not be restored: \(reason)")) }
            else if Set(failures).count == 1 { parts.append(String(localized: "\(number(failures.count)) items could not be restored: \(reason)")) }
            else { parts.append(String(localized: "\(number(failures.count)) items could not be restored. First problem: \(reason)")) }
        }
        return parts.joined(separator: " ")
    }
    static func undoStopped(_ error: String) -> String { String(localized: "Undo stopped safely: \(error)") }
    static func missingRoots(_ n: Int) -> String {
        n == 1 ? String(localized: "Skipped 1 item that no longer exists.") : String(localized: "Skipped \(number(n)) items that no longer exist.")
    }
    /// Items that exist but could not be opened. macOS reports its own privacy blocks as EPERM.
    static func blocked(_ n: Int, code: Int32) -> String {
        let count = items(n)
        if code == EPERM {
            return String(localized: "macOS blocked access to \(count). Allow Batch Rename in System Settings > Privacy & Security > Files & Folders, then add \(n == 1 ? "it" : "them") again.")
        }
        return String(localized: "\(count) couldn't be opened: \(String(cString: strerror(code))).")
    }
    static func unreadable(_ n: Int) -> String {
        n == 1 ? String(localized: "1 item couldn't be read.") : String(localized: "\(number(n)) items couldn't be read.")
    }
    static func droppedSkipped(_ n: Int) -> String {
        n == 1 ? String(localized: "1 dropped item was skipped because it isn't a file on disk.")
            : String(localized: "\(number(n)) dropped items were skipped because they aren't files on disk.")
    }
    static func companions(_ n: Int) -> String {
        n == 1 ? String(localized: "Also applied to 1 companion file.") : String(localized: "Also applied to \(number(n)) companion files.")
    }
    static func header(visible: Int, total: Int) -> String {
        visible == total ? items(total) : String(localized: "Showing \(number(visible)) of \(items(total))")
    }
    static let clearedList = String(localized: "List cleared. Description and undo history preserved.")
    static let dropToBegin = String(localized: "Drop files or folders here to begin.")
    static let nothingToUndo = String(localized: "Nothing to undo")
    /// Time only for today, otherwise date and time. Journals from before 0.2 have no date.
    static func historyDate(_ date: Date?) -> String {
        guard let date else { return String(localized: "Earlier") }
        return Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened) : date.formatted(date: .abbreviated, time: .shortened)
    }
    static func undoHelp(count: Int, date: Date?) -> String {
        guard date != nil else { return String(localized: "Undo renaming \(items(count))") }
        return String(localized: "Undo renaming \(items(count)) from \(historyDate(date))")
    }
    static func undoThroughPrompt(batches: Int, items count: Int) -> String {
        let b = batches == 1 ? String(localized: "1 batch") : String(localized: "\(number(batches)) batches")
        return String(localized: "Undo \(b), \(items(count))?")
    }
    static func quitting(undo: Bool) -> String {
        undo ? String(localized: "Batch Rename will quit when undo finishes.")
            : String(localized: "Stopping after the current item. Batch Rename will quit when it's safe.")
    }
}

// Display labels stay separate from Codable raw values, which are storage only.
extension Action {
    var label: String {
        switch self {
        case .append: return String(localized: "Add text to end")
        case .prepend: return String(localized: "Add text to beginning")
        case .replace: return String(localized: "Find & replace")
        case .number: return String(localized: "Rename and number")
        }
    }
}
/// The order the `number` action counts in, which is also the order the list shows.
enum ListOrder: String, CaseIterable {
    case created, createdNewest, modified, modifiedNewest, name, nameReversed, manual
    var label: String {
        switch self {
        case .created: return String(localized: "Date created, oldest first")
        case .createdNewest: return String(localized: "Date created, newest first")
        case .modified: return String(localized: "Date modified, oldest first")
        case .modifiedNewest: return String(localized: "Date modified, newest first")
        case .name: return String(localized: "Name, A to Z")
        case .nameReversed: return String(localized: "Name, Z to A")
        case .manual: return String(localized: "My order (drag rows)")
        }
    }
    /// Ties fall back to Finder-style name order (2 before 10), then the path, so numbering is repeatable.
    func precedes(_ a: Entry, _ b: Entry) -> Bool {
        func byName(_ x: Entry, _ y: Entry) -> Bool {
            let order = x.listedName.localizedStandardCompare(y.listedName)
            return order == .orderedSame ? x.path < y.path : order == .orderedAscending
        }
        func byDate(_ x: (Int64, Int64), _ y: (Int64, Int64), newest: Bool) -> Bool {
            x == y ? byName(a, b) : newest ? x > y : x < y
        }
        func modified(_ e: Entry) -> (Int64, Int64) {
            // Identity leaves out folder dates.
            let seconds = e.modified?.timeIntervalSince1970 ?? 0
            return e.identity.folder ? (Int64(seconds.rounded(.down)), 0) : (e.identity.modified, e.identity.modifiedNanos)
        }
        switch self {
        case .created, .createdNewest: return byDate((a.identity.birth, a.identity.nanos), (b.identity.birth, b.identity.nanos), newest: self == .createdNewest)
        case .modified, .modifiedNewest: return byDate(modified(a), modified(b), newest: self == .modifiedNewest)
        case .nameReversed: return byName(b, a)
        case .name, .manual: return byName(a, b)
        }
    }
}
extension Occurrences {
    var label: String {
        switch self {
        case .all: return String(localized: "All occurrences")
        case .first: return String(localized: "First occurrence")
        }
    }
}
extension Scope {
    var label: String {
        switch self {
        case .base: return String(localized: "The file name without the extension")
        case .full: return String(localized: "The entire file name and extension")
        case .ext: return String(localized: "The file extension")
        }
    }
}

enum UndoRoute: Equatable { case text, batch, none }
/// Cmd+Z goes to the text being edited first; otherwise it undoes the last batch.
enum UndoRouting {
    /// With a sheet open, a batch undo needs the sheet's confirmation, so Cmd+Z only undoes text.
    static func undo(editingText: Bool, sheetOpen: Bool = false, batchAvailable: Bool, locked: Bool) -> UndoRoute {
        if editingText || sheetOpen { return .text }
        return batchAvailable && !locked ? .batch : .none
    }
    /// Batches are never redone.
    static func redo(editingText: Bool) -> UndoRoute { editingText ? .text : .none }
}

enum CompanionEdit {
    /// Splits at the final dot (not a leading one). The extension keeps its dot.
    static func split(_ name: String) -> (stem: String, ext: String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        return (String(name[..<dot]), String(name[dot...]))
    }
    static func commonEnds(_ a: [Character], _ b: [Character]) -> (prefix: Int, suffix: Int) {
        var p = 0
        while p < a.count && p < b.count && a[p] == b[p] { p += 1 }
        var s = 0
        while s < a.count - p && s < b.count - p && a[a.count - 1 - s] == b[b.count - 1 - s] { s += 1 }
        return (p, s)
    }
    /// Applies the middle of an edited name to a companion with an equally long automatic stem.
    /// Returns nil when the edit replaced the part that tells the two apart (such as F and R):
    /// both would get the same name.
    static func propagate(automatic: String, edited: String, companion: String) -> String? {
        let a = split(automatic), e = split(edited), c = split(companion)
        guard a.ext == e.ext else { return nil }
        let stem = Array(a.stem), new = Array(e.stem), other = Array(c.stem)
        guard other.count == stem.count else { return nil }
        let (p, s) = commonEnds(stem, new)
        let result = Array(other[..<p] + new[p..<(new.count - s)] + other[(other.count - s)...])
        guard other == stem || result != new else { return nil }
        return String(result) + c.ext
    }
    /// Highlight ranges for a hand-edited name: the span between the common prefix and suffix.
    static func highlight(original: String, edited: String) -> (source: NSRange, replacement: NSRange) {
        let o = Array(original), e = Array(edited)
        let (p, s) = commonEnds(o, e)
        let source = NSRange(location: String(o[..<p]).utf16.count, length: String(o[p..<(o.count - s)]).utf16.count)
        let replacement = NSRange(location: String(e[..<p]).utf16.count, length: String(e[p..<(e.count - s)]).utf16.count)
        return (source, replacement)
    }
}

/// Files opened before the model exists (Dock drops, Open With at cold launch).
@MainActor struct OpenRequests {
    private(set) var pending: [URL] = []
    mutating func receive(_ urls: [URL], model: Model?) {
        if let model { model.add(urls) } else { pending.append(contentsOf: urls) }
    }
    mutating func attach(_ model: Model) {
        guard !pending.isEmpty else { return }
        model.add(pending)
        pending = []
    }
}
