// Destructive remote/network-volume mutations (SSH mkdir/rename/move/
// delete, permanent network-volume delete) -- split out of
// AppViewModel.swift (file split). Kept apart from
// AppViewModel+RemoteBrowse.swift because deleting, renaming and moving
// need a higher review sensitivity.
import Foundation
import AppKit

extension AppViewModel {
    // MARK: - Remote and network-volume mutations

    /// True if both panels show the same folder — for local, remote AND
    /// archive paths (never confusing `archive://` with `file://` or two archives).
    func panelsSameDirectory() -> Bool {
        let a = activePanel.currentURL
        let b = inactivePanel.currentURL
        if RemoteLocation.isRemote(a) || RemoteLocation.isRemote(b) {
            guard RemoteLocation.isRemote(a), RemoteLocation.isRemote(b) else { return false }
            return RemoteLocation.sameDirectory(a, b)
        }
        if ArchiveLocation.isArchive(a) || ArchiveLocation.isArchive(b) {
            guard ArchiveLocation.isArchive(a), ArchiveLocation.isArchive(b) else { return false }
            return a.absoluteString == b.absoluteString
        }
        return a.standardizedFileURL.path == b.standardizedFileURL.path
    }

    /// Reloads every panel showing the exact same remote directory.
    private func reloadRemotePanels(showing remoteURL: URL, focusPanel: PanelViewModel, focusURL: URL? = nil) {
        for panel in [left, right] where RemoteLocation.sameDirectory(panel.currentURL, remoteURL) {
            if panel === focusPanel, let focusURL {
                panel.reload(focusURL: focusURL)
            } else {
                panel.reload()
            }
        }
    }

    /// Local validation of a remote name component: no slash, no
    /// "." / ".." (nest/traversal protection; quoting protects the rest).
    private func isValidRemoteComponent(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && name != "." && name != ".."
    }

    /// New folder on the server (F7 in the remote panel) via `ssh mkdir`.
    func newFolderRemote() {
        guard !refuseWhileFileOperationActive() else { return }
        guard let host = RemoteLocation.endpoint(for: activePanel.currentURL) else { return }
        let parentPath = RemoteLocation.remotePath(for: activePanel.currentURL)
        let panel = activePanel
        let originURL = panel.currentURL
        Task { [weak self] in
            guard let self else { return }
            guard let name = await self.prompt(
                title: String(localized: "New Folder (Server)"),
                message: String(localized: "Folder name on “\(host.description)”:"),
                defaultValue: String(localized: "New Folder")
            ) else { return }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard self.isValidRemoteComponent(trimmed) else {
                self.statusMessage = String(localized: "Invalid folder name (no “/”, “.”, “..”).")
                return
            }
            let newPath = (parentPath == "/" ? "" : parentPath) + "/" + trimmed
            let newURL = RemoteLocation.url(host: host, path: newPath)
            self.runAsyncOperation(
                kind: .copy,
                destinationName: host.description,
                operation: { _ in
                    try await RemoteFileService.shared.makeDirectory(host: host, path: newPath)
                    return 1
                },
                successMessage: { _ in String(localized: "Folder created: \(trimmed)") },
                completion: { [weak self] in
                    self?.reloadRemotePanels(showing: originURL, focusPanel: panel, focusURL: newURL)
                }
            )
        }
    }

    /// Renames the selected server item within its folder.
    ///
    /// Uses a core SFTP rename and stops if the target exists or SFTP refuses.
    func renameRemoteSelected() {
        guard !refuseWhileFileOperationActive() else { return }
        let items = activePanel.selectedOrCursorItems.filter { !$0.isParentEntry }
        guard items.count == 1, let item = items.first,
              let host = RemoteLocation.endpoint(for: item.url) else {
            statusMessage = String(localized: "Please select exactly one item to rename")
            return
        }
        let panel = activePanel
        let originURL = panel.currentURL
        Task { [weak self] in
            guard let self else { return }
            guard let newName = await self.prompt(
                title: String(localized: "Rename (Server)"),
                message: String(localized: "New name on “\(host.description)”:"),
                defaultValue: item.name,
                selectBaseName: true
            ) else { return }
            guard let trimmed = FileOperationService.requestedRename(newName, from: item.name) else { return }
            guard self.isValidRemoteComponent(trimmed) else {
                self.statusMessage = String(localized: "Invalid name (no “/”, “.”, “..”).")
                return
            }
            let fromPath = RemoteLocation.remotePath(for: item.url)
            let parent = RemoteFileService.parentPath(fromPath)
            let toPath = (parent == "/" ? "" : parent) + "/" + trimmed
            let newURL = RemoteLocation.url(host: host, path: toPath)
            let remote = panel.remote
            self.runAsyncOperation(
                kind: .move,
                destinationName: host.description,
                operation: { _ in
                    try await remote.rename(host: host, fromPath: fromPath, toPath: toPath)
                    return 1
                },
                successMessage: { _ in String(localized: "Renamed: \(trimmed)") },
                completion: { [weak self] in
                    if panel.currentURL == originURL { panel.selection.removeAll() }
                    self?.reloadRemotePanels(showing: originURL, focusPanel: panel, focusURL: newURL)
                }
            )
        }
    }

    /// Moves server items into the other panel's folder on the same host.
    ///
    /// At most one core SFTP rename per item, with no shell retry.
    func moveRemoteToRemote(items: [FileItem]) {
        guard let srcHost = RemoteLocation.endpoint(for: activePanel.currentURL),
              let dstHost = RemoteLocation.endpoint(for: inactivePanel.currentURL) else { return }
        guard srcHost == dstHost else {
            statusMessage = String(localized: "Moving between different servers is coming later.")
            return
        }
        let destDir = RemoteLocation.remotePath(for: inactivePanel.currentURL)
        let destLabel = RemoteLocation.displayLabel(for: inactivePanel.currentURL)
        let activePanel = self.activePanel
        let inactivePanel = self.inactivePanel
        let originActiveURL = activePanel.currentURL
        let originInactiveURL = inactivePanel.currentURL
        let movedIDs = Set(items.filter { !$0.isParentEntry }.map(\.id))
        runAsyncOperation(
            kind: .move,
            destinationName: destLabel,
            operation: { progress in
                try await RemoteFileService.shared.move(
                    items: items, toHost: srcHost, remoteDirectory: destDir, progress: progress)
            },
            successMessage: { count in String(localized: "Moved: \(count) items") },
            completion: {
                // Only reload panels that still show their original folder.
                if activePanel.currentURL == originActiveURL {
                    let focusURL = activePanel.focusTargetAfterRemoving(movedIDs)
                    activePanel.selection.removeAll()
                    if let focusURL {
                        activePanel.reload(focusURL: focusURL)
                    } else {
                        activePanel.reload()
                    }
                }
                if inactivePanel.currentURL == originInactiveURL {
                    inactivePanel.reload()
                }
            }
        )
    }

    enum LocalDeleteRoute { case trash, permanent, mixed }

    func localDeleteRoute(for items: [FileItem],
                          supportsTrash: (URL) -> Bool = { TrashAvailability.volumeHasTrash(for: $0) }) -> LocalDeleteRoute {
        let urls = items.filter { !$0.isParentEntry }.map(\.url).filter { $0.isFileURL }
        guard let first = urls.first else { return .trash }
        let hasTrash = supportsTrash(first)
        guard urls.dropFirst().allSatisfy({ supportsTrash($0) == hasTrash }) else { return .mixed }
        return hasTrash ? .trash : .permanent
    }

    /// Deletes items permanently on a volume without a Trash, e.g. a network share.
    ///
    /// A critical confirmation shows the panel and the full paths. Then
    /// `permanentlyDelete` (`removeItem`) removes them, as on a server.
    func startNetworkVolumeDelete(items: [FileItem]) {
        let actionable = items.filter { !$0.isParentEntry }
        guard !actionable.isEmpty else { return }
        let panel = activePanel
        let originURL = panel.currentURL
        let originTab = panel.activeTabID
        let side = Self.deletePanelLabel(activeSide)
        let deletedIDs = Set(actionable.map(\.id))
        let operations = self.operations
        Task { [weak self] in
            guard let self else { return }
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = String(localized: "Delete permanently?")
            let itemCount = actionable.count
            let (names, more) = Self.deletionPreview(actionable, showPaths: true)
            let summary = String(localized: "\(itemCount) items will be deleted PERMANENTLY. The Trash is unavailable here.")
            alert.informativeText = "\(side) · \(summary)\n\n\(names)\(more)"
            let del = alert.addButton(withTitle: String(localized: "Delete Permanently"))
            del.hasDestructiveAction = true
            let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
            cancel.keyEquivalent = "\u{1b}"
            guard await Self.presentSheetAlert(alert) == .alertFirstButtonReturn else { return }

            self.runAsyncOperation(
                kind: .delete,
                destinationName: nil,
                operation: { progress in
                    try await operations.permanentlyDelete(items: actionable, progress: progress)
                },
                successMessage: { count in String(localized: "Permanently deleted: \(count) items") },
                completion: {
                    self.refreshAfterNetworkDelete(in: originURL, panel: panel, tab: originTab, removing: deletedIDs)
                }
            )
        }
    }

    /// Deletes the selected server items permanently (F8 in a server panel).
    ///
    /// Servers have no Trash: after a red, critical confirmation that names
    /// host, path and items, `rm -rf` removes them.
    func startRemoteDelete(items: [FileItem]) {
        let actionable = items.filter { !$0.isParentEntry }
        guard !actionable.isEmpty,
              let host = RemoteLocation.endpoint(for: activePanel.currentURL) else { return }
        let panel = activePanel
        let originURL = panel.currentURL
        let originTab = panel.activeTabID
        let side = Self.deletePanelLabel(activeSide)
        let pathLabel = RemoteLocation.displayLabel(for: activePanel.currentURL)
        let deletedIDs = Set(actionable.map(\.id))
        Task { [weak self] in
            guard let self else { return }
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = String(localized: "Permanently delete on the server?")
            let itemCount = actionable.count
            let (names, more) = Self.deletionPreview(actionable)
            alert.informativeText = side + " · " +
                String(localized: "\(itemCount) items will be deleted PERMANENTLY on “\(host.description)” (no trash on the server):\n\n\(names)\(more)\n\nLocation: \(pathLabel)")
            let deleteButton = alert.addButton(withTitle: String(localized: "Delete Permanently"))
            deleteButton.hasDestructiveAction = true
            let cancelButton = alert.addButton(withTitle: String(localized: "Cancel"))
            cancelButton.keyEquivalent = "\u{1b}"
            guard await Self.presentSheetAlert(alert) == .alertFirstButtonReturn else { return }

            self.runAsyncOperation(
                kind: .delete,
                destinationName: nil,
                operation: { _ in
                    try await RemoteFileService.shared.delete(items: actionable, host: host)
                },
                successMessage: { count in String(localized: "Permanently deleted: \(count) items") },
                completion: {
                    self.refreshAfterNetworkDelete(in: originURL, panel: panel, tab: originTab, removing: deletedIDs)
                }
            )
        }
    }

    /// Refreshes the views after a permanent deletion completes, including partial failures.
    func refreshAfterNetworkDelete(in folder: URL, panel: PanelViewModel, tab: FilePanelTab.ID, removing ids: Set<FileItem.ID>) {
        for visible in [left, right] {
            let current = visible.currentURL
            let sameMountPath = folder.isFileURL && current.isFileURL
                && folder.standardizedFileURL.path.utf8.elementsEqual(current.standardizedFileURL.path.utf8)
            guard sameMountPath || RemoteLocation.sameDirectory(current, folder) else { continue }
            // A different tab (even at the same path) has its own marks and cursor.
            // Reload intersects marks with the actual survivors, also after a partial failure.
            if visible === panel, visible.activeTabID == tab, let cursor = visible.cursorID, ids.contains(cursor),
               let next = visible.focusTargetAfterRemoving(ids) {
                visible.reload(focusURL: next, asFallback: true)
            } else {
                visible.reload()
            }
        }
    }
}
