import AppKit
import SwiftUI
import XCTest
@testable import SudoCommander

/// Keep synthetic keys inside an unshown test window. Only successful
/// shortcuts go through NSApp. Unhandled keys are checked at the monitor.
private final class PanelShortcutWindow: NSWindow {
    var active = true
    override var isKeyWindow: Bool { active }
    var testSheet: NSWindow?
    override var attachedSheet: NSWindow? { testSheet ?? super.attachedSheet }

    static func fixture() -> PanelShortcutWindow {
        let window = PanelShortcutWindow(contentRect: .init(x: 0, y: 0, width: 1360, height: 640),
                                         styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    func tab(_ modifiers: NSEvent.ModifierFlags = [], repeating: Bool = false) throws -> NSEvent {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                                   timestamp: 0, windowNumber: windowNumber, context: nil,
                                                   characters: "\t", charactersIgnoringModifiers: "\t",
                                                   isARepeat: repeating, keyCode: 48))
        XCTAssertTrue(event.window === self)
        return event
    }

    func pressTab(_ modifiers: NSEvent.ModifierFlags = [], repeating: Bool = false) throws {
        NSApp.sendEvent(try tab(modifiers, repeating: repeating))
    }
}

private final class PanelShortcutControl: NSView {
    override var acceptsFirstResponder: Bool { true }
}

/// Text input and the built-in editor: the literal field editor,
/// read-only files and the keystroke cost of the dirty check.
/// Also the menu bar: the file commands sit in the File menu, and macOS's
/// window tabs stay off.
@MainActor
final class TextInputAndEditorTests: XCTestCase {
    @MainActor
    func test_EditorSave_OneRequestAcrossButtonsAndNoWriteAfterClosing() throws {
        let handle = SourceEditorHandle()
        let confirmed = try XCTUnwrap(handle.beginSave())
        XCTAssertNil(handle.beginSave(), "close-dialog Save cannot overlap toolbar Save")
        handle.finishSave(confirmed)
        let pending = try XCTUnwrap(handle.beginSave())
        handle.finishSave(confirmed)
        XCTAssertEqual(handle.saveID, pending, "a late completion cannot unlock the next save")
        handle.invalidateSaves()
        XCTAssertNotEqual(handle.saveID, pending, "late consent has no authority to write after discard")
        XCTAssertNil(handle.beginSave())
    }

    #if DEBUG
    func test_Tab_FromAnotherControlSwitchesPanelsBeforeFocusTraversal() throws {
        let model = try editorModel(in: fixture())
        model.activate(.left)
        let window = PanelShortcutWindow.fixture()
        defer { window.close() }
        let catcher = KeyCatcherView()
        catcher.onKey = { model.handleKey($0) }
        window.contentView?.addSubview(catcher)
        let control = PanelShortcutControl()
        window.contentView?.addSubview(control)
        XCTAssertTrue(window.makeFirstResponder(control))
        try window.pressTab()
        XCTAssertEqual(model.activeSide, .right)
        XCTAssertTrue(window.firstResponder === catcher)
        try window.pressTab(repeating: true)
        XCTAssertEqual(model.activeSide, .right)
        try window.pressTab()
        XCTAssertEqual(model.activeSide, .left)
    }

    func test_Tab_CopilotSwitchesOnceWithoutChangingTheDraft() throws {
        let window = PanelShortcutWindow.fixture()
        defer { window.close() }
        let catcher = KeyCatcherView()
        catcher.onKey = { _ in XCTFail("The editor owns this key"); return false }
        window.contentView?.addSubview(catcher)
        let editor = CopilotTextView()
        editor.string = "Draft"
        var switches = 0
        editor.switchPanel = { switches += 1 }
        window.contentView?.addSubview(editor)
        XCTAssertTrue(window.makeFirstResponder(editor))
        try window.pressTab()
        XCTAssertEqual(switches, 1)
        try window.pressTab(repeating: true)
        XCTAssertEqual(switches, 1)
        try window.pressTab(.shift)
        XCTAssertEqual(switches, 2)
        XCTAssertEqual(editor.string, "Draft")
        for flags in [NSEvent.ModifierFlags.option, .command, .control] {
            XCTAssertFalse(catcher.interceptKey(try window.tab(flags)))
        }
        editor.setMarkedText("あ", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertFalse(catcher.interceptKey(try window.tab()))
        XCTAssertFalse(catcher.interceptKey(try window.tab(.shift)))
        XCTAssertEqual(switches, 2)
        XCTAssertTrue(editor.hasMarkedText())
        editor.unmarkText()
    }

    func test_Tab_TextFieldsSheetsAndModifiedKeysKeepTheirOwnNavigation() throws {
        let window = PanelShortcutWindow.fixture()
        defer { window.close() }
        let catcher = KeyCatcherView()
        catcher.onKey = { _ in XCTFail("This key belongs to AppKit"); return false }
        window.contentView?.addSubview(catcher)
        XCTAssertTrue(window.makeFirstResponder(catcher))
        for flags in [NSEvent.ModifierFlags.shift, .option, .command, .control] {
            XCTAssertFalse(catcher.interceptKey(try window.tab(flags)))
        }
        window.active = false
        XCTAssertFalse(catcher.interceptKey(try window.tab()))
        window.active = true
        window.testSheet = NSWindow()
        XCTAssertFalse(catcher.interceptKey(try window.tab()))
        window.testSheet = nil
        let field = NSTextField(frame: .init(x: 10, y: 40, width: 300, height: 24))
        window.contentView?.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertTrue(window.firstResponder is NSTextView)
        XCTAssertFalse(catcher.interceptKey(try window.tab()))
        XCTAssertTrue(window.firstResponder is NSTextView)
    }

    func test_Tab_CopilotReturnsKeyboardFocusToTheOppositePanel() async throws {
        let model = try editorModel(in: fixture())
        model.activate(.left)
        let suite = "tab-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = CopilotSession(defaults: defaults, keys: CopilotKeys(inMemory: true))
        let host = NSHostingView(rootView: ContentView().environmentObject(model).environmentObject(session))
        let window = PanelShortcutWindow.fixture()
        window.contentView = host
        defer { session.toggle(model); window.close() }
        session.toggle(model)
        session.dismissWelcome()
        session.draft = "A draft to keep"
        func editor(in view: NSView) -> CopilotTextView? {
            if let text = view as? CopilotTextView { return text }
            return view.subviews.lazy.compactMap(editor).first
        }
        let ready = await waitForEditor(host) { editor(in: host)?.string == session.draft && !session.busy }
        XCTAssertTrue(ready)
        let input = try XCTUnwrap(editor(in: host))
        XCTAssertTrue(window.makeFirstResponder(input))
        XCTAssertFalse(input.hasMarkedText())
        try window.pressTab()
        XCTAssertEqual(model.activeSide, .right)
        let returned = await waitForEditor(host) { window.firstResponder is KeyCatcherView }
        XCTAssertTrue(returned)
        try window.pressTab()
        XCTAssertEqual(model.activeSide, .left)
        XCTAssertEqual(session.draft, "A draft to keep")
    }

    func test_EditorSave_StatusTracksEditsAfterSaving() async throws {
        let root = try fixture()
        let file = root.appendingPathComponent("status.txt")
        try Data("initial".utf8).write(to: file)
        let app = try editorModel(in: root)
        var handle: SourceEditorHandle?
        var save: (() -> Task<Void, Never>?)?
        let editor = SourceViewerRequest(url: file, editable: true)
            .editorForTesting(loaded: { handle = $0; save = $1 }, present: { _, _ in .alertSecondButtonReturn })
            .environmentObject(app)
            .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: editor)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 760, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { save = nil; window.close() }

        func labels(_ view: AnyObject, depth: Int = 0) -> [String] {
            guard depth < 12 else { return [] }
            if view.accessibilityRole?() == .staticText, let value: String = view.accessibilityValue?() {
                return [value]
            }
            return (view.accessibilityChildren?() ?? []).flatMap { labels($0 as AnyObject, depth: depth + 1) }
        }
        let loaded = await waitForEditor(host) { handle?.textView?.string == "initial" }
        XCTAssertTrue(loaded)
        let textView = try XCTUnwrap(handle?.textView)
        textView.string = "saved draft"
        textView.didChangeText()
        let task = try XCTUnwrap(save?())
        await task.value
        let saved = String(localized: "Saved")
        let unsaved = String(localized: "Unsaved Changes")
        let confirmed = await waitForEditor(host) { labels(host).contains(saved) }
        XCTAssertTrue(confirmed, "A successful save must be visible")

        textView.string = "later edit"
        textView.didChangeText()
        let changed = await waitForEditor(host) { app.sourceViewerDirty && labels(host).contains(unsaved) }
        XCTAssertTrue(changed, "The current draft is unsaved: \(labels(host))")
        XCTAssertFalse(labels(host).contains(saved))
        XCTAssertEqual(try Data(contentsOf: file), Data("saved draft".utf8))

        textView.string = "saved draft"
        textView.didChangeText()
        let restored = await waitForEditor(host) { !app.sourceViewerDirty && labels(host).contains(saved) }
        XCTAssertTrue(restored)
        XCTAssertFalse(labels(host).contains(unsaved))
    }

    func test_EditorSave_DisappearingWhileOverwriteIsPendingRejectsLateConsent() async throws {
        try await checkOverwrite(discard: true)
    }

    func test_EditorSave_ConsentWhileOpenWritesTheDraft() async throws {
        try await checkOverwrite(discard: false)
    }

    func test_EditorSave_CancellingReadOnlyWarningKeepsDraftAndOriginal() async throws {
        try await checkOverwrite(discard: false, readOnly: true)
    }

    /// Exercise load, change detection, the warning and the actual save task.
    /// Removing the editor drives its onDisappear. The visible Discard button
    /// and AppKit's choice of sheet parent still require an interactive check.
    private func checkOverwrite(discard: Bool, readOnly: Bool = false) async throws {
        let root = try fixture()
        let file = root.appendingPathComponent("draft.txt")
        let original = "original\n"
        let draft = "editor changes\n"
        let external = Data("external changes\n".utf8)
        try Data(original.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: file.path)
        let app = try editorModel(in: root)
        let request = SourceViewerRequest(url: file, editable: true)
        let (responses, answer) = AsyncStream<NSApplication.ModalResponse>.makeStream()
        var handle: SourceEditorHandle?
        var save: (() -> Task<Void, Never>?)?
        var alerts: [NSAlert] = []
        weak var alertParent: NSWindow?
        let editor = request.editorForTesting(loaded: { handle = $0; save = $1 }, present: { alert, parent in
            alertParent = parent
            alerts.append(alert)
            guard alerts.count == 1 else { return .alertSecondButtonReturn }
            for await response in responses { return response }
            return .alertSecondButtonReturn
        })
        let host = NSHostingView(rootView: AnyView(editor.environmentObject(app)))
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 760, height: 560),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            answer.finish()
            save = nil
            window.close()
        }
        let loaded = await waitForEditor(host) { handle?.textView?.string == original }
        XCTAssertTrue(loaded, "the real editor must load the fixture before the external change")
        let active = try XCTUnwrap(handle)
        let textView = try XCTUnwrap(active.textView)
        XCTAssertTrue(textView.window === window)
        textView.string = draft
        textView.didChangeText()
        let dirty = await waitForEditor(host) { app.sourceViewerDirty }
        XCTAssertTrue(dirty)
        if readOnly {
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        } else {
            try external.write(to: file, options: .atomic)
        }
        XCTAssertEqual(SourceEditorPolicy.isReadOnly(file), readOnly)
        let task = try XCTUnwrap(save?())
        defer { task.cancel() }
        let pending = await waitForEditor(host) { !alerts.isEmpty }
        XCTAssertTrue(pending, "expected overwrite warning")
        XCTAssertTrue(alertParent === window, "A save warning must target the editor window while it is open")
        let alert = try XCTUnwrap(alerts.first)
        let name = file.lastPathComponent
        XCTAssertEqual(alert.messageText, readOnly ? String(localized: "“\(name)” is read-only — save anyway?")
                       : String(localized: "File was modified in the meantime"))
        XCTAssertTrue((alert.messageText + alert.informativeText).contains(name))
        let action = readOnly ? String(localized: "Save Anyway") : String(localized: "Overwrite")
        XCTAssertEqual(alert.buttons.map(\.title), [action, String(localized: "Cancel")])
        XCTAssertNotNil(active.saveID)
        let expected = readOnly ? Data(original.utf8) : external
        XCTAssertEqual(try Data(contentsOf: file), expected)
        if discard {
            host.rootView = AnyView(EmptyView())
            let disappeared = await waitForEditor(host) { !app.sourceViewerDirty && active.saveID == nil }
            XCTAssertTrue(disappeared, "the closing editor must invalidate the pending save")
        }
        answer.yield(readOnly ? .alertSecondButtonReturn : .alertFirstButtonReturn)
        answer.finish()
        let completed = expectation(description: "save task returned")
        Task { await task.value; completed.fulfill() }
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertNil(active.saveID)
        XCTAssertEqual(alerts.count, 1)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(try Data(contentsOf: file), discard || readOnly ? expected : Data(draft.utf8))
        if readOnly {
            XCTAssertTrue(active.isDirty)
            XCTAssertEqual(active.currentText, draft)
        }
    }

    private func waitForEditor(_ host: NSView, until ready: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            host.layoutSubtreeIfNeeded()
            if ready() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        } while !Task.isCancelled && ContinuousClock.now < deadline
        return false
    }

    private func editorModel(in root: URL) throws -> AppViewModel {
        let suite = "editor-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let store = PanelTabsPersistence(defaults: defaults)
        func panel(_ side: PanelSide) -> PanelViewModel {
            PanelViewModel(side: side, fallbackURL: root, showHidden: false, persistence: store)
        }
        return AppViewModel(testingLeft: panel(.left), right: panel(.right))
    }
    #endif

    @MainActor
    func test_EditorSave_FailedUploadDoesNotTurnOurOwnTempWriteIntoAnExternalEdit() {
        let handle = SourceEditorHandle()
        let before = Date(timeIntervalSince1970: 1), ownWrite = Date(timeIntervalSince1970: 2)
        handle.recordLocalRevision(before)
        handle.recordLocalRevision(ownWrite)   // before the upload has replied
        XCTAssertFalse(handle.localCopyChanged(ownWrite))
        XCTAssertTrue(handle.localCopyChanged(Date(timeIntervalSince1970: 3)))
    }
    @MainActor
    func test_LargeText_OffersInspectorInsteadOfRepeatingTheF3Route() async throws {
        let directory = try fixture()
        let url = directory.appendingPathComponent("large.txt")
        let limit = 8 * 1024 * 1024
        try Data(repeating: 65, count: limit).write(to: url)
        XCTAssertNil(SourceEditorPolicy.sizeWarning(for: url))
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        try file.write(contentsOf: Data([10]))
        try file.close()
        XCTAssertEqual(try FileViewerRouter.route(fileURL: url), .sourceViewer)
        let warning = try XCTUnwrap(SourceEditorPolicy.sizeWarning(for: url))
        XCTAssertTrue(warning.contains("8 MiB"), warning)
        XCTAssertTrue(warning.contains("⇧F3"), warning)
        XCTAssertFalse(warning.contains("Quick Look"), warning)
        #if DEBUG
        let app = try editorModel(in: directory)
        await app.left.load()
        let item = try XCTUnwrap(app.left.items.first { $0.name == url.lastPathComponent })
        app.left.setCursor(item.id)
        app.openInspector()
        XCTAssertEqual(app.inspectorRequest?.url.resolvingSymlinksInPath().path, url.resolvingSymlinksInPath().path)
        #endif
    }

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("editor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func hostedWindow(_ content: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false   // ARC owns it; close() must not release it again
        window.contentView?.addSubview(content)
        window.orderFrontRegardless()
        addTeardownBlock { window.close() }
        return window
    }

    /// macOS sends the double-space period as a replacement of the first space
    /// by ". ". The literal field editor inserts the typed space instead.
    func test_PlainFieldEditor_KeepsTwoTypedSpaces() throws {
        AppDelegate.installPlainFieldEditor()
        let field = NSTextField(frame: NSRect(x: 10, y: 40, width: 300, height: 24))
        let window = hostedWindow(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? PlainFieldEditor)
        let append = NSRange(location: NSNotFound, length: 0)
        editor.insertText("a", replacementRange: append)
        editor.insertText(" ", replacementRange: append)
        editor.insertText(". ", replacementRange: NSRange(location: 1, length: 1))   // what NSTextInputContext sends
        editor.insertText("b", replacementRange: append)
        XCTAssertEqual(editor.string, "a  b")
        XCTAssertFalse(editor.isAutomaticTextReplacementEnabled)
        XCTAssertFalse(editor.isAutomaticQuoteSubstitutionEnabled)

        // An explicit replacement of a selected space passes through unchanged.
        editor.selectedRange = NSRange(location: 1, length: 1)
        editor.insertText(". ", replacementRange: NSRange(location: 1, length: 1))
        XCTAssertEqual(editor.string, "a.  b")
        // A single-character replacement is never touched.
        editor.insertText("-", replacementRange: NSRange(location: 2, length: 1))
        XCTAssertEqual(editor.string, "a.- b")
    }

    /// The F4 editor's text view keeps two typed spaces as well, like the field
    /// editor.
    func test_EditorTextView_KeepsTwoTypedSpaces() throws {
        let scrollView = CodeTextView.makeScrollView()
        let textView = try XCTUnwrap(scrollView.documentView as? LiteralTextView)
        let append = NSRange(location: NSNotFound, length: 0)
        textView.insertText("a", replacementRange: append)
        textView.insertText(" ", replacementRange: append)
        textView.insertText(". ", replacementRange: NSRange(location: 1, length: 1))   // what NSTextInputContext sends
        textView.insertText("b", replacementRange: append)
        XCTAssertEqual(textView.string, "a  b")
    }

    /// macOS's window tabs ("Show Tab Bar" in the View menu) stay off; the
    /// panels have tabs of their own. The test host is the app, so its delegate
    /// has run.
    func test_AppDelegate_DisablesWindowTabbing() {
        XCTAssertFalse(NSWindow.allowsAutomaticWindowTabbing)
    }

    /// The file commands live in the File menu, not in a second menu named like
    /// the app menu. The menus are found by key equivalent, so the
    /// test holds in either UI language.
    func test_MainMenu_FileCommandsLiveInTheFileMenu() throws {
        let menus = try XCTUnwrap(NSApp.mainMenu).items.compactMap(\.submenu)
        func menu(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenu? {
            menus.first { menu in
                menu.items.contains { item in
                    let mask = item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask)
                    let shifted = item.keyEquivalent != item.keyEquivalent.lowercased()
                    return item.keyEquivalent.lowercased() == key
                        && (mask == modifiers || (shifted && mask.union(.shift) == modifiers))
                }
            }
        }
        let file = try XCTUnwrap(menu("w"), "Close Tab")
        for key in ["t", "3", "4", "5", "6", "7", "8", "0"] {
            XCTAssertTrue(menu(key) === file, "⌘\(key) belongs in the File menu")
        }
        XCTAssertTrue(menu("t", [.command, .shift]) === file, "Open Terminal Here")
        let view = try XCTUnwrap(menu(".", [.command, .shift]), "Show Hidden Files")
        XCTAssertTrue(menu("r") === view, "Reload Active Panel")
        // ⌘\ is not looked up: SwiftUI moves it to the key at the same
        // position of the active layout ("#" on a German keyboard).
        let commands = try XCTUnwrap(menu("f"), "Search")
        XCTAssertTrue(menu("g", [.command, .shift]) === commands, "Go to Folder")
        XCTAssertEqual(Set([file, view, commands].map(ObjectIdentifier.init)).count, 3)
        let appMenuTitle = try XCTUnwrap(menus.first).title
        XCTAssertFalse(menus.dropFirst().contains { $0.title == appMenuTitle },
                       "no second menu named like the app menu")
    }

    /// The path editor's field and a field created with `init(string:)` get the
    /// same editor. The editor instance stays the same across focus changes:
    /// AppKit asks for it repeatedly and needs one instance back.
    func test_PathEditorField_EditsWithTheSamePlainFieldEditor() throws {
        AppDelegate.installPlainFieldEditor()
        let field = AutoFocusTextField(string: "/tmp")
        field.frame = NSRect(x: 10, y: 40, width: 300, height: 24)
        let other = NSTextField(string: "x")
        other.frame = NSRect(x: 10, y: 70, width: 300, height: 24)
        let window = hostedWindow(field)
        window.contentView?.addSubview(other)
        XCTAssertTrue(window.makeFirstResponder(field))
        let first = try XCTUnwrap(field.currentEditor() as? PlainFieldEditor)
        XCTAssertTrue(window.makeFirstResponder(other))
        XCTAssertTrue(other.currentEditor() is PlainFieldEditor)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertTrue(field.currentEditor() === first, "the field keeps its editor instance")
    }

    /// A 0444 file counts as read-only; a missing or writable one does not.
    func test_SourceEditorPolicy_ReadOnlyFile() throws {
        try XCTSkipIf(getuid() == 0, "root may write everything")
        let root = try fixture()
        let readOnly = root.appendingPathComponent("ro.txt")
        try Data("x".utf8).write(to: readOnly)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: readOnly.path)
        XCTAssertTrue(SourceEditorPolicy.isReadOnly(readOnly))
        let writable = root.appendingPathComponent("rw.txt")
        try Data("x".utf8).write(to: writable)
        XCTAssertFalse(SourceEditorPolicy.isReadOnly(writable))
        XCTAssertFalse(SourceEditorPolicy.isReadOnly(root.appendingPathComponent("missing.txt")))
    }

    /// Typing into a 4 MB text must not compare whole strings per key:
    /// the dirty check costs a length comparison, and only an equal length
    /// triggers a character comparison.
    func test_SourceEditorHandle_DirtyCheckIsCheapForLargeText() throws {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let line = String(repeating: "x", count: 77) + "\n"
        let text = String(repeating: line, count: 52_000)   // ≈ 4 MB
        textView.string = text
        let handle = SourceEditorHandle()
        handle.attach(textView, text: text)
        XCTAssertFalse(handle.isDirty)
        XCTAssertEqual(handle.currentText.utf8.count, text.utf8.count)

        let end = NSRange(location: (text as NSString).length, length: 0)
        textView.setSelectedRange(end)
        let start = Date()
        for _ in 0..<20 {
            textView.insertText("E", replacementRange: NSRange(location: NSNotFound, length: 0))
            handle.textDidChange()
        }
        let perKey = Date().timeIntervalSince(start) / 20
        XCTAssertTrue(handle.isDirty)
        XCTAssertLessThan(perKey, 0.05, "dirty check took \(perKey) s per keystroke")

        // Removing the typed characters restores the clean state (equal length → character comparison).
        textView.setSelectedRange(NSRange(location: end.location, length: 20))
        textView.delete(nil)
        handle.textDidChange()
        XCTAssertFalse(handle.isDirty)

        // Save with typing in between: the snapshot written counts, not the live text.
        textView.insertText("Z", replacementRange: NSRange(location: NSNotFound, length: 0))
        handle.textDidChange()
        XCTAssertTrue(handle.isDirty)
        handle.didSave(text)
        XCTAssertTrue(handle.isDirty, "text typed after the snapshot keeps the editor dirty")
        handle.didSave(handle.currentText)
        XCTAssertFalse(handle.isDirty)
    }

    func test_SourceEditorHandle_Differs_ComparesByLengthThenCharacters() {
        XCTAssertFalse(SourceEditorHandle.differs("abc", from: "abc"))
        XCTAssertTrue(SourceEditorHandle.differs("abd", from: "abc"))
        XCTAssertTrue(SourceEditorHandle.differs("ab", from: "abc"))
        XCTAssertFalse(SourceEditorHandle.differs("", from: ""))
    }

    func test_SourceEditorPolicy_EncodeForSave_FallsBackToUTF8ForUnicode() {
        let latin = SourceEditorPolicy.encodeForSave("ÄÖÜ", preferredEncoding: .isoLatin1)
        XCTAssertEqual(latin.encoding, .isoLatin1)
        XCTAssertEqual(String(data: latin.data, encoding: .isoLatin1), "ÄÖÜ")

        let upgraded = SourceEditorPolicy.encodeForSave("Preis: 10 € 🚀", preferredEncoding: .isoLatin1)
        XCTAssertEqual(upgraded.encoding, .utf8)
        XCTAssertEqual(String(data: upgraded.data, encoding: .utf8), "Preis: 10 € 🚀")
    }

    func test_KeyCatcher_RejectsUnexpectedModifiersOnPlainAndCommandKeys() {
        // Plain F8 (with macOS .function flag) works; modified F8 must not fire delete.
        XCTAssertEqual(KeyCatcherView.commanderKey(keyCode: 100, characters: nil, charactersIgnoringModifiers: nil,
                                                   modifiers: .function), .f8)
        XCTAssertNil(KeyCatcherView.commanderKey(keyCode: 100, characters: nil, charactersIgnoringModifiers: nil,
                                                 modifiers: [.function, .shift]))
        XCTAssertNil(KeyCatcherView.commanderKey(keyCode: 100, characters: nil, charactersIgnoringModifiers: nil,
                                                 modifiers: [.function, .option]))
        XCTAssertNil(KeyCatcherView.commanderKey(keyCode: 100, characters: nil, charactersIgnoringModifiers: nil,
                                                 modifiers: [.function, .control]))
        // System shortcuts like ⌃Space, ⇧Tab, ⌃Tab, ⌃←, ⌥⌫ must pass through untouched.
        XCTAssertNil(KeyCatcherView.commanderKey(keyCode: 49, characters: " ", charactersIgnoringModifiers: " ",
                                                 modifiers: .control))
        XCTAssertNil(KeyCatcherView.commanderKey(keyCode: 48, characters: "\t", charactersIgnoringModifiers: "\t",
                                                 modifiers: .shift))
        XCTAssertNil(KeyCatcherView.commanderKey(keyCode: 48, characters: "\t", charactersIgnoringModifiers: "\t",
                                                 modifiers: .control))
        XCTAssertNil(KeyCatcherView.commanderKey(keyCode: 123, characters: nil, charactersIgnoringModifiers: nil,
                                                 modifiers: .control))
        XCTAssertNil(KeyCatcherView.commanderKey(keyCode: 51, characters: nil, charactersIgnoringModifiers: nil,
                                                 modifiers: .option))
        // Intentional modified bindings keep working, while extra modifiers are rejected.
        XCTAssertEqual(KeyCatcherView.commanderKey(keyCode: 99, characters: nil, charactersIgnoringModifiers: nil,
                                                   modifiers: [.function, .shift]), .inspect)
        XCTAssertNil(KeyCatcherView.commanderKey(keyCode: 99, characters: nil, charactersIgnoringModifiers: nil,
                                                 modifiers: [.function, .shift, .control]))
        XCTAssertEqual(KeyCatcherView.commanderKey(keyCode: 122, characters: nil, charactersIgnoringModifiers: nil,
                                                   modifiers: [.function, .option]), .placesLeft)
        XCTAssertEqual(KeyCatcherView.commanderKey(keyCode: 123, characters: nil, charactersIgnoringModifiers: nil,
                                                   modifiers: [.command, .numericPad]), .commandLeft)
        XCTAssertNil(KeyCatcherView.commanderKey(keyCode: 123, characters: nil, charactersIgnoringModifiers: nil,
                                                 modifiers: [.command, .shift]))
    }
}
