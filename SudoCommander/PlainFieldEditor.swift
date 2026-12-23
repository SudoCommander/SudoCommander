import AppKit

/// Text view that keeps two typed spaces instead of turning them into ". ".
///
/// macOS's "Add period with double-space" runs in `NSTextInputContext` and ignores the view's substitution flags.
/// This view therefore intercepts the replacement call and inserts the swallowed space instead.
/// It is the base of the field editor for names and paths and of the built-in editor (F4),
/// where the period would change saved files.
class LiteralTextView: NSTextView {
    override func insertText(_ string: Any, replacementRange: NSRange) {
        if let literal = Self.swallowedSpace(for: string, replacing: replacementRange, in: self.string,
                                             selection: selectedRange(), hasMarkedText: hasMarkedText()) {
            super.insertText(literal, replacementRange: NSRange(location: NSNotFound, length: 0))
            return
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    /// Returns the space to insert instead of a double-space-period substitution, or `nil` for any other insertion.
    ///
    /// The input context replaces the first space with punctuation plus a space and drops the second space the user typed.
    /// Only that situation qualifies: an empty selection right behind the replaced space and no marked text.
    /// An explicit replacement of a selected space passes through.
    static func swallowedSpace(for string: Any, replacing range: NSRange, in current: String,
                               selection: NSRange, hasMarkedText: Bool) -> String? {
        let text = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
        guard !hasMarkedText, range.location != NSNotFound, range.length == 1,
              selection.length == 0, selection.location == NSMaxRange(range),
              text.count == 2, text.hasSuffix(" "), let first = text.first, first.isPunctuation else { return nil }
        let characters = current as NSString
        guard NSMaxRange(range) <= characters.length, characters.substring(with: range) == " " else { return nil }
        return " "
    }
}

/// Field editor that keeps typed file names and paths literal.
///
/// It inherits the double-space fix of `LiteralTextView`.
/// Smart quotes, dashes, text replacement, spelling correction and completion are off as well,
/// so names arrive as typed.
final class PlainFieldEditor: LiteralTextView {
    /// A configured editor; `NSTextView`'s own initializers stay untouched.
    static func make() -> PlainFieldEditor {
        let editor = PlainFieldEditor(frame: .zero)
        editor.configure()
        return editor
    }

    private func configure() {
        isFieldEditor = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticTextCompletionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
    }
}

/// Text-field cell that hands out the literal field editor.
///
/// `AppDelegate.installPlainFieldEditor()` makes it the cell class of every `NSTextField` at launch.
/// SwiftUI's text fields bring their own editor and are not covered.
/// AppKit asks for the editor dozens of times per focus change and needs the same instance back.
/// The editor is therefore stored on the field itself, not on the cell: cell copies are bitwise
/// and break Swift references.
final class PlainTextFieldCell: NSTextFieldCell {
    nonisolated(unsafe) private static var editorKey: UInt8 = 0

    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        if let editor = objc_getAssociatedObject(controlView, &Self.editorKey) as? PlainFieldEditor {
            return editor
        }
        let editor = PlainFieldEditor.make()
        objc_setAssociatedObject(controlView, &Self.editorKey, editor, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return editor
    }
}
