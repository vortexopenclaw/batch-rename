import Foundation
import AppKit
@preconcurrency import RenameCore

final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ value: Bool) { lock.lock(); self.value = value; lock.unlock() }
    var requested: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// Lets through at most one worker progress update per interval, plus the final one.
final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    private let interval: TimeInterval
    init(interval: TimeInterval = 0.05) { self.interval = interval }
    func shouldPost(done: Int, total: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard done >= total || now.timeIntervalSince(last) >= interval else { return false }
        last = now
        return true
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    var value: Int {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

enum OperationState: Equatable { case idle, scanning, applying, undoing, installing }
enum QuitDecision: Equatable { case now, later }

struct TypeCount: Equatable {
    /// Lowercased extension without the dot; empty for files without one.
    var type: String
    var count: Int
    var label: String { type.isEmpty ? String(localized: "No Extension") : type.uppercased() }
}

struct Row: Identifiable {
    var id = UUID()
    var entry: Entry
    var original: String
    var proposed: String
    /// The name the current operation produces, ignoring any manual edit.
    var automatic = ""
    var done = false
    /// Position in the scan, restored when numbering is turned off.
    var added = 0
    /// 1-based position used for the last preview's sequence number.
    var number: Int?
    /// Name-level problem from the operation (for example missing find text).
    var error: String?
    /// Filesystem problem from the planner, valid while `proposed == problemName`.
    var problem: String?
    var problemName: String?
    /// The new name was typed by hand, or follows a companion edit.
    var manual = false
    var preview: NamePreview?
    var issue: String? { error ?? problem }
    var changes: Bool { !proposed.utf8.elementsEqual(original.utf8) }
    var status: String {
        if done { return String(localized: "Completed") }
        if let issue { return issue }
        if manual { return String(localized: "Edited") }
        if preview?.skipped == true { return String(localized: "Already ends with this text") }
        return changes ? String(localized: "Pending") : String(localized: "Unchanged")
    }
}

extension Entry {
    /// `name` without its disk access (`URL` checks whether the path is a folder), for the main thread.
    var listedName: String { (path as NSString).lastPathComponent }
}

/// A directory entry: its path plus the identity of the item there.
struct EntryKey: Hashable {
    var path: String
    let device: Int32, inode: UInt64, birth: Int64, nanos: Int64
    init(_ entry: Entry) {
        path = entry.path
        device = entry.identity.device; inode = entry.identity.inode; birth = entry.identity.birth; nanos = entry.identity.nanos
    }
}

/// How a listed item got its current name.
struct Completion {
    var identity: Identity
    /// The name it had before.
    var original: String
    var operation: RenameOperation
}

/// Where finished steps moved paths, including everything inside renamed folders.
struct PathMap {
    private var moves: [(from: String, to: String)]
    private var bySource: [String: [Int]] = [:]
    init(_ steps: [Step], reverse: Bool) {
        moves = steps.map { reverse ? ($0.destination, $0.source) : ($0.source, $0.destination) }
        for (i, move) in moves.enumerated() { bySource[move.from, default: []].append(i) }
    }
    /// `renamed` is true when the item itself was a step, not only a folder above it.
    func map(_ path: String) -> (path: String, renamed: Bool) {
        var path = path, renamed = false, next = 0
        while next < moves.count {
            // The earliest remaining step that moves this path or a folder above it.
            var found: (step: Int, prefix: Substring)?
            for prefix in Self.selfAndAncestors(path) {
                if let i = bySource[String(prefix)]?.first(where: { $0 >= next }), i < found?.step ?? Int.max { found = (i, prefix) }
            }
            guard let found else { break }
            if found.prefix.endIndex == path.endIndex { renamed = true }
            path = moves[found.step].to + path[found.prefix.endIndex...]
            next = found.step + 1
        }
        return (path, renamed)
    }
    static func selfAndAncestors(_ path: String) -> [Substring] {
        var result = [path[...]]
        while let slash = result.last!.lastIndex(of: "/"), slash > path.startIndex { result.append(path[..<slash]) }
        return result
    }
}

@MainActor final class Model: ObservableObject {
    // MARK: Rows and filtering

    @Published var rows: [Row] = [] { didSet { refreshVisible() } }
    /// Rows after the type filter, in display order.
    @Published private(set) var visibleRows: [Row] = []
    @Published private(set) var typeCounts: [TypeCount] = []
    /// Changes whenever `visibleRows` is republished; the table reloads only on change.
    private(set) var rowsVersion = 0
    @Published var selection = Set<UUID>()
    @Published private(set) var disabledTypes = Set<String>()
    /// Hand-typed names keyed by directory entry (path plus identity).
    @Published private(set) var overrides: [EntryKey: String] = [:]
    /// Order of hand edits; a companion group's other rows follow its newest edit.
    private var editOrder: [EntryKey: Int] = [:]
    private var editCounter = 0
    /// Companion rows the user set back to automatic, so they stop following the group's edit.
    private var keepAutomatic = Set<EntryKey>()
    private var excluded = Set<String>()

    // MARK: Settings

    @Published var operation = RenameOperation() {
        didSet { guard operation != oldValue else { return }; usedNumbers = [:]; resetNotes(); preview() }
    }
    @Published var files = true { didSet { if files != oldValue { resetNotes(); rebuild() } } }
    @Published var folders = false { didSet { if folders != oldValue { resetNotes(); rebuild() } } }
    @Published var recursive = false { didSet { if recursive != oldValue { resetNotes(); rebuild() } } }
    /// Also adds rear or interior clips and sidecar files that share a clip's name.
    @Published var companions: Bool {
        didSet {
            guard companions != oldValue else { return }
            store.companions = companions
            resetNotes(); refreshVisible(); rebuild()
        }
    }
    @Published private(set) var recentTexts: [String]
    @Published private(set) var presets: [Preset]
    private let store: SettingsStore

    /// The order rows are numbered and shown in. Only the numbering action uses it.
    @Published var listOrder = ListOrder.created {
        didSet {
            guard listOrder != oldValue else { return }
            if listOrder == .manual && !movingRows { rankManually(rows) }
            resetNotes(); preview()
        }
    }
    private var manualRank: [EntryKey: Int] = [:]
    private var movingRows = false
    /// Positions already used by rows completed with the current settings. Rows left after a
    /// cancelled batch, or added later, take the free ones instead of starting over. Undo
    /// frees only the numbers of the rows it restores.
    private var usedNumbers: [EntryKey: Int] = [:]

    // MARK: Operation state

    @Published private(set) var state: OperationState = .idle
    /// The table's inline New Name editor is open; Rename waits until it closes.
    @Published var inlineEditing = false
    /// A file operation (scan, rename, or undo) is running. Installation is separate.
    var busy: Bool { state == .scanning || state == .applying || state == .undoing }
    var installing: Bool { state == .installing }
    var controlsLocked: Bool { state != .idle }
    /// Hand edits are accepted while idle or scanning; preview waits for the scan.
    var namesEditable: Bool { state == .idle || state == .scanning }
    var canCancel: Bool { state == .applying }
    @Published var message = ModelText.dropToBegin
    /// Paths and errors behind the last scan's summary, for the message tooltip.
    @Published private(set) var scanIssues: [String] = []
    @Published var undoAvailable = false
    @Published private(set) var history: [BatchSummary] = []
    /// Outcome of the last operation (rename, undo, clear). Replaces the ready summary.
    private var outcome: String?
    /// Short notes (drops, companion edits) shown before the ready summary.
    private var notes: [String] = []
    /// Notes from drops during a rename or undo, shown after its outcome.
    private var queuedNotes: [String] = []
    /// Summary of the last scan's skipped items, replaced by every scan.
    private var scanNotes: [String] = []

    // MARK: Validation

    private var generation = 0
    @Published private(set) var validatedGeneration = 0
    private var plan: [PlanItem] = []
    private var proposalCount = 0
    private var previewPending = false
    /// No file operation is running and the current preview has been validated.
    var isIdle: Bool { state == .idle && (engine == nil || validatedGeneration == generation) }
    var canRename: Bool { state == .idle && !inlineEditing && engine != nil && validatedGeneration == generation && !plan.isEmpty }
    /// Valid renames once validated; until then, the proposed changes.
    var pendingCount: Int { validatedGeneration == generation ? plan.count : proposalCount }
    var renameTitle: String { ModelText.renameTitle(pendingCount) }
    var headerSummary: String { ModelText.header(visible: visibleRows.count, total: rows.count) }
    var hasSequenceToken: Bool { operation.hasSequenceToken }

    // Internal deterministic test seams. Both run on the worker queue.
    var beforeMoveForTesting: ((PlanItem) throws -> Void)?
    var beforeValidationForTesting: (() -> Void)?
    /// Called for every completed path read from disk, on the reading thread.
    nonisolated(unsafe) static var inspectionForTesting: ((String) -> Void)?

    private var inventory = Inventory()
    /// Items renamed while listed. They stay completed across rescans, so the same settings never
    /// apply twice. Taking an item off the list forgets it, and adding it again starts over.
    private var completions: [String: Completion] = [:]
    var startupHealthy: Bool { engine != nil }
    private var engine: Engine?
    private var engineFailure: String?
    private let cancellation = Cancellation()
    private var quitHandler: (() -> Void)?
    private let worker = DispatchQueue(label: "BatchRename.filesystem")
    private var pendingURLs: [URL] = []
    private var rebuildPending = false

    init(journalURL: URL? = nil, defaults: UserDefaults = .standard) {
        store = SettingsStore(defaults: defaults)
        companions = store.companions
        recentTexts = store.recentTexts
        presets = store.presets
        do {
            let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Batch Rename")
            engine = try Engine(journalURL: journalURL ?? AppUpdater.fixtureJournal ?? root.appendingPathComponent("undo.json"))
            refreshHistory()
        } catch { engineFailure = "Rename unavailable: " + error.localizedDescription; message = engineFailure! }
    }

    // MARK: Installation and quitting

    func beginInstallation() -> Bool {
        guard state == .idle else { return false }
        state = .installing; inlineEditing = false
        return true
    }
    func endInstallation() {
        guard state == .installing else { return }
        state = .idle
        drainPending()
        if state == .idle && (previewPending || validatedGeneration != generation) { preview() }
    }
    func cancel() { cancellation.set(true) }
    /// Scans and installation may quit at once. A rename is cancelled after the current
    /// item and an undo runs to completion; `onReady` fires when it is safe to quit.
    func requestQuit(onReady: @escaping () -> Void) -> QuitDecision {
        switch state {
        case .idle, .scanning, .installing: return .now
        case .applying, .undoing:
            quitHandler = onReady
            if state == .applying { cancel() }
            message = ModelText.quitting(undo: state == .undoing)
            return .later
        }
    }
    private func finishQuitIfRequested() {
        guard let handler = quitHandler else { return }
        quitHandler = nil
        handler()
    }

    // MARK: Adding and removing

    func add(_ urls: [URL]) { add(urls, notes: []) }
    private func add(_ urls: [URL], notes: [String]) {
        if state == .applying || state == .undoing { queuedNotes += notes } else { outcome = nil; self.notes = notes }
        pendingURLs.append(contentsOf: urls)
        rebuild()
    }
    /// `nil` stands for a dropped item that could not be loaded as a file URL.
    func receiveDrop(_ items: [URL?]) {
        // The scan opens the files off the main thread and reports what is missing or blocked.
        let valid = items.compactMap { $0 }.filter(\.isFileURL)
        let skipped = items.count - valid.count
        let dropNotes = skipped > 0 ? [ModelText.droppedSkipped(skipped)] : []
        guard !valid.isEmpty else {
            guard skipped > 0 else { return }
            if state == .applying || state == .undoing { queuedNotes += dropNotes; return }
            outcome = nil; notes = dropNotes; message = dropNotes.joined(separator: " ")
            return
        }
        add(valid, notes: dropNotes)
    }
    func choose() {
        let panel = NSOpenPanel(); panel.canChooseFiles = true; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Add")
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            if response == .OK { self?.add(panel.urls) }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow { panel.beginSheetModal(for: window, completionHandler: handler) }
        else { panel.begin(completionHandler: handler) }
    }
    func removeSelected() {
        guard state == .idle else { return }
        let entries = rows.filter { selection.contains($0.id) }.map(\.entry)
        excluded.formUnion(entries.map(\.path))
        for entry in entries { completions[entry.path] = nil }
        rows.removeAll { selection.contains($0.id) }
        forgetEmptiedRoots(entries)
        selection = []
        preview()
    }
    /// Exclusions hide the removed rows. A root stays while anything it added is still listed
    /// (a folder's contents, a clip's companions) and is forgotten once nothing is, so deleting
    /// it later is not reported.
    private func forgetEmptiedRoots(_ removed: [Entry]) {
        func sources(_ paths: [String]) -> (paths: Set<String>, groups: Set<String>) {
            (Set(paths.flatMap { PathMap.selfAndAncestors($0).map(String.init) }), companions ? Set(paths.map { Self.group($0) }) : [])
        }
        let gone = sources(removed.map(\.path)), kept = sources(rows.map(\.entry.path))
        func adds(_ root: String, _ to: (paths: Set<String>, groups: Set<String>)) -> Bool { to.paths.contains(root) || to.groups.contains(Self.group(root)) }
        inventory.roots.removeAll { adds($0, gone) && !adds($0, kept) }
        // Also drops other spellings of the same item.
        inventory.removeRoots(matching: removed.filter { !adds($0.path, kept) })
    }
    func clear() {
        guard state == .idle else { return }
        rows = []; selection = []; excluded = []; inventory.roots = []; completions = [:]
        overrides = [:]; editOrder = [:]; keepAutomatic = []; disabledTypes = []; scanIssues = []; scanNotes = []
        manualRank = [:]; usedNumbers = [:]
        if listOrder == .manual { listOrder = .created } // A dragged order belongs to the cleared rows.
        plan = []; proposalCount = 0
        generation += 1; validatedGeneration = generation
        notes = []; outcome = ModelText.clearedList
        inlineEditing = false
        message = engineFailure ?? ModelText.clearedList
    }
    private func resetNotes() { notes = []; outcome = nil }

    // MARK: Renaming completed items again

    var completedCount: Int { visibleRows.filter(\.done).count }
    /// Makes the selected completed rows, or all shown ones, ready for another rename.
    func renameAgain() {
        guard state == .idle else { return }
        let done = visibleRows.filter(\.done), chosen = done.filter { selection.contains($0.id) }
        guard !done.isEmpty else { return }
        for row in chosen.isEmpty ? done : chosen {
            completions[row.entry.path] = nil
            usedNumbers[key(row.entry)] = nil
        }
        // Reads current file details, which may have changed since the rename.
        resetNotes(); rebuild()
    }
    /// Find & replace only touches names that contain the text, so new settings also apply to
    /// completed rows. Every other action would add to all of them, so those stay completed.
    private func settle(_ row: inout Row) {
        let name = row.entry.listedName
        guard let completion = completions[row.entry.path] else { row.done = false; row.original = name; return }
        row.done = operation.action != .replace || operation == completion.operation
        row.original = row.done ? completion.original : name
        if row.done { row.proposed = name; row.manual = false; row.error = nil; row.problem = nil; row.problemName = nil }
    }

    // MARK: Numbering order

    var canReorder: Bool { state == .idle && !inlineEditing && operation.action == .number }
    /// Ranks every row, so hidden rows keep their places and undo restores completed ones.
    private func rankManually(_ rows: [Row]) {
        manualRank = Dictionary(rows.enumerated().map { (key($1.entry), $0) }, uniquingKeysWith: { first, _ in first })
    }
    /// Moves pending rows in front of the visible row at `index` and switches to manual order.
    @discardableResult func moveRows(_ ids: Set<UUID>, before index: Int) -> Bool {
        let visible = visibleRows
        let moving = visible.filter { ids.contains($0.id) && !$0.done }
        guard canReorder, !moving.isEmpty else { return false }
        let moved = Set(moving.map(\.id)), split = min(max(index, 0), visible.count)
        var result = rows.filter { !moved.contains($0.id) }
        // Land just before the next row shown, or just after the last one.
        let next = visible[split...].first { !moved.contains($0.id) }?.id, last = visible.last { !moved.contains($0.id) }?.id
        let place = result.firstIndex { $0.id == next } ?? result.firstIndex { $0.id == last }.map { $0 + 1 } ?? 0
        result.insert(contentsOf: moving, at: place)
        rankManually(result)
        if listOrder == .manual { resetNotes(); preview() } else { movingRows = true; listOrder = .manual; movingRows = false }
        return true
    }
    /// Sorts pending rows among themselves; completed rows keep their places.
    private func ordered(_ rows: [Row]) -> [Row] {
        let slots = rows.indices.filter { !rows[$0].done }
        var pending = slots.map { rows[$0] }
        if operation.action != .number { pending.sort { $0.added < $1.added } }
        else if listOrder == .manual {
            // Rows added after the last drag go last, in the order they were added.
            let ranked = pending.map { (rank: manualRank[key($0.entry)] ?? Int.max, row: $0) }
            pending = ranked.sorted { ($0.rank, $0.row.added) < ($1.rank, $1.row.added) }.map(\.row)
        } else { pending.sort { listOrder.precedes($0.entry, $1.entry) } }
        var result = rows
        for (slot, row) in zip(slots, pending) { result[slot] = row }
        return result
    }

    // MARK: Type filter

    func setType(_ type: String, enabled: Bool) {
        var types = disabledTypes
        if enabled { types.remove(type) } else { types.insert(type) }
        guard types != disabledTypes else { return }
        disabledTypes = types
        resetNotes(); refreshVisible(); preview()
    }
    func showAllTypes() {
        guard !disabledTypes.isEmpty else { return }
        disabledTypes = []
        resetNotes(); refreshVisible(); preview()
    }
    private static func type(of entry: Entry) -> String { (entry.listedName as NSString).pathExtension.lowercased() }
    private static func group(_ path: String, name: String? = nil) -> String {
        let path = path as NSString
        return path.deletingLastPathComponent + "/" + companionGroupKey(for: name ?? path.lastPathComponent)
    }
    /// Uses the name before renaming, so a finished clip stays grouped with its unfinished companions.
    private static func group(of row: Row) -> String { group(row.entry.path, name: row.original) }
    private func filtered(_ rows: [Row]) -> [Row] {
        guard !disabledTypes.isEmpty else { return rows }
        let shown = { (row: Row) in !row.entry.identity.folder && !self.disabledTypes.contains(Self.type(of: row.entry)) }
        let groups = companions ? Set(rows.filter(shown).map { Self.group(of: $0) }) : []
        return rows.filter { $0.entry.identity.folder || shown($0) || (!groups.isEmpty && groups.contains(Self.group(of: $0))) }
    }
    private func refreshVisible() {
        visibleRows = filtered(rows)
        var counts: [String: Int] = [:]
        for row in rows where !row.entry.identity.folder { counts[Self.type(of: row.entry), default: 0] += 1 }
        let types = counts.sorted { $0.key < $1.key }.map { TypeCount(type: $0.key, count: $0.value) }
        if types != typeCounts { typeCounts = types }
        rowsVersion &+= 1
        let ids = Set(visibleRows.map(\.id))
        if !selection.isSubset(of: ids) { selection.formIntersection(ids) }
    }

    // MARK: Manual names

    private func key(_ e: Entry) -> EntryKey { EntryKey(e) }
    /// Sets a hand-typed new name. Empty or automatic names revert to automatic.
    /// With companion files on, the group's other rows follow the newest edit. Their
    /// names are derived during preview, so later changes or reverts carry over.
    func setOverride(_ id: UUID, to name: String) {
        guard namesEditable, let row = rows.first(where: { $0.id == id }), !row.done else { return }
        let k = key(row.entry)
        resetNotes()
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.utf8.elementsEqual(row.automatic.utf8) {
            // Only a row following a companion edit detaches; others have nothing to follow yet.
            if overrides[k] != nil { overrides[k] = nil; editOrder[k] = nil } else if row.manual { keepAutomatic.insert(k) }
        } else {
            editCounter += 1
            overrides[k] = name; editOrder[k] = editCounter; keepAutomatic.remove(k)
            let applied = companionNames(rows, eligible: Set(visibleRows.map(\.id))).values.filter { $0.source == k }.count
            if applied > 0 { notes = [ModelText.companions(applied)] }
        }
        preview()
        if !notes.isEmpty { message = notes.joined(separator: " ") }
    }
    func useAutomaticName(_ ids: Set<UUID>) {
        guard namesEditable else { return }
        var changed = false
        for row in rows where ids.contains(row.id) && row.manual {
            let k = key(row.entry)
            if overrides[k] != nil { overrides[k] = nil; editOrder[k] = nil } else { keepAutomatic.insert(k) }
            changed = true
        }
        guard changed else { return }
        resetNotes(); preview()
    }
    /// Names companions derive from the newest hand edit in their group. Rows with their
    /// own edit, rows set back to automatic, folders, and mismatched names are left alone.
    private func companionNames(_ rows: [Row], eligible: Set<UUID>) -> [EntryKey: (name: String, source: EntryKey)] {
        guard companions else { return [:] }
        var sources: [String: (order: Int, key: EntryKey, automatic: String, name: String)] = [:]
        for row in rows where eligible.contains(row.id) && !row.done && !row.entry.identity.folder {
            let k = key(row.entry)
            guard let name = overrides[k], let order = editOrder[k] else { continue }
            let group = Self.group(of: row)
            if (sources[group]?.order ?? Int.min) < order { sources[group] = (order, k, row.automatic, name) }
        }
        guard !sources.isEmpty else { return [:] }
        var result: [EntryKey: (name: String, source: EntryKey)] = [:]
        for row in rows where eligible.contains(row.id) && !row.done && !row.entry.identity.folder {
            let k = key(row.entry)
            guard overrides[k] == nil, !keepAutomatic.contains(k), let source = sources[Self.group(of: row)], source.key != k,
                  let name = CompanionEdit.propagate(automatic: source.automatic, edited: source.name, companion: row.automatic) else { continue }
            result[k] = (name, source.key)
        }
        return result
    }

    // MARK: Recent text and presets

    func useRecent(_ text: String) { operation.text = text }
    private func recordRecent(_ text: String) {
        guard !text.isEmpty else { return }
        var list = recentTexts
        list.removeAll { $0 == text }
        list.insert(text, at: 0)
        recentTexts = Array(list.prefix(SettingsStore.recentLimit))
        store.recentTexts = recentTexts
    }
    func savePreset(named name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let preset = Preset(name: name, operation: operation)
        if let i = presets.firstIndex(where: { $0.name == name }) { presets[i] = preset } else { presets.append(preset) }
        store.presets = presets
    }
    func applyPreset(_ preset: Preset) { operation = preset.operation }
    func deletePreset(named name: String) {
        presets.removeAll { $0.name == name }
        store.presets = presets
    }
    func insertToken(_ token: String) { operation.text += token }

    // MARK: History

    private func refreshHistory() {
        history = engine?.history ?? []
        undoAvailable = engine?.canUndo ?? false
    }
    var undoHelp: String {
        guard let target = history.first(where: \.applied) else { return ModelText.nothingToUndo }
        return ModelText.undoHelp(count: target.count, date: target.date)
    }
    func undoThroughPrompt(_ id: UUID) -> String {
        let applied = history.filter(\.applied)
        guard let position = applied.firstIndex(where: { $0.id == id }) else { return ModelText.nothingToUndo }
        return ModelText.undoThroughPrompt(batches: position + 1, items: applied[...position].reduce(0) { $0 + $1.count })
    }

    // MARK: Scanning

    /// Completed entries among the scanned and already listed ones. Runs on the worker queue,
    /// and reads only listed rows, so files completed elsewhere (a sleeping disk) cost nothing.
    /// Content edits must not make a previously completed directory entry pending.
    /// Move and undo validation still use the complete recorded identity.
    /// Editors often save by replacing the file. A listed one replaced in its folder stays
    /// completed; `replaced` holds its new details, so it is never renamed a second time.
    nonisolated private static func completedKeys(_ completed: [String: Identity], scanned: [Entry], listed: [Entry]) -> (keys: Set<EntryKey>, replaced: [EntryKey: Entry]) {
        guard !completed.isEmpty else { return ([], [:]) }
        var keys = Set<EntryKey>(), replaced: [EntryKey: Entry] = [:]
        for entry in scanned where completed[entry.path]?.sameLocation(entry.identity) == true { keys.insert(EntryKey(entry)) }
        for row in listed where !keys.contains(EntryKey(row)) {
            guard let recorded = completed[row.path] else { continue }
            inspectionForTesting?(row.path)
            guard let entry = try? Entry(row.path) else { continue }
            if recorded.sameLocation(entry.identity) { keys.insert(EntryKey(entry)) }
            else if !entry.identity.folder, entry.identity.kind == row.identity.kind, entry.parent.sameLocation(row.parent) {
                keys.insert(EntryKey(entry)); replaced[EntryKey(row)] = entry
            }
        }
        return (keys, replaced)
    }
    /// Moves a completed path, and anything inside a completed folder, from one path to another.
    private func moveCompleted(from source: String, to destination: String, identity: Identity?) {
        if identity?.folder ?? completions[source]?.identity.folder ?? false {
            for (path, completion) in completions where path.hasPrefix(source + "/") {
                completions[path] = nil
                completions[destination + path.dropFirst(source.count)] = completion
            }
        }
        completions[source] = nil
        completions[destination] = identity.map { Completion(identity: $0, original: (source as NSString).lastPathComponent, operation: operation) }
    }
    private func drainPending() {
        if rebuildPending || !pendingURLs.isEmpty { rebuild() }
    }
    func rebuild() {
        guard state == .idle else { rebuildPending = true; return }
        rebuildPending = false
        // Only an explicit drop restores exclusions (including descendants of a dropped folder,
        // and companions of a dropped clip when none of its group is listed).
        if !pendingURLs.isEmpty && !excluded.isEmpty {
            let dropped = Set(pendingURLs.map { $0.standardizedFileURL.path })
            let groups = companions ? Set(dropped.map { Self.group($0) }).subtracting(rows.map { Self.group(of: $0) }) : []
            excluded = excluded.filter { path in
                !groups.contains(Self.group(path)) && !PathMap.selfAndAncestors(path).contains { dropped.contains(String($0)) }
            }
        }
        inventory.append(pendingURLs.map(\.path))
        pendingURLs = []
        inventory.files = files; inventory.folders = folders; inventory.recursive = recursive
        inventory.includeCompanions = companions
        state = .scanning
        generation += 1
        let inventory = inventory, completed = completions.mapValues(\.identity), listed = rows.map(\.entry).filter { completions[$0.path] != nil }
        worker.async {
            let report = inventory.scanReport()
            let frozen = Self.completedKeys(completed, scanned: report.entries, listed: listed)
            DispatchQueue.main.async { self.finishScan(report, frozen: frozen.keys, replaced: frozen.replaced) }
        }
    }
    private func finishScan(_ report: ScanReport, frozen: Set<EntryKey>, replaced: [EntryKey: Entry]) {
        state = .idle
        if rebuildPending || !pendingURLs.isEmpty { rebuild(); return }
        // Missing roots must not fail every later scan.
        let missing = Set(report.missingRoots + report.blockedRoots.map(\.path))
        inventory.roots.removeAll { missing.contains($0) }
        var seen = Set<EntryKey>(), rows = rows
        let fresh = Dictionary(report.entries.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
        for i in rows.indices where completions[rows[i].entry.path] != nil {
            let old = key(rows[i].entry)
            guard let entry = replaced[old] ?? fresh[old] else { continue }
            rows[i].entry = entry
            guard replaced[old] != nil else { continue }
            usedNumbers[key(entry)] = usedNumbers.removeValue(forKey: old)
            manualRank[key(entry)] = manualRank.removeValue(forKey: old)
        }
        let completed = rows.filter { completions[$0.entry.path] != nil && frozen.contains(key($0.entry)) && seen.insert(key($0.entry)).inserted }
        // Rows can share a key (for example after a remap); keep the first id instead of trapping.
        var previous = Dictionary(rows.map { (key($0.entry), $0.id) }, uniquingKeysWith: { first, _ in first })
        // Saving often replaces a file. The new one at the same path in the same folder is
        // still that row, so it keeps its id and its typed name.
        let pending = Dictionary(rows.filter { !$0.done }.map { ($0.entry.path, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in report.entries where previous[key(entry)] == nil {
            guard let row = pending[entry.path], row.entry.parent.sameLocation(entry.parent) else { continue }
            let old = key(row.entry), new = key(entry)
            previous[new] = row.id
            overrides[new] = overrides.removeValue(forKey: old)
            editOrder[new] = editOrder.removeValue(forKey: old)
            manualRank[new] = manualRank.removeValue(forKey: old)
            if keepAutomatic.remove(old) != nil { keepAutomatic.insert(new) }
        }
        var scanned = completed + report.entries.filter { !seen.contains(key($0)) && !excluded.contains($0.path) }.map {
            Row(id: previous[key($0)] ?? UUID(), entry: $0, original: $0.listedName, proposed: $0.listedName, automatic: $0.listedName, done: frozen.contains(key($0)))
        }
        // Another file at the path of a renamed one was never renamed itself.
        for row in scanned where completions[row.entry.path] != nil && !frozen.contains(key(row.entry)) { completions[row.entry.path] = nil }
        for i in scanned.indices { scanned[i].added = i; settle(&scanned[i]) }
        self.rows = scanned
        selection.formIntersection(Set(scanned.map(\.id)))
        scanIssues = report.missingRoots.map { String(localized: "No longer exists: \($0)") } + report.blockedRoots.map(\.message) + report.issues
        scanNotes = []
        if !report.missingRoots.isEmpty { scanNotes.append(ModelText.missingRoots(report.missingRoots.count)) }
        if let first = report.blockedRoots.first(where: { $0.code == EPERM }) ?? report.blockedRoots.first {
            scanNotes.append(ModelText.blocked(report.blockedRoots.count, code: first.code))
        }
        if !report.issues.isEmpty { scanNotes.append(ModelText.unreadable(report.issues.count)) }
        preview()
    }

    // MARK: Preview and validation

    /// Names are previewed synchronously; filesystem validation runs on the worker,
    /// debounced, and only the newest generation is accepted.
    func preview() {
        guard state == .idle else { previewPending = true; return }
        previewPending = false
        generation += 1
        guard engine != nil else {
            plan = []; proposalCount = 0; validatedGeneration = generation
            message = engineFailure ?? "Rename unavailable: undo engine is not initialized."
            return
        }
        let visible = Set(visibleRows.map(\.id))
        var settled = rows
        for i in settled.indices { settle(&settled[i]) }
        var updated = ordered(settled), proposals: [Proposal] = [], index = 0
        let used = operation.action == .number ? Set(usedNumbers.values) : []
        var automatics: [Int: NamePreview] = [:]
        for i in updated.indices where !updated[i].done && visible.contains(updated[i].id) {
            repeat { index += 1 } while used.contains(index)
            updated[i].number = index
            let entry = updated[i].entry
            let context = TokenContext(index: index, modified: entry.modified)
            do { automatics[i] = try operation.preview(updated[i].original, folder: entry.identity.folder, context: context); updated[i].error = nil }
            catch { updated[i].error = error.localizedDescription }
            updated[i].automatic = automatics[i]?.name ?? updated[i].original
        }
        let derived = companionNames(updated, eligible: visible)
        for i in updated.indices where !updated[i].done && visible.contains(updated[i].id) {
            let k = key(updated[i].entry), automatic = automatics[i]
            if let name = overrides[k] ?? derived[k]?.name {
                updated[i].manual = true; updated[i].error = nil
                updated[i].proposed = name
                updated[i].preview = Self.editedPreview(original: updated[i].original, edited: name, base: automatic)
            } else {
                updated[i].manual = false
                updated[i].proposed = updated[i].automatic
                updated[i].preview = automatic
            }
            if updated[i].problemName != updated[i].proposed { updated[i].problem = nil; updated[i].problemName = nil }
            if updated[i].error == nil && updated[i].changes { proposals.append(Proposal(entry: updated[i].entry, name: updated[i].proposed)) }
        }
        rows = updated
        plan = []
        proposalCount = proposals.count
        let current = generation, proposed = Set(proposals.map(\.entry.path))
        guard !proposals.isEmpty else { finishValidation(PlanResult(items: [], problems: [:]), proposed: proposed, generation: current); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, current == self.generation, self.state == .idle else { return }
            let hook = self.beforeValidationForTesting
            self.worker.async {
                hook?()
                let result = Planner.plan(proposals: proposals)
                DispatchQueue.main.async {
                    guard current == self.generation, self.state == .idle else { return }
                    self.finishValidation(result, proposed: proposed, generation: current)
                }
            }
        }
    }
    /// `NamePreview` has no public initializer; derive one from a no-op preview.
    private static func editedPreview(original: String, edited: String, base: NamePreview?) -> NamePreview? {
        guard var preview = base ?? (try? RenameOperation().preview(original)) else { return nil }
        let ranges = CompanionEdit.highlight(original: original, edited: edited)
        preview.name = edited; preview.skipped = false
        preview.sourceMatches = [ranges.source]; preview.replacements = [ranges.replacement]
        preview.deletion = ranges.replacement.length == 0 && ranges.source.length > 0
        return preview
    }
    /// Every proposed row takes this result's problem, so a resolved problem clears.
    private func finishValidation(_ result: PlanResult, proposed: Set<String>, generation current: Int) {
        plan = result.items
        var updated = rows, changed = false
        for i in updated.indices where !updated[i].done && proposed.contains(updated[i].entry.path) {
            let problem = result.problems[updated[i].entry.path]
            guard updated[i].problem != problem || (problem != nil && updated[i].problemName != updated[i].proposed) else { continue }
            updated[i].problem = problem; updated[i].problemName = problem == nil ? nil : updated[i].proposed
            changed = true
        }
        if changed { rows = updated }
        validatedGeneration = current
        composeMessage()
    }
    private func composeMessage() {
        guard engine != nil else { message = engineFailure ?? message; return }
        var parts = outcome.map { [$0] } ?? []
        parts += notes + scanNotes
        let problems = visibleRows.filter { !$0.done && $0.issue != nil }.count
        if outcome == nil && !rows.isEmpty && (plan.count > 0 || problems > 0 || parts.isEmpty) {
            if plan.isEmpty && problems == 0 && completedCount == visibleRows.count && completedCount > 0 { parts.append(ModelText.alreadyRenamed(completedCount)) }
            else if plan.isEmpty && problems == 0 && operation.action == .replace && !visibleRows.contains(where: { $0.preview?.sourceMatches.isEmpty == false && !$0.done }) { parts.append(ModelText.notFound(operation.search)) }
            else { parts.append(ModelText.ready(changes: plan.count, problems: problems)) }
        }
        message = parts.isEmpty ? ModelText.dropToBegin : parts.joined(separator: " ")
    }

    // MARK: Renaming and undo

    /// Moves everything stored by path after a rename or undo, without reading the disk:
    /// the engine has verified each step. The caller publishes the returned rows.
    private func remapPaths(_ steps: [Step], reverse: Bool) -> (rows: [Row], renamed: Set<UUID>) {
        let moves = PathMap(steps, reverse: reverse)
        /// Settings follow a renamed folder. A row's own rename uses them up.
        func rekey<V>(_ values: [EntryKey: V], droppingRenamed: Bool) -> [EntryKey: V] {
            var result: [EntryKey: V] = [:]
            for (key, value) in values {
                let (path, renamed) = moves.map(key.path)
                guard !(renamed && droppingRenamed) else { continue }
                var key = key; key.path = path
                result[key] = value
            }
            return result
        }
        overrides = rekey(overrides, droppingRenamed: !reverse)
        editOrder = rekey(editOrder, droppingRenamed: !reverse)
        keepAutomatic = Set(rekey(Dictionary(uniqueKeysWithValues: keepAutomatic.map { ($0, true) }), droppingRenamed: !reverse).keys)
        manualRank = rekey(manualRank, droppingRenamed: false)
        usedNumbers = rekey(usedNumbers, droppingRenamed: reverse)
        var updated = rows, changed = Set<UUID>()
        for i in updated.indices {
            let (path, renamed) = moves.map(updated[i].entry.path)
            if renamed { changed.insert(updated[i].id) }
            updated[i].entry.path = path
        }
        // Keep root selections and exclusions in sync when folders themselves move.
        excluded = Set(excluded.map { moves.map($0).path })
        inventory.roots = inventory.roots.map { moves.map($0).path }
        return (updated, changed)
    }
    /// A renamed clip no longer matches its companions by name. Any pending row that no
    /// root would find again becomes a root itself, so the next scan keeps it.
    private func keepCompanionsListed(_ pending: [Row]) {
        guard companions else { return }
        let roots = Set(inventory.roots), groups = Set(inventory.roots.map { Self.group($0) })
        inventory.append(pending.map(\.entry.path).filter { path in
            !groups.contains(Self.group(path)) && !PathMap.selfAndAncestors(path).contains { roots.contains(String($0)) }
        })
    }
    /// Companions left behind by a cancelled, blocked, or failed rename keep the name they
    /// followed, because the edit they followed is used up when its own row is renamed.
    private func keepFollowedNames(_ steps: [Step]) {
        let moves = PathMap(steps, reverse: false)
        for (follower, followed) in companionNames(rows, eligible: Set(visibleRows.map(\.id)))
        where moves.map(followed.source.path).renamed && !moves.map(follower.path).renamed {
            overrides[follower] = followed.name; editOrder[follower] = editOrder[followed.source]
        }
    }
    func apply() {
        guard canRename, let engine else { return }
        state = .applying
        generation += 1
        cancellation.set(false)
        let token = cancellation, plan = plan, before = Set(engine.steps.map(\.id)), hook = beforeMoveForTesting
        let throttle = ProgressThrottle()
        message = ModelText.progress(undoing: false, done: 0, total: plan.count)
        worker.async {
            let result = Result {
                try engine.apply(plan, cancelled: { token.requested }, beforeMove: hook, progress: { done, total in
                    guard throttle.shouldPost(done: done, total: total) else { return }
                    DispatchQueue.main.async { if self.state == .applying && self.quitHandler == nil { self.message = ModelText.progress(undoing: false, done: done, total: total) } }
                })
            }
            // Compaction can prune old batches, so identify this batch by step id.
            let steps = engine.steps.filter { !before.contains($0.id) && $0.applied }
            let destinations = Set(steps.map(\.destination))
            let completed = plan.filter { destinations.contains($0.destination) }
            let completedFolders = completed.filter { $0.entry.identity.folder }.count
            DispatchQueue.main.async {
                self.finishApply(result, steps: steps, files: completed.count - completedFolders, folders: completedFolders, total: plan.count)
            }
        }
    }
    private func finishApply(_ result: Result<ApplyOutcome, Error>, steps: [Step], files: Int, folders: Int, total: Int) {
        keepFollowedNames(steps)
        let remapped = remapPaths(steps, reverse: false), changed = remapped.renamed
        var updated = remapped.rows
        for i in updated.indices where changed.contains(updated[i].id) {
            if let number = updated[i].number { usedNumbers[key(updated[i].entry)] = number }
            updated[i].done = true; updated[i].proposed = updated[i].entry.listedName; updated[i].manual = false
            updated[i].problem = nil; updated[i].problemName = nil
        }
        rows = updated
        keepCompanionsListed(updated.filter { !$0.done })
        for step in steps { moveCompleted(from: step.source, to: step.destination, identity: step.identity) }
        for row in updated where changed.contains(row.id) { completions[row.entry.path]?.original = row.original }
        state = .idle
        refreshHistory()
        let renamed = files + folders
        let canUndo = undoAvailable && renamed > 0
        notes = queuedNotes; queuedNotes = []
        switch result {
        case .success(let outcome) where outcome.cancelled:
            self.outcome = ModelText.cancelled(renamed: outcome.renamed, total: outcome.total, undo: canUndo)
        case .success:
            outcome = ModelText.renamed(files: files, folders: folders)
        case .failure(let error):
            outcome = ModelText.stopped(error.localizedDescription, renamed: renamed > 0 ? ModelText.renamed(files: files, folders: folders) : nil, undo: canUndo)
        }
        if renamed > 0 { recordRecent(operation.text) }
        // A stopped batch usually means a file changed after the preview; only a rescan
        // reads its new details, so a retry can work.
        if case .failure = result { rebuild() } else { preview(); drainPending() }
        finishQuitIfRequested()
    }
    func undo() { startUndo(through: nil) }
    func undoThrough(_ batch: UUID) { startUndo(through: batch) }
    private func startUndo(through batch: UUID?) {
        guard state == .idle, let engine, engine.canUndo else { return }
        state = .undoing; inlineEditing = false
        generation += 1
        let throttle = ProgressThrottle(), restored = Counter()
        worker.async {
            let before = engine.steps.filter(\.applied)
            let progress: (Int, Int) -> Void = { done, total in
                restored.value = done
                guard throttle.shouldPost(done: done, total: total) else { return }
                DispatchQueue.main.async { if self.state == .undoing && self.quitHandler == nil { self.message = ModelText.progress(undoing: true, done: done, total: total) } }
            }
            let result = Result { try batch.map { try engine.undo(through: $0, progress: progress) } ?? engine.undo(progress: progress) }
            // Fully undone batches are pruned from the journal; a missing step was undone.
            let after = Dictionary(engine.steps.map { ($0.id, $0.undone) }, uniquingKeysWith: { first, _ in first })
            let undone = before.filter { after[$0.id] ?? true }
            DispatchQueue.main.async { self.finishUndo(result, undone: undone, restored: restored.value) }
        }
    }
    private func finishUndo(_ result: Result<ApplyOutcome, Error>, undone: [Step], restored: Int) {
        // Undo runs newest step first; replay that order to map rows back.
        let remapped = remapPaths(undone.reversed(), reverse: true)
        rows = remapped.rows
        keepCompanionsListed(rows.filter { !$0.done || remapped.renamed.contains($0.id) })
        for step in undone.reversed() { moveCompleted(from: step.destination, to: step.source, identity: nil) }
        state = .idle
        refreshHistory()
        notes = queuedNotes; queuedNotes = []
        switch result {
        case .success(let outcome):
            // Already reported here; the rescan must not report these roots again.
            let missing = Set(outcome.skipped.filter(\.missing).map(\.path))
            inventory.roots.removeAll { missing.contains($0) }
            self.outcome = ModelText.restored(outcome.renamed, missing: missing.count,
                                              failures: outcome.skipped.filter { !$0.missing }.map(\.reason))
        case .failure(let error):
            // An ancestor may already have been restored before a child was rejected.
            outcome = ModelText.undoStopped(error.localizedDescription) + (restored > 0 ? " " + ModelText.restored(restored) : "")
        }
        // Rescan from the remapped roots; rows added after the batch stay.
        rebuild()
        finishQuitIfRequested()
    }
}
