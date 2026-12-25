// F5/F6 copy-move pipeline: destination dialog, local execution,
// remote transfers, rename and duplicate,
// split out of AppViewModel.swift (file split).
import Foundation
import AppKit

extension AppViewModel {
    /// Result of the local destination-path dialog.
    struct CopyMoveTarget {
        /// The destination folder.
        let directory: URL
        /// The typed name; set only when exactly one item is copied or moved.
        let singleName: String?
        /// " · folder … created" when the dialog created the folder, for the
        /// success line of the operation that uses this target.
        let createdFolderNote: String?
    }

    /// Truncates a file name for the title bar to a fixed length (with "…"), so the dialog keeps a constant width.
    private static func truncatedForTitle(_ name: String, max: Int = 36) -> String {
        name.count <= max ? name : String(name.prefix(max - 1)) + "…"
    }

    /// Shows the editable destination-path dialog (Norton style) for a local copy or move.
    ///
    /// The field is prefilled with `defaultDir` plus the item's name, or with
    /// `…/*.*` for several items. The dialog validates the target folder. A
    /// missing folder is created only after a confirmation.
    ///
    /// - Parameters:
    ///   - isMove: Whether the dialog is for a move; it selects the texts only.
    ///   - items: The items to copy or move; ".." is ignored.
    ///   - defaultDir: The default destination folder.
    /// - Returns: The target, or `nil` on cancel or invalid input.
    func askCopyMoveDestination(
        isMove: Bool, items: [FileItem], defaultDir: URL
    ) async -> CopyMoveTarget? {
        let actionable = items.filter { !$0.isParentEntry }
        guard !actionable.isEmpty else { return nil }
        let single: FileItem? = actionable.count == 1 ? actionable[0] : nil

        // Title: "Copy “name” to" or "Move N items to". The name is truncated
        // to a fixed length, so the dialog does not grow with it. Each variant
        // is its own catalog key; `isMove` only selects between them.
        let title: String
        let prefill: String
        if let single {
            let shown = Self.truncatedForTitle(single.name)
            title = isMove
                ? String(localized: "Move “\(shown)” to")
                : String(localized: "Copy “\(shown)” to")
            prefill = defaultDir.appendingPathComponent(single.name).path
        } else {
            let itemCount = actionable.count
            title = isMove
                ? String(localized: "Move \(itemCount) items to")
                : String(localized: "Copy \(itemCount) items to")
            prefill = defaultDir.appendingPathComponent("*.*").path
        }

        guard let raw = await prompt(title: title, message: "", defaultValue: prefill,
                                     width: 480, revealPathEnd: true) else {
            return nil   // Cancel
        }
        guard let parsed = CopyMoveTargetParser.parse(
            input: raw, isSingle: single != nil, originalName: single?.name) else {
            statusMessage = isMove
                ? String(localized: "Move cancelled (empty destination path)")
                : String(localized: "Copy cancelled (empty destination path)")
            return nil
        }
        // The decision pipeline (default dir, redirect-into-folder, name
        // validation, self-nesting guard, create-or-fail) lives in the pure,
        // tested CopyMoveDestinationPlanner — here only prompt, error
        // presentation and the actual mkdir.
        let decision = CopyMoveDestinationPlanner.decide(
            dirPath: parsed.dirPath,
            singleName: parsed.singleName,
            defaultDirPath: defaultDir.path,
            singleSource: single.map {
                CopyMoveDestinationPlanner.SingleSource(name: $0.name, isDirectory: $0.isDirectoryOnDisk)
            },
            // Only local folders can contain a local destination; archive and SFTP paths have their own namespaces.
            folderSources: actionable.filter { $0.url.isFileURL && $0.isDirectoryOnDisk }.map {
                CopyMoveDestinationPlanner.FolderSource(
                    name: $0.name, standardizedPath: $0.url.standardizedFileURL.path)
            },
            probe: CopyMoveDestinationPlanner.fileSystemProbe,
            canonicalize: { FileOperationService.canonicalPath(for: URL(fileURLWithPath: $0)) })

        switch decision {
        case .invalidTargetName(let n):
            showError(FileOperationError(message: String(localized: "Invalid destination name: “\(n)”")))
            return nil
        case .selfNesting(let srcName):
            showError(FileOperationError(message:
                String(localized: "“\(srcName)” cannot be copied/moved into itself or one of its subfolders.")))
            return nil
        case .destinationIsFile(let path):
            showError(FileOperationError(message: String(localized: "Destination path is a file, not a folder:\n\(path)")))
            return nil
        case .proceed(let dirPath, let singleName, let createDirectory):
            let dirURL = URL(fileURLWithPath: dirPath).standardizedFileURL
            var createdFolderNote: String?
            if createDirectory {
                // A typo in the typed path must not quietly grow new folders:
                // ask first, naming every folder the creation adds
                // ("p/q/r"), not only the last one.
                let missing = CopyMoveDestinationPlanner.missingSubpath(
                    of: dirURL.path, probe: CopyMoveDestinationPlanner.fileSystemProbe)
                let create = await confirm(
                    title: String(localized: "Create folder “\(missing)”?"),
                    message: String(localized: "The destination folder does not exist:\n\(dirURL.path)"),
                    confirmTitle: String(localized: "Create"))
                guard create else {
                    statusMessage = String(localized: "Cancelled — destination folder not created")
                    return nil
                }
                do {
                    try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                    // The operation's success line repeats this note; the
                    // status set here is overwritten by it within a second.
                    createdFolderNote = String(localized: " · folder “\(missing)” created")
                    statusMessage = String(localized: "Destination folder created: \(dirURL.path)")
                } catch {
                    showError(FileOperationError(message:
                        String(localized: "Could not create destination folder:\n\(dirURL.path)\n\(error.localizedDescription)")))
                    return nil
                }
            }
            return CopyMoveTarget(directory: dirURL, singleName: single != nil ? singleName : nil,
                                  createdFolderNote: createdFolderNote)
        }
    }

    /// Copies the selected items to the other panel (F5): locally, as an upload or as a download.
    func startCopy() {
        let items = activePanel.selectedOrCursorItems
        guard !items.isEmpty else { return }
        guard !refuseWhileFileOperationActive() else { return }

        let dstURL = inactivePanel.currentURL
        // Snapshot the panel references BEFORE any (async) sheet — if the
        // user switches the active panel meanwhile, source/destination stay correct.
        let source = activePanel
        let dest = inactivePanel
        guard !dest.isInArchive else {
            statusMessage = String(localized: "Not possible in an archive (read-only)")
            return
        }

        // The pure, tested CopyRoutePlanner picks the flow for this combination
        // of local and server panels; here only the flows run.
        switch CopyRoutePlanner.copyRoute(
            srcIsRemote: RemoteLocation.isRemote(activePanel.currentURL),
            dstIsRemote: RemoteLocation.isRemote(dstURL)) {
        case .localToLocal:
            // (incl. SMB/volumes) — editable target-path dialog (Norton style).
            Task { [weak self] in
                guard let self else { return }
                guard let target = await self.askCopyMoveDestination(
                    isMove: false, items: items, defaultDir: dstURL) else { return }
                self.runLocalCopyMove(isMove: false, items: items, target: target,
                                      source: source, dest: dest)
            }
        case .serverToServerUnsupported:
            statusMessage = String(localized: "Server-to-server copying is coming in a later version.")
        case .upload:
            // Local → server: editable remote destination path.
            guard let host = RemoteLocation.endpoint(for: dstURL) else { return }
            let remoteDir = RemoteLocation.remotePath(for: dstURL)
            Task { [weak self] in
                guard let self else { return }
                guard let target = await self.askRemoteUploadDestination(
                    items: items, host: host, remoteDir: remoteDir) else { return }
                self.runRemoteUpload(items: items, host: host, remoteDir: target.dir,
                                     singleName: target.singleName, source: source, dest: dest)
            }
        case .download:
            // Server → local: destination is local → local destination-path dialog.
            Task { [weak self] in
                guard let self else { return }
                guard let target = await self.askCopyMoveDestination(
                    isMove: false, items: items, defaultDir: dstURL) else { return }
                self.runRemoteDownload(items: items, target: target, source: source, dest: dest)
            }
        }
    }

    /// Shows the destination-path dialog for an upload (local → server).
    ///
    /// A missing remote folder is created with `mkdir -p`, without asking.
    ///
    /// - Returns: The remote folder and, for a single item, the typed name;
    ///   `nil` if cancelled or invalid.
    private func askRemoteUploadDestination(
        items: [FileItem], host: RemoteEndpoint, remoteDir: String
    ) async -> (dir: String, singleName: String?)? {
        let actionable = items.filter { !$0.isParentEntry }
        guard !actionable.isEmpty else { return nil }
        let single: FileItem? = actionable.count == 1 ? actionable[0] : nil
        let base = RemoteUploadDestinationPlanner.baseDir(remoteDir: remoteDir)

        let title: String
        let prefill: String
        if let single {
            let shown = Self.truncatedForTitle(single.name)
            title = String(localized: "Copy “\(shown)” to \(host.description)")
            prefill = (base as NSString).appendingPathComponent(single.name)
        } else {
            let itemCount = actionable.count
            title = String(localized: "Copy \(itemCount) items to \(host.description)")
            prefill = (base as NSString).appendingPathComponent("*.*")
        }

        guard let raw = await prompt(title: title, message: "", defaultValue: prefill,
                                     width: 480, revealPathEnd: true) else {
            return nil
        }
        // Remote path: NO local tilde expansion.
        guard let parsed = CopyMoveTargetParser.parse(
            input: raw, isSingle: single != nil, originalName: single?.name,
            expandTilde: false) else {
            statusMessage = String(localized: "Copy cancelled (empty destination path)")
            return nil
        }
        // Validation pipeline (default dir, absolute-path guard, name check,
        // mkdir decision) is the pure, tested RemoteUploadDestinationPlanner.
        switch RemoteUploadDestinationPlanner.decide(
            dirPath: parsed.dirPath, singleName: parsed.singleName,
            baseDir: base, isSingle: single != nil) {
        case .notAbsolute:
            showError(FileOperationError(message: String(localized: "Server destination path must be absolute (start with /).")))
            return nil
        case .invalidTargetName(let n):
            showError(FileOperationError(message: String(localized: "Invalid destination name: “\(n)”")))
            return nil
        case .proceed(let dir, let singleName, let needsEnsureDirectory):
            if needsEnsureDirectory {
                do {
                    try await RemoteFileService.shared.ensureDirectory(host: host, path: dir)
                } catch {
                    showError(error)
                    return nil
                }
            }
            return (dir, singleName)
        }
    }

    /// Uploads the items one by one, with the conflict dialog (Overwrite, Skip, Rename, Cancel) as for a local copy.
    ///
    /// A single item with a changed name goes to that exact remote path. A
    /// failed item does not stop the others; Cancel stops the whole batch.
    private func runRemoteUpload(items: [FileItem], host: RemoteEndpoint, remoteDir: String,
                                 singleName: String?, source: PanelViewModel, dest: PanelViewModel) {
        let remoteService = RemoteFileService.shared
        let warnings = RemoteUploadWarnings()
        let resolver = makeConflictResolver(mergeSkipsUnchanged: false)
        // Inside merged folders: asks before a newer server file is replaced.
        let newerFiles = FileOperationService.NewerFileGate(resolver: resolver)
        let actionable = items.filter { !$0.isParentEntry }
        let single: FileItem? = actionable.count == 1 ? actionable[0] : nil
        let srcFocus = source.cursorItem?.url
        let originSource = source.currentURL
        let originDest = dest.currentURL
        runAsyncOperation(
            kind: .upload,
            destinationName: "\(host.description):\(remoteDir)",
            operation: { progress in
                // A published upload's recovery warning stays relevant even if
                // the operation is cancelled later. Show it unless a failure
                // report already includes it.
                defer {
                    Task { @MainActor [weak self] in
                        if !warnings.messages.isEmpty, !warnings.includedInFailure {
                            self?.showWarning(String(localized: "Saved files need attention"),
                                              info: warnings.messages.joined(separator: "\n"), updateStatus: false)
                        }
                    }
                }
                var batchPolicy: FileOperationConflictResolution?
                var count = 0
                // Batch semantics as in `RemoteFileService.upload(items:…)`:
                // a failed item must not abandon the others. Cancel in the
                // conflict dialog (the resolver returns nil) still aborts the
                // whole batch.
                let names = RemoteUploadNames(actionable.map(\.name))
                var itemFailures = names.failures
                var recoveryDetails: [String] = []
                for (index, item) in actionable.enumerated() {
                    if Task.isCancelled {
                        let notices = await warnings.includeInFailure()
                        throw RemoteUploadInterruption.cancellation(warnings: notices, recovery: recoveryDetails)
                    }
                    if names.blocked.contains(item.name) { continue }
                    await progress(OperationProgress(currentItem: index + 1, totalItems: actionable.count,
                        itemName: item.name, bytesDone: 0, bytesTotal: nil))
                    let targetName = single != nil ? (singleName ?? item.name) : item.name
                    do {
                        guard let target = try await Self.resolveRemoteUploadTarget(
                            item: item, name: targetName, host: host, directory: remoteDir,
                            resolver: resolver, batchPolicy: &batchPolicy, reserving: names.reserved) else { continue }
                        let notices = try await remoteService.uploadFile(
                            localURL: item.url, toHost: host, remotePath: target.path,
                            newerFiles: newerFiles, requireNew: target.requireNew)
                        await MainActor.run { warnings.messages += notices }
                        count += 1
                    } catch let interrupted as RemoteUploadInterruption {
                        let notices = await warnings.includeInFailure()
                        throw RemoteUploadInterruption.cancellation(
                            warnings: notices, recovery: recoveryDetails, previous: interrupted.details)
                    } catch is CancellationError {
                        let notices = await warnings.includeInFailure()
                        throw RemoteUploadInterruption.cancellation(warnings: notices, recovery: recoveryDetails)
                    } catch {
                        itemFailures.append(FileOperationBatchError.uploadFailure(item.name, error: error))
                        recoveryDetails += FileOperationBatchError.recoveryDetails(for: error)
                    }
                }
                if !itemFailures.isEmpty {
                    let notices = await warnings.includeInFailure()
                    throw FileOperationBatchError(action: String(localized: "Upload"),
                                                  succeededCount: count, failures: itemFailures,
                                                  warnings: notices, recoveryDetails: recoveryDetails)
                }
                return count
            },
            successMessage: { String(localized: "\($0) items uploaded") },
            completion: {
                // Copy → source stays. Only reload if the panels still show their
                // original folder (user might have navigated meanwhile).
                if source.currentURL == originSource {
                    source.selection.removeAll()
                    if let srcFocus { source.reload(focusURL: srcFocus) } else { source.reload() }
                }
                if dest.currentURL == originDest { dest.reload() }
            }
        )
    }

    /// Resolves the remote path for one upload item and asks the resolver if that path exists.
    ///
    /// - Parameter batchPolicy: The answer chosen for all further conflicts;
    ///   set here when the user ticks "Apply to all further conflicts".
    /// - Returns: The target and whether it must still be free, or `nil` to skip.
    /// - Throws: `CancellationError` if the user cancels the conflict dialog;
    ///   the errors of `RemoteFileService.remoteExists` and `freeRemotePath`.
    private static func resolveRemoteUploadTarget(
        item: FileItem, name: String, host: RemoteEndpoint, directory: String,
        resolver: FileOperationService.ConflictResolver, batchPolicy: inout FileOperationConflictResolution?,
        reserving reserved: Set<String>
    ) async throws -> (path: String, requireNew: Bool)? {
        let service = RemoteFileService.shared
        let target = (directory as NSString).appendingPathComponent(name)
        guard try await service.remoteExists(host: host, path: target) else { return (target, true) }
        let resolution: FileOperationConflictResolution
        if let locked = batchPolicy {
            resolution = locked
        } else {
            let proposed = RemoteLocation.url(host: host, path: target) ?? item.url
            guard let decision = await resolver(item.url, proposed) else { throw CancellationError() }
            resolution = decision.resolution
            if decision.applyToAll { batchPolicy = decision.resolution }
        }
        switch resolution {
        case .skip: return nil
        case .overwrite: return (target, false) // service enforces recursive folder protection
        case .rename: return (try await service.freeRemotePath(host: host, dir: directory, name: name, reserving: reserved), true)
        }
    }

    /// Downloads the items into a temporary folder, then copies them into the target folder with the conflict dialog.
    ///
    /// The conflict handling thus matches a local copy, and scp never silently
    /// overwrites a local file. Only completely transferred items are
    /// imported.
    private func runRemoteDownload(items: [FileItem], target: CopyMoveTarget,
                                   source: PanelViewModel, dest: PanelViewModel) {
        let remoteService = RemoteFileService.shared
        let operations = self.operations
        // The staged files are imported by a local copy (mergeCopy).
        let resolver = makeConflictResolver(mergeSkipsUnchanged: true)
        let actionable = items.filter { !$0.isParentEntry }
        let single: FileItem? = actionable.count == 1 ? actionable[0] : nil
        let dir = target.directory
        let newName: String? = {
            if let single, let n = target.singleName, n != single.name { return n }
            return nil
        }()
        let srcFocus = source.cursorItem?.url
        let originSource = source.currentURL
        let originDest = dest.currentURL
        runAsyncOperation(
            kind: .download,
            destinationName: dir.lastPathComponent,
            operation: { progress in
                let tempDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("SudoCommander/remote-dl/\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: tempDir) }
                // 1. Load everything into the temp folder. Only completely
                //    transferred items are imported; the rest stay failures
                //    (a truncated file must never replace a local copy).
                let download = try await remoteService.download(items: items, toLocalDirectory: tempDir, progress: progress)
                // 2. Import locally into the destination folder with conflict resolver.
                if let single, let newName {
                    guard download.failures.isEmpty, let tempFile = download.downloaded.first else {
                        throw FileOperationBatchError(action: String(localized: "Download"),
                                                      succeededCount: 0, failures: download.failures)
                    }
                    return try await operations.copy(url: tempFile,
                        toExactDestination: dir.appendingPathComponent(newName),
                        conflictResolver: resolver)
                }
                guard !download.failures.isEmpty else {
                    return try await operations.copy(urls: download.downloaded, to: dir, conflictResolver: resolver)
                }
                // Partial download: import what arrived, then report the
                // full picture (downloaded-and-imported count + all failures,
                // warnings and kept recovery entries).
                var failures = download.failures
                var warnings: [String] = []
                var recoveryDetails: [String] = []
                var imported = 0
                if !download.downloaded.isEmpty {
                    do {
                        imported = try await operations.copy(urls: download.downloaded, to: dir, conflictResolver: resolver)
                        warnings = operations.skippedEntryNotes
                    } catch let importBatch as FileOperationBatchError {
                        imported = importBatch.succeededCount
                        failures += importBatch.failures
                        warnings += importBatch.warnings
                        recoveryDetails += importBatch.recoveryDetails
                    }
                }
                throw FileOperationBatchError(
                    action: String(localized: "Download"),
                    succeededCount: imported,
                    failures: failures,
                    warnings: warnings,
                    recoveryDetails: recoveryDetails)
            },
            successMessage: {
                String(localized: "\($0) items downloaded") + Self.skippedEntriesSuffix(operations)
                    + (target.createdFolderNote ?? "")
            },
            completion: {
                if source.currentURL == originSource {
                    source.selection.removeAll()
                    if let srcFocus { source.reload(focusURL: srcFocus) } else { source.reload() }
                }
                if dest.currentURL == originDest { dest.reload() }
            }
        )
    }

    /// Copies or moves the items locally to the target of the destination dialog.
    ///
    /// A single item with a changed name goes to that exact path
    /// (rename-on-copy). Otherwise the items keep their names.
    /// Explicit item lists can be independent of the current marks. In that case
    /// let the reload prune vanished rows without clearing unrelated selections.
    func runLocalCopyMove(isMove: Bool, items: [FileItem], target: CopyMoveTarget,
                          source: PanelViewModel, dest: PanelViewModel, clearMarks: Bool = true,
                          approval: TransferSource.Approval? = nil,
                          finished: ((String, URL?) -> Void)? = nil) {
        let operations = self.operations
        let activePanel = source
        let inactivePanel = dest
        let resolve = makeConflictResolver(mergeSkipsUnchanged: !isMove)
        var hadConflict = false
        let resolver: FileOperationService.ConflictResolver = { original, proposed in
            hadConflict = true
            // A late conflict must not redirect an explicitly named Copilot transfer.
            if approval != nil && target.singleName != nil { return nil }
            return await resolve(original, proposed)
        }
        let actionable = items.filter { !$0.isParentEntry }
        let single: FileItem? = actionable.count == 1 ? actionable[0] : nil
        let dir = target.directory
        // Exact target only when exactly one file AND the name was changed.
        let exact: URL? = {
            if let single, let name = target.singleName, name != single.name {
                return dir.appendingPathComponent(name)
            }
            return nil
        }()

        // Same source and target folder without a rename: check each item's
        // actual parent folder so recursive search hits can be copied/moved
        // into the search root folder.
        if exact == nil,
           actionable.allSatisfy({ isSameFolderPath($0.url.deletingLastPathComponent(), dir) }) {
            showWarning(String(localized: "Source and destination folders are identical"),
                        info: String(localized: "To duplicate within the same folder, use ⌘D."))
            return
        }

        let movedIDs = isMove ? Set(actionable.map(\.id)) : Set<FileItem.ID>()
        let srcFocus = activePanel.cursorItem?.url
        let originSource = activePanel.currentURL
        let originDest = inactivePanel.currentURL

        var result: URL?
        runAsyncOperation(
            kind: isMove ? .move : .copy,
            destinationName: dir.lastPathComponent,
            operation: { progress in
                if let single, let exact {
                    return isMove
                        ? try await operations.move(item: single, toExactDestination: exact, approval: approval,
                                                    progress: progress, conflictResolver: resolver)
                        : try await operations.copy(item: single, toExactDestination: exact, approval: approval,
                                                    progress: progress, conflictResolver: resolver)
                } else {
                    return isMove
                        ? try await operations.move(items: items, to: dir, approval: approval,
                                                    progress: progress, conflictResolver: resolver)
                        : try await operations.copy(items: items, to: dir, approval: approval,
                                                    progress: progress, conflictResolver: resolver)
                }
            },
            successMessage: { [operations] count in
                if finished != nil, count == 1, !hadConflict, let single, single.kind == .regularFile {
                    result = exact ?? dir.appendingPathComponent(single.name, isDirectory: false)
                }
                let base = isMove ? String(localized: "Moved: \(count) items") : String(localized: "Copied: \(count) items")
                return base + Self.skippedEntriesSuffix(operations) + (target.createdFolderNote ?? "")
            },
            completion: { [weak self] in
                if let self { finished?(self.statusMessage, result) }
                if inactivePanel.currentURL == originDest {
                    inactivePanel.reload()
                } else {
                    self?.reloadPanels(showing: dir)
                }
                if activePanel.currentURL == originSource {
                    if clearMarks { activePanel.selection.removeAll() }
                    if isMove {
                        let focusURL = activePanel.focusTargetAfterRemoving(movedIDs)
                        if let focusURL { activePanel.reload(focusURL: focusURL) } else { activePanel.reload() }
                    } else if let srcFocus {
                        activePanel.reload(focusURL: srcFocus)
                    } else {
                        activePanel.reload()
                    }
                }
            }
        )
    }

    /// Builds the " · …" status-line suffix that names what the last operation skipped.
    ///
    /// Skipped are unchanged files a merge left in place (ADR 0019), items
    /// whose destination is the source itself, special files (sockets, FIFOs)
    /// and entries that vanished meanwhile. They are reported instead of being
    /// hidden or failing the whole item.
    static func skippedEntriesSuffix(_ operations: FileOperationService) -> String {
        let notes = [operations.unchangedFilesNote, operations.sameFilesNote].compactMap { $0 }
            + operations.skippedEntryNotes
        return notes.map { " · \($0)" }.joined()
    }

    /// Moves the selected items to the other panel (F6), or renames a single item when both panels show the same folder.
    ///
    /// A local move asks for the destination first. A server-to-server move
    /// needs the same host. Moves between a local and a server panel are not
    /// offered.
    ///
    /// - Throws: Nothing in practice; errors are shown in sheets.
    func startMoveOrRename() throws {
        let items = activePanel.selectedOrCursorItems
        guard !items.isEmpty else { return }
        guard !inactivePanel.isInArchive else {
            statusMessage = String(localized: "Not possible in an archive (read-only)")
            return
        }

        // Recursive search hits can live in subfolders below `activePanel.currentURL`,
        // so treat them as same-directory only when every item's real parent matches.
        let hasRecursiveHit = items.contains(where: \.isRecursiveSearchResult)
        let sameDir: Bool
        if hasRecursiveHit, inactivePanel.currentURL.isFileURL {
            sameDir = items.allSatisfy {
                $0.url.isFileURL && isSameFolderPath($0.url.deletingLastPathComponent(), inactivePanel.currentURL)
            }
        } else {
            sameDir = panelsSameDirectory()
        }

        // The pure, tested `CopyRoutePlanner.moveRoute` decides: the same
        // folder first (F6 there means rename), then the combinations of
        // local and server panels.
        switch CopyRoutePlanner.moveRoute(
            sameDirectory: sameDir, itemCount: items.count,
            srcIsRemote: activePanel.isRemote, dstIsRemote: inactivePanel.isRemote) {
        case .renameSingle:
            try renameSelectedItem()
            return
        case .abortSameDirectory:
            statusMessage = String(localized: "Source and destination folders identical – move cancelled")
            return
        case .remoteToRemote:
            guard !refuseWhileFileOperationActive() else { return }
            moveRemoteToRemote(items: items)
            return
        case .mixedUnsupported:
            statusMessage = String(localized: "Moving between local and server is coming later — use F5 (Copy) and delete the source afterward.")
            return
        case .localToLocal:
            guard !refuseWhileFileOperationActive() else { return }
        }

        // LOCAL → LOCAL: editable target-path dialog (same flow as
        // copy) — change target folder/name or cancel. `runLocalCopyMove`
        // handles focus/reload. Snapshot the panels BEFORE the sheet.
        let source = activePanel
        let dest = inactivePanel
        let defaultDir = dest.currentURL
        Task { [weak self] in
            guard let self else { return }
            guard let target = await self.askCopyMoveDestination(
                isMove: true, items: items, defaultDir: defaultDir) else { return }
            self.runLocalCopyMove(isMove: true, items: items, target: target,
                                  source: source, dest: dest)
        }
    }

    /// Renames the single selected item (F2), locally or on a server.
    ///
    /// A rejected name reopens the dialog after the error sheet.
    ///
    /// - Throws: Nothing in practice; errors are shown in sheets.
    func renameSelectedItem() throws {
        if activePanel.isRemote {
            renameRemoteSelected()
            return
        }
        let items = activePanel.selectedOrCursorItems.filter { !$0.isParentEntry }
        guard items.count == 1, let item = items.first else {
            // On ".." there is nothing to rename; say so.
            statusMessage = items.isEmpty
                ? String(localized: "Nothing selected")
                : String(localized: "Please select exactly one item to rename")
            return
        }

        // The prompt is an async sheet, so a Task runs the rename and the
        // reload. Snapshot the source panel and folder beforehand.
        let panel = activePanel
        let origin = panel.renameContext
        let peer = panel === left ? right : left
        let peerOrigin = peer.renameContext
        let parentFolder = item.url.deletingLastPathComponent()
        let needsFreshName = !panel.hasCurrentListing && !item.isRecursiveSearchResult
        Task { [weak self] in
            guard let self else { return }
            // F2 can run again before the previous rename's reload finishes.
            // A cached URL can still carry the previous spelling of the name.
            let currentName: String
            if needsFreshName {
                let refreshed = await Task.detached(priority: .userInitiated) { () -> String? in
                    let fresh = URL(fileURLWithPath: item.url.path, isDirectory: item.isDirectoryOnDisk)
                    guard let info = try? fresh.resourceValues(forKeys: [.nameKey, .fileIdentifierKey]),
                          item.listedInode == nil || info.fileIdentifier == item.listedInode else { return nil }
                    return info.name
                }.value
                guard panel.renameContext == origin, self.activePanel === panel,
                      !self.commandsBlockedBySheet else { return }
                guard let name = refreshed else {
                    await self.presentError(RenameSourceChanged())
                    return
                }
                currentName = name
            } else {
                currentName = item.name
            }
            var proposedName = currentName
            while true {
                guard let newName = await self.prompt(
                    title: String(localized: "Rename"),
                    message: String(localized: "New name:"),
                    defaultValue: proposedName,
                    selectBaseName: true
                ) else { return }
                guard let trimmedName = FileOperationService.requestedRename(newName, from: currentName) else { return }
                // Target URL after the rename (same folder, new name) — passed
                // to the reload as cursor focus, so the selection stays on
                // the renamed file instead of jumping to the start of the
                // list.
                let renamedURL = parentFolder.appendingPathComponent(trimmedName)
                do {
                    try self.operations.rename(item: item, to: trimmedName)
                    await panel.reflectLocalRename(of: item, to: renamedURL, in: origin)
                    self.statusMessage = String(localized: "Renamed: \(trimmedName)")
                    await peer.reflectPeerRename(of: item, to: renamedURL, in: peerOrigin)
                    return
                } catch {
                    await self.presentError(error)
                    if error is RenameSourceChanged { return }
                    proposedName = newName
                }
            }
        }
    }

    /// Duplicates the selected items in their folder (⌘D); not in a server panel.
    func startDuplicate() {
        guard !activePanel.isRemote else {
            statusMessage = String(localized: "Duplicate is not available in a remote panel")
            return
        }
        let items = activePanel.selectedOrCursorItems.filter { !$0.isParentEntry }
        guard !items.isEmpty else {
            statusMessage = String(localized: "Nothing selected")
            return
        }

        let operations = self.operations
        let activePanel = self.activePanel
        let originURL = activePanel.currentURL
        runAsyncOperation(
            kind: .duplicate,
            destinationName: nil,  // Duplicates in the same folder — no "to …"
            operation: { progress in
                try await operations.duplicate(items: items, progress: progress)
            },
            successMessage: { [operations] count in
                String(localized: "Duplicated: \(count) items") + Self.skippedEntriesSuffix(operations)
            },
            completion: { [weak self] in
                if activePanel.currentURL == originURL {
                    activePanel.selection.removeAll()
                }
                self?.reloadPanels(showing: originURL)
            }
        )
    }

    /// Reloads every panel that shows `folder`; `focusURL` puts the cursor on that item.
    ///
    /// After an operation changed a folder, the other panel must not keep a
    /// stale listing of the same folder.
    func reloadPanels(showing folder: URL, focusURL: URL? = nil) {
        guard folder.isFileURL else { return }
        for panel in [left, right]
        where panel.currentURL.isFileURL
            && panel.currentURL.standardizedFileURL.path == folder.standardizedFileURL.path {
            if let focusURL { panel.reload(focusURL: focusURL) } else { panel.reload() }
        }
    }

    /// Whether two folder paths are equal after resolving symlinks, for the early "same folder" warning.
    ///
    /// FileOperationService keeps its robust inode check as the actual safety
    /// net.
    private func isSameFolderPath(_ a: URL, _ b: URL) -> Bool {
        a.resolvingSymlinksInPath().standardizedFileURL.path
            == b.resolvingSymlinksInPath().standardizedFileURL.path
    }
}
