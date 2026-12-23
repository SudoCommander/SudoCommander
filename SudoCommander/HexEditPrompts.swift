import AppKit

/// Dialogs of the hex editor (⇧F3, edit mode).
@MainActor
enum HexEditPrompts {

    /// UserDefaults key: keep a backup copy when saving (default on).
    static let keepBackupKey = "SudoCommander.HexEditor.KeepBackup"

    /// Asks before overwriting the file.
    ///
    /// The state of the backup checkbox is stored under `keepBackupKey`.
    ///
    /// - Returns: `nil` if cancelled, otherwise whether to keep a backup copy.
    static func confirmSave(fileName: String, changedBytes: Int, isProgram: Bool) -> Bool? {
        let alert = NSAlert()
        alert.messageText = String(localized: "Save changes to “\(fileName)”?")
        var info = String(localized: "Changed bytes: \(changedBytes). They are written into the file, in place. Saving cannot be undone.")
        if isProgram {
            info += "\n\n" + String(localized: """
                This file is a program or part of an app: changing it invalidates its code signature, \
                and macOS may refuse to run it.
                """)
        }
        alert.informativeText = info
        alert.alertStyle = isProgram ? .critical : .warning
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let defaults = UserDefaults.standard
        let checkbox = NSButton(checkboxWithTitle: String(localized: "Keep a backup copy (.bak)"), target: nil, action: nil)
        checkbox.state = (defaults.object(forKey: keepBackupKey) as? Bool ?? true) ? .on : .off
        checkbox.sizeToFit()
        alert.accessoryView = checkbox
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let keepBackup = checkbox.state == .on
        defaults.set(keepBackup, forKey: keepBackupKey)
        return keepBackup
    }

    /// The answer to `confirmClose(fileName:)`.
    enum CloseChoice { case save, discard, cancel }

    /// Asks what to do with unsaved changes when the view closes.
    static func confirmClose(fileName: String) -> CloseChoice {
        let alert = NSAlert()
        alert.messageText = String(localized: "Save changes to “\(fileName)” before closing?")
        alert.informativeText = String(localized: "Your changes are lost if you don’t save them.")
        alert.addButton(withTitle: String(localized: "Save …"))
        let discard = alert.addButton(withTitle: String(localized: "Don’t Save"))
        discard.hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .save
        case .alertSecondButtonReturn: return .discard
        default: return .cancel
        }
    }

    /// Shows a save error; the alert title is always "Could not save the file".
    static func showError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Could not save the file")
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.runModal()
    }
}
