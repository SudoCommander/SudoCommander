import AppKit
import Combine

/// Connects the SwiftUI editor sheet to its `NSTextView`, which holds the text while the user types.
///
/// Keeping the text out of SwiftUI state avoids several whole-text comparisons per keystroke.
/// Otherwise a 4 MB file takes seconds and hundreds of MB per keystroke.
@MainActor
final class SourceEditorHandle: ObservableObject {
    /// The text differs from the state last loaded or saved.
    @Published private(set) var isDirty = false
    /// Shared by the toolbar, keyboard shortcut and close dialog, including time spent awaiting consent.
    @Published private(set) var saveID: UUID?
    private var closed = false
    private var localRevision: Date?

    func beginSave() -> UUID? {
        guard !closed, saveID == nil else { return nil }
        let id = UUID()
        saveID = id
        return id
    }

    func finishSave(_ id: UUID) { if saveID == id { saveID = nil } }
    func invalidateSaves() { closed = true; saveID = nil }
    func recordLocalRevision(_ date: Date?) { localRevision = date }
    func localCopyChanged(_ date: Date?) -> Bool {
        guard let localRevision, let date else { return false }
        return localRevision != date
    }

    private(set) weak var textView: NSTextView?
    /// Snapshot of the loaded or saved text; the dirty check compares against it (see `differs(_:from:)`).
    private var savedText = NSString()

    /// The editor's current text (the saved snapshot before a text view exists).
    var currentText: String { textView?.string ?? (savedText as String) }

    /// Called by the view once the text view shows freshly loaded `text`.
    func attach(_ textView: NSTextView, text: String) {
        self.textView = textView
        savedText = NSString(string: text)
        update(dirty: false)
    }

    /// Called after a successful save with the text that was written.
    ///
    /// Text typed during a remote upload differs from it and keeps the editor dirty.
    func didSave(_ text: String) {
        savedText = NSString(string: text)
        refresh()
    }

    /// Called by the text view's delegate on every change.
    func textDidChange() {
        refresh()
    }

    private func refresh() {
        guard let textView else { return }
        update(dirty: Self.differs(textView.string, from: savedText))
    }

    private func update(dirty: Bool) {
        if dirty != isDirty { isDirty = dirty }
    }

    /// Returns whether `current` differs from `saved`.
    ///
    /// It compares the UTF-16 length first, then the contents with `isEqual`.
    /// `isEqual` compares the UTF-16 storage directly instead of walking a bridged string scalar by scalar.
    nonisolated static func differs(_ current: String, from saved: NSString) -> Bool {
        let characters = current as NSString
        return characters.length != saved.length || !characters.isEqual(saved)
    }
}

/// Loading and saving rules of the built-in editor.
enum SourceEditorPolicy {
    /// Avoid loading large text into NSTextView. F3 would return to this same viewer.
    static let maxLoadableBytes = 8 * 1024 * 1024

    static func sizeWarning(for url: URL) -> String? {
        // A URL from the listing may still hold the old size after another process appended data.
        let current = URL(fileURLWithPath: url.path, isDirectory: false)
        guard let size = try? current.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > maxLoadableBytes else { return nil }
        return String(localized: "This file exceeds the 8 MiB text limit. Close this window and press ⇧F3 for a preview.")
    }

    /// True for an existing file the current user may not write (`access(2)`,
    /// so ACLs and read-only volumes count as well).
    static func isReadOnly(_ url: URL) -> Bool {
        let manager = FileManager.default
        return manager.fileExists(atPath: url.path) && !manager.isWritableFile(atPath: url.path)
    }

    /// Encodes `text` using `preferredEncoding`, falling back to UTF-8 when
    /// `preferredEncoding` cannot represent all characters (e.g. Unicode added
    /// to an ISO-Latin-1 or ASCII file).
    static func encodeForSave(_ text: String, preferredEncoding: String.Encoding) -> (data: Data, encoding: String.Encoding) {
        if let data = text.data(using: preferredEncoding) {
            return (data, preferredEncoding)
        }
        return (Data(text.utf8), .utf8)
    }
}
