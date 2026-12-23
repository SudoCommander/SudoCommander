import Foundation
import AppKit

// MARK: - Development-tool integrations ("Open in …")

/// Describes one development tool offered in the "Open in …" context submenu.
///
/// Only installed tools appear (LaunchServices lookup by bundle ID).
/// Adding a tool takes one entry in `DevToolCatalog.all`.
/// Individual tools can be hidden without UI:
///
///     defaults write io.github.sudocommander.SudoCommander \
///       SudoCommander.DevTools.Disabled -array codex vscode
struct DevTool {
    /// How the tool is launched for a folder.
    enum Launch {
        /// Build a deep link from the folder path (e.g. claude://code/new?…).
        case urlScheme((String) -> URL?)
        /// Open folder with the app (editor convention: folder = project).
        case openFolderWithApp
    }
    let id: String
    let title: String
    let bundleID: String
    let launch: Launch
}

/// A menu entry for one development tool.
///
/// Plain `Equatable` data, so the NSViewRepresentables can compare it.
struct DevToolMenuEntry: Equatable {
    let id: String
    let title: String
}

/// The catalog of supported development tools and the lookup of installed ones.
enum DevToolCatalog {
    /// All known tools; the menu sorts them by title (`menuOrder(_:)`).
    static let all: [DevTool] = [
        DevTool(id: "claude", title: "Claude Code", bundleID: "com.anthropic.claudefordesktop",
                launch: .urlScheme { AppViewModel.claudeCodeDeepLink(forFolderPath: $0) }),
        DevTool(id: "codex", title: "Codex", bundleID: "com.openai.codex", launch: .openFolderWithApp),
        DevTool(id: "vscode", title: "Visual Studio Code", bundleID: "com.microsoft.VSCode", launch: .openFolderWithApp),
        DevTool(id: "cursor", title: "Cursor", bundleID: "com.todesktop.230313mzl4w4u92", launch: .openFolderWithApp),
        DevTool(id: "zed", title: "Zed", bundleID: "dev.zed.Zed", launch: .openFolderWithApp),
        DevTool(id: "windsurf", title: "Windsurf", bundleID: "com.exafunction.windsurf", launch: .openFolderWithApp),
        DevTool(id: "antigravity", title: "Antigravity IDE", bundleID: "com.google.antigravity-ide", launch: .openFolderWithApp),
        DevTool(id: "opencode", title: "OpenCode", bundleID: "ai.opencode.desktop", launch: .openFolderWithApp)
    ]

    /// `UserDefaults` key holding the IDs of tools the user has hidden.
    static let disabledKey = "SudoCommander.DevTools.Disabled"

    /// Returns the tools that are installed and not hidden by the user.
    ///
    /// Installation is checked via a LaunchServices lookup by bundle ID; hidden tools
    /// are listed under `disabledKey`.
    ///
    /// - Returns: The matching tools in menu order (see `menuOrder(_:)`).
    static func installed() -> [DevTool] {
        let disabled = Set(UserDefaults.standard.stringArray(forKey: disabledKey) ?? [])
        return menuOrder(all.filter { tool in
            !disabled.contains(tool.id)
                && NSWorkspace.shared.urlForApplication(withBundleIdentifier: tool.bundleID) != nil
        })
    }

    /// Sorts tools alphabetically by title for the "Open in …" submenu.
    ///
    /// The tools are peers, so alphabetical order is easiest to scan — unlike
    /// command groups, which follow frequency and workflow.
    static func menuOrder(_ tools: [DevTool]) -> [DevTool] {
        tools.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }
}
