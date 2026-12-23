// Merge onto an existing directory (merge policy) and the
// transactional move, split out of FileOperationService.swift (file
// split).
import Foundation

extension FileOperationService {
    // MARK: - Merge onto an existing directory

    /// Entry kind with lstat semantics.
    ///
    /// A symlink counts as a file entry, even when it points to a directory.
    /// That matches `performCopy`, which reproduces links as links instead of
    /// following them. Special files count as `.file` too.
    enum EntryKind { case missing, file, directory }

    /// Classifies the entry at `url` without following a final symlink.
    ///
    /// - Returns: `.missing` if no entry exists (or its attributes cannot be read).
    func entryKind(at url: URL) -> EntryKind {
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path) else { return .missing }
        return (attrs[.type] as? FileAttributeType) == .typeDirectory ? .directory : .file
    }

    /// Whether `url` is a special file (FIFO, Unix socket, device) that cannot be copied.
    func isSpecialFile(at url: URL) -> Bool {
        guard let type = (try? fileManager.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType else {
            return false
        }
        return type != .typeRegular && type != .typeDirectory && type != .typeSymbolicLink
    }

    /// Asks before a merge replaces a destination file that is newer than its replacement.
    ///
    /// One gate per operation: "Apply to all further conflicts" in its dialog
    /// answers the remaining newer files of that operation, independent of the
    /// folder-level "Merge" answer. `@unchecked Sendable` holds because one
    /// operation uses the gate sequentially; `decide` must not run concurrently.
    final class NewerFileGate: @unchecked Sendable {
        private let resolver: ConflictResolver
        private var policy: FileOperationConflictResolution?

        init(resolver: @escaping ConflictResolver) { self.resolver = resolver }

        /// The user's answer for `source` replacing the newer `destination`.
        ///
        /// After "Apply to all further conflicts", the locked answer comes back
        /// without a question.
        ///
        /// - Throws: `CancellationError` when the user cancels the operation.
        func decide(source: URL, destination: URL) async throws -> FileOperationConflictResolution {
            if let policy { return policy }
            guard let decision = await resolver(source, destination) else { throw CancellationError() }
            if decision.applyToAll { policy = decision.resolution }
            return decision.resolution
        }
    }

    /// Whether `date` is more than ``UnchangedFileCheck/dateTolerance`` (two seconds) after `other`.
    ///
    /// A smaller lead is no evidence of a newer file (see the tolerance). Within
    /// the tolerance a same-size file counts as unchanged; beyond it one side is
    /// newer. A missing date gives `false`.
    static func isNewer(_ date: Date?, than other: Date?) -> Bool {
        guard let date, let other else { return false }
        return date.timeIntervalSince(other) > UnchangedFileCheck.dateTolerance
    }

    /// Whether the file at `destination` is newer than the one at `source`.
    func destinationIsNewer(_ destination: URL, than source: URL) -> Bool {
        func modified(_ url: URL) -> Date? {
            (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
        return Self.isNewer(modified(destination), than: modified(source))
    }

    /// Rejects a merge of overlapping trees before the first child is touched.
    ///
    /// Merging overlapping trees could overwrite entries that are still needed
    /// as sources, so both directions are refused.
    ///
    /// - Throws: ``FileOperationError`` if either folder is the other one or lies inside it.
    private func validateMergeDirectories(source: URL, destination: URL) throws {
        guard !isDirectory(source, withinOrEqualTo: destination),
              !isDirectory(destination, withinOrEqualTo: source) else {
            throw FileOperationError(message: String(localized:
                "Source and destination folders overlap — merging is not possible."))
        }
    }

    /// Merges the source directory into an existing destination directory by copying.
    ///
    /// - Same-named files are replaced; the old version goes to the Trash where
    ///   the volume has one.
    /// - An unchanged regular file (same size and modification date,
    ///   ``UnchangedFileCheck``) is skipped and counted via `noteUnchangedFile()`
    ///   (ADR 0019).
    /// - A newer destination file is replaced only after `newerFiles` agrees.
    ///   "Keep both" (Rename) publishes the copy under a free name instead and
    ///   never replaces an entry there.
    /// - New files and subfolders are added. The destination folder and
    ///   everything that exists only there are never deleted.
    /// - Same-named subfolders merge recursively. An existing folder is never
    ///   replaced by a file (folder protection); such a child fails on its own
    ///   while the merge continues.
    ///
    /// The merge is incremental: a cancel keeps everything merged so far and
    /// removes only the temp sibling of the entry in flight.
    ///
    /// - Parameters:
    ///   - srcDir: The source directory.
    ///   - dstDir: The existing destination directory.
    ///   - relativeDisplayPath: Sub-path prefix for progress and failure lines.
    ///   - names: Stored names of the operation, read once per folder.
    ///   - newerFiles: Asks before a newer destination file is replaced; `nil`
    ///     replaces it without a question (no dialog, e.g. tests).
    ///   - expected: The source entry retained across progress and conflict callbacks.
    ///   - perFileProgress: Receives the bytes processed within this merge so far.
    /// - Returns: The bytes processed and one "path: reason" line per failed child.
    ///   The bytes include skipped unchanged files and files kept by a Skip answer,
    ///   since the pre-walk counted them too.
    /// - Throws: `CancellationError` if the task is cancelled; ``FileOperationError``
    ///   if source and destination overlap or `srcDir` holds a name in two Unicode
    ///   forms; errors from listing `srcDir` are rethrown. Per-child failures are
    ///   returned, not thrown.
    func mergeCopy(
        from srcDir: URL,
        into dstDir: URL,
        relativeDisplayPath: String,
        names: StoredNameCache = StoredNameCache(),
        newerFiles: NewerFileGate? = nil,
        expected: TransferSource? = nil,
        perFileProgress: @escaping FileLevelProgress
    ) async throws -> (bytesProcessed: Int64, failures: [String]) {
        try Task.checkCancellation()
        let folder = expected ?? TransferSource(srcDir)
        try folder.check()
        try validateMergeDirectories(source: srcDir, destination: dstDir)
        var sum: Int64 = 0
        let children = try fileManager.contentsOfDirectory(
            at: srcDir, includingPropertiesForKeys: nil, options: [])
        let storedChildNames = try storedChildNames(of: srcDir)
        let conflicts = VolumeNameRules.collisions(children.map(\.lastPathComponent),
                                                  caseSensitive: VolumeNameRules.caseSensitive(at: dstDir))
        let blocked = Set(conflicts.flatMap { $0 })
        var failures = conflicts.map { "\(relativeDisplayPath): " + VolumeNameRules.collisionMessage($0) }
        // Destination names, read once on the first file pair: the unchanged
        // skip needs the destination's stored spelling.
        var storedDestinationNames: [String: String]?
        for entry in folder.children(children) {
            try Task.checkCancellation()
            let child = entry.url
            // The stored form of the name: the new entry gets the same bytes.
            let childName = storedChildNames[child.lastPathComponent] ?? child.lastPathComponent
            if blocked.contains(childName) { continue }
            let childDst = dstDir.appendingPathComponent(childName)
            let childDisplay = "\(relativeDisplayPath)/\(childName)"
            let bytesBefore = sum
            do {
                try entry.check()
                let kinds = (entryKind(at: child), entryKind(at: childDst))
                switch kinds {
                case (.directory, .directory):
                    let merged = try await mergeCopy(
                        from: child, into: childDst,
                        relativeDisplayPath: childDisplay,
                        names: names,
                        newerFiles: newerFiles, expected: entry,
                        perFileProgress: { delta, path in
                            await perFileProgress(bytesBefore + delta, path)
                        })
                    sum += merged.bytesProcessed
                    failures.append(contentsOf: merged.failures)
                case (.file, .directory):
                    failures.append(String(localized: "\(childDisplay): an existing folder is not replaced by a file (folder protection)"))
                default:
                    // Skip special files (sockets, FIFOs, devices) before staging
                    // or touching an existing destination (e.g. `.git/fsmonitor--daemon.ipc`).
                    if isSpecialFile(at: child) {
                        noteSkippedSpecialFile(childDisplay)
                        continue
                    }
                    // Destination missing: plain add. Destination is a file: it
                    // is replaced (folder onto file too), after a question when
                    // the destination file is newer. Temp sibling + swap: never
                    // a half-written entry under the final name.
                    // An unchanged regular file (same size and date, ADR 0019)
                    // is skipped before the newer question: no temp copy, no
                    // swap, nothing goes to the Trash. Its bytes still count as
                    // processed, since the pre-walk included them.
                    // The skip requires the destination to have the source's
                    // spelling. On a case-insensitive volume "Foo.txt" finds
                    // "foo.txt"; the replacement path then adopts the source
                    // spelling. Unicode forms (NFC/NFD) count as the same name:
                    // HFS+ stores decomposed names, so comparing forms would
                    // re-copy such files on every run.
                    if kinds == (.file, .file) && storedDestinationNames == nil {
                        storedDestinationNames = POSIXFileSystem.storedNames(in: dstDir)
                    }
                    if kinds == (.file, .file), storedDestinationNames?[childName] != nil,
                       let unchangedBytes = UnchangedFileCheck.unchangedFileSize(
                           source: child, destination: childDst, fileManager: fileManager) {
                        sum += unchangedBytes
                        noteUnchangedFile()
                        await perFileProgress(sum, childDisplay)
                        continue
                    }
                    var keepBothName: URL?   // the free name chosen for "keep both"
                    if kinds == (.file, .file), let newerFiles, destinationIsNewer(childDst, than: child) {
                        switch try await newerFiles.decide(source: child, destination: childDst) {
                        case .overwrite: break
                        case .skip:
                            // Kept, not copied: its bytes count as processed — the pre-walk included them.
                            sum += walkBytes(url: child)
                            await perFileProgress(sum, childDisplay)
                            continue
                        case .rename: keepBothName = try nonConflictingURL(for: childDst)
                        }
                    }
                    try folder.check()
                    try entry.check()
                    let temp = dstDir.appendingPathComponent(
                        Self.temporarySiblingName(for: childName))
                    do {
                        let copied = try await performCopy(
                            from: child, to: temp,
                            relativeDisplayPath: childDisplay, expected: entry,
                            perFileProgress: { delta, path in
                                await perFileProgress(bytesBefore + delta, path)
                            })
                        // "Keep both" never replaces what took the free name meanwhile.
                        try folder.check()
                        try entry.check()
                        try publishMergeChild(temp, to: childDst, as: childName, keepingBothAs: keepBothName, names: names)
                        sum += copied
                    } catch {
                        removeStagedCopy(temp)
                        throw error
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch where isVanished(child, after: error) {
                // Gone since the folder was listed: skip it (see performCopy).
                noteVanishedFile(childDisplay)
            } catch {
                failures.append(notingKeptEntry("\(childDisplay): \(error.localizedDescription)"))
            }
        }
        return (sum, failures)
    }

    /// Move counterpart to `mergeCopy`: drains the source directory into an existing destination directory.
    ///
    /// Each child moves transactionally. A replaced destination file is backed
    /// up and goes to the Trash where the volume has one. A source folder is
    /// removed only once it is empty; on failures the remaining source content
    /// stays put. Unlike `mergeCopy`, unchanged files are moved too.
    ///
    /// - Parameters:
    ///   - srcDir: The source directory.
    ///   - dstDir: The existing destination directory.
    ///   - relativeDisplayPath: Sub-path prefix for failure lines.
    ///   - expected: The source entry retained across progress and conflict callbacks.
    ///   - newerFiles: Asks before a newer destination file is replaced; a skipped
    ///     file stays in the source. `nil` replaces without a question.
    /// - Returns: One "path: reason" line per failed child; empty on full success.
    /// - Throws: `CancellationError` if the task is cancelled; ``FileOperationError``
    ///   if source and destination overlap or `srcDir` holds a name in two Unicode
    ///   forms; errors from listing `srcDir` are rethrown. Per-child failures are
    ///   returned, not thrown.
    func mergeMove(
        from srcDir: URL,
        into dstDir: URL,
        relativeDisplayPath: String,
        newerFiles: NewerFileGate? = nil,
        expected: TransferSource? = nil
    ) async throws -> [String] {
        try Task.checkCancellation()
        let folder = expected ?? TransferSource(srcDir)
        try folder.check()
        try validateMergeDirectories(source: srcDir, destination: dstDir)
        let children = try fileManager.contentsOfDirectory(
            at: srcDir, includingPropertiesForKeys: nil, options: [])
        _ = try storedChildNames(of: srcDir)   // refuses a name in two Unicode forms
        let conflicts = VolumeNameRules.collisions(children.map(\.lastPathComponent),
                                                  caseSensitive: VolumeNameRules.caseSensitive(at: dstDir))
        let blocked = Set(conflicts.flatMap { $0 })
        var failures = conflicts.map { "\(relativeDisplayPath): " + VolumeNameRules.collisionMessage($0) }
        let names = StoredNameCache(listing: storedNameListing)
        for entry in folder.children(children) {
            try Task.checkCancellation()
            let child = entry.url
            let childName = child.lastPathComponent
            if blocked.contains(childName) { continue }
            let childDst = dstDir.appendingPathComponent(childName)
            let childDisplay = "\(relativeDisplayPath)/\(childName)"
            do {
                try entry.check()
                let kinds = (entryKind(at: child), entryKind(at: childDst))
                switch kinds {
                case (.directory, .directory):
                    failures.append(contentsOf: try await mergeMove(
                        from: child, into: childDst, relativeDisplayPath: childDisplay, newerFiles: newerFiles, expected: entry))
                case (.file, .directory):
                    failures.append(String(localized: "\(childDisplay): an existing folder is not replaced by a file (folder protection)"))
                case (_, .missing):
                    try await performTransactionalMove(
                        from: child, to: childDst, replacingExisting: false, names: names, expected: entry)
                default:
                    // file→file and dir→file: replace the destination FILE
                    // (backup + Trash inside the transactional move) — after a
                    // question when the destination file is newer. A skipped
                    // file stays in the source, which then is not removed.
                    var resolution = FileOperationConflictResolution.overwrite
                    if kinds == (.file, .file), let newerFiles, destinationIsNewer(childDst, than: child) {
                        resolution = try await newerFiles.decide(source: child, destination: childDst)
                    }
                    try folder.check(draining: true)
                    try entry.check()
                    switch resolution {
                    case .overwrite:
                        try await performTransactionalMove(
                            from: child, to: childDst, replacingExisting: true, names: names, expected: entry)
                    case .skip:
                        continue
                    case .rename:
                        try await performTransactionalMove(
                            from: child, to: try nonConflictingURL(for: childDst), replacingExisting: false, names: names, expected: entry)
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failures.append(notingKeptEntry("\(childDisplay): \(error.localizedDescription)"))
            }
        }
        if failures.isEmpty,
           (try? fileManager.contentsOfDirectory(atPath: srcDir.path))?.isEmpty == true {
            // Never recursively remove a late arrival after the empty check.
            try folder.check(draining: true)
            if rmdir(srcDir.path) != 0, errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return failures
    }

    // MARK: - Transactional move

    /// Undoes a move that failed before promotion, as far as possible.
    ///
    /// A backed-up destination is renamed back, and so is a staged source. If
    /// another entry took the original path meanwhile, or the rename back fails,
    /// the entry stays where it is: a staged source may be the only copy of the
    /// original. A staged cross-volume copy (the source itself is untouched) is
    /// removed.
    ///
    /// - Returns: Recovery lines naming every preserved or leftover path; empty
    ///   when everything was restored.
    private func restoreFailedMove(
        source: URL, sourceName: String, destination: URL, destinationName: String, temp: URL, backup: URL,
        sourceWasRenamedToTemp: Bool, destinationWasBackedUp: Bool
    ) -> [String] {
        var recoveryNotes: [String] = []
        if destinationWasBackedUp {
            if entryKind(at: destination) == .missing {
                do {
                    try renameEntry(backup, destination.deletingLastPathComponent(), destinationName, false)
                } catch {
                    recoveryNotes.append(String(localized:
                        "The old destination is preserved at “\(backup.path)”."))
                }
            } else {
                recoveryNotes.append(String(localized:
                    "The old destination is preserved at “\(backup.path)”."))
            }
        }
        if sourceWasRenamedToTemp {
            if entryKind(at: source) == .missing {
                do {
                    try renameEntry(temp, source.deletingLastPathComponent(), sourceName, false)
                } catch {
                    recoveryNotes.append(String(localized:
                        "The original source is preserved at “\(temp.path)”."))
                }
            } else {
                // Another entry took the old source path. The staged entry is
                // the ONLY copy of the original.
                recoveryNotes.append(String(localized:
                    "The original source is preserved at “\(temp.path)”."))
            }
        } else if let leftover = removeStagedCopy(temp) {
            // A cross-volume copy (the source itself is untouched) that could not be removed.
            recoveryNotes.append(leftover)
        }
        return recoveryNotes
    }

    /// Rejects moving an entry into itself or below itself.
    ///
    /// The check lives in the service, not only in the destination dialog:
    /// cut/paste and drag & drop call the URL API directly.
    ///
    /// - Throws: ``FileOperationError`` if `destinationDirectory` is `source` or lies
    ///   inside it (symlinks resolved).
    func validateMoveDestination(source: URL, destinationDirectory: URL) throws {
        guard !isDirectory(destinationDirectory, withinOrEqualTo: source) else {
            throw FileOperationError(message: String(localized: "A folder cannot be moved into itself"))
        }
    }

    /// Moves `source` without deleting an existing destination before the new object is ready.
    ///
    /// Same-volume moves stage the source via an atomic rename;
    /// cross-volume moves copy into a temporary sibling first. When replacement
    /// is requested, the old destination is renamed to a backup sibling and is
    /// restored if promotion fails.
    ///
    /// - Parameters:
    ///   - source: The entry to move.
    ///   - destination: The final destination path.
    ///   - replacingExisting: Whether an existing destination entry may be replaced.
    ///   - expected: The source entry retained across progress and conflict callbacks.
    ///   - names: Stored names of the operation, read once per folder.
    /// - Throws: `CancellationError` if the task is cancelled before promotion;
    ///   ``FileOperationError`` if the move is into itself, the destination exists
    ///   without `replacingExisting`, a folder would be replaced, a special file
    ///   blocks a cross-volume copy, or cleanup after promotion failed (the message
    ///   names preserved copies); a failure before promotion that leaves recovery
    ///   paths is wrapped in ``FileOperationError``. Other errors are rethrown:
    ///   ``POSIXFileSystemError`` from the renames, `FileManager` errors and copy
    ///   errors.
    func performTransactionalMove(
        from source: URL,
        to destination: URL,
        replacingExisting: Bool,
        names: StoredNameCache = StoredNameCache(),
        expected: TransferSource? = nil
    ) async throws {
        try Task.checkCancellation()
        let entry = expected ?? TransferSource(source)
        try entry.check()
        try validateMoveDestination(
            source: source,
            destinationDirectory: destination.deletingLastPathComponent()
        )

        // entryKind, not fileExists: a dangling link must count as an existing
        // entry (see itemExists(at:)).
        let destinationExists = entryKind(at: destination) != .missing
        if destinationExists && !replacingExisting {
            throw FileOperationError(message: String(localized: "Destination already exists: \(destination.lastPathComponent)"))
        }

        let sameVolume = isSameVolume(src: source, dst: destination)
        let parent = destination.deletingLastPathComponent()
        // The destination name takes the source entry's own Unicode form; the
        // stored names also serve a rollback.
        let sourceName = names.storedName(of: source)
        let destinationName = POSIXFileSystem.name(destination.lastPathComponent, like: sourceName)
        // The name the backed-up entry is restored under; captured when it is moved aside.
        var existingDestinationName = destinationName
        let tree = try entry.moveTree(onSameVolume: sameVolume, using: fileManager)
        if sameVolume && !destinationExists {
            // Fast, atomic path. The containment guard above already ran.
            try Task.checkCancellation()
            try entry.check()
            try renameEntry(source, parent, destinationName, false)
            return
        }

        let temp = parent.appendingPathComponent(Self.temporarySiblingName(for: destination.lastPathComponent))
        let backup = parent.appendingPathComponent(Self.temporarySiblingName(for: destination.lastPathComponent))
        var sourceWasRenamedToTemp = false
        var destinationWasBackedUp = false
        var promoted = false

        do {
            if sameVolume {
                try Task.checkCancellation()
                try entry.check()
                try renameEntry(source, parent, temp.lastPathComponent, false)
                sourceWasRenamedToTemp = true
            } else {
                _ = try await performCopy(
                    from: source,
                    to: temp,
                    relativeDisplayPath: source.lastPathComponent,
                    skippingUncopyableEntries: false, expected: tree,
                    perFileProgress: { _, _ in }
                )
                try entry.check()
            }

            try Task.checkCancellation()

            // Re-check after staging. Another process may have created or removed
            // the destination since conflict resolution.
            if entryKind(at: destination) != .missing {
                guard replacingExisting else {
                    throw FileOperationError(message: String(localized: "Destination already exists: \(destination.lastPathComponent)"))
                }
                existingDestinationName = try moveExistingAsideForReplacement(destination, to: backup, names: names)
                destinationWasBackedUp = true
            }

            try Task.checkCancellation()
            if sameVolume {
                try renameEntry(temp, parent, destinationName, false)
            } else {
                // A staged copy may carry its source's lock; the source itself is never unlocked.
                try tree.checkTree(using: fileManager)
                try Task.checkCancellation()
                try entry.check()
                try publishStaged(temp, in: parent, as: destinationName)
            }
            promoted = true
            sourceWasRenamedToTemp = false

            if !sameVolume {
                let backupNote = destinationWasBackedUp ? "\n" + String(localized: "The old destination is preserved at “\(backup.path)”.") : ""
                if Task.isCancelled {
                    // Publication succeeded. Source removal has not even started.
                    throw FileOperationError(message: String(localized:
                        "Move cancelled. The source remains at “\(source.path)” and the copy at “\(destination.path)”.") + backupNote)
                }
                do {
                    try tree.checkTree(using: fileManager)
                    try Task.checkCancellation()
                    try entry.check()
                    try fileManager.removeItem(at: source)
                } catch {
                    // Recursive removal is not atomic: some source children may
                    // already be gone. The promoted destination can therefore be
                    // the ONLY complete copy. Keep it and any old-version backup.
                    throw FileOperationError(message: String(localized:
                        "Copy kept at “\(destination.path)”; source cleanup failed: \(error.localizedDescription)") + backupNote)
                }
            }

            if destinationWasBackedUp {
                do {
                    try removeExistingForOverwrite(backup, originalName: existingDestinationName)
                } catch {
                    // The move itself is complete and the old version is still
                    // recoverable as a hidden sibling. Report this accurately;
                    // never roll back a successfully moved source merely because
                    // cleanup/trash is unavailable.
                    throw FileOperationError(message: String(localized:
                        "Moved, but the old version remains alongside it as “\(backup.lastPathComponent)”: \(error.localizedDescription)"))
                }
            }
        } catch {
            if !promoted {
                let recoveryNotes = restoreFailedMove(
                    source: source, sourceName: sourceName,
                    destination: destination, destinationName: existingDestinationName,
                    temp: temp, backup: backup,
                    sourceWasRenamedToTemp: sourceWasRenamedToTemp,
                    destinationWasBackedUp: destinationWasBackedUp)
                if !recoveryNotes.isEmpty {
                    throw FileOperationError(message:
                        error.localizedDescription + "\n" + recoveryNotes.joined(separator: "\n"))
                }
            }
            throw error
        }
    }
}
