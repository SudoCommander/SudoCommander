// Copy loop with recursive byte progress, chunked I/O, clone fast path
// and byte pre-walk, split out of FileOperationService.swift (file
// split). Darwin: copyfile()/COPYFILE_* metadata fixup.
import Foundation
import Darwin

extension FileOperationService {
    // MARK: - Copy loop with recursive byte progress

    /// Progress callback of the copy engine.
    ///
    /// `bytesDelta` is a running total, not a delta: the bytes copied so far
    /// within the subtree the callback was handed to. Each folder level adds the
    /// bytes of its earlier children; `itemProgress` adds the bytes of the
    /// batch's earlier items. `displayPath` is the relative path of the current
    /// file (e.g. "SudoCommander/Tests/foo.swift") for the progress banner.
    typealias FileLevelProgress = (_ bytesDelta: Int64, _ displayPath: String) async -> Void

    /// Generic copy loop behind every copy and duplicate entry point.
    ///
    /// A recursive pre-walk sums the sizes of all regular files in the sources.
    /// The loop then hands each top-level source to `performCopy`, which copies
    /// folders recursively (a clone or chunked I/O per file). Each item is
    /// written to a temp sibling and promoted atomically. An overwrite onto an
    /// existing folder merges via `mergeCopy`.
    ///
    /// - Parameters:
    ///   - sources: The top-level entries captured before any progress or conflict callback.
    ///   - selectionDirectory: The common destination for a multi-selection that keeps its names.
    ///   - destinationFor: Computes the proposed destination for a source and its name.
    ///   - destinationOverride: If set, computes the final destination directly and
    ///     bypasses conflict resolution (duplicate path).
    ///   - preflight: Per-item check that runs before conflict resolution; a thrown
    ///     error marks only that item as failed.
    ///   - actionLabel: Localized operation name for ``FileOperationBatchError``.
    ///   - progress: Optional progress callback with byte progress.
    ///   - conflictResolver: Optional UI hook for name conflicts; `nil` renames non-destructively.
    /// - Returns: The number of items that completed; skipped items are not counted.
    /// - Throws: `CancellationError` if the task is cancelled or the resolver returns
    ///   `nil`; the in-flight temp copy is removed. If staged copies could not be
    ///   removed, or an earlier item keeps an old version under a hidden name, a
    ///   ``FileOperationError`` that names them instead.
    ///   ``FileOperationBatchError`` if at least one item failed.
    func runCopyLoop(
        sources: [TransferSource],
        selectionDirectory: URL? = nil,
        destinationFor: (URL, String) -> URL,
        destinationOverride: ((URL) throws -> URL)? = nil,
        preflight: (URL) throws -> Void,
        actionLabel: String,
        progress: ProgressCallback?,
        conflictResolver: ConflictResolver? = nil
    ) async throws -> Int {
        resetSkippedEntries()
        // Byte total for the progress bar (see totalBytesRecursive).
        let bytesTotal = totalBytesRecursive(sources)
        var bytesDone: Int64 = 0
        var succeededCount = 0
        let blocked = VolumeNameRules.blockedSelection(sources.map(\.name), sources: sources.map(\.url),
                                                      in: selectionDirectory, mayOverwrite: conflictResolver != nil)
        var failures = blocked.failures
        // Batch policy: once the user ticks "Apply to all further conflicts",
        // the chosen resolution applies to further matching conflicts without
        // another resolver call (folder merges stay scoped from file overwrites).
        var batchPolicy = ConflictBatchPolicy()
        let newerFiles = conflictResolver.map { NewerFileGate(resolver: $0) }
        // Stored names once per source folder, not once per item.
        let storedNames = StoredNameCache(listing: storedNameListing)

        for (index, entry) in sources.enumerated() {
            let source = entry.url
            let name = entry.name
            if Task.isCancelled { throw cancellation(of: actionLabel, atItem: index, of: sources.count, failures: failures) }
            if blocked.names.contains(name) { continue }
            let progressItem = index + 1, progressCount = sources.count
            await progress?(OperationProgress(
                currentItem: progressItem,
                totalItems: progressCount,
                itemName: name,
                bytesDone: bytesDone,
                bytesTotal: bytesTotal
            ))
            // Temp-sibling pattern: copy into a hidden sibling in the same
            // folder, then rename it atomically to the final name. On cancel or
            // error the temp copy is removed, so no partial tree remains.
            // Entries are created through POSIXFileSystem with exact name bytes;
            // FileManager would decompose "Ä" to "A" + U+0308.
            let finalDst: URL
            // true: an existing destination is replaced on promote, after the
            // copy (see promoteReplacingExisting). Never delete it beforehand.
            var removeExistingDest = false
            do {
                // Preflight BEFORE conflict resolution: a same-folder check must
                // fire before the user sees an "Overwrite?" dialog. Otherwise the
                // user clicks Overwrite and only then gets the "identical"
                // message. move(items:) checks this before resolveConflict too.
                try entry.check()
                try preflight(source)
                try rejectUnicodeTwin(of: source, names: storedNames)
                // It will not be copied. Do not ask to overwrite an unrelated entry,
                // apply a batch conflict choice or try to publish a nonexistent staged copy.
                if isSpecialFile(at: source) {
                    noteSkippedSpecialFile(name)
                    continue
                }
                if let override = destinationOverride {
                    // Duplicate: the override picks a free "copy" name, so no
                    // resolver call.
                    finalDst = try override(source)
                } else {
                    let proposed = destinationFor(source, name)
                    guard let outcome = try await resolveConflict(
                        source: source,
                        proposed: proposed,
                        resolver: conflictResolver,
                        batchPolicy: &batchPolicy
                    ) else {
                        // nil: the user chose Skip, or the destination is the
                        // source itself. Neither is an error. A Skip is not
                        // reported (the count shows what was copied);
                        // resolveConflict counts the same-file case for the
                        // status line.
                        continue
                    }
                    finalDst = outcome.destination
                    removeExistingDest = outcome.removeExisting
                }
                try entry.check()
            } catch is CancellationError {
                throw cancellation(of: actionLabel, atItem: progressItem, of: progressCount, failures: failures)
            } catch {
                failures.append("\(name): \(error.localizedDescription)")
                continue
            }
            // Folder protection + merge: an overwrite never deletes an existing
            // folder. Folder onto folder merges recursively (see mergeCopy);
            // file onto folder is refused. Only file onto file and folder onto
            // file take the replace path below; the replaced file goes to the
            // Trash where the volume has one.
            if removeExistingDest, entryKind(at: finalDst) == .directory {
                if entryKind(at: source) != .directory {
                    failures.append(String(localized: "\(name): an existing folder is not replaced by a file (folder protection)"))
                    continue
                }
                let startedBytes = bytesDone
                do {
                    let merged = try await mergeCopy(
                        from: source,
                        into: finalDst,
                        relativeDisplayPath: name,
                        names: storedNames,
                        newerFiles: newerFiles, expected: entry,
                        perFileProgress: itemProgress(progress, item: progressItem, of: progressCount,
                                                      startedBytes: startedBytes, bytesTotal: bytesTotal)
                    )
                    bytesDone += merged.bytesProcessed
                    if merged.failures.isEmpty {
                        succeededCount += 1
                    } else {
                        failures.append(contentsOf: merged.failures)
                    }
                } catch is CancellationError {
                    throw cancellation(of: actionLabel, atItem: progressItem, of: progressCount, failures: failures)
                } catch {
                    failures.append("\(name): \(error.localizedDescription)")
                }
                continue
            }
            let tempDst = finalDst.deletingLastPathComponent()
                .appendingPathComponent(Self.temporarySiblingName(for: finalDst.lastPathComponent))
            let startedBytes = bytesDone
            do {
                let copiedBytes = try await performCopy(
                    from: source,
                    to: tempDst,
                    relativeDisplayPath: name, expected: entry,
                    perFileProgress: itemProgress(progress, item: progressItem, of: progressCount,
                                                  startedBytes: startedBytes, bytesTotal: bytesTotal)
                )
                // The copy is complete; only now is an existing destination
                // replaced (backup-swap, see promoteReplacingExisting).
                // The final name takes the source's own Unicode form
                // ("Ä copy.txt" stays precomposed like "Ä.txt").
                let finalName = POSIXFileSystem.name(finalDst.lastPathComponent,
                                                     like: storedNames.storedName(of: source))
                try entry.check()
                if removeExistingDest {
                    try promoteReplacingExisting(temp: tempDst, to: finalDst, as: finalName, names: storedNames)
                } else {
                    // Atomic promote: temp → final. If that fails (e.g.
                    // a race on finalDst), we clean up temp in the catch.
                    try publishStaged(tempDst, in: finalDst.deletingLastPathComponent(), as: finalName)
                }
                bytesDone += copiedBytes
                succeededCount += 1
            } catch is CancellationError {
                removeStagedCopy(tempDst)
                throw cancellation(of: actionLabel, atItem: progressItem, of: progressCount, failures: failures)
            } catch {
                removeStagedCopy(tempDst)
                failures.append("\(name): \(error.localizedDescription)")
            }
        }

        if !failures.isEmpty {
            throw FileOperationBatchError(action: actionLabel, succeededCount: succeededCount,
                                          failures: failures, warnings: skippedEntryNotes)
        }
        return succeededCount
    }

    /// Removes a staged copy that was not published.
    ///
    /// Pass only staged copies. The guard skips any name without
    /// ``stagingNamePrefix``, but backup siblings, which hold the user's old
    /// version, carry the same prefix. `removeItem` neither unlocks nor changes
    /// permissions, so a staged copy of a read-only (0555) folder or of a locked
    /// entry would stay behind unseen. If the first removal fails, those blocks
    /// are lifted and the removal is retried. What still remains is recorded in
    /// ``stagingLeftovers``, which the operation reports.
    ///
    /// - Parameter staged: The staged copy.
    /// - Returns: `nil` when nothing remains; otherwise the line that names what remains.
    @discardableResult
    func removeStagedCopy(_ staged: URL) -> String? {
        guard staged.lastPathComponent.hasPrefix(Self.stagingNamePrefix), !POSIXFileSystem.isConfirmedAbsent(staged) else { return nil }
        if (try? fileManager.removeItem(at: staged)) != nil { return nil }
        POSIXFileSystem.makeRemovable(staged)
        do {
            try fileManager.removeItem(at: staged)
            return nil
        } catch {
            guard !POSIXFileSystem.isConfirmedAbsent(staged) else { return nil }
            let line = String(localized:
                "An incomplete copy could not be removed and remains as “\(staged.path)”: \(error.localizedDescription)")
            noteStagingLeftover(line)
            return line
        }
    }

    /// The error a cancelled copy or move ends with.
    ///
    /// `CancellationError`, unless the operation left hidden entries behind:
    /// staged copies that could not be removed, or an old version or a moved
    /// original that an earlier, failed item keeps under a hidden name. Then an
    /// error that names them (cancellation message plus one line each), so a
    /// cancel does not drop them unseen. Other failures of earlier items are not
    /// repeated: those items stayed where they were.
    ///
    /// - Parameters:
    ///   - action: Localized operation name, as for ``FileOperationBatchError``.
    ///   - item: The number of the item the operation was at.
    ///   - count: The number of items.
    ///   - failures: The failure lines collected so far.
    func cancellation(of action: String, atItem item: Int, of count: Int, failures: [String] = []) -> Error {
        // The lines of finished items, then those a merge collected before the
        // cancel reached it (they never became a failure of their item).
        var kept = failures.filter(FileOperationBatchError.namesKeptEntry)
        for line in keptEntryLines where !kept.contains(where: { $0.contains(line) }) { kept.append(line) }
        let leftovers = stagingLeftovers.filter { leftover in !kept.contains { $0.contains(leftover) } }
        guard !kept.isEmpty || !leftovers.isEmpty else { return CancellationError() }
        let heading = OperationProgress.cancellationMessage(for: action, current: item, total: count)
        return FileOperationError(message: ([heading] + kept + leftovers).joined(separator: "\n"))
    }

    /// Whether `copyfile` copied permissions, dates, the ACL and extended attributes from `source` onto `destination`.
    ///
    /// The default of ``copyMetadata``: `COPYFILE_METADATA` is ACL, stat and
    /// extended attributes, without the data.
    static func copyAllMetadata(from source: String, to destination: String) -> Bool {
        copyfile(source, destination, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0
    }

    /// The error for an entry whose folder stores its name in two Unicode forms (``StoredNameListing``).
    ///
    /// The engine addresses an entry by name and cannot tell such twins apart:
    /// both would get one destination name, and one would be written into the
    /// other. The operation therefore refuses them before it touches anything.
    static func unicodeTwinError(name: String, folder: URL) -> FileOperationError {
        // swiftlint:disable:next line_length
        FileOperationError(message: String(localized: "“\(folder.lastPathComponent)” holds “\(name)” twice, in two Unicode spellings. The two cannot be told apart safely: rename one of them first."))
    }

    /// Refuses a source whose own folder holds its name in two Unicode forms.
    ///
    /// - Throws: ``FileOperationError`` (``unicodeTwinError(name:folder:)``).
    func rejectUnicodeTwin(of source: URL, names: StoredNameCache) throws {
        if names.hasUnicodeTwin(source) {
            throw Self.unicodeTwinError(name: source.lastPathComponent, folder: source.deletingLastPathComponent())
        }
    }

    /// The stored names of the entries of `folder`, read before its content is copied or moved.
    ///
    /// - Throws: ``FileOperationError`` (``unicodeTwinError(name:folder:)``) if the
    ///   folder holds a name in two Unicode forms.
    func storedChildNames(of folder: URL) throws -> [String: String] {
        let listing = storedNameListing(folder)
        if let twin = listing.twins.sorted().first {
            throw Self.unicodeTwinError(name: twin, folder: folder)
        }
        return listing.names
    }

    /// Progress relay for one item of a batch: the bytes copied within the item,
    /// on top of the bytes the batch had done when the item started.
    private func itemProgress(_ progress: ProgressCallback?, item: Int, of count: Int,
                              startedBytes: Int64, bytesTotal: Int64) -> FileLevelProgress {
        { delta, displayPath in
            guard let progress else { return }
            await progress(OperationProgress(currentItem: item, totalItems: count, itemName: displayPath,
                                             bytesDone: startedBytes + delta, bytesTotal: bytesTotal))
        }
    }

    /// Returns whether `error` means that `source` vanished.
    ///
    /// That is a "no such file" error while the source entry is indeed gone. A
    /// missing destination parent gives the same error but leaves the source in
    /// place; that case still fails.
    func isVanished(_ source: URL, after error: Error) -> Bool {
        Self.isNoSuchFileError(error) && entryKind(at: source) == .missing
    }

    /// Copies a URL from the source to the destination, recursing into directories.
    ///
    /// Three paths:
    /// - Symlink: reproduced as a symlink (the target path is not
    ///   followed). 0 byte contribution to progress.
    /// - Directory: recursive. Create the target folder, iterate the content,
    ///   `performCopy` again per child. `COPYFILE_METADATA` at the end fixes
    ///   directory permissions/times/xattr.
    /// - Regular file: APFS clone when possible, otherwise chunked I/O with
    ///   byte progress (`copyRegularFileWithProgress`).
    ///
    /// A folder that holds a name in two Unicode forms is refused as a whole
    /// (``storedChildNames(of:)``). A file or folder whose metadata
    /// could not be copied completely is recorded via `noteIncompleteMetadata(_:)`.
    ///
    /// Special files (sockets, FIFOs, devices) are skipped and recorded via
    /// `noteSkippedSpecialFile(_:)`. Entries that vanish after their folder was
    /// listed are skipped and recorded via `noteVanishedFile(_:)`. With
    /// `skippingUncopyableEntries` set to `false`, both fail instead.
    ///
    /// - Parameters:
    ///   - src: The source entry.
    ///   - dst: The destination path (normally a fresh temp sibling).
    ///   - relativeDisplayPath: Sub-path shown in the progress banner.
    ///   - skippingUncopyableEntries: `false` turns a special file or a vanished entry into an error
    ///     (cross-volume move, where skipping would lose data).
    ///   - storedName: The name to create at `dst`, with that string's own bytes
    ///     (the source entry's stored form); `nil` uses the URL's last component.
    ///   - expected: The entry captured when its parent directory or selection was listed.
    ///   - perFileProgress: Receives the bytes copied within this subtree so far.
    /// - Returns: The number of bytes copied, accumulated over the whole subtree.
    /// - Throws: `CancellationError` if the task is cancelled; ``FileOperationError``
    ///   if a destination file cannot be created, a source file cannot be read, a
    ///   folder holds a name in two Unicode forms, or a special file is found
    ///   while `skippingUncopyableEntries` is `false`;
    ///   ``POSIXFileSystemError`` if a folder or link cannot be created. Errors from
    ///   `FileManager`, `FileHandle` and resource-value lookups are rethrown. A
    ///   partial destination is not removed.
    func performCopy(
        from src: URL,
        to dst: URL,
        storedName: String? = nil,
        relativeDisplayPath: String,
        skippingUncopyableEntries: Bool = true,
        expected: TransferSource? = nil,
        perFileProgress: @escaping FileLevelProgress
    ) async throws -> Int64 {
        let entry = expected ?? TransferSource(src)
        let info = try entry.check()
        let kind = info.st_mode & S_IFMT
        // The entry is created under `dstName` with that string's own bytes
        // (`storedName`: the source entry's form); `dst` serves the lookups.
        let dstParent = dst.deletingLastPathComponent()
        let dstName = storedName ?? dst.lastPathComponent

        // Symlinks: don't follow, reproduce as a link.
        if kind == S_IFLNK {
            let target = try fileManager.destinationOfSymbolicLink(atPath: src.path)
            try POSIXFileSystem.createSymbolicLink(in: dstParent, name: dstName, destination: target)
            // Keep the link's own times; a new link would show the copy time.
            POSIXFileSystem.copyLinkTimes(from: src.path, to: dst.path)
            return 0
        }

        // Directory: copy recursively.
        if kind == S_IFDIR {
            // Before anything is created: two entries that differ only in their
            // Unicode form would share one destination name.
            let storedChildNames = try storedChildNames(of: src)
            var sum: Int64 = 0
            // No .skipsHiddenFiles — we mirror 1:1 incl. .DS_Store etc.
            let children = try entry.plannedChildren ?? entry.children(
                fileManager.contentsOfDirectory(at: src, includingPropertiesForKeys: nil))
            let conflicts = VolumeNameRules.collisions(children.map(\.name),
                                                      caseSensitive: VolumeNameRules.caseSensitive(at: dstParent))
            if !conflicts.isEmpty {
                throw FileOperationError(message: conflicts.map(VolumeNameRules.collisionMessage).joined(separator: "\n"))
            }
            try POSIXFileSystem.createDirectory(in: dstParent, name: dstName)
            for childEntry in children {
                try Task.checkCancellation()
                let child = childEntry.url
                let childName = storedChildNames[child.lastPathComponent] ?? child.lastPathComponent
                let childDst = dst.appendingPathComponent(childName)
                let childDisplay = "\(relativeDisplayPath)/\(childName)"
                let bytesBefore = sum
                do {
                    sum += try await performCopy(
                        from: child,
                        to: childDst,
                        storedName: childName,
                        relativeDisplayPath: childDisplay,
                        skippingUncopyableEntries: skippingUncopyableEntries, expected: childEntry,
                        perFileProgress: { delta, path in
                            // delta is already cumulative within performCopy
                            // over the current subtree — we forward it,
                            // adding the parent's prior state on top.
                            await perFileProgress(bytesBefore + delta, path)
                        }
                    )
                } catch where skippingUncopyableEntries && isVanished(child, after: error) {
                    // Deleted or renamed by another program after the folder was
                    // listed — e.g. Xcode rewriting `.xcresult` data while a project
                    // folder is copied. Skip it like rsync's "file has vanished"
                    // instead of failing the whole top-level item.
                    try? fileManager.removeItem(at: childDst)
                    noteVanishedFile(childDisplay)
                }
            }
            // Metadata fixup for directory (permissions, mod-times, xattr). A
            // failure is not fatal, but it is reported (see the file copy).
            try entry.check()
            if !copyMetadata(src.path, dst.path) { noteIncompleteMetadata(relativeDisplayPath) }
            return sum
        }

        // Regular file: first try the APFS clone fast path, then chunked I/O.
        if kind == S_IFREG {
            let size = info.st_size
            if allowCloneFastPath, isSameVolume(src: src, dst: dst), tryCloneCopy(src: src, dst: dst, name: dstName) {
                // Clone succeeded (instant, copies no bytes,
                // shares storage via copy-on-write). We still fire
                // a progress event with full bytes-done so the
                // bar moves consistently.
                await perFileProgress(size, relativeDisplayPath)
                try entry.check()
                return size
            }
            return try await copyRegularFileWithProgress(
                from: entry,
                size: size,
                to: dst,
                name: dstName,
                displayPath: relativeDisplayPath,
                progress: perFileProgress
            )
        }

        // Special files (FIFOs, sockets, devices) cannot be copied: a socket is
        // a live IPC endpoint, e.g. git's `.git/fsmonitor--daemon.ipc`. Like
        // rsync and ditto, skip them and report them in the status line and the
        // batch error, instead of failing the whole top-level item.
        guard skippingUncopyableEntries else {
            throw FileOperationError(message: String(localized:
                "Cannot move “\(relativeDisplayPath)” across volumes: special files cannot be copied. The source has been kept."))
        }
        noteSkippedSpecialFile(relativeDisplayPath)
        return 0
    }

    /// The reason a source could not be opened, in the user's words.
    static func readFailureReason(_ error: Error) -> String {
        if let code = (error as? POSIXError)?.code { return POSIXFileSystem.reason(for: code.rawValue) }
        if let cocoa = error as? CocoaError {
            switch cocoa.code {
            case .fileReadNoPermission, .fileWriteNoPermission: return POSIXFileSystem.reason(for: EACCES)
            case .fileNoSuchFile, .fileReadNoSuchFile: return POSIXFileSystem.reason(for: ENOENT)
            default: break
            }
        }
        return error.localizedDescription
    }

    private func copyRegularFileWithProgress(
        from entry: TransferSource,
        size totalBytes: Int64,
        to dst: URL,
        name: String,
        displayPath: String,
        progress: @escaping FileLevelProgress
    ) async throws -> Int64 {
        let src = entry.url
        // Create the empty destination file; the metadata step below sets its
        // permissions. The error names the entry as the user knows it, not the
        // staging name the engine writes under.
        let destinationFolder = dst.deletingLastPathComponent()
        do {
            try POSIXFileSystem.createFile(in: destinationFolder, name: name)
        } catch let error as POSIXFileSystemError {
            throw FileOperationError(message: String(localized:
                "“\(displayPath)” could not be created in “\(destinationFolder.lastPathComponent)”: \(error.reason)"))
        }

        // Chunked read/write. Close `output` explicitly on the happy path so
        // delayed writeback errors (ENOSPC/EIO on NFS/SMB) are never swallowed.
        do {
            let input: FileHandle
            do {
                let descriptor = open(src.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            } catch {
                // Preserve no-such-file errors so `isVanished` recognizes a child
                // that disappeared between listing and opening.
                if Self.isNoSuchFileError(error) { throw error }
                // Foundation's wording speaks of "saving"; the problem is reading the source.
                throw FileOperationError(message: String(localized:
                    "“\(displayPath)” could not be read: \(Self.readFailureReason(error))"))
            }
            defer { try? input.close() }
            try entry.check(descriptor: input.fileDescriptor)
            let output = try FileHandle(forWritingTo: dst)
            var outputClosed = false
            defer { if !outputClosed { try? output.close() } }

            var written: Int64 = 0
            while true {
                try Task.checkCancellation()
                let chunk = try input.read(upToCount: copyChunkSize) ?? Data()
                if chunk.isEmpty { break }
                try output.write(contentsOf: chunk)
                written += Int64(chunk.count)
                await progress(written, displayPath)
            }
            try output.close()
            outputClosed = true
        }
        // ^ FileHandles are closed, the dst file is on disk.

        // Metadata fixup: COPYFILE_METADATA = ACL | STAT | XATTR, no data. It
        // copies permissions, modification and access times, ACLs and extended
        // attributes, including com.apple.quarantine (Gatekeeper). Without it,
        // a chunk-copied file would look locally created and lose its
        // quarantine flag.
        try entry.check()
        if !copyMetadata(src.path, dst.path) {
            // Not fatal: the data is complete. The copy may lack permissions,
            // dates, ACLs and extended attributes (tags, quarantine), and with
            // the copy time as its date the next merge sees a newer destination
            // instead of an unchanged file (ADR 0019). The operation reports it.
            noteIncompleteMetadata(displayPath)
        }

        return totalBytes
    }

    /// Checks whether `src` and the directory of `dst` are on the same volume.
    ///
    /// Used for the APFS clone fast path and the transactional move. The
    /// source entry itself is renamed (a symlink travels, not its target); a destination
    /// directory symlink, on the other hand, is traversed by the real filesystem operation.
    func isSameVolume(src: URL, dst: URL) -> Bool {
        if let volumeComparison { return volumeComparison(src, dst) }
        var source = stat(), parent = stat()
        guard lstat(src.path, &source) == 0, stat(dst.deletingLastPathComponent().path, &parent) == 0,
              (parent.st_mode & S_IFMT) == S_IFDIR else { return false }
        return source.st_dev == parent.st_dev
    }

    /// Attempts an APFS clone via `copyfile(COPYFILE_CLONE_FORCE | …)`.
    ///
    /// `COPYFILE_CLONE_FORCE` fails when the volume does not support clones
    /// (HFS+, FAT32, exFAT); the caller then falls back to chunked I/O. A clone
    /// is instant and copy-on-write, so it takes no extra storage. Metadata
    /// (xattrs, ACL, permissions) is copied along.
    ///
    /// - Returns: Whether the clone was created.
    private func tryCloneCopy(src: URL, dst: URL, name: String) -> Bool {
        let flags = copyfile_flags_t(
            UInt32(COPYFILE_CLONE_FORCE) |
            UInt32(COPYFILE_DATA) |
            UInt32(COPYFILE_METADATA) |
            UInt32(COPYFILE_NOFOLLOW)
        )
        // The clone creates the entry — with the name's own bytes.
        let destinationPath = POSIXFileSystem.path(in: dst.deletingLastPathComponent(), name: name)
        return copyfile(src.path, destinationPath, nil, flags) == 0
    }

    /// Recursive pre-walk: sums the sizes of all regular files in `sources` and their subfolders.
    ///
    /// It always returns a value; it is 0 if the input holds only links and
    /// special files. Deliberately tolerant: an unreadable entry does not fail
    /// the walk, its bytes are just missing from the total. A slightly short
    /// total beats no progress bar. `walkBytes(url:)` checks for cancellation
    /// every 200 entries.
    private func totalBytesRecursive(_ sources: [TransferSource]) -> Int64 {
        var total: Int64 = 0
        for source in sources {
            if Task.isCancelled { return total }
            guard let info = try? source.check() else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFREG: total += info.st_size
            case S_IFDIR: total += walkBytes(url: source.url)
            default: break
            }
        }
        return total
    }

    /// The pre-walk's byte count of one entry.
    ///
    /// A regular file counts its size, a folder the sizes of its regular files,
    /// links and special files count 0. A merge counts a file it does not copy
    /// with the same number, so the totals match.
    func walkBytes(url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey, .isDirectoryKey]) else {
            return 0
        }
        if values.isSymbolicLink == true { return 0 }
        if values.isRegularFile == true {
            return Int64(values.fileSize ?? 0)
        }
        if values.isDirectory == true {
            guard let enumerator = fileManager.enumerator(
                at: url,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey],
                options: []
            ) else {
                return 0
            }
            var sum: Int64 = 0
            var counter = 0
            for case let fileURL as URL in enumerator {
                counter += 1
                if counter % 200 == 0, Task.isCancelled { return sum }
                guard let v = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]) else { continue }
                if v.isSymbolicLink == true { continue }
                if v.isRegularFile == true {
                    sum += Int64(v.fileSize ?? 0)
                }
            }
            return sum
        }
        return 0
    }
}
