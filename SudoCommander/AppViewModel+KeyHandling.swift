// Keyboard dispatch (CommanderKey -> action/cursor/clipboard/panel state),
// split out of AppViewModel.swift (file split).
import Foundation
import AppKit

extension AppViewModel {
    /// Keys that map one-to-one to a `CommanderAction`: F-keys and some ⌘ shortcuts.
    private static let functionKeyActions: [CommanderKey: CommanderAction] = [
        .f2: .rename,
        .f3: .view,
        .inspect: .inspect,
        .f4: .edit,
        .f5: .copy,
        .f6: .moveOrRename,
        .f7: .newFolder,
        .f8: .trash,
        .duplicate: .duplicate,
        .revealInFinder: .revealInFinder,
        .mirrorPath: .mirrorPathToOtherPanel,
        .compareDirectories: .compareDirectories,
        .connectServer: .connectServer
    ]

    /// Dispatches a key from the `KeyEventCatcher` or a menu item.
    ///
    /// Refused while a sheet covers the panels. During the guided tour only
    /// the tour keys work.
    ///
    /// - Parameter key: The recognized key.
    /// - Returns: Whether the key was handled; for `false` the
    ///   `KeyEventCatcher` passes the event on.
    @discardableResult
    func handleKey(_ key: CommanderKey) -> Bool {
        // Menu items (New Tab, Close Tab, the clipboard fallbacks) call in
        // here directly, also while a sheet covers the panels.
        if commandsBlockedBySheet { return false }
        if onboardingStepIndex != nil { return handleOnboardingKey(key) }
        if continueTypeAhead(key) { return true }
        if handleCursorKey(key) { return true }
        if handleClipboardKey(key) { return true }
        if handlePanelStateKey(key) { return true }
        if handleMarkingKey(key) { return true }
        if case .typeAhead(let char) = key { typeAhead(char); return true }
        if key == .placesLeft { openPlaces(.left); return true }
        if key == .placesRight { openPlaces(.right); return true }
        if key == .findText { findTextInFiles(); return true }
        if let action = Self.functionKeyActions[key] {
            perform(action)
            return true
        }
        if key == .f10 {
            confirmTerminateIfNeeded()
            return true
        }
        return false
    }

    /// Lets `+`, `-` and `*` continue a running type-ahead prefix ("link-to-…").
    ///
    /// A key other than a type-ahead character ends the prefix, so a later
    /// `+`, `-` or `*` marks again.
    ///
    /// - Returns: Whether the key extended the prefix.
    private func continueTypeAhead(_ key: CommanderKey) -> Bool {
        if let char = TypeAhead.continuation(for: key, buffer: typeAheadBuffer,
                                             lastInput: typeAheadLastInput, now: Date()) {
            typeAhead(char)
            return true
        }
        if case .typeAhead = key { return false }
        typeAheadBuffer = ""
        return false
    }

    /// Handles a key during the guided tour: Return (next), Backspace (back), Esc (skip).
    ///
    /// The `KeyEventCatcher` is first responder and forwards these keys. Esc
    /// arrives through `cancelOperation:`. Every other key that reaches
    /// `handleKey(_:)` is ignored. File and panel menu actions check the tour separately.
    private func handleOnboardingKey(_ key: CommanderKey) -> Bool {
        switch key {
        case .enter: onboardingNext(); return true
        case .backspace: onboardingBack(); return true
        case .escape: finishOnboarding(); return true
        default: return false
        }
    }

    /// Handles ⌘⌫: "Move to Trash" for the panels, "delete to the beginning of the line" in text.
    ///
    /// Menu key equivalents reach the app before the focused view, so the menu
    /// item calls this. A focused text view (field editors included) then gets
    /// the text command instead of trashing the panel selection.
    ///
    /// - Parameter firstResponder: The key window's first responder.
    func deleteShortcut(firstResponder: NSResponder?) {
        if let textView = firstResponder as? NSTextView {
            textView.deleteToBeginningOfLine(nil)
        } else {
            perform(.trash)
        }
    }

    /// Quits the app (F10 key, F10 button, menu).
    ///
    /// Refused while a sheet is open, because AppKit does not terminate with a
    /// sheet attached. The editor is a sheet, so F10 cannot discard unsaved
    /// edits. The `sourceViewerDirty` confirmation below is therefore not
    /// reached by the current callers.
    func confirmTerminateIfNeeded() {
        // AppKit does not terminate with a sheet attached; F10 is ignored then.
        guard !commandsBlockedBySheet else { return }
        guard sourceViewerDirty else {
            NSApplication.shared.terminate(nil)
            return
        }
        // The alert sheet is async: terminate from the task once the user
        // chooses "Quit".
        Task { @MainActor in
            let alert = NSAlert()
            alert.messageText = String(localized: "Unsaved changes in the editor")
            alert.informativeText = String(localized: "The source editor has unsaved changes. Quit anyway?")
            alert.alertStyle = .warning
            alert.addButton(withTitle: String(localized: "Quit"))
            let cancelButton = alert.addButton(withTitle: String(localized: "Cancel"))
            cancelButton.keyEquivalent = "\u{1b}"
            if await Self.presentSheetAlert(alert) == .alertFirstButtonReturn {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    /// Executes a cursor or navigation key on the active panel.
    ///
    /// `CursorMovePlanner` decides the move: grid rows in tile mode, page
    /// size, and ←/→ only in tile mode.
    ///
    /// - Returns: Whether the key was a cursor key; unhandled keys fall through.
    private func handleCursorKey(_ key: CommanderKey) -> Bool {
        let move = CursorMovePlanner.move(
            for: key, isGrid: viewMode == .grid,
            columns: activePanel.gridColumnCount,
            pageItems: activePanel.visibleRowCount - 1)
        switch move {
        case .delta(let delta):
            activePanel.moveCursor(delta: delta, byGridRow: viewMode == .grid && (key == .up || key == .down))
        case .first: activePanel.cursorID = activePanel.items.first?.id
        case .last: activePanel.cursorID = activePanel.items.last?.id
        case .goUp: activePanel.goUp()
        case .goBack: activePanel.goBack()
        case .goForward: activePanel.goForward()
        case .enter: activePanel.enter()
        case .unhandled: return false
        }
        return true
    }

    /// Handles the clipboard keys (⌘C, ⌘X, ⌘V).
    private func handleClipboardKey(_ key: CommanderKey) -> Bool {
        switch key {
        case .clipboardCopy: copyToClipboard()
        case .clipboardCut: cutToClipboard()
        case .clipboardPaste: pasteFromClipboard()
        default: return false
        }
        return true
    }

    /// Handles panel-state keys: panel switch (Tab), selection, tabs, search, hidden files, reload, Esc and help.
    private func handlePanelStateKey(_ key: CommanderKey) -> Bool {
        switch key {
        case .tab:
            toggleActivePanel()
        case .space:
            activePanel.toggleSelectionAtCursor()
            reportSelection(of: activePanel)
        case .toggleHidden:
            toggleHiddenFiles()
        case .reload:
            reloadActivePanel()
        case .escape:
            handleEscape()
        case .selectAll:
            activePanel.toggleSelectAllVisible()
            reportSelection(of: activePanel)
        case .newTab:
            activePanel.addTab()
            let newTabPath = activePanel.currentURL.path
            statusMessage = String(localized: "New tab: \(newTabPath)")
        case .help:
            showHelp = true
        case .closeTab:
            if activePanel.tabs.count > 1 {
                activePanel.closeTab(activePanel.activeTabID)
                statusMessage = String(localized: "Tab closed")
            } else {
                statusMessage = String(localized: "The last tab cannot be closed")
            }
        case .focusSearch:
            activePanel.focusSearch()
            statusMessage = String(localized: "Search in active panel")
        default:
            return false
        }
        return true
    }

    /// Esc: cancels a running operation or deep compare, else ends type-ahead, else stops or clears the search, else clears the selection.
    private func handleEscape() {
        if isOperationRunning || isDeepCompareActive || isFileOperationActive {
            cancelCurrentOperation()
            return
        }
        if resetTypeAhead() { return }
        if activePanel.isSearching {
            escapeSearch(on: activePanel)
        } else if !activePanel.selection.isEmpty {
            activePanel.clearSelection()
            reportSelection(of: activePanel)
        }
    }

    /// Escape on a search: the first press stops a running recursive search and
    /// keeps its matches, the next one clears the search.
    func escapeSearch(on panel: PanelViewModel) {
        if panel.stopRunningSearch() {
            statusMessage = String(localized: "Search stopped — Escape again clears it")
        } else {
            panel.clearSearch()
            // Escape leaves the content-search mode as well (⌥F7 is a
            // per-search choice); the ✕ button only clears the text.
            if panel.usesContentSearchMode { panel.searchInContent = false }
            statusMessage = String(localized: "Search reset")
        }
    }
}
