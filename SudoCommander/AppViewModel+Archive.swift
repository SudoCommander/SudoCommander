// Archive pack/unpack (zip/tar) incl. copy-out-of-archive staging,
// split out of AppViewModel.swift (file split).
import Foundation
import AppKit

extension AppViewModel {
    // MARK: - Archive: pack, extract, copy out (local folders only)

    /// Packs the selected items into a ZIP archive in the opposite panel's folder (Norton style).
    ///
    /// Asks for the archive name. Local folders only; all items must come
    /// from one folder.
    func packSelected() {
        let source = activePanel
        let dest = inactivePanel
        let items = source.selectedOrCursorItems.filter { !$0.isParentEntry }
        guard !items.isEmpty else { statusMessage = String(localized: "Nothing selected to compress"); return }
        guard !refuseWhileFileOperationActive() else { return }
        guard source.currentURL.isFileURL, dest.currentURL.isFileURL, items.allSatisfy({ $0.url.isFileURL }) else {
            statusMessage = String(localized: "Compress is currently only available for local folders")
            return
        }
        // Refuse items from several folders (e.g. recursive search hits)
        // before the name prompt; `ArchiveService.pack` rejects them as well.
        let parents = Set(items.map { $0.url.deletingLastPathComponent().standardizedFileURL.path })
        guard parents.count == 1 else {
            statusMessage = String(localized: "Compress: please select items from ONE folder only (no search results)")
            return
        }
        let defaultName = items.count == 1
            ? items[0].url.deletingPathExtension().lastPathComponent + ".zip"
            : source.currentURL.lastPathComponent + ".zip"
        let urls = items.map(\.url)
        // Snapshot the destination folder BEFORE the async prompt so switching
        // or navigating the opposite panel cannot redirect the output.
        let destDir = dest.currentURL
        // prompt() is async (sheet) -> run it in a @MainActor task.
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let entered = await self.prompt(
                title: String(localized: "Compress (ZIP)"),
                message: String(localized: "Archive name (created in the other panel):"),
                defaultValue: defaultName)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !entered.isEmpty else { return }
            guard let finalName = Self.validatedArchiveFileName(entered) else {
                self.showError(FileOperationError(message: String(localized: "Invalid destination name: “\(entered)”")))
                return
            }
            let destFolder = destDir.lastPathComponent
            let target: URL
            do { target = try Self.freeLocalURL(dir: destDir, name: finalName) } catch { self.showError(error); return }
            let targetName = target.lastPathComponent
            self.runAsyncOperation(
                kind: .compress,
                destinationName: destFolder,
                operation: { progress in
                    await progress(OperationProgress(currentItem: 1, totalItems: 1,
                        itemName: target.lastPathComponent, bytesDone: 0, bytesTotal: nil))
                    try await ArchiveService.pack(items: urls, to: target)
                    return urls.count
                },
                successMessage: { String(localized: "\($0) items compressed → \(targetName)") },
                completion: { [weak self] in
                    self?.reloadPanels(showing: destDir, focusURL: target)
                }
            )
        }
    }

    /// Validates and normalizes a user-entered ZIP archive name as a safe single file name.
    ///
    /// Rejects path separators, NUL bytes, `.`/`..`, names that leave an empty stem
    /// (such as `.zip`), and names exceeding 255 UTF-8 bytes (`NAME_MAX`).
    static func validatedArchiveFileName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\0"),
              trimmed != ".",
              trimmed != ".." else { return nil }
        let finalName = trimmed.lowercased().hasSuffix(".zip") ? trimmed : trimmed + ".zip"
        let stem = String(finalName.dropLast(4))
        guard !stem.isEmpty, stem != ".", stem != "..", finalName.utf8.count <= 255 else { return nil }
        return finalName
    }

    /// Extracts the selected (or cursor) archive into the opposite panel's folder.
    ///
    /// A `.gz` yields a single file. Any other archive unpacks into a new
    /// folder named after it; an archive with a single root folder yields that
    /// folder instead. Local folders only.
    func extractCursorArchive() {
        let source = activePanel
        let dest = inactivePanel
        let candidate = source.selectedOrCursorItems.first { !$0.isParentEntry && !$0.isDirectoryLike }
            ?? source.cursorItem
        guard let item = candidate, !item.isParentEntry, !item.isDirectoryLike else {
            statusMessage = String(localized: "No archive under the cursor")
            return
        }
        guard item.url.isFileURL, dest.currentURL.isFileURL else {
            statusMessage = String(localized: "Extract is currently only available for local folders")
            return
        }
        guard ArchiveService.isSupported(item.url) else {
            statusMessage = String(localized: "Unsupported archive: \(item.displayName) (zip/tar/tgz/tbz/txz/gz)")
            return
        }
        let destDir: URL
        do {
            destDir = try Self.freeLocalURL(dir: dest.currentURL, name: ArchiveNaming.baseName(item.url))
        } catch { showError(error); return }
        let isSingleFile = ArchiveService.kind(for: item.url) == .gz
        let archiveURL = item.url
        let originDest = dest.currentURL
        let result = ExtractionResult(url: destDir)
        runAsyncOperation(
            kind: .extract,
            destinationName: dest.currentURL.lastPathComponent,
            operation: { progress in
                await progress(OperationProgress(currentItem: 1, totalItems: 1,
                    itemName: archiveURL.lastPathComponent, bytesDone: 0, bytesTotal: nil))
                try await ArchiveService.extract(archive: archiveURL, to: destDir)
                if !isSingleFile {
                    result.url = try ArchiveService.liftingSingleRootFolder(of: destDir)
                }
                return 1
            },
            successMessage: { _ in
                isSingleFile ? String(localized: "Extracted → \(result.url.lastPathComponent)")
                             : String(localized: "Extracted → \(result.url.lastPathComponent)/")
            },
            completion: { [weak self] in
                self?.reloadPanels(showing: originDest, focusURL: result.url)
            }
        )
    }

    /// Copies the selected archive entries out (F5 inside an archive).
    ///
    /// The whole archive is extracted into a temporary folder. Then only the
    /// selected entries move into the folder chosen in the copy dialog
    /// (default: the opposite panel's folder).
    func copyOutOfArchive() {
        let source = activePanel
        let dest = inactivePanel
        let actionable = source.selectedOrCursorItems.filter { !$0.isParentEntry }
        guard !actionable.isEmpty else { statusMessage = String(localized: "Nothing selected"); return }
        guard !refuseWhileFileOperationActive() else { return }
        guard !dest.isRemote, !dest.isInArchive else {
            statusMessage = String(localized: "From an archive, only copy into a local folder")
            return
        }
        guard let archiveURL = ArchiveLocation.fileURL(for: source.currentURL) else { return }
        // (internal path, base name) per selection.
        let picks: [(path: String, name: String)] = actionable.map {
            (ArchiveLocation.internalPath(for: $0.url), $0.name)
        }
        let isSingle = actionable.count == 1
        let originalName = actionable.first?.name
        // Same editable destination-path dialog as regular F5 copy.
        // prompt() is async (sheet) -> run inside a @MainActor task.
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let target = await self.askCopyMoveDestination(
                isMove: false, items: actionable, defaultDir: dest.currentURL) else { return }
            let destDir = target.directory
            // With exactly ONE object the dialog may rename.
            let renameTo: String? = (isSingle && target.singleName != originalName) ? target.singleName : nil
            self.runAsyncOperation(
                kind: .extract,
                destinationName: destDir.lastPathComponent,
                operation: { progress in
                    await progress(OperationProgress(currentItem: 1, totalItems: 1,
                        itemName: archiveURL.lastPathComponent, bytesDone: 0, bytesTotal: nil))
                    let extractionTask = Task.detached(priority: .utility) {
                        // Safe: unpack the whole archive into temp (tools strip
                        // "../"/absolute paths), then move only the selection into the
                        // destination via FileManager with a containment check.
                        let staging = FileManager.default.temporaryDirectory
                            .appendingPathComponent("SudoCommander-Extract-\(UUID().uuidString)", isDirectory: true)
                        // Entries land under their listed paths, a .gz's file too
                        // (`extract(archive:to:)` would write that file as the
                        // destination itself).
                        try await ArchiveService.extractListedEntries(of: archiveURL, into: staging)
                        defer { try? FileManager.default.removeItem(at: staging) }
                        var count = 0
                        var missing: [String] = []
                        for pick in picks {
                            try Task.checkCancellation()
                            // A pick missing from the extracted tree is reported,
                            // not skipped silently; otherwise the status line
                            // would only say "0 items copied".
                            guard let from = try ArchiveService.extractedItem(relativePath: pick.path, in: staging) else {
                                missing.append(pick.name)
                                continue
                            }
                            let targetName = renameTo ?? pick.name
                            let dst = try AppViewModel.freeLocalURL(dir: destDir, name: targetName)
                            try FileManager.default.moveItem(at: from, to: dst)
                            count += 1
                        }
                        if !missing.isEmpty {
                            throw FileOperationBatchError(
                                action: String(localized: "Copy from archive"),
                                succeededCount: count,
                                failures: missing.map { "\($0): \(String(localized: "not found in the extracted archive"))" })
                        }
                        return count
                    }
                    return try await withTaskCancellationHandler {
                        try await extractionTask.value
                    } onCancel: {
                        extractionTask.cancel()
                    }
                },
                successMessage: { String(localized: "\($0) items copied from archive") + (target.createdFolderNote ?? "") },
                completion: {
                    // The destination can be any folder (even one not currently shown)
                    // -> reload panels that show it.
                    for panel in [self.left, self.right]
                    where panel.currentURL.standardizedFileURL.path == destDir.standardizedFileURL.path {
                        panel.reload()
                    }
                }
            )
        }
    }

    /// Returns a free local URL for `name` in `dir`, appending " 2", " 3" … before the extension if needed.
    ///
    /// `nonisolated static`, so the off-main extraction (`Task.detached`) can
    /// use it. It uses no instance state, but it checks the file system.
    nonisolated static func freeLocalURL(dir: URL, name: String) throws -> URL {
        try FileOperationService().nonConflictingURL(for: dir.appendingPathComponent(name))
    }
}

/// Where an extraction ended up; set by the operation, read by its messages.
///
/// `@unchecked Sendable`: the operation writes it before it returns, and the
/// success message and the completion read it only afterwards.
final class ExtractionResult: @unchecked Sendable {
    var url: URL
    init(url: URL) { self.url = url }
}
