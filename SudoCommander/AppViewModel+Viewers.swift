// F3, ⇧F3 and F4 viewer and editor launchers,
// split out of AppViewModel.swift (file split).
import Foundation
import AppKit

extension AppViewModel {
    /// Whether a viewer sheet that supports `ZoomControls` (⌘0) is currently open.
    var hasZoomableViewerOpen: Bool {
        sourceViewerRequest != nil || pdfViewerRequest != nil
            || richDocViewerRequest != nil || inspectorRequest != nil
    }

    /// Context-sensitive ⌘0: resets zoom in an open viewer sheet; otherwise confirms quit.
    func performQuitOrZoomResetCommand() {
        if hasZoomableViewerOpen {
            viewerZoomResetToken &+= 1
            return
        }
        guard !commandsBlockedBySheet else { return }
        confirmTerminateIfNeeded()
    }

    /// Tracks whether `side`'s Column Navigator popover is open without cross-panel close/open races.
    func setColumnNavigatorOpen(_ isOpen: Bool, for side: PanelSide) {
        if isOpen {
            columnNavigatorSides.insert(side)
        } else {
            columnNavigatorSides.remove(side)
        }
        isColumnNavigatorOpen = !columnNavigatorSides.isEmpty
    }

    /// Starts a new viewer request: bumps `remoteOpenGeneration` and cancels a pending remote download.
    ///
    /// - Returns: The new generation, which a remote download checks before it
    ///   shows its result.
    @discardableResult
    func beginViewerRequest() -> Int {
        remoteOpenGeneration &+= 1
        remotePreviewTask?.cancel()
        remotePreviewTask = nil
        return remoteOpenGeneration
    }

    /// Opens the selected item (or the cursor item) in the fitting viewer (F3).
    ///
    /// `FileViewerRouter` picks the PDF viewer, the source viewer, the rich
    /// document viewer or Quick Look. Server files are downloaded first.
    ///
    /// - Throws: A localized error when the file cannot be read due to missing permissions.
    func quickLook(approvedFile: FileItem? = nil) throws {
        beginViewerRequest()
        let items = approvedFile.map { [$0] } ?? activePanel.selectedOrCursorItems
        // The WHICH-viewer decision (semantic cascade order: PDF before the
        // text heuristic, rich docs before Quick Look) lives in the pure,
        // tested FileViewerRouter. PDF recognition precedes the text probe.
        guard let first = items.first, let target = viewerTarget(for: first) else { return }
        let route = try FileViewerRouter.route(fileURL: target.url, isRemote: first.isRemote,
                                               isDirectoryLike: first.isDirectoryLike)
        switch route {
        case .nothing, .skipRemoteDirectory:
            return
        case .remoteDownload:
            // Remote file: first load into a temporary local copy, then
            // display (sftp:// cannot be read directly).
            openRemoteFile(items[0], editable: false)
        case .pdfViewer, .richDocViewer:
            showReadOnlyDocument(route, url: target.url, name: first.displayName,
                                 findText: activePanel.activeContentSearchText)
        case .sourceViewer:
            showHelp = false
            sourceViewerRequest = SourceViewerRequest(url: target.url, editable: false,
                                                      findText: activePanel.activeContentSearchText)
            statusMessage = String(localized: "Source: \(items[0].displayName)")
        case .quickLookPanel:
            // Real Quick Look (`QLPreviewPanel`), not `qlmanage -p`: that is a
            // debug tool with a "[DEBUG]" title, its own process and focus
            // stealing, and it sometimes renders incorrectly.
            var urls = items.map(\.url)
            if target.isAlias { urls[0] = target.url }
            QuickLookPreviewSource.shared.present(urls)
            statusMessage = String(localized: "Preview: \(urls.count) items")
        }
    }

    /// A typed document request never carries a text-editor binding or a save closure.
    func showReadOnlyDocument(_ route: ViewerRoute, url: URL, name: String, findText: String? = nil,
                              remoteCopy: RemoteDocumentPreview? = nil) {
        switch route {
        case .pdfViewer:
            pdfViewerRequest = PDFViewerRequest(url: url, findText: findText, remoteCopy: remoteCopy)
            statusMessage = String(localized: "PDF: \(name)")
        case .richDocViewer:
            richDocViewerRequest = RichDocViewerRequest(url: url, findText: findText, remoteCopy: remoteCopy)
            statusMessage = String(localized: "Document: \(name)")
        default: return
        }
        showHelp = false
    }

    /// Resolve a Finder alias only for an explicit local F3/F4. Classification,
    /// search, downloads and the hex inspector must never follow bookmarks.
    private func viewerTarget(for item: FileItem) -> (url: URL, isAlias: Bool)? {
        guard item.url.isFileURL, item.kind == .alias || item.kind == .symbolicLink else {
            return (item.url, false)
        }
        let url = item.url.resolvingSymlinksInPath()
        let source = try? url.resourceValues(forKeys: [.isAliasFileKey, .volumeIsLocalKey])
        if item.kind == .symbolicLink && source?.isAliasFile != true { return (url, false) }
        guard source?.volumeIsLocal == true, source?.isAliasFile == true,
              let resolved = try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]),
              resolved.isFileURL else { return unavailableAlias() }
        let file = resolved.resolvingSymlinksInPath()
        guard let facts = try? file.resourceValues(forKeys: [.volumeIsLocalKey, .isRegularFileKey, .isAliasFileKey]),
              facts.volumeIsLocal == true, facts.isRegularFile == true, facts.isAliasFile != true else {
            return unavailableAlias()
        }
        return (file, true)
    }

    private func unavailableAlias() -> (url: URL, isAlias: Bool)? {
        statusMessage = String(localized: "Cannot open this alias. Select the original local file.")
        return nil
    }

    /// Opens the hex/text inspector (⇧F3) for the selected item or the cursor item.
    ///
    /// Works on any regular file, PDFs, images and binaries included; a
    /// symbolic link counts by its target. Server files are downloaded first.
    /// Directories are skipped. Other non-regular files are refused with a
    /// status message.
    func openInspector() {
        beginViewerRequest()
        guard let item = activePanel.selectedOrCursorItems.first, !item.isDirectoryLike else { return }
        if item.isRemote {
            // Same download route as F3.
            openRemoteFileInInspector(item)
            return
        }
        // The inspector reads the file on the main thread when it appears. On a
        // FIFO or device that read blocks until a writer comes, freezing the
        // app. Resource values describe a link itself, so resolve it first.
        let resolved = item.url.resolvingSymlinksInPath()
        guard (try? resolved.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
            statusMessage = String(localized: "“\(item.displayName)” is not a regular file.")
            return
        }
        showHelp = false
        inspectorRequest = FileInspectorRequest(url: item.url, findText: activePanel.activeContentSearchText)
        statusMessage = String(localized: "Inspector: \(item.displayName)")
    }

    /// Opens the selected item (or the cursor item) for editing (F4).
    ///
    /// Text files open in the built-in editor. Server text files are downloaded
    /// first, and "Save" uploads them back. Other local files open in their
    /// default app.
    ///
    /// - Throws: A localized error when the file cannot be read due to missing permissions.
    func edit(approvedFile: FileItem? = nil, openExternally: (URL) -> Void = { _ = NSWorkspace.shared.open($0) }) throws {
        beginViewerRequest()
        guard let item = approvedFile ?? activePanel.selectedOrCursorItems.first else { return }
        // Remote file: load into a temp copy, open editable — "Save"
        // uploads the change back to the server (line endings/permissions are
        // preserved). Text files only; binary falls back in openRemoteFile to a
        // read-only preview.
        if item.isRemote {
            guard !item.isDirectoryLike else { return }
            openRemoteFile(item, editable: true)
            return
        }
        // Text-like files open in the built-in editor (encoding-preserving,
        // stale-file-checked). Everything else falls back to the system
        // default app via NSWorkspace.
        guard let target = viewerTarget(for: item) else { return }
        if !item.isDirectoryLike, try TextFileClassifier.kindForOpening(of: target.url) == .text {
            showHelp = false
            sourceViewerRequest = SourceViewerRequest(url: target.url, editable: true,
                                                      findText: activePanel.activeContentSearchText)
            statusMessage = String(localized: "Edit source: \(item.displayName)")
            return
        }
        guard approvedFile == nil else {
            statusMessage = String(localized: "Use F4 to open this file in its default app.")
            return
        }
        guard !target.isAlias else {
            statusMessage = String(localized: "To edit this type of file, open the original.")
            return
        }
        activePanel.prepareFindForExternalOpen()
        openExternally(item.url)
        statusMessage = String(localized: "Opened: \(item.displayName)")
    }
}
