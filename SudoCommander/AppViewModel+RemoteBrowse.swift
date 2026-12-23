// Connecting to servers (SSH/SFTP) and network shares (SMB), location
// routing, volume eject and the remote view/edit round-trip, split out of
// AppViewModel.swift (file split). Deleting, renaming and
// moving live in AppViewModel+RemoteMutations.swift (higher review
// sensitivity).
import Foundation
import AppKit

extension AppViewModel {
    // MARK: - Connect, location routing, eject

    /// Opens the "Connect to Server …" dialog for the active panel (⌘K).
    func requestConnectServer() {
        connectServerRequest = ConnectServerRequest(side: activeSide)
    }

    /// Connects the panel on `side` to a host given as text and opens `path` there.
    ///
    /// An invalid address only sets a status note. A valid one continues with
    /// the `RemoteEndpoint` variant, which opens the remote home for an empty
    /// or `nil` path.
    func openRemote(host: String, path: String?, side: PanelSide) {
        guard let url = RemoteLocation.url(host: host, path: path ?? ""),
              let endpoint = RemoteLocation.endpoint(for: url) else {
            (side == .left ? left : right).invalidateDeferredNavigation()
            statusMessage = String(localized: "Invalid server address")
            return
        }
        openRemote(host: endpoint, path: path, side: side)
    }

    /// Opens `path` on `host` in the panel on `side`.
    ///
    /// A `nil` or empty path opens the remote home; a path starting with "/~"
    /// is expanded against it. Status notes and errors go to the status line
    /// only while `side` is active; otherwise an error shows in the panel.
    func openRemote(host: RemoteEndpoint, path: String?, side: PanelSide) {
        let panel = side == .left ? left : right
        activate(side)
        let connecting = String(localized: "Connecting to \(host.description) …")
        panel.resolveNavigation {
            if let path, !path.isEmpty {
                if path == "/~" || path.hasPrefix("/~/") {
                    let home = try await RemoteFileService.shared.resolveHome(host: host)
                    return RemoteLocation.expandingTildePath(path, remoteHome: home)
                }
                return path
            }
            return try await RemoteFileService.shared.resolveHome(host: host)
        } destination: { resolvedPath in
            guard let url = RemoteLocation.url(host: host, path: resolvedPath) else {
                throw RemoteOperationError(message: String(localized: "Invalid server address: \(host.description)"))
            }
            return url
        } onNavigate: { [weak self, weak panel] url in
            guard let self, self.activeSide == side else { return }
            let label = RemoteLocation.displayLabel(for: url)
            let opening = String(localized: "Opening \(label) …")
            self.statusMessage = opening
            panel?.observeNavigationLoad(at: url) { [weak self] result in
                guard let self, self.activeSide == side else { return }
                switch result {
                case .success:
                    // Only the untouched "Opening …" turns into "Connected".
                    if self.statusMessage == opening {
                        self.statusMessage = String(localized: "Connected: \(label)")
                    }
                case .failure(let error):
                    // A failure always replaces "Opening …" — the panel shows the
                    // error, the status line must not keep promising a connection.
                    self.statusMessage = String(localized: "Error: \(error.localizedDescription)")
                }
            } onInvalidated: { [weak self] in
                guard let self, self.activeSide == side,
                      self.statusMessage == opening else { return }
                self.statusMessage = String(localized: "Ready")
            }
        } onError: { [weak self, weak panel] error in
            guard let self else { return }
            if self.activeSide == side {
                self.showError(error)
            } else {
                panel?.errorMessage = error.localizedDescription
            }
        } onInvalidated: { [weak self] in
            guard let self, self.activeSide == side,
                  self.statusMessage == connecting else { return }
            self.statusMessage = String(localized: "Ready")
        }
        statusMessage = connecting
    }

    /// Shows the first URL from the Finder service "Show in SudoCommander" in the active panel.
    ///
    /// Brings the window to the front. A folder is opened; a file is shown in
    /// its folder with the cursor on it.
    func showInPanel(urls: [URL]) {
        guard let first = urls.first else { return }
        NSApp.activate(ignoringOtherApps: true)
        if let mainWindow = NSApp.windows.first(where: { $0.canBecomeMain }) {
            mainWindow.makeKeyAndOrderFront(nil)
        } else {
            // If the user closed the main window, reopen it through the responder chain.
            NSApp.sendAction(Selector(("newWindow:")), to: nil, from: nil)
            NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        }
        activePanel.focus(on: first)
        statusMessage = String(localized: "Opened from Finder: \(first.lastPathComponent)")
    }

    /// Opens a location from the title bar's path editor in the active panel.
    ///
    /// An sftp URL goes through `openRemote` (the remote home for an empty
    /// path), an SMB URL through `openSMB(smbURL:side:)`. A path into an
    /// archive enters the archive. A file shows its folder with the cursor on
    /// it. Anything else is navigated to.
    func openLocation(_ url: URL) {
        if RemoteLocation.isRemote(url) {
            guard let host = RemoteLocation.endpoint(for: url) else {
                activePanel.invalidateDeferredNavigation()
                statusMessage = String(localized: "Invalid server address")
                return
            }
            let path = RemoteLocation.remotePath(for: url)
            openRemote(host: host, path: path.isEmpty ? nil : path, side: activeSide)
        } else if SMBLocation.isSMB(url) {
            openSMB(smbURL: url, side: activeSide)
        } else if let (archive, inside) = Self.archiveLocation(url) {
            // A path typed into the path editor that leads into an archive
            // (`PathBreadcrumb.archiveTarget(forPath:)`): enter it like a folder.
            activePanel.enterArchive(archive, insidePath: inside)
        } else if url.isFileURL, (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false {
            // A file: show its folder with the cursor on it (as the Finder service does).
            activePanel.focus(on: url)
        } else {
            activePanel.navigate(to: url)
        }
    }

    /// Splits a file URL of a supported archive into the archive file and the folder inside it.
    ///
    /// - Parameter url: A location to open.
    /// - Returns: The archive file (without fragment) and the folder inside it from the URL
    ///   fragment ("" for the archive root); `nil` unless `url` is an existing regular file with
    ///   a supported archive extension.
    static func archiveLocation(_ url: URL) -> (archive: URL, inside: String)? {
        guard url.isFileURL, ArchiveService.isSupported(url),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else { return nil }
        let inside = components.fragment ?? ""
        components.fragment = nil
        guard let archive = components.url else { return nil }
        return (archive, inside)
    }

    /// Connects the panel on `side` to an SMB share.
    ///
    /// macOS mounts the share; any sign-in happens in the system dialog, and
    /// the app asks for no password. The panel then opens the local mount
    /// point (`/Volumes/…`), where everything works as for local folders.
    func openSMB(smbURL: URL, side: PanelSide) {
        let panel = side == .left ? left : right
        activate(side)
        let smbLabel = SMBLocation.displayLabel(for: smbURL)
        let connecting = String(localized: "Connecting to \(smbLabel) … (sign in via the macOS dialog if prompted)")
        let mount = smbMounter
        panel.resolveNavigation {
            try await mount(smbURL)
        } destination: { $0 } onNavigate: { [weak self, weak panel] mountURL in
            guard let self else { return }
            self.systemPlaces.refresh()
            guard self.activeSide == side else { return }
            let opening = String(localized: "Opening \(mountURL.path) …")
            self.statusMessage = opening
            panel?.observeNavigationLoad(at: mountURL) { [weak self] result in
                guard let self, self.activeSide == side,
                      self.statusMessage == opening else { return }
                switch result {
                case .success:
                    self.statusMessage = String(localized: "Connected: \(mountURL.path)")
                case .failure(let error):
                    self.statusMessage = String(localized: "Error: \(error.localizedDescription)")
                }
            } onInvalidated: { [weak self] in
                guard let self, self.activeSide == side,
                      self.statusMessage == opening else { return }
                self.statusMessage = String(localized: "Ready")
            }
        } onError: { [weak self, weak panel] error in
            guard let self else { return }
            if self.activeSide == side {
                self.showError(error)
            } else {
                panel?.errorMessage = error.localizedDescription
            }
        } onInvalidated: { [weak self] in
            guard let self, self.activeSide == side,
                  self.statusMessage == connecting else { return }
            self.statusMessage = String(localized: "Ready")
        }
        statusMessage = connecting
    }

    /// Ejects a network share (SMB/AFP) or a local external drive (SSD/USB).
    ///
    /// Reversible: a share can be reconnected with ⌘K, a drive by plugging it
    /// in again. For a physical disk all partitions are ejected, as in Finder,
    /// so it can be unplugged safely.
    func ejectVolume(_ url: URL) {
        statusMessage = String(localized: "Ejecting: \(url.lastPathComponent) …")
        // IMPORTANT: navigate panels that are on the volume (or inside it) away
        // FIRST. Otherwise the app keeps the volume "busy" and the
        // unmount blocks, or triggers hanging stale-SMB
        // reads after the unmount. Target: user folder (always present, local).
        let volPath = url.standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser
        for panel in [left, right] {
            let p = panel.currentURL
            guard !RemoteLocation.isRemote(p) else { continue }
            let cur = p.standardizedFileURL.path
            if cur == volPath || cur.hasPrefix(volPath + "/") {
                panel.navigate(to: home)
            }
        }
        // Physical (local) volumes get the full disk eject;
        // network volumes only the unmount. volumeIsLocal unknown → treat
        // as network (no disk eject — the safe variant).
        let isLocalVolume = (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) ?? false
        Task { [weak self] in
            guard let self else { return }
            do {
                try await SMBMountService.shared.unmount(url, ejectDisk: isLocalVolume)
                self.statusMessage = String(localized: "Ejected: \(url.lastPathComponent)")
                self.systemPlaces.refresh()
            } catch {
                self.statusMessage = String(localized: "Eject failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Remote file view and edit

    /// Upper limit for the remote preview — larger files should be deliberately
    /// downloaded via F5 instead of pulled automatically for display.
    private static let remoteViewMaxBytes: Int64 = 25 * 1024 * 1024 // 25 MB

    /// Downloads one remote item into `directory` via `service` and returns the local file URL.
    ///
    /// `RemoteFileService.download` stages each item in a numbered slot (`directory/0/<name>`)
    /// and collects per-item failures in `RemoteDownloadResult.failures` instead of throwing.
    /// Returning the slot URL and throwing the recorded failure keeps preview, edit and
    /// inspector aligned with the real download layout and surfaces SSH/SCP errors.
    static func downloadRemotePreview(
        item: FileItem, toDirectory directory: URL, using service: RemoteFileService
    ) async throws -> URL {
        // Remote symbolic links report no target size in the listing; check the
        // resolved target size before starting scp so a link to a multi-GB file
        // cannot bypass the 25 MB preview cap.
        if item.kind == .symbolicLink,
           let host = RemoteLocation.endpoint(for: item.url),
           let targetSize = try await service.remoteTargetSize(host: host, path: RemoteLocation.remotePath(for: item.url)),
           targetSize > Self.remoteViewMaxBytes {
            let sizeStr = ByteCountFormatter.fileSize(targetSize)
            throw RemoteOperationError(message: String(localized:
                "File too large for preview (\(sizeStr)). Please download with F5."))
        }
        let result = try await service.download(items: [item], toLocalDirectory: directory, recursive: false, progress: nil)
        if let localURL = result.downloaded.first {
            return localURL
        }
        if let failure = result.failures.first {
            throw RemoteOperationError(message: failure)
        }
        throw RemoteOperationError(message: String(localized: "Preview failed: file not found."))
    }

    /// Downloads a server file into a temporary copy and opens it.
    ///
    /// Text opens in the built-in viewer, or in the editor if `editable`.
    /// Other files open in Quick Look. On "Save" the editor uploads the copy
    /// back (`uploadEditedRemoteFile`). Files above `remoteViewMaxBytes` are
    /// refused.
    func openRemoteFile(_ item: FileItem, editable: Bool) {
        let myGen = beginViewerRequest()
        if let size = item.size, size > Self.remoteViewMaxBytes {
            let sizeStr = ByteCountFormatter.fileSize(size)
            statusMessage = String(localized: "File too large for preview (\(sizeStr)). Please download with F5.")
            return
        }
        // Unique temp subdirectory per operation (no name collision).
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SudoCommander/remote-view/\(UUID().uuidString)", isDirectory: true)
        statusMessage = editable
            ? String(localized: "Loading for editing: \(item.displayName) …")
            : String(localized: "Loading preview: \(item.displayName) …")
        let download = remotePreviewDownloader
        let inspect = remoteEditorInspector
        let remoteURL = item.url
        let task = Task { [weak self] in
            defer {
                if let self, self.remoteOpenGeneration == myGen {
                    self.remotePreviewTask = nil
                }
            }
            do {
                try Task.checkCancellation()
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let before = editable ? try? await inspect(remoteURL) : nil
                try Task.checkCancellation()
                let source = try before?.downloadItem() ?? item
                if let size = source.size, size > Self.remoteViewMaxBytes {
                    let sizeStr = ByteCountFormatter.fileSize(size)
                    throw RemoteOperationError(message: String(localized: "File too large for preview (\(sizeStr)). Please download with F5."))
                }
                let localURL = try await download(source, tempDir)
                let after = before != nil ? try? await inspect(remoteURL) : nil
                let bytes = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? NSNumber)?.int64Value
                let binding = before == after && bytes == before?.target.size ? before : nil
                // Stale open or another sheet opened meanwhile? Clean up temp and set nothing.
                guard let self, self.remoteOpenGeneration == myGen,
                      !self.commandsBlockedBySheet,
                      !Task.isCancelled else {
                    POSIXFileSystem.makeRemovable(tempDir)
                    try? FileManager.default.removeItem(at: tempDir)
                    return
                }
                guard FileManager.default.fileExists(atPath: localURL.path) else {
                    self.statusMessage = String(localized: "Preview failed: file not found.")
                    POSIXFileSystem.makeRemovable(tempDir)
                    try? FileManager.default.removeItem(at: tempDir)
                    return
                }
                let route = try FileViewerRouter.route(fileURL: localURL)
                if route == .pdfViewer || route == .richDocViewer {
                    self.showReadOnlyDocument(route, url: localURL, name: item.displayName,
                                              remoteCopy: RemoteDocumentPreview(directory: tempDir, displayName: item.displayName))
                } else if route == .sourceViewer {
                    self.showHelp = false
                    self.sourceViewerRequest = SourceViewerRequest(
                        url: localURL,
                        editable: binding != nil,
                        remoteBinding: binding, displayName: item.displayName,
                        readOnlyReason: editable && binding == nil ? RemoteEditorBinding.readOnlyNote : nil,
                        tempDirectory: tempDir)
                    self.statusMessage = self.sourceViewerRequest?.readOnlyReason ?? (binding != nil
                        ? String(localized: "Editing (remote): \(item.displayName)")
                        : String(localized: "Source (remote): \(item.displayName)"))
                } else {
                    // Other files: Quick Look, as for local F3 (see
                    // `quickLook()`). The temp copy must outlive the panel:
                    // the previous preview's copy is deleted now, this one by
                    // the next remote preview or the system's temp cleanup.
                    if let old = self.remotePreviewTempDir {
                        POSIXFileSystem.makeRemovable(old)
                        try? FileManager.default.removeItem(at: old)
                    }
                    self.remotePreviewTempDir = tempDir
                    QuickLookPreviewSource.shared.present([localURL])
                    self.statusMessage = String(localized: "Preview (remote): \(item.displayName)")
                }
            } catch is CancellationError {
                POSIXFileSystem.makeRemovable(tempDir)
                try? FileManager.default.removeItem(at: tempDir)
                return
            } catch {
                POSIXFileSystem.makeRemovable(tempDir)
                try? FileManager.default.removeItem(at: tempDir)
                guard let self, self.remoteOpenGeneration == myGen,
                      !Task.isCancelled else { return }
                self.showError(error)
            }
        }
        remotePreviewTask = task
    }

    /// Downloads a server file into a temporary copy and opens the inspector on it (⇧F3).
    ///
    /// Works like `openRemoteFile(_:editable:)`. The temporary folder travels
    /// in the request; closing the inspector sheet removes it.
    func openRemoteFileInInspector(_ item: FileItem) {
        let myGen = beginViewerRequest()
        if let size = item.size, size > Self.remoteViewMaxBytes {
            let sizeStr = ByteCountFormatter.fileSize(size)
            statusMessage = String(localized: "File too large for preview (\(sizeStr)). Please download with F5.")
            return
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SudoCommander/remote-inspect/\(UUID().uuidString)", isDirectory: true)
        statusMessage = String(localized: "Loading preview: \(item.displayName) …")
        let download = remotePreviewDownloader
        let task = Task { [weak self] in
            defer {
                if let self, self.remoteOpenGeneration == myGen {
                    self.remotePreviewTask = nil
                }
            }
            do {
                try Task.checkCancellation()
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let localURL = try await download(item, tempDir)
                guard let self, self.remoteOpenGeneration == myGen,
                      !self.commandsBlockedBySheet,
                      !Task.isCancelled else {
                    POSIXFileSystem.makeRemovable(tempDir)
                    try? FileManager.default.removeItem(at: tempDir)
                    return
                }
                guard FileManager.default.fileExists(atPath: localURL.path) else {
                    self.statusMessage = String(localized: "Preview failed: file not found.")
                    POSIXFileSystem.makeRemovable(tempDir)
                    try? FileManager.default.removeItem(at: tempDir)
                    return
                }
                self.showHelp = false
                self.inspectorRequest = FileInspectorRequest(url: localURL, tempDirectory: tempDir)
                self.statusMessage = String(localized: "Inspector (remote): \(item.displayName)")
            } catch {
                POSIXFileSystem.makeRemovable(tempDir)
                try? FileManager.default.removeItem(at: tempDir)
                guard let self, self.remoteOpenGeneration == myGen,
                      !Task.isCancelled, !(error is CancellationError) else { return }
                self.showError(error)
            }
        }
        remotePreviewTask = task
    }

    /// Uploads the copy saved in the editor back to the server.
    ///
    /// The upload replaces the remote file through a staged, atomically
    /// published copy (ADR 0013). It sends a snapshot copied synchronously
    /// first, so a second "Save" or the editor's temp cleanup cannot affect it.
    ///
    /// - Parameters:
    ///   - localTemp: The editor's saved temporary copy.
    ///   - binding: The verified selection and its physical destination at read time.
    ///   - completion: Success, a message and the binding for another save, if still safe.
    func uploadEditedRemoteFile(localTemp: URL, binding: RemoteEditorBinding,
                                completion: @escaping @MainActor (Bool, String, RemoteEditorBinding?) -> Void) {
        let remoteURL = binding.selectedURL
        guard let host = RemoteLocation.endpoint(for: remoteURL) else {
            completion(false, String(localized: "Invalid server address"), nil); return
        }
        let remotePath = RemoteLocation.remotePath(for: remoteURL)
        let remoteParent = RemoteFileService.parentPath(remotePath)
        let svc = RemoteFileService.shared
        // Create the snapshot SYNCHRONOUSLY — decouples the upload immediately from the
        // editor temp file (which could be deleted or rewritten
        // on close). File is ≤ 25 MB, the copy is quick.
        let snapshotDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SudoCommander/remote-upload/\(UUID().uuidString)", isDirectory: true)
        let snapshot = snapshotDir.appendingPathComponent(remoteURL.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: localTemp, to: snapshot)
        } catch {
            try? FileManager.default.removeItem(at: snapshotDir)
            completion(false, String(localized: "Upload error: \(error.localizedDescription)"), binding)
            return
        }
        statusMessage = String(localized: "Uploading change: \(remoteURL.lastPathComponent) …")
        Task { [weak self] in
            defer { try? FileManager.default.removeItem(at: snapshotDir) }
            guard let self else { return }
            do {
                let (next, warnings) = try await svc.saveEditedFile(snapshot, binding: binding)
                let savedLabel = RemoteLocation.displayLabel(for: remoteURL)
                self.statusMessage = String(localized: "Saved to server: \(savedLabel)")
                completion(true, ([String(localized: "Saved to server ✓")] + warnings).joined(separator: "\n"), next)
                if !warnings.isEmpty {
                    self.showWarning(String(localized: "Saved files need attention"), info: warnings.joined(separator: "\n"))
                }
                // Refresh only the panel(s) showing EXACTLY this server folder (host AND
                // path) (new mtime).
                for panel in [self.left, self.right]
                where RemoteLocation.isRemote(panel.currentURL)
                    && RemoteLocation.endpoint(for: panel.currentURL) == host
                    && [remoteParent, RemoteFileService.parentPath(binding.path)].contains(RemoteLocation.remotePath(for: panel.currentURL)) {
                    panel.reload()
                }
            } catch {
                let message = Self.editorUploadFailure(error)
                self.statusMessage = message.status
                completion(false, message.editor, binding.retained(after: error))
            }
        }
    }

    static func editorUploadFailure(_ error: Error) -> (status: String, editor: String) {
        let detail = error.localizedDescription
        if error is RemoteUploadRecoveryError || error is RemoteEditorBinding.Invalidated { return (detail, detail) }
        return (String(localized: "Upload failed: \(detail)"), String(localized: "Upload error: \(detail)"))
    }
}
