import AppKit
import SwiftUI
import XCTest
@testable import SudoCommander

@MainActor
final class CopilotViewTests: XCTestCase {
    func test_Layout_ReservesBothPanelsAtEachSizeAndClampsDragging() {
        for width: CGFloat in [1280, 1366, 1440, 1567, 1568, 1600, 2048] {
            let layout = CopilotLayout(size: CGSize(width: width, height: 610))
            XCTAssertEqual(layout.clamp(-90), CopilotLayout.minimumWidth)
            XCTAssertGreaterThan(layout.clamp(900), CopilotLayout.minimumWidth)
            XCTAssertLessThanOrEqual(layout.clamp(900), 600)
            XCTAssertLessThanOrEqual(layout.clamp(900) + CopilotLayout.grip + 2 * 440 + 10, width)
            XCTAssertEqual(layout.clamp(900), CopilotLayout(size: CGSize(width: width, height: 940)).clamp(900))
        }
    }

    func test_Preview_UsesTheResolvedTransferDirectionOnlyForTransfers() {
        XCTAssertEqual(CopilotFolders.arrow(for: .copy, fromLeft: false), "arrow.left")
        XCTAssertEqual(CopilotFolders.arrow(for: .move, fromLeft: true), "arrow.right")
        XCTAssertEqual(CopilotFolders.arrow(for: .compare, fromLeft: false), "arrow.left.arrow.right")
        XCTAssertEqual(CopilotFolders.arrow(for: .sync, fromLeft: true), "arrow.left.arrow.right")
        XCTAssertEqual(CopilotFolders.arrow(for: .showFolderRight, fromLeft: false), "arrow.right")
        XCTAssertEqual(CopilotFolders.arrow(for: .showFolderLeft, fromLeft: true), "arrow.left")
        XCTAssertNil(CopilotFolders.arrow(for: nil, fromLeft: true))
        XCTAssertNil(CopilotFolders.arrow(for: .selectAll, fromLeft: false))
    }

    func test_Menu_GroupsEveryLocalActionExactlyOnce() {
        let actions = CopilotMenuGroup.allCases.flatMap(\.actions)
        XCTAssertEqual(actions.count, 32)
        XCTAssertEqual(actions.count, Set(actions).count)
        XCTAssertEqual(Set(actions), Set(CopilotAction.allCases))
    }

    func test_CopyNow_ShowsDirectionAndRequiresExplicitSelectionContext() {
        let left = CopilotCopyButton(direct: true, source: .left, context: nil)
        let right = CopilotCopyButton(direct: true, source: .right, context: nil)
        XCTAssertTrue(left.title.hasSuffix("→"))
        XCTAssertTrue(right.title.hasPrefix("←"))
        XCTAssertFalse(left.enabled)
        XCTAssertFalse(right.enabled)
        XCTAssertNotEqual(left, right)
        XCTAssertNotEqual(left, CopilotCopyButton(direct: false, source: .left, context: nil))
    }

    func test_Submit_RequiresExactlyCommandAndReturnOrKeypadEnter() {
        XCTAssertTrue(CopilotTextView.isSubmit(keyCode: 36, modifiers: .command))
        XCTAssertTrue(CopilotTextView.isSubmit(keyCode: 76, modifiers: [.numericPad, .command]))
        XCTAssertFalse(CopilotTextView.isSubmit(keyCode: 36, modifiers: []))
        XCTAssertFalse(CopilotTextView.isSubmit(keyCode: 36, modifiers: [.command, .shift]))
        XCTAssertFalse(CopilotTextView.isSubmit(keyCode: 36, modifiers: [.command, .option]))
        XCTAssertFalse(CopilotTextView.isSubmit(keyCode: 36, modifiers: [.command, .control]))
        XCTAssertFalse(CopilotTextView.isSubmit(keyCode: 53, modifiers: .command))
        XCTAssertEqual(KeyCatcherView.commanderKey(keyCode: 35, characters: "P", charactersIgnoringModifiers: "P",
                                                   modifiers: [.command, .shift]), .mirrorPath)
    }

    func test_Prompt_FocusIsProtectedAndFunctionKeysStillReachTheSearchField() {
        XCTAssertTrue(CopilotTextView.isPanelSwitch(keyCode: 48, modifiers: []))
        XCTAssertTrue(CopilotTextView.isPanelSwitch(keyCode: 48, modifiers: .shift))
        XCTAssertFalse(CopilotTextView.isPanelSwitch(keyCode: 48, modifiers: .control))
        XCTAssertFalse(CopilotTextView.isPanelSwitch(keyCode: 36, modifiers: []))
        let input = CopilotTextView()
        XCTAssertTrue(KeyCatcherView.keepsKeyboardFocus(input))
        XCTAssertFalse(KeyCatcherView.forwardsFunctionKeys(input))
        let search = NSTextView()
        search.isFieldEditor = true
        XCTAssertTrue(KeyCatcherView.keepsKeyboardFocus(search))
        XCTAssertTrue(KeyCatcherView.forwardsFunctionKeys(search))
        XCTAssertFalse(KeyCatcherView.keepsKeyboardFocus(nil))
    }

    func test_Argument_UsesPlainReturnWithoutAcceptingMultilinePasteOrForwardingFileCommands() {
        XCTAssertTrue(CopilotTextView.isSubmit(keyCode: 36, modifiers: [], argument: true))
        XCTAssertTrue(CopilotTextView.isSubmit(keyCode: 76, modifiers: .numericPad, argument: true))
        XCTAssertTrue(CopilotTextView.isSubmit(keyCode: 36, modifiers: .command, argument: true))
        XCTAssertFalse(CopilotTextView.isSubmit(keyCode: 36, modifiers: .shift, argument: true))
        XCTAssertFalse(CopilotTextView.isSubmit(keyCode: 36, modifiers: .option, argument: true))
        let input = CopilotTextView()
        for action in [CopilotAction.newFolder, .markMask] {
            input.argumentAction = action
            XCTAssertTrue(KeyCatcherView.keepsKeyboardFocus(input))
            XCTAssertFalse(KeyCatcherView.forwardsFunctionKeys(input))
            for value in ["one\ntwo", "A\tB", "x\r", "x\u{2028}"] {
                XCTAssertFalse(input.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: value))
            }
        }
    }

    private func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        if let match = view as? T { return [match] }
        return view.subviews.flatMap { descendants(type, in: $0) }
    }

    func test_Sidebar_NamesStayLocalWithSavedChatGPTAtMinimumWidth() async throws {
        let suite = "CopilotViewTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(CopilotProvider.chatGPT.rawValue, forKey: "SudoCommander.Copilot.Provider")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let source = root.appendingPathComponent("Test")
        let other = root.appendingPathComponent("Test 2")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        for name in [
            "Kapitel_06.md",
            "Kapitel_06.pdf",
            "Kapitel_60.md"
        ] {
            try Data().write(to: source.appendingPathComponent(name))
        }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: source, showHidden: false, persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: other, showHidden: false, persistence: persistence)
        let app = AppViewModel(testingLeft: left, right: right)
        await left.load()
        await right.load()
        app.activate(.left)
        let fixture = CopilotOAuthFixture()
        let copilot = CopilotSession(defaults: defaults, oauth: CopilotOAuth(store: fixture.store))
        let host = NSHostingView(rootView: CopilotWorkspace { Color.clear }.environmentObject(app).environmentObject(copilot))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 610),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        copilot.toggle(app)
        for _ in 0..<150 where copilot.busy { try await Task.sleep(for: .milliseconds(20)) }
        copilot.directMode = true
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        copilot.draft = german ? "markiere kapitel 6" : "select kapitel 6"
        copilot.submit()
        for _ in 0..<150 where copilot.busy { try await Task.sleep(for: .milliseconds(20)) }
        try await updateLayout(host)
        XCTAssertFalse(copilot.accountPending)
        XCTAssertTrue(left.selection.isEmpty)
        XCTAssertEqual(copilot.fileChoices.count, 2)
        let editor = try XCTUnwrap(descendants(CopilotTextView.self, in: host).first)
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        let frame = host.convert(scroll.bounds, from: scroll)
        XCTAssertTrue(host.bounds.contains(frame))
        XCTAssertGreaterThan(frame.height, 70)
        let region = NSRect(x: host.bounds.maxX - CopilotLayout.minimumWidth, y: 0,
                            width: CopilotLayout.minimumWidth, height: host.bounds.height)
        if let bitmap = host.bitmapImageRepForCachingDisplay(in: region) {
            host.cacheDisplay(in: region, to: bitmap)
            if let data = bitmap.representation(using: .png, properties: [:]) {
                let capture = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
                capture.name = german ? "Copilot-DE.png" : "Copilot-EN.png"
                capture.lifetime = .keepAlways
                add(capture)
            }
        }
        let choice = try XCTUnwrap(copilot.fileChoices.first { $0.name == "Kapitel_06.md" })
        copilot.selectFile(choice)
        for _ in 0..<150 where copilot.busy { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(left.items.filter { left.selection.contains($0.id) }.map(\.name), ["Kapitel_06.md"])
        XCTAssertEqual(fixture.readCount, 1)
        copilot.toggle(app)
    }

    /// Keep a full-height sidebar to the right of both lists while resizing
    /// across the old breakpoint, including with an unfinished draft.
    func test_Window_VisiblePromptAndTwoFileListsAcrossResize() async throws {
        let suite = "CopilotViewTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let source = root.appendingPathComponent("Source")
        let destination = root.appendingPathComponent("Test")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("temp"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("example".utf8).write(to: destination.appendingPathComponent("Example.txt"))
        let persistence = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: source, showHidden: false, persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: destination, showHidden: false, persistence: persistence)
        let app = AppViewModel(testingLeft: left, right: right)
        await left.load()
        await right.load()
        app.activate(.right)
        let copilot = CopilotSession(defaults: defaults, keys: CopilotKeys(inMemory: true))
        XCTAssertFalse(copilot.directMode)
        let host = NSHostingView(rootView: ContentView().environmentObject(app).environmentObject(copilot))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 680),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        try await updateLayout(host)
        let originalTables = descendants(CommanderTableView.self, in: host)
        XCTAssertEqual(originalTables.count, 2)
        copilot.toggle(app)
        copilot.directMode = true
        copilot.draft = "Copy the folder temp to Test"
        for _ in 0..<150 where copilot.preview == nil && copilot.hint.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(copilot.preview?.fromLeft, true, copilot.hint)
        let store = ColumnLayoutStore.store(for: app.viewMode == .list ? .list : .standard)
        let preferredSize = store.width(for: "size", defaultWidth: 86)
        let preferredDate = store.width(for: "date", defaultWidth: 150)
        for width in [1280, 1440, 1568, 1750, 1280] {
            window.setContentSize(NSSize(width: width, height: 680))
            try await updateLayout(host)
            let tables = descendants(CommanderTableView.self, in: host)
            XCTAssertEqual(tables, originalTables)
            let inputs = descendants(CopilotTextView.self, in: host)
            XCTAssertEqual(inputs.count, 1)
            let input = try XCTUnwrap(inputs.first)
            XCTAssertNil(input.argumentAction)
            XCTAssertEqual(input.string, "Copy the folder temp to Test")
            let scroll = try XCTUnwrap(input.enclosingScrollView)
            let frame = host.convert(scroll.bounds, from: scroll)
            XCTAssertGreaterThan(frame.width, 290)
            XCTAssertGreaterThan(frame.height, 70)
            XCTAssertTrue(host.bounds.insetBy(dx: -1, dy: -1).contains(frame), "\(frame) inside \(host.bounds)")
            for table in tables {
                let list = try XCTUnwrap(table.enclosingScrollView)
                let rect = host.convert(list.bounds, from: list)
                XCTAssertGreaterThan(rect.width, width >= 1568 ? 550 : 425)
                XCTAssertGreaterThan(rect.height, 400)
                XCTAssertLessThan(rect.maxX, frame.minX, "Copilot must stay on the right at \(width) pt")
                XCTAssertTrue(host.bounds.insetBy(dx: -1, dy: -1).contains(rect))
                let name = try XCTUnwrap(table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("name")))
                XCTAssertGreaterThanOrEqual(name.width, 135, "Keep file names readable in narrow panels")
                let size = try XCTUnwrap(table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("size")))
                XCTAssertGreaterThanOrEqual(size.width, min(78, preferredSize), "Keep two-digit byte counts readable")
                let date = try XCTUnwrap(table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("date")))
                XCTAssertGreaterThanOrEqual(date.width, min(122, preferredDate), "Keep the minutes of a short timestamp visible")
            }
        }
        XCTAssertEqual(copilot.preview?.fromLeft, true)
        XCTAssertEqual(app.activeSide, .right)
        try await checkArgumentEditor(host, app: app, copilot: copilot)
        copilot.toggle(app)
        try await updateLayout(host)
        XCTAssertTrue(descendants(CopilotTextView.self, in: host).isEmpty)
        for table in originalTables {
            XCTAssertGreaterThan(try XCTUnwrap(table.enclosingScrollView).frame.width, 580)
        }
    }

    private func updateLayout(_ host: NSView) async throws {
        for _ in 0..<8 {
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
        }
    }

    private func checkArgumentEditor(_ host: NSView, app: AppViewModel, copilot: CopilotSession) async throws {
        copilot.clear()
        let marked = try XCTUnwrap(app.right.items.first { $0.name == "Example.txt" })
        app.right.setCursor(marked.id)
        app.right.setSelection([marked.id])
        let displayed = CopilotCopyButton(direct: true, source: .right, context: CopilotActions.context(app))
        XCTAssertTrue(displayed.enabled)
        await app.left.load()
        let refreshed = CopilotCopyButton(direct: true, source: .right, context: CopilotActions.context(app))
        XCTAssertTrue(displayed.matches(refreshed, for: .markMask))
        XCTAssertFalse(displayed.matches(refreshed, for: .copy))
        host.window?.setContentSize(NSSize(width: 1568, height: 680))
        try await updateLayout(host)
        app.right.setSelection([])
        let cleared = CopilotCopyButton(direct: true, source: .right, context: CopilotActions.context(app))
        XCTAssertTrue(cleared.enabled)
        XCTAssertTrue(cleared.help.contains(marked.name))
        XCTAssertFalse(displayed.matches(cleared, for: .copy))
        XCTAssertNotEqual(cleared, displayed)
        XCTAssertFalse(displayed.matches(cleared, for: .markMask))
        let input = try XCTUnwrap(descendants(CopilotTextView.self, in: host).first)
        copilot.choose(.markMask)
        try await updateLayout(host)
        XCTAssertEqual(input.argumentAction, .markMask)
        XCTAssertEqual(input.string, "*.pdf")
        input.string = "*.txt"
        input.didChangeText()
        XCTAssertEqual(copilot.argument, "*.txt")
        XCTAssertTrue(copilot.draft.isEmpty)
        try await updateLayout(host)
        input.leave?()
        XCTAssertNil(copilot.editingAction)
        copilot.choose(.newFolder)
        try await updateLayout(host)
        XCTAssertEqual(input.argumentAction, .newFolder)
        XCTAssertTrue(input.string.isEmpty)
        XCTAssertFalse(copilot.canSubmit)
        input.submit?()
        XCTAssertEqual(copilot.editingAction, .newFolder)
        XCTAssertFalse(copilot.busy)
        input.leave?()
        try await updateLayout(host)
        XCTAssertNil(input.argumentAction)
        XCTAssertTrue(copilot.argument.isEmpty)
        XCTAssertNil(copilot.preview)
    }
}
