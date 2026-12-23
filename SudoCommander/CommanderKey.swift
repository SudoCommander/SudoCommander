import Foundation

/// A key press that the `KeyEventCatcher` recognized, or that a menu item sends.
///
/// `AppViewModel.handleKey(_:)` turns it into a cursor move, a panel-state
/// change or a `CommanderAction`.
enum CommanderKey: Hashable {
    case up
    case down
    case left
    case right
    case pageUp
    case pageDown
    case home
    case end
    case commandUp
    case commandDown
    case commandLeft
    case commandRight
    case enter
    case backspace
    case tab
    case space
    case escape
    case clipboardCopy
    case clipboardCut
    case clipboardPaste
    case toggleHidden
    case reload
    case selectAll
    case newTab
    case closeTab
    case duplicate
    case revealInFinder
    case focusSearch
    case mirrorPath
    case compareDirectories
    case connectServer
    case placesLeft
    case placesRight
    /// ⌥F7: find text in files.
    case findText
    /// ⇧F3: the hex/text inspector.
    case inspect
    /// F1: the keyboard help (⌘? is taken by macOS for the Help menu).
    case help
    /// F2: rename the selected item or the cursor item (Total Commander habit).
    case f2
    case f3
    case f4
    case f5
    case f6
    case f7
    case f8
    case f10
    case markPattern
    case unmarkPattern
    case invertMarks
    case markSameExtension
    /// A printable character for "typing jumps to the file".
    case typeAhead(String)
}
