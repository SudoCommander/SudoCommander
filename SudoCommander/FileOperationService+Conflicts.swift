// Conflict resolution, publishing of staged copies, replacement of an
// existing destination (backup-swap) and removal of the old version;
// split out of FileOperationService.swift (file split).
import Foundation

extension FileOperationService {
    // MARK: - Conflict resolution

    /// Central decision point for name conflicts.
    ///
    /// Behavior:
    /// - If `proposed` doesn't exist yet → return `proposed` without a
    ///   resolver call (no conflict).
    /// - If `proposed` is the source itself → skip the item and count it for
    ///   the status line.
    /// - Otherwise, if `batchPolicy` is already locked (the "Apply to all
    ///   further conflicts" checkbox) → apply that policy without calling the
    ///   resolver again.
    /// - Otherwise call the resolver (main actor); its answer may lock
    ///   `batchPolicy`.
    /// - Without a resolver (tests) → the non-destructive `.rename`.
    ///
    /// - Parameters:
    ///   - source: The item to be copied/moved.
    ///   - proposed: The intended destination.
    ///   - resolver: Optional UI hook that decides the conflict.
    ///   - batchPolicy: The resolution locked by "Apply to all"; read and updated
    ///     across the items of one batch.
    /// - Returns: The final destination and whether an existing entry must be
    ///   replaced, or `nil` to skip the item (`.skip`, or source and destination
    ///   are the same file).
    /// - Throws: `CancellationError` when the resolver returns `nil` (the user wants
    ///   to abort the whole operation); ``FileOperationError`` from `.rename` if no
    ///   free name is found.
    /// Scoped "Apply to all further conflicts" choices for one batch.
    ///
    /// Folder-onto-folder "Merge" and file "Overwrite" share `.overwrite`, so
    /// locking "Merge" for all conflicts must apply only to further folder merges
    /// and never silently overwrite subsequent top-level files. Non-destructive
    /// `.skip` and `.rename` choices apply to both categories.
    struct ConflictBatchPolicy {
        var folderMerge: FileOperationConflictResolution?
        var fileConflict: FileOperationConflictResolution?

        func locked(forFolderMerge isFolderMerge: Bool, fileOntoDir: Bool) -> FileOperationConflictResolution? {
            if isFolderMerge { return folderMerge }
            if fileOntoDir {
                return fileConflict == .overwrite ? nil : fileConflict
            }
            return fileConflict
        }

        mutating func apply(_ resolution: FileOperationConflictResolution, forFolderMerge isFolderMerge: Bool) {
            switch resolution {
            case .overwrite:
                if isFolderMerge { folderMerge = .overwrite } else { fileConflict = .overwrite }
            case .skip, .rename:
                folderMerge = resolution
                fileConflict = resolution
            }
        }
    }

    func resolveConflict(
        source: URL,
        proposed: URL,
        resolver: ConflictResolver?,
        batchPolicy: inout ConflictBatchPolicy
    ) async throws -> ConflictOutcome? {
        guard itemExists(at: proposed) else {
            return ConflictOutcome(destination: proposed, removeExisting: false)
        }
        // Same file (e.g. copy/move within one folder, or a hard link or
        // symlink to the source elsewhere): copying a file onto itself is a
        // no-op. Skip it instead of starting a doomed temp copy. copy(items:)
        // and move(items:) report a same-folder request in their preflight,
        // before it reaches here. The status line names the skip.
        if isSameFile(source, proposed) {
            noteSameFileSkipped()
            return nil
        }

        let srcKind = entryKind(at: source)
        let dstKind = entryKind(at: proposed)
        let isFolderMerge = srcKind == .directory && dstKind == .directory
        let fileOntoDir = srcKind != .directory && dstKind == .directory

        let resolution: FileOperationConflictResolution
        if let locked = batchPolicy.locked(forFolderMerge: isFolderMerge, fileOntoDir: fileOntoDir) {
            resolution = locked
        } else if let resolver {
            guard let decision = await resolver(source, proposed) else {
                // User clicked "Cancel" — stop the whole operation.
                throw CancellationError()
            }
            resolution = decision.resolution
            if decision.applyToAll {
                batchPolicy.apply(decision.resolution, forFolderMerge: isFolderMerge)
            }
        } else {
            // No resolver (tests only): the non-destructive default.
            resolution = .rename
        }

        switch resolution {
        case .overwrite:
            // Do NOT delete here. The caller replaces the existing entry only
            // once the new object is ready (promoteReplacingExisting,
            // performTransactionalMove). A failed copy thus leaves the original
            // untouched, which matters where removal is final (no Trash).
            return ConflictOutcome(destination: proposed, removeExisting: true)
        case .skip:
            return nil
        case .rename:
            return ConflictOutcome(destination: try nonConflictingURL(for: proposed),
                                   removeExisting: false)
        }
    }

    /// Result of the conflict resolution.
    ///
    /// The final destination URL, and whether an existing destination must be
    /// replaced (only on `.overwrite`). The caller replaces it in its write
    /// step, after the copy.
    struct ConflictOutcome {
        let destination: URL
        let removeExisting: Bool
    }

    /// Whether the volume of `url` has a Trash.
    ///
    /// Network drives (SMB/AFP) usually have none. A local volume has one, even
    /// before its first Trash folder exists (``TrashAvailability``). Permanent
    /// deletion uses the same rule, so both paths decide alike.
    private func volumeHasTrash(for url: URL) -> Bool {
        TrashAvailability.volumeHasTrash(for: url, fileManager: fileManager)
    }

    /// Renames the staged copy `temp` to `name` in `parent`, never replacing an entry.
    ///
    /// The copy inherited its source's lock and the ACL's delete denials. They
    /// are lifted for the rename and put back on the published entry
    /// (``POSIXFileSystem/publishStaged(_:in:as:rename:)``), so the copy keeps
    /// them, as in the Finder. If putting them back fails, the copy is kept and
    /// its path goes into ``skippedEntryNotes``. Only for the engine's own staged
    /// copies, never for an entry of the user.
    ///
    /// - Parameters:
    ///   - temp: The staged copy.
    ///   - parent: The folder to publish into (the folder of `temp`).
    ///   - name: The final name with its own bytes.
    /// - Throws: The error of `renameEntry` (``POSIXFileSystemError`` in production);
    ///   the staged copy keeps its protection then.
    func publishStaged(_ temp: URL, in parent: URL, as name: String) throws {
        let restored = try POSIXFileSystem.publishStaged(temp, in: parent, as: name, rename: renameEntry)
        if !restored {
            noteUnrestoredLock(parent.appendingPathComponent(name).path)
        }
    }

    /// How many free names "keep both" tries before it gives up (see `publishMergeChild`).
    static let keepBothAttempts = 100

    /// Publishes a merge's staged copy of one child, in place of `destination` or under a free name next to it.
    ///
    /// "Keep both" is the Rename answer (`.rename`) to the question about a newer
    /// destination file: the copy goes under a free name, the newer file stays.
    /// The free name is chosen before the copy, so another program may take it
    /// while the copy runs. "Keep both" therefore publishes exclusively and never
    /// replaces a name taken meanwhile; it moves on to the next free name (at
    /// most ``keepBothAttempts`` names). The name takes the Unicode form of the
    /// source's stored name; the URL's own component is decomposed.
    ///
    /// - Parameters:
    ///   - temp: The staged copy.
    ///   - destination: The destination entry of the same name.
    ///   - name: The source's stored name.
    ///   - keepBothName: The free name chosen for "keep both"; `nil` replaces
    ///     `destination` (``promoteReplacingExisting(temp:to:as:names:)``).
    ///   - names: Stored names of the operation, read once per folder.
    /// - Throws: The errors of ``promoteReplacingExisting(temp:to:as:names:)``; for
    ///   "keep both" the error of the last rename, or ``FileOperationError`` if no
    ///   free name is left.
    func publishMergeChild(_ temp: URL, to destination: URL, as name: String, keepingBothAs keepBothName: URL?,
                           names: StoredNameCache) throws {
        guard var target = keepBothName else {
            try promoteReplacingExisting(temp: temp, to: destination, as: name, names: names)
            return
        }
        for attempt in 1... {
            do {
                try publishStaged(temp, in: target.deletingLastPathComponent(),
                                  as: POSIXFileSystem.name(target.lastPathComponent, like: name))
                return
            } catch let error as POSIXFileSystemError where error.code == EEXIST && attempt < Self.keepBothAttempts {
                // Taken since it was chosen: never replace it, probe again.
                target = try nonConflictingURL(for: destination)
            }
        }
    }

    /// Promotes a fully written temp sibling to its final name, replacing an existing destination.
    ///
    /// Backup-swap: the old version is renamed aside to a hidden backup sibling,
    /// the copy is published, and only then is the old version trashed or
    /// removed. Each version exists at every moment, at the destination or under
    /// the backup name; the destination path itself is briefly empty.
    /// `performTransactionalMove` works the same way. A failed publish renames
    /// the backup back; if that fails too, the old version stays under the
    /// backup name, and the error names it. A failed cleanup keeps the
    /// copy in place and throws an error that names the backup, so the item
    /// counts as failed. A lock the staged copy carries stays on it
    /// (``publishStaged(_:in:as:)``).
    ///
    /// - Parameters:
    ///   - temp: The completely written temp sibling.
    ///   - finalDst: The final destination path.
    ///   - name: The final name with its own bytes (the source entry's Unicode
    ///     form); `nil` uses the URL's last component.
    ///   - names: Stored names of the operation, read once per folder.
    /// - Throws: `CancellationError` if the task is already cancelled;
    ///   ``FileOperationError`` if a folder appeared at `finalDst` (folder protection),
    ///   the old version could not be removed after a successful promote, or the
    ///   publish failed and the old version could not get its name back. Errors
    ///   of the renames are rethrown: `FileManager` errors from moving the old
    ///   version aside, ``POSIXFileSystemError`` from publishing the copy.
    func promoteReplacingExisting(temp: URL, to finalDst: URL, as name: String? = nil,
                                  names: StoredNameCache = StoredNameCache()) throws {
        try Task.checkCancellation()
        let parent = finalDst.deletingLastPathComponent()
        let finalName = name ?? finalDst.lastPathComponent
        guard itemExists(at: finalDst) else {
            try publishStaged(temp, in: parent, as: finalName)
            return
        }
        let backup = finalDst.deletingLastPathComponent()
            .appendingPathComponent(Self.temporarySiblingName(for: finalDst.lastPathComponent))
        // The old entry comes back under its own stored name if the promote fails.
        let existingName = try moveExistingAsideForReplacement(finalDst, to: backup, names: names)
        do {
            try publishStaged(temp, in: parent, as: finalName)
        } catch let publishError {
            do {
                try renameEntry(backup, parent, existingName, false)
            } catch {
                // Neither published nor rolled back: the old version exists
                // only under the hidden backup name.
                throw FileOperationError(message: publishError.localizedDescription + "\n"
                    + String(localized: "The old destination is preserved at “\(backup.path)”."))
            }
            throw publishError
        }
        do {
            try removeExistingForOverwrite(backup, originalName: existingName)
        } catch {
            throw FileOperationError(message: String(localized:
                "Copied, but the old version remains alongside it as “\(backup.lastPathComponent)”: \(error.localizedDescription)"))
        }
    }

    /// Renames the destination aside before a replacement and then checks what was actually moved.
    ///
    /// Callers route existing folders to a merge; a folder
    /// found here appeared after conflict resolution (e.g. during a long copy)
    /// and is put back instead of being trashed or deleted (METHODOLOGY §8.1).
    /// Checking the renamed entry leaves no check-then-rename window.
    ///
    /// - Parameters:
    ///   - destination: The existing entry to move aside.
    ///   - backup: The backup sibling path.
    ///   - names: Stored names of the operation, read once per folder.
    /// - Returns: The entry's stored name at the moment it was moved aside — the
    ///   name a rollback restores it under.
    /// - Throws: ``FileOperationError`` if the moved entry is a folder (it is put back,
    ///   or its preserved backup path is named if that fails); errors from the
    ///   initial `FileManager` rename are rethrown.
    @discardableResult
    func moveExistingAsideForReplacement(_ destination: URL, to backup: URL,
                                         names: StoredNameCache = StoredNameCache()) throws -> String {
        // Ignoring case: the destination path carries the source's spelling, the
        // entry it opens may be spelled differently ("Foo.txt" opens "foo.txt").
        let existingName = names.storedNameIgnoringCase(of: destination)
        try fileManager.moveItem(at: destination, to: backup)
        guard entryKind(at: backup) == .directory else { return existingName }
        do {
            try renameEntry(backup, destination.deletingLastPathComponent(), existingName, false)
        } catch {
            throw FileOperationError(message: String(localized:
                "An existing folder is not replaced (folder protection). It is preserved as “\(backup.path)”."))
        }
        throw FileOperationError(message: String(localized: "An existing folder is not replaced (folder protection)"))
    }

    /// Removes the existing destination of an overwrite, via the Trash where available.
    ///
    /// On a volume with a Trash the entry goes there, so it can be recovered.
    /// On a volume without one (network drives) it is removed permanently
    /// (`removeItem`): there, an overwrite cannot be undone anyway, and the
    /// conflict dialog warns about it.
    ///
    /// If `trashItem` fails on a volume with a Trash, every error propagates,
    /// `featureUnsupported` included. The conflict dialog promised the Trash there
    /// and showed no "gone FOR GOOD" warning, so a permanent removal would lack
    /// the confirmation METHODOLOGY §8.4 asks for. The caller keeps the old
    /// version as a hidden sibling and names it.
    ///
    /// - Parameters:
    ///   - url: The entry to remove — usually the hidden backup sibling of a replacement.
    ///   - originalName: The name the entry had before it was set aside; the
    ///     Trash entry carries it (``trashUnderOriginalName(_:originalName:fileManager:rename:trash:)``).
    ///     `nil` keeps the entry's own name.
    /// - Throws: Errors from `FileManager.trashItem` or `FileManager.removeItem`;
    ///   a ``FileOperationError`` that names where the entry is kept if the Trash
    ///   refused it and it could not be moved back.
    func removeExistingForOverwrite(_ url: URL, originalName: String? = nil) throws {
        if volumeHasTrash(for: url) {
            try Self.trashUnderOriginalName(url, originalName: originalName ?? url.lastPathComponent,
                                            fileManager: fileManager, rename: renameEntry) { item in
                var resultingURL: NSURL?
                try fileManager.trashItem(at: item, resultingItemURL: &resultingURL)
            }
            return
        }
        try fileManager.removeItem(at: url)
    }

    /// Moves `item` to the Trash under `originalName` instead of its own name.
    ///
    /// A replaced entry is first set aside under a hidden sibling name
    /// (backup-swap). Trashed under that name, the Finder hides it in the Trash
    /// and "Put Back" would restore the hidden name. The entry is therefore
    /// renamed to `originalName` inside a private, empty folder next to it —
    /// same volume, an atomic rename — and trashed from there; the folder is
    /// removed afterwards. Used by copy, merge, move and the sync.
    ///
    /// If the folder or the rename cannot be made, the entry is trashed under
    /// its own name. If the Trash refuses, the entry goes back to its old path,
    /// so the caller's message names a file that exists.
    ///
    /// - Parameters:
    ///   - item: The entry to trash.
    ///   - originalName: The name for the Trash entry, with its own bytes.
    ///   - fileManager: Creates the private folder.
    ///   - rename: Renames with the name's own bytes (``EntryRenamer``).
    ///   - trash: Moves an entry to the Trash.
    /// - Throws: The error of `trash`; if the entry could not be moved back
    ///   either, a ``FileOperationError`` that also names where it is kept.
    static func trashUnderOriginalName(_ item: URL, originalName: String, fileManager: FileManager,
                                       rename: EntryRenamer, trash: (URL) throws -> Void) throws {
        let parent = item.deletingLastPathComponent()
        guard originalName != item.lastPathComponent else {
            try trash(item)
            return
        }
        let staging = parent.appendingPathComponent(".sudocommander-trash-\(UUID().uuidString)")
        guard (try? fileManager.createDirectory(at: staging, withIntermediateDirectories: false)) != nil else {
            try trash(item)
            return
        }
        // rmdir, never a recursive removal: on a failure the folder still holds the entry.
        defer { rmdir(staging.path) }
        do {
            try rename(item, staging, originalName, false)
        } catch {
            try trash(item)
            return
        }
        let named = staging.appendingPathComponent(originalName)
        do {
            try trash(named)
        } catch let trashError {
            do {
                try rename(named, parent, item.lastPathComponent, false)
            } catch {
                throw FileOperationError(message: trashError.localizedDescription + "\n"
                    + String(localized: "The old destination is preserved at “\(named.path)”."))
            }
            throw trashError
        }
    }
}
