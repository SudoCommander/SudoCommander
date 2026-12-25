import SwiftUI
import AppKit
import Quartz   // QLPreviewPanel (real Quick Look)

/// Invisible view that turns key events into `CommanderKey`s for the panels.
///
/// It stays out of the way while a text field or a sheet has the keyboard
/// focus. `onKey` returns whether the key was handled; for `false` the event
/// continues through the responder chain.
struct KeyEventCatcher: NSViewRepresentable {
    let focusToken: UUID
    let onKey: (CommanderKey) -> Bool

    func makeNSView(context: Context) -> KeyCatcherView {
        let view = KeyCatcherView()
        view.onKey = onKey
        view.appliedFocusToken = focusToken
        DispatchQueue.main.async {
            view.focusIfAppropriate()
        }
        return view
    }

    func updateNSView(_ nsView: KeyCatcherView, context: Context) {
        nsView.onKey = onKey
        if nsView.appliedFocusToken != focusToken {
            // Explicit request (e.g. leaving the search field via Enter/Esc):
            // take keyboard focus back to the commander unconditionally —
            // BUT not when a sheet is currently open; otherwise we steal
            // the Return from the sheet's default button.
            nsView.appliedFocusToken = focusToken
            DispatchQueue.main.async {
                guard nsView.window?.attachedSheet == nil else { return }
                nsView.window?.makeFirstResponder(nsView)
            }
        } else {
            DispatchQueue.main.async {
                nsView.focusIfAppropriate()
            }
        }
    }
}

/// Data source for the shared `QLPreviewPanel` (real Quick Look); holds the URLs to display.
///
/// The panel control (`acceptsPreviewPanelControl` etc.) sits on
/// `KeyCatcherView`, because that view is the first responder.
final class QuickLookPreviewSource: NSObject, QLPreviewPanelDataSource {
    static let shared = QuickLookPreviewSource()
    private var urls: [URL] = []

    func present(_ urls: [URL]) {
        self.urls = urls
        guard !urls.isEmpty, let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        if panel.isVisible {
            // If the remembered index is outside the NEW (possibly shorter)
            // URL list, set it to 0 before the reload — otherwise QuickLook reads
            // `urls[oldIndex]` out-of-bounds → crash.
            if panel.currentPreviewItemIndex >= urls.count {
                panel.currentPreviewItemIndex = 0
            }
            panel.reloadData()
        } else {
            // Keep the commander window key so arrow-key navigation continues
            // to work while the floating Quick Look panel is visible.
            panel.orderFront(nil)
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel) -> Int { urls.count }

    func previewPanel(_ panel: QLPreviewPanel, previewItemAt index: Int) -> QLPreviewItem {
        // Clamp defensively: a stale index must never read out of bounds.
        let safe = min(max(index, 0), urls.count - 1)
        return urls[safe] as NSURL
    }
}

/// The first-responder view behind `KeyEventCatcher`: maps key events and Esc to `CommanderKey`s and controls the Quick Look panel.
final class KeyCatcherView: NSView {
    var onKey: ((CommanderKey) -> Bool)?
    var appliedFocusToken: UUID?

    // MARK: - Quick Look (QLPreviewPanel) — controlled via the first responder
    // On opening, the shared panel looks up a controller via the responder
    // chain. Since this view is the first responder, it takes
    // control and passes the shared data source through.

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        // Only take control if we really are the active
        // first responder in the key window and no sheet is attached — otherwise
        // this view could hijack another window's shared panel.
        guard let window, window.isKeyWindow, window.attachedSheet == nil else { return false }
        return true
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = QuickLookPreviewSource.shared
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        // Clear out the data source, so no stale dataSource lingers.
        if panel?.dataSource === QuickLookPreviewSource.shared {
            panel?.dataSource = nil
        }
    }

    override var acceptsFirstResponder: Bool {
        // As long as a sheet (conflict dialog, Trash confirm, etc.)
        // is attached to our window, we must NOT be first responder —
        // otherwise the keyDown override below eats Return/Esc before the
        // sheet's default button can process them.
        if window?.attachedSheet != nil { return false }
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installKeyMonitor()
        focusIfAppropriate()
    }

    /// Catch Tab before AppKit advances focus to a toolbar or sidebar control.
    /// F-keys still reach the panels from search fields and the path editor.
    private var keyMonitor: Any?

    private func installKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        guard window != nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.interceptKey(event) == true ? nil : event
        }
    }

    /// Return false to leave the original event intact for AppKit.
    func interceptKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, let window, event.window === window,
              window.attachedSheet == nil, window.isKeyWindow else { return false }
        if event.keyCode == 48 { return handleTab(event, in: window) }
        guard window == NSApp.keyWindow, Self.isFunctionKey(event.keyCode), !event.modifierFlags.contains(.command),
              isTextInputActive(in: window), let key = commanderKey(for: event) else { return false }
        return onKey?(key) == true
    }

    private func handleTab(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard NSApp.modalWindow == nil, RunLoop.current.currentMode != .eventTracking else { return false }
        let responder = window.firstResponder
        if let editor = responder as? CopilotTextView { return editor.handlePanelSwitch(event) }
        guard !(responder is NSText), !(responder is NSTextField), commanderKey(for: event) == .tab else { return false }
        if event.isARepeat { return true }
        guard onKey?(.tab) == true else { return false }
        focusIfAppropriate()
        return true
    }

    /// Whether `keyCode` is F1–F8 or F10, the keys the function-key monitor forwards (F9 has no binding).
    static func isFunctionKey(_ keyCode: UInt16) -> Bool {
        [122, 120, 99, 118, 96, 97, 98, 100, 109].contains(keyCode)
    }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    func focusIfAppropriate() {
        guard let window else { return }
        // When a sheet is attached, the sheet holds the first-responder
        // claim. We stay out, otherwise we steal Return/Esc.
        if window.attachedSheet != nil { return }
        // The multiline prompt owns its keystrokes, including function keys.
        // Keep it separate from the field editors monitored above.
        if Self.keepsKeyboardFocus(window.firstResponder) { return }
        window.makeFirstResponder(self)
    }

    private func isTextInputActive(in window: NSWindow) -> Bool {
        Self.forwardsFunctionKeys(window.firstResponder)
    }

    static func keepsKeyboardFocus(_ responder: NSResponder?) -> Bool {
        responder is CopilotTextView || forwardsFunctionKeys(responder)
    }

    static func forwardsFunctionKeys(_ responder: NSResponder?) -> Bool {
        if let textView = responder as? NSTextView { return textView.isFieldEditor && !(textView is CopilotTextView) }
        return responder is NSTextField
    }

    /// Option-only `⌥<keyCode>` bindings: ⌥F1 (122) and ⌥F2 (120) open the left and right "Places" menu (Norton style), ⌥F7 (98) finds text.
    ///
    /// Matched by key code, so the characters that Option produces on a
    /// layout do not interfere.
    private static let optionKeys: [UInt16: CommanderKey] = [
        122: .placesLeft,
        120: .placesRight,
        98: .findText        // ⌥F7 — "Find text" as in Total Commander (Alt+F7)
    ]

    /// Shift-only `⇧<keyCode>` bindings: ⇧F3 (99) opens the hex/text inspector, next to plain F3 (built-in viewer or Quick Look).
    private static let shiftKeys: [UInt16: CommanderKey] = [
        99: .inspect
    ]

    /// Cmd+Shift+<char> bindings, checked before the plain Cmd+<char> bindings.
    private static let shiftCommandKeys: [String: CommanderKey] = [
        ".": .toggleHidden,
        "p": .mirrorPath
    ]

    /// Plain Cmd+<char> bindings.
    private static let commandKeys: [String: CommanderKey] = [
        "f": .focusSearch,
        "r": .reload,
        "a": .selectAll,
        "t": .newTab,
        "w": .closeTab,
        "d": .duplicate,
        "i": .revealInFinder,
        "k": .connectServer,
        "c": .clipboardCopy,
        "x": .clipboardCut,
        "v": .clipboardPaste,
        // Directory comparison: on a US layout this is the backslash key
        // (Cmd+\), on a German keyboard the same physical key
        // produces "#". We map both characters so the shortcut works on
        // both layouts without adjustment.
        "\\": .compareDirectories,
        "#": .compareDirectories
    ]

    /// Cmd+<arrow keyCode> bindings.
    private static let commandArrowKeys: [UInt16: CommanderKey] = [
        126: .commandUp,
        125: .commandDown,
        123: .commandLeft,
        124: .commandRight
    ]

    /// Plain key bindings by keyCode.
    private static let plainKeys: [UInt16: CommanderKey] = [
        122: .help, 120: .f2, 99: .f3, 118: .f4, 96: .f5, 97: .f6, 98: .f7, 100: .f8, 109: .f10,
        126: .up, 125: .down, 123: .left, 124: .right, 116: .pageUp, 121: .pageDown,
        115: .home, 119: .end,
        36: .enter, 76: .enter,
        51: .backspace, 48: .tab, 49: .space
        // Esc (keyCode 53) is not listed: it arrives as `cancelOperation:`,
        // never as `keyDown`; see `cancelOperation(_:)`.
    ]

    override func keyDown(with event: NSEvent) {
        // Belt-and-suspenders: if our window is no longer the key window
        // (e.g. because a sheet is attached to it or another app
        // window has focus), stop intercepting shortcuts. Otherwise
        // the catcher swallows Return/Esc before the sheet sees them.
        if let window {
            if window.attachedSheet != nil {
                super.keyDown(with: event)
                return
            }
            if window != NSApp.keyWindow {
                super.keyDown(with: event)
                return
            }
        }
        if let window, Self.keepsKeyboardFocus(window.firstResponder) {
            super.keyDown(with: event)
            return
        }
        if let key = commanderKey(for: event) {
            if onKey?(key) == true {
                return
            }
        }
        super.keyDown(with: event)
    }

    /// Routes Esc as `.escape`: macOS delivers Esc to the first responder as `cancelOperation:`, never as `keyDown`.
    ///
    /// The bail-outs are the same as in `keyDown(with:)`: a sheet, a non-key
    /// window or a focused text field take precedence. `AppViewModel.handleKey(_:)`
    /// uses Esc to cancel an operation, end type-ahead, stop or clear a
    /// search, clear the selection or skip the guided tour.
    override func cancelOperation(_ sender: Any?) {
        // Without a window (view already removed, action still queued), pass
        // Esc on instead of firing `.escape` into nothing.
        guard let window else { super.cancelOperation(sender); return }
        if window.attachedSheet != nil
            || window != NSApp.keyWindow
            || Self.keepsKeyboardFocus(window.firstResponder) {
            super.cancelOperation(sender)
            return
        }
        if onKey?(.escape) == true {
            return
        }
        super.cancelOperation(sender)
    }

    /// Resolves an `NSEvent` to a `CommanderKey` if any binding matches.
    ///
    /// Order: Cmd+Shift+period (hidden files), Cmd+Shift+char, Cmd+char,
    /// Cmd+arrow, Option+F-key, Shift+F3, marking characters, plain keys,
    /// type-ahead.
    private func commanderKey(for event: NSEvent) -> CommanderKey? {
        Self.commanderKey(
            keyCode: event.keyCode,
            characters: event.characters,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            modifiers: event.modifierFlags
        )
    }

    /// Pure, unit-testable key resolver matching exact modifier masks so
    /// unrelated system shortcuts (e.g. `⌃Space`, `⌃Tab`, `⇧F8`) are never hijacked.
    static func commanderKey(
        keyCode: UInt16,
        characters: String?,
        charactersIgnoringModifiers: String?,
        modifiers: NSEvent.ModifierFlags
    ) -> CommanderKey? {
        let mods = modifiers.intersection(.deviceIndependentFlagsMask)
        let hasCommand = mods.contains(.command)
        let hasShift = mods.contains(.shift)
        let hasOption = mods.contains(.option)
        let hasControl = mods.contains(.control)
        let char = charactersIgnoringModifiers?.lowercased() ?? ""

        // Physical period key. `charactersIgnoringModifiers` still applies
        // Shift and therefore produces ">" / ":" on common layouts instead
        // of ".". Keycode 47 is stable across ANSI/ISO Mac keyboards.
        if Self.isToggleHiddenShortcut(keyCode: keyCode, modifiers: mods) {
            return .toggleHidden
        }
        if hasCommand, hasShift, !hasOption, !hasControl, let key = Self.shiftCommandKeys[char] {
            return key
        }
        if hasCommand, !hasShift, !hasOption, !hasControl, let key = Self.commandKeys[char] {
            return key
        }
        if hasCommand, !hasShift, !hasOption, !hasControl, let key = Self.commandArrowKeys[keyCode] {
            return key
        }
        // ⌥F1/⌥F2 (Places menu left/right) and ⌥F7 (find text). Option without Command/Shift/Control.
        if hasOption, !hasCommand, !hasShift, !hasControl, let key = Self.optionKeys[keyCode] {
            return key
        }
        // ⇧F3 — hex/text inspector. Shift without Command/Option/Control.
        if hasShift, !hasCommand, !hasOption, !hasControl, let key = Self.shiftKeys[keyCode] {
            return key
        }
        if let key = Self.markingKey(char: charactersIgnoringModifiers ?? "", modifiers: mods) {
            return key
        }
        // Plain keys require none of Command, Shift, Option, or Control (`.function`,
        // `.numericPad`, and `.capsLock` are intentionally allowed).
        if !hasCommand, !hasShift, !hasOption, !hasControl, let key = Self.plainKeys[keyCode] {
            return key
        }
        return Self.typeAheadKey(characters: characters, modifiers: mods)
    }

    /// Maps a plain printable character to a type-ahead jump.
    ///
    /// Checked last, so every explicit binding (Space, `+`, `-`, `*`, F-keys,
    /// arrows) keeps precedence. `characters`, not `…IgnoringModifiers`, keeps
    /// capitals typed with ⇧.
    static func typeAheadKey(characters: String?, modifiers: NSEvent.ModifierFlags) -> CommanderKey? {
        guard modifiers.isDisjoint(with: [.command, .control, .option]),
              let characters, TypeAhead.accepts(characters) else { return nil }
        return .typeAhead(characters)
    }

    /// Maps the marking characters: `+` select, `-` deselect, `*` invert, `⌥+` same extension.
    ///
    /// Matched by character, not key code, so it works on every layout
    /// (German `+` key, US ⇧=) and with or without a numeric keypad.
    static func markingKey(char: String, modifiers: NSEvent.ModifierFlags) -> CommanderKey? {
        guard modifiers.isDisjoint(with: [.command, .control]) else { return nil }
        let option = modifiers.contains(.option)
        switch char {
        case "+": return option ? .markSameExtension : .markPattern
        case "-": return option ? nil : .unmarkPattern
        case "*": return option ? nil : .invertMarks
        default: return nil
        }
    }

    /// Pure/testable recognition of the advertised Cmd+Shift+period shortcut.
    static func isToggleHiddenShortcut(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        keyCode == 47
            && modifiers.contains(.command)
            && modifiers.contains(.shift)
            && !modifiers.contains(.option)
            && !modifiers.contains(.control)
    }
}
