import Foundation
import AppKit
import Darwin   // POSIX error codes (ENOENT)

/// Performs local file operations: copy, move, duplicate, trash, permanent
/// delete, rename and create folder/file.
///
/// Batch operations process every item, collect per-item failures and throw a
/// single ``FileOperationBatchError`` at the end. Copies are written to a hidden
/// temp sibling and promoted atomically. An overwrite never deletes an existing
/// folder (folder protection); it merges into it.
///
/// The instance keeps per-operation notes (skipped, vanished and unchanged
/// entries; see `skippedEntryNotes`). Run one operation at a time per instance:
/// the app has one instance, and `AppViewModel` refuses a second file operation
/// while one runs.
final class FileOperationService {
    /// Receives progress snapshots of a running operation.
    ///
    /// The callback runs on the main actor, so it can update `@Published` state.
    typealias ProgressCallback = @MainActor @Sendable (OperationProgress) -> Void

    /// Asks the UI layer how to resolve a name conflict.
    ///
    /// Runs on the main actor. The UI layer shows an `NSAlert` and returns the
    /// decision; `nil` cancels the whole operation (e.g. the user clicked Cancel).
    /// Merges also ask it before they replace a newer destination file
    /// (`NewerFileGate`).
    ///
    /// Parameters:
    /// - `source`: the source URL to be copied/moved
    /// - `proposedDestination`: the target that already exists
    typealias ConflictResolver = @MainActor @Sendable (
        _ source: URL,
        _ proposedDestination: URL
    ) async -> FileOperationConflictDecision?

    let fileManager: FileManager
    var volumeComparison: ((URL, URL) -> Bool)?

    /// Renames `source` to `name` inside `parent` with the name's own bytes.
    ///
    /// See `POSIXFileSystem`. With `replacing`, an existing destination is replaced.
    typealias EntryRenamer = (_ source: URL, _ parent: URL, _ name: String, _ replacing: Bool) throws -> Void
    /// Every rename that creates a name the user sees goes through here.
    ///
    /// Injectable, so tests can model a failing or raced promote.
    let renameEntry: EntryRenamer

    /// Creates a service.
    ///
    /// - Parameters:
    ///   - fileManager: The file manager used for all filesystem access.
    ///   - volumeComparison: Test hook that decides whether two URLs lie on the same
    ///     volume; `nil` compares the real volume identifiers.
    ///   - renameEntry: Performs every user-visible rename (see ``EntryRenamer``);
    ///     tests inject a failing or raced promote.
    init(fileManager: FileManager = .default, volumeComparison: ((URL, URL) -> Bool)? = nil,
         renameEntry: @escaping EntryRenamer = POSIXFileSystem.rename) {
        self.fileManager = fileManager
        self.volumeComparison = volumeComparison
        self.renameEntry = renameEntry
    }

    /// Guards the per-operation notes below.
    ///
    /// The notes are the skipped special files, the vanished entries, the counts
    /// of unchanged and same-file items, the unrestored locks, the staging
    /// leftovers, the copies with incomplete metadata and the merge failures
    /// that name a kept entry. Every copy, duplicate and move clears them at its start
    /// (`resetSkippedEntries()`); the caller reads them afterwards. Why special
    /// and vanished entries are skipped: see `performCopy`.
    private let skippedLock = NSLock()
    private var skippedSpecialFilesStorage: [String] = []
    private var vanishedFilesStorage: [String] = []
    private var unchangedFilesStorage = 0
    private var sameFilesStorage = 0
    private var unrestoredLocksStorage: [String] = []
    private var stagingLeftoversStorage: [String] = []
    private var incompleteMetadataStorage: [String] = []
    private var keptEntryLinesStorage: [String] = []
    /// Clears the lists of skipped special files, vanished entries, unrestored
    /// locks, staging leftovers and incomplete metadata, and the counts of
    /// skipped unchanged files and same-file items, at the start of an operation.
    func resetSkippedEntries() {
        skippedLock.lock()
        skippedSpecialFilesStorage.removeAll()
        vanishedFilesStorage.removeAll()
        unchangedFilesStorage = 0
        sameFilesStorage = 0
        unrestoredLocksStorage.removeAll()
        stagingLeftoversStorage.removeAll()
        incompleteMetadataStorage.removeAll()
        keptEntryLinesStorage.removeAll()
        skippedLock.unlock()
    }
    /// Records a merge's failure line if it names an entry kept under a hidden name, and returns the line (thread-safe).
    ///
    /// A merge returns its failures only when it ends. A cancel in between would
    /// drop them, so the lines that must reach the user are also kept here
    /// (``cancellation(of:atItem:of:failures:)``).
    func notingKeptEntry(_ line: String) -> String {
        guard FileOperationBatchError.namesKeptEntry(line) else { return line }
        skippedLock.lock(); keptEntryLinesStorage.append(line); skippedLock.unlock()
        return line
    }
    /// The merge failure lines of the last operation that name a kept entry.
    var keptEntryLines: [String] {
        skippedLock.lock(); defer { skippedLock.unlock() }
        return keptEntryLinesStorage
    }
    /// Records a copy that lacks some of its source's metadata, by its relative display path (thread-safe).
    ///
    /// The data is complete, but permissions, dates, the ACL or extended
    /// attributes (tags, quarantine) may be missing.
    func noteIncompleteMetadata(_ displayPath: String) {
        skippedLock.lock(); incompleteMetadataStorage.append(displayPath); skippedLock.unlock()
    }
    /// Counts an item skipped because its destination is the source itself or a
    /// link to it (thread-safe).
    func noteSameFileSkipped() {
        skippedLock.lock(); sameFilesStorage += 1; skippedLock.unlock()
    }
    /// Status-line note on the items skipped as the same file; `nil` when there were none.
    ///
    /// Example: "1 item skipped: the destination is the source or a link to it".
    /// Information like ``unchangedFilesNote``, not a warning.
    var sameFilesNote: String? {
        skippedLock.lock()
        let count = sameFilesStorage
        skippedLock.unlock()
        guard count > 0 else { return nil }
        return String(localized: "\(count) items skipped: the destination is the source or a link to it")
    }
    /// Records a published copy whose protection (lock, ACL) could not be put back, by its path (thread-safe).
    func noteUnrestoredLock(_ path: String) {
        skippedLock.lock(); unrestoredLocksStorage.append(path); skippedLock.unlock()
    }
    /// Records the line that names a staged copy which could not be removed (thread-safe).
    func noteStagingLeftover(_ line: String) {
        skippedLock.lock(); stagingLeftoversStorage.append(line); skippedLock.unlock()
    }
    /// One line per staged copy the last operation could not remove (``removeStagedCopy(_:)``).
    var stagingLeftovers: [String] {
        skippedLock.lock(); defer { skippedLock.unlock() }
        return stagingLeftoversStorage
    }
    /// Counts a file a merge skipped because the destination is an unchanged copy (thread-safe).
    func noteUnchangedFile() {
        skippedLock.lock(); unchangedFilesStorage += 1; skippedLock.unlock()
    }
    /// The number of unchanged files the last operation skipped (ADR 0019).
    var unchangedFilesSkipped: Int {
        skippedLock.lock(); defer { skippedLock.unlock() }
        return unchangedFilesStorage
    }
    /// Status-line note on the skipped unchanged files, e.g. "42 unchanged files
    /// skipped"; `nil` when there were none.
    ///
    /// Information, not a warning: unlike ``skippedEntryNotes`` it does not go
    /// into ``FileOperationBatchError``.
    var unchangedFilesNote: String? {
        let count = unchangedFilesSkipped
        return count > 0 ? String(localized: "\(count) unchanged files skipped") : nil
    }
    /// Records a skipped special file by its relative display path (thread-safe).
    func noteSkippedSpecialFile(_ displayPath: String) {
        skippedLock.lock(); skippedSpecialFilesStorage.append(displayPath); skippedLock.unlock()
    }
    /// Display paths of the special files skipped by the last operation.
    var skippedSpecialFiles: [String] {
        skippedLock.lock(); defer { skippedLock.unlock() }
        return skippedSpecialFilesStorage
    }
    /// Records an entry that vanished while its folder was copied (thread-safe).
    func noteVanishedFile(_ displayPath: String) {
        skippedLock.lock(); vanishedFilesStorage.append(displayPath); skippedLock.unlock()
    }
    /// Display paths of the entries that vanished during the last copy and were skipped.
    var vanishedFiles: [String] {
        skippedLock.lock(); defer { skippedLock.unlock() }
        return vanishedFilesStorage
    }
    /// One note per kind of entry the last operation skipped, for the status line and the copy's batch error.
    ///
    /// Special files and vanished entries name up to three paths each. So do the
    /// copies whose protection (Finder lock, ACL) could not be restored and the
    /// copies that lack metadata. Every staged copy that could not be removed
    /// adds its own line.
    var skippedEntryNotes: [String] {
        var notes: [String] = []
        let special = skippedSpecialFiles
        if !special.isEmpty {
            notes.append(String(localized:
                "\(special.count) special file(s) skipped (sockets/FIFOs): \(special.prefix(3).joined(separator: ", "))"))
        }
        let vanished = vanishedFiles
        if !vanished.isEmpty {
            notes.append(String(localized:
                "\(vanished.count) file(s) vanished during the copy and were skipped: \(vanished.prefix(3).joined(separator: ", "))"))
        }
        skippedLock.lock()
        let unrestoredLocks = unrestoredLocksStorage
        skippedLock.unlock()
        if !unrestoredLocks.isEmpty {
            let paths = unrestoredLocks.prefix(3).joined(separator: ", ")
            notes.append(String(localized: "The protection of \(unrestoredLocks.count) item(s) could not be restored: \(paths)"))
        }
        skippedLock.lock()
        let incompleteMetadata = incompleteMetadataStorage
        skippedLock.unlock()
        if !incompleteMetadata.isEmpty {
            let paths = incompleteMetadata.prefix(3).joined(separator: ", ")
            notes.append(String(localized:
                "Permissions, dates or attributes of \(incompleteMetadata.count) item(s) could not be copied completely: \(paths)"))
        }
        return notes + stagingLeftovers
    }

    /// Returns whether `error` means "no such file or directory", in any of its
    /// Foundation or POSIX forms (also as an underlying error).
    static func isNoSuchFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOENT) { return true }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isNoSuchFileError(underlying)
        }
        return false
    }

    /// Chunk size of the chunked file copy: 4 MB.
    ///
    /// It balances I/O throughput against progress frequency. At 500 MB/s the
    /// copy reports progress about 125 times per second.
    let copyChunkSize = 4 * 1024 * 1024

    /// Test hook: `false` skips the APFS clone fast path and routes all regular files through chunked I/O.
    ///
    /// Production keeps `true`: a clone is almost instant and shares its
    /// storage with the source (copy-on-write).
    var allowCloneFastPath: Bool = true

    /// Copies permissions, dates, the ACL and extended attributes from one path
    /// to another and returns whether all of it arrived; tests inject a failure.
    var copyMetadata: (_ source: String, _ destination: String) -> Bool = FileOperationService.copyAllMetadata

    /// Reads a folder's stored names; tests inject a folder that holds a name
    /// in two Unicode forms (``StoredNameListing``).
    var storedNameListing: (URL) -> StoredNameListing = POSIXFileSystem.storedNameListing

    // MARK: - copy

    /// Copies panel items into `destinationDirectory`, keeping their names.
    ///
    /// The synthetic ".." entry is ignored. Items whose parent folder is the
    /// destination folder fail with a hint to use ⌘D; folders cannot be copied
    /// into themselves. Name conflicts go through `conflictResolver`
    /// (`nil` renames non-destructively).
    ///
    /// - Parameters:
    ///   - items: The panel items to copy.
    ///   - destinationDirectory: The folder that receives the copies.
    ///   - approval: Optional check against a previously approved source tree.
    ///   - progress: Optional progress callback with byte progress.
    ///   - conflictResolver: Optional UI hook for name conflicts.
    /// - Returns: The number of items copied; skipped items are not counted.
    /// - Throws: `CancellationError` if the task is cancelled or the resolver
    ///   returns `nil`, or a ``FileOperationError`` that names staged copies the
    ///   cancel could not remove; ``FileOperationBatchError`` if at least one item
    ///   failed (the other items are still processed).
    @discardableResult
    func copy(
        items: [FileItem],
        to destinationDirectory: URL,
        approval: TransferSource.Approval? = nil,
        progress: ProgressCallback? = nil,
        conflictResolver: ConflictResolver? = nil
    ) async throws -> Int {
        try requireLocalDestination(destinationDirectory)
        let actionable = items.filter { !$0.isParentEntry }
        return try await runCopyLoop(
            sources: actionable.map { TransferSource($0, approval: approval) },
            selectionDirectory: destinationDirectory,
            destinationFor: { _, name in destinationDirectory.appendingPathComponent(name) },
            preflight: { url in
                guard !self.isSameDirectory(url.deletingLastPathComponent(), destinationDirectory) else {
                    // No name prefix: runCopyLoop prepends the item name to
                    // every failure line.
                    throw FileOperationError(message: String(localized: "Source and destination folders are identical – use ⌘D to duplicate within the same folder"))
                }
                // Never copy a folder into itself or one of its subfolders:
                // performCopy would recurse into the growing destination tree
                // until the disk is full.
                guard !self.isDirectory(destinationDirectory, withinOrEqualTo: url) else {
                    throw FileOperationError(message: String(localized: "A folder cannot be copied into itself"))
                }
            },
            actionLabel: String(localized: "Copy"),
            progress: progress,
            conflictResolver: conflictResolver
        )
    }

    /// Copies URLs into `destinationDirectory`, keeping their names (drag & drop, paste, download import).
    ///
    /// Unlike `copy(items:)`, a source that already lies in the destination folder is
    /// not an error; it resolves as the same file and is skipped.
    ///
    /// - Parameters:
    ///   - urls: The source URLs to copy.
    ///   - destinationDirectory: The folder that receives the copies.
    ///   - progress: Optional progress callback with byte progress.
    ///   - conflictResolver: Optional UI hook for name conflicts; `nil` renames non-destructively.
    /// - Returns: The number of items copied; skipped items are not counted.
    /// - Throws: `CancellationError` if the task is cancelled or the resolver
    ///   returns `nil`, or a ``FileOperationError`` that names staged copies the
    ///   cancel could not remove; ``FileOperationBatchError`` if at least one item
    ///   failed (e.g. a folder copied into itself).
    @discardableResult
    func copy(
        urls: [URL],
        to destinationDirectory: URL,
        progress: ProgressCallback? = nil,
        conflictResolver: ConflictResolver? = nil
    ) async throws -> Int {
        try requireLocalDestination(destinationDirectory)
        return try await runCopyLoop(
            sources: urls.map { TransferSource($0) },
            selectionDirectory: destinationDirectory,
            destinationFor: { _, name in destinationDirectory.appendingPathComponent(name) },
            // Folder into itself: see copy(items:). Drag & drop and paste need
            // this guard too. No same-folder check here: a file that already
            // lies in the destination folder is skipped as the same file, not
            // reported as an error.
            preflight: { url in
                guard !self.isDirectory(destinationDirectory, withinOrEqualTo: url) else {
                    throw FileOperationError(message: String(localized: "A folder cannot be copied into itself"))
                }
            },
            actionLabel: String(localized: "Copy"),
            progress: progress,
            conflictResolver: conflictResolver
        )
    }

    /// Refuses a destination that is not a local file URL.
    ///
    /// The engine works on `url.path`. For a server or archive URL that is the
    /// local path of the same name, so a copy would land in the wrong place.
    ///
    /// - Parameter url: The destination folder or the exact destination path.
    /// - Throws: ``FileOperationError`` if `url` is not a file URL.
    func requireLocalDestination(_ url: URL) throws {
        guard url.isFileURL else {
            throw FileOperationError(message: String(localized: "The destination is not a local path"))
        }
    }

    // MARK: - move (transactional; item progress only, no byte progress)

    /// Moves URLs into `destinationDirectory`, keeping their names.
    ///
    /// Each item is moved transactionally (an existing destination is only
    /// replaced once the new object is ready). An overwrite onto an existing
    /// folder merges into it instead of deleting it.
    ///
    /// - Parameters:
    ///   - urls: The source URLs to move.
    ///   - destinationDirectory: The folder that receives the items.
    ///   - progress: Optional progress callback (item count only, no byte progress).
    ///   - conflictResolver: Optional UI hook for name conflicts; `nil` renames non-destructively.
    /// - Returns: The number of items moved; skipped items are not counted.
    /// - Throws: `CancellationError` if the task is cancelled or the resolver
    ///   returns `nil`, or a ``FileOperationError`` that names the entries an
    ///   earlier item left under a hidden name; ``FileOperationBatchError`` if at
    ///   least one item failed (e.g. moved into itself, folder protection,
    ///   incomplete merge).
    @discardableResult
    func move(
        urls: [URL],
        to destinationDirectory: URL,
        progress: ProgressCallback? = nil,
        conflictResolver: ConflictResolver? = nil
    ) async throws -> Int {
        try requireLocalDestination(destinationDirectory)
        return try await move(sources: urls.map { TransferSource($0) }, to: destinationDirectory,
                              rejectSameFolder: false, progress: progress, conflictResolver: conflictResolver)
    }

    /// Moves panel items into `destinationDirectory`, keeping their names.
    ///
    /// Same as `move(urls:)`, but ignores the synthetic ".." entry and treats an
    /// item whose parent folder is the destination folder as a failure.
    ///
    /// - Parameters:
    ///   - items: The panel items to move.
    ///   - destinationDirectory: The folder that receives the items.
    ///   - approval: Optional check against a previously approved source tree.
    ///   - progress: Optional progress callback (item count only, no byte progress).
    ///   - conflictResolver: Optional UI hook for name conflicts; `nil` renames non-destructively.
    /// - Returns: The number of items moved; skipped items are not counted.
    /// - Throws: `CancellationError` if the task is cancelled or the resolver
    ///   returns `nil`, or a ``FileOperationError`` that names the entries an
    ///   earlier item left under a hidden name; ``FileOperationBatchError`` if at
    ///   least one item failed.
    @discardableResult
    func move(
        items: [FileItem],
        to destinationDirectory: URL,
        approval: TransferSource.Approval? = nil,
        progress: ProgressCallback? = nil,
        conflictResolver: ConflictResolver? = nil
    ) async throws -> Int {
        try requireLocalDestination(destinationDirectory)
        let sources = items.filter { !$0.isParentEntry }.map { TransferSource($0, approval: approval) }
        return try await move(sources: sources, to: destinationDirectory, rejectSameFolder: true,
                              progress: progress, conflictResolver: conflictResolver)
    }

    private func move(
        sources actionable: [TransferSource], to destinationDirectory: URL, rejectSameFolder: Bool,
        progress: ProgressCallback?, conflictResolver: ConflictResolver?
    ) async throws -> Int {
        let storedNames = StoredNameCache(listing: storedNameListing)
        resetSkippedEntries()
        var succeededCount = 0
        let blocked = VolumeNameRules.blockedSelection(actionable.map(\.name), sources: actionable.map(\.url), in: destinationDirectory,
                                                      mayOverwrite: conflictResolver != nil)
        var failures = blocked.failures
        var batchPolicy = ConflictBatchPolicy()
        let newerFiles = conflictResolver.map { NewerFileGate(resolver: $0) }
        let action = String(localized: "Move")

        for (index, item) in actionable.enumerated() {
            if Task.isCancelled {
                throw cancellation(of: action, atItem: index, of: actionable.count, failures: failures)
            }
            if blocked.names.contains(item.name) { continue }
            await progress?(OperationProgress(
                currentItem: index + 1,
                totalItems: actionable.count,
                itemName: item.name,
                bytesDone: 0,
                bytesTotal: nil
            ))
            do {
                try item.check()
                guard !rejectSameFolder || !isSameDirectory(item.url.deletingLastPathComponent(), destinationDirectory) else {
                    throw FileOperationError(message: String(localized: "\(item.name): Source and destination folders are identical"))
                }
                try rejectUnicodeTwin(of: item.url, names: storedNames)
                try validateMoveDestination(source: item.url, destinationDirectory: destinationDirectory)
                let proposed = destinationDirectory.appendingPathComponent(item.name)
                guard let outcome = try await resolveConflict(
                    source: item.url,
                    proposed: proposed,
                    resolver: conflictResolver,
                    batchPolicy: &batchPolicy
                ) else {
                    continue
                }
                try item.check()
                let destination = outcome.destination
                guard !isSameFile(item.url, destination) else {
                    throw FileOperationError(message: String(localized: "\(item.name): Source and destination are identical"))
                }
                if outcome.removeExisting, entryKind(at: destination) == .directory {
                    // Folder protection + merge — see runCopyLoop.
                    guard entryKind(at: item.url) == .directory else {
                        throw FileOperationError(message: String(localized: "An existing folder is not replaced by a file (folder protection)"))
                    }
                    try validateMoveDestination(source: item.url, destinationDirectory: destination)
                    let mergeFailures = try await mergeMove(
                        from: item.url, into: destination, relativeDisplayPath: item.name, newerFiles: newerFiles, expected: item)
                    guard mergeFailures.isEmpty else {
                        throw FileOperationError(message: String(localized: "Merge incomplete — not transferred:")
                            + "\n" + mergeFailures.joined(separator: "\n"))
                    }
                    succeededCount += 1
                    continue
                }
                try await performTransactionalMove(
                    from: item.url,
                    to: destination,
                    replacingExisting: outcome.removeExisting,
                    names: storedNames, expected: item
                )
                succeededCount += 1
            } catch is CancellationError {
                throw cancellation(of: action, atItem: index + 1, of: actionable.count, failures: failures)
            } catch {
                failures.append("\(item.name): \(error.localizedDescription)")
            }
        }

        if !failures.isEmpty {
            throw FileOperationBatchError(action: action, succeededCount: succeededCount,
                                          failures: failures, warnings: skippedEntryNotes)
        }
        return succeededCount
    }

    // MARK: - copy/move to an exact target (destination dialog with one item, possibly renamed)

    /// Copies one source to an exact destination path, possibly under a new name.
    ///
    /// For the destination dialog with exactly one selected item. Conflicts go
    /// through the resolver as usual.
    ///
    /// - Parameters:
    ///   - item: The panel item to copy.
    ///   - destination: The full destination path, including the file name.
    ///   - approval: Recheck a previously approved source before and during the transfer.
    ///   - progress: Optional progress callback with byte progress.
    ///   - conflictResolver: Optional UI hook for name conflicts; `nil` renames non-destructively.
    /// - Returns: `1` if the item was copied, `0` if it was skipped.
    /// - Throws: `CancellationError` if the task is cancelled or the resolver
    ///   returns `nil`, or a ``FileOperationError`` that names staged copies the
    ///   cancel could not remove; ``FileOperationBatchError`` if the copy failed
    ///   (e.g. source and destination are identical, or a folder would be copied
    ///   into itself).
    @discardableResult
    func copy(
        item: FileItem,
        toExactDestination destination: URL,
        approval: TransferSource.Approval? = nil,
        progress: ProgressCallback? = nil,
        conflictResolver: ConflictResolver? = nil
    ) async throws -> Int {
        try requireLocalDestination(destination)
        return try await runCopyLoop(
            sources: [TransferSource(item, approval: approval)],
            destinationFor: { _, _ in destination },
            preflight: { src in
                guard src.standardizedFileURL != destination.standardizedFileURL else {
                    throw FileOperationError(message: String(localized: "Source and destination are identical"))
                }
                // Containment guard, as validateMoveDestination does for moves:
                // a typed destination can reach into the source through a
                // symlink, and the planner's string check does not resolve links.
                if self.isDirectory(destination, withinOrEqualTo: src) {
                    throw FileOperationError(message: String(localized: "A folder cannot be copied into itself"))
                }
            },
            actionLabel: String(localized: "Copy"),
            progress: progress,
            conflictResolver: conflictResolver
        )
    }

    /// Copies a source URL to an exact destination path; conflicts go through the resolver.
    ///
    /// Used by the download of a single item: it is fetched into a temp folder
    /// first and then copied to the exact destination path.
    ///
    /// - Parameters:
    ///   - url: The source URL to copy.
    ///   - destination: The full destination path, including the file name.
    ///   - progress: Optional progress callback with byte progress.
    ///   - conflictResolver: Optional UI hook for name conflicts; `nil` renames non-destructively.
    /// - Returns: `1` if the item was copied, `0` if it was skipped.
    /// - Throws: `CancellationError` if the task is cancelled or the resolver
    ///   returns `nil`, or a ``FileOperationError`` that names staged copies the
    ///   cancel could not remove; ``FileOperationBatchError`` if the copy failed
    ///   (e.g. source and destination are identical, or a folder would be copied
    ///   into itself).
    @discardableResult
    func copy(
        url: URL,
        toExactDestination destination: URL,
        progress: ProgressCallback? = nil,
        conflictResolver: ConflictResolver? = nil
    ) async throws -> Int {
        try requireLocalDestination(destination)
        return try await runCopyLoop(
            sources: [TransferSource(url)],
            destinationFor: { _, _ in destination },
            preflight: { src in
                guard src.standardizedFileURL != destination.standardizedFileURL else {
                    throw FileOperationError(message: String(localized: "Source and destination are identical"))
                }
                // Containment guard: see copy(item:toExactDestination:).
                if self.isDirectory(destination, withinOrEqualTo: src) {
                    throw FileOperationError(message: String(localized: "A folder cannot be copied into itself"))
                }
            },
            actionLabel: String(localized: "Copy"),
            progress: progress,
            conflictResolver: conflictResolver
        )
    }

    /// Moves one source to an exact destination path, possibly under a new name.
    ///
    /// For the destination dialog with exactly one selected item. Unlike the
    /// batch variants, a failure is thrown directly instead of being aggregated.
    ///
    /// - Parameters:
    ///   - item: The panel item to move.
    ///   - destination: The full destination path, including the file name.
    ///   - approval: Recheck a previously approved source before and during the transfer.
    ///   - progress: Optional progress callback (item count only, no byte progress).
    ///   - conflictResolver: Optional UI hook for name conflicts; `nil` renames non-destructively.
    /// - Returns: `1` if the item was moved; `0` if it was skipped (Skip, or the
    ///   destination is the source itself).
    /// - Throws: `CancellationError` if the task is cancelled or the resolver returns
    ///   `nil`, or a ``FileOperationError`` that names the entries a merge left
    ///   under a hidden name before the cancel; ``FileOperationError`` if source
    ///   and destination are identical, the item's name exists in two Unicode
    ///   forms, the item would move into itself, a file would replace a folder,
    ///   a merge is incomplete or the move could not be completed or cleaned up.
    ///   Other errors
    ///   of the move are rethrown: ``POSIXFileSystemError`` from a rename,
    ///   `FileManager` errors and copy errors.
    @discardableResult
    func move(
        item: FileItem,
        toExactDestination destination: URL,
        approval: TransferSource.Approval? = nil,
        progress: ProgressCallback? = nil,
        conflictResolver: ConflictResolver? = nil
    ) async throws -> Int {
        try requireLocalDestination(destination)
        resetSkippedEntries()
        guard item.url.standardizedFileURL != destination.standardizedFileURL else {
            throw FileOperationError(message: String(localized: "Source and destination are identical"))
        }
        let storedNames = StoredNameCache(listing: storedNameListing)
        let expected = TransferSource(item, approval: approval)
        try rejectUnicodeTwin(of: item.url, names: storedNames)
        await progress?(OperationProgress(
            currentItem: 1, totalItems: 1, itemName: item.name, bytesDone: 0, bytesTotal: nil))
        do {
            return try await moveToExactDestination(expected, destination, names: storedNames, conflictResolver: conflictResolver)
        } catch is CancellationError {
            // A merge may have kept an entry under a hidden name before the
            // cancel reached it: name it instead of ending in a bare cancel.
            throw cancellation(of: String(localized: "Move"), atItem: 1, of: 1)
        }
    }

    /// The move behind ``move(item:toExactDestination:approval:progress:conflictResolver:)``, after its entry checks.
    private func moveToExactDestination(
        _ item: TransferSource, _ destination: URL, names: StoredNameCache, conflictResolver: ConflictResolver?
    ) async throws -> Int {
        try Task.checkCancellation()
        try item.check()
        try validateMoveDestination(source: item.url, destinationDirectory: destination.deletingLastPathComponent())
        var batchPolicy = ConflictBatchPolicy()
        let newerFiles = conflictResolver.map { NewerFileGate(resolver: $0) }
        guard let outcome = try await resolveConflict(
            source: item.url, proposed: destination,
            resolver: conflictResolver, batchPolicy: &batchPolicy
        ) else {
            return 0   // .skip
        }
        try item.check()
        let resolved = outcome.destination
        guard !isSameFile(item.url, resolved) else {
            throw FileOperationError(message: String(localized: "Source and destination are identical"))
        }
        try validateMoveDestination(
            source: item.url,
            destinationDirectory: resolved.deletingLastPathComponent()
        )
        if outcome.removeExisting, entryKind(at: resolved) == .directory {
            // Folder protection + merge — see runCopyLoop.
            guard entryKind(at: item.url) == .directory else {
                throw FileOperationError(message: String(localized: "An existing folder is not replaced by a file (folder protection)"))
            }
            try validateMoveDestination(source: item.url, destinationDirectory: resolved)
            let mergeFailures = try await mergeMove(
                from: item.url, into: resolved, relativeDisplayPath: item.name, newerFiles: newerFiles, expected: item)
            guard mergeFailures.isEmpty else {
                throw FileOperationError(message: String(localized: "Merge incomplete — not transferred:")
                    + "\n" + mergeFailures.joined(separator: "\n"))
            }
            return 1
        }
        try await performTransactionalMove(
            from: item.url,
            to: resolved,
            replacingExisting: outcome.removeExisting,
            names: names, expected: item
        )
        return 1
    }

    // MARK: - duplicate (byte progress like copy)

    /// Duplicates items in their own folder under a free "Name copy" / "Name copy N" name.
    ///
    /// - Parameters:
    ///   - items: The panel items to duplicate; the ".." entry is ignored.
    ///   - progress: Optional progress callback with byte progress.
    /// - Returns: The number of items duplicated.
    /// - Throws: `CancellationError` if the task is cancelled, or a
    ///   ``FileOperationError`` that names staged copies the cancel could not
    ///   remove; ``FileOperationBatchError`` if at least one item failed.
    @discardableResult
    func duplicate(items: [FileItem], progress: ProgressCallback? = nil) async throws -> Int {
        let actionable = items.filter { !$0.isParentEntry }
        return try await runCopyLoop(
            sources: actionable.map { TransferSource($0) },
            destinationFor: { url, _ in
                // Unused: destinationOverride below picks the free
                // "Name copy" name and skips conflict resolution.
                url
            },
            destinationOverride: { url in try self.nonConflictingDuplicateURL(for: url) },
            preflight: { _ in },
            actionLabel: String(localized: "Duplicate"),
            progress: progress
        )
    }

    // MARK: - trash (per-item, no byte progress — Trash is inode-level)

    /// Moves items to the Trash.
    ///
    /// - Parameters:
    ///   - items: The panel items to trash; the ".." entry is ignored.
    ///   - progress: Optional progress callback (item count only, no byte progress).
    /// - Returns: The number of items moved to the Trash.
    /// - Throws: `CancellationError` if the task is cancelled;
    ///   ``FileOperationBatchError`` if at least one item could not be trashed.
    @discardableResult
    func trash(items: [FileItem], progress: ProgressCallback? = nil) async throws -> Int {
        let actionable = items.filter { !$0.isParentEntry }
        var succeededCount = 0
        var failures: [String] = []

        for (index, item) in actionable.enumerated() {
            try Task.checkCancellation()
            await progress?(OperationProgress(
                currentItem: index + 1,
                totalItems: actionable.count,
                itemName: item.name,
                bytesDone: 0,
                bytesTotal: nil
            ))
            var resultingURL: NSURL?
            do {
                try fileManager.trashItem(at: item.url, resultingItemURL: &resultingURL)
                succeededCount += 1
            } catch {
                failures.append("\(item.name): \(error.localizedDescription)")
            }
        }

        if !failures.isEmpty {
            throw FileOperationBatchError(
                action: String(localized: "Move to Trash"),
                succeededCount: succeededCount,
                failures: failures
            )
        }
        return succeededCount
    }

    // MARK: - permanent delete (for volumes WITHOUT a Trash, e.g. SMB network drives)

    /// Deletes items PERMANENTLY (`removeItem`, no Trash).
    ///
    /// Only use where `trash` isn't possible (network drives have no Trash) —
    /// and only after explicit confirmation in the UI. Items on a volume that
    /// has a Trash are refused and reported as failures.
    ///
    /// - Parameters:
    ///   - items: The panel items to delete; the ".." entry is ignored.
    ///   - progress: Optional progress callback (item count only, no byte progress).
    /// - Returns: The number of items deleted.
    /// - Throws: `CancellationError` if the task is cancelled;
    ///   ``FileOperationBatchError`` if at least one item was refused or could not be deleted.
    @discardableResult
    func permanentlyDelete(items: [FileItem], progress: ProgressCallback? = nil) async throws -> Int {
        let actionable = items.filter { !$0.isParentEntry }
        var succeededCount = 0
        var failures: [String] = []
        for (index, item) in actionable.enumerated() {
            try Task.checkCancellation()
            await progress?(OperationProgress(
                currentItem: index + 1, totalItems: actionable.count,
                itemName: item.name, bytesDone: 0, bytesTotal: nil))
            // Defense in depth: an item on a volume with a Trash belongs in the
            // Trash (`trash`), never here. This also catches a mixed selection.
            if TrashAvailability.volumeHasTrash(for: item.url, fileManager: fileManager) {
                failures.append(String(localized: "\(item.name): has a Trash – not permanently deleted"))
                continue
            }
            do {
                try fileManager.removeItem(at: item.url)
                succeededCount += 1
            } catch {
                failures.append("\(item.name): \(error.localizedDescription)")
            }
        }
        if !failures.isEmpty {
            throw FileOperationBatchError(
                action: String(localized: "Delete Permanently"), succeededCount: succeededCount, failures: failures)
        }
        return succeededCount
    }

    // MARK: - rename / create folder / create file (synchronous)

    /// Renames an item within its folder.
    ///
    /// A rename to the identical bytes is a no-op. A rename that changes only the
    /// case (on a case-insensitive volume) or only the Unicode form goes through a
    /// temporary sibling name.
    ///
    /// - Parameters:
    ///   - item: The item to rename.
    ///   - newName: The new name; surrounding whitespace is trimmed.
    /// - Throws: ``FileOperationError`` if the name is empty, `.`/`..`, contains `/`
    ///   or a NUL byte, or exceeds 255 bytes; ``POSIXFileSystemError`` if the
    ///   rename fails (e.g. EEXIST when the name is taken). A replaced entry
    ///   with a different inode throws ``RenameSourceChanged``.
    func rename(item: FileItem, to newName: String) throws {
        let validated = try Self.validatedPathComponent(newName)
        let directory = item.url.deletingLastPathComponent()
        let destination = directory.appendingPathComponent(validated)
        let currentName = POSIXFileSystem.storedName(of: item.url)
        if let inode = item.listedInode {
            var entry = stat()
            guard lstat(item.url.path, &entry) == 0, entry.st_ino == inode else {
                throw RenameSourceChanged()
            }
        }
        // Only treat the target as the same directory entry when the names match
        // up to case or Unicode form — not when `destination` is a distinct
        // hard link or symbolic link pointing at the same inode.
        let sameEntrySpelling = currentName.precomposedStringWithCanonicalMapping.lowercased()
            == validated.precomposedStringWithCanonicalMapping.lowercased()
        guard !(sameEntrySpelling && isSameFile(item.url, destination)) else {
            // Same entry. Identical bytes: a true no-op. A case-only rename on a
            // case-insensitive volume and a change of the Unicode form only
            // ("A" + U+0308 -> "Ä") also land here. Swift's `==` treats both
            // Unicode forms as equal, so the scalars are compared. Such a rename
            // goes through a free temp sibling to the typed spelling. A failure
            // rolls back; if rollback also fails, report the surviving temp name.
            guard !currentName.unicodeScalars.elementsEqual(validated.unicodeScalars) else { return }
            let temp = directory.appendingPathComponent(
                Self.temporarySiblingName(for: validated))
            try renameEntry(item.url, directory, temp.lastPathComponent, false)
            do {
                try renameEntry(temp, directory, validated, false)
            } catch {
                do {
                    try renameEntry(temp, directory, currentName, false)
                } catch let rollbackError {
                    throw FileOperationError(message: String(localized:
                        "\(error.localizedDescription) (restore failed: \(rollbackError.localizedDescription); kept as “\(temp.lastPathComponent)” in “\(directory.lastPathComponent)”)"))
                }
                throw error
            }
            return
        }
        // The typed name keeps its bytes (see POSIXFileSystem).
        try renameEntry(item.url, directory, validated, false)
    }

    /// Creates a folder in `parent`; a whitespace-only name is a silent no-op.
    ///
    /// - Parameters:
    ///   - name: The folder name; surrounding whitespace is trimmed.
    ///   - parent: The folder in which to create the new folder.
    /// - Throws: ``FileOperationError`` if the name is `.`/`..`, contains `/` or a NUL
    ///   byte, or exceeds 255 bytes; ``POSIXFileSystemError`` if the folder cannot
    ///   be created (e.g. EEXIST when the name is taken).
    func createFolder(named name: String, in parent: URL) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // The user may clear the prefilled "New Folder"; that is no error.
        guard !trimmed.isEmpty else { return }
        let validated = try Self.validatedPathComponent(trimmed)
        try POSIXFileSystem.createDirectory(in: parent, name: validated)
    }

    /// Creates a file with `contents` in `parent`.
    ///
    /// The name is validated as a safe path component. A taken name gets a
    /// number ("Name 2.txt").
    ///
    /// - Parameters:
    ///   - name: The desired file name.
    ///   - contents: The data to write.
    ///   - parent: The folder in which to create the file.
    /// - Returns: The URL actually created (for the focus in the panel).
    /// - Throws: ``FileOperationError`` if the name is invalid or no free name is
    ///   found; ``POSIXFileSystemError`` if the file cannot be created (e.g. another
    ///   program took the free name meanwhile); errors from writing the data are
    ///   rethrown.
    @discardableResult
    func createFile(named name: String, contents: Data, in parent: URL) throws -> URL {
        let validated = try Self.validatedPathComponent(name)
        let target = try nonConflictingURL(for: parent.appendingPathComponent(validated))
        try POSIXFileSystem.createFile(in: parent, name: POSIXFileSystem.name(target.lastPathComponent, like: validated),
                                       contents: contents)
        return target
    }

    /// Trims `raw` and checks that it is safe as a single path component.
    ///
    /// - Parameter raw: The name as typed.
    /// - Returns: The name without surrounding whitespace.
    /// - Throws: ``FileOperationError`` if the trimmed name is empty, is `.` or `..`
    ///   (parent references), contains `/` or a NUL byte (the destination URL would
    ///   escape the parent folder), or is longer than 255 bytes (NAME_MAX).
    private static func validatedPathComponent(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw FileOperationError(message: String(localized: "Name must not be empty"))
        }
        if trimmed == "." || trimmed == ".." {
            throw FileOperationError(message: String(localized: "Name must not be “.” or “..”"))
        }
        if trimmed.contains("/") {
            throw FileOperationError(message: String(localized: "Name must not contain a slash (“/”)"))
        }
        if trimmed.contains("\0") {
            throw FileOperationError(message: String(localized: "Name must not contain a NUL byte"))
        }
        if trimmed.utf8.count > 255 {
            throw FileOperationError(message: String(localized: "Name is too long (max. 255 bytes)"))
        }
        return trimmed
    }
}
