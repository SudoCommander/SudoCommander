// Terminal and development-tool launching (incl. claude:// deep link),
// split out of AppViewModel.swift (file split).
// refreshInstalledDevTools stays in the core file: it writes the
// @Published private(set) installedDevTools cache.
import Foundation
import AppKit

extension AppViewModel {
    /// Opens a Terminal window in the active panel's folder.
    ///
    /// - Throws: `FileOperationError` for a server or archive panel; the error
    ///   of `Process.run()` if `/usr/bin/open` cannot be started.
    func openTerminalHere() throws {
        guard !activePanel.isRemote, !activePanel.isInArchive else {
            throw FileOperationError(
                message: String(localized: "Terminal can only be opened for local folders")
            )
        }
        let folderURL = activePanel.currentURL
        // `open -a Terminal <dir>` opens exactly one window in that folder,
        // even on a cold start. AppleScript's `do script` would open a second
        // window next to Terminal's startup window.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", "Terminal", folderURL.path]
        // `open` exits non-zero if Terminal.app is missing (renamed, blocked by
        // MDM). The handler then replaces the success message.
        process.terminationHandler = { proc in
            guard proc.terminationStatus != 0 else { return }
            Task { @MainActor [weak self] in
                self?.statusMessage = String(localized: "Terminal could not be opened — is Terminal.app present?")
            }
        }
        try process.run()
        statusMessage = String(localized: "Terminal opened: \(folderURL.path)")
    }

    /// Builds the `claude://code/new?folder=<path>` deep link that starts a Claude Code session in a folder.
    ///
    /// The Claude desktop app opens it in its Code area (not Cowork) as a new
    /// local-agent-mode session with the folder as `userSelectedFolder`. On
    /// the first call in a folder, Claude asks once for folder access.
    ///
    /// Besides `.urlQueryAllowed`, `&`, `=` and `+` are encoded:
    /// `.urlQueryAllowed` lets them through, and a path like "/R&D/Project"
    /// would split the query (`&D/Project` read as a second parameter).
    ///
    /// - Parameter path: The folder path.
    /// - Returns: The deep link, or `nil` if the path cannot be encoded.
    nonisolated static func claudeCodeDeepLink(forFolderPath path: String) -> URL? {
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+"))
        guard let encoded = path.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "claude://code/new?folder=\(encoded)")
    }

    /// Opens the active panel's folder in a tool from `DevToolCatalog`.
    ///
    /// Claude gets a deep link. Other tools (Codex, VS Code, Cursor, …) open
    /// the folder with their app. A missing app produces a clear status
    /// message instead of a false success.
    ///
    /// - Parameter id: The tool's identifier in `DevToolCatalog`.
    func openInDevTool(id: String) {
        guard let tool = DevToolCatalog.all.first(where: { $0.id == id }) else { return }
        // Local folders only: in an archive or server panel, `currentURL` is a
        // virtual or server path that a local tool cannot open. The "Open in …"
        // menus call this directly, bypassing the archive guard in
        // `perform(_:)`, so the check is made here.
        guard !activePanel.isInArchive, !activePanel.isRemote else {
            statusMessage = String(localized: "“Open in …” is only available for local folders.")
            return
        }
        let folderURL = activePanel.currentURL
        switch tool.launch {
        case .urlScheme(let makeURL):
            guard let deepLink = makeURL(folderURL.path),
                  NSWorkspace.shared.urlForApplication(toOpen: deepLink) != nil,
                  NSWorkspace.shared.open(deepLink) else {
                statusMessage = String(localized: "\(tool.title) could not be opened — is the app installed?")
                return
            }
            statusMessage = String(localized: "\(tool.title): \(folderURL.path) opened")
        case .openFolderWithApp:
            guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: tool.bundleID) else {
                statusMessage = String(localized: "\(tool.title) is not installed.")
                return
            }
            // Report success only AFTER a successful start — the launch is
            // asynchronous and can still fail.
            statusMessage = String(localized: "Opening \(tool.title) …")
            NSWorkspace.shared.open([folderURL], withApplicationAt: appURL,
                                    configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
                Task { @MainActor in
                    if let error {
                        self?.statusMessage = String(localized: "\(tool.title) could not be opened: \(error.localizedDescription)")
                    } else {
                        self?.statusMessage = String(localized: "\(tool.title): \(folderURL.path) opened")
                    }
                }
            }
        }
    }
}
