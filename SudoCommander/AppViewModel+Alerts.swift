// Generic alert/prompt infrastructure (sheet-based, macOS 15+ focus-safe),
// split out of AppViewModel.swift (file split).
import Foundation
import AppKit

/// Track edits, not selection/focus changes or the normalization of a displayed preset.
final class PromptTextField: NSTextField {
    private(set) var hasTextEdits = false

    override func textDidChange(_ notification: Notification) {
        hasTextEdits = true
        super.textDidChange(notification)
    }
}

/// Text state shared by the rename answer and the deferred initial selection.
enum PromptTextState {
    static func acceptedRename(preset: String, field: String, edited: Bool) -> String {
        edited ? field : preset
    }

    static func initialRanges(preset: String, editor: String, edited: Bool, selectBaseName: Bool)
        -> (selection: NSRange?, end: NSRange)? {
        guard !edited, editor.utf8.elementsEqual(preset.utf8) else { return nil }
        let full = editor as NSString
        let base = full.deletingPathExtension as NSString
        let selection = selectBaseName && base.length > 0 && base.length < full.length
            ? NSRange(location: 0, length: base.length) : nil
        return (selection, NSRange(location: full.length, length: 0))
    }
}

extension AppViewModel {
    /// Shows `alert` as a sheet on the app window and returns the chosen button.
    ///
    /// A sheet takes the key window from its parent, so Return and Esc work at
    /// once. `runModal()` is avoided: on macOS 15 and later its alerts do not
    /// reliably become key while the app is not frontmost, and
    /// `NSApp.activate(...)` does not fix that reliably. Only if no window is
    /// found does it fall back to `runModal()`.
    ///
    /// - Parameters:
    ///   - alert: The alert to show.
    ///   - window: The parent window; `nil` picks the key window, then the
    ///     main window, then the first visible window.
    /// - Returns: The response of the button the user chose.
    @MainActor
    static func presentSheetAlert(_ alert: NSAlert, on window: NSWindow? = nil) async -> NSApplication.ModalResponse {
        // Prefer a normal main window so alerts never attach to a transient
        // popover (such as the Column Navigator) or helper panel.
        let mainKeyWindow = NSApp.keyWindow.flatMap {
            $0.canBecomeMain && !$0.isExcludedFromWindowsMenu ? $0 : nil
        }
        let parent = window
            ?? mainKeyWindow
            ?? NSApp.mainWindow
            ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain && !$0.isExcludedFromWindowsMenu })
            ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeKey && !$0.isExcludedFromWindowsMenu })

        // Keyboard focus and the default button must agree. With Full Keyboard
        // Access the focus ring could otherwise sit on "Cancel" while Return
        // fires "Trash". A prompt keeps the focus in its text field.
        // `initialFirstResponder` alone is not enough, so the focus is set
        // again after presentation (`focusAfterPresentation`).
        var stopFocusing: () -> Void = {}
        if !(alert.window.initialFirstResponder is NSTextField), let defaultButton = defaultButton(of: alert) {
            alert.window.initialFirstResponder = defaultButton
            stopFocusing = focusAfterPresentation(defaultButton, in: alert.window)
        }
        defer { stopFocusing() }
        if let parent {
            return await alert.beginSheetModal(for: parent)
        }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }

    /// The button Return fires: the first one, unless another button took the
    /// Return key equivalent (Skip for a newer destination file).
    static func defaultButton(of alert: NSAlert) -> NSButton? {
        alert.buttons.first { $0.keyEquivalent == "\r" } ?? alert.buttons.first
    }

    /// Moves the keyboard focus to `button` once `window` is on screen.
    ///
    /// The focus is set on the next run-loop turn and whenever the window
    /// becomes key; that is when AppKit applies its own first-responder choice.
    /// NSAlert replaces `initialFirstResponder` during presentation, so both
    /// are set again.
    ///
    /// - Returns: A closure that removes the observer; run it when the
    ///   presentation ends.
    private static func focusAfterPresentation(_ button: NSButton, in window: NSWindow) -> () -> Void {
        DispatchQueue.main.async { [weak button] in
            guard let button, let window = button.window, window.isVisible else { return }
            window.initialFirstResponder = button
            window.makeFirstResponder(button)
        }
        let observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak button] _ in
            guard let button, let window = button.window else { return }
            window.initialFirstResponder = button
            window.makeFirstResponder(button)
        }
        return { NotificationCenter.default.removeObserver(observer) }
    }

    /// Shows a warning sheet with an OK button.
    ///
    /// Used for checks before an operation (e.g. source equals target folder)
    /// and for notices after one. Unlike a batch error it has no "partially
    /// failed" framing. Return closes it.
    ///
    /// - Parameters:
    ///   - message: The alert's message text.
    ///   - info: The informative text, or `nil`.
    ///   - updateStatus: Whether `message` also replaces the status line.
    func showWarning(_ message: String, info: String? = nil, updateStatus: Bool = true) {
        let alert = Self.makeWarningAlert(message, info: info, status: &statusMessage, updateStatus: updateStatus)
        Task { @MainActor in
            _ = await Self.presentSheetAlert(alert)
        }
    }

    /// Builds the warning alert and, if `updateStatus`, writes `message` to `status`.
    ///
    /// Separate from `showWarning(_:info:updateStatus:)`, so tests need neither
    /// a modal sheet nor an `AppViewModel` that restores the user's panel tabs.
    static func makeWarningAlert(_ message: String, info: String?, status: inout String, updateStatus: Bool) -> NSAlert {
        if updateStatus { status = message }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        if let info { alert.informativeText = info }
        alert.addButton(withTitle: String(localized: "OK"))
        return alert
    }

    /// Shows the recovery details that `error` carries, without touching the status line; does nothing if there are none.
    func showRemoteRecoveryDetails(for error: Error) {
        let details = FileOperationBatchError.recoveryDetails(for: error)
        if !details.isEmpty {
            showWarning(String(localized: "Remote files need attention"), info: details.joined(separator: "\n"), updateStatus: false)
        }
    }

    /// Shows a text-input sheet and returns the input, or `nil` on Cancel.
    ///
    /// Tests answer through `promptOverride`.
    ///
    /// - Parameters:
    ///   - title: The alert's message text.
    ///   - message: The informative text; empty for none.
    ///   - defaultValue: The preset text, selected.
    ///   - width: The width of the text field.
    ///   - revealPathEnd: Scrolls the field to the end of the text, so a long
    ///     path shows its last part.
    ///   - selectBaseName: Selects only the name without its extension, as
    ///     Finder does, and also scrolls to the end.
    func prompt(title: String, message: String, defaultValue: String,
                        width: CGFloat = 320, revealPathEnd: Bool = false,
                        selectBaseName: Bool = false) async -> String? {
        if let promptOverride { return await promptOverride(title, message, defaultValue) }
        let alert = NSAlert()
        alert.messageText = title
        if !message.isEmpty { alert.informativeText = message }
        alert.addButton(withTitle: String(localized: "OK"))
        let cancelButton = alert.addButton(withTitle: String(localized: "Cancel"))
        cancelButton.keyEquivalent = "\u{1b}"

        let input = PromptTextField(frame: NSRect(x: 0, y: 0, width: width, height: 24))
        input.stringValue = defaultValue
        // SINGLE-LINE + horizontally scrolling — otherwise a long path wraps to
        // a second line instead of scrolling.
        input.usesSingleLineMode = true
        input.lineBreakMode = .byClipping
        input.cell?.isScrollable = true
        input.cell?.wraps = false
        alert.accessoryView = input
        // The text field selects the default value and is first responder
        // as soon as the sheet appears — the user can type immediately.
        alert.window.initialFirstResponder = input
        input.selectText(nil)

        // The field editor only exists once the sheet appears → delay the adjustment
        // briefly (otherwise no effect).
        if selectBaseName || revealPathEnd {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                guard input.window?.isVisible == true, let editor = input.currentEditor() else { return }
                guard let ranges = PromptTextState.initialRanges(preset: defaultValue, editor: editor.string,
                                                                 edited: input.hasTextEdits, selectBaseName: selectBaseName) else { return }
                if let selection = ranges.selection { editor.selectedRange = selection }
                // In BOTH cases scroll to the END — for long names/paths this
                // keeps the end (file name/extension) visible instead of the start. Must
                // run AFTER setting the selection (selection is preserved).
                editor.scrollRangeToVisible(ranges.end)
            }
        }

        let response = await Self.presentSheetAlert(alert)
        guard response == .alertFirstButtonReturn else { return nil }
        return selectBaseName
            ? PromptTextState.acceptedRename(preset: defaultValue, field: input.stringValue, edited: input.hasTextEdits)
            : input.stringValue
    }

    /// Writes "Error: …" to the status line and shows `error` as a sheet, without waiting for it.
    func showError(_ error: Error) {
        statusMessage = String(localized: "Error: \(error.localizedDescription)")
        // Error alerts as a sheet, so Return to close works directly.
        Task { @MainActor in
            await presentError(error)
        }
    }

    /// A yes/no sheet: `confirmTitle` is the default button, Cancel (Esc) the other.
    func confirm(title: String, message: String, confirmTitle: String) async -> Bool {
        if let confirmationOverride { return await confirmationOverride(title) }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: confirmTitle)
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        cancel.keyEquivalent = "\u{1b}"
        return await Self.presentSheetAlert(alert) == .alertFirstButtonReturn
    }

    /// Like `showError`, but returns when the sheet is closed — for flows
    /// that reopen a dialog afterwards (New Folder after a rejected name).
    func presentError(_ error: Error) async {
        statusMessage = String(localized: "Error: \(error.localizedDescription)")
        if let errorPresenterOverride {
            await errorPresenterOverride(error)
            return
        }
        _ = await Self.presentSheetAlert(NSAlert(error: error))
    }
}
