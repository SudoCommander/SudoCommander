// Typing jumps to the file: letters typed in quick succession move the
// cursor to the first matching name (see TypeAhead).
import Foundation

extension AppViewModel {
    /// Extends the type-ahead prefix with `char` and moves the cursor to the first matching name.
    ///
    /// - Parameters:
    ///   - char: The typed character.
    ///   - now: The time of the keystroke; tests pass a fixed date.
    func typeAhead(_ char: String, now: Date = Date()) {
        typeAheadBuffer = TypeAhead.nextBuffer(typeAheadBuffer, lastInput: typeAheadLastInput, char: char, now: now)
        typeAheadLastInput = now
        let prefix = typeAheadBuffer
        if let id = TypeAhead.match(in: activePanel.items, prefix: prefix) {
            activePanel.setCursor(id)
            statusMessage = String(localized: "Jump to: \(prefix)")
        } else {
            statusMessage = String(localized: "No name starts with “\(prefix)”")
        }
        typeAheadStatus = statusMessage
    }

    /// Handles Esc after typing: forgets the prefix and, while a type-ahead message shows, resets the status line to "Ready".
    ///
    /// - Returns: Whether the message was reset; for `false`, Esc goes on to
    ///   the search and the selection.
    func resetTypeAhead() -> Bool {
        defer {
            typeAheadBuffer = ""
            typeAheadStatus = nil
        }
        guard let shown = typeAheadStatus, statusMessage == shown else { return false }
        statusMessage = String(localized: "Ready")
        return true
    }
}
