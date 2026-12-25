import SwiftUI
import XCTest
@testable import SudoCommander

/// Guards the string-catalog contract (ADR 0009): English literals are the keys,
/// and German lives in the catalog. A key that drifts from its catalog entry fails
/// silently at runtime: the raw key shows, and the compiler says nothing. The
/// German expected values in this file are the catalog translations under test.
final class LocalizationCatalogTests: XCTestCase {

    private func germanBundle() throws -> Bundle {
        // Bundle(for:) instead of Bundle.main: in a non-hosted test run,
        // Bundle.main is the test runner, not the app.
        let appBundle = Bundle(for: AppViewModel.self)
        let path = try XCTUnwrap(appBundle.path(forResource: "de", ofType: "lproj"),
                                 "de.lproj missing from the app bundle")
        return try XCTUnwrap(Bundle(path: path))
    }

    /// Samples across the surfaces: menu, dialogs, status, columns.
    func test_GermanCatalog_ResolvesSampleKeys() throws {
        let de = try germanBundle()
        let samples: [(key: String, german: String)] = [
            ("Search", "Suche"),
            ("Clear Search", "Suche leeren"),
            ("Close Tab", "Tab schließen"),
            ("Paste", "Einsetzen"),
            ("Move to Trash", "In den Papierkorb verschieben"),
            ("Date Modified", "Geändert"),
            ("Kind", "Typ"),
            ("Compress", "Komprimieren"),
            ("Compare Directories", "Verzeichnisse vergleichen"),
            ("Cancel", "Abbrechen"),
            // The name column's badge for hidden items; it once showed the raw key.
            ("hidden", "ausgeblendet"),
        ]
        for (key, german) in samples {
            XCTAssertEqual(de.localizedString(forKey: key, value: "<MISSING>", table: nil),
                           german, "key \(key) must resolve to its German translation")
        }
    }

    @MainActor
    private func isolatedApp() throws -> (app: AppViewModel, root: URL) {
        let suite = "AccessibilityLabels-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let store = PanelTabsPersistence(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let left = PanelViewModel(side: .left, fallbackURL: root, showHidden: false, persistence: store)
        let right = PanelViewModel(side: .right, fallbackURL: root, showHidden: false, persistence: store)
        return (AppViewModel(testingLeft: left, right: right), root)
    }

    @MainActor
    func test_TourRemovesBothPanelSearchFieldsFromKeyboardNavigation() async throws {
        let (app, _) = try isolatedApp()
        for touring in [false, true, false] {
            app.onboardingStepIndex = touring ? 0 : nil
            let panels = HStack {
                FilePanelView(side: .left, viewModel: app.left)
                FilePanelView(side: .right, viewModel: app.right)
            }.environmentObject(app)
            var enabled = [Bool]()
            _ = try await accessibilityNames(in: panels, size: CGSize(width: 1440, height: 480),
                                             textField: { field, _ in enabled.append(field.isEnabled) })
            XCTAssertEqual(enabled, [!touring, !touring], "Tab and Shift-Tab must not reach the panels under the tour")
        }
    }

    @MainActor
    func test_SearchProgressStrip_NarrowPanelHasLocalizedCountsElapsedTimeAndStop() async throws {
        let progress = SearchProgress(content: SearchQueryParser.parse("text:needle"), started: 0)
        let root = URL(fileURLWithPath: "/Test", isDirectory: true)
        progress.setEngine(.filesystem)
        let file = root.appendingPathComponent("scanning.txt")
        for _ in 0..<4 { progress.discoveredFile() }
        progress.finishedDiscovery()
        progress.checkingFile(file)
        progress.checkedFile(file)
        progress.checkingFile(file)
        let sample = progress.snapshot(now: 68)
        let strip = SearchProgressStrip(progress: sample, root: root, matches: 1) {}
        var texts = [String]()
        let names = try await accessibilityNames(in: strip, size: CGSize(width: 430, height: 54),
                                                 staticText: { texts.append($0) })
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        XCTAssertTrue(names.buttons.contains(german ? "Suche anhalten" : "Stop Search"), "\(names.buttons)")
        XCTAssertTrue(texts.contains(german ? "1 von 4 Dateien geprüft" : "1 of 4 files checked"), "\(texts)")
        XCTAssertTrue(texts.contains(german ? "1 Treffer" : "1 match"), "\(texts)")
        XCTAssertTrue(texts.contains("01:08"), "\(texts)")
        XCTAssertTrue(texts.contains(file.path), "\(texts)")
        XCTAssertEqual(sample.fraction, 0.25)
    }

    @MainActor
    func test_PanelAccessibility_IdentifiesTheTabAndSearchButtons() async throws {
        let (app, _) = try isolatedApp()
        let left = app.left
        left.searchIncludesSubfolders = false
        left.searchQuery = "test"
        let panel = FilePanelView(side: .left, viewModel: left)
        let tab = try XCTUnwrap(left.tabs.first)
        // A hidden horizontal ScrollView may not expose its document to AppKit.
        // Host the same tab directly alongside the panel, without displaying a window.
        let content = VStack {
            HStack {
                PathBreadcrumb(url: URL(fileURLWithPath: "/Demo"), onNavigate: { _ in }, onCopyPath: {})
                SortMenu(panel: left, onResetColumns: {}, onSaveAsDefault: {})
            }
            panel.tabButton(tab)
            HStack {
                panel
                FilePanelView(side: .right, viewModel: app.right)
            }
        }.environmentObject(app)
        let (labels, menuTitles, images) = try await accessibilityNames(in: content, size: CGSize(width: 1440, height: 480))
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        XCTAssertTrue(labels.contains(german ? "Tab schließen" : "Close Tab"), "\(labels)")
        XCTAssertTrue(labels.contains(german ? "Suche leeren" : "Clear Search"), "\(labels)")
        let navigation = german ? ["Neuer Tab", "Zurück", "Vorwärts", "Spalten-Navigator"]
                                : ["New Tab", "Go Back", "Go Forward", "Column Navigator"]
        for name in navigation {
            XCTAssertEqual(labels.filter { $0 == name }.count, 2, "Both panels need \(name): \(labels)")
        }
        let directions = german ? ["Linken Ordner rechts öffnen", "Rechten Ordner links öffnen"]
                                : ["Open Left Folder on the Right", "Open Right Folder on the Left"]
        for name in directions {
            XCTAssertTrue(labels.contains(name), "Missing \(name): \(labels)")
        }
        XCTAssertTrue(labels.contains(german ? "Aktuellen Pfad kopieren" : "Copy Current Path"), "\(labels)")
        XCTAssertTrue(menuTitles.contains(german ? "Sortieren nach" : "Sort By"), "\(menuTitles)")
        XCTAssertFalse(images.contains("magnifyingglass"), "Decorative icon duplicates the search field")
    }

    @MainActor
    func test_ToolbarAndCopilotAccessibility_NamesFolderActionsAndKeepsBothPaths() async throws {
        let (app, root) = try isolatedApp()
        let other = root.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        app.right.navigate(to: other)
        let content = VStack {
            HStack {
                SudoCommanderApp.upButton(for: app)
                SudoCommanderApp.reloadButton(for: app)
            }
            CopilotFolders(left: app.left, right: app.right, active: .left, preview: nil, direct: false)
        }
        var paths = [String]()
        let (buttons, _, images) = try await accessibilityNames(in: content, size: CGSize(width: 720, height: 180), textHelp: {
            paths.append($0)
        })
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        XCTAssertTrue(buttons.contains(german ? "Eine Ordnerebene nach oben" : "Up one folder level"), "\(buttons)")
        XCTAssertTrue(buttons.contains(german ? "Aktives Panel neu laden" : "Reload Active Panel"), "\(buttons)")
        XCTAssertFalse(images.contains("folder"), "The two decorative icons can be announced as Move: \(images)")
        XCTAssertEqual(paths, [root.path, other.path])
    }

    @MainActor
    func test_CopilotFolders_RefreshWhenOpenPanelsNavigate() async throws {
        let (app, root) = try isolatedApp()
        let left = root.appendingPathComponent("Versuch", isDirectory: true)
        let right = root.appendingPathComponent("Other", isDirectory: true)
        for folder in [left, right] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let folders = CopilotFolders(left: app.left, right: app.right, active: .left, preview: nil, direct: false)
        var paths = [String]()
        _ = try await accessibilityNames(in: folders, size: CGSize(width: 350, height: 100), afterMount: {
            app.left.navigate(to: left)
            app.right.navigate(to: right)
        }, textHelp: { paths.append($0) })
        XCTAssertEqual(paths, [left.path, right.path])
    }

    @MainActor
    func test_PathEditorAccessibility_NamesTheFieldAndKeepsTheCompletionHint() async throws {
        struct EditingPathBar: View {
            let url: URL
            @State private var request = 0
            var body: some View {
                PathBreadcrumb(url: url, onNavigate: { _ in }, onCopyPath: {}, editRequest: request)
                    .onAppear { request += 1 }
            }
        }
        let (_, root) = try isolatedApp()
        let directory = root.appendingPathComponent("Example", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        var fields = [(NSTextField, String?)]()
        let (_, _, images) = try await accessibilityNames(in: EditingPathBar(url: directory), size: CGSize(width: 800, height: 60),
                                                         textField: { fields.append(($0, $1)) })
        XCTAssertEqual(fields.count, 1)
        let (field, label) = try XCTUnwrap(fields.first)
        XCTAssertTrue(field.isEditable)
        XCTAssertEqual(label, german ? "Pfadleiste" : "Path Bar")
        XCTAssertEqual(field.stringValue, directory.path)
        XCTAssertEqual(field.placeholderString, german ? "Pfad — Tab ergänzt, Enter wechselt, Esc bricht ab"
                                                       : "Path — Tab completes, Enter switches, Esc cancels")
        XCTAssertFalse(images.contains("pencil"), "The pencil must not be announced as another control")
    }

    @MainActor
    func test_InspectorAccessibility_NamesMatchNavigationUndoAndZoomInTheAppLanguage() async throws {
        let (app, root) = try isolatedApp()
        let url = root.appendingPathComponent("Bytes.bin")
        try Data([0x41, 0x42]).write(to: url, options: .withoutOverwriting)
        let buffer = HexEditBuffer(url: url)
        XCTAssertTrue(buffer.typeCharacter("C"))
        XCTAssertTrue(buffer.canUndo)
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        let size = CGSize(width: 900, height: 620)
        let hex = FileInspectorView(testingBuffer: buffer, mode: .hex).environmentObject(app)
        let (buttons, _, images) = try await accessibilityNames(in: hex, size: size)
        let edits = german ? ["Vorheriger Treffer", "Nächster Treffer", "Letzte Änderung widerrufen (⌘Z)"]
                           : ["Previous match", "Next match", "Undo the last change (⌘Z)"]
        for label in edits {
            XCTAssertTrue(buttons.contains(label), "Missing \(label): \(buttons)")
        }
        XCTAssertFalse(images.contains("doc.text.magnifyingglass"), "The document icon duplicates the filename")
        let text = FileInspectorView(testingBuffer: buffer, mode: .text).environmentObject(app)
        let (zoom, _, _) = try await accessibilityNames(in: text, size: size)
        XCTAssertTrue(zoom.contains(german ? "Verkleinern (⌘−)" : "Zoom out (⌘−)"), "\(zoom)")
        XCTAssertTrue(zoom.contains(german ? "Vergrößern (⌘+)" : "Zoom in (⌘+)"), "\(zoom)")
    }

    @MainActor
    func test_WordAccessibility_AnnouncesFilenameAndActionsWithoutRichTextIcon() async throws {
        let (app, root) = try isolatedApp()
        let url = root.appendingPathComponent("Sample.docx")
        try FileTemplate.minimalDocxData().write(to: url, options: .withoutOverwriting)
        let viewer = RichDocView(request: RichDocViewerRequest(url: url)).environmentObject(app)
        _ = try await documentButtons(in: viewer, size: CGSize(width: 820, height: 620), filename: url.lastPathComponent)
    }

    @MainActor
    func test_PDFAccessibility_NamesFindAndNavigationWithoutAnnouncingRichText() async throws {
        let (app, root) = try isolatedApp()
        let url = root.appendingPathComponent("Sample.pdf")
        var box = CGRect(x: 0, y: 0, width: 400, height: 200)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.endPDFPage()
        context.closePDF()
        let viewer = PDFViewerView.testingWithFindBar(request: PDFViewerRequest(url: url)).environmentObject(app)
        let buttons = try await documentButtons(in: viewer, size: CGSize(width: 860, height: 680), filename: url.lastPathComponent)
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        let names = german ? ["Suchen (⌘F)", "Vorheriger Treffer", "Nächster Treffer"]
                           : ["Find (⌘F)", "Previous match", "Next match"]
        for label in names {
            XCTAssertTrue(buttons.contains(label), "Missing \(label): \(buttons)")
        }
        XCTAssertEqual(buttons.filter { $0 == (german ? "Fertig" : "Done") }.count, 2, "Both viewer and search bar can close")
    }

    @MainActor
    private func documentButtons(in viewer: some View, size: CGSize, filename: String) async throws -> [String] {
        var texts = [String]()
        let (buttons, _, images) = try await accessibilityNames(in: viewer, size: size, staticText: { texts.append($0) })
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        let actions = german ? ["Im Standardprogramm öffnen", "Fertig", "Verkleinern (⌘−)", "Vergrößern (⌘+)"]
                             : ["Open in Default Application", "Done", "Zoom out (⌘−)", "Zoom in (⌘+)"]
        XCTAssertTrue(texts.contains(filename), "Missing filename \(filename): \(texts)")
        for action in actions {
            XCTAssertTrue(buttons.contains(action), "Missing \(action) in \(filename): \(buttons)")
        }
        XCTAssertFalse(images.contains("doc.richtext"), "\(filename) must not be announced as a rich-text document")
        return buttons
    }

    @MainActor
    func test_TextAccessibility_NamesFindWithoutAnnouncingCodeInViewerAndEditor() async throws {
        let (app, root) = try isolatedApp()
        let url = root.appendingPathComponent("Sample.txt")
        try Data("Sample".utf8).write(to: url, options: .withoutOverwriting)
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        let find = german ? "Suchen (⌘F)" : "Find (⌘F)"
        for editable in [false, true] {
            let mode = editable ? "F4" : "F3"
            let request = SourceViewerRequest(url: url, editable: editable)
            let view = request.editorForTesting(loaded: { _, _ in }, present: { _, _ in .alertSecondButtonReturn })
                .environmentObject(app)
            let (buttons, _, images) = try await accessibilityNames(in: view, size: CGSize(width: 760, height: 560))
            XCTAssertTrue(buttons.contains(find), "\(mode) missing \(find): \(buttons)")
            XCTAssertFalse(images.contains("chevron.left.forwardslash.chevron.right"), "\(mode) announces the code icon")
        }
    }

    @MainActor
    func test_CopyProgressAccessibility_HidesDecorativeFolderAndKeepsCancel() async throws {
        let banner = OperationProgressBanner(kind: .copy, totalItems: 3, destinationName: "Backup",
                                             bytesDone: 1_024, bytesTotal: 4_096, startedAt: .now, onCancel: {})
        let (buttons, _, images) = try await accessibilityNames(in: banner, size: CGSize(width: 520, height: 140))
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        XCTAssertTrue(buttons.contains(german ? "Abbrechen" : "Cancel"), "\(buttons)")
        // macOS may announce the decorative folder as “Move” even during a copy.
        XCTAssertFalse(images.contains("folder.fill"), "Misleading copy banner icon: \(images)")
    }

    @MainActor
    private func accessibilityNames(in content: some View, size: CGSize, afterMount: (() -> Void)? = nil,
                                    textHelp: ((String) -> Void)? = nil,
                                    textField: ((NSTextField, String?) -> Void)? = nil, staticText: ((String) -> Void)? = nil) async throws
        -> (buttons: [String], menus: [String], images: [String]) {
        let host = NSHostingView(rootView: content.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        if let afterMount {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            afterMount()
        }
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        var labels = [String]()
        var menuTitles = [String]()
        var images = [String]()
        func visit(_ element: Any, depth: Int) {
            guard depth < 12 else { return }
            let item = element as AnyObject
            let role = item.accessibilityRole?()
            let label = item.accessibilityLabel?()
            if role == .button, let label { labels.append(label) }
            // AXTitle can be an attributed string on SwiftUI menus and
            // plain text on AppKit buttons. Inspect it before bridging to String.
            if role == .menuButton, let menu = element as? NSObject {
                let selector = #selector(NSAccessibilityProtocol.accessibilityTitle)
                if menu.responds(to: selector), let title = menu.perform(selector)?.takeUnretainedValue(),
                   let text = (title as? NSAttributedString)?.string ?? (title as? String) {
                    menuTitles.append(text)
                }
            }
            if role == .image, let name = item.accessibilityIdentifier?() { images.append(name) }
            if role == .staticText, let textHelp, let help = item.accessibilityHelp?() { textHelp(help) }
            if role == .staticText, let staticText, let value: String = item.accessibilityValue?() {
                staticText(value)
            }
            // AppKit can expose the text field's cell as the accessible element.
            if role == .textField, let textField,
               let field = (element as? NSTextField) ?? ((element as? NSCell)?.controlView as? NSTextField) {
                textField(field, label)
            }
            for child in item.accessibilityChildren?() ?? [] { visit(child, depth: depth + 1) }
        }
        visit(host, depth: 0)
        return (labels, menuTitles, images)
    }

    /// These keys carry leading or trailing whitespace on purpose. They must
    /// resolve, not fall back. Before the key migration, four strings broke on
    /// such whitespace mismatches between key and code literal.
    func test_WhitespaceSensitiveKeys_Resolve() throws {
        let de = try germanBundle()
        XCTAssertEqual(de.localizedString(forKey: " · destination is newer", value: "<MISSING>", table: nil),
                       " · Ziel ist neuer")
        XCTAssertEqual(de.localizedString(forKey: "\n… and %lld more", value: "<MISSING>", table: nil),
                       "\n… und %lld weitere")
    }

    /// A missing key falls back to the provided value. This proves that the
    /// assertions above would catch a broken key.
    func test_MissingKey_FallsBack_ProvingTheProbeWorks() throws {
        let de = try germanBundle()
        XCTAssertEqual(de.localizedString(forKey: "This key intentionally does not exist",
                                          value: "<MISSING>", table: nil),
                       "<MISSING>")
    }
}

/// Counts read naturally in both languages: "1 item", "2 items" — no
/// "1 items" or "item(s)". The plural forms are
/// variations in the string catalog.
final class PluralFormsTests: XCTestCase {
    func test_SearchProgress_SingularAndPluralInBothLanguages() throws {
        for language in ["en", "de"] {
            let path = try XCTUnwrap(Bundle(for: AppViewModel.self).path(forResource: language, ofType: "lproj"))
            let strings = try XCTUnwrap(Bundle(path: path))
            func text(_ value: String.LocalizationValue) -> String {
                String(localized: value, bundle: strings, locale: Locale(identifier: language))
            }
            let german = language == "de"
            XCTAssertEqual(text("\(0) matches"), german ? "0 Treffer" : "0 matches")
            XCTAssertEqual(text("\(1) matches"), german ? "1 Treffer" : "1 match")
            XCTAssertEqual(text("\(1) entries checked"), german ? "1 Eintrag geprüft" : "1 entry checked")
            XCTAssertEqual(text("\(2) entries checked"), german ? "2 Einträge geprüft" : "2 entries checked")
            XCTAssertEqual(text("\(1) files checked"), german ? "1 Datei geprüft" : "1 file checked")
            XCTAssertEqual(text("\(2) files checked"), german ? "2 Dateien geprüft" : "2 files checked")
            XCTAssertEqual(text("\(0) of 1 file checked"), german ? "0 von 1 Datei geprüft" : "0 of 1 file checked")
            XCTAssertEqual(text("\(3) of \(12) files checked"), german ? "3 von 12 Dateien geprüft" : "3 of 12 files checked")
            XCTAssertEqual(text("Search stopped. The results are incomplete. Press Esc to clear the search."),
                           german ? "Suche angehalten. Die Trefferliste ist unvollständig. Esc setzt die Suche zurück."
                                  : "Search stopped. The results are incomplete. Press Esc to clear the search.")
        }
    }

    func test_Comparison_MatchesDescribeWhatWasCheckedInBothLanguages() throws {
        let bundle = Bundle(for: AppViewModel.self)
        for language in ["en", "de"] {
            let path = try XCTUnwrap(bundle.path(forResource: language, ofType: "lproj"))
            let strings = try XCTUnwrap(Bundle(path: path))
            func text(_ value: String.LocalizationValue) -> String {
                String(localized: value, bundle: strings, locale: Locale(identifier: language))
            }
            let german = language == "de"
            XCTAssertEqual(text("\(1) matches by name and size"),
                           german ? "1 Treffer nach Name und Größe" : "1 match by name and size")
            XCTAssertEqual(text("\(4) matches by name and size"),
                           german ? "4 Treffer nach Name und Größe" : "4 matches by name and size")
            XCTAssertEqual(text("\(1) files with matching content"),
                           german ? "1 Datei mit gleichem Inhalt" : "1 file with matching content")
            XCTAssertEqual(text("\(2) files with matching content"),
                           german ? "2 Dateien mit gleichem Inhalt" : "2 files with matching content")
            XCTAssertEqual(text("\(1) folders matched by name only"),
                           german ? "1 gleichnamiger Ordner (Inhalt ungeprüft)" : "1 folder matched by name only")
            XCTAssertEqual(text("\(2) folders matched by name only"),
                           german ? "2 gleichnamige Ordner (Inhalt ungeprüft)" : "2 folders matched by name only")
        }
    }

    /// Even a single hit directly in the current folder belongs to the recursive result.
    func test_RecursiveSearchStatus_IncludesCurrentFolderInBothLanguages() throws {
        let bundle = Bundle(for: AppViewModel.self)
        for language in ["en", "de"] {
            let path = try XCTUnwrap(bundle.path(forResource: language, ofType: "lproj"))
            let strings = try XCTUnwrap(Bundle(path: path))
            func text(_ value: String.LocalizationValue) -> String {
                String(localized: value, bundle: strings, locale: Locale(identifier: language))
            }
            let german = language == "de"
            let scope = german ? "dieser Ordner & Unterordner" : "this folder & subfolders"
            XCTAssertEqual(text("Searching this folder and subfolders …"),
                           german ? "Suche in diesem Ordner und in Unterordnern …" : "Searching this folder and subfolders …")
            XCTAssertEqual(text("\(1) matches · this folder & subfolders"), (german ? "1 Treffer" : "1 match") + " · " + scope)
            XCTAssertEqual(text("\(2) matches · this folder & subfolders"), (german ? "2 Treffer" : "2 matches") + " · " + scope)
            XCTAssertEqual(text("\(1) matches (stopped) · this folder & subfolders"),
                           (german ? "1 Treffer (angehalten)" : "1 match (stopped)") + " · " + scope)
            XCTAssertEqual(text("\(2) matches (stopped) · this folder & subfolders"),
                           (german ? "2 Treffer (angehalten)" : "2 matches (stopped)") + " · " + scope)
            XCTAssertEqual(text("\(5000)+ matches (list limited) · this folder & subfolders"),
                           (german ? "5.000+ Treffer (Liste begrenzt)" : "5,000+ matches (list limited)") + " · " + scope)
        }
    }

    /// A rule may change just one of several selected names.
    func test_CopilotRename_PreviewAndResultUseTheChangedCountInBothLanguages() throws {
        let bundle = Bundle(for: AppViewModel.self)
        for language in ["en", "de"] {
            let path = try XCTUnwrap(bundle.path(forResource: language, ofType: "lproj"))
            let strings = try XCTUnwrap(Bundle(path: path))
            func text(_ value: String.LocalizationValue) -> String {
                String(localized: value, bundle: strings, locale: Locale(identifier: language))
            }
            let german = language == "de"
            XCTAssertEqual(text("\(1) items will be renamed."),
                           german ? "1 Eintrag wird umbenannt." : "1 item will be renamed.")
            XCTAssertEqual(text("\(2) items will be renamed."),
                           german ? "2 Einträge werden umbenannt." : "2 items will be renamed.")
            XCTAssertEqual(text("Renamed \(1) items."), german ? "1 Eintrag umbenannt." : "Renamed 1 item.")
            XCTAssertEqual(text("Renamed \(2) items."), german ? "2 Einträge umbenannt." : "Renamed 2 items.")
            XCTAssertEqual(text("Renamed \(0) of \(1) items. The rest were stopped."),
                           german ? "0 von 1 Eintrag umbenannt. Vorgang angehalten." : "Renamed 0 of 1 item. Operation stopped.")
            XCTAssertEqual(text("Renamed \(1) of \(2) items. The rest were stopped."),
                           german ? "1 von 2 Einträgen umbenannt. Vorgang angehalten." : "Renamed 1 of 2 items. Operation stopped.")
        }
    }

    func test_English_SingularAndPlural() throws {
        let appBundle = Bundle(for: AppViewModel.self)
        let bundle = try XCTUnwrap(appBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        XCTAssertEqual(String(localized: "\(1) items", bundle: bundle, locale: Locale(identifier: "en")), "1 item")
        XCTAssertEqual(String(localized: "\(2) items", bundle: bundle, locale: Locale(identifier: "en")), "2 items")
        XCTAssertEqual(String(localized: "Copied: \(1) items", bundle: bundle, locale: Locale(identifier: "en")), "Copied: 1 item")
        XCTAssertEqual(String(localized: "\(1) items will be moved to the Trash.", bundle: bundle,
                              locale: Locale(identifier: "en")), "1 item will be moved to the Trash.")
    }

    func test_German_SingularAndPlural() throws {
        let appBundle = Bundle(for: AppViewModel.self)
        let path = try XCTUnwrap(appBundle.path(forResource: "de", ofType: "lproj"))
        let german = try XCTUnwrap(Bundle(path: path))
        XCTAssertEqual(String(localized: "\(1) items selected", bundle: german, locale: Locale(identifier: "de")),
                       "1 Objekt markiert")
        XCTAssertEqual(String(localized: "\(5) items selected", bundle: german, locale: Locale(identifier: "de")),
                       "5 Objekte markiert")
        XCTAssertEqual(String(localized: "\(1) items will be moved to the Trash.", bundle: german,
                              locale: Locale(identifier: "de")), "1 Objekt wird in den Papierkorb gelegt.")
    }

    /// Counts of one: matches, synchronized entries, checksums,
    /// links, errors, skipped files, and the strings with a second number, whose
    /// noun is a catalog substitution.
    func test_TahoeCounts_English() throws {
        let appBundle = Bundle(for: AppViewModel.self)
        let bundle = try XCTUnwrap(appBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        func text(_ value: String.LocalizationValue) -> String {
            String(localized: value, bundle: bundle, locale: Locale(identifier: "en"))
        }
        XCTAssertEqual(text("\(1) matches · this folder & subfolders"), "1 match · this folder & subfolders")
        XCTAssertEqual(text("\(2) matches · this folder & subfolders"), "2 matches · this folder & subfolders")
        XCTAssertEqual(text("\(1) matches (stopped) · this folder & subfolders"), "1 match (stopped) · this folder & subfolders")
        XCTAssertEqual(text("\(1) entries synchronized."), "1 entry synchronized.")
        XCTAssertEqual(text("Synchronized: \(1) entries"), "Synchronized: 1 entry")
        XCTAssertEqual(text("\(1) conflicts open"), "1 conflict open")
        XCTAssertEqual(text("about \(1) minutes"), "about 1 minute")
        XCTAssertEqual(text("SHA-256 computed: \(1) file(s)"), "SHA-256 computed: 1 file")
        XCTAssertEqual(text("SHA-256 computed: \(3) file(s)"), "SHA-256 computed: 3 files")
        XCTAssertEqual(text("Symbolic link(s) created: \(1)"), "Symbolic link created: 1")
        XCTAssertEqual(text("Alias(es) created: \(2)"), "Aliases created: 2")
        XCTAssertEqual(text("\n… and \(1) more errors"), "\n… and 1 more error")
        XCTAssertEqual(text("Completed with \(1) error(s)"), "Completed with 1 error")
        XCTAssertEqual(text("Directory comparison · \(1) file pairs"), "Directory comparison · 1 file pair")
        XCTAssertEqual(text("\(1) area(s) excluded from synchronization:"),
                       "1 area excluded from synchronization:")
        XCTAssertEqual(text("\(1) identical entries — nothing to do."), "1 identical entry — nothing to do.")
        XCTAssertEqual(text("\(1) special file(s) skipped (sockets/FIFOs): \("a.sock")"),
                       "1 special file skipped (sockets/FIFOs): a.sock")
        XCTAssertEqual(text("\(2) file(s) vanished during the copy and were skipped: \("x, y")"),
                       "2 files vanished during the copy and were skipped: x, y")
        XCTAssertEqual(text("\(1) of \(1) items"), "1 of 1 item")
        XCTAssertEqual(text("\(3) of \(10) items"), "3 of 10 items")
        XCTAssertEqual(text("\(1) identical entries · \(1) folders skipped (without subdirectories) — nothing to do."),
                       "1 identical entry · 1 folder skipped (without subdirectories) — nothing to do.")
        XCTAssertEqual(text("\(4) identical entries · \(2) folders skipped (without subdirectories) — nothing to do."),
                       "4 identical entries · 2 folders skipped (without subdirectories) — nothing to do.")
    }

    func test_TahoeCounts_German() throws {
        let appBundle = Bundle(for: AppViewModel.self)
        let german = try XCTUnwrap(appBundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        func text(_ value: String.LocalizationValue) -> String {
            String(localized: value, bundle: german, locale: Locale(identifier: "de"))
        }
        XCTAssertEqual(text("\(1) entries synchronized."), "1 Eintrag synchronisiert.")
        XCTAssertEqual(text("Synchronized: \(1) entries"), "Synchronisiert: 1 Eintrag")
        XCTAssertEqual(text("\(1) conflicts open"), "1 Konflikt offen")
        XCTAssertEqual(text("SHA-256 computed: \(1) file(s)"), "SHA-256 berechnet: 1 Datei")
        XCTAssertEqual(text("Completed with \(2) error(s)"), "Abgeschlossen mit 2 Fehlern")
        XCTAssertEqual(text("\(1) of \(1) items"), "1 von 1 Objekt")
        XCTAssertEqual(text("\(1) identical entries · \(3) folders skipped (without subdirectories) — nothing to do."),
                       "1 identischer Eintrag · 3 Ordner übersprungen (ohne Unterverzeichnisse) — nichts zu tun.")
        XCTAssertEqual(text("\(1) file(s) vanished during the copy and were skipped: \("x")"),
                       "1 Datei während des Kopierens verschwunden und übersprungen: x")
    }
}
