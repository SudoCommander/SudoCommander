import Foundation

/// A command that `AppViewModel.perform(_:)` runs on the active panel.
///
/// Keys (`CommanderKey`), menu items and context menus map to these cases.
enum CommanderAction {
    case view
    /// Opens the hex/text inspector (⇧F3).
    case inspect
    case packArchive
    case extractArchive
    case edit
    case copy
    case moveOrRename
    case rename
    case copyName
    case copyNameAndPath
    /// Shows the item in its enclosing folder inside the panel ("Show in Enclosing Folder").
    case revealInFolder
    case duplicate
    case revealInFinder
    /// Opens Finder's "Get Info" window (⌘I in Finder).
    case getInfo
    case newFolder
    case trash
    case terminalHere
    /// Opens the panel's folder in Claude Code (deep link).
    case claudeCodeHere
    case mirrorPathToOtherPanel
    case compareDirectories
    /// Opens the "Synchronize Directories" dialog with the active panel as the source; local folders only.
    case synchronizeDirectories
    /// Opens the "Connect to Server …" dialog (SSH/SFTP or SMB) for the active panel.
    case connectServer
}
