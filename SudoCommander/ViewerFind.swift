import AppKit
import PDFKit

/// Keep find shortcuts local to the document, including while its find field
/// is first responder. Outside the viewer ⇧⌘G still opens the path editor.
class ViewerTextView: LiteralTextView {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        guard event.type == .keyDown, flags == .command || flags == [.command, .shift],
              event.charactersIgnoringModifiers?.lowercased() == "g",
              !isHiddenOrHasHiddenAncestor, window?.attachedSheet == nil,
              enclosingScrollView?.isFindBarVisible == true else {
            return super.performKeyEquivalent(with: event)
        }
        let action: NSTextFinder.Action = flags.contains(.shift) ? .previousMatch : .nextMatch
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        performTextFinderAction(sender)
        return true
    }
}

/// Find helpers for the viewers.
///
/// A file opened from a content search (`text:` or "Content" mode) shows the term that made it a hit.
/// The helpers also open the text find bar (⌘F) and highlight matches in a PDF.
enum ViewerFind {

    /// Puts `text` on the system find pasteboard — the find bar of this app's viewers
    /// shows it, and ⌘G ("Find Next") in most Mac apps finds it right away.
    static func setFindPasteboard(_ text: String) {
        let pasteboard = NSPasteboard(name: .find)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Range of the first case-insensitive occurrence of `term` in `string`, if any.
    static func firstRange(of term: String, in string: String) -> NSRange? {
        guard !term.isEmpty else { return nil }
        let range = (string as NSString).range(of: term, options: .caseInsensitive)
        return range.location == NSNotFound ? nil : range
    }

    /// Shows the find bar with `term`, selects its first match and scrolls it into view.
    ///
    /// - Returns: The selected range, or `nil` if the text does not contain `term`.
    @discardableResult
    static func reveal(_ term: String, in textView: NSTextView) -> NSRange? {
        setFindPasteboard(term)
        if textView.usesFindBar {
            textView.window?.makeFirstResponder(textView)
            let sender = NSMenuItem()
            sender.tag = NSTextFinder.Action.showFindInterface.rawValue
            textView.performTextFinderAction(sender)
        }
        guard let range = firstRange(of: term, in: textView.string) else { return nil }
        textView.setSelectedRange(range)
        textView.scrollRangeToVisible(range)
        textView.showFindIndicator(for: range)
        return range
    }

    /// Highlights every match of `term` in the PDF and scrolls to the first one.
    ///
    /// - Returns: The number of matches.
    @discardableResult
    static func reveal(_ term: String, in pdfView: PDFView) -> Int {
        setFindPasteboard(term)
        let matches = highlightMatches(of: term, in: pdfView)
        if let first = matches.first {
            pdfView.setCurrentSelection(first, animate: false)
            pdfView.go(to: first)
        }
        return matches.count
    }

    /// Finds every case-insensitive match of `term` in the PDF and highlights them all;
    /// an empty term clears the highlights.
    ///
    /// - Returns: The matches in document order.
    @discardableResult
    static func highlightMatches(of term: String, in pdfView: PDFView) -> [PDFSelection] {
        // Clear the previous search's selection and highlights first; PDFView
        // would leave them on screen next to the new matches.
        pdfView.clearSelection()
        pdfView.highlightedSelections = nil
        defer { pdfView.documentView?.needsDisplay = true }
        guard let document = pdfView.document, !term.isEmpty else { return [] }
        let matches = document.findString(term, withOptions: .caseInsensitive)
        for match in matches { match.color = .systemYellow }
        pdfView.highlightedSelections = matches
        return matches
    }

    /// Opens the find bar of `textView` with keyboard focus (⌘F in a viewer sheet).
    @MainActor
    static func showFindBar(in textView: NSTextView) {
        // NSTextView reads the action from the sender's `tag`; a bare menu
        // item is the documented way to invoke the text finder programmatically.
        // Focus the text view first, otherwise the find bar opens without
        // keyboard focus.
        textView.window?.makeFirstResponder(textView)
        let sender = NSMenuItem()
        sender.tag = NSTextFinder.Action.showFindInterface.rawValue
        textView.performTextFinderAction(sender)
    }
}
