// Local file commands: copy name/path, reveal, get info, new folder,
// trash routing -- split out of AppViewModel.swift (file split).
import Foundation
import AppKit

extension AppViewModel {
    /// Copies the names of the selected items (or the cursor item) to the pasteboard, one per line.
    func copyName() {
        let items = activePanel.selectedOrCursorItems.filter { !$0.isParentEntry }
        guard !items.isEmpty else { return }

        let names = items.map(\.name).joined(separator: "\n")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(names, forType: .string)
        let itemCount = items.count
        statusMessage = items.count == 1
            ? String(localized: "Name copied: \(names)")
            : String(localized: "Names copied: \(itemCount) items")
    }

    /// Copies the full paths of the selected items (or the cursor item) to the pasteboard, one per line.
    func copyNameAndPath() {
        let items = activePanel.selectedOrCursorItems.filter { !$0.isParentEntry }
        guard !items.isEmpty else { return }

        let paths = items.map(\.url.path).joined(separator: "\n")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(paths, forType: .string)
        let itemCount = items.count
        statusMessage = items.count == 1
            ? String(localized: "Path copied: \(paths)")
            : String(localized: "Paths copied: \(itemCount) items")
    }

    /// Shows the single selected item in its enclosing folder: the panel opens that folder with the cursor on the item.
    ///
    /// Useful for a recursive search hit ("Show in Enclosing Folder"). Not to
    /// be confused with `revealInFinder()`.
    func revealInFolder() {
        let items = activePanel.selectedOrCursorItems.filter { !$0.isParentEntry }
        guard items.count == 1, let item = items.first else {
            statusMessage = String(localized: "Please select exactly one item for “Show in Enclosing Folder”")
            return
        }

        activePanel.revealInParent(item)
        let parentPath = item.url.deletingLastPathComponent().path
        statusMessage = String(localized: "Switched to: \(parentPath)")
    }

    /// Shows the selected items (or the cursor item) in Finder.
    ///
    /// - A single folder opens in Finder.
    /// - A single file or several items are selected in their parent folder
    ///   (`activateFileViewerSelecting(_:)`, the standard "Reveal in Finder").
    /// - Without any item, Finder opens the panel's folder.
    ///
    /// Not available in a server panel.
    func revealInFinder() {
        guard !activePanel.isRemote else {
            statusMessage = String(localized: "Remote files cannot be revealed in Finder")
            return
        }
        let items = activePanel.selectedOrCursorItems.filter { !$0.isParentEntry }
        if items.isEmpty {
            NSWorkspace.shared.open(activePanel.currentURL)
            let folderName = activePanel.currentURL.lastPathComponent
            statusMessage = String(localized: "Opened in Finder: \(folderName)")
            return
        }
        if items.count == 1, let item = items.first, item.isDirectoryLike {
            NSWorkspace.shared.open(item.url)
            statusMessage = String(localized: "Opened in Finder: \(item.displayName)")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting(items.map(\.url))
        let itemCount = items.count
        statusMessage = items.count == 1
            ? String(localized: "Revealed in Finder: \(items[0].displayName)")
            : String(localized: "Revealed in Finder: \(itemCount) items")
    }

    /// Opens Finder's "Get Info" window (⌘I in Finder) for the selected items.
    ///
    /// Without an item, it opens the window for the panel's folder. Server and
    /// archive entries have no local file, so they are skipped.
    func getInfo() {
        guard !activePanel.isRemote else {
            statusMessage = String(localized: "Finder information is not available for remote files")
            return
        }
        let items = activePanel.selectedOrCursorItems
            .filter { !$0.isParentEntry && !$0.isRemote && !$0.isArchiveEntry }
        let urls: [URL] = items.isEmpty ? [activePanel.currentURL] : items.map(\.url)
        guard !urls.isEmpty else { return }
        showFinderGetInfo(for: urls)
    }

    private func showFinderGetInfo(for urls: [URL]) {
        // Apple event to the Finder: open one "Get Info" window per file.
        // Script assembly + path escaping live in the pure, tested
        // FinderInfoScriptBuilder.
        let source = FinderInfoScriptBuilder.source(forPaths: urls.map(\.path))
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error {
            let msg = error["NSAppleScriptErrorMessage"] as? String ?? String(localized: "Finder control denied")
            statusMessage = String(localized: "Get Info failed: \(msg)")
        } else {
            let urlCount = urls.count
            statusMessage = urls.count == 1
                ? String(localized: "Get Info: \(urls[0].lastPathComponent)")
                : String(localized: "Get Info: \(urlCount) items")
        }
    }


    /// Asks for a name and creates a folder in the active panel (F7).
    ///
    /// A server panel uses `newFolderRemote()`. A rejected name reopens the
    /// dialog after the error sheet.
    ///
    /// - Throws: Nothing in practice; errors are shown in sheets.
    func newFolder() throws {
        if activePanel.isRemote {
            newFolderRemote()
            return
        }
        // The prompt is an async sheet, so the work runs in a Task. The folder
        // is captured now: while the sheet is up, the Finder service ("Show in
        // SudoCommander") can still move the panel to another folder.
        let parent = activePanel.currentURL
        Task { [weak self] in
            guard let self else { return }
            // A rejected name ("bad/name", ".") comes back in the prompt: the
            // error sheet is awaited, then the dialog reopens with the input.
            var proposedName = String(localized: "New Folder")
            while true {
                guard let name = await self.prompt(
                    title: String(localized: "New Folder"),
                    message: String(localized: "Folder name:"),
                    defaultValue: proposedName
                ) else { return }
                // Catch empty names here: `createFolder` silently does nothing
                // for them, and the status line would claim a created folder.
                let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedName.isEmpty else {
                    self.statusMessage = String(localized: "No folder name entered")
                    return
                }
                do {
                    try self.operations.createFolder(named: trimmedName, in: parent)
                    // Set focus on the new folder instead of jumping to the list
                    // start (analogous to rename).
                    let newFolderURL = parent.appendingPathComponent(trimmedName)
                    self.reloadPanels(showing: parent, focusURL: newFolderURL)
                    self.statusMessage = String(localized: "Folder created: \(trimmedName)")
                    return
                } catch {
                    await self.presentError(error)
                    proposedName = name
                }
            }
        }
    }

    /// Keep a search hit distinguishable from a namesake in another folder.
    static func deletionPreview(_ items: [FileItem], showPaths: Bool = false) -> (names: String, more: String) {
        let names = items.prefix(12).map { item in
            let name = showPaths || item.isRecursiveSearchResult ? item.url.path : item.name
            return "• " + name.components(separatedBy: .newlines).joined(separator: " ")
        }.joined(separator: "\n")
        let remaining = items.count - 12
        if remaining == 1 { return (names, String(localized: "\n… and 1 more item")) }
        return (names, remaining > 1 ? String(localized: "\n… and \(remaining) more") : "")
    }

    static func deletePanelLabel(_ side: PanelSide) -> String {
        side == .left ? String(localized: "Left") : String(localized: "Right")
    }

    /// Identify the panel and items captured at F8, even if focus changes before presentation.
    static func trashConfirmation(items: [FileItem], side: PanelSide) -> NSAlert {
        let alert = NSAlert()
        let itemCount = items.count
        let panel = deletePanelLabel(side)
        let (names, more) = deletionPreview(items)
        let summary = String(localized: "\(itemCount) items will be moved to the Trash.")
        alert.messageText = String(localized: "Move to Trash?")
        alert.informativeText = "\(panel) · \(summary)\n\n\(names)\(more)"
        alert.addButton(withTitle: String(localized: "Trash"))
        let cancelButton = alert.addButton(withTitle: String(localized: "Cancel"))
        cancelButton.keyEquivalent = "\u{1b}"
        return alert
    }

    /// Moves the selected items to the Trash after a confirmation (F8).
    ///
    /// Server panels and volumes without a Trash delete permanently instead,
    /// after a red warning.
    ///
    /// - Throws: Nothing in practice; errors are shown in sheets.
    func startTrash() throws {
        let items = activePanel.selectedOrCursorItems
        guard !items.isEmpty else {
            // F8 on ".." gets a status note instead of silence.
            statusMessage = String(localized: "Nothing selected")
            return
        }
        guard !refuseWhileFileOperationActive() else { return }

        if activePanel.isRemote {
            startRemoteDelete(items: items)
            return
        }

        switch localDeleteRoute(for: items) {
        case .mixed:
            showWarning(String(localized: "Nothing was deleted."),
                        info: String(localized: "Some items have no Trash. Select them separately to avoid a partial deletion."))
            return
        case .permanent:
            startNetworkVolumeDelete(items: items)
            return
        case .trash:
            break
        }

        // The confirmation sheet is async, so a Task runs it; the trash itself
        // runs in `runAsyncOperation`. The cursor then lands on a neighbour of
        // the removed items (Norton Commander), computed from the current list.
        let panel = activePanel
        let originURL = panel.currentURL
        let side = activeSide
        let focusAfterRemoval = panel.focusTargetAfterRemoving(Set(items.map(\.id)))
        Task { [weak self] in
            guard let self else { return }

            let alert = Self.trashConfirmation(items: items, side: side)
            guard await Self.presentSheetAlert(alert) == .alertFirstButtonReturn else { return }

            let operations = self.operations
            self.runAsyncOperation(
                kind: .delete,
                destinationName: String(localized: "Trash"),
                operation: { progress in
                    try await operations.trash(items: items, progress: progress)
                },
                successMessage: { count in String(localized: "Moved to Trash: \(count) items") },
                completion: { [weak self] in
                    if panel.currentURL == originURL {
                        panel.selection.removeAll()
                    }
                    self?.reloadPanels(showing: originURL, focusURL: focusAfterRemoval)
                }
            )
        }
    }
}
