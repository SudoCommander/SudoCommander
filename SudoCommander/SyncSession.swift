import Foundation

/// Holds the state of a synchronization dialog through its phases: scan, plan and execution.
///
/// Lives as a `.sheet(item:)` request on the ``AppViewModel``.
///
/// Two direction checkboxes (→ and ←) set the scope. One active direction is a
/// one-way sync; both active is a two-way sync with a conflict section (see
/// ``SyncScope``). At least one direction always stays active.
@MainActor
final class SyncSession: ObservableObject, Identifiable {
    /// The dialog's current stage, from scanning through the finished or failed result.
    enum Phase: Equatable {
        case scanning(note: String)
        case plan
        case running(done: Int, total: Int, bytesDone: Int64, current: String)
        case finished(SyncRunResult)
        case failed(String)
    }

    let id = UUID()
    @Published private(set) var phase: Phase = .scanning(note: String(localized: "Comparing …"))
    @Published var entries: [SyncEntry] = []
    @Published private(set) var identicalCount = 0
    @Published private(set) var readWarnings: [String] = []
    /// Folder of the left/right panel — fixed for the lifetime of the dialog.
    let leftURL: URL
    let rightURL: URL
    /// The two direction checkboxes (→ / ←), never both off.
    @Published private(set) var syncToRight: Bool
    @Published private(set) var syncToLeft: Bool
    /// Deep mode: SHA-256 decides same-size file pairs.
    ///
    /// Change it through `setDeepMode(_:)`, which re-scans; a direct write does not.
    @Published var deepMode = false
    /// Whether shared subfolders are compared recursively (default `true`).
    ///
    /// Off compares the top level only and leaves shared folders untouched.
    /// Change it through `setIncludeSubdirectories(_:)`, which re-scans; a direct
    /// write does not.
    @Published var includeSubdirectories = true
    @Published private(set) var skippedDirectoryCount = 0
    /// Whether the `deleteExtra` entries are shown.
    ///
    /// Change it through `setIncludeDeletions(_:)`, which also deselects hidden
    /// entries; a direct write does not. Always `false` in two-way mode, which
    /// plans no deletions.
    @Published var includeDeletions = false

    /// Called when a run ends, also after a cancel, so the owner can reload the panels.
    var onFinished: (() -> Void)?

    /// `true` after Cancel was pressed during `.running` while `DirectorySynchronizer.execute`
    /// finishes unwinding its current entry.
    @Published private(set) var isCancelling = false

    private var task: Task<Void, Never>?
    private var scanGeneration = 0

    /// Creates a session for two panel folders with one initially active direction.
    ///
    /// The scan does not start automatically; call `startScan()`.
    /// - Parameters:
    ///   - leftURL: Folder of the left panel.
    ///   - rightURL: Folder of the right panel.
    ///   - direction: The direction whose checkbox starts enabled; the other one starts disabled.
    init(leftURL: URL, rightURL: URL, direction: SyncDirection) {
        self.leftURL = leftURL
        self.rightURL = rightURL
        self.syncToRight = direction == .leftToRight
        self.syncToLeft = direction == .rightToLeft
    }

    /// Cancels a running scan or sync when the session is released without a close
    /// (window closed, app quit), so it does not keep running invisibly.
    deinit {
        task?.cancel()
    }

    // MARK: Derivations

    var isBidirectional: Bool { syncToRight && syncToLeft }

    var scope: SyncScope {
        if isBidirectional { return .both }
        return .oneWay(syncToRight ? .leftToRight : .rightToLeft)
    }

    /// The entries the sheet lists; `deleteExtra` entries only while `includeDeletions` is on.
    var visibleEntries: [SyncEntry] {
        includeDeletions ? entries : entries.filter { $0.action != .deleteExtra }
    }

    /// Whether the plan may say that both folders are in sync: nothing is listed, and the scan left nothing out.
    ///
    /// The scan excludes what it could not read or compare, and pairs that
    /// differ only in case on a case-sensitive volume (`readWarnings`). An
    /// empty plan says nothing about those areas.
    var isInSync: Bool { visibleEntries.isEmpty && readWarnings.isEmpty }

    /// The non-conflict entries that copy left to right (a section of the two-way list).
    var toRightEntries: [SyncEntry] {
        visibleEntries.filter { $0.action != .conflict && $0.direction == .leftToRight }
    }

    /// The non-conflict entries that copy right to left (a section of the two-way list).
    var toLeftEntries: [SyncEntry] {
        visibleEntries.filter { $0.action != .conflict && $0.direction == .rightToLeft }
    }

    var conflictEntries: [SyncEntry] {
        visibleEntries.filter { $0.action == .conflict }
    }

    var selectedEntries: [SyncEntry] {
        visibleEntries.filter(\.isSelected)
    }

    var selectedByteCount: Int64 {
        selectedEntries.reduce(0) { $0 + $1.byteCount }
    }

    // MARK: Scan

    /// Starts a fresh comparison of both folders, cancelling any running scan or sync.
    ///
    /// Clears the previous plan immediately and sets `phase` to `.scanning`. On success
    /// the phase becomes `.plan`; on an error other than cancellation it becomes `.failed`.
    func startScan() {
        task?.cancel()
        scanGeneration &+= 1
        let myGen = scanGeneration
        // Clear the old plan immediately — no stale state if the new
        // scan is slow or fails.
        entries = []
        identicalCount = 0
        readWarnings = []
        skippedDirectoryCount = 0
        isCancelling = false
        phase = .scanning(note: String(localized: "Comparing …"))
        let leftRoot = leftURL
        let rightRoot = rightURL
        let planScope = scope
        let mode: SyncCompareMode = deepMode ? .deep : .quick
        let recurse = includeSubdirectories
        task = Task { [weak self] in
            do {
                let plan = try await DirectorySynchronizer.makePlan(
                    left: leftRoot,
                    right: rightRoot,
                    scope: planScope,
                    mode: mode,
                    includeSubdirectories: recurse,
                    progressNote: { [weak self] note in
                        guard let self, self.scanGeneration == myGen else { return }
                        if case .scanning = self.phase {
                            self.phase = .scanning(note: note)
                        }
                    }
                )
                guard let self, self.scanGeneration == myGen, !Task.isCancelled else { return }
                self.entries = plan.entries
                self.identicalCount = plan.identicalCount
                self.readWarnings = plan.readWarnings
                self.skippedDirectoryCount = plan.skippedDirectoryCount
                self.phase = .plan
            } catch is CancellationError {
                // Sheet was closed or a new scan started.
            } catch {
                guard let self, self.scanGeneration == myGen, !Task.isCancelled else { return }
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: Toggles
    // The methods that re-scan, and setConflictChoice, act only in the `.plan`
    // phase. A re-scan during `.running` would cancel the sync, and its
    // "Cancelled" failure would then overwrite the new scan state.

    /// Enables or disables the left-to-right direction (→) and re-scans.
    ///
    /// Only effective in the `.plan` phase. The last active direction cannot be
    /// disabled (at least one stays on).
    func setSyncToRight(_ enabled: Bool) {
        guard case .plan = phase else { return }
        guard syncToRight != enabled else { return }
        guard enabled || syncToLeft else { return }
        syncToRight = enabled
        directionsChanged()
    }

    /// Enables or disables the right-to-left direction (←) and re-scans.
    ///
    /// Only effective in the `.plan` phase. The last active direction cannot be disabled.
    func setSyncToLeft(_ enabled: Bool) {
        guard case .plan = phase else { return }
        guard syncToLeft != enabled else { return }
        guard enabled || syncToRight else { return }
        syncToLeft = enabled
        directionsChanged()
    }

    private func directionsChanged() {
        if isBidirectional && includeDeletions {
            // Two ways, each one-sided entry would be both a copy and a delete
            // candidate, so switching to both directions turns deletions off.
            includeDeletions = false
        }
        startScan()
    }

    /// Turns deep mode (SHA-256 comparison) on or off and re-scans; only effective in the `.plan` phase.
    func setDeepMode(_ enabled: Bool) {
        guard case .plan = phase else { return }
        guard deepMode != enabled else { return }
        deepMode = enabled
        startScan()
    }

    /// Turns recursion into subdirectories on or off and re-scans; only effective in the `.plan` phase.
    func setIncludeSubdirectories(_ enabled: Bool) {
        guard case .plan = phase else { return }
        guard includeSubdirectories != enabled else { return }
        includeSubdirectories = enabled
        startScan()
    }

    /// Shows or hides the `deleteExtra` entries.
    ///
    /// Showing them selects nothing: a deletion needs the user's tick or "All".
    /// Hiding them deselects them. Has no effect in two-way mode.
    func setIncludeDeletions(_ enabled: Bool) {
        guard !isBidirectional else { return }
        includeDeletions = enabled
        if !enabled {
            for index in entries.indices where entries[index].action == .deleteExtra {
                entries[index].isSelected = false
            }
        }
    }

    /// Records the user's decision for one conflict entry; only effective in the `.plan` phase.
    ///
    /// - Parameters:
    ///   - id: The ``SyncEntry`` identifier; non-conflict entries are ignored.
    ///   - choice: The direction to sync the entry in (selects it), or `nil` to skip it (deselects it).
    func setConflictChoice(id: String, _ choice: SyncDirection?) {
        guard case .plan = phase else { return }
        guard let index = entries.firstIndex(where: { $0.id == id && $0.action == .conflict }) else { return }
        if let choice {
            entries[index].direction = choice
            entries[index].isSelected = true
            if choice == .leftToRight {
                if let bytes = entries[index].leftByteCount { entries[index].byteCount = bytes }
                if let kind = entries[index].leftKind { entries[index].isDirectory = kind == .directory }
            } else {
                if let bytes = entries[index].rightByteCount { entries[index].byteCount = bytes }
                if let kind = entries[index].rightKind { entries[index].isDirectory = kind == .directory }
            }
        } else {
            entries[index].isSelected = false
        }
    }

    /// Selects or deselects all entries ("All"/"None").
    ///
    /// Conflicts stay out: each needs a chosen direction. Delete entries stay out while
    /// they are hidden. "All" also skips a replacement that removes a destination folder
    /// (folder protection); "None" deselects it like any other entry. A replacement over a
    /// newer destination file starts deselected as well (ADR 0020), but "All" ticks it:
    /// overwriting a newer file is a legitimate bulk choice.
    func setAllSelected(_ selected: Bool) {
        for index in entries.indices {
            if entries[index].action == .conflict { continue }
            if entries[index].action == .deleteExtra && !includeDeletions { continue }
            if selected && entries[index].replacesDestinationFolder { continue }
            entries[index].isSelected = selected
        }
    }

    // MARK: Execution

    /// Executes the selected entries in the background; only effective in the `.plan` phase.
    ///
    /// Does nothing if no entry is selected. Updates `phase` with the progress. The run ends
    /// in `.finished`, or in `.failed` after an error or a cancel, and then calls `onFinished`
    /// so the panels reload. Two exceptions: a session released meanwhile gets neither the
    /// phase nor the call. A cancel that arrives only after `execute` returned leaves `phase`
    /// at `.running` and skips `onFinished`.
    func run() {
        guard case .plan = phase else { return }
        let selected = selectedEntries
        guard !selected.isEmpty else { return }
        let leftRoot = leftURL
        let rightRoot = rightURL
        isCancelling = false
        phase = .running(done: 0, total: selected.count, bytesDone: 0, current: "")
        task = Task { [weak self] in
            do {
                let result = try await DirectorySynchronizer.execute(
                    entries: selected,
                    left: leftRoot,
                    right: rightRoot,
                    progress: { [weak self] done, total, bytes, current in
                        if case .running = self?.phase {
                            self?.phase = .running(done: done, total: total, bytesDone: bytes, current: current)
                        }
                    }
                )
                guard let self else { return }
                self.isCancelling = false
                // Even if Cancel arrived right after `execute` finished, publish
                // the completed result and reload panels so the sheet never stalls.
                self.phase = .finished(result)
                self.onFinished?()
            } catch is CancellationError {
                guard let self else { return }
                self.isCancelling = false
                self.phase = .failed(SyncRunResult.cancelledBeforeFirst)
                self.onFinished?()
            } catch {
                guard let self else { return }
                self.isCancelling = false
                self.phase = .failed(error.localizedDescription)
                self.onFinished?()
            }
        }
    }

    /// Cancels the running scan or sync task.
    func cancel() {
        if case .running = phase {
            isCancelling = true
        }
        task?.cancel()
        task = nil
    }
}
